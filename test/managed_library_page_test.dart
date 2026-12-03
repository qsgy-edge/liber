import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:liber/local/library_access.dart';
import 'package:liber/local/platform_library_access.dart';
import 'package:liber/main.dart';
import 'package:liber/store/database.dart';
import 'package:liber/store/legado_full_backup.dart';
import 'package:liber/store/local_library.dart';
import 'package:liber/store/space_store.dart';
import 'package:liber/store/workspace.dart';
import 'package:drift/drift.dart' show Value;

import 'legado_full_backup_test.dart' show backupZip, localBook, networkBook;
import 'managed_library_test.dart' show MemoryLibraryAccess;
import 'temp_directory.dart';

/// Picker choices and document IO are injected; the page and SQLite publication
/// are real. These tests do not establish native picker/provider execution.
class PickerAccess extends PlatformLibraryAccess {
  PickerAccess(this.memory);
  final MemoryLibraryAccess memory;
  LibraryLocation? selectedDirectory;
  List<LibraryFileReference>? selectedFiles;
  int filePickerCalls = 0;
  final directoryEntries = <String, List<LibraryFileReference>>{};
  Future<void> Function(LibraryFileReference)? beforeStat;

  @override
  Future<LibraryLocation?> pickDirectory() async => selectedDirectory;
  @override
  Future<List<LibraryFileReference>?> pickFiles() async {
    filePickerCalls++;
    return selectedFiles;
  }

  @override
  Future<bool?> sameAndroidTree(String stored, String selected) =>
      memory.sameAndroidTree(stored, selected);
  @override
  Future<bool> sameAndroidProvider(String tree, String document) =>
      memory.sameAndroidProvider(tree, document);
  @override
  Future<Map<String, String>> matchingAndroidDocuments(
    List<String> stored,
    List<LibraryFileReference> selected,
  ) => memory.matchingAndroidDocuments(stored, selected);
  @override
  Future<bool> differentAndroidDocument(
    LibraryFileReference stored,
    LibraryFileReference inspected,
  ) => memory.differentAndroidDocument(stored, inspected);

  @override
  Future<LibraryLocation> inspectRoot(
    LibraryLocation root, {
    bool writable = false,
  }) => memory.inspectRoot(root, writable: writable);
  @override
  Future<List<LibraryFileReference>> list(
    LibraryLocation root, {
    LibraryFileReference? directory,
  }) async =>
      directory != null && directoryEntries.containsKey(directory.locator)
      ? List.of(directoryEntries[directory.locator]!)
      : await memory.list(root, directory: directory);
  @override
  Future<LibraryFileReference?> stat(LibraryFileReference file) async {
    await beforeStat?.call(file);
    return memory.stat(file);
  }

  @override
  Future<LibraryFileReference?> fileInRoot(
    LibraryLocation root,
    LibraryFileReference file,
  ) => memory.fileInRoot(root, file);
  @override
  Future<LibraryFingerprint> fingerprint(LibraryFileReference file) =>
      memory.fingerprint(file);
  @override
  Future<LibraryCopyReceipt> copyFile(
    LibraryFileReference source,
    LibraryLocation destination,
    String name, {
    required LibraryTransfer transfer,
  }) => memory.copyFile(source, destination, name, transfer: transfer);
  @override
  Future<void> deleteFile(LibraryFileReference file) => memory.deleteFile(file);
  @override
  Future<LibraryReadLease> acquireRead(LibraryFileReference file) =>
      memory.acquireRead(file);
}

// The backup importer reads the selected path itself, just as in the app.
final class _PickedBackup extends PlatformFile {
  _PickedBackup(this.uri);
  @override
  final Uri uri;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _BackupPicker extends FilePickerPlatform {
  _BackupPicker(this.backup);
  final File backup;

  @override
  Future<PlatformFile?> pickFile({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    void Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async => _PickedBackup(backup.uri);
}

Future<void> waitFor(WidgetTester tester, bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 15));
  while (!condition() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 30));
    await tester.pump();
  }
  expect(
    condition(),
    isTrue,
    reason: 'The driven library page did not reach its expected state',
  );
}

Finder get importButton =>
    find.widgetWithText(FilledButton, 'Import local books');
bool idle(WidgetTester tester) =>
    importButton.evaluate().isNotEmpty &&
    tester.widget<FilledButton>(importButton).onPressed != null;

Future<SpaceStore> openPage(
  WidgetTester tester,
  Directory scratch,
  PickerAccess access,
) async {
  await tester.pumpWidget(
    LiberApp(
      workspaceRoot: scratch,
      interfaceLanguage: const Locale('en'),
      libraryAccess: access,
    ),
  );
  await tester.pump();
  await tester.tap(find.text('Local library'));
  await tester.pump();
  await waitFor(tester, () => idle(tester));
  return (await Workspace.open(root: scratch)).openSpace();
}

Future<void> importCurrentSelection(WidgetTester tester) async {
  await tester.tap(importButton);
  await tester.pump();
  await waitFor(tester, () => idle(tester));
}

void main() {
  late Directory scratch;
  setUp(
    () async =>
        scratch = await Directory.systemTemp.createTemp('liber-library-ui-'),
  );
  tearDown(() => deleteTempDirectory(scratch));

  testWidgets(
    'backup import refreshes committed views when existing metadata fails',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.runAsync(() async {
        final io = MemoryLibraryAccess();
        final access = PickerAccess(io)..selectedDirectory = io.addRoot('one');
        access.selectedFiles = [io.addFile('source-one', 'book.txt', 'bytes')];
        final store = await openPage(tester, scratch, access);
        try {
          await importCurrentSelection(tester);
          final existing = (await store.localBooks()).single;
          final managedFile = (await store.localFile(
            existing.rootId!,
            existing.relativePath!,
          ))!;
          io.statFailures[managedFile.locator!] = LibraryAccessError.io;
          final backup = File('${scratch.path}/backup.zip');
          await backup.writeAsBytes(
            backupZip(books: [localBook('content://provider/document/live')]),
          );
          final originalPicker = FilePickerPlatform.instance;
          addTearDown(() => FilePickerPlatform.instance = originalPicker);
          FilePickerPlatform.instance = _BackupPicker(backup);
          await tester.tap(find.text('Migration'));
          await tester.pump();
          await tester.tap(find.text('Choose a Legado backup'));
          await waitFor(
            tester,
            () => (find.text('Import preview ready').evaluate().isNotEmpty),
          );
          await waitFor(
            tester,
            () => find
                .textContaining('Injected LibraryAccessError.io')
                .evaluate()
                .isNotEmpty,
          );
          final imported = (await store.localBooks()).singleWhere(
            (book) => book.id != existing.id,
          );
          await tester.tap(find.text('Local library'));
          await tester.pump();
          await waitFor(
            tester,
            () => find
                .byKey(ValueKey('library-relink-action-${imported.id}'))
                .evaluate()
                .isNotEmpty,
          );
          await tester.tap(find.text('Bookshelf'));
          await tester.pump();
          expect(find.text(imported.title), findsWidgets);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await store.close();
        }
      });
    },
  );

  testWidgets('an older import failure cannot replace a later import status', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      final io = MemoryLibraryAccess();
      final access = PickerAccess(io)..selectedDirectory = io.addRoot('one');
      access.selectedFiles = [io.addFile('source', 'book.txt', 'bytes')];
      final store = await openPage(tester, scratch, access);
      final release = Completer<void>();
      final entered = Completer<void>();
      try {
        await importCurrentSelection(tester);
        var first = true;
        access.beforeStat = (_) async {
          if (!first) return;
          first = false;
          entered.complete();
          await release.future;
          throw const LibraryAccessFailure(
            LibraryAccessError.io,
            'old import failure',
          );
        };
        final backupA = File('${scratch.path}/a.zip');
        final backupB = File('${scratch.path}/b.zip');
        await backupA.writeAsBytes(
          backupZip(books: [localBook('content://provider/document/a')]),
        );
        await backupB.writeAsBytes(
          backupZip(books: [localBook('content://provider/document/b')]),
        );
        final originalPicker = FilePickerPlatform.instance;
        addTearDown(() => FilePickerPlatform.instance = originalPicker);
        FilePickerPlatform.instance = _BackupPicker(backupA);
        await tester.tap(find.text('Migration'));
        await tester.pump();
        await tester.tap(find.text('Choose a Legado backup'));
        await entered.future;
        FilePickerPlatform.instance = _BackupPicker(backupB);
        await tester.tap(find.text('Choose a Legado backup'));
        final deadline = DateTime.now().add(const Duration(seconds: 15));
        while ((await store.localBooks()).length < 3 &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 30));
          await tester.pump();
        }
        expect(await store.localBooks(), hasLength(3));
        release.complete();
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await tester.pump();
        expect(find.textContaining('old import failure'), findsNothing);
        expect(find.text('Import preview ready'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        if (!release.isCompleted) release.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await store.close();
      }
    });
  });

  testWidgets('backup import exposes the relink action without restarting', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      final store = await openPage(
        tester,
        scratch,
        PickerAccess(MemoryLibraryAccess()),
      );
      try {
        final backup = File('${scratch.path}/backup.zip');
        await backup.writeAsBytes(
          backupZip(books: [localBook('content://provider/document/live')]),
        );
        final originalPicker = FilePickerPlatform.instance;
        addTearDown(() => FilePickerPlatform.instance = originalPicker);
        FilePickerPlatform.instance = _BackupPicker(backup);

        await tester.tap(find.text('Migration'));
        await tester.pump();
        await tester.tap(find.text('Choose a Legado backup'));
        await waitFor(
          tester,
          () => find.text('Import preview ready').evaluate().isNotEmpty,
        );
        final imported = (await store.localBooks()).single;
        await tester.tap(find.text('Local library'));
        await tester.pump();
        final action = find.byKey(
          ValueKey('library-relink-action-${imported.id}'),
        );
        await waitFor(tester, () => action.evaluate().isNotEmpty);
        expect(tester.widget<TextButton>(action).onPressed, isNotNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await store.close();
      }
    });
  });

  testWidgets(
    'a migrated local book is reconnected by its own explicit file selection',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.runAsync(() async {
        // The importer's own row: metadata, a group and a position, no bytes.
        final archive = LegadoBackupArchive.decode(
          backupZip(
            groups: [
              {'groupId': 1, 'groupName': '历史', 'order': 0},
            ],
            books: [
              {
                ...localBook(
                  'content://provider/document/migrated',
                  originName: 'migrated.txt',
                  group: 1,
                ),
                'durChapterIndex': 4,
                'durChapterPos': 240,
                'durChapterTime': 42,
              },
              networkBook('migrated-network', name: '远端的书'),
            ],
          ),
        );
        final seeded = await (await Workspace.open(root: scratch)).openSpace();
        await LegadoFullBackupImport(seeded).importArchive(archive);
        final migrated = (await seeded.localBooks()).single;
        final network = (await seeded.shelf(kind: 'network')).single;
        final correlation = migrated.rootId!;
        final progress = await seeded.progressOf(migrated.id);
        await seeded.close();

        final io = MemoryLibraryAccess();
        final access = PickerAccess(io)..selectedDirectory = io.addRoot('one');
        final selected = io.addFile('picked', 'migrated.txt', '第一章 重新关联的正文');
        access.selectedFiles = [selected];
        final store = await openPage(tester, scratch, access);
        try {
          expect(
            find.text(migrated.title),
            findsOneWidget,
            reason: 'The migrated local book is listed on this page',
          );
          expect(
            find.byKey(ValueKey('library-relink-action-${network.id}')),
            findsNothing,
            reason: 'A network book has no file to reconnect',
          );
          final relink = find.text("Select this book's file");
          expect(
            relink,
            findsOneWidget,
            reason:
                'The migrated book awaiting relink has no file to read, so its '
                'row is where the explicit selection belongs',
          );
          await tester.tap(relink);
          await tester.pump();
          await waitFor(tester, () => idle(tester));

          final current = (await store.bookById(migrated.id))!;
          final managed = (await store.setting('local.managed_root'))!;
          expect(current.rootId, managed);
          expect(current.needsRelink, isFalse);
          expect(current.title, migrated.title);
          expect(current.originalRootId, correlation);
          expect(current.originalRelativePath, migrated.relativePath);
          expect(await store.localBooks(), hasLength(1));
          expect(
            (await store.progressOf(migrated.id))!.textOffset,
            progress!.textOffset,
          );
          expect(
            (await store.progressOf(migrated.id))!.chapterIndex,
            progress.chapterIndex,
          );
          expect((await store.groupsOf(migrated.id)).single.name, '历史');
          final file = (await store.localFile(
            current.rootId!,
            current.relativePath!,
          ))!;
          expect(io.bytes[file.locator], '第一章 重新关联的正文');
          expect(
            io.bytes[selected.locator],
            '第一章 重新关联的正文',
            reason: 'The selected original file is retained',
          );
          expect(
            find.byKey(ValueKey('library-relink-action-${migrated.id}')),
            findsNothing,
            reason: 'A reconnected book is a managed book, not a relink row',
          );
          final status = tester.widget<Text>(
            find.byKey(const ValueKey('library-status')),
          );
          expect(
            status.data,
            contains(migrated.title),
            reason: 'The page reports the reconnect for this book',
          );
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await store.close();
          await Future<void>.delayed(const Duration(milliseconds: 80));
        }
      });
    },
  );

  testWidgets(
    'shelf removal hides the book while retaining its file and progress',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.runAsync(() async {
        final io = MemoryLibraryAccess();
        final access = PickerAccess(io)..selectedDirectory = io.addRoot('one');
        access.selectedFiles = [
          io.addFile('source-one', 'book.txt', 'first version'),
        ];
        final store = await openPage(tester, scratch, access);
        try {
          await importCurrentSelection(tester);
          final book = (await store.localBooks()).single;
          await store.putProgress(
            ProgressCompanion(
              bookId: Value(book.id),
              textOffset: const Value(8),
            ),
          );
          final managedFile = (await store.localFile(
            book.rootId!,
            book.relativePath!,
          ))!;
          final menu = find.byType(PopupMenuButton<String>);
          await tester.ensureVisible(menu.last);
          await tester.pump();
          await tester.tap(menu.last);
          await tester.pumpAndSettle();
          await tester.tap(find.text('Remove from the shelf (progress kept)'));
          await tester.pump();
          await waitFor(tester, () => idle(tester));
          expect((await store.bookById(book.id))!.shelved, isFalse);
          await tester.tap(find.text('Bookshelf'));
          await tester.pump(const Duration(milliseconds: 350));
          await Future<void>.delayed(const Duration(milliseconds: 60));
          await tester.pump();
          expect(
            find.text(book.title),
            findsNothing,
            reason: 'Removed books cannot still be listed on the bookshelf',
          );
          expect(await store.bookById(book.id), isNotNull);
          expect((await store.progressOf(book.id))!.textOffset, 8);
          expect(io.bytes[managedFile.locator], 'first version');
          expect(io.deleted, isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await store.close();
          await Future<void>.delayed(const Duration(milliseconds: 80));
        }
      });
    },
  );

  for (final outcome in ['success', 'picker cancel', 'verification failure']) {
    testWidgets(
      'Change library folder from an unavailable Android root: $outcome',
      (tester) async {
        tester.view.physicalSize = const Size(1400, 1000);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.runAsync(() async {
          final io = MemoryLibraryAccess();
          final old = io.addRoot(
            'provider:primary:Old',
            locator: 'content://provider/tree/primary%3AOld',
          );
          final renamed = io.addRoot(
            'provider:primary:Renamed',
            locator: 'content://provider/tree/primary%3ARenamed',
          );
          final source = io.addFile(
            'primary:Old/old.txt',
            'Managed novel.txt',
            'novel text',
            root: old,
          );
          final chosen = io.addFile(
            'primary:Renamed/new.txt',
            'different name.txt',
            outcome == 'verification failure' ? 'wrong text' : 'novel text',
            root: renamed,
          );
          final seeded = await (await Workspace.open(
            root: scratch,
          )).openSpace();
          final library = LocalLibrary(seeded, access: io);
          final transfer = LibraryTransfer(id: 'seed');
          Future<LibraryConflictChoice> unexpected(
            LibraryImportConflict conflict,
          ) => throw StateError('Unexpected conflict: ${conflict.name}');
          final oldRoot = (await library.selectLocation(
            old,
            transfer: transfer,
            resolveConflict: unexpected,
          )).root;
          final admitted = (await library.importFiles(
            [source],
            transfer: transfer,
            resolveConflict: unexpected,
          )).single;
          final before = (await seeded.bookById(admitted.id))!;
          final fileBefore = await seeded.localFile(oldRoot.id, source.key);
          expect(before.needsRelink, isFalse);
          await seeded.close();

          io.rootFailures[old.locator] = LibraryAccessError.io;
          final access = PickerAccess(io)
            ..selectedDirectory = renamed
            ..selectedFiles = outcome == 'picker cancel' ? null : [chosen];
          final store = await openPage(tester, scratch, access);
          try {
            final listingError = find.text(
              'The operation failed: Provider returned no metadata cursor',
            );
            await waitFor(tester, () => listingError.evaluate().isNotEmpty);
            expect(await store.bookById(admitted.id), before);
            expect(await store.allLocalRoots(), [oldRoot]);
            await tester.tap(find.text('Change library folder'));
            await tester.pump();
            final dialog = find.byType(AlertDialog);
            await waitFor(tester, () => dialog.evaluate().isNotEmpty);
            await tester.pump(const Duration(milliseconds: 300));
            expect(
              find.descendant(
                of: dialog,
                matching: find.textContaining(admitted.title),
              ),
              findsOneWidget,
            );
            expect(access.filePickerCalls, 0);
            await tester.tap(
              find.descendant(
                of: dialog,
                matching: find.text("Select this book's file"),
              ),
            );
            await tester.pump();
            await waitFor(tester, () => idle(tester));
            expect(access.filePickerCalls, 1);
            if (outcome == 'success') {
              expect(listingError, findsNothing);
              final current = (await store.bookById(admitted.id))!;
              expect(current.rootId, isNot(oldRoot.id));
              expect(current.relativePath, chosen.key);
              expect(
                find.text(
                  'Library folder updated. Books and reading progress are preserved.',
                ),
                findsOneWidget,
              );
              expect(find.text(chosen.name), findsWidgets);
            } else {
              expect(listingError, findsOneWidget);
              expect(await store.bookById(admitted.id), before);
              expect(await store.localFile(oldRoot.id, source.key), fileBefore);
              expect(await store.allLocalRoots(), [oldRoot]);
              expect(
                await store.setting(LocalLibrary.managedRootKey),
                oldRoot.id,
              );
              expect(
                find.text(
                  outcome == 'picker cancel'
                      ? 'Operation cancelled.'
                      : 'Copy verification failed. The previous content is kept; try importing again.',
                ),
                findsOneWidget,
              );
            }
            expect(io.copyCount, 0);
            expect(io.deleted, isEmpty);
            expect(tester.takeException(), isNull);
          } finally {
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
            await store.close();
            await Future<void>.delayed(const Duration(milliseconds: 80));
          }
        });
      },
    );
  }

  testWidgets('recursive discovery finds nested books without importing them', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.runAsync(() async {
      final io = MemoryLibraryAccess();
      final root = io.addRoot('one');
      final folder = LibraryFileReference(
        kind: root.kind,
        locator: '${root.locator}/nested',
        key: 'nested',
        name: 'nested',
        directory: true,
        root: root,
      );
      io.files[folder.locator] = folder;
      io.bytes[folder.locator] = '';
      final book = io.addFile(
        'nested/book.txt',
        'nested-book.txt',
        'nested book',
        root: root,
      );
      io.nestedFiles.add(book.locator);
      final access = PickerAccess(io)..selectedDirectory = root;
      access.directoryEntries[folder.locator] = [book];
      final store = await openPage(tester, scratch, access);
      try {
        await tester.tap(find.text('Choose library folder'));
        await tester.pump();
        await waitFor(
          tester,
          () => idle(tester) && find.text('nested').evaluate().isNotEmpty,
        );
        expect(find.text('nested-book.txt'), findsNothing);
        await tester.tap(find.text('Scan this folder recursively'));
        await tester.pump();
        await waitFor(
          tester,
          () =>
              idle(tester) &&
              find.text('nested-book.txt').evaluate().isNotEmpty,
        );
        expect(await store.localBooks(), isEmpty);
        expect(io.copyCount, 0);
        expect(io.bytes[book.locator], 'nested book');
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await store.close();
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
    });
  });

  for (final choice in ['Cancel', 'Keep both', 'Update this book (replace)']) {
    testWidgets('historical file dialog handles $choice explicitly', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.runAsync(() async {
        final io = MemoryLibraryAccess();
        final access = PickerAccess(io)..selectedDirectory = io.addRoot('one');
        final source = io.addFile('source-one', 'book.txt', 'first version');
        access.selectedFiles = [source];
        final store = await openPage(tester, scratch, access);
        try {
          await importCurrentSelection(tester);
          final first = (await store.localBooks()).single;
          final retained = (await store.localFile(
            first.rootId!,
            first.relativePath!,
          ))!;
          await store.putProgress(
            ProgressCompanion(
              bookId: Value(first.id),
              textOffset: const Value(240),
              updatedAt: const Value(99),
            ),
          );
          final savedProgress = await store.progressOf(first.id);
          final newer = io.addFile(
            'source-two',
            'book.txt',
            'different content',
          );
          access.selectedFiles = [newer];
          await tester.tap(importButton);
          await tester.pump();
          await waitFor(
            tester,
            () => find.byType(AlertDialog).evaluate().isNotEmpty,
          );
          expect(
            find.text('Different content with the same name'),
            findsOneWidget,
          );
          await tester.tap(
            find.descendant(
              of: find.byType(AlertDialog),
              matching: find.text('Update this book (replace)'),
            ),
          );
          await tester.pump();
          await waitFor(tester, () => idle(tester));
          final currentA = (await store.bookById(first.id))!;
          final currentFile = (await store.localFile(
            currentA.rootId!,
            currentA.relativePath!,
          ))!;
          final copiesBefore = io.copyCount;

          access.selectedFiles = [io.files[retained.locator]!];
          await tester.tap(importButton);
          await tester.pump();
          await waitFor(
            tester,
            () => find.byType(AlertDialog).evaluate().isNotEmpty,
          );
          expect(
            find.text('File from a previous book location'),
            findsOneWidget,
          );
          expect(find.textContaining('save a separate copy'), findsOneWidget);
          expect(find.textContaining('old version'), findsNothing);
          expect(
            io.copyCount,
            copiesBefore,
            reason: 'History needs a choice before copying',
          );
          final dialog = find.byType(AlertDialog);
          for (final label in [
            'Cancel',
            'Keep both',
            'Update this book (replace)',
          ]) {
            expect(
              find.descendant(of: dialog, matching: find.text(label)),
              findsOneWidget,
            );
          }
          await tester.tap(
            find.descendant(of: dialog, matching: find.text(choice)),
          );
          await tester.pump();
          await waitFor(tester, () => idle(tester));

          final books = await store.localBooks();
          final afterA = (await store.bookById(first.id))!;
          if (choice == 'Keep both') {
            expect(books, hasLength(2));
            expect(afterA, currentA);
            final b = books.singleWhere((book) => book.id != first.id);
            final bFile = (await store.localFile(b.rootId!, b.relativePath!))!;
            expect(bFile.locator, isNot(retained.locator));
            expect(bFile.locator, isNot(currentFile.locator));
            expect(io.bytes[bFile.locator], 'first version');
          } else if (choice == 'Update this book (replace)') {
            expect(books.single.id, first.id);
            final updatedFile = (await store.localFile(
              afterA.rootId!,
              afterA.relativePath!,
            ))!;
            expect(updatedFile.locator, isNot(retained.locator));
            expect(io.bytes[updatedFile.locator], 'first version');
          } else {
            expect(books.single, currentA);
          }
          expect(io.copyCount, copiesBefore + (choice == 'Cancel' ? 0 : 1));
          expect(await store.progressOf(first.id), savedProgress);
          expect(
            (await store.localBookByOriginalKey(
              first.rootId!,
              first.relativePath!,
            ))!.id,
            first.id,
          );
          expect(io.bytes[retained.locator], 'first version');
          expect(io.bytes[currentFile.locator], 'different content');
          expect(io.bytes[source.locator], 'first version');
          expect(io.bytes[newer.locator], 'different content');
          expect(io.deleted, isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await store.close();
          await Future<void>.delayed(const Duration(milliseconds: 80));
        }
      });
    });
  }

  testWidgets(
    'update conflict preserves the existing book and reading progress',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.runAsync(() async {
        final io = MemoryLibraryAccess();
        final access = PickerAccess(io)..selectedDirectory = io.addRoot('one');
        final original = io.addFile('source-one', 'book.txt', 'first version');
        access.selectedFiles = [original];
        final store = await openPage(tester, scratch, access);
        try {
          await importCurrentSelection(tester);
          final first = (await store.localBooks()).single;
          await store.putProgress(
            ProgressCompanion(
              bookId: Value(first.id),
              textOffset: const Value(240),
              updatedAt: const Value(99),
            ),
          );
          final updated = io.addFile(
            'source-two',
            'book.txt',
            'a newer version',
          );
          access.selectedFiles = [updated];
          await tester.tap(importButton);
          await tester.pump();
          await waitFor(
            tester,
            () => find
                .text('Different content with the same name')
                .evaluate()
                .isNotEmpty,
          );
          expect(find.text('Keep both'), findsOneWidget);
          expect(find.text('Cancel'), findsWidgets);
          await tester.tap(find.text('Update this book (replace)'));
          await tester.pump();
          await waitFor(tester, () => idle(tester));
          final books = await store.localBooks();
          expect(books, hasLength(1));
          expect(books.single.id, first.id);
          expect((await store.progressOf(first.id))!.textOffset, 240);
          expect(books.single.relativePath, isNot(first.relativePath));
          expect(io.bytes[original.locator], 'first version');
          expect(io.bytes[updated.locator], 'a newer version');
          expect(io.copyCount, 2);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await store.close();
          await Future<void>.delayed(const Duration(milliseconds: 80));
        }
      });
    },
  );

  testWidgets('directory migration offers separate exact old-copy cleanup', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.runAsync(() async {
      final io = MemoryLibraryAccess();
      final access = PickerAccess(io)..selectedDirectory = io.addRoot('one');
      final original = io.addFile('source', 'book.txt', 'retained original');
      access.selectedFiles = [original];
      final store = await openPage(tester, scratch, access);
      try {
        await importCurrentSelection(tester);
        final first = (await store.localBooks()).single;
        final firstFile = (await store.localFile(
          first.rootId!,
          first.relativePath!,
        ))!;
        final two = io.addRoot('two');
        access.selectedDirectory = two;
        await tester.tap(find.text('Change library folder'));
        await tester.pump();
        await waitFor(
          tester,
          () => find.text('Delete the old copies?').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('Keep old copies'));
        await tester.pump();
        await waitFor(tester, () => idle(tester));
        final second = (await store.localBooks()).single;
        expect(second.id, first.id);
        expect(second.rootId, first.rootId);
        expect(io.bytes.containsKey(firstFile.locator), isTrue);
        expect(io.deleted, isEmpty);
        final secondFile = (await store.localFile(
          second.rootId!,
          second.relativePath!,
        ))!;
        final unrelated = io.addFile(
          'unrelated',
          'unrelated.txt',
          'unrelated bytes',
          root: two,
        );
        access.selectedDirectory = io.addRoot('three');
        await tester.tap(find.text('Change library folder'));
        await tester.pump();
        await waitFor(
          tester,
          () => find.text('Delete the old copies?').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('Delete old copies'));
        await tester.pump();
        await waitFor(tester, () => idle(tester));
        final third = (await store.localBooks()).single;
        expect(third.id, first.id);
        expect(third.rootId, first.rootId);
        expect(
          (await store.allLocalRoots())
              .singleWhere((r) => r.id == third.rootId)
              .locator,
          'tree:three',
        );
        expect(io.deleted.map((file) => file.locator), [secondFile.locator]);
        expect(io.bytes.containsKey(firstFile.locator), isTrue);
        expect(io.bytes[unrelated.locator], 'unrelated bytes');
        expect(io.bytes[original.locator], 'retained original');
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await store.close();
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
    });
  });
}
