import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:liber/domain/contracts.dart';
import 'package:liber/local/library_access.dart';
import 'package:liber/store/database.dart';
import 'package:liber/store/local_library.dart';
import 'package:liber/store/space_store.dart';
import 'package:pointycastle/digests/sha256.dart';

import 'space_test_support.dart';

void main() {
  late TestSpace space;
  late SpaceStore store;
  late MemoryLibraryAccess access;
  late LocalLibrary library;
  late LibraryLocation first;
  late LibraryLocation second;
  var operation = 0;
  LibraryTransfer transfer() => LibraryTransfer(id: 'test-${operation++}');
  Future<LibraryConflictChoice> unexpected(
    LibraryImportConflict conflict,
  ) async => throw StateError('Unexpected conflict: ${conflict.name}');
  Future<LibraryConflictChoice> update(LibraryImportConflict _) async =>
      LibraryConflictChoice.update;
  Future<LibraryConflictChoice> keepBoth(LibraryImportConflict _) async =>
      LibraryConflictChoice.keepBoth;
  Future<LocalBook> import(
    LibraryFileReference file, {
    Future<LibraryConflictChoice> Function(LibraryImportConflict)? resolve,
  }) async => (await library.importFiles(
    [file],
    transfer: transfer(),
    resolveConflict: resolve ?? unexpected,
  )).single;
  Future<LibraryMigrationResult> select(LibraryLocation root) => library
      .selectLocation(root, transfer: transfer(), resolveConflict: unexpected);

  setUp(() async {
    space = await TestSpace.create();
    store = space.store;
    access = MemoryLibraryAccess();
    first = access.addRoot('First');
    second = access.addRoot('Second');
    library = LocalLibrary(store, access: access);
    await select(first);
  });
  tearDown(() => space.delete());

  Future<LocalBook> external(String id, LibraryFileReference file) async {
    final root = file.root!;
    await store.putLocalRoot(
      LocalRootsCompanion.insert(
        id: root.identity,
        displayName: root.displayName,
        kind: Value(root.kind.name),
        locator: Value(root.locator),
        identity: Value(root.identity),
        authorization: Value(root.authorization),
      ),
    );
    await store.putBook(
      BooksCompanion.insert(
        id: id,
        title: 'Preserved title',
        kind: const Value('local'),
        rootId: Value(root.identity),
        relativePath: Value(file.key),
      ),
    );
    await store.putLocalFile(
      LocalFilesCompanion.insert(
        rootId: root.identity,
        relativePath: file.key,
        locator: Value(file.locator),
        name: Value(file.name),
        bookId: Value(id),
      ),
    );
    await library.load();
    return library.books.singleWhere((book) => book.id == id);
  }

  test(
    'verified copy publishes provider key/name and preserves external original',
    () async {
      access.renameCopies = true;
      final source = access.addFile('source', 'novel.txt', 'original');
      access.beforeCopyReturn = () async {
        expect(await store.localBooks(), isEmpty);
        expect(access.bytes[source.locator], 'original');
      };
      final book = await import(source);
      final file = (await store.localFile(book.rootId, book.relativePath!))!;
      expect(file.relativePath, startsWith('Opaque:'));
      expect(file.name, 'provider-1.txt');
      expect(file.importName, 'novel.txt');
      expect(
        (await library.fileReferenceOf(book))!.root!.locator,
        first.locator,
      );
      access.bytes[source.locator] = 'changed external';
      expect(access.bytes[file.locator], 'original');
      access.bytes.remove(source.locator);
      expect(await library.statBook(book), isNotNull);
    },
  );

  test('canonical member admission and repeat admission do not copy', () async {
    final source = access.addFile(
      'Case:ABC',
      'member.md',
      '# member',
      root: first,
    );
    final firstBook = await import(source);
    await store.setShelved(firstBook.id, false);
    expect((await import(source)).id, firstBook.id);
    expect(access.copyCount, 0);
    await expectLater(
      library.listCurrentFolder(),
      throwsA(accessError(LibraryAccessError.unsupported)),
    );
    expect((await store.bookById(firstBook.id))!.shelved, isTrue);
  });

  test(
    'admitting a canonical legacy book fills its missing native file facts',
    () async {
      final member = access.addFile(
        'Legacy:KEY',
        'legacy.txt',
        'bytes',
        root: first,
      );
      await store.putBook(
        BooksCompanion.insert(
          id: 'legacy-member',
          title: 'Preserved',
          kind: const Value('local'),
          rootId: Value(library.managedRoot!.id),
          relativePath: Value(member.key),
        ),
      );
      await library.load();
      final old = library.books.single;
      expect(await library.fileReferenceOf(old), isNull);
      final admitted = await import(member);
      expect(admitted.id, old.id);
      expect(access.copyCount, 0);
      expect(
        (await library.fileReferenceOf(admitted))!.locator,
        member.locator,
      );
      expect(
        (await store.localFile(admitted.rootId, member.key))!.bookId,
        old.id,
      );
      expect((await store.bookById(old.id))!.needsRelink, isFalse);
    },
  );

  test(
    'equal logical name and bytes reuse ID and progress after provider rename',
    () async {
      access.renameCopies = true;
      final book = await import(access.addFile('one', 'book.txt', 'same'));
      await library.updateOffset(book.id, 81);
      await store.setShelved(book.id, false);
      final reused = await import(access.addFile('two', 'book.txt', 'same'));
      expect(reused.id, book.id);
      expect(reused.textOffset, 81);
      expect(access.copyCount, 1);
      expect((await store.bookById(book.id))!.shelved, isTrue);
    },
  );

  test(
    'update switches locator atomically and invalidates index without losing metadata',
    () async {
      final original = access.addFile('original', 'book.txt', 'old bytes');
      final book = await import(original);
      final oldReference = (await library.fileReferenceOf(book))!;
      await library.putFileIndex(
        book,
        encoding: 'UTF-8',
        codeUnitLength: 9,
        modifiedAt: 42,
        anchors: [(byteOffset: 0, codeUnitOffset: 0, lineIndex: 0)],
      );
      await library.updateOffset(book.id, 7);
      final group = await store.ensureGroup('group');
      await store.setBookGroups(book.id, [group.id]);
      await store.putSetting('font', '18', bookId: book.id);
      await store.putBook(
        BooksCompanion(
          id: Value(book.id),
          title: const Value('Custom title'),
          author: const Value('Author'),
        ),
      );
      final source = access.addFile(
        'replacement',
        'book.txt',
        'replacement bytes',
      );
      final updated = await import(source, resolve: update);
      expect(updated.id, book.id);
      expect(updated.path, isNot(oldReference.locator));
      expect(access.bytes[oldReference.locator], 'old bytes');
      expect(access.bytes[original.locator], 'old bytes');
      expect((await store.bookById(book.id))!.title, 'Custom title');
      expect((await store.bookById(book.id))!.author, 'Author');
      expect((await store.progressOf(book.id))!.textOffset, 7);
      expect((await store.groupsOf(book.id)).single.id, group.id);
      expect(await store.setting('font', bookId: book.id), '18');
      final index = await library.fileIndex(updated);
      expect(index.encoding, isEmpty);
      expect(index.anchors, isEmpty);
      expect(index.textLength, isNull);
      expect(await store.textIndexOf(book.rootId, book.relativePath!), isEmpty);
      // The retained old physical filename must not take precedence over importName.
      expect((await import(source)).id, book.id);
      expect(access.copyCount, 2);
    },
  );

  test(
    'keep both makes another book and explicit cancellation leaves old bytes',
    () async {
      final firstBook = await import(access.addFile('one', 'book.txt', 'one'));
      final source = access.addFile('two', 'book.txt', 'two');
      await expectLater(
        library.importFiles(
          [source],
          transfer: transfer(),
          resolveConflict: (_) async => LibraryConflictChoice.cancel,
        ),
        throwsA(accessError(LibraryAccessError.cancelled)),
      );
      expect(access.copyCount, 1);
      final other = await import(source, resolve: keepBoth);
      expect(other.id, isNot(firstBook.id));
      expect(other.path, isNot(firstBook.path));
      expect(await store.localBooks(), hasLength(2));
      expect((await import(source)).id, other.id);
      expect(access.copyCount, 2);
    },
  );

  test(
    'late transfer cancellation cleans only the unpublished successful receipt',
    () async {
      final source = access.addFile('source', 'book.txt', 'bytes');
      final operation = transfer();
      access.beforeCopyReturn = operation.cancel;
      await expectLater(
        library.importFiles(
          [source],
          transfer: operation,
          resolveConflict: unexpected,
        ),
        throwsA(accessError(LibraryAccessError.cancelled)),
      );
      expect(await store.localBooks(), isEmpty);
      expect(access.bytes.keys, [source.locator]);
      expect(access.deleted, hasLength(1));
    },
  );

  test(
    'DB publication failure rolls back update and cleans the new receipt',
    () async {
      final book = await import(access.addFile('one', 'book.txt', 'old'));
      final oldFile = (await library.fileReferenceOf(book))!;
      await store.db.customStatement(
        "CREATE TRIGGER fail_file BEFORE INSERT ON local_files BEGIN SELECT RAISE(ABORT, 'injected publication'); END",
      );
      await expectLater(
        import(access.addFile('two', 'book.txt', 'new'), resolve: update),
        throwsA(anything),
      );
      expect((await library.fileReferenceOf(book))!.locator, oldFile.locator);
      expect(access.bytes[oldFile.locator], 'old');
      expect(access.deleted, hasLength(1));
      expect(await store.localFilesOf(book.rootId), hasLength(1));
      await store.db.customStatement('DROP TRIGGER fail_file');
    },
  );

  test(
    'verification failure is not published and cleanup failure is exposed',
    () async {
      access.corruptReceipt = true;
      final source = access.addFile('source', 'book.txt', 'bytes');
      await expectLater(
        import(source),
        throwsA(
          isA<LibraryAccessFailure>().having(
            (error) => error.details,
            'cleanup details',
            isA<Map>(),
          ),
        ),
      );
      expect(await store.localBooks(), isEmpty);
      expect(access.bytes[source.locator], 'bytes');
      expect(
        access.deleted,
        isEmpty,
        reason: 'changed or unknown copy must not be deleted',
      );
    },
  );

  test('failed cleanup reports operation and exact owned receipt', () async {
    final operation = transfer();
    access.beforeCopyReturn = operation.cancel;
    access.failDelete = true;
    await expectLater(
      library.importFiles(
        [access.addFile('source', 'book.txt', 'bytes')],
        transfer: operation,
        resolveConflict: unexpected,
      ),
      throwsA(
        isA<LibraryAccessFailure>().having(
          (error) => (error.details as Map)['files'],
          'owned files',
          hasLength(1),
        ),
      ),
    );
    expect(await store.localBooks(), isEmpty);
  });

  test(
    'load marks revoked access but an Android root I/O error keeps those facts',
    () async {
      final book = await import(access.addFile('source', 'book.txt', 'bytes'));
      access.rootFailure = LibraryAccessError.permission;
      await library.load();
      final root = library.managedRoot!;
      final stored = await store.bookById(book.id);
      expect(root.needsRelink, isTrue);
      expect(stored!.needsRelink, isTrue);
      access.rootFailure = null;
      access.rootFailures[first.locator] = LibraryAccessError.io;
      await library.load();
      expect(library.managedRoot, root);
      expect(await store.bookById(book.id), stored);
      access.rootFailures.clear();
      access.statFailures[book.path] = LibraryAccessError.io;
      await expectLater(
        library.load(),
        throwsA(accessError(LibraryAccessError.io)),
      );
      access.statFailures.clear();
      await library.load();
      expect((await store.bookById(book.id))!.needsRelink, isFalse);
    },
  );

  test('load still surfaces non-Android root I/O errors', () async {
    final apple = access.addRoot('Apple', kind: LibraryLocationKind.apple);
    await select(apple);
    access.rootFailures[apple.locator] = LibraryAccessError.io;
    await expectLater(
      library.load(),
      throwsA(accessError(LibraryAccessError.io)),
    );
  });

  test(
    'listing errors and unsupported membership do not trigger a copy fallback',
    () async {
      final source = access.addFile('source', 'book.txt', 'bytes');
      access.listFailure = LibraryAccessError.permission;
      await expectLater(
        import(source),
        throwsA(accessError(LibraryAccessError.permission)),
      );
      access.listFailure = null;
      access.membershipFailure = LibraryAccessError.unsupported;
      await expectLater(
        import(source),
        throwsA(accessError(LibraryAccessError.unsupported)),
      );
      expect(access.copyCount, 0);
      expect(await store.localBooks(), isEmpty);
    },
  );

  test(
    'opaque case-sensitive keys resolve against their own persisted grant',
    () async {
      final upper = await import(
        access.addFile('Doc:ABC', 'A.txt', 'upper', root: first),
      );
      final lower = await import(
        access.addFile('Doc:abc', 'a.txt', 'lower', root: first),
      );
      expect(upper.id, isNot(lower.id));
      expect((await library.fileReferenceOf(upper))!.key, 'Doc:ABC');
      final third = access.addRoot('External');
      final old = await external(
        'external',
        access.addFile('Doc:ABC', 'other.txt', 'external', root: third),
      );
      expect((await library.statBook(old))!.root!.identity, third.identity);
      expect((await library.statBook(upper))!.root!.identity, first.identity);
    },
  );

  test(
    'unknown timestamp persists null and never validates cached index',
    () async {
      final book = await import(access.addFile('source', 'book.txt', 'bytes'));
      await library.putFileIndex(
        book,
        encoding: 'UTF-8',
        codeUnitLength: 5,
        modifiedAt: null,
        anchors: [(byteOffset: 0, codeUnitOffset: 0, lineIndex: 0)],
      );
      final index = await library.fileIndex(book);
      expect(index.modifiedAt, isNull);
      expect(index.describes(null), isFalse);
      expect(index.describes(0), isFalse);
    },
  );

  test(
    'relocation keeps root/book identity and deletes only exact old copies on consent',
    () async {
      final a = await import(access.addFile('a', 'a.txt', 'a'));
      final b = await import(access.addFile('b', 'b.txt', 'b'));
      await library.updateOffset(a.id, 17);
      await store.setShelved(b.id, false);
      final group = await store.ensureGroup('group');
      await store.setBookGroups(a.id, [group.id]);
      await store.putSetting('font', '19', bookId: a.id);
      final unrelated = access.addFile(
        'unrelated',
        'leave.txt',
        'leave',
        root: first,
      );
      final externalRoot = access.addRoot('External');
      final externalBook = await external(
        'external',
        access.addFile('ext', 'ext.txt', 'ext', root: externalRoot),
      );
      final oldRootId = library.managedRoot!.id;
      final migration = await select(second);
      expect(migration.root.id, oldRootId);
      expect(migration.previousFiles, hasLength(2));
      expect(
        migration.previousFiles.every(
          (old) => old.file.root!.locator == first.locator,
        ),
        isTrue,
      );
      expect((await library.fileReferenceOf(a))!.root!.locator, second.locator);
      expect((await library.fileReferenceOf(b))!.root!.locator, second.locator);
      expect(
        (await library.fileReferenceOf(externalBook))!.root!.locator,
        externalRoot.locator,
      );
      expect((await store.progressOf(a.id))!.textOffset, 17);
      expect((await store.bookById(b.id))!.shelved, isFalse);
      expect((await store.groupsOf(a.id)).single.id, group.id);
      expect(await store.setting('font', bookId: a.id), '19');
      expect(access.deleted, isEmpty);
      await library.deletePreviousCopies(migration);
      expect(
        access.deleted.map((file) => file.locator),
        unorderedEquals(migration.previousFiles.map((old) => old.file.locator)),
      );
      expect(access.bytes[unrelated.locator], 'leave');
      expect(await library.statBook(a), isNotNull);
    },
  );

  test(
    'partial migration copy failure preserves old root, keys, and bytes',
    () async {
      final a = await import(access.addFile('a', 'a.txt', 'a'));
      final b = await import(access.addFile('b', 'b.txt', 'b'));
      final before = [
        await library.fileReferenceOf(a),
        await library.fileReferenceOf(b),
      ];
      access.failCopyNumber = access.copyCount + 2;
      await expectLater(
        select(second),
        throwsA(accessError(LibraryAccessError.io)),
      );
      expect(library.managedLocation!.locator, first.locator);
      expect((await library.fileReferenceOf(a))!.locator, before[0]!.locator);
      expect((await library.fileReferenceOf(b))!.locator, before[1]!.locator);
      expect(await access.list(second), isEmpty);
      expect(access.bytes[before[0]!.locator], 'a');
      expect(access.bytes[before[1]!.locator], 'b');
    },
  );

  test(
    'migration publication rollback preserves root grant and all books',
    () async {
      final a = await import(access.addFile('a', 'a.txt', 'a'));
      final b = await import(access.addFile('b', 'b.txt', 'b'));
      final oldRows = await store.localFilesOf(a.rootId);
      await store.db.customStatement(
        "CREATE TRIGGER fail_root_setting BEFORE INSERT ON settings WHEN NEW.key = 'local.managed_root' BEGIN SELECT RAISE(ABORT, 'injected migration'); END",
      );
      await expectLater(select(second), throwsA(anything));
      expect((await store.allLocalRoots()).single.locator, first.locator);
      expect(await store.localFilesOf(a.rootId), oldRows);
      expect(
        (await library.fileReferenceOf(b))!.root!.authorization,
        first.authorization,
      );
      expect(await access.list(second), isEmpty);
      await store.db.customStatement('DROP TRIGGER fail_root_setting');
    },
  );

  test('migration cancellation rolls back all successful copies', () async {
    final book = await import(access.addFile('a', 'a.txt', 'a'));
    final operation = transfer();
    access.beforeCopyReturn = operation.cancel;
    await expectLater(
      library.selectLocation(
        second,
        transfer: operation,
        resolveConflict: unexpected,
      ),
      throwsA(accessError(LibraryAccessError.cancelled)),
    );
    expect((await library.fileReferenceOf(book))!.root!.locator, first.locator);
    expect(await access.list(second), isEmpty);
  });

  test(
    'selecting a new Android tree does not read an unused old root',
    () async {
      final old = library.managedRoot!;
      // Untracked bytes are not part of the managed library and must not move.
      final unrelated = access.addFile(
        'untracked',
        'note.txt',
        'old',
        root: first,
      );
      final existing = access.addFile(
        'existing',
        'note.txt',
        'new',
        root: second,
      );
      final bytesBefore = Map.of(access.bytes);
      access.rootFailures[first.locator] = LibraryAccessError.io;
      final renamed = LibraryLocation(
        kind: second.kind,
        locator: second.locator,
        identity: first.identity,
        displayName: 'Untrusted picker identity',
      );
      access.inspectedRoots.clear();

      final migration = await select(renamed);

      expect(access.inspectedRoots, [second.locator]);
      expect(migration.previousFiles, isEmpty);
      expect(migration.root.id, old.id);
      expect(migration.root.identity, second.identity);
      expect(migration.root.locator, second.locator);
      expect(migration.root.authorization, second.authorization);
      expect(await store.setting(LocalLibrary.managedRootKey), old.id);
      expect(await store.setting(LocalLibrary.activeRootKey), old.id);
      expect(await store.allLocalRoots(), [migration.root]);
      expect(await store.localBooks(), isEmpty);
      expect(await store.localFilesOf(old.id), isEmpty);
      expect(access.copyCount, 0);
      expect(access.deleted, isEmpty);
      expect(access.bytes, bytesBefore);
      expect(access.bytes[unrelated.locator], 'old');
      expect(access.bytes[existing.locator], 'new');

      final reopened = LocalLibrary(store, access: access);
      await reopened.load();
      expect(reopened.managedLocation!.locator, second.locator);
    },
  );

  test('empty managed root checks a registered Android tree alias', () async {
    final old = library.managedRoot!;
    final selected = access.addRoot(
      'provider:primary:Third',
      locator: 'content://provider/tree/primary%3AThird',
    );
    final alias = access.addRoot(
      selected.identity,
      locator: 'content://provider/tree/primary:Third',
    );
    await store.putLocalRoot(
      LocalRootsCompanion.insert(
        id: 'registered-alias',
        displayName: alias.displayName,
        kind: const Value('android'),
        identity: const Value('stale-cache'),
        locator: Value(alias.locator),
      ),
    );
    access.rootFailures[alias.locator] = LibraryAccessError.io;
    final before = await store.allLocalRoots();
    access.inspectedRoots.clear();

    await expectLater(
      select(selected),
      throwsA(accessError(LibraryAccessError.io)),
    );
    expect(access.inspectedRoots, contains(alias.locator));
    expect(await store.allLocalRoots(), before);
    expect(await store.setting(LocalLibrary.managedRootKey), old.id);

    access.rootFailures[alias.locator] = LibraryAccessError.missing;
    await expectLater(
      select(selected),
      throwsA(accessError(LibraryAccessError.collision)),
    );
    expect(await store.allLocalRoots(), before);
    expect(await store.setting(LocalLibrary.managedRootKey), old.id);

    access.rootFailures.remove(alias.locator);
    final result = await select(selected);
    expect(result.root.id, 'registered-alias');
    expect(
      await store.setting(LocalLibrary.managedRootKey),
      'registered-alias',
    );
    expect(
      (await store.allLocalRoots()).map((root) => root.id),
      unorderedEquals([old.id, 'registered-alias']),
    );
    expect(access.copyCount, 0);
  });

  test(
    'empty current root with stale identity selects registered alias',
    () async {
      final old = library.managedRoot!;
      final oldTree = access.addRoot(
        'provider:primary:Old',
        locator: 'content://provider/tree/primary%3AOld',
      );
      final selected = access.addRoot(
        'provider:primary:Third',
        locator: 'content://provider/tree/primary%3AThird',
      );
      final alias = access.addRoot(
        selected.identity,
        locator: 'content://provider/tree/primary:Third',
      );
      await store.putLocalRoot(
        LocalRootsCompanion.insert(
          id: old.id,
          displayName: old.displayName,
          kind: const Value('android'),
          locator: Value(oldTree.locator),
          identity: Value(selected.identity),
        ),
      );
      await store.putLocalRoot(
        LocalRootsCompanion.insert(
          id: 'registered',
          displayName: alias.displayName,
          kind: const Value('android'),
          locator: Value(alias.locator),
          identity: Value(alias.identity),
        ),
      );
      access.inspectedRoots.clear();
      final result = await select(selected);
      expect(result.root.id, 'registered');
      expect(access.inspectedRoots, isNot(contains(oldTree.locator)));
      expect(
        (await store.allLocalRoots()).where(
          (r) => r.locator == selected.locator,
        ),
        hasLength(1),
      );
    },
  );

  test(
    'empty root ignores disproven stale identity on other registration',
    () async {
      final old = library.managedRoot!;
      final selected = access.addRoot(
        'provider:primary:Third',
        locator: 'content://provider/tree/primary%3AThird',
      );
      final other = access.addRoot(
        'other',
        locator: 'content://provider/tree/Other',
      );
      await store.putLocalRoot(
        LocalRootsCompanion.insert(
          id: 'other',
          displayName: other.displayName,
          kind: const Value('android'),
          locator: Value(other.locator),
          identity: Value(selected.identity),
        ),
      );
      access.inspectedRoots.clear();
      final result = await select(selected);
      expect(result.root.id, old.id);
      expect(access.inspectedRoots, [selected.locator]);
    },
  );

  test('empty root ignores unsupported non-tree registration', () async {
    final old = library.managedRoot!;
    final selected = access.addRoot(
      'provider:primary:Third',
      locator: 'content://provider/tree/primary%3AThird',
    );
    await store.putLocalRoot(
      LocalRootsCompanion.insert(
        id: 'retired',
        displayName: 'retired',
        kind: const Value('android'),
        locator: const Value('content://provider/document/retired'),
      ),
    );
    access.inspectedRoots.clear();
    final result = await select(selected);
    expect(result.root.id, old.id);
    expect(access.inspectedRoots, [selected.locator]);
  });

  test('empty root refuses multiple verified registered aliases', () async {
    final old = library.managedRoot!;
    final selected = access.addRoot(
      'provider:primary:Third',
      locator: 'content://provider/tree/primary%3AThird',
    );
    final alias = access.addRoot(
      selected.identity,
      locator: 'content://provider/tree/primary:Third',
    );
    for (final entry in [('one', selected), ('two', alias)]) {
      await store.putLocalRoot(
        LocalRootsCompanion.insert(
          id: entry.$1,
          displayName: entry.$2.displayName,
          kind: const Value('android'),
          locator: Value(entry.$2.locator),
          identity: Value(entry.$2.identity),
        ),
      );
    }
    final before = await store.allLocalRoots();
    await expectLater(
      select(selected),
      throwsA(accessError(LibraryAccessError.collision)),
    );
    expect(await store.allLocalRoots(), before);
    expect(await store.setting(LocalLibrary.managedRootKey), old.id);
  });

  test(
    'unknown current identity cannot bypass registered destination',
    () async {
      final old = library.managedRoot!;
      final selected = access.addRoot(
        'provider:primary:B',
        locator: 'content://provider/tree/primary%3AB',
      );
      final alias = access.addRoot(
        selected.identity,
        locator: 'content://provider/tree/primary:B',
      );
      const retired = 'content://provider/document/retired';
      await store.putLocalRoot(
        LocalRootsCompanion.insert(
          id: old.id,
          displayName: old.displayName,
          kind: const Value('android'),
          locator: const Value(retired),
          identity: Value(selected.identity),
        ),
      );
      await store.putLocalRoot(
        LocalRootsCompanion.insert(
          id: 'registered',
          displayName: alias.displayName,
          kind: const Value('android'),
          locator: Value(alias.locator),
          identity: Value(alias.identity),
        ),
      );
      access.rootFailures[retired] = LibraryAccessError.permission;
      access.inspectedRoots.clear();
      final result = await select(selected);
      expect(result.root.id, 'registered');
      expect(access.inspectedRoots, isNot(contains(retired)));
    },
  );

  test('registered tree with trailing slash uses its existing root', () async {
    final selected = access.addRoot(
      'provider:primary:B',
      locator: 'content://provider/tree/primary%3AB',
    );
    final alias = access.addRoot(
      selected.identity,
      locator: 'content://provider/tree/primary%3AB/',
    );
    await store.putLocalRoot(
      LocalRootsCompanion.insert(
        id: 'registered',
        displayName: alias.displayName,
        kind: const Value('android'),
        locator: Value(alias.locator),
        identity: Value(alias.identity),
      ),
    );
    final result = await select(selected);
    expect(result.root.id, 'registered');
  });

  test(
    'unresolved same-provider tree registration refuses without inspection',
    () async {
      final old = library.managedRoot!;
      final selected = access.addRoot(
        'provider:primary:B',
        locator: 'content://provider/tree/primary%3AB',
      );
      const unresolved = 'content://provider/tree/%FF';
      await store.putLocalRoot(
        LocalRootsCompanion.insert(
          id: 'unresolved',
          displayName: 'unresolved',
          kind: const Value('android'),
          locator: const Value(unresolved),
        ),
      );
      final before = await store.allLocalRoots();
      access.inspectedRoots.clear();
      await expectLater(
        select(selected),
        throwsA(accessError(LibraryAccessError.collision)),
      );
      expect(await store.allLocalRoots(), before);
      expect(await store.setting(LocalLibrary.managedRootKey), old.id);
      expect(access.inspectedRoots, [selected.locator]);
    },
  );

  test(
    'native unresolved atypical tree is not discarded by Dart normalization',
    () async {
      final old = library.managedRoot!;
      const raw = r'content://com.example.books/tree/B \%2E%2E';
      expect(Uri.parse(raw).path, '/tree/');
      final selected = access.addRoot(
        r'com.example.books:B \..',
        locator: 'content://com.example.books/tree/B%20%5C..',
      );
      final registered = access.addRoot(selected.identity, locator: raw);
      await store.putLocalRoot(
        LocalRootsCompanion.insert(
          id: 'registered',
          displayName: registered.displayName,
          kind: const Value('android'),
          locator: const Value(raw),
          identity: Value(registered.identity),
        ),
      );
      access.treeComparisons[(raw, selected.locator)] = null;
      final before = await store.allLocalRoots();
      access.inspectedRoots.clear();
      await expectLater(
        select(selected),
        throwsA(accessError(LibraryAccessError.collision)),
      );
      expect(await store.allLocalRoots(), before);
      expect(await store.setting(LocalLibrary.managedRootKey), old.id);
      expect(access.inspectedRoots, [selected.locator]);
    },
  );

  test(
    'unusable selected tree cannot bypass comparison by exact locator',
    () async {
      final selected = access.addRoot(
        'unresolved',
        locator: 'content://provider/tree/%FF',
      );
      await store.putLocalRoot(
        LocalRootsCompanion.insert(
          id: 'registered',
          displayName: selected.displayName,
          kind: const Value('android'),
          locator: Value(selected.locator),
        ),
      );
      final before = await store.allLocalRoots();
      access.inspectedRoots.clear();
      await expectLater(
        select(selected),
        throwsA(accessError(LibraryAccessError.collision)),
      );
      expect(await store.allLocalRoots(), before);
      expect(access.inspectedRoots, [selected.locator]);
    },
  );

  test('native positive atypical tree reuses its registration', () async {
    const raw = r'content://com.example.books/tree/B \%2E%2E';
    final selected = access.addRoot(
      r'com.example.books:B \..',
      locator: 'content://com.example.books/tree/B%20%5C..',
    );
    final registered = access.addRoot(selected.identity, locator: raw);
    await store.putLocalRoot(
      LocalRootsCompanion.insert(
        id: 'registered',
        displayName: registered.displayName,
        kind: const Value('android'),
        locator: const Value(raw),
        identity: Value(registered.identity),
      ),
    );
    access.treeComparisons[(raw, selected.locator)] = true;
    final result = await select(selected);
    expect(result.root.id, 'registered');
    expect(
      (await store.allLocalRoots()).where((r) => r.locator == selected.locator),
      hasLength(1),
    );
  });

  for (final association in ['current book', 'original book', 'unowned file']) {
    for (final failure in [
      LibraryAccessError.io,
      LibraryAccessError.missing,
      LibraryAccessError.permission,
    ]) {
      test(
        'an Android root is not replaced with $association after ${failure.name}',
        () async {
          final old = library.managedRoot!;
          final source = access.addFile(
            'opaque-old-id',
            'title.txt',
            'same bytes',
            root: first,
          );
          access.addFile(
            'opaque-new-id',
            'title.txt',
            'same bytes',
            root: second,
          );
          if (association == 'unowned file') {
            await store.putLocalFile(
              LocalFilesCompanion.insert(
                rootId: old.id,
                relativePath: source.key,
                locator: Value(source.locator),
                name: Value(source.name),
              ),
            );
            await store.putTextIndex(old.id, source.key, [
              (byteOffset: 0, codeUnitOffset: 0, lineIndex: 0),
            ]);
          } else {
            await store.putBook(
              BooksCompanion.insert(
                id: 'attached',
                title: 'Unrelated shelf title',
                kind: const Value('local'),
                shelved: const Value(false),
                rootId: association == 'current book'
                    ? Value(old.id)
                    : const Value.absent(),
                relativePath: association == 'current book'
                    ? Value(source.key)
                    : const Value.absent(),
                originalRootId: association == 'original book'
                    ? Value(old.id)
                    : const Value.absent(),
                originalRelativePath: association == 'original book'
                    ? Value(source.key)
                    : const Value.absent(),
              ),
            );
          }
          final booksBefore = await store.db.select(store.db.books).get();
          final filesBefore = await store.localFilesOf(old.id);
          final indexBefore = await store.textIndexOf(old.id, source.key);
          final bytesBefore = Map.of(access.bytes);
          access.rootFailures[first.locator] = failure;

          await expectLater(select(second), throwsA(accessError(failure)));

          expect(await store.allLocalRoots(), [old]);
          expect(await store.setting(LocalLibrary.managedRootKey), old.id);
          expect(await store.setting(LocalLibrary.activeRootKey), old.id);
          expect(await store.db.select(store.db.books).get(), booksBefore);
          expect(await store.localFilesOf(old.id), filesBefore);
          expect(await store.textIndexOf(old.id, source.key), indexBefore);
          expect(access.copyCount, 0);
          expect(access.deleted, isEmpty);
          expect(access.bytes, bytesBefore);
        },
      );
    }
  }

  for (final failure in [
    LibraryAccessError.io,
    LibraryAccessError.missing,
    LibraryAccessError.permission,
  ]) {
    test(
      'unavailable Android root (${failure.name}) needs explicit files',
      () async {
        final oldTree = access.addRoot(
          'provider:primary:Old',
          locator: 'content://provider/tree/primary%3AOld',
        );
        final newTree = access.addRoot(
          'provider:primary:Renamed',
          locator: 'content://provider/tree/primary%3ARenamed',
        );
        final old = (await select(oldTree)).root;
        final source = access.addFile(
          'primary:Old/a.txt',
          'a.txt',
          'same bytes',
          root: oldTree,
        );
        final book = await import(source);
        final picked = access.addFile(
          'primary:Renamed/stored.txt',
          'stored.txt',
          'same bytes',
          root: newTree,
        );
        access.rootFailures[oldTree.locator] = failure;
        await expectLater(
          select(newTree),
          throwsA(
            failure == LibraryAccessError.io
                ? isA<LibraryAccessFailure>()
                      .having((error) => error.code, 'code', failure)
                      .having(
                        (error) => error.message,
                        'diagnostic',
                        'Provider returned no metadata cursor',
                      )
                : accessError(failure),
          ),
        );
        final prompts = <String>[];
        final migration = await library.selectLocation(
          newTree,
          transfer: transfer(),
          resolveConflict: unexpected,
          resolveAndroidFile: (row) async {
            prompts.add(row.id);
            expect(await store.setting(LocalLibrary.managedRootKey), old.id);
            return picked;
          },
        );
        expect(prompts, [book.id]);
        expect(migration.previousFiles, isEmpty);
        expect(migration.root.id, isNot(old.id));
        expect(migration.root.identity, newTree.identity);
        expect((await library.fileReferenceOf(book))!.locator, picked.locator);
        expect(access.copyCount, 0);
        expect(access.deleted, isEmpty);
      },
    );
  }

  test(
    'Android picker fallback relinks the same document through a different tree',
    () async {
      const provider = 'com.android.externalstorage.documents';
      const key = 'primary:Books/Library/a.txt';
      final oldTree = access.addRoot(
        '$provider:primary:Books/Library',
        locator: 'content://$provider/tree/primary%3ABooks%2FLibrary',
      );
      final newTree = access.addRoot(
        '$provider:primary:Books',
        locator: 'content://$provider/tree/primary%3ABooks',
      );
      final old = (await select(oldTree)).root;
      final source = access.addFile(
        key,
        'a.txt',
        'reader text',
        root: oldTree,
        identity: '$provider:$key',
      );
      final book = await import(source);
      final member = access.addMembership(source, newTree);
      final picked = access.addFile(
        key,
        source.name,
        'reader text',
        identity: source.identity,
        locator: 'content://$provider/document/${Uri.encodeComponent(key)}',
      );
      final historical = await external(
        'historical-book',
        access.addFile('other', 'other.txt', 'other text', root: second),
      );
      await store.putBook(
        BooksCompanion(
          id: Value(historical.id),
          title: Value(historical.title),
          originalRootId: Value(old.id),
          originalRelativePath: const Value(key),
        ),
      );
      final historicalBefore = await store.bookById(historical.id);
      access.rootFailures[oldTree.locator] = LibraryAccessError.io;
      access.inspectedRoots.clear();

      final result = await library.selectLocation(
        newTree,
        transfer: transfer(),
        resolveConflict: unexpected,
        resolveAndroidFile: (row) async {
          expect(row.id, book.id);
          return picked;
        },
      );

      expect(access.inspectedRoots.where((uri) => uri == oldTree.locator), [
        oldTree.locator,
      ]);
      expect(result.root.id, isNot(old.id));
      expect(result.root.locator, newTree.locator);
      expect((await library.fileReferenceOf(book))!.locator, member.locator);
      expect(await store.localBookByOriginalKey(old.id, key), historicalBefore);
    },
  );

  group('Android picker fallback', () {
    late LocalRoot old;
    late LibraryLocation oldTree;
    late LibraryLocation renamed;
    late List<LocalBook> books;
    late List<LibraryFileReference> members;
    late List<LibraryFileReference> picks;
    late LibraryFileReference retained;

    setUp(() async {
      oldTree = access.addRoot(
        'provider:primary:Old',
        locator: 'content://provider/tree/primary%3AOld',
      );
      renamed = access.addRoot(
        'provider:primary:Renamed',
        locator: 'content://provider/tree/primary%3ARenamed',
      );
      old = (await select(oldTree)).root;
      retained = access.addFile(
        'primary:Old/original.txt',
        'original.txt',
        'unassociated bytes',
        root: oldTree,
      );
      await store.putLocalFile(
        LocalFilesCompanion.insert(
          rootId: old.id,
          relativePath: retained.key,
          name: Value(retained.name),
          locator: Value(retained.locator),
        ),
      );
      const anchor = (byteOffset: 0, codeUnitOffset: 0, lineIndex: 0);
      await store.putTextIndex(old.id, retained.key, [anchor]);
      final group = await store.ensureGroup('Local fiction');
      await store.putSetting('font', '18');
      books = [];
      members = [];
      picks = [];
      for (final name in ['first.txt', 'second.md']) {
        // Equal bytes but distinct book records and physical documents.
        final book = await import(
          access.addFile(
            'primary:Old/$name',
            name,
            'reader text',
            root: oldTree,
          ),
        );
        books.add(book);
        await library.putFileIndex(
          book,
          encoding: 'gbk',
          codeUnitLength: 11,
          modifiedAt: 100,
          anchors: [anchor],
        );
        await store.putBook(
          BooksCompanion(
            id: Value(book.id),
            title: Value('Stored title for $name'),
            author: const Value('Stored author'),
            raw: const Value('{"kept":true}'),
            originalRootId: name == 'first.txt'
                ? Value(old.id)
                : const Value.absent(),
            originalRelativePath: name == 'first.txt'
                ? Value(retained.key)
                : const Value.absent(),
          ),
        );
        await store.putProgress(
          ProgressCompanion(
            bookId: Value(book.id),
            textOffset: const Value(5),
            lineIndex: const Value(2),
            offsetInLine: const Value(3),
            textLength: const Value(11),
            chapterKey: const Value('local:one'),
            chapterIndex: const Value(1),
            anchor: const Value('reader text'),
            updatedAt: const Value(17),
          ),
        );
        await store.putSetting('font', '22', bookId: book.id);
        await store.setBookGroups(book.id, [group.id]);
        await library.setNeedsRelink(book, true);

        final key = 'provider-opaque:Renamed/different-$name';
        final member = access.addFile(
          key,
          'different-$name',
          'reader text',
          root: renamed,
          identity: 'provider:$key',
        );
        members.add(member);
        picks.add(
          access.addFile(
            key,
            member.name,
            'reader text',
            identity: member.identity,
            locator: 'content://provider/document/${Uri.encodeComponent(key)}',
          ),
        );
      }
      await store.setShelved(books.last.id, false);
    });

    Future<List<Map<String, Object?>>> rows(String table) async => [
      for (final row
          in await store.db
              .customSelect('SELECT * FROM $table ORDER BY rowid')
              .get())
        row.data,
    ];
    Future<Map<String, List<Map<String, Object?>>>> snapshot() async => {
      for (final table in [
        'books',
        'local_roots',
        'local_files',
        'text_index',
        'progress',
        'groups',
        'book_groups',
        'settings',
      ])
        table: await rows(table),
    };
    Future<LibraryMigrationResult> reconnect(
      AndroidLibraryFileResolver resolveFile,
    ) => library.selectLocation(
      renamed,
      transfer: transfer(),
      resolveConflict: unexpected,
      resolveAndroidFile: resolveFile,
    );

    test(
      'unresolved registered tree blocks recovery without inspecting it',
      () async {
        const unresolved = 'content://provider/tree/%FF';
        await store.putLocalRoot(
          LocalRootsCompanion.insert(
            id: 'unresolved',
            displayName: 'unresolved',
            kind: const Value('android'),
            locator: const Value(unresolved),
          ),
        );
        final before = await snapshot();
        access.rootFailures[oldTree.locator] = LibraryAccessError.io;
        access.inspectedRoots.clear();
        await expectLater(
          reconnect(
            (book) async => picks[books.indexWhere((b) => b.id == book.id)],
          ),
          throwsA(accessError(LibraryAccessError.collision)),
        );
        expect(await snapshot(), before);
        expect(access.inspectedRoots, isNot(contains(unresolved)));
      },
    );

    for (final viaStoredLocator in [false, true]) {
      test(
        'rejects another moving book’s document by ${viaStoredLocator ? 'stored URI' : 'current key'}',
        () async {
          final first = (await library.fileReferenceOf(books.first))!;
          final LibraryFileReference secondPick;
          if (viaStoredLocator) {
            await store.putLocalFile(
              LocalFilesCompanion(
                rootId: Value(old.id),
                relativePath: Value(first.key),
                locator: Value(
                  '${oldTree.locator}/document/${Uri.encodeComponent(members.last.key)}',
                ),
              ),
            );
            secondPick = picks.last;
          } else {
            final source = access.addFile(
              first.key,
              first.name,
              'reader text',
              root: oldTree,
              identity: 'provider:${first.key}',
            );
            secondPick = access.addMembership(source, renamed);
          }
          final before = await snapshot();
          access.rootFailures[oldTree.locator] = LibraryAccessError.io;

          await expectLater(
            reconnect(
              (book) async =>
                  book.id == books.first.id ? picks.first : secondPick,
            ),
            throwsA(
              accessError(
                viaStoredLocator
                    ? LibraryAccessError.collision
                    : LibraryAccessError.io,
              ),
            ),
          );

          expect(await snapshot(), before);
        },
      );
    }

    test(
      'publishes canonical keys together, retaining metadata and reopening past the old I/O error',
      () async {
        final before = await snapshot();
        final files = await store.localFilesOf(old.id);
        final oldBooks = await store.localBooks();
        final bytesBefore = Map.of(access.bytes);
        final chosen = <String>[];
        access.rootFailures[oldTree.locator] = LibraryAccessError.io;

        final result = await reconnect((book) async {
          expect(
            await snapshot(),
            before,
            reason: 'No SQL publication while choosing each file',
          );
          chosen.add(book.id);
          return picks[books.indexWhere((old) => old.id == book.id)];
        });

        expect(chosen, hasLength(2));
        expect(chosen, unorderedEquals(books.map((book) => book.id)));
        final id = result.root.id;
        expect(id, isNot(old.id));
        expect(result.previousFiles, isEmpty);
        expect(await store.setting(LocalLibrary.managedRootKey), id);
        expect(await store.setting(LocalLibrary.activeRootKey), id);
        expect(await store.allLocalRoots(), contains(old));
        final retainedRecord = files.singleWhere(
          (file) => file.relativePath == retained.key,
        );
        expect(await store.localFilesOf(old.id), [retainedRecord]);
        expect(await store.textIndexOf(old.id, retained.key), hasLength(1));
        expect(
          (await store.localBookByOriginalKey(old.id, retained.key))!.id,
          books.first.id,
        );
        for (var index = 0; index < books.length; index++) {
          final book = oldBooks.singleWhere(
            (book) => book.id == books[index].id,
          );
          final member = members[index];
          expect(
            await store.bookById(book.id),
            book.copyWith(
              rootId: Value(id),
              relativePath: Value(member.key),
              needsRelink: false,
            ),
          );
          final previous = files.singleWhere((file) => file.bookId == book.id);
          expect(
            await store.localFile(id, member.key),
            previous.copyWith(
              rootId: id,
              relativePath: member.key,
              locator: Value(member.locator),
              name: Value(member.name),
              textLength: const Value(null),
              modifiedAt: const Value(null),
              needsRelink: false,
            ),
          );
          expect(
            await store.textIndexOf(old.id, previous.relativePath),
            isEmpty,
          );
          final current = library.books.singleWhere((row) => row.id == book.id);
          final invalidated = await library.fileIndex(current);
          expect(invalidated.anchors, isEmpty);
          expect(invalidated.textLength, isNull);
        }
        expect((await store.shelf(kind: 'local')).map((book) => book.id), [
          books.first.id,
        ]);
        for (final table in ['progress', 'groups', 'book_groups']) {
          expect(await rows(table), before[table]);
        }
        expect(
          (await rows('settings')).where((row) => row['key'] == 'font'),
          before['settings']!.where((row) => row['key'] == 'font'),
        );
        expect(access.copyCount, 0);
        expect(access.deleted, isEmpty);
        expect(access.bytes, bytesBefore);

        store = await space.reopen();
        final reopened = LocalLibrary(store, access: access);
        await reopened.load();
        expect(reopened.managedRoot!.id, id);
        expect(await store.allLocalRoots(), contains(old));
        expect(await store.localFile(old.id, retained.key), retainedRecord);
        for (var index = 0; index < books.length; index++) {
          final file = await reopened.statBook(books[index]);
          expect(file!.locator, members[index].locator);
          expect(
            (await access.fingerprint(file)).sha256,
            files.singleWhere((row) => row.bookId == books[index].id).sha256,
          );
        }
        expect(await rows('progress'), before['progress']);
      },
    );

    test(
      'normal relocation does not inspect the retained different Android tree',
      () async {
        access.rootFailures[oldTree.locator] = LibraryAccessError.io;
        final recovered = await reconnect(
          (book) async => picks[books.indexWhere((row) => row.id == book.id)],
        );
        final third = access.addRoot(
          'provider:primary:Third',
          locator: 'content://provider/tree/primary%3AThird',
        );
        access.inspectedRoots.clear();

        final moved = await select(third);

        expect(moved.root.id, recovered.root.id);
        expect(moved.root.locator, third.locator);
        expect(
          moved.previousFiles.map((file) => file.file.locator),
          unorderedEquals(members.map((file) => file.locator)),
        );
        expect(await store.allLocalRoots(), contains(old));
        expect(access.inspectedRoots, isNot(contains(oldTree.locator)));
        await library.deletePreviousCopies(moved);
        expect(
          access.deleted.map((file) => file.locator),
          unorderedEquals(members.map((file) => file.locator)),
        );
        expect(access.inspectedRoots, isNot(contains(oldTree.locator)));
        expect(access.bytes[retained.locator], 'unassociated bytes');
      },
    );

    for (final retainedShape in ['matching', 'unknown', 'mismatched key']) {
      test(
        'previous-copy cleanup verifies a stale $retainedShape retained document',
        () async {
          access.rootFailures[oldTree.locator] = LibraryAccessError.io;
          await reconnect(
            (book) async => picks[books.indexWhere((row) => row.id == book.id)],
          );
          final third = access.addRoot(
            'provider:primary:Third',
            locator: 'content://provider/tree/primary%3AThird',
          );
          final moved = await select(third);
          final file = members.first;
          await store.putLocalFile(
            LocalFilesCompanion.insert(
              rootId: old.id,
              relativePath: retainedShape == 'matching' ? file.key : 'unproven',
              locator: Value(switch (retainedShape) {
                'matching' =>
                  '${oldTree.locator}/document/${Uri.encodeComponent(file.key)}',
                'mismatched key' => retained.locator,
                _ => 'content://provider/unfamiliar',
              }),
            ),
          );
          final before = Map.of(access.bytes);
          await expectLater(
            library.deletePreviousCopies(moved),
            throwsA(accessError(LibraryAccessError.io)),
          );
          expect(access.deleted, isEmpty);
          expect(access.bytes, before);
        },
      );
    }

    for (final change in ['overwritten', 'removed']) {
      test(
        'a first choice $change while the next picker is open is not published',
        () async {
          final before = await snapshot();
          final bytesBefore = Map.of(access.bytes);
          access.rootFailures[oldTree.locator] = LibraryAccessError.io;
          final chosen = <String>[];
          await expectLater(
            reconnect((book) async {
              chosen.add(book.id);
              if (book.id == books.first.id) return picks.first;
              for (final file in [members.first, picks.first]) {
                if (change == 'removed') {
                  access.bytes.remove(file.locator);
                  bytesBefore.remove(file.locator);
                } else {
                  access.bytes[file.locator] = 'edited by provider user';
                  bytesBefore[file.locator] = 'edited by provider user';
                }
              }
              return picks.last;
            }),
            throwsA(accessError(LibraryAccessError.verification)),
          );
          expect(chosen, books.map((book) => book.id));
          expect(await snapshot(), before);
          expect(access.bytes, bytesBefore);
          expect(access.copyCount, 0);
          expect(access.deleted, isEmpty);
        },
      );
    }

    for (final alias in [false, true]) {
      for (final state in [
        'unrelated current book',
        'another book original key',
        'dormant file',
      ]) {
        test(
          'registered ${alias ? 'alias' : 'destination'} refuses $state without changing files or SQL',
          () async {
            final registered = alias
                ? access.addRoot(
                    renamed.identity,
                    locator: 'content://provider/tree/primary:Renamed',
                  )
                : renamed;
            await store.putLocalRoot(
              LocalRootsCompanion.insert(
                id: 'registered-destination',
                displayName: registered.displayName,
                kind: const Value('android'),
                locator: Value(registered.locator),
                identity: Value(alias ? 'stale-cache' : registered.identity),
              ),
            );
            switch (state) {
              case 'unrelated current book':
                final other = access.addFile(
                  'provider-opaque:Renamed/other.txt',
                  'other.txt',
                  'other text',
                  root: registered,
                );
                await store.putBook(
                  BooksCompanion.insert(
                    id: 'external-on-target',
                    title: 'Do not adopt',
                    kind: const Value('local'),
                    rootId: const Value('registered-destination'),
                    relativePath: Value(other.key),
                  ),
                );
                break;
              case 'another book original key':
                await store.putBook(
                  BooksCompanion(
                    id: Value(books.last.id),
                    title: Value(books.last.title),
                    originalRootId: const Value('registered-destination'),
                    originalRelativePath: Value(members.first.key),
                  ),
                );
                break;
              case 'dormant file':
                await store.putLocalFile(
                  LocalFilesCompanion.insert(
                    rootId: 'registered-destination',
                    relativePath: members.first.key,
                    locator: Value(
                      '${registered.locator}/document/${Uri.encodeComponent(members.first.key)}',
                    ),
                  ),
                );
            }
            final before = await snapshot();
            final bytesBefore = Map.of(access.bytes);
            access.rootFailures[oldTree.locator] = LibraryAccessError.io;
            await expectLater(
              reconnect(
                (book) async =>
                    picks[books.indexWhere((row) => row.id == book.id)],
              ),
              throwsA(accessError(LibraryAccessError.collision)),
            );
            expect(await snapshot(), before);
            expect(access.bytes, bytesBefore);
            expect(access.copyCount, 0);
            expect(access.deleted, isEmpty);
          },
        );
      }
    }

    test(
      'a safe registered alias keeps its own ID and unrelated historic references',
      () async {
        final alias = access.addRoot(
          renamed.identity,
          locator: 'content://provider/tree/primary:Renamed',
        );
        const id = 'registered-destination';
        await store.putLocalRoot(
          LocalRootsCompanion.insert(
            id: id,
            displayName: alias.displayName,
            kind: const Value('android'),
            locator: Value(alias.locator),
            identity: const Value('stale-cache'),
          ),
        );
        final dormant = access.addFile(
          'provider-opaque:Renamed/other.txt',
          'other.txt',
          'other text',
          root: alias,
        );
        final retainedRow = await store.putLocalFile(
          LocalFilesCompanion.insert(
            rootId: id,
            relativePath: dormant.key,
            locator: Value(dormant.locator),
          ),
        );
        for (final (book, key) in [
          (books.first, members.first.key),
          (books.last, dormant.key),
        ]) {
          await store.putBook(
            BooksCompanion(
              id: Value(book.id),
              title: Value(book.title),
              originalRootId: const Value(id),
              originalRelativePath: Value(key),
            ),
          );
        }
        access.rootFailures[oldTree.locator] = LibraryAccessError.io;

        final recovered = await reconnect(
          (book) async => picks[books.indexWhere((row) => row.id == book.id)],
        );

        expect(recovered.root.id, id);
        expect(recovered.root.locator, renamed.locator);
        expect(
          await store.allLocalRoots(),
          unorderedEquals([old, recovered.root]),
        );
        expect(await store.localFile(id, dormant.key), retainedRow);
        expect(
          (await store.localBookByOriginalKey(id, members.first.key))!.id,
          books.first.id,
        );
        expect(
          (await store.localBookByOriginalKey(id, dormant.key))!.id,
          books.last.id,
        );
        expect(access.bytes[dormant.locator], 'other text');
      },
    );

    for (final conflict in [
      'two registrations',
      'cross-tree dormant URI',
      'provider-scoped dormant key',
    ]) {
      test('recovery refuses $conflict without creating an alias root', () async {
        final file = members.first;
        final alias = access.addRoot(
          renamed.identity,
          locator: 'content://provider/tree/primary:Renamed',
        );
        final parent = access.addRoot(
          'provider:primary',
          locator: 'content://provider/tree/primary',
        );
        for (final (id, location)
            in (conflict == 'two registrations'
                ? [('one', renamed), ('two', alias)]
                : [('parent', parent)])) {
          await store.putLocalRoot(
            LocalRootsCompanion.insert(
              id: id,
              displayName: location.displayName,
              kind: const Value('android'),
              locator: Value(location.locator),
              identity: Value(location.identity),
            ),
          );
        }
        if (conflict != 'two registrations') {
          await store.putLocalFile(
            LocalFilesCompanion.insert(
              rootId: 'parent',
              relativePath: file.key,
              locator: conflict == 'cross-tree dormant URI'
                  ? Value(
                      '${parent.locator}/document/${Uri.encodeComponent(file.key)}',
                    )
                  : const Value.absent(),
            ),
          );
        }
        access.rootFailures[oldTree.locator] = LibraryAccessError.io;
        final before = await snapshot();
        final bytesBefore = Map.of(access.bytes);

        await expectLater(
          reconnect(
            (book) async => picks[books.indexWhere((row) => row.id == book.id)],
          ),
          throwsA(accessError(LibraryAccessError.collision)),
        );

        expect(await snapshot(), before);
        expect(access.bytes, bytesBefore);
        expect(access.copyCount, 0);
        expect(access.deleted, isEmpty);
      });
    }

    test(
      'normal relocation still checks a same-tree URI alias despite a stale cached identity',
      () async {
        access.rootFailures[oldTree.locator] = LibraryAccessError.io;
        await reconnect(
          (book) async => picks[books.indexWhere((row) => row.id == book.id)],
        );
        final third = access.addRoot(
          'provider:primary:Third',
          locator: 'content://provider/tree/primary%3AThird',
        );
        final alias = access.addRoot(
          third.identity,
          locator: 'content://provider/tree/primary:Third',
        );
        await store.putLocalRoot(
          LocalRootsCompanion.insert(
            id: 'same-tree-alias',
            displayName: alias.displayName,
            kind: const Value('android'),
            identity: const Value('stale-cache'),
            locator: Value(alias.locator),
          ),
        );
        access.rootFailures[alias.locator] = LibraryAccessError.io;
        final before = await snapshot();
        access.inspectedRoots.clear();

        await expectLater(
          select(third),
          throwsA(accessError(LibraryAccessError.io)),
        );

        expect(access.inspectedRoots, contains(alias.locator));
        expect(access.inspectedRoots, isNot(contains(oldTree.locator)));
        expect(await snapshot(), before);
        expect(access.copyCount, 0);
      },
    );

    test(
      'cancellation during SQL publication rolls back all verified files',
      () async {
        final before = await snapshot();
        final bytesBefore = Map.of(access.bytes);
        access.rootFailures[oldTree.locator] = LibraryAccessError.io;
        final publishingStore = GateableSpaceStore(database: store.db);
        final publishingLibrary = LocalLibrary(publishingStore, access: access);
        final operation = transfer();
        publishingStore.afterBookWrite = () => unawaited(operation.cancel());

        await expectLater(
          publishingLibrary.selectLocation(
            renamed,
            transfer: operation,
            resolveConflict: unexpected,
            resolveAndroidFile: (book) async =>
                picks[books.indexWhere((row) => row.id == book.id)],
          ),
          throwsA(accessError(LibraryAccessError.cancelled)),
        );
        expect(operation.cancelled, isTrue);
        expect(await snapshot(), before);
        expect(access.bytes, bytesBefore);
        expect(access.copyCount, 0);
        expect(access.deleted, isEmpty);
      },
    );

    for (final scenario in [
      ('explicit cancel after one accepted file', LibraryAccessError.cancelled),
      ('same-named wrong bytes', LibraryAccessError.verification),
      ('equal bytes outside the tree', LibraryAccessError.verification),
      (
        'different URI aliases to the same document',
        LibraryAccessError.collision,
      ),
      ('target owned under another root URI', LibraryAccessError.collision),
      ('no recorded hash', LibraryAccessError.verification),
    ]) {
      test('${scenario.$1} preserves the entire prior library', () async {
        LibraryFileReference? secondPick = picks.last;
        switch (scenario.$1) {
          case 'explicit cancel after one accepted file':
            secondPick = null;
          case 'same-named wrong bytes':
            access.bytes[members.last.locator] = 'wrong bytes';
            access.bytes[picks.last.locator] = 'wrong bytes';
          case 'equal bytes outside the tree':
            secondPick = access.addFile(
              'primary:Outside/different-second.md',
              members.last.name,
              'reader text',
              locator:
                  'content://provider/document/primary%3AOutside%2Fdifferent-second.md',
              identity: 'provider:primary:Outside/different-second.md',
            );
          case 'different URI aliases to the same document':
            secondPick = members.first;
          case 'target owned under another root URI':
            final overlapping = access.addRoot(
              'provider:primary',
              locator: 'content://provider/tree/primary',
            );
            await external(
              'another-owner',
              access.addMembership(members.last, overlapping),
            );
          case 'no recorded hash':
            await store.putLocalFile(
              LocalFilesCompanion(
                rootId: Value(old.id),
                relativePath: Value(books.last.relativePath!),
                sha256: const Value(null),
              ),
            );
        }
        final before = await snapshot();
        final bytesBefore = Map.of(access.bytes);
        access.rootFailures[oldTree.locator] = LibraryAccessError.io;
        final prompts = <String>[];

        await expectLater(
          reconnect((book) async {
            expect(await snapshot(), before);
            prompts.add(book.id);
            return book.id == books.first.id ? picks.first : secondPick;
          }),
          throwsA(accessError(scenario.$2)),
        );

        expect(
          prompts,
          scenario.$1 == 'no recorded hash'
              ? [books.first.id]
              : books.map((book) => book.id),
        );
        expect(library.managedRoot, old);
        expect(await snapshot(), before);
        expect(access.bytes, bytesBefore);
        expect(access.copyCount, 0);
        expect(access.deleted, isEmpty);
      });
    }
  });

  test(
    'an unused Android root survives a failed new-tree inspection',
    () async {
      final old = library.managedRoot!;
      access.rootFailures[first.locator] = LibraryAccessError.io;
      access.rootFailures[second.locator] = LibraryAccessError.permission;
      access.inspectedRoots.clear();

      await expectLater(
        select(second),
        throwsA(accessError(LibraryAccessError.permission)),
      );

      expect(access.inspectedRoots, [second.locator]);
      expect(await store.allLocalRoots(), [old]);
      expect(await store.setting(LocalLibrary.managedRootKey), old.id);
      expect(await store.setting(LocalLibrary.activeRootKey), old.id);
    },
  );

  test(
    'same-root renewal uses inspected identity and persists refreshed authorization',
    () async {
      final book = await import(access.addFile('a', 'a.txt', 'a'));
      await library.setNeedsRelink(book, true);
      final id = library.managedRoot!.id;
      final renewed = access.addRoot('First', authorization: 'renewed');
      final claimed = LibraryLocation(
        kind: first.kind,
        locator: first.locator,
        identity: 'untrusted claim',
        displayName: 'untrusted display',
        authorization: 'stale',
      );
      final migration = await select(claimed);
      expect(migration.previousFiles, isEmpty);
      expect(migration.root.id, id);
      expect((await store.bookById(book.id))!.needsRelink, isFalse);
      expect(migration.root.authorization, 'renewed');
      expect(migration.root.identity, renewed.identity);
      expect(
        (await library.fileReferenceOf(book))!.root!.authorization,
        'renewed',
      );
      expect(access.copyCount, 1);
    },
  );

  test(
    'a different locator for the same Android tree still uses renewal',
    () async {
      final old = library.managedRoot!;
      final alias = access.addRoot(
        first.identity,
        locator: 'tree:First-alias',
        authorization: 'renewed',
      );
      access.rootFailures[first.locator] = LibraryAccessError.io;
      access.inspectedRoots.clear();

      await expectLater(
        select(alias),
        throwsA(accessError(LibraryAccessError.io)),
      );

      expect(access.inspectedRoots, [alias.locator, first.locator]);
      expect(await store.allLocalRoots(), [old]);
      access.rootFailures.remove(first.locator);
      final migration = await select(alias);
      expect(migration.root.id, old.id);
      expect(migration.root.locator, alias.locator);
      expect(migration.root.authorization, alias.authorization);
      expect(migration.previousFiles, isEmpty);
    },
  );

  test('claimed same identity for another directory still migrates', () async {
    final book = await import(access.addFile('a', 'a.txt', 'a'));
    final claimed = LibraryLocation(
      kind: second.kind,
      locator: second.locator,
      identity: first.identity,
      displayName: first.displayName,
    );
    final migration = await select(claimed);
    expect(migration.previousFiles, hasLength(1));
    expect(
      (await library.fileReferenceOf(book))!.root!.identity,
      second.identity,
    );
    expect(access.copyCount, 2);
  });

  test(
    'changed previous copy prevents all cleanup and current files are guarded',
    () async {
      await import(access.addFile('a', 'a.txt', 'a'));
      final migration = await select(second);
      final previous = migration.previousFiles.single;
      access.bytes[previous.file.locator] = 'changed';
      await expectLater(
        library.deletePreviousCopies(migration),
        throwsA(accessError(LibraryAccessError.verification)),
      );
      expect(access.deleted, isEmpty);
      final otherInstance = LocalLibrary(store, access: access);
      await expectLater(
        otherInstance.deletePreviousCopies(migration),
        throwsA(accessError(LibraryAccessError.permission)),
      );
      expect(access.deleted, isEmpty);
    },
  );

  test(
    'A to B to A rejects an earlier cleanup result targeting a current file',
    () async {
      final book = await import(access.addFile('a', 'a.txt', 'a'));
      final firstMigration = await select(second);
      await select(first);
      expect((await library.fileReferenceOf(book))!.locator, book.path);
      await expectLater(
        library.deletePreviousCopies(firstMigration),
        throwsA(accessError(LibraryAccessError.permission)),
      );
      expect(access.deleted, isEmpty);
    },
  );

  test(
    'shelf removal is IO-free and explicit deletion is limited to managed canonical file',
    () async {
      final source = access.addFile('a', 'a.txt', 'a');
      final book = await import(source);
      final externalRoot = access.addRoot('External');
      final old = await external(
        'external',
        access.addFile('ext', 'ext.txt', 'ext', root: externalRoot),
      );
      await store.setShelved(book.id, false);
      expect(access.deleted, isEmpty);
      await expectLater(
        library.deleteBookFile(old.id),
        throwsA(accessError(LibraryAccessError.permission)),
      );
      await library.deleteBookFile(book.id);
      expect(access.deleted.single.locator, book.path);
      expect(access.bytes[source.locator], 'a');
      expect((await store.bookById(book.id))!.needsRelink, isTrue);
      expect(
        (await store.localFile(book.rootId, book.relativePath!))!.needsRelink,
        isTrue,
      );
    },
  );

  test(
    'adoption preserves ID metadata progress and original correlation through relocation/update',
    () async {
      final externalRoot = access.addRoot('External');
      final source = access.addFile(
        'Ext:BOOK',
        'book.txt',
        'old',
        root: externalRoot,
      );
      final book = await external('adopt-me', source);
      await library.updateOffset(book.id, 72);
      final group = await store.ensureGroup('adopted');
      await store.setBookGroups(book.id, [group.id]);
      await store.putSetting('font', '20', bookId: book.id);
      final adopted = (await library.adoptBooks(
        [book.id],
        transfer: transfer(),
        resolveConflict: unexpected,
      )).single;
      expect(adopted.id, book.id);
      expect(adopted.title, 'Preserved title');
      expect(
        (await store.localBookByOriginalKey(
          externalRoot.identity,
          source.key,
        ))!.id,
        book.id,
      );
      expect(await store.localBook(externalRoot.identity, source.key), isNull);
      await select(second);
      final updated = await import(
        access.addFile('new', 'book.txt', 'new'),
        resolve: update,
      );
      expect(updated.id, book.id);
      expect(
        (await store.localBookByOriginalKey(
          externalRoot.identity,
          source.key,
        ))!.id,
        book.id,
      );
      expect((await store.progressOf(book.id))!.textOffset, 72);
      expect((await store.groupsOf(book.id)).single.id, group.id);
      expect(await store.setting('font', bookId: book.id), '20');
      expect(access.bytes[source.locator], 'old');
    },
  );

  for (final content in ['same', 'different']) {
    test(
      'adoption of $content bytes cannot merge another book identity',
      () async {
        final destinationBook = await import(
          access.addFile('managed', 'book.txt', 'same'),
        );
        final externalRoot = access.addRoot('External');
        final source = access.addFile(
          'ext',
          'book.txt',
          content,
          root: externalRoot,
        );
        final old = await external('adopt-me', source);
        final copiesBefore = access.copyCount;
        await expectLater(
          library.adoptBooks(
            [old.id],
            transfer: transfer(),
            resolveConflict: (conflict) async {
              expect(conflict.canUpdate, isFalse);
              expect(conflict.incomingBookId, old.id);
              expect(conflict.existingBookId, destinationBook.id);
              return LibraryConflictChoice.update;
            },
          ),
          throwsA(accessError(LibraryAccessError.collision)),
        );
        expect(access.copyCount, copiesBefore);
        final adopted = (await library.adoptBooks(
          [old.id],
          transfer: transfer(),
          resolveConflict: keepBoth,
        )).single;
        expect(adopted.id, old.id);
        expect(adopted.path, isNot(destinationBook.path));
        expect(
          (await store.bookById(destinationBook.id))!.relativePath,
          destinationBook.relativePath,
        );
        expect(await store.localBooks(), hasLength(2));
        expect(access.bytes[source.locator], content);
      },
    );
  }

  test(
    'unresolved empty/relative legacy roots never reach IO or automatic adoption',
    () async {
      for (final display in ['', 'relative-folder']) {
        final id = 'legacy-$display';
        await store.putLocalRoot(
          LocalRootsCompanion.insert(id: id, displayName: display),
        );
        await store.putBook(
          BooksCompanion.insert(
            id: id,
            title: id,
            kind: const Value('local'),
            rootId: Value(id),
            relativePath: const Value('book.txt'),
          ),
        );
      }
      await library.load();
      for (final book in library.books) {
        expect(book.path, isEmpty);
        expect(await library.fileReferenceOf(book), isNull);
        expect(await library.statBook(book), isNull);
        expect((await store.bookById(book.id))!.needsRelink, isTrue);
      }
      expect(
        await library.adoptBooks(
          library.books.map((book) => book.id),
          transfer: transfer(),
          resolveConflict: unexpected,
        ),
        isEmpty,
      );
      expect(access.copyCount, 0);
    },
  );

  Future<({LocalBook a, LibraryFileReference retained})> retainedCopy() async {
    access.renameCopies = true;
    final a = await import(access.addFile('a', 'book.txt', 'old'));
    final retained = (await library.fileReferenceOf(a))!;
    await import(access.addFile('new-a', 'book.txt', 'new'), resolve: update);
    await library.updateOffset(a.id, 19);
    return (a: a, retained: retained);
  }

  // Seed the already-reachable state directly: fixing new admission must not
  // prevent these tests from exercising an existing B with A's original key.
  Future<({LocalBook a, LocalBook b, LibraryFileReference retained})>
  existingRetainedBook() async {
    final fixture = await retainedCopy();
    final rootId = fixture.a.rootId;
    final retained = fixture.retained;
    await store.putBook(
      BooksCompanion.insert(
        id: 'existing-retained-b',
        title: 'Independent B',
        kind: const Value('local'),
        rootId: Value(rootId),
        relativePath: Value(retained.key),
        bookOrder: const Value(1),
      ),
    );
    await store.putLocalFile(
      LocalFilesCompanion.insert(
        rootId: rootId,
        relativePath: retained.key,
        locator: Value(retained.locator),
        name: Value(retained.name),
        importName: Value(retained.name),
        sha256: Value((await access.fingerprint(retained)).sha256),
        bookId: const Value('existing-retained-b'),
      ),
    );
    await library.updateOffset('existing-retained-b', 7);
    await library.load();
    return (
      a: fixture.a,
      b: library.books.singleWhere((book) => book.id == 'existing-retained-b'),
      retained: retained,
    );
  }

  for (final choice in LibraryConflictChoice.values) {
    test('historical retained member import offers ${choice.name}', () async {
      final fixture = await retainedCopy();
      final a = fixture.a;
      final retained = fixture.retained;
      final current = (await library.fileReferenceOf(a))!;
      final booksBefore = await store.localBooks();
      final copies = access.copyCount;
      var decisions = 0;
      Future<LibraryConflictChoice> resolve(
        LibraryImportConflict conflict,
      ) async {
        decisions++;
        expect(conflict.source.locator, retained.locator);
        expect(conflict.existingBookId, a.id);
        expect(conflict.existing.locator, current.locator);
        expect(conflict.historicalAssociation, isTrue);
        expect(conflict.canUpdate, isTrue);
        expect(access.copyCount, copies);
        return choice;
      }

      if (choice == LibraryConflictChoice.cancel) {
        await expectLater(
          import(retained, resolve: resolve),
          throwsA(accessError(LibraryAccessError.cancelled)),
        );
        expect(await store.localBooks(), booksBefore);
        expect(access.copyCount, copies);
      } else {
        final admitted = await import(retained, resolve: resolve);
        expect(
          admitted.id,
          choice == LibraryConflictChoice.update ? a.id : isNot(a.id),
        );
        expect(admitted.path, isNot(retained.locator));
        expect(admitted.path, isNot(current.locator));
        expect(access.bytes[admitted.path], 'old');
        expect(access.copyCount, copies + 1);
        expect(
          await store.localBooks(),
          hasLength(choice == LibraryConflictChoice.update ? 1 : 2),
        );
      }
      expect(decisions, 1);
      expect(
        (await store.localBookByOriginalKey(a.rootId, retained.key))!.id,
        a.id,
      );
      expect((await store.progressOf(a.id))!.textOffset, 19);
      expect(access.bytes[retained.locator], 'old');
      expect(access.bytes[current.locator], 'new');
      expect(access.deleted, isEmpty);
    });
  }

  test(
    'existing retained B updates independently without taking A original alias',
    () async {
      final fixture = await existingRetainedBook();
      final a = fixture.a;
      final b = fixture.b;
      final retained = fixture.retained;
      final currentA = (await library.fileReferenceOf(a))!;
      final copies = access.copyCount;
      final source = access.addFile('new-b', retained.name, 'replacement');
      // Supersedes the former fail-closed expectation for this approved repair;
      // the identity, original-alias, progress and retained-byte guards remain.
      final updated = await import(
        source,
        resolve: (conflict) async {
          expect(conflict.existingBookId, b.id);
          return LibraryConflictChoice.update;
        },
      );
      expect(updated.id, b.id);
      expect(updated.path, isNot(retained.locator));
      expect(access.copyCount, copies + 1);
      expect(
        (await store.localBookByOriginalKey(a.rootId, retained.key))!.id,
        a.id,
      );
      expect((await library.fileReferenceOf(a))!.locator, currentA.locator);
      expect((await store.progressOf(a.id))!.textOffset, 19);
      expect((await store.progressOf(b.id))!.textOffset, 7);
      expect((await store.bookById(b.id))!.title, 'Independent B');
      expect(access.bytes[retained.locator], 'old');
      expect(access.bytes[source.locator], 'replacement');
      expect(access.bytes[updated.path], 'replacement');
      expect(access.deleted, isEmpty);
    },
  );

  test(
    'existing retained B relocates independently with provider renamed keys',
    () async {
      final fixture = await existingRetainedBook();
      final a = fixture.a;
      final b = fixture.b;
      final retained = fixture.retained;
      final migration = await select(second);
      expect(migration.root.id, a.rootId);
      expect(migration.previousFiles, hasLength(2));
      final movedA = (await library.fileReferenceOf(a))!;
      final movedB = (await library.fileReferenceOf(b))!;
      expect(movedA.root!.locator, second.locator);
      expect(movedB.root!.locator, second.locator);
      expect(movedB.key, isNot(retained.key));
      expect(movedA.key, isNot(movedB.key));
      expect(access.bytes[movedA.locator], 'new');
      expect(access.bytes[movedB.locator], 'old');
      expect(
        (await store.localBookByOriginalKey(a.rootId, retained.key))!.id,
        a.id,
      );
      expect((await store.progressOf(a.id))!.textOffset, 19);
      expect((await store.progressOf(b.id))!.textOffset, 7);
      expect(access.bytes[retained.locator], 'old');
      expect(access.deleted, isEmpty);
    },
  );

  test(
    'historical update preserves metadata and invalidates its current index',
    () async {
      final fixture = await retainedCopy();
      final a = library.books.single;
      final group = await store.ensureGroup('historical');
      await store.setBookGroups(a.id, [group.id]);
      await store.putSetting('font', '22', bookId: a.id);
      await store.putBook(
        BooksCompanion(id: Value(a.id), title: const Value('Custom A')),
      );
      await library.putFileIndex(
        a,
        encoding: 'UTF-8',
        codeUnitLength: 3,
        modifiedAt: 42,
        anchors: [(byteOffset: 0, codeUnitOffset: 0, lineIndex: 0)],
      );
      final updated = await import(fixture.retained, resolve: update);
      expect(updated.id, a.id);
      expect(updated.title, 'Custom A');
      expect(updated.textOffset, 19);
      expect((await store.groupsOf(a.id)).single.id, group.id);
      expect(await store.setting('font', bookId: a.id), '22');
      final index = await library.fileIndex(updated);
      expect(index.encoding, isEmpty);
      expect(index.anchors, isEmpty);
      expect(index.textLength, isNull);
      expect(index.modifiedAt, isNull);
      expect(await store.textIndexOf(a.rootId, a.relativePath!), isEmpty);
      expect(
        (await store.localFile(a.rootId, updated.relativePath!))!.importName,
        'book.txt',
      );
      final copies = access.copyCount;
      expect((await import(fixture.retained)).id, a.id);
      expect(access.copyCount, copies);
      expect(
        (await import(
          access.addFile('next-a', 'book.txt', 'next'),
          resolve: update,
        )).id,
        a.id,
      );
    },
  );

  test(
    'historical keep both survives restart and independent update relocation deletion',
    () async {
      final fixture = await retainedCopy();
      final a = fixture.a;
      final b = await import(fixture.retained, resolve: keepBoth);
      await library.updateOffset(b.id, 8);
      final oldB = (await library.fileReferenceOf(b))!;
      final copies = access.copyCount;
      store = await space.reopen();
      library = LocalLibrary(store, access: access);
      await library.load();
      expect((await import(fixture.retained)).id, b.id);
      expect((await import(oldB)).id, b.id);
      expect(access.copyCount, copies);
      expect((await store.progressOf(a.id))!.textOffset, 19);
      expect((await store.progressOf(b.id))!.textOffset, 8);
      final updated = await import(
        access.addFile('next-b', fixture.retained.name, 'next B'),
        resolve: update,
      );
      expect(updated.id, b.id);
      expect(
        (await store.localBookByOriginalKey(b.rootId, oldB.key))!.id,
        b.id,
      );
      final migration = await select(second);
      expect(migration.root.id, a.rootId);
      expect((await library.fileReferenceOf(a))!.root!.locator, second.locator);
      expect((await library.fileReferenceOf(b))!.root!.locator, second.locator);
      await library.deletePreviousCopies(migration);
      expect(access.bytes[fixture.retained.locator], 'old');
      expect(access.bytes[oldB.locator], 'old');
      await library.deleteBookFile(b.id);
      expect(await library.statBook(a), isNotNull);
      expect((await store.progressOf(b.id))!.textOffset, 8);
      expect(
        (await store.localBookByOriginalKey(
          a.rootId,
          fixture.retained.key,
        ))!.id,
        a.id,
      );
    },
  );

  test(
    'existing retained B repeat admission keeps verified current ownership',
    () async {
      final fixture = await existingRetainedBook();
      await store.setShelved(fixture.b.id, false);
      final copies = access.copyCount;
      final admitted = await import(fixture.retained);
      expect(admitted.id, fixture.b.id);
      expect(admitted.textOffset, 7);
      expect((await store.bookById(admitted.id))!.shelved, isTrue);
      expect((await store.bookById(admitted.id))!.originalRootId, isNull);
      expect((await store.bookById(admitted.id))!.originalRelativePath, isNull);
      expect(
        (await store.localBookByOriginalKey(
          admitted.rootId,
          fixture.retained.key,
        ))!.id,
        fixture.a.id,
      );
      expect(access.copyCount, copies);
    },
  );

  test(
    'existing retained B captures only an unclaimed pair across successive provider moves',
    () async {
      final fixture = await existingRetainedBook();
      final a = fixture.a;
      final b = fixture.b;
      final currentA = (await library.fileReferenceOf(a))!;
      // Permute the old keys. B's old pair still belongs to A; its new
      // unclaimed pair becomes eligible only on the next movement.
      access.copyKeys.addAll([fixture.retained.key, currentA.key]);
      await select(second);
      expect((await library.fileReferenceOf(a))!.key, fixture.retained.key);
      expect((await library.fileReferenceOf(b))!.key, currentA.key);
      var rowB = (await store.bookById(b.id))!;
      expect(rowB.originalRootId, isNull);
      expect(rowB.originalRelativePath, isNull);
      expect(
        (await store.localBookByOriginalKey(
          a.rootId,
          fixture.retained.key,
        ))!.id,
        a.id,
      );
      store = await space.reopen();
      library = LocalLibrary(store, access: access);
      await library.load();
      expect((await store.bookById(b.id))!.originalRelativePath, isNull);
      final third = access.addRoot('Third');
      // Capture B's unclaimed previous pair even when its destination key is
      // A's original alias. Current keys do not choose backup ownership.
      access.copyKeys.addAll([currentA.key, fixture.retained.key]);
      await select(third);
      rowB = (await store.bookById(b.id))!;
      expect(rowB.originalRootId, b.rootId);
      expect(rowB.originalRelativePath, currentA.key);
      expect(rowB.relativePath, fixture.retained.key);
      expect(
        (await store.localBookByOriginalKey(
          a.rootId,
          fixture.retained.key,
        ))!.id,
        a.id,
      );
      expect(
        (await store.localBookByOriginalKey(b.rootId, currentA.key))!.id,
        b.id,
      );
      await select(access.addRoot('Fourth'));
      expect((await store.bookById(b.id))!.originalRelativePath, currentA.key);
      expect((await store.progressOf(a.id))!.textOffset, 19);
      expect((await store.progressOf(b.id))!.textOffset, 7);
      expect(access.bytes[(await library.fileReferenceOf(a))!.locator], 'new');
      expect(access.bytes[(await library.fileReferenceOf(b))!.locator], 'old');
    },
  );

  for (final action in [
    'historical update',
    'historical keepBoth',
    'existing B update',
    'existing B relocation',
  ]) {
    for (final failure in ['cancel', 'publication']) {
      test(
        '$action $failure preserves identities aliases and retained bytes',
        () async {
          final seeded = action.startsWith('existing')
              ? await existingRetainedBook()
              : null;
          final fixture = seeded == null
              ? await retainedCopy()
              : (a: seeded.a, retained: seeded.retained);
          final beforeBooks = await store.localBooks();
          final beforeFiles = await store.localFilesOf(fixture.a.rootId);
          final beforeRoot = library.managedRoot;
          final beforeAProgress = await store.progressOf(fixture.a.id);
          final beforeBProgress = seeded == null
              ? null
              : await store.progressOf(seeded.b.id);
          final beforeBytes = Map<String, String>.of(access.bytes);
          final operation = transfer();
          if (failure == 'cancel') {
            access.beforeCopyReturn = operation.cancel;
          } else {
            await store.db.customStatement(
              "CREATE TRIGGER fail_retained BEFORE INSERT ON local_files BEGIN SELECT RAISE(ABORT, 'retained publication'); END",
            );
          }
          final source = action == 'existing B update'
              ? access.addFile(
                  'replacement-b',
                  fixture.retained.name,
                  'replacement',
                )
              : fixture.retained;
          final future = action == 'existing B relocation'
              ? library.selectLocation(
                  second,
                  transfer: operation,
                  resolveConflict: unexpected,
                )
              : library.importFiles(
                  [source],
                  transfer: operation,
                  resolveConflict: action == 'historical keepBoth'
                      ? keepBoth
                      : update,
                );
          await expectLater(
            future,
            throwsA(
              failure == 'cancel'
                  ? accessError(LibraryAccessError.cancelled)
                  : anything,
            ),
          );
          expect(await store.localBooks(), beforeBooks);
          expect(await store.localFilesOf(fixture.a.rootId), beforeFiles);
          expect(library.managedRoot, beforeRoot);
          expect(await store.progressOf(fixture.a.id), beforeAProgress);
          if (seeded != null) {
            expect(await store.progressOf(seeded.b.id), beforeBProgress);
          }
          for (final entry in beforeBytes.entries) {
            expect(access.bytes[entry.key], entry.value);
          }
          expect(
            access.deleted,
            hasLength(
              action == 'existing B relocation' && failure == 'publication'
                  ? 2
                  : 1,
            ),
          );
          expect(await access.list(second), isEmpty);
          expect(
            (await store.localBookByOriginalKey(
              fixture.a.rootId,
              fixture.retained.key,
            ))!.id,
            fixture.a.id,
          );
        },
      );
    }
  }

  test(
    'historical conflict cancellation before copying publishes nothing',
    () async {
      final fixture = await retainedCopy();
      final operation = transfer();
      final books = await store.localBooks();
      final copies = access.copyCount;
      await expectLater(
        library.importFiles(
          [fixture.retained],
          transfer: operation,
          resolveConflict: (_) async {
            await operation.cancel();
            return LibraryConflictChoice.keepBoth;
          },
        ),
        throwsA(accessError(LibraryAccessError.cancelled)),
      );
      expect(await store.localBooks(), books);
      expect(access.copyCount, copies);
      expect(access.deleted, isEmpty);
    },
  );

  test('historical copy cleanup refuses changed receipt bytes', () async {
    final fixture = await retainedCopy();
    final books = await store.localBooks();
    access.corruptReceipt = true;
    await expectLater(
      import(fixture.retained, resolve: keepBoth),
      throwsA(
        isA<LibraryAccessFailure>().having(
          (error) => error.details,
          'cleanup',
          isA<Map>(),
        ),
      ),
    );
    expect(await store.localBooks(), books);
    expect(access.bytes[fixture.retained.locator], 'old');
    expect(access.deleted, isEmpty);
  });

  test(
    'historical import refuses contradictory original associations',
    () async {
      final fixture = await retainedCopy();
      final other = await external(
        'other-history',
        access.addFile('other', 'other.txt', 'other', root: second),
      );
      await store.putLocalRoot(
        LocalRootsCompanion.insert(
          id: 'alias-root',
          displayName: first.displayName,
          kind: Value(first.kind.name),
          locator: Value(first.locator),
          identity: Value(first.identity),
        ),
      );
      await store.putBook(
        BooksCompanion(
          id: Value(other.id),
          title: Value(other.title),
          originalRootId: const Value('alias-root'),
          originalRelativePath: Value(fixture.retained.key),
        ),
      );
      final books = await store.localBooks();
      final copies = access.copyCount;
      await expectLater(
        import(fixture.retained),
        throwsA(accessError(LibraryAccessError.collision)),
      );
      expect(await store.localBooks(), books);
      expect(access.copyCount, copies);
      expect(access.deleted, isEmpty);
    },
  );

  for (final code in [
    LibraryAccessError.permission,
    LibraryAccessError.unsupported,
    LibraryAccessError.verification,
    LibraryAccessError.io,
  ]) {
    test('historical target fingerprint propagates ${code.name}', () async {
      final fixture = await retainedCopy();
      final current = (await library.fileReferenceOf(fixture.a))!;
      access.fingerprintFailures[current.locator] = code;
      final books = await store.localBooks();
      final copies = access.copyCount;
      await expectLater(
        import(fixture.retained, resolve: update),
        throwsA(accessError(code)),
      );
      expect(await store.localBooks(), books);
      expect(access.copyCount, copies);
      expect(access.deleted, isEmpty);
    });
  }

  test(
    'historical native picker selection uses verified membership without a claimed root',
    () async {
      final fixture = await retainedCopy();
      final retained = fixture.retained;
      final selected = LibraryFileReference(
        kind: retained.kind,
        locator: retained.locator,
        key: 'picker-key',
        name: retained.name,
      );
      var decisions = 0;
      final b = await import(
        selected,
        resolve: (conflict) async {
          decisions++;
          expect(conflict.historicalAssociation, isTrue);
          expect(conflict.existingBookId, fixture.a.id);
          return LibraryConflictChoice.keepBoth;
        },
      );
      expect(decisions, 1);
      expect(b.id, isNot(fixture.a.id));
      expect(b.path, isNot(retained.locator));
      expect(access.bytes[retained.locator], 'old');
    },
  );

  test(
    'historical association does not follow a claimed root identity to unrelated bytes',
    () async {
      final fixture = await retainedCopy();
      final unrelated = access.addRoot('Unrelated');
      final other = access.addFile(
        fixture.retained.key,
        'unrelated.txt',
        'old',
        root: unrelated,
      );
      final selected = LibraryFileReference(
        kind: other.kind,
        locator: other.locator,
        key: other.key,
        name: other.name,
        root: LibraryLocation(
          kind: unrelated.kind,
          locator: unrelated.locator,
          identity: first.identity,
          displayName: unrelated.displayName,
        ),
      );
      final copies = access.copyCount;
      final admitted = await import(selected);
      expect(admitted.id, isNot(fixture.a.id));
      expect(access.copyCount, copies + 1);
      expect(
        (await store.localBookByOriginalKey(
          fixture.a.rootId,
          fixture.retained.key,
        ))!.id,
        fixture.a.id,
      );
    },
  );

  test(
    'historical equal B reuse does not probe an unreachable A current root',
    () async {
      final fixture = await retainedCopy();
      final b = await import(fixture.retained, resolve: keepBoth);
      await library.updateOffset(b.id, 8);
      final currentA = (await library.fileReferenceOf(fixture.a))!;
      await store.removeLocalFile(fixture.a.rootId, currentA.key);
      await external(
        fixture.a.id,
        access.addFile('moved-a', 'book.txt', 'new', root: second),
      );
      access.rootFailures[second.locator] = LibraryAccessError.permission;
      access.inspectedRoots.clear();
      final copies = access.copyCount;
      final reused = await import(fixture.retained);
      expect(reused.id, b.id);
      expect(reused.textOffset, 8);
      expect(access.copyCount, copies);
      expect(access.inspectedRoots, isNot(contains(second.locator)));
      expect(
        (await store.localBookByOriginalKey(
          b.rootId,
          fixture.retained.key,
        ))!.id,
        fixture.a.id,
      );
    },
  );

  test(
    'equal historical A outside destination publishes only a destination member',
    () async {
      final fixture = await retainedCopy();
      final a = fixture.a;
      final current = (await library.fileReferenceOf(a))!;
      await store.removeLocalFile(a.rootId, current.key);
      final externalCurrent = access.addFile(
        'External:CURRENT',
        'current.txt',
        'old',
        root: second,
      );
      await external(a.id, externalCurrent);
      final admitted = await import(fixture.retained, resolve: update);
      expect(admitted.id, a.id);
      expect(admitted.textOffset, 19);
      final reference = (await library.fileReferenceOf(admitted))!;
      final member = await access.fileInRoot(first, reference);
      expect(
        member,
        isNotNull,
        reason: 'equal bytes do not authorize an external locator in this root',
      );
      expect(reference.locator, member!.locator);
      expect(reference.key, member.key);
      expect(reference.root!.locator, first.locator);
      expect(reference.locator, isNot(externalCurrent.locator));
      expect(await library.statBook(admitted), isNotNull);
      expect(
        (await store.localBookByOriginalKey(
          a.rootId,
          fixture.retained.key,
        ))!.id,
        a.id,
      );
      expect(access.bytes[externalCurrent.locator], 'old');
      expect(access.bytes[fixture.retained.locator], 'old');
      expect(access.deleted, isEmpty);
    },
  );

  Future<({LocalBook a, LibraryFileReference retained})> nativeHistoricalGrant({
    required bool nested,
    LibraryLocationKind kind = LibraryLocationKind.android,
  }) async {
    first = access.addRoot(
      'ManagedGrant',
      kind: kind,
      locator: kind == LibraryLocationKind.android
          ? 'content://provider/tree/Managed'
          : nested
          ? 'file:///books/parent/managed'
          : 'file:///books/destination',
    );
    await select(first);
    final parent = access.addRoot(
      'ParentGrant',
      kind: kind,
      locator: kind == LibraryLocationKind.android
          ? 'content://provider/tree/Parent'
          : 'file:///books/parent',
    );
    final retained = access.addFile(
      kind == LibraryLocationKind.android
          ? 'History:K1'
          : 'managed/retained.txt',
      'retained.txt',
      'old',
      root: parent,
      identity: 'provider:History:K1',
    );
    final a = await external('grant-history-a', retained);
    final current = access.addFile(
      kind == LibraryLocationKind.android ? 'History:K2' : 'current.txt',
      'current.txt',
      'new',
      root: first,
      identity: 'provider:History:K2',
    );
    await store.removeLocalFile(a.rootId, retained.key);
    await store.putBook(
      BooksCompanion(
        id: Value(a.id),
        title: Value(a.title),
        rootId: Value(library.managedRoot!.id),
        relativePath: Value(current.key),
        originalRootId: Value(a.rootId),
        originalRelativePath: Value(retained.key),
      ),
    );
    await store.putLocalFile(
      LocalFilesCompanion.insert(
        rootId: library.managedRoot!.id,
        relativePath: current.key,
        locator: Value(current.locator),
        name: Value(current.name),
        importName: const Value('book.txt'),
        bookId: Value(a.id),
        sha256: Value((await access.fingerprint(current)).sha256),
      ),
    );
    if (nested) {
      access.addMembership(
        retained,
        first,
        key: kind == LibraryLocationKind.android
            ? retained.key
            : 'retained.txt',
      );
    }
    await library.updateOffset(a.id, 23);
    await library.load();
    return (a: library.books.single, retained: retained);
  }

  for (final nested in [true, false]) {
    test(
      nested
          ? 'native nested historical grant offers independent keep both'
          : 'rootless native external history uses a persisted membership grant',
      () async {
        final fixture = await nativeHistoricalGrant(nested: nested);
        final retained = fixture.retained;
        final selected = nested
            ? retained
            : LibraryFileReference(
                kind: retained.kind,
                locator: retained.locator,
                key: retained.key,
                name: retained.name,
                identity: retained.identity,
              );
        var decisions = 0;
        final copies = access.copyCount;
        final b = await import(
          selected,
          resolve: (conflict) async {
            decisions++;
            expect(conflict.historicalAssociation, isTrue);
            expect(conflict.existingBookId, fixture.a.id);
            expect(conflict.canUpdate, isTrue);
            return LibraryConflictChoice.keepBoth;
          },
        );
        expect(decisions, 1);
        expect(b.id, isNot(fixture.a.id));
        expect(access.copyCount, copies + 1);
        final reference = (await library.fileReferenceOf(b))!;
        expect(reference.key, isNot(retained.key));
        expect(await access.fileInRoot(first, reference), isNotNull);
        expect(
          (await store.localBookByOriginalKey('ParentGrant', retained.key))!.id,
          fixture.a.id,
        );
        expect((await store.progressOf(fixture.a.id))!.textOffset, 23);
        expect(access.bytes[retained.locator], 'old');
        expect(access.deleted, isEmpty);
      },
    );
  }

  for (final nested in [true, false]) {
    test(
      nested
          ? 'Apple nested historical grant verifies differing relative keys'
          : 'Apple rootless external history verifies its persisted grant',
      () async {
        final fixture = await nativeHistoricalGrant(
          nested: nested,
          kind: LibraryLocationKind.apple,
        );
        final retained = fixture.retained;
        final selected = nested
            ? retained
            : LibraryFileReference(
                kind: retained.kind,
                locator: retained.locator,
                key: 'retained.txt',
                name: retained.name,
                identity: retained.identity,
              );
        var decisions = 0;
        final b = await import(
          selected,
          resolve: (conflict) async {
            decisions++;
            expect(conflict.existingBookId, fixture.a.id);
            expect(conflict.historicalAssociation, isTrue);
            return LibraryConflictChoice.keepBoth;
          },
        );
        expect(decisions, 1);
        expect(b.id, isNot(fixture.a.id));
        expect(
          (await library.fileReferenceOf(b))!.locator,
          isNot(retained.locator),
        );
        expect(
          (await store.localBookByOriginalKey('ParentGrant', retained.key))!.id,
          fixture.a.id,
        );
        expect(access.bytes[retained.locator], 'old');
        expect(access.deleted, isEmpty);
      },
    );
  }

  for (final kind in [LibraryLocationKind.android, LibraryLocationKind.apple]) {
    test(
      '${kind.name} overlapping grants preserve the unique current owner',
      () async {
        final fixture = await nativeHistoricalGrant(nested: true, kind: kind);
        final b = await external('overlap-owner-b', fixture.retained);
        await library.updateOffset(b.id, 47);
        final copies = access.copyCount;
        final admitted = await import(fixture.retained);
        expect(admitted.id, b.id);
        expect(admitted.textOffset, 47);
        expect(admitted.rootId, library.managedRoot!.id);
        expect(
          await access.fileInRoot(
            first,
            (await library.fileReferenceOf(admitted))!,
          ),
          isNotNull,
        );
        expect(
          (await store.localBookByOriginalKey(
            'ParentGrant',
            fixture.retained.key,
          ))!.id,
          fixture.a.id,
        );
        expect(access.copyCount, copies);
        expect(access.deleted, isEmpty);
      },
    );

    test(
      '${kind.name} unrelated revoked historical grant is not probed',
      () async {
        final fixture = await nativeHistoricalGrant(nested: false, kind: kind);
        final unrelated = access.addRoot(
          'UnrelatedHistory',
          kind: kind,
          locator: kind == LibraryLocationKind.android
              ? 'content://other-provider/tree/Old'
              : 'file:///unrelated',
        );
        final unrelatedBook = await external(
          'unrelated-owner',
          access.addFile(
            'unrelated-current',
            'unrelated.txt',
            'unrelated',
            root: second,
          ),
        );
        await store.putLocalRoot(
          LocalRootsCompanion.insert(
            id: unrelated.identity,
            displayName: unrelated.displayName,
            kind: Value(kind.name),
            locator: Value(unrelated.locator),
            identity: Value(unrelated.identity),
          ),
        );
        await store.putBook(
          BooksCompanion(
            id: Value(unrelatedBook.id),
            title: Value(unrelatedBook.title),
            originalRootId: Value(unrelated.identity),
            originalRelativePath: Value(fixture.retained.key),
          ),
        );
        access.rootFailures[unrelated.locator] = LibraryAccessError.permission;
        access.inspectedRoots.clear();
        final selected = LibraryFileReference(
          kind: kind,
          locator: fixture.retained.locator,
          key: kind == LibraryLocationKind.android
              ? fixture.retained.key
              : 'retained.txt',
          name: fixture.retained.name,
          identity: fixture.retained.identity,
        );
        final b = await import(selected, resolve: keepBoth);
        expect(b.id, isNot(fixture.a.id));
        expect(access.inspectedRoots, isNot(contains(unrelated.locator)));
      },
    );
  }

  for (final kind in [LibraryLocationKind.android, LibraryLocationKind.apple]) {
    for (final code in [
      LibraryAccessError.permission,
      LibraryAccessError.missing,
      LibraryAccessError.unsupported,
      LibraryAccessError.verification,
      LibraryAccessError.io,
    ]) {
      test(
        '${kind.name} matching historical grant propagates ${code.name}',
        () async {
          final fixture = await nativeHistoricalGrant(nested: true, kind: kind);
          final selected = (await access.fileInRoot(first, fixture.retained))!;
          final books = await store.localBooks();
          final copies = access.copyCount;
          access.rootFailures[fixture.retained.root!.locator] = code;
          await expectLater(
            import(selected, resolve: keepBoth),
            throwsA(accessError(code)),
          );
          expect(await store.localBooks(), books);
          expect(access.copyCount, copies);
          expect(access.deleted, isEmpty);
        },
      );
    }
    test(
      '${kind.name} historical membership rejects a different returned identity',
      () async {
        final fixture = await nativeHistoricalGrant(nested: true, kind: kind);
        final selected = (await access.fileInRoot(first, fixture.retained))!;
        final wrong = access.addFile(
          'wrong',
          'wrong.txt',
          'wrong',
          root: fixture.retained.root,
          identity: 'different-document',
        );
        access.memberships[(
              fixture.retained.root!.locator,
              fixture.retained.identity!,
            )] =
            wrong;
        final books = await store.localBooks();
        await expectLater(
          import(selected, resolve: keepBoth),
          throwsA(accessError(LibraryAccessError.verification)),
        );
        expect(await store.localBooks(), books);
        expect(access.copyCount, 0);
        expect(access.deleted, isEmpty);
      },
    );
  }

  test(
    'overlapping native grants refuse contradictory historical owners',
    () async {
      final fixture = await nativeHistoricalGrant(nested: true);
      final otherGrant = access.addRoot(
        'OtherGrant',
        locator: 'content://provider/tree/Other',
      );
      access.addMembership(fixture.retained, otherGrant);
      await store.putLocalRoot(
        LocalRootsCompanion.insert(
          id: otherGrant.identity,
          displayName: otherGrant.displayName,
          kind: Value(otherGrant.kind.name),
          locator: Value(otherGrant.locator),
          identity: Value(otherGrant.identity),
        ),
      );
      final other = await external(
        'other-history-owner',
        access.addFile('other', 'other.txt', 'other', root: second),
      );
      await store.putBook(
        BooksCompanion(
          id: Value(other.id),
          title: Value(other.title),
          originalRootId: Value(otherGrant.identity),
          originalRelativePath: Value(fixture.retained.key),
        ),
      );
      final books = await store.localBooks();
      await expectLater(
        import(fixture.retained),
        throwsA(accessError(LibraryAccessError.collision)),
      );
      expect(await store.localBooks(), books);
      expect(access.copyCount, 0);
      expect(access.deleted, isEmpty);
    },
  );

  test('overlapping native grants refuse multiple current owners', () async {
    final fixture = await nativeHistoricalGrant(nested: true);
    await external('overlap-b', fixture.retained);
    await external(
      'overlap-c',
      (await access.fileInRoot(first, fixture.retained))!,
    );
    final books = await store.localBooks();
    await expectLater(
      import(fixture.retained),
      throwsA(accessError(LibraryAccessError.collision)),
    );
    expect(await store.localBooks(), books);
    expect(access.copyCount, 0);
    expect(access.deleted, isEmpty);
  });

  test(
    'equal historical external publication rollback preserves its indexed file',
    () async {
      final fixture = await retainedCopy();
      final current = (await library.fileReferenceOf(fixture.a))!;
      await store.removeLocalFile(fixture.a.rootId, current.key);
      final a = await external(
        fixture.a.id,
        access.addFile('indexed-external', 'current.txt', 'old', root: second),
      );
      await library.putFileIndex(
        a,
        encoding: 'UTF-8',
        codeUnitLength: 3,
        modifiedAt: 42,
        anchors: [(byteOffset: 0, codeUnitOffset: 0, lineIndex: 0)],
      );
      final book = await store.bookById(a.id);
      final file = await store.localFile(a.rootId, a.relativePath!);
      await store.db.customStatement(
        "CREATE TRIGGER fail_reused BEFORE INSERT ON local_files BEGIN SELECT RAISE(ABORT, 'reuse publication'); END",
      );
      await expectLater(
        import(fixture.retained, resolve: update),
        throwsA(anything),
      );
      expect(await store.bookById(a.id), book);
      expect(await store.localFile(a.rootId, a.relativePath!), file);
      final index = await library.fileIndex(a);
      expect(index.encoding, 'UTF-8');
      expect(index.modifiedAt, 42);
      expect(index.anchors, hasLength(1));
      expect(access.bytes[a.path], 'old');
      expect(access.bytes[fixture.retained.locator], 'old');
      expect(access.deleted, isEmpty);
    },
  );

  test('equal historical B reuse preserves its indexed timestamp', () async {
    final fixture = await retainedCopy();
    final b = await import(fixture.retained, resolve: keepBoth);
    await library.putFileIndex(
      b,
      encoding: 'UTF-8',
      codeUnitLength: 3,
      modifiedAt: 42,
      anchors: [(byteOffset: 0, codeUnitOffset: 0, lineIndex: 0)],
    );
    final copies = access.copyCount;
    final reused = await import(fixture.retained);
    final index = await library.fileIndex(reused);
    expect(reused.id, b.id);
    expect(index.encoding, 'UTF-8');
    expect(index.modifiedAt, 42);
    expect(index.anchors, hasLength(1));
    expect(access.copyCount, copies);
  });

  test(
    'rootless native history nominates the stat key rather than a picker hint',
    () async {
      final fixture = await nativeHistoricalGrant(nested: false);
      final selected = LibraryFileReference(
        kind: fixture.retained.kind,
        locator: fixture.retained.locator,
        key: 'stale-picker-key',
        name: fixture.retained.name,
        identity: fixture.retained.identity,
      );
      var decisions = 0;
      await import(
        selected,
        resolve: (conflict) async {
          decisions++;
          expect(conflict.existingBookId, fixture.a.id);
          return LibraryConflictChoice.keepBoth;
        },
      );
      expect(decisions, 1);
    },
  );

  test('same-provider unrelated document grants remain unprobed', () async {
    final fixture = await nativeHistoricalGrant(nested: false);
    final unrelated = access.addRoot(
      'OtherDocument',
      locator: 'content://provider/tree/OtherDocument',
    );
    final other = await external(
      'other-document-owner',
      access.addFile('other-current', 'other.txt', 'other', root: second),
    );
    await store.putLocalRoot(
      LocalRootsCompanion.insert(
        id: unrelated.identity,
        displayName: unrelated.displayName,
        kind: Value(unrelated.kind.name),
        locator: Value(unrelated.locator),
        identity: Value(unrelated.identity),
      ),
    );
    await store.putBook(
      BooksCompanion(
        id: Value(other.id),
        title: Value(other.title),
        originalRootId: Value(unrelated.identity),
        originalRelativePath: const Value('Different:KEY'),
      ),
    );
    access.rootFailures[unrelated.locator] = LibraryAccessError.permission;
    access.inspectedRoots.clear();
    await import(fixture.retained, resolve: keepBoth);
    expect(access.inspectedRoots, isNot(contains(unrelated.locator)));
  });

  test(
    'overlapping native grants verify a current owner without file facts',
    () async {
      final fixture = await nativeHistoricalGrant(nested: true);
      final b = await external('legacy-overlap-b', fixture.retained);
      await store.removeLocalFile(b.rootId, fixture.retained.key);
      await library.updateOffset(b.id, 47);
      final admitted = await import(fixture.retained);
      expect(admitted.id, b.id);
      expect(admitted.textOffset, 47);
      expect(
        (await store.localFile(
          admitted.rootId,
          admitted.relativePath!,
        ))!.bookId,
        b.id,
      );
      expect(
        (await store.localBookByOriginalKey(
          'ParentGrant',
          fixture.retained.key,
        ))!.id,
        fixture.a.id,
      );
      expect(access.copyCount, 0);
      expect(access.deleted, isEmpty);
    },
  );

  test(
    'overlapping current owner rejects membership for a different document',
    () async {
      final fixture = await nativeHistoricalGrant(nested: true);
      await external('wrong-membership-owner', fixture.retained);
      final wrong = access.addFile(
        'Wrong:KEY',
        'wrong.txt',
        'unrelated',
        root: first,
        identity: 'provider:Wrong:KEY',
      );
      access.memberships[(first.locator, fixture.retained.identity!)] = wrong;
      final books = await store.localBooks();
      await expectLater(
        import(fixture.retained),
        throwsA(accessError(LibraryAccessError.verification)),
      );
      expect(await store.localBooks(), books);
      expect(access.copyCount, 0);
      expect(access.deleted, isEmpty);
    },
  );

  test(
    'v6 same-root first selection retains original backup key across renamed moves',
    () async {
      await store.putSetting(LocalLibrary.managedRootKey, '');
      final path = p.join(space.directory.path, 'legacy-library');
      final legacyRoot = LibraryLocation(
        kind: LibraryLocationKind.filesystem,
        locator: path,
        identity: path,
        displayName: path,
      );
      access.roots[path] = legacyRoot;
      final source = access.addFile(
        'legacy.txt',
        'legacy.txt',
        'old',
        root: legacyRoot,
      );
      await store.putLocalRoot(
        LocalRootsCompanion.insert(id: 'v6-root', displayName: path),
      );
      await store.putBook(
        BooksCompanion.insert(
          id: 'v6-book',
          title: 'Legacy title',
          kind: const Value('local'),
          rootId: const Value('v6-root'),
          relativePath: const Value('legacy.txt'),
        ),
      );
      await store.putLocalFile(
        LocalFilesCompanion.insert(
          rootId: 'v6-root',
          relativePath: 'legacy.txt',
          bookId: const Value('v6-book'),
        ),
      );
      await library.load();
      expect(
        library.managedRoot,
        isNull,
        reason: 'startup does not adopt a v6 reference',
      );
      final firstSelection = await select(legacyRoot);
      expect(firstSelection.root.id, 'v6-root');
      expect(firstSelection.previousFiles, isEmpty);
      expect(access.copyCount, 0);
      access.renameCopies = true;
      await select(second);
      final moved = (await store.localBookByOriginalKey(
        'v6-root',
        'legacy.txt',
      ))!;
      expect(moved.id, 'v6-book');
      expect(moved.relativePath, startsWith('Opaque:'));
      expect(moved.title, 'Legacy title');
      await select(first);
      final updated = await import(
        access.addFile('updated', 'legacy.txt', 'new'),
        resolve: update,
      );
      expect(updated.id, 'v6-book');
      expect(
        (await store.localBookByOriginalKey('v6-root', 'legacy.txt'))!.id,
        'v6-book',
      );
      expect(access.bytes[source.locator], 'old');
    },
  );

  test(
    'relocation handles a provider permutation of old DB keys atomically',
    () async {
      final a = await import(access.addFile('a', 'a.txt', 'a'));
      final b = await import(access.addFile('b', 'b.txt', 'b'));
      access.copyKeys.addAll([b.relativePath!, a.relativePath!]);
      await select(second);
      final newA = (await library.fileReferenceOf(a))!;
      final newB = (await library.fileReferenceOf(b))!;
      expect(newA.key, b.relativePath);
      expect(newB.key, a.relativePath);
      expect(access.bytes[newA.locator], 'a');
      expect(access.bytes[newB.locator], 'b');
      expect((await store.localBook(a.rootId, newA.key))!.id, a.id);
      expect((await store.localBook(b.rootId, newB.key))!.id, b.id);
    },
  );

  test(
    'destination external book identity is also protected during relocation',
    () async {
      final managed = await import(
        access.addFile('source', 'book.txt', 'same'),
      );
      final other = await external(
        'destination-book',
        access.addFile('other', 'book.txt', 'same', root: second),
      );
      await expectLater(
        library.selectLocation(
          second,
          transfer: transfer(),
          resolveConflict: (conflict) async {
            expect(conflict.incomingBookId, managed.id);
            expect(conflict.existingBookId, other.id);
            expect(conflict.canUpdate, isFalse);
            return LibraryConflictChoice.update;
          },
        ),
        throwsA(accessError(LibraryAccessError.collision)),
      );
      expect(
        (await library.fileReferenceOf(managed))!.root!.locator,
        first.locator,
      );
      final migration = await library.selectLocation(
        second,
        transfer: transfer(),
        resolveConflict: keepBoth,
      );
      expect(migration.previousFiles, hasLength(1));
      expect(
        (await library.fileReferenceOf(managed))!.locator,
        isNot(other.path),
      );
      expect((await library.fileReferenceOf(other))!.locator, other.path);
    },
  );

  test(
    'verification failure at copy boundary leaves no published facts',
    () async {
      access.copyFailure = LibraryAccessError.verification;
      final source = access.addFile('source', 'book.txt', 'bytes');
      await expectLater(
        import(source),
        throwsA(accessError(LibraryAccessError.verification)),
      );
      expect(await store.localBooks(), isEmpty);
      expect(await access.list(first), isEmpty);
      expect(access.bytes[source.locator], 'bytes');
    },
  );

  test('reader cannot publish a stale index after an update', () async {
    final book = await import(access.addFile('source', 'book.txt', 'old'));
    final updated = await import(
      access.addFile('new', 'book.txt', 'new'),
      resolve: update,
    );
    await expectLater(
      library.putFileIndex(
        book,
        encoding: 'UTF-8',
        codeUnitLength: 3,
        modifiedAt: 42,
        anchors: [(byteOffset: 0, codeUnitOffset: 0, lineIndex: 0)],
      ),
      throwsA(accessError(LibraryAccessError.verification)),
    );
    expect((await library.fileIndex(updated)).anchors, isEmpty);
  });

  test(
    'external equal import refuses shared owners of an unlisted nested candidate',
    () async {
      final managed = await import(
        access.addFile('managed-source', 'book.txt', 'shared'),
      );
      final file = (await library.fileReferenceOf(managed))!;
      final other = await external('nested-other-owner', file);
      access.nestedFiles.add(file.locator);
      await library.updateOffset(managed.id, 31);
      await library.updateOffset(other.id, 57);
      await store.setShelved(managed.id, false);
      final source = access.addFile('external-repeat', 'book.txt', 'shared');
      final booksBefore = await store.localBooks();
      final managedFilesBefore = await store.localFilesOf(managed.rootId);
      final otherFilesBefore = await store.localFilesOf(other.rootId);
      final managedProgressBefore = await store.progressOf(managed.id);
      final otherProgressBefore = await store.progressOf(other.id);
      final bytesBefore = Map<String, String>.of(access.bytes);
      final copies = access.copyCount;
      await expectLater(
        import(source),
        throwsA(
          isA<LibraryAccessFailure>()
              .having(
                (error) => error.code,
                'code',
                LibraryAccessError.collision,
              )
              .having(
                (error) => (error.details as Map)['bookIds'],
                'verified owners',
                containsAll([managed.id, other.id]),
              ),
        ),
      );
      expect(await store.localBooks(), booksBefore);
      expect(await store.localFilesOf(managed.rootId), managedFilesBefore);
      expect(await store.localFilesOf(other.rootId), otherFilesBefore);
      expect(await store.progressOf(managed.id), managedProgressBefore);
      expect(await store.progressOf(other.id), otherProgressBefore);
      expect((await store.bookById(managed.id))!.shelved, isFalse);
      expect(access.bytes, bytesBefore);
      expect(access.copyCount, copies);
      expect(access.deleted, isEmpty);
    },
  );

  test(
    'external equal import reuses the unique owner of an unlisted nested candidate',
    () async {
      final managed = await import(
        access.addFile('managed-source', 'book.txt', 'nested'),
      );
      access.nestedFiles.add(managed.path);
      await library.updateOffset(managed.id, 42);
      await store.setShelved(managed.id, false);
      final copies = access.copyCount;
      final reused = await import(
        access.addFile('external-repeat', 'book.txt', 'nested'),
      );
      expect(reused.id, managed.id);
      expect(reused.textOffset, 42);
      expect((await store.bookById(managed.id))!.shelved, isTrue);
      expect(access.copyCount, copies);
      expect(access.deleted, isEmpty);
    },
  );

  test(
    'typed missing stored candidate retains identity for explicit update',
    () async {
      final managed = await import(
        access.addFile('managed-source', 'book.txt', 'old'),
      );
      access.nestedFiles.add(managed.path);
      await library.updateOffset(managed.id, 18);
      await library.deleteBookFile(managed.id);
      access.statFailures[managed.path] = LibraryAccessError.missing;
      var conflicts = 0;
      final updated = await import(
        access.addFile('replacement', 'book.txt', 'new'),
        resolve: (conflict) async {
          conflicts++;
          expect(conflict.existingBookId, managed.id);
          expect(conflict.canUpdate, isTrue);
          return LibraryConflictChoice.update;
        },
      );
      expect(conflicts, 1);
      expect(updated.id, managed.id);
      expect(updated.textOffset, 18);
      expect((await store.bookById(managed.id))!.needsRelink, isFalse);
      expect(access.bytes[updated.path], 'new');
    },
  );

  for (final code in [
    LibraryAccessError.permission,
    LibraryAccessError.unsupported,
    LibraryAccessError.verification,
    LibraryAccessError.io,
  ]) {
    test(
      'unlisted stored candidate propagates ${code.name} from stat',
      () async {
        final managed = await import(
          access.addFile('managed-source', 'book.txt', 'nested'),
        );
        access.nestedFiles.add(managed.path);
        await library.updateOffset(managed.id, 29);
        await store.setShelved(managed.id, false);
        final booksBefore = await store.localBooks();
        final progressBefore = await store.progressOf(managed.id);
        final copies = access.copyCount;
        access.statFailures[managed.path] = code;
        await expectLater(
          import(access.addFile('external-repeat', 'book.txt', 'nested')),
          throwsA(accessError(code)),
        );
        expect(await store.localBooks(), booksBefore);
        expect(await store.progressOf(managed.id), progressBefore);
        expect(access.bytes[managed.path], 'nested');
        expect(access.copyCount, copies);
        expect(access.deleted, isEmpty);
      },
    );
  }

  test(
    'import refuses multiple verified owners of one physical file',
    () async {
      final managed = await import(
        access.addFile('source', 'book.txt', 'shared'),
      );
      final file = (await library.fileReferenceOf(managed))!;
      final other = await external('other-owner', file);
      final copies = access.copyCount;
      final before = await store.localBooks();
      await expectLater(
        import(file),
        throwsA(
          isA<LibraryAccessFailure>()
              .having(
                (error) => error.code,
                'code',
                LibraryAccessError.collision,
              )
              .having(
                (error) => (error.details as Map)['bookIds'],
                'owners',
                containsAll([managed.id, other.id]),
              ),
        ),
      );
      expect(access.copyCount, copies);
      expect(await store.localBooks(), before);
      expect(access.bytes[file.locator], 'shared');
    },
  );

  test(
    'managed deletion refuses another verified current owner of its file',
    () async {
      final managed = await import(
        access.addFile('source', 'book.txt', 'shared'),
      );
      final file = (await library.fileReferenceOf(managed))!;
      final other = await external('other-owner', file);
      final before = await store.localBooks();
      await expectLater(
        library.deleteBookFile(managed.id),
        throwsA(
          isA<LibraryAccessFailure>()
              .having(
                (error) => error.code,
                'code',
                LibraryAccessError.collision,
              )
              .having(
                (error) => (error.details as Map)['bookIds'],
                'owners',
                containsAll([managed.id, other.id]),
              ),
        ),
      );
      expect(access.deleted, isEmpty);
      expect(await store.localBooks(), before);
      expect(access.bytes[file.locator], 'shared');
      expect(await library.statBook(managed), isNotNull);
      expect(await library.statBook(other), isNotNull);
    },
  );

  Future<({LocalBook owner, LibraryFileReference file})>
  sharedDirectory() async {
    final managed = await import(
      access.addFile('managed-source', 'm.txt', 'managed'),
    );
    final file = access.addFile(
      'Owned:BOOK',
      'book.txt',
      'owned',
      root: second,
    );
    final owner = await external('directory-owner', file);
    await select(second);
    expect(library.managedRoot!.id, managed.rootId);
    expect((await store.bookById(owner.id))!.rootId, owner.rootId);
    expect(
      (await library.fileReferenceOf(managed))!.root!.locator,
      second.locator,
    );
    return (owner: owner, file: file);
  }

  test(
    'filesystem addFiles admission reuses aliased owner without a copy',
    () async {
      final path = p.join(space.directory.path, 'shared-filesystem');
      final location = LibraryLocation(
        kind: LibraryLocationKind.filesystem,
        locator: path,
        identity: path,
        displayName: path,
      );
      access.roots[path] = location;
      await select(location);
      final file = access.addFile(
        'member.txt',
        'member.txt',
        'shared',
        root: location,
      );
      final owner = await external('filesystem-owner', file);
      await library.updateOffset(owner.id, 28);
      final admitted = (await library.addFiles([File(file.locator)])).single;
      expect(admitted.id, owner.id);
      expect(admitted.rootId, library.managedRoot!.id);
      expect(admitted.textOffset, 28);
      expect(
        (await store.localBookByOriginalKey(owner.rootId, file.key))!.id,
        owner.id,
      );
      expect(access.copyCount, 0);
      expect(access.bytes[file.locator], 'shared');
    },
  );

  test(
    'nested canonical member admission reuses aliased owner after relocation',
    () async {
      await sharedDirectory();
      final nested = access.addFile(
        'Nested:BOOK',
        'nested.txt',
        'nested',
        root: second,
      );
      final owner = await external('nested-owner', nested);
      access.nestedFiles.add(nested.locator);
      final copies = access.copyCount;
      final admitted = await import(nested);
      expect(admitted.id, owner.id);
      expect(admitted.rootId, library.managedRoot!.id);
      expect(admitted.path, nested.locator);
      expect(
        (await store.localBookByOriginalKey(owner.rootId, nested.key))!.id,
        owner.id,
      );
      expect(access.copyCount, copies);
    },
  );

  for (final content in ['owned', 'different']) {
    test(
      'adoption after relocation preserves aliased owner for $content bytes',
      () async {
        final destination = await sharedDirectory();
        final third = access.addRoot('Third');
        final source = access.addFile(
          'Incoming:BOOK',
          'book.txt',
          content,
          root: third,
        );
        final incoming = await external('incoming-book', source);
        final before = await store.bookById(incoming.id);
        final copies = access.copyCount;
        await expectLater(
          library.adoptBooks(
            [incoming.id],
            transfer: transfer(),
            resolveConflict: (conflict) async {
              expect(conflict.existingBookId, destination.owner.id);
              expect(conflict.incomingBookId, incoming.id);
              expect(conflict.canUpdate, isFalse);
              return LibraryConflictChoice.update;
            },
          ),
          throwsA(accessError(LibraryAccessError.collision)),
        );
        expect(access.copyCount, copies);
        expect(await store.bookById(incoming.id), before);
        expect(access.bytes[destination.file.locator], 'owned');
        final adopted = (await library.adoptBooks(
          [incoming.id],
          transfer: transfer(),
          resolveConflict: (conflict) async {
            expect(conflict.existingBookId, destination.owner.id);
            expect(conflict.canUpdate, isFalse);
            return LibraryConflictChoice.keepBoth;
          },
        )).single;
        final actual = (await library.fileReferenceOf(adopted))!;
        expect(adopted.id, incoming.id);
        expect(actual.locator, isNot(destination.file.locator));
        expect(actual.key, isNot(destination.file.key));
        await library.deleteBookFile(adopted.id);
        expect(await library.statBook(destination.owner), isNotNull);
        expect(access.bytes[destination.file.locator], 'owned');
        expect(access.bytes[source.locator], content);
        expect(
          (await store.bookById(destination.owner.id))!.rootId,
          destination.owner.rootId,
        );
      },
    );
  }

  for (final selection in ['member', 'equal external source']) {
    test(
      'explicit $selection import reuses aliased owner after relocation',
      () async {
        final destination = await sharedDirectory();
        await library.updateOffset(destination.owner.id, 47);
        await store.putLocalFile(
          LocalFilesCompanion(
            rootId: Value(destination.owner.rootId),
            relativePath: Value(destination.file.key),
            importName: const Value('original-name.txt'),
          ),
        );
        final group = await store.ensureGroup('owner-group');
        await store.setBookGroups(destination.owner.id, [group.id]);
        await store.putSetting('font', '21', bookId: destination.owner.id);
        final untouchedFile = access.addFile(
          'Other:BOOK',
          'other.txt',
          'other',
          root: second,
        );
        final untouched = await external('untouched-book', untouchedFile);
        // A matching claimed identity alone is neither ownership nor access proof.
        final unrelated = access.addRoot('Unrelated');
        await store.putLocalRoot(
          LocalRootsCompanion.insert(
            id: 'unrelated',
            displayName: 'Unrelated',
            kind: Value(unrelated.kind.name),
            locator: Value(unrelated.locator),
            identity: Value(second.identity),
          ),
        );
        final unrelatedFile = access.addFile(
          'Unrelated:BOOK',
          'unrelated.txt',
          'unrelated',
          root: unrelated,
        );
        await store.putBook(
          BooksCompanion.insert(
            id: 'unrelated-book',
            title: 'Unrelated',
            kind: const Value('local'),
            rootId: const Value('unrelated'),
            relativePath: Value(unrelatedFile.key),
          ),
        );
        await store.putLocalFile(
          LocalFilesCompanion.insert(
            rootId: 'unrelated',
            relativePath: unrelatedFile.key,
            locator: Value(unrelatedFile.locator),
            name: Value(unrelatedFile.name),
            bookId: const Value('unrelated-book'),
          ),
        );
        access.rootFailures[unrelated.locator] = LibraryAccessError.permission;
        access.inspectedRoots.clear();
        final copies = access.copyCount;
        final selected = selection == 'member'
            ? destination.file
            : access.addFile('repeat-owner', 'book.txt', 'owned');
        final admitted = await import(selected);
        expect(admitted.id, destination.owner.id);
        expect(admitted.rootId, library.managedRoot!.id);
        expect(admitted.path, destination.file.locator);
        expect(admitted.title, destination.owner.title);
        expect(admitted.textOffset, 47);
        expect(
          (await store.localFile(
            admitted.rootId,
            destination.file.key,
          ))!.importName,
          'original-name.txt',
        );
        expect((await store.groupsOf(admitted.id)).single.id, group.id);
        expect(await store.setting('font', bookId: admitted.id), '21');
        expect(
          (await store.localBookByOriginalKey(
            destination.owner.rootId,
            destination.file.key,
          ))!.id,
          admitted.id,
        );
        expect(
          await store.localBook(destination.owner.rootId, destination.file.key),
          isNull,
        );
        expect(
          await store.localFile(destination.owner.rootId, destination.file.key),
          isNull,
        );
        expect((await store.bookById(untouched.id))!.rootId, untouched.rootId);
        expect(access.copyCount, copies);
        expect(access.bytes[destination.file.locator], 'owned');
        expect(access.inspectedRoots, isNot(contains(unrelated.locator)));
      },
    );
  }

  test(
    'repeat import skips deleted earlier match and reuses live keep-both sibling',
    () async {
      final earlier = await import(
        access.addFile('earlier', 'book.txt', 'one'),
      );
      final source = access.addFile('later', 'book.txt', 'two');
      final later = await import(source, resolve: keepBoth);
      await library.updateOffset(later.id, 63);
      await library.deleteBookFile(earlier.id);
      final copies = access.copyCount;
      final reused = await import(source);
      expect(reused.id, later.id);
      expect(reused.textOffset, 63);
      expect(access.copyCount, copies);
      expect((await store.bookById(earlier.id))!.needsRelink, isTrue);
      expect(await store.localBooks(), hasLength(2));
    },
  );

  test(
    'sole deleted logical match reaches explicit update with its identity',
    () async {
      final old = await import(access.addFile('old', 'book.txt', 'old'));
      await library.updateOffset(old.id, 19);
      await library.deleteBookFile(old.id);
      var conflicts = 0;
      final updated = await import(
        access.addFile('replacement', 'book.txt', 'new'),
        resolve: (conflict) async {
          conflicts++;
          expect(conflict.existingBookId, old.id);
          expect(conflict.canUpdate, isTrue);
          return LibraryConflictChoice.update;
        },
      );
      expect(conflicts, 1);
      expect(updated.id, old.id);
      expect(updated.textOffset, 19);
      expect((await store.bookById(old.id))!.needsRelink, isFalse);
      expect(
        access.bytes[(await library.fileReferenceOf(updated))!.locator],
        'new',
      );
    },
  );

  for (final code in [
    LibraryAccessError.permission,
    LibraryAccessError.unsupported,
    LibraryAccessError.verification,
    LibraryAccessError.io,
  ]) {
    test(
      'repeat import propagates ${code.name} from an earlier logical match',
      () async {
        final earlier = await import(
          access.addFile('earlier', 'book.txt', 'one'),
        );
        final source = access.addFile('later', 'book.txt', 'two');
        await import(source, resolve: keepBoth);
        final copies = access.copyCount;
        final before = await store.localBooks();
        access.fingerprintFailures[earlier.path] = code;
        await expectLater(import(source), throwsA(accessError(code)));
        expect(access.copyCount, copies);
        expect(await store.localBooks(), before);
        expect(access.deleted, isEmpty);
      },
    );
  }

  test(
    'mutations serialize while awaiting IO and recover after a rejected operation',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      access.beforeCopyReturn = () async {
        if (!entered.isCompleted) entered.complete();
        await release.future;
      };
      final one = import(access.addFile('one', 'book.txt', 'same'));
      await entered.future;
      final two = import(access.addFile('two', 'book.txt', 'same'));
      await Future<void>.delayed(Duration.zero);
      expect(access.copyCount, 1);
      release.complete();
      expect((await one).id, (await two).id);
      expect(access.copyCount, 1);
      access.beforeCopyReturn = null;
      access.listFailure = LibraryAccessError.io;
      await expectLater(
        import(access.addFile('bad', 'bad.txt', 'bad')),
        throwsA(accessError(LibraryAccessError.io)),
      );
      access.listFailure = null;
      expect(
        await import(access.addFile('good', 'good.txt', 'good')),
        isA<LocalBook>(),
      );
    },
  );
}

Matcher accessError(LibraryAccessError code) =>
    isA<LibraryAccessFailure>().having((error) => error.code, 'code', code);

/// Contract fake: real SQLite publication with injectable IO failures. This is
/// not provider/descriptor or native streaming-byte execution evidence.
class MemoryLibraryAccess
    implements LibraryAccess, AndroidLibraryIdentityAccess {
  final roots = <String, LibraryLocation>{};
  final files = <String, LibraryFileReference>{};
  final bytes = <String, String>{};
  final deleted = <LibraryFileReference>[];
  var copyCount = 0;
  var renameCopies = false;
  var corruptReceipt = false;
  var failDelete = false;
  int? failCopyNumber;
  LibraryAccessError? copyFailure;
  final copyKeys = <String>[];
  LibraryAccessError? rootFailure;
  final rootFailures = <String, LibraryAccessError>{};
  final inspectedRoots = <String>[];
  final treeComparisons = <(String, String), bool?>{};
  final fingerprintFailures = <String, LibraryAccessError>{};
  final statFailures = <String, LibraryAccessError>{};
  final nestedFiles = <String>{};
  // Explicit provider membership facts, independent of opaque grant locators.
  final memberships = <(String, String), LibraryFileReference>{};
  LibraryAccessError? listFailure;
  LibraryAccessError? membershipFailure;
  Future<void> Function()? beforeCopyReturn;

  LibraryLocation addRoot(
    String id, {
    String? authorization,
    LibraryLocationKind kind = LibraryLocationKind.android,
    String? locator,
  }) {
    final root = LibraryLocation(
      kind: kind,
      locator: locator ?? 'tree:$id',
      identity: id,
      displayName: 'Display $id',
      authorization: authorization ?? 'grant:$id',
    );
    roots[root.locator] = root;
    return root;
  }

  LibraryFileReference addFile(
    String key,
    String name,
    String content, {
    LibraryLocation? root,
    String? identity,
    String? locator,
  }) {
    final file = LibraryFileReference(
      kind: root?.kind ?? LibraryLocationKind.android,
      locator:
          locator ??
          (root?.kind == LibraryLocationKind.filesystem
              ? p.join(root!.locator, key)
              : root?.locator.startsWith('content://') == true
              ? '${root!.locator}/document/${Uri.encodeComponent(key)}'
              : '${root?.locator ?? 'external'}/$key'),
      key: key,
      name: name,
      root: root,
      identity: identity,
      size: utf8.encode(content).length,
    );
    files[file.locator] = file;
    bytes[file.locator] = content;
    if (root != null && identity != null) {
      memberships[(root.locator, identity)] = file;
    }
    return file;
  }

  LibraryFileReference addMembership(
    LibraryFileReference file,
    LibraryLocation root, {
    String? key,
  }) {
    final memberKey = key ?? file.key;
    final member = LibraryFileReference(
      kind: file.kind,
      locator: root.locator.startsWith('content://')
          ? '${root.locator}/document/${Uri.encodeComponent(memberKey)}'
          : '${root.locator}/$memberKey',
      key: memberKey,
      name: file.name,
      identity: file.identity!,
      root: root,
      size: file.size,
    );
    memberships[(file.root!.locator, file.identity!)] = file;
    memberships[(root.locator, file.identity!)] = member;
    files[member.locator] = member;
    bytes[member.locator] = bytes[file.locator]!;
    return member;
  }

  // Model the SAF identities of this fixture's Android URIs without IO.
  static (String, String)? _safId(String? locator, String type) {
    final uri = locator == null ? null : Uri.tryParse(locator);
    if (uri == null || uri.scheme != 'content') return null;
    final segments = uri.pathSegments;
    return switch (segments) {
      [final kind, final id] when kind == type => (uri.authority, id),
      ['tree', _, 'document', final id] when type == 'document' => (
        uri.authority,
        id,
      ),
      _ => null,
    };
  }

  @override
  Future<bool?> sameAndroidTree(String stored, String selected) async {
    if (treeComparisons.containsKey((stored, selected))) {
      return treeComparisons[(stored, selected)];
    }
    // Legacy in-memory roots use synthetic locators rather than SAF URIs.
    if (selected.startsWith('tree:')) {
      final target = roots[selected];
      final candidate = roots[stored];
      if (target == null) return null;
      if (candidate == null) return false;
      return target.identity == candidate.identity;
    }
    if (!stored.startsWith('content://')) return false;
    final storedUri = Uri.tryParse(stored);
    if (storedUri != null &&
        !storedUri.path.startsWith('/tree/') &&
        !storedUri.path.startsWith('//tree/')) {
      return false;
    }
    (String, String)? tree(String locator) {
      if (locator.contains('%FF')) return null;
      final uri = Uri.tryParse(locator);
      if (uri == null || uri.scheme != 'content') return null;
      final segments = uri.pathSegments
          .where((part) => part.isNotEmpty)
          .toList();
      return segments.length >= 2 && segments.first == 'tree'
          ? (uri.authority, segments[1])
          : null;
    }

    final a = tree(stored);
    final b = tree(selected);
    return a == null || b == null ? null : a == b;
  }

  @override
  Future<bool> sameAndroidProvider(String tree, String document) async {
    final authority = _safId(tree, 'tree')?.$1;
    return authority != null && authority == _safId(document, 'document')?.$1;
  }

  @override
  Future<Map<String, String>> matchingAndroidDocuments(
    List<String> stored,
    List<LibraryFileReference> selected,
  ) async {
    final keys = {
      for (final file in selected) ?_safId(file.locator, 'document'): file.key,
    };
    return {
      for (final locator in stored) locator: ?keys[_safId(locator, 'document')],
    };
  }

  @override
  Future<bool> differentAndroidDocument(
    LibraryFileReference stored,
    LibraryFileReference inspected,
  ) async {
    final a = _safId(stored.locator, 'document');
    final b = _safId(inspected.locator, 'document');
    return a != null &&
        b != null &&
        a.$2 == stored.key &&
        _safId(stored.root?.locator, 'tree')?.$1 == a.$1 &&
        b.$2 == inspected.key &&
        inspected.identity == '${b.$1}:${b.$2}' &&
        a != b;
  }

  Never fail(LibraryAccessError code) =>
      throw LibraryAccessFailure(code, 'Injected $code');
  @override
  Future<LibraryLocation> inspectRoot(
    LibraryLocation root, {
    bool writable = false,
  }) async {
    inspectedRoots.add(root.locator);
    if (rootFailures[root.locator] case final failure?) {
      if (root.kind == LibraryLocationKind.android &&
          failure == LibraryAccessError.io) {
        throw const LibraryAccessFailure(
          LibraryAccessError.io,
          'Provider returned no metadata cursor',
        );
      }
      fail(failure);
    }
    if (rootFailure != null) fail(rootFailure!);
    return roots[root.locator] ?? fail(LibraryAccessError.missing);
  }

  @override
  Future<List<LibraryFileReference>> list(
    LibraryLocation root, {
    LibraryFileReference? directory,
  }) async {
    if (listFailure != null) fail(listFailure!);
    await inspectRoot(root);
    return files.values
        .where(
          (file) =>
              file.root?.locator == root.locator &&
              !nestedFiles.contains(file.locator) &&
              bytes.containsKey(file.locator),
        )
        .toList();
  }

  @override
  Future<LibraryFileReference?> stat(LibraryFileReference file) async {
    if (statFailures[file.locator] case final failure?) fail(failure);
    if (file.root != null) await inspectRoot(file.root!);
    if (!bytes.containsKey(file.locator)) return null;
    final actual = files[file.locator];
    if (actual?.identity == null) return actual;
    if (file.root != null) {
      return memberships[(file.root!.locator, actual!.identity!)] ?? actual;
    }
    return LibraryFileReference(
      kind: actual!.kind,
      locator: actual.locator,
      key: actual.kind == LibraryLocationKind.apple ? actual.name : actual.key,
      name: actual.name,
      identity: actual.identity,
      size: actual.size,
      modifiedAt: actual.modifiedAt,
      authorization: file.authorization,
    );
  }

  @override
  Future<LibraryFileReference?> fileInRoot(
    LibraryLocation root,
    LibraryFileReference file,
  ) async {
    if (membershipFailure != null) fail(membershipFailure!);
    await inspectRoot(root);
    final actual = await stat(file);
    return actual?.root?.locator == root.locator
        ? actual
        : memberships[(root.locator, actual?.identity)];
  }

  @override
  Future<LibraryFingerprint> fingerprint(LibraryFileReference file) async {
    if (fingerprintFailures[file.locator] case final failure?) fail(failure);
    if (await stat(file) == null) fail(LibraryAccessError.missing);
    final content = utf8.encode(bytes[file.locator]!);
    final sha256 = SHA256Digest().process(content);
    return LibraryFingerprint(
      content.length,
      sha256.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join(),
    );
  }

  @override
  Future<LibraryCopyReceipt> copyFile(
    LibraryFileReference source,
    LibraryLocation destination,
    String name, {
    required LibraryTransfer transfer,
  }) async {
    transfer.checkCancelled();
    copyCount++;
    if (copyFailure != null) fail(copyFailure!);
    if (copyCount == failCopyNumber) fail(LibraryAccessError.io);
    final content = bytes[source.locator] ?? fail(LibraryAccessError.missing);
    final actualName = renameCopies ? 'provider-$copyCount.txt' : name;
    if ((await list(destination)).any((file) => file.name == actualName)) {
      fail(LibraryAccessError.collision);
    }
    final file = addFile(
      copyKeys.isNotEmpty
          ? copyKeys.removeAt(0)
          : destination.kind == LibraryLocationKind.apple
          ? actualName
          : 'Opaque:$copyCount',
      actualName,
      content,
      root: destination,
    );
    final fingerprint = await this.fingerprint(file);
    await beforeCopyReturn?.call();
    return LibraryCopyReceipt(
      file: file,
      fingerprint: corruptReceipt
          ? const LibraryFingerprint(0, 'bad')
          : fingerprint,
    );
  }

  @override
  Future<void> deleteFile(LibraryFileReference file) async {
    if (failDelete) fail(LibraryAccessError.io);
    if (file.root == null || file.directory) {
      fail(LibraryAccessError.permission);
    }
    deleted.add(file);
    bytes.remove(file.locator);
    files.remove(file.locator);
  }

  @override
  Future<LibraryReadLease> acquireRead(LibraryFileReference file) =>
      throw UnimplementedError('No fake reader evidence');
}
