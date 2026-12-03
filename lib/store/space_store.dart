import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, File;

import 'package:drift/drift.dart';

import '../source/source_url_rules.dart' show sourceUrlOptionBoundaryOf;
import 'database.dart';
import 'ids.dart';
import 'progress.dart';

/// The stored forms earlier book writers produced, in lookup precedence order.
/// New writes keep the resolved address and its raw tail; older writes used
/// either Uri text or the bare request target. Nothing decodes stored values.
Iterable<String> _bookAddressCandidates(String identity) sync* {
  yield identity;
  final encoded = Uri.tryParse(identity)?.toString();
  if (encoded != null && encoded != identity) yield encoded;
  final boundary = sourceUrlOptionBoundaryOf(identity);
  if (boundary != null) {
    final target = identity.substring(0, boundary).trim();
    if (target != identity && target != encoded) yield target;
  }
}

/// Compares the forms the store's book lookup accepts, for callers that already
/// hold a row (the precise-search marker). [identity] is the resolved raw book
/// address, never a reverse-decoded Uri string.
bool matchesBookIdentity(String? stored, String identity) =>
    stored != null && _bookAddressCandidates(identity).contains(stored);

/// One line-start anchor the text engine produced: the byte offset, the UTF-16
/// code-unit offset and the line index of the same position. Named here rather
/// than imported from the bridge so the store can describe its own rows without
/// depending on the native library.
typedef TextIndexAnchor = ({int byteOffset, int codeUnitOffset, int lineIndex});

class _PendingCatalogs {
  _PendingCatalogs(this.parent);

  final _PendingCatalogs? parent;
  final revisions = <String, int>{};
  int latest = 0;

  int? revisionOf(String bookId) =>
      revisions[bookId] ?? parent?.revisionOf(bookId);
}

typedef LinuxWebViewProfileRef = ({String spaceId, String profileId});

/// The exact stored source lifetime observed by a caller in an owned space.
/// It cannot be transferred to another store or refreshed after deletion.
class LinuxWebViewSourceLease {
  const LinuxWebViewSourceLease._(
    this._owner,
    this._observation,
    this.sourceRef,
    this.revision,
  );

  final SpaceStore _owner;
  final SpaceTransactionScope _observation;
  final String sourceRef;
  final int revision;

  Future<LinuxWebViewProfileRef> reserveProfile() async => (
    spaceId: _owner.spaceId,
    profileId: await _owner.reserveLinuxWebViewProfile(this),
  );
}

const _linuxWebViewProfileKeyPrefix = 'linuxWebViewProfile.v1:';
const _linuxWebViewProfileSequenceKey = 'linuxWebViewProfile.v1.sequence';
final _nativeProfileId = RegExp(r'^[a-f0-9]{32}$');
typedef _LinuxWebViewProfile = ({
  int revision,
  String? live,
  List<String> retired,
});

/// Intent-level access to one space's store.
///
/// The drift tables are the schema; this class is where the contract's rules
/// that SQL alone cannot express live — a minted id, a natural-key match, a
/// name-keyed group merge, a forward-only progress record — so that neither a
/// widget nor the importer has to re-implement them. Writes take drift's
/// companions, reads return the rows.
class SpaceStore {
  SpaceStore(this.db, {this.spaceId = ''})
    : linuxWebViewDirectory = null,
      _retireLinuxWebViewProfile = null;

  SpaceStore.file(
    File file, {
    required this.spaceId,
    bool linuxWebViewProfiles = false,
    this._retireLinuxWebViewProfile,
  }) : db = SpaceDatabase.file(file),
       linuxWebViewDirectory = linuxWebViewProfiles ? file.parent : null;

  final SpaceDatabase db;
  final String spaceId;
  final Directory? linuxWebViewDirectory;
  final Future<void> Function(LinuxWebViewProfileRef)?
  _retireLinuxWebViewProfile;
  int _activeTransactions = 0;
  Completer<void>? _transactionsIdle;
  bool _openedExclusiveScope = false;
  Future<void>? _closing;

  Future<void> close() {
    if (!db.usesBackgroundIsolate) return db.close();
    if (_pendingCatalogs != null) {
      return Future.error(
        StateError('Cannot close a store inside its transaction'),
      );
    }
    return _closing ??= _close();
  }

  Future<void> _close() async {
    try {
      await _transactionsIdle?.future;
      if (_openedExclusiveScope) {
        // Drift returns from exclusively() before the remote executor's
        // release is acknowledged. A root statement waits for those scopes.
        await db.customStatement('SELECT 1');
      }
    } finally {
      await db.close();
    }
  }

  /// Runs [action] as one store transaction: every intent-level write inside it
  /// lands together, and a failure rolls all of them back, so no caller sees a
  /// half-written step. A caller that needs two writes to be one user-visible
  /// action (a source's host-surface reclaim and its row removal, #53) composes
  /// them here instead of opening the database itself.
  Future<T> transaction<T>(Future<T> Function() action) {
    final parent = _pendingCatalogs;
    final pending = _PendingCatalogs(parent);
    Future<T> run() =>
        db.transaction(() => runZoned(action, zoneValues: {this: pending}));
    if (parent != null) {
      return run().then((result) {
        if (pending.latest != 0) {
          parent.revisions.addAll(pending.revisions);
          parent.latest = pending.latest;
        }
        return result;
      });
    }

    // Publish the in-memory revisions only after SQLite commits, while the
    // connection is still locked against the next catalog read or write.
    Future<T> publishAfterCommit() async {
      final result = await run();
      if (pending.latest != 0) {
        _chapterCatalogChanges.addAll(pending.revisions);
        _chapterCatalogRevision = pending.latest;
      }
      return result;
    }

    if (!db.usesBackgroundIsolate) return db.exclusively(publishAfterCommit);
    if (_closing != null) {
      return Future.error(
        StateError('Cannot start a transaction on a closing store'),
      );
    }
    if (_activeTransactions++ == 0) {
      _transactionsIdle = Completer<void>();
    }
    return db
        .exclusively(() {
          _openedExclusiveScope = true;
          return publishAfterCommit();
        })
        .whenComplete(() {
          if (--_activeTransactions == 0) _transactionsIdle!.complete();
        });
  }

  // --- Book Sources (D7) ---------------------------------------------------

  /// Stores a source keyed by `bookSourceUrl`. The imported object stays in
  /// `raw`, so fields this build does not read survive a round trip.
  Future<BookSource> putSource(SourcesCompanion source) async {
    await db.into(db.sources).insertOnConflictUpdate(source);
    return (await sourceByUrl(source.bookSourceUrl.value))!;
  }

  /// Stores a Book Source the way Legado hands it over: the typed fields this
  /// product reads, plus the whole object in `raw`, so fields this build does
  /// not know survive a round trip (D7).
  ///
  /// [fallbackId] keys a source that arrived without a `bookSourceUrl` — an
  /// import's own record id, as D7's key has to be the source's URL.
  Future<BookSource> putSourceJson(
    Map<String, dynamic> source, {
    String? fallbackId,
  }) {
    return putSource(_sourceCompanion(source, fallbackId: fallbackId));
  }

  /// Stores many Book Sources in one batch, with [putSourceJson]'s mapping.
  ///
  /// A migration brings thousands at once, and one statement per row is most of
  /// its runtime: measured on the operator's own backup (8 787 sources), the
  /// per-row upserts took 14.0 s of a 20.7 s import; the batch does the same rows
  /// in one statement.
  Future<void> putSourceJsons(Iterable<Map<String, dynamic>> sources) async {
    final rows = <SourcesCompanion>[
      for (final source in sources) _sourceCompanion(source),
    ];
    if (rows.isEmpty) return;
    await db.batch(
      (batch) => batch.insertAllOnConflictUpdate(db.sources, rows),
    );
  }

  static SourcesCompanion _sourceCompanion(
    Map<String, dynamic> source, {
    String? fallbackId,
  }) {
    final declared = '${source['bookSourceUrl'] ?? ''}';
    final url = declared.isEmpty ? (fallbackId ?? '') : declared;
    return SourcesCompanion.insert(
      bookSourceUrl: url,
      name: '${source['bookSourceName'] ?? url}',
      groupNames: Value(jsonEncode(_groupNames(source['bookSourceGroup']))),
      type: Value(_legacyInt(source['bookSourceType'])),
      customOrder: Value(_legacyInt(source['customOrder'])),
      enabled: Value(source['enabled'] as bool? ?? true),
      enabledExplore: Value(source['enabledExplore'] as bool? ?? true),
      lastUpdateTime: Value(_legacyInt(source['lastUpdateTime'])),
      raw: Value(jsonEncode(source)),
    );
  }

  /// Legado joins a source's groups into a `HashSet` and serializes that
  /// comma-joined, so the order is not meaningful and duplicates are not
  /// either. String imports accept its four group separators; array entries
  /// already name individual groups and keep punctuation within each name.
  static List<String> _groupNames(Object? value) {
    final names = switch (value) {
      String joined => joined.split(RegExp('[,;，；]')),
      List<Object?> list => list.map((entry) => '$entry'),
      _ => const <String>[],
    };
    return names
        .map((name) => name.trim())
        .where((name) => name.isNotEmpty)
        .toSet()
        .toList();
  }

  /// A Legado field read as an int: its JSON is not typed consistently.
  static int _legacyInt(Object? value) =>
      value is num ? value.toInt() : int.tryParse('${value ?? ''}') ?? 0;

  Future<BookSource?> sourceByUrl(String bookSourceUrl) => (db.select(
    db.sources,
  )..where((s) => s.bookSourceUrl.equals(bookSourceUrl))).getSingleOrNull();

  Future<List<BookSource>> allSources() =>
      (db.select(db.sources)..orderBy([
            (s) => OrderingTerm(expression: s.customOrder),
            (s) => OrderingTerm(expression: s.bookSourceUrl),
          ]))
          .get();

  /// Changes the existing enabled flag and its imported JSON authority together.
  /// Every other column and unknown JSON field stays with the same source row.
  Future<void> setSourceEnabled(String bookSourceUrl, bool enabled) =>
      transaction(() async {
        final source = await sourceByUrl(bookSourceUrl);
        if (source == null) throw StateError('书源不存在：$bookSourceUrl');
        final raw = source.raw;
        var updatedRaw = const Value<String?>.absent();
        if (raw != null) {
          final decoded = jsonDecode(raw);
          if (decoded is Map<String, dynamic>) {
            decoded['enabled'] = enabled;
            updatedRaw = Value(jsonEncode(decoded));
          }
        }
        await (db.update(db.sources)
              ..where((s) => s.bookSourceUrl.equals(bookSourceUrl)))
            .write(SourcesCompanion(enabled: Value(enabled), raw: updatedRaw));
      });

  /// Removes one Book Source row, keyed by its `bookSourceUrl` — the row
  /// identity a book's `sourceRef` resolves against (D7). It leaves every other
  /// row alone: the host surface a source owns is `SourceHostState.deleteSource`'s
  /// (#36), and the books that resolved this URL stay as they are (D2's
  /// `originName` keeps the shelf readable), so a caller composes the row's
  /// removal with those in one [transaction].
  Future<void> deleteSource(String bookSourceUrl) async {
    Future<void> remove() async {
      final removed = await (db.delete(
        db.sources,
      )..where((s) => s.bookSourceUrl.equals(bookSourceUrl))).go();
      if (removed == 0 || linuxWebViewDirectory == null) return;
      final profile = await _linuxWebViewProfile(bookSourceUrl);
      await _putLinuxWebViewProfile(bookSourceUrl, (
        revision: profile.revision + 1,
        live: null,
        retired: [...profile.retired, ?profile.live],
      ));
      final profileId = profile.live;
      final retire = _retireLinuxWebViewProfile;
      if (profileId != null && retire != null) {
        db.currentTransaction!.afterCommit(
          () => retire((spaceId: spaceId, profileId: profileId)),
        );
      }
    }

    if (linuxWebViewDirectory != null) {
      await transaction(remove);
    } else {
      await remove();
    }
  }

  /// Captures the current stored source lifetime. The calling read can share
  /// its transaction so raw rule data and the lease describe the same source.
  Future<LinuxWebViewSourceLease?> linuxWebViewLease(String sourceRef) async {
    if (linuxWebViewDirectory == null) return null;
    Future<LinuxWebViewSourceLease?> read() async {
      if (await sourceByUrl(sourceRef) == null) return null;
      final profile = await _linuxWebViewProfile(sourceRef);
      return LinuxWebViewSourceLease._(
        this,
        db.currentTransaction!,
        sourceRef,
        profile.revision,
      );
    }

    return db.currentTransaction == null ? transaction(read) : read();
  }

  /// Reads rules and their stored lifetimes together. Detached row objects
  /// cannot acquire a newer lease after their source was deleted and reimported.
  Future<List<({BookSource row, LinuxWebViewSourceLease? webViewLease})>>
  sourceSnapshots() async {
    if (linuxWebViewDirectory == null) {
      return [
        for (final row in await allSources()) (row: row, webViewLease: null),
      ];
    }
    return transaction(() async {
      final sources = await allSources();
      if (sources.isEmpty) return const [];
      final observation = db.currentTransaction!;
      final profiles = await _linuxWebViewProfiles(
        only: sources.map((row) => row.bookSourceUrl).toSet(),
      );
      return [
        for (final row in sources)
          (
            row: row,
            webViewLease: LinuxWebViewSourceLease._(
              this,
              observation,
              row.bookSourceUrl,
              profiles[row.bookSourceUrl]?.revision ?? 0,
            ),
          ),
      ];
    });
  }

  /// Reserves the opaque directory ID in SQLite. The caller must separately
  /// verify native scope authority before using it; this code does no file I/O.
  Future<String> reserveLinuxWebViewProfile(
    LinuxWebViewSourceLease lease,
  ) async {
    if (db.currentTransaction != null) {
      throw StateError('A profile reservation must commit before use');
    }
    return transaction(() async {
      if (!identical(lease._owner, this) ||
          !lease._observation.committed ||
          _closing != null) {
        throw StateError(
          'WebView source has no committed observation in this space',
        );
      }
      final profiles = await _linuxWebViewProfiles();
      final sequence = await _validateLinuxWebViewIds(profiles.values);
      final profile = profiles[lease.sourceRef] ?? _emptyLinuxWebViewProfile;
      if (profile.revision != lease.revision ||
          await sourceByUrl(lease.sourceRef) == null) {
        throw StateError('The stored WebView source has been retired');
      }
      final live = profile.live;
      if (live != null) return live;

      final next = sequence + 1;
      if (next <= sequence) {
        throw StateError('Linux WebView profile IDs exhausted');
      }
      final id = next.toRadixString(16).padLeft(32, '0');
      await putSetting(_linuxWebViewProfileSequenceKey, '$next');
      await _putLinuxWebViewProfile(lease.sourceRef, (
        revision: profile.revision,
        live: id,
        retired: profile.retired,
      ));
      return id;
    });
  }

  /// Directory identities left behind by committed retirements. These are not
  /// safe to delete until the native writer handoff has been verified.
  Future<List<String>> retiredLinuxWebViewProfiles() async {
    if (linuxWebViewDirectory == null) return const [];
    if (db.currentTransaction != null) {
      throw StateError('Profile retirement must commit before reclamation');
    }
    return transaction(() async {
      final profiles = (await _linuxWebViewProfiles()).values;
      await _validateLinuxWebViewIds(profiles);
      return [for (final profile in profiles) ...profile.retired];
    });
  }

  /// Removes only the retirement records confirmed absent by the Linux runner.
  Future<void> acknowledgeLinuxWebViewReclamation(Set<String> reclaimed) async {
    if (linuxWebViewDirectory == null || reclaimed.isEmpty) return;
    await transaction(() async {
      final profiles = await _linuxWebViewProfiles();
      await _validateLinuxWebViewIds(profiles.values);
      for (final entry in profiles.entries) {
        final profile = entry.value;
        final remaining = profile.retired
            .where((id) => !reclaimed.contains(id))
            .toList();
        if (remaining.length == profile.retired.length) continue;
        await _putLinuxWebViewProfile(entry.key, (
          revision: profile.revision,
          live: profile.live,
          retired: remaining,
        ));
      }
    });
  }

  // The high-water mark stays after physical reclamation, so a new profile
  // cannot take an already reclaimed directory name.
  Future<int> _validateLinuxWebViewIds(
    Iterable<_LinuxWebViewProfile> profiles,
  ) async {
    final rawSequence = await setting(_linuxWebViewProfileSequenceKey);
    final sequence = rawSequence == null ? 0 : int.tryParse(rawSequence);
    if (sequence == null || sequence < 0) {
      throw const FormatException('Invalid Linux WebView profile sequence');
    }
    final used = <int>{};
    for (final profile in profiles) {
      for (final id in [?profile.live, ...profile.retired]) {
        final number = int.tryParse(id, radix: 16);
        if (number == null ||
            number <= 0 ||
            number > sequence ||
            !used.add(number)) {
          throw const FormatException(
            'Invalid or duplicate Linux WebView profile ID',
          );
        }
      }
    }
    return sequence;
  }

  Future<Map<String, _LinuxWebViewProfile>> _linuxWebViewProfiles({
    Set<String>? only,
  }) async {
    final rows =
        await (db.select(db.settings)..where(
              (row) =>
                  row.bookId.equals('') &
                  row.key.like('$_linuxWebViewProfileKeyPrefix%'),
            ))
            .get();
    final profiles = <String, _LinuxWebViewProfile>{};
    for (final row in rows) {
      if (!row.key.startsWith(_linuxWebViewProfileKeyPrefix)) continue;
      final sourceRef = row.key.substring(_linuxWebViewProfileKeyPrefix.length);
      if (only == null || only.contains(sourceRef)) {
        profiles[sourceRef] = _decodeLinuxWebViewProfile(row.value);
      }
    }
    return profiles;
  }

  Future<_LinuxWebViewProfile> _linuxWebViewProfile(String sourceRef) async {
    final value = await setting('$_linuxWebViewProfileKeyPrefix$sourceRef');
    return value == null
        ? _emptyLinuxWebViewProfile
        : _decodeLinuxWebViewProfile(value);
  }

  static const _emptyLinuxWebViewProfile = (
    revision: 0,
    live: null,
    retired: <String>[],
  );

  static _LinuxWebViewProfile _decodeLinuxWebViewProfile(String value) {
    if (jsonDecode(value)
        case {
          'revision': final int revision,
          'live': final Object? live,
          'retired': final List<Object?> retired,
        }
        when revision >= 0 &&
            (live == null ||
                live is String && _nativeProfileId.hasMatch(live)) &&
            retired.every(
              (id) => id is String && _nativeProfileId.hasMatch(id),
            ) &&
            !retired.contains(live) &&
            retired.toSet().length == retired.length) {
      return (
        revision: revision,
        live: live as String?,
        retired: retired.cast<String>(),
      );
    }
    throw const FormatException('Invalid Linux WebView profile record');
  }

  Future<void> _putLinuxWebViewProfile(
    String sourceRef,
    _LinuxWebViewProfile profile,
  ) => putSetting(
    '$_linuxWebViewProfileKeyPrefix$sourceRef',
    jsonEncode({
      'revision': profile.revision,
      'live': profile.live,
      'retired': profile.retired,
    }),
  );

  // --- Shelf books (D2) ----------------------------------------------------

  /// Inserts or replaces a book by its minted id and returns that id. A book
  /// that already exists is found by [bookByNaturalKey] first, so its identity
  /// is not rewritten.
  Future<String> putBook(BooksCompanion book) async {
    await db.into(db.books).insertOnConflictUpdate(book);
    return book.id.value;
  }

  Future<ShelfBook?> bookById(String id) =>
      (db.select(db.books)..where((b) => b.id.equals(id))).getSingleOrNull();

  /// The natural key import and re-search match on: `(sourceRef,
  /// sourceBookUrl)`. Callers supply the resolved raw address text. Exact text
  /// wins before the legacy Uri and bare-target forms are tried. Stored values
  /// are never parsed or rewritten (#99).
  Future<ShelfBook?> bookByNaturalKey(String sourceRef, String sourceBookUrl) =>
      _bookByAddress(sourceRef, sourceBookUrl);

  /// A network book whose source reference is absent. SQLite NULLs are not
  /// equal in a unique key, so the migration's empty-origin identity uses the
  /// raw address explicitly to remain idempotent.
  Future<ShelfBook?> bookWithoutSource(String sourceBookUrl) =>
      _bookByAddress(null, sourceBookUrl);

  Future<ShelfBook?> _bookByAddress(String? sourceRef, String address) async {
    Future<ShelfBook?> find(String candidate) =>
        (db.select(db.books)..where(
              (b) =>
                  (sourceRef == null
                      ? b.sourceRef.isNull()
                      : b.sourceRef.equals(sourceRef)) &
                  b.sourceBookUrl.equals(candidate),
            ))
            .getSingleOrNull();
    for (final candidate in _bookAddressCandidates(address)) {
      final book = await find(candidate);
      if (book != null) return book;
    }
    return null;
  }

  /// The book row's own variable text (frozen `Book.variable`, `Book.kt:115`),
  /// or null when the space holds no such row or the row carries none.
  ///
  /// This is the script-visible store of `book.variable`/`book.getVariable`:
  /// the row's own keyed map, encoded as JSON text, which a rule reads and
  /// writes (#76). The natural key is the space's book identity (D2), where the
  /// frozen keys the same store by its one `bookUrl` primary key.
  Future<String?> bookVariable(String sourceRef, String sourceBookUrl) async =>
      (await bookByNaturalKey(sourceRef, sourceBookUrl))?.variable;

  /// Writes the book row's variable column, and answers whether the space holds
  /// the row. A row the space does not hold keeps none: the frozen writes the
  /// entity's field and its owning flow saves the row, and no script write
  /// invents a book row here.
  Future<bool> putBookVariable(
    String sourceRef,
    String sourceBookUrl,
    String? variable,
  ) async {
    final book = await bookByNaturalKey(sourceRef, sourceBookUrl);
    if (book == null) return false;
    return await (db.update(db.books)..where((b) => b.id.equals(book.id)))
            .write(BooksCompanion(variable: Value(variable))) >
        0;
  }

  /// The chapter row for [chapterKey], or null when the space holds none. The
  /// row-presence-preserving companion to [chapterVariable]: its caller can tell
  /// a missing row from a row whose `variable` is null (#132).
  Future<BookChapter?> chapterByNaturalKey(
    String sourceRef,
    String sourceBookUrl,
    String chapterKey,
  ) async {
    final book = await bookByNaturalKey(sourceRef, sourceBookUrl);
    if (book == null) return null;
    return (db.select(db.chapters)..where(
          (c) => c.bookId.equals(book.id) & c.chapterKey.equals(chapterKey),
        ))
        .getSingleOrNull();
  }

  /// The chapter row's own variable text (frozen `BookChapter.variable`,
  /// `BookChapter.kt:58`), or null when the space holds no such row or the row
  /// carries none.
  ///
  /// [chapterKey] is the identity a script's `chapter.url` names: a row this
  /// product wrote keeps the bare request target there (#58).
  Future<String?> chapterVariable(
    String sourceRef,
    String sourceBookUrl,
    String chapterKey,
  ) async => (await chapterByNaturalKey(
    sourceRef,
    sourceBookUrl,
    chapterKey,
  ))?.variable;

  /// Writes the chapter row's variable column and answers whether the space
  /// holds the row; a row the space does not hold keeps none, as
  /// [putBookVariable] explains for the book half.
  Future<bool> putChapterVariable(
    String sourceRef,
    String sourceBookUrl,
    String chapterKey,
    String? variable,
  ) async {
    final book = await bookByNaturalKey(sourceRef, sourceBookUrl);
    if (book == null) return false;
    return await (db.update(db.chapters)..where(
              (c) => c.bookId.equals(book.id) & c.chapterKey.equals(chapterKey),
            ))
            .write(ChaptersCompanion(variable: Value(variable))) >
        0;
  }

  /// A local book's natural key: the root it was admitted under plus its path
  /// inside that root.
  Future<ShelfBook?> localBook(String rootId, String relativePath) =>
      (db.select(db.books)..where(
            (b) =>
                b.kind.equals('local') &
                b.rootId.equals(rootId) &
                b.relativePath.equals(relativePath),
          ))
          .getSingleOrNull();

  /// The immutable correlation retained when an external local is adopted.
  /// Current-key lookup stays separate so callers explicitly choose precedence.
  Future<ShelfBook?> localBookByOriginalKey(
    String rootId,
    String relativePath,
  ) =>
      (db.select(db.books)..where(
            (b) =>
                b.kind.equals('local') &
                b.originalRootId.equals(rootId) &
                b.originalRelativePath.equals(relativePath),
          ))
          .getSingleOrNull();

  /// Removes only stored file/index facts; it never deletes bytes.
  Future<void> removeLocalFile(String rootId, String relativePath) async {
    await putTextIndex(rootId, relativePath, const []);
    await (db.delete(db.localFiles)..where(
          (f) => f.rootId.equals(rootId) & f.relativePath.equals(relativePath),
        ))
        .go();
  }

  /// The shelf view: shelved books in space order. The synthetic views
  /// (all / local / ungrouped / update-error) are queries, not rows (D3).
  ///
  /// [hasSource] narrows to the books a Book Source can open (`true`) or to the
  /// rows no source resolves (`false`).
  Future<List<ShelfBook>> shelf({
    String? kind,
    bool? hasSource,
    bool ungrouped = false,
  }) {
    final query = db.select(db.books)..where((b) => b.shelved.equals(true));
    if (kind != null) query.where((b) => b.kind.equals(kind));
    if (hasSource == true) query.where((b) => b.sourceRef.isNotNull());
    if (hasSource == false) query.where((b) => b.sourceRef.isNull());
    if (ungrouped) {
      query.where(
        (b) => b.id.isNotInQuery(
          db.selectOnly(db.bookGroups)..addColumns([db.bookGroups.bookId]),
        ),
      );
    }
    query.orderBy([
      (b) => OrderingTerm(expression: b.bookOrder),
      (b) => OrderingTerm(expression: b.id),
    ]);
    return query.get();
  }

  /// Shelf membership is a flag, not a deletion: removing a book keeps its
  /// row, its chapters and its progress (D2's `shelved`; the JSON store kept
  /// the record's position for the same reason).
  Future<void> setShelved(String bookId, bool shelved) async {
    await (db.update(db.books)..where((b) => b.id.equals(bookId))).write(
      BooksCompanion(shelved: Value(shelved)),
    );
  }

  /// Flags or clears a book's relink state: the flag describes the file behind
  /// the book, so it is an update of a row that is already there (D4).
  Future<void> setBookRelink(String bookId, bool needsRelink) async {
    await (db.update(db.books)..where((b) => b.id.equals(bookId))).write(
      BooksCompanion(needsRelink: Value(needsRelink)),
    );
  }

  /// Stores the charset a local book's file was detected as: the encoding its
  /// windows are decoded with (`books.charset`, D2's field set). An update like
  /// the relink flag's, because the file is indexed after the book is admitted.
  Future<void> setBookCharset(String bookId, String charset) async {
    await (db.update(db.books)..where((b) => b.id.equals(bookId))).write(
      BooksCompanion(charset: Value(charset)),
    );
  }

  /// The next free position: `bookOrder` is one int per book per space (D3),
  /// and a book added to the shelf goes to the end of it.
  Future<int> nextBookOrder() async {
    final position = db.books.bookOrder.max();
    final row = await (db.selectOnly(
      db.books,
    )..addColumns([position])).getSingle();
    return (row.read(position) ?? -1) + 1;
  }

  /// The local files admitted to the shelf, in the order they were added.
  Future<List<ShelfBook>> localBooks() =>
      (db.select(db.books)
            ..where(
              (b) =>
                  b.kind.equals('local') &
                  b.rootId.isNotNull() &
                  b.relativePath.isNotNull(),
            )
            ..orderBy([
              (b) => OrderingTerm(expression: b.bookOrder),
              (b) => OrderingTerm(expression: b.id),
            ]))
          .get();

  // --- Groups (D3) ---------------------------------------------------------

  /// Names are trimmed, non-empty and unique per space; a name that already
  /// exists joins instead of creating a second group.
  Future<ShelfGroup> ensureGroup(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) throw ArgumentError.value(name, 'name', '分组名不能为空');
    final existing = await groupByName(trimmed);
    if (existing != null) return existing;
    final id = mintId('group');
    await db
        .into(db.groups)
        .insert(GroupsCompanion.insert(id: id, name: trimmed));
    return (await groupByName(trimmed))!;
  }

  Future<ShelfGroup?> groupByName(String name) => (db.select(
    db.groups,
  )..where((g) => g.name.equals(name))).getSingleOrNull();

  Future<List<ShelfGroup>> allGroups() =>
      (db.select(db.groups)..orderBy([
            (g) => OrderingTerm(expression: g.groupOrder),
            (g) => OrderingTerm(expression: g.id),
          ]))
          .get();

  /// Membership is the whole list of group ids for a book; importing unions.
  Future<void> setBookGroups(String bookId, Iterable<String> groupIds) async {
    await db.transaction(() async {
      await (db.delete(
        db.bookGroups,
      )..where((m) => m.bookId.equals(bookId))).go();
      for (final groupId in groupIds.toSet()) {
        await db
            .into(db.bookGroups)
            .insert(
              BookGroup(bookId: bookId, groupId: groupId),
              mode: InsertMode.insertOrIgnore,
            );
      }
    });
  }

  Future<List<ShelfGroup>> groupsOf(String bookId) {
    final query = db.select(db.groups).join([
      innerJoin(db.bookGroups, db.bookGroups.groupId.equalsExp(db.groups.id)),
    ])..where(db.bookGroups.bookId.equals(bookId));
    return query.map((row) => row.readTable(db.groups)).get();
  }

  /// Stores a group a migration brings over: the name is the key (D3), so a
  /// re-import joins the group the space already has instead of making a second
  /// one, and the frozen row's own order and display flags come with it — a
  /// shelf ordered by a minted id is not the shelf the user had.
  ///
  /// [ensureGroup] stays the product's own path: a name, and nothing to say
  /// about it beyond that.
  Future<ShelfGroup> putGroup(GroupsCompanion group) async {
    final name = group.name.value.trim();
    if (name.isEmpty) {
      throw ArgumentError.value(group.name.value, 'name', '分组名不能为空');
    }
    final existing = await groupByName(name);
    final row =
        (existing == null ? group : group.copyWith(id: Value(existing.id)))
            .copyWith(name: Value(name));
    await db.into(db.groups).insertOnConflictUpdate(row);
    return (await groupByName(name))!;
  }

  // --- Chapters (D4) -------------------------------------------------------

  int _chapterCatalogRevision = 0;
  int _nextChapterCatalogRevision = 0;
  final _chapterCatalogChanges = <String, int>{};
  _PendingCatalogs? get _pendingCatalogs =>
      Zone.current[this] as _PendingCatalogs?;

  /// Capture beside the catalog rows in a transaction, or before a fetch that
  /// intends to replace them. Only the owning transaction sees pending writes.
  int get chapterCatalogRevision {
    for (
      var pending = _pendingCatalogs;
      pending != null;
      pending = pending.parent
    ) {
      if (pending.latest != 0) return pending.latest;
    }
    return _chapterCatalogRevision;
  }

  bool isChapterCatalogCurrent(String bookId, int revision) =>
      (_pendingCatalogs?.revisionOf(bookId) ??
          _chapterCatalogChanges[bookId] ??
          0) <=
      revision;

  /// Replaces the rows and returns the revision of exactly that catalog.
  Future<int> putChapters(String bookId, List<BookChapter> chapters) =>
      transaction(() async {
        await (db.delete(
          db.chapters,
        )..where((c) => c.bookId.equals(bookId))).go();
        await db.batch((b) => b.insertAll(db.chapters, chapters));
        final revision = ++_nextChapterCatalogRevision;
        final pending = _pendingCatalogs!;
        pending.revisions[bookId] = revision;
        pending.latest = revision;
        return revision;
      });

  Future<List<BookChapter>> chaptersOf(String bookId) =>
      (db.select(db.chapters)
            ..where((c) => c.bookId.equals(bookId))
            ..orderBy([(c) => OrderingTerm(expression: c.chapterIndex)]))
          .get();

  Future<BookChapter?> chapterByKey(String bookId, String chapterKey) =>
      (db.select(db.chapters)..where(
            (row) =>
                row.bookId.equals(bookId) & row.chapterKey.equals(chapterKey),
          ))
          .getSingleOrNull();

  Future<bool> hasChapters(String bookId) async =>
      await (db.select(db.chapters)
            ..where((row) => row.bookId.equals(bookId))
            ..limit(1))
          .getSingleOrNull() !=
      null;

  /// Renames the row, also recording an inferred route for unclassified volumes.
  /// The caller checks ownership in the same transaction.
  Future<void> updateChapterName(
    BookChapter chapter,
    String name, {
    bool? rendersTagAsContent,
  }) async {
    await (db.update(db.chapters)..where(
          (row) =>
              row.bookId.equals(chapter.bookId) &
              row.chapterKey.equals(chapter.chapterKey),
        ))
        .write(
          ChaptersCompanion(
            name: Value(name),
            rendersTagAsContent: rendersTagAsContent == null
                ? const Value.absent()
                : Value(rendersTagAsContent),
          ),
        );
  }

  // --- Progress (D4) -------------------------------------------------------

  Future<ReadingProgress?> progressOf(String bookId) => (db.select(
    db.progress,
  )..where((p) => p.bookId.equals(bookId))).getSingleOrNull();

  /// The most recently written position in the space: what "continue reading"
  /// resumes, where the JSON store kept a single `last` pointer.
  Future<ReadingProgress?> latestProgress() =>
      (db.select(db.progress)
            ..orderBy([
              (p) => OrderingTerm(
                expression: p.updatedAt,
                mode: OrderingMode.desc,
              ),
              (p) => OrderingTerm(expression: p.bookId),
            ])
            ..limit(1))
          .getSingleOrNull();

  /// The live writer's write: where the reader is, going back included.
  ///
  /// [saveProgress]'s forward-only rule is the *merge* rule (D6's import, D4's
  /// migration alignment); a reader that went back a chapter still has to find
  /// itself there when it reopens the book. A companion that leaves a column out
  /// keeps that column's value, which is how the reader's five-field writer
  /// (`LocalLibrary.saveProgressRecord`) and the coarse offset writer
  /// (`LocalLibrary.updateOffset`) can both write this row.
  Future<void> putProgress(ProgressCompanion progress) =>
      db.into(db.progress).insertOnConflictUpdate(progress);

  /// Forward-only: `(chapterIndex, textOffset)` decides whether the incoming
  /// record advances, and the timestamp breaks ties. Returns whether it was
  /// written, so a caller can tell "saved" from "older than what was there".
  Future<bool> saveProgress(ProgressCompanion incoming) async {
    final bookId = incoming.bookId.value;
    final existing = await progressOf(bookId);
    if (existing == null) {
      await db.into(db.progress).insert(incoming);
      return true;
    }
    if (!_advances(incoming, existing)) return false;
    await db.into(db.progress).insertOnConflictUpdate(incoming);
    return true;
  }

  static bool _advances(ProgressCompanion incoming, ReadingProgress existing) =>
      ProgressPosition(
        chapterIndex: incoming.chapterIndex.present
            ? incoming.chapterIndex.value
            : null,
        textOffset: incoming.textOffset.present ? incoming.textOffset.value : 0,
        updatedAt: incoming.updatedAt.present ? incoming.updatedAt.value : 0,
      ).advancesFrom(
        ProgressPosition(
          chapterIndex: existing.chapterIndex,
          textOffset: existing.textOffset,
          updatedAt: existing.updatedAt,
        ),
      );

  // --- Replace rules (D8) --------------------------------------------------

  /// Merges on `(name, pattern, replacement)` and keeps the existing id.
  Future<ReplaceRule> putReplaceRule(ReplaceRulesCompanion rule) async {
    final existing =
        await (db.select(db.replaceRules)..where(
              (r) =>
                  r.name.equals(rule.name.value) &
                  r.pattern.equals(rule.pattern.value) &
                  r.replacement.equals(
                    rule.replacement.present ? rule.replacement.value : '',
                  ),
            ))
            .getSingleOrNull();
    final row = existing == null ? rule : rule.copyWith(id: Value(existing.id));
    await db.into(db.replaceRules).insertOnConflictUpdate(row);
    final stored = db.select(db.replaceRules)
      ..where((r) => r.id.equals(row.id.value));
    return stored.getSingle();
  }

  Future<List<ReplaceRule>> replaceRules() =>
      (db.select(db.replaceRules)..orderBy([
            (r) => OrderingTerm(expression: r.ruleOrder),
            (r) => OrderingTerm(expression: r.id),
          ]))
          .get();

  // --- Local library -------------------------------------------------------

  /// Replaces a file's sparse index with [anchors] in one transaction.
  ///
  /// The index describes one version of a file, so a rebuild replaces it whole:
  /// a half-written index would let the reader seek to an anchor that describes
  /// other bytes, and D4's restore tiers assume the anchors and the file agree.
  /// [textIndexOf] is the read side the reader seeks with.
  Future<void> putTextIndex(
    String rootId,
    String relativePath,
    List<TextIndexAnchor> anchors,
  ) async {
    await db.transaction(() async {
      await (db.delete(db.textIndex)..where(
            (t) =>
                t.rootId.equals(rootId) & t.relativePath.equals(relativePath),
          ))
          .go();
      await db.batch(
        (batch) => batch.insertAll(db.textIndex, [
          for (final anchor in anchors)
            TextIndexCompanion.insert(
              rootId: rootId,
              relativePath: relativePath,
              byteOffset: anchor.byteOffset,
              codeUnitOffset: anchor.codeUnitOffset,
              lineIndex: anchor.lineIndex,
            ),
        ]),
      );
    });
  }

  /// The sparse anchors of one local file, in file order — the seek the reader
  /// and the restore tiers do (D4). [putTextIndex] is the same rows' other half.
  Future<List<TextIndexAnchor>> textIndexOf(
    String rootId,
    String relativePath,
  ) async {
    final rows =
        await (db.select(db.textIndex)
              ..where(
                (t) =>
                    t.rootId.equals(rootId) &
                    t.relativePath.equals(relativePath),
              )
              ..orderBy([(t) => OrderingTerm(expression: t.byteOffset)]))
            .get();
    return [
      for (final row in rows)
        (
          byteOffset: row.byteOffset,
          codeUnitOffset: row.codeUnitOffset,
          lineIndex: row.lineIndex,
        ),
    ];
  }

  Future<LocalRoot> putLocalRoot(LocalRootsCompanion root) async {
    await db.into(db.localRoots).insertOnConflictUpdate(root);
    final stored = db.select(db.localRoots)
      ..where((r) => r.id.equals(root.id.value));
    return stored.getSingle();
  }

  Future<List<LocalRoot>> allLocalRoots() => db.select(db.localRoots).get();

  /// Includes unshelved books, import correlations and files without a book.
  Future<bool> hasLocalRootAssociations(String rootId) async {
    final books = db.select(db.books)
      ..where((b) => b.rootId.equals(rootId) | b.originalRootId.equals(rootId))
      ..limit(1);
    if (await books.getSingleOrNull() != null) return true;
    final files = db.select(db.localFiles)
      ..where((f) => f.rootId.equals(rootId))
      ..limit(1);
    return await files.getSingleOrNull() != null;
  }

  Future<LocalFile> putLocalFile(LocalFilesCompanion file) async {
    await db.into(db.localFiles).insertOnConflictUpdate(file);
    final stored = db.select(db.localFiles)
      ..where(
        (f) =>
            f.rootId.equals(file.rootId.value) &
            f.relativePath.equals(file.relativePath.value),
      );
    return stored.getSingle();
  }

  Future<List<LocalFile>> localFilesOf(String rootId) =>
      (db.select(db.localFiles)..where((f) => f.rootId.equals(rootId))).get();

  /// One local file by its natural key.
  Future<LocalFile?> localFile(String rootId, String relativePath) =>
      (db.select(db.localFiles)..where(
            (f) =>
                f.rootId.equals(rootId) & f.relativePath.equals(relativePath),
          ))
          .getSingleOrNull();

  // --- Settings ------------------------------------------------------------

  /// Space-global when [bookId] is empty, a per-book override otherwise.
  Future<void> putSetting(
    String key,
    String value, {
    String bookId = '',
  }) async {
    await db
        .into(db.settings)
        .insertOnConflictUpdate(
          SettingsCompanion.insert(
            bookId: Value(bookId),
            key: key,
            value: value,
            updatedAt: Value(DateTime.now().toUtc().millisecondsSinceEpoch),
          ),
        );
  }

  Future<String?> setting(String key, {String bookId = ''}) async {
    final row =
        await (db.select(db.settings)
              ..where((s) => s.bookId.equals(bookId) & s.key.equals(key)))
            .getSingleOrNull();
    return row?.value;
  }
}
