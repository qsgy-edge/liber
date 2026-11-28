import 'dart:async';

import 'package:flutter/material.dart';

import '../domain/contracts.dart' show SourceRequestCancelled;
import '../l10n/app_localizations.dart';
import '../store/shelf.dart';
import '../store/space_store.dart'
    show LinuxWebViewSourceLease, matchesBookIdentity;
import 'book_source_pipeline.dart';
import 'book_source_service.dart';
import 'chapter_list_tile.dart';
import 'http_source_transport.dart';
import 'js_source_runtime.dart' show SourceHostMessage;
import 'online_reader_page.dart';
import 'source_notice.dart';
import 'source_tls_confirmation.dart';

class HtmlSourceBrowser extends StatefulWidget {
  const HtmlSourceBrowser({
    super.key,
    required this.source,
    required this.keyword,
    required this.service,
    this.resume,
    this.linuxWebViewLease,
    this.directBook,
    this.pipeline,
    this.transport,
  });
  final Map<String, dynamic> source;
  final String keyword;

  /// The space's shelf: membership, the TOC and the position all live there.
  final ShelfService service;

  /// The shelf book this browser was opened from, when it was.
  final ShelfEntry? resume;
  final LinuxWebViewSourceLease? linuxWebViewLease;

  /// A pasted book URL opens the detail/TOC stage without a search request.
  final HtmlBook? directBook;

  /// The pipeline this page runs its first analysis on, when the caller built
  /// one (the shelf hands its own over). Otherwise the page builds a pipeline
  /// for the source's rules over [transport].
  final BookSourcePipeline? pipeline;

  /// The transport a pipeline this page builds sends through. The product
  /// leaves it null and takes a real HTTP transport; a test hands a scripted
  /// one, the way `OnlineBookshelf` already takes one.
  final BookSourceTransport? transport;
  @override
  State<HtmlSourceBrowser> createState() => _HtmlSourceBrowserState();
}

class _HtmlSourceBrowserState extends State<HtmlSourceBrowser> {
  /// The pipeline this page runs its analyses on.
  ///
  /// One pipeline carries one analysis, so this is not `final`: when the reader
  /// takes the pipeline over for its chapter fetch, this page opens a fresh one
  /// for whatever it runs next. [openBookSourcePipeline] decides which adapter
  /// the source's rules need, so a JSON source runs here exactly like an HTML
  /// one.
  late BookSourcePipeline pipeline;

  bool inShelf = false;
  List<HtmlBook> hits = [];
  HtmlBook? selected;
  List<SourceChapter> chapters = [];
  late int _catalogRevision;
  String? _catalogBookId;
  bool busy = true;
  Completer<void>? _adding;
  final _pendingCatalogAdds =
      <
        (HtmlBook, List<SourceChapter>, int),
        ({String? bookId, Future<void> done})
      >{};

  /// What the page last did, or null before it has done anything: the
  /// initial line is the build's, because it is copy (`lib/l10n/`).
  String? status;
  String? error;

  String get sourceUrl => '${widget.source['bookSourceUrl'] ?? ''}';

  /// The source's name, shown in the TLS-exception confirmation (ADR 0011 §5).
  String get sourceName => '${widget.source['bookSourceName'] ?? ''}';

  /// A fresh pipeline for one analysis over [transport].
  ///
  /// Built the way the source's rules need — a JSON source gets the JSON
  /// adapter — and with this page's own notice sink, so a retried or next
  /// analysis reports its toasts here.
  BookSourcePipeline _openPipeline(BookSourceTransport transport) =>
      openBookSourcePipeline(
        widget.source,
        transport,
        linuxWebViewLease:
            widget.resume?.linuxWebViewLease ?? widget.linuxWebViewLease,
        hostState: widget.service.hostState,
        androidId: widget.service.androidId,
        onHostMessage: _showHostNotice,
      );

  /// Runs one analysis under ADR 0011 §5's confirmation.
  ///
  /// The confirmed retry starts from a fresh pipeline: a failed attempt has
  /// already consumed this one's per-analysis options (`_bookOptions`) and its
  /// trace, so retrying through it would repeat the request without them.
  Future<T> _withTls<T>(Future<T> Function() analysis) {
    var first = true;
    return withTlsExceptionConfirmation(
      context: context,
      hostState: widget.service.hostState,
      sourceRef: sourceUrl,
      sourceName: sourceName,
      run: () {
        if (!first) pipeline = _openPipeline(pipeline.transport);
        first = false;
        return analysis();
      },
    );
  }

  @override
  void initState() {
    super.initState();
    pipeline =
        widget.pipeline ??
        _openPipeline(
          widget.transport ?? HttpSourceTransport(store: widget.service.store),
        );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(start());
    });
  }

  /// Shows a source's rate-limited `toast`/`longToast` notice on this page; a
  /// disposed page drops it silently.
  void _showHostNotice(SourceHostMessage message) {
    if (!mounted) return;
    showSourceNotice(context, message);
  }

  Future<void> start() async {
    final l10n = AppLocalizations.of(context);
    try {
      if (widget.resume case final entry?) {
        final hit = entry.htmlBook;
        if (entry.chapters.isNotEmpty) {
          setState(() {
            selected = hit;
            inShelf = entry.shelved;
            _catalogBookId = entry.id;
            _catalogRevision =
                entry.chapterCatalogRevision ??
                widget.service.store.chapterCatalogRevision;
            chapters = [
              for (final chapter in entry.chapters)
                // The stored row's `url` is the address text the TOC rule
                // produced; the request targets the part before its option tail
                // and the fetch re-parses the options (#58).
                SourceChapter.fromAddress(
                  chapter.name,
                  chapter.url ?? chapter.chapterKey,
                  bookUrl: hit.url,
                  chapterKey: chapter.chapterKey,
                  tag: chapter.tag,
                  isVolume: chapter.isVolume,
                  rendersTagAsContent: chapter.rendersTagAsContent,
                  isVip: chapter.isVip,
                  isPay: chapter.isPay,
                  // The row's own variable text travels with the chapter it
                  // belongs to: an untouched chapter keeps it through a later
                  // add, which rewrites every row (#132).
                  variable: chapter.variable,
                ),
            ];
            busy = false;
          });
        } else {
          await _details(hit);
        }
        if (!mounted || error != null) return;
        final savedUrl = entry.chapterKey;
        var index = savedUrl.isEmpty
            ? entry.chapterIndex
            : chapters.indexWhere((c) => c.progressKey == savedUrl);
        if (index < 0 && savedUrl.isNotEmpty) {
          // A legacy key may be relative while a refreshed TOC now uses
          // absolute keys. Match its resolved target before trusting the old
          // ordinal, which may point to another chapter after a reorder.
          try {
            final target = SourceChapter.fromAddress(
              '',
              savedUrl,
              bookUrl: hit.url,
            ).url;
            index = chapters.indexWhere((c) => '${c.url}' == '$target');
          } on FormatException {
            // An unreadable legacy key retains the existing index fallback.
          }
        }
        if (index < 0 || index >= chapters.length) {
          final fallback = entry.chapterIndex;
          if (fallback < 0 || fallback >= chapters.length) {
            throw StateError(l10n.chapterNotInToc);
          }
          index = fallback;
        }
        await read(index, entry.textOffset);
      } else if (widget.directBook case final hit?) {
        await _details(hit);
      } else {
        setState(() => status = l10n.searching);
        final output = await _withTls(() => pipeline.search(widget.keyword));
        if (mounted) {
          setState(() {
            hits = output;
            busy = false;
            status = l10n.booksFound(hits.length);
          });
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          busy = false;
          error = '$e';
        });
      }
    }
  }

  /// Starts one book analysis, unless one already owns the pipeline.
  ///
  /// One pipeline carries one analysis — `_page`, `_ruleState`, `_bookOptions`
  /// and the cancellation token are fields, not per-call arguments — so a
  /// second `details()` while one is in flight would overwrite them under the
  /// first. The call is ignored instead of disabled at each entry: a search
  /// row and 更新目录 both come through here, and `busy` already replaces the
  /// whole body with the spinner while an analysis runs, so an ignored call is
  /// the only thing an entry could offer at that moment.
  Future<void> details(HtmlBook hit) async {
    if (busy) return;
    await _details(hit);
  }

  Future<void> _details(HtmlBook hit) async {
    setState(() {
      busy = true;
      error = null;
      status = AppLocalizations.of(context).readingDetailsAndToc;
    });
    final shelf = widget.service;
    try {
      // A reopened book must start its analysis after its queued publication,
      // not adopt the revision of a different set of chapters afterwards.
      final pending = _pendingCatalogAdds.entries.toList();
      if (pending.isNotEmpty) {
        final identity = hit.identityAddress;
        final row = await shelf.store.bookByNaturalKey(sourceUrl, identity);
        if (!mounted) return;
        final sameCatalog = <Future<void>>[];
        for (final entry in pending) {
          final add = entry.value;
          final address = entry.key.$1.identityAddress;
          bool sameBook;
          if (add.bookId != null) {
            sameBook = add.bookId == row?.id;
          } else if (address == identity) {
            sameBook = true;
          } else if (row == null) {
            // With no row, compare what the queued add would insert to what
            // the reopened hit can find. This comparison is directional.
            sameBook = matchesBookIdentity(address, identity);
          } else {
            final pendingRow = await shelf.store.bookByNaturalKey(
              sourceUrl,
              address,
            );
            if (!mounted) return;
            sameBook = pendingRow?.id == row.id;
          }
          if (sameBook) sameCatalog.add(add.done);
        }
        if (sameCatalog.isNotEmpty) {
          await Future.wait(sameCatalog);
          if (!mounted) return;
        }
      }
      final revision = shelf.store.chapterCatalogRevision;
      final (book, items) = await _withTls(() => pipeline.details(hit));
      if (!mounted) return;
      final existing = await shelf.find(sourceUrl, book.identityAddress);
      if (!mounted) return;
      final published = existing == null
          ? null
          : await shelf.updateCatalog(
              sourceUrl,
              book,
              items,
              expectedBookId: existing.id,
              expectedRevision: revision,
            );
      if (mounted) {
        setState(() {
          selected = book;
          inShelf = existing?.shelved == true;
          _catalogBookId = existing?.id;
          _catalogRevision = published ?? revision;
          chapters = items;
          busy = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          busy = false;
          error = '$e';
        });
      }
    }
  }

  Future<void> add(
    HtmlBook book, [
    List<SourceChapter> items = const [],
  ]) async {
    // A repeat of this selection shares its pending catalog publication.
    // Distinct adds still queue with their original revision.
    final shelf = widget.service;
    final source = widget.source;
    final sourceUrl = this.sourceUrl;
    final revision = items.isEmpty ? null : _catalogRevision;
    final expectedBookId = _catalogBookId;
    final catalog = revision == null ? null : (book, items, revision);
    if (catalog != null && _pendingCatalogAdds.containsKey(catalog)) return;
    final previousAdd = _adding;
    final adding = _adding = Completer<void>();
    if (catalog != null) {
      _pendingCatalogAdds[catalog] = (
        bookId: expectedBookId,
        done: adding.future,
      );
    }
    try {
      if (previousAdd != null) await previousAdd.future;
      final store = shelf.store;
      if (items.isEmpty) {
        await shelf.add(source, book);
      } else {
        final published = await store.transaction(() async {
          final row = await store.bookByNaturalKey(
            sourceUrl,
            book.identityAddress,
          );
          final id = row?.id;
          if ((expectedBookId != null && expectedBookId != id) ||
              (id != null && !store.isChapterCatalogCurrent(id, revision!))) {
            throw const SourceRequestCancelled();
          }
          return shelf.add(source, book, items);
        });
        if (mounted && selected == book && chapters == items) {
          _catalogBookId = published.bookId;
          _catalogRevision = published.revision!;
        }
      }
      if (!mounted) return;
      setState(() {
        if (selected?.identityAddress == book.identityAddress) inShelf = true;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(AppLocalizations.of(context).addedToShelf(book.title)),
        ),
      );
    } catch (e) {
      if (mounted) {
        setState(
          () => error = AppLocalizations.of(context).addToShelfFailed('$e'),
        );
      }
    } finally {
      if (catalog != null) _pendingCatalogAdds.remove(catalog);
      if (identical(_adding, adding)) _adding = null;
      adding.complete();
    }
  }

  Future<void> read(int index, [int offset = 0]) async {
    if (busy) return;
    final book = selected!;
    final openingPipeline = pipeline;
    final openedChapters = chapters;
    late final String bookId;
    String? resolvedBookId;
    var lookedUpBook = false;
    while (mounted) {
      if (busy ||
          selected != book ||
          chapters != openedChapters ||
          pipeline != openingPipeline) {
        return;
      }
      // A catalog add can start during either shelf await below.
      if (_adding case final adding?) {
        await adding.future;
        continue;
      }
      final id = _catalogBookId ?? resolvedBookId;
      if (id != null) {
        bookId = id;
        break;
      }
      if (!lookedUpBook) {
        resolvedBookId = (await widget.service.find(
          sourceUrl,
          book.identityAddress,
        ))?.id;
        lookedUpBook = true;
      } else {
        // Reading off the shelf still needs a row to track the position.
        resolvedBookId = await widget.service.ensureBook(widget.source, book);
      }
    }
    if (!mounted) return;
    // Only a publication of this selection can advance its revision without
    // replacing its chapters. A store-wide revision could legitimize old rows.
    final revision = _catalogRevision;
    var handedBook = book;
    var handedChapters = openedChapters;
    // Ownership rule: whoever runs an analysis owns its pipeline. The reader
    // runs the chapter fetch through this one, so it takes it over and cancels
    // it in its own dispose; this page opens a fresh pipeline for whatever it
    // runs next. Disposing this page must never cancel work the reader still
    // holds.
    final readerPipeline = pipeline;
    _catalogBookId = bookId;
    pipeline = _openPipeline(readerPipeline.transport);
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => OnlineReaderPage(
          pipeline: readerPipeline,
          book: book,
          bookId: bookId,
          chapters: openedChapters,
          chapterCatalogRevision: revision,
          service: widget.service,
          chapterIndex: index,
          textOffset: offset,
          // The returned carriers are also used when adding an off-shelf book.
          onEntityState: (updatedBook, updatedChapters) {
            if (!mounted ||
                busy ||
                selected != handedBook ||
                chapters != handedChapters ||
                _catalogRevision != revision ||
                !widget.service.store.isChapterCatalogCurrent(
                  bookId,
                  revision,
                )) {
              return;
            }
            setState(() {
              handedBook = selected = updatedBook;
              handedChapters = chapters = updatedChapters;
            });
          },
        ),
      ),
    );
  }

  @override
  void dispose() {
    pipeline.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final status = this.status ?? l10n.reading;
    return Scaffold(
      appBar: AppBar(title: Text(selected?.title ?? l10n.searchResults)),
      body: busy
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const CircularProgressIndicator(),
                  const SizedBox(height: 16),
                  Text(status),
                ],
              ),
            )
          : CustomScrollView(
              slivers: [
                if (error != null)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(l10n.readSourceFailed('$error')),
                    ),
                  ),
                if (selected case final book?) ...[
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(book.author),
                          const SizedBox(height: 12),
                          Text(book.intro),
                          const SizedBox(height: 16),
                          Text(l10n.tableOfContentsCount(chapters.length)),
                          Wrap(
                            spacing: 12,
                            children: [
                              FilledButton.icon(
                                onPressed: inShelf
                                    ? null
                                    : () => add(book, chapters),
                                icon: const Icon(Icons.playlist_add),
                                label: Text(
                                  inShelf ? l10n.inShelf : l10n.addEntryToShelf,
                                ),
                              ),
                              OutlinedButton.icon(
                                onPressed: () => details(book),
                                icon: const Icon(Icons.refresh),
                                label: Text(l10n.updateTableOfContents),
                              ),
                            ],
                          ),
                          if (hits.isNotEmpty)
                            TextButton(
                              onPressed: () => setState(() => selected = null),
                              child: Text(l10n.backToSearchResults),
                            ),
                        ],
                      ),
                    ),
                  ),
                  SliverList.builder(
                    itemCount: chapters.length,
                    itemBuilder: (_, i) => ChapterListTile(
                      chapter: chapters[i],
                      onTap: () => read(i),
                    ),
                  ),
                ] else ...[
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(status),
                    ),
                  ),
                  SliverList.builder(
                    itemCount: hits.length,
                    itemBuilder: (_, i) => ListTile(
                      title: Text(hits[i].title),
                      subtitle: Text(hits[i].author),
                      trailing: IconButton(
                        tooltip: l10n.addEntryToShelf,
                        icon: const Icon(Icons.playlist_add),
                        onPressed: () => add(hits[i]),
                      ),
                      onTap: () => details(hits[i]),
                    ),
                  ),
                ],
              ],
            ),
    );
  }
}
