import 'dart:async';
import 'dart:io';

import 'package:fjs/fjs.dart' show ConvertTarget;
import 'package:flutter_test/flutter_test.dart';
import 'package:liber/local/filesystem_library_access.dart';
import 'package:liber/local/library_access.dart';
import 'package:liber/local/local_reader.dart';
import 'package:liber/local/reader_engine.dart';
import 'package:liber/local/reader_restore.dart';
import 'package:liber/source/content_processing.dart';
import 'package:liber/source/native_library.dart';
import 'package:liber/store/database.dart' show ReplaceRule;
import 'package:liber/store/legado_full_backup.dart';
import 'package:liber/store/local_library.dart';
import 'package:liber/store/progress.dart';

import 'legado_full_backup_test.dart' show backupZip, localBook;
import 'local_reader_support.dart';
import 'native_library.dart';
import 'space_test_support.dart';
import 'temp_directory.dart';

/// The reader against the real engine, which is the path the app takes: a
/// generated Chinese TXT on disk, indexed once through the bridge, opened as
/// bounded windows, and opened again from the stored position without a second
/// pass.
///
/// A plain (non-widget) test, because only this binding lets
/// `flutter_rust_bridge`'s work settle.
void main() {
  setUpAll(() => NativeLibrary.initialize(libraryPath: nativeLibraryPath()));

  late Directory root;
  late File file;

  final cachedMtime = DateTime.utc(2025);
  final cachedMtimeMs = cachedMtime.millisecondsSinceEpoch;
  Future<void> setCachedMtime(File file) async {
    // Use a whole second that both File.setLastModified and FileStat preserve.
    await file.setLastModified(cachedMtime);
    expect((await file.stat()).modified.millisecondsSinceEpoch, cachedMtimeMs);
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('liber-reader-native-');
    file = File('${root.path}${Platform.pathSeparator}book.txt');
  });

  tearDown(() async {
    await deleteTempDirectory(root);
  });

  test('真引擎：缓存重开恢复短标题规则，普通正文不重新建索引', () async {
    for (final (raw, expected, titleOnly) in [
      ('第1章 标题\n', '第1章 标题', true),
      ('普通正文\n', '　　普通正文', false),
      ('正文结束\n', '　　正文结束', false),
    ]) {
      final bookFile = File('${root.path}/$expected.txt');
      await bookFile.writeAsString(raw);
      final space = await admittedBook(bookFile);
      addTearDown(space.store.close);
      final engine = RecordingEngine(const NativeReaderEngine());
      LocalReader reader(ContentProcessing processing) => LocalReader(
        engine: engine,
        library: space.library,
        book: space.book,
        processing: processing,
        pageCodeUnits: 32,
        unitCodeUnits: 64,
      );
      final coldRules = _RecordingTitleProcessing();
      final cold = reader(coldRules);
      await cold.open();
      expect(cold.error, isNull);
      expect(cold.text, expected);
      expect(engine.indexPasses, 1);
      await cold.save();
      final saved = await space.store.progressOf(space.book.id);
      final warmRules = _RecordingTitleProcessing();
      final warm = reader(warmRules);
      await warm.open();
      expect(warm.error, isNull);
      expect(warm.text, expected);
      expect(warmRules.titleInputCodeUnits, coldRules.titleInputCodeUnits);
      expect(warm.position!.textOffset, 0);
      expect(warm.position!.chapterKey, cold.position!.chapterKey);
      expect(await space.store.progressOf(space.book.id), saved);
      expect(engine.indexPasses, titleOnly ? 2 : 1);
    }
  });

  test('真引擎：缓存重开后从前言双向跨越仅有标题的章节', () async {
    const heading = '第1章 标题';
    await file.writeAsString('甲行\n$heading\n');
    final space = await admittedBook(file);
    addTearDown(space.store.close);
    final engine = RecordingEngine(const NativeReaderEngine());
    LocalReader reader() => LocalReader(
      engine: engine,
      library: space.library,
      book: space.book,
      processing: literalProcessing([(pattern: '标题', replacement: '正文替换')]),
      pageCodeUnits: 32,
      unitCodeUnits: 64,
    );
    await reader().open();
    final warm = reader();
    await warm.open();
    expect(warm.error, isNull);
    expect(warm.text, '　　甲行');
    await warm.next();
    expect(warm.text, heading);
    expect(warm.position!.textOffset, 3);
    await warm.previous();
    expect(warm.text, '　　甲行');
    expect(warm.position!.textOffset, 0);
    expect(engine.indexPasses, 2);
  });

  for (final prefaceLength in [28, 29, 30]) {
    test('真引擎：跨块标题数字完整，前言长度 $prefaceLength', () async {
      const heading = '第𝟏章 标题';
      final preface = '甲' * prefaceLength;
      await file.writeAsString('$preface\n$heading\n');
      final space = await admittedBook(file);
      addTearDown(space.store.close);
      final engine = RecordingEngine(const NativeReaderEngine());
      LocalReader reader() => LocalReader(
        engine: engine,
        library: space.library,
        book: space.book,
        processing: literalProcessing([(pattern: '标题', replacement: '正文替换')]),
        pageCodeUnits: 32,
        unitCodeUnits: 64,
        readChunkCodeUnits: 32,
      );
      await reader().open();
      final warm = reader();
      await warm.open();
      expect(warm.error, isNull);
      expect(warm.text, '　　$preface');
      await warm.next();
      expect(warm.error, isNull);
      expect(warm.text, heading);
      expect(warm.position!.textOffset, prefaceLength + 1);
      await warm.previous();
      expect(warm.text, '　　$preface');
      expect(warm.position!.textOffset, 0);
      expect(engine.indexPasses, 2);
      expect(engine.largestRead, lessThanOrEqualTo(64));
    });
  }

  for (final (priorReplacement, replaceCurrent, deletePreface, currentLength)
      in <(String?, bool, bool, int)>[
        (null, false, false, 15),
        (null, true, false, 15),
        ('', false, false, 15),
        ('', true, false, 15),
        ('', true, true, 15),
        ('', false, false, 45),
        ('', false, true, 45),
        ('早\n', false, false, 15),
        ("${'\u00a0' * 14}早\n", false, false, 15),
        ("${'\u00a0' * 15}早\n", false, false, 15),
        ("${'\u00a0' * 17}早\n", false, true, 15),
        ("${'\u00a0' * 15}早\n", false, false, 45),
        ("${'\u0085' * 14}早\n", false, false, 15),
        ("${'\u0085' * 15}早\n", false, false, 15),
        ("${'\u0085' * 15}早\n", false, true, 15),
      ]) {
    final firstUnit = priorReplacement != null && priorReplacement.isNotEmpty
        ? priorReplacement.codeUnitAt(0).toRadixString(16)
        : null;
    test(
      '真引擎：重建目录后翻回上一页，前行替换=${priorReplacement?.trim()}/$firstUnit/${priorReplacement?.length} 当前行=$currentLength/$replaceCurrent 删除前言=$deletePreface',
      () async {
        final preface = '甲' * 29;
        final prior = '乙' * 15;
        final text =
            '$preface\n第1章 标题\n$prior\n${'丙' * currentLength}\n${'丁' * 15}\n${'戊' * 15}\n';
        await file.writeAsString(text);
        final space = await admittedBook(file);
        addTearDown(space.store.close);
        final engine = RecordingEngine(const NativeReaderEngine());
        LocalReader reader() => LocalReader(
          engine: engine,
          library: space.library,
          book: space.book,
          processing: literalProcessing([
            if (priorReplacement != null)
              (
                pattern: priorReplacement.isEmpty ? prior : '$prior\n',
                replacement: priorReplacement,
              ),
            if (replaceCurrent) (pattern: '丙丙', replacement: '己'),
            if (deletePreface) (pattern: preface, replacement: ''),
          ]),
          pageCodeUnits: 17,
          unitCodeUnits: 64,
        );
        await reader().open();
        final savedOffset = text.indexOf('丙');
        expect(savedOffset, 53);
        await space.library.saveProgressRecord(
          space.book.id,
          recordAt(text, savedOffset),
        );
        final warm = reader();
        await warm.open();
        expect(warm.error, isNull);
        expect(warm.position!.textOffset, savedOffset);
        expect(engine.indexPasses, 1);
        final currentPage = warm.text;
        final saved = await space.store.progressOf(space.book.id);
        expect(currentPage, startsWith(replaceCurrent ? '　　己' : '　　丙'));
        await warm.previous();
        expect(warm.error, isNull);
        expect(engine.indexPasses, 2);
        if (deletePreface) {
          expect(warm.text, currentPage);
          expect(warm.position!.textOffset, savedOffset);
          expect(await space.store.progressOf(space.book.id), saved);
          return;
        }
        final priorPageIsBlank =
            priorReplacement == '' ||
            (priorReplacement?.startsWith('\u00a0' * 15) ?? false) ||
            (priorReplacement?.startsWith('\u0085' * 15) ?? false);
        final expectedOffset = priorPageIsBlank ? 0 : text.indexOf(prior);
        if (priorPageIsBlank) {
          expect(warm.text, '　　${'甲' * 15}');
        } else if (priorReplacement == null) {
          expect(warm.text, '　　$prior');
        } else {
          expect(warm.text, startsWith('　　${priorReplacement.trimRight()}'));
        }
        expect(warm.position!.textOffset, expectedOffset);
        expect(
          (await space.store.progressOf(space.book.id))!.textOffset,
          expectedOffset,
        );
      },
    );
  }

  for (final (ending, headingLength) in [('\n', 64), ('\r\n', 63)]) {
    test('真引擎：缓存重开识别跨单元边界的 ${ending.length} 字符标题换行', () async {
      const suffix = ' 第1章 标题';
      final heading = '${'甲' * (headingLength - suffix.length)}$suffix';
      await file.writeAsString('$heading$ending第2章 正文$ending丙行$ending');
      final space = await admittedBook(file);
      addTearDown(space.store.close);
      final engine = RecordingEngine(const NativeReaderEngine());
      LocalReader reader(ContentProcessing processing) => LocalReader(
        engine: engine,
        library: space.library,
        book: space.book,
        processing: processing,
        pageCodeUnits: 32,
        unitCodeUnits: 64,
        readChunkCodeUnits: 32,
      );
      final coldRules = _RecordingTitleProcessing();
      final cold = reader(coldRules);
      await cold.open();
      expect(cold.error, isNull);
      expect(cold.text, '甲' * 32);
      expect(coldRules.titleInputCodeUnits, isNotEmpty);
      final warmRules = _RecordingTitleProcessing();
      final warm = reader(warmRules);
      await warm.open();
      expect(warm.error, isNull);
      expect(warm.text, cold.text);
      expect(warmRules.titleInputCodeUnits, coldRules.titleInputCodeUnits);
      expect(warm.position!.textOffset, 0);
      expect(engine.largestRead, lessThanOrEqualTo(64));
    });
  }

  test('真引擎：超长标题后的跨窗口空行不会遮住标题或改写存档', () async {
    final heading = '${'甲' * 65} 第1章 标题';
    final next = '第2章 正文\n丙行\n';
    final text = '$heading\n${' \n' * 97}$next';
    await file.writeAsString(text);
    final space = await admittedBook(file);
    addTearDown(space.store.close);
    final separator = heading.length + 1 + 66;
    await space.library.saveProgressRecord(
      space.book.id,
      recordAt(text, separator),
    );
    final saved = await space.store.progressOf(space.book.id);
    final engine = RecordingEngine(const NativeReaderEngine());
    LocalReader reader() => LocalReader(
      engine: engine,
      library: space.library,
      book: space.book,
      processing: literalProcessing([(pattern: 'ZZZ', replacement: 'Q')]),
      pageCodeUnits: 32,
      unitCodeUnits: 64,
      readChunkCodeUnits: 32,
    );
    final cold = reader();
    final opened = reader();
    for (final open in [cold, opened]) {
      await open.open();
      expect(open.error, isNull);
      expect(open.text, '甲' * 32);
      expect(open.notices, [LocalReaderNotice.readerDeletedPosition]);
      expect(open.position!.textOffset, 0);
      expect(await space.store.progressOf(space.book.id), saved);
      expect(engine.largestRead, lessThanOrEqualTo(open.unitCodeUnits));
    }
    await opened.next();
    await opened.next();
    expect(opened.text, '甲 第1章 标题');
    await opened.next();
    expect(opened.text, '　　丙行');
    expect(opened.position!.textOffset, text.indexOf('丙行'));
    await opened.previous();
    expect(opened.text, '甲 第1章 标题');
  });

  for (final useReplaceRule in [true, false]) {
    test(
      'oversized heading and NBSP with useReplaceRule=$useReplaceRule',
      () async {
        final heading = '${'甲' * 65} 第1章 标题';
        await file.writeAsString('$heading\n${'\u00a0\n' * 97}');
        final space = await admittedBook(file);
        addTearDown(space.store.close);
        final engine = RecordingEngine(const NativeReaderEngine());
        final reader = LocalReader(
          engine: engine,
          library: space.library,
          book: space.book,
          processing: literalProcessing([], useReplaceRule: useReplaceRule),
          pageCodeUnits: 32,
          unitCodeUnits: 64,
          readChunkCodeUnits: 32,
        );
        await reader.open();
        expect(reader.error, isNull);
        if (useReplaceRule) {
          expect(reader.text, '甲' * 32);
          expect(reader.position!.textOffset, 0);
        } else {
          expect(reader.text, startsWith('　　 '));
          expect(reader.position!.textOffset, heading.length + 1);
        }
      },
    );
  }

  test(
    'oversized heading survives a long blank body with nonmatching rules',
    () async {
      final heading = '${'甲' * 65} 第1章 标题';
      await file.writeAsString('$heading\n${' \n' * 97}');
      final space = await admittedBook(file);
      addTearDown(space.store.close);
      final engine = RecordingEngine(const NativeReaderEngine());
      final reader = LocalReader(
        engine: engine,
        library: space.library,
        book: space.book,
        processing: literalProcessing([(pattern: 'ZZZ', replacement: 'Q')]),
        pageCodeUnits: 32,
        unitCodeUnits: 64,
        readChunkCodeUnits: 32,
      );
      await reader.open();
      expect(reader.error, isNull);
      expect(reader.text, '甲' * 32);
      expect(reader.position!.textOffset, 0);
      await reader.next();
      await reader.next();
      expect(reader.text, '甲 第1章 标题');
      expect(reader.hasNext, isFalse);
      expect(engine.largestRead, lessThanOrEqualTo(64));
    },
  );

  for (final rulesEnabled in [false, true]) {
    test(
      'oversized heading scans one long separator line (rules=$rulesEnabled)',
      () async {
        final heading = '${'a' * 102400} 第1章 标题';
        const blankLength = 1024 * 1024;
        final bodyStart = heading.length + 1;
        await file.writeAsString('$heading\n${' ' * blankLength}');
        final space = await admittedBook(file);
        addTearDown(space.store.close);
        final engine = RecordingEngine(const NativeReaderEngine());
        final reader = LocalReader(
          engine: engine,
          library: space.library,
          book: space.book,
          processing: literalProcessing([
            if (rulesEnabled) (pattern: 'ZZZ', replacement: 'Q'),
          ]),
        );
        await reader.open();
        expect(reader.error, isNull);
        expect(reader.text, 'a' * reader.pageCodeUnits);
        expect(
          engine.largestRead,
          lessThanOrEqualTo(reader.readChunkCodeUnits),
        );
        // In this fixture the whole ASCII body shares one line-start anchor.
        // Each independent window must decode its prefix again from that anchor.
        final bodyWindowCodeUnits = engine.reads
            .where((read) => read.textOffset >= bodyStart)
            .fold(
              0,
              (sum, read) =>
                  sum + read.textOffset - bodyStart + read.maxCodeUnits,
            );
        expect(bodyWindowCodeUnits, lessThanOrEqualTo(2 * blankLength));
        expect(engine.separatorScans, 1);
      },
    );
  }

  test('真引擎：大段分隔必须按正文分段运行空白替换规则', () async {
    final heading = '${'甲' * 65} 第1章 标题';
    await file.writeAsString('$heading\n${' \n' * 97}');
    final space = await admittedBook(file);
    addTearDown(space.store.close);
    const rule = ReplaceRule(
      id: 'blank-segment',
      name: '空白分段',
      groupName: '',
      pattern: r'^\n{32}$',
      replacement: '分隔替换',
      scope: null,
      excludeScope: null,
      scopeTitle: false,
      scopeContent: true,
      isEnabled: true,
      isRegex: true,
      timeoutMillisecond: 0,
      ruleOrder: 0,
    );
    final engine = RecordingEngine(const NativeReaderEngine());
    final reader = LocalReader(
      engine: engine,
      library: space.library,
      book: space.book,
      processing: ContentProcessing(
        rules: const ReplaceRuleSet(titleRules: [], contentRules: [rule]),
        bookName: '本地书',
      ),
      pageCodeUnits: 32,
      unitCodeUnits: 64,
      readChunkCodeUnits: 32,
    );
    await reader.open();
    expect(reader.error, isNull);
    expect(reader.text, '　　分隔替换');
    expect(reader.hasNext, isTrue);
    await reader.next();
    expect(reader.error, isNull);
    expect(reader.text, '　　分隔替换');
    expect(engine.largestRead, lessThanOrEqualTo(64));
  });

  for (final ending in ['', '\r\n']) {
    test(
      'rule sees a whole trimmed oversized separator line (LF=${ending.isNotEmpty})',
      () async {
        final heading = '${'甲' * 65} 第1章 标题';
        final separator = '${'\u00a0' * 257}$ending';
        final bodyStart = heading.length + 1;
        final later = ending.isEmpty ? '' : '丙行\n';
        await file.writeAsString('$heading\n$separator$later');
        final space = await admittedBook(file);
        addTearDown(space.store.close);
        final rule = ReplaceRule(
          id: 'separator-line',
          name: '分隔行',
          groupName: '',
          pattern: ending.isEmpty ? r'^$' : r'^\n$',
          replacement: '分隔替换',
          scope: null,
          excludeScope: null,
          scopeTitle: false,
          scopeContent: true,
          isEnabled: true,
          isRegex: true,
          timeoutMillisecond: 0,
          ruleOrder: 0,
        );
        final engine = RecordingEngine(const NativeReaderEngine());
        final reader = LocalReader(
          engine: engine,
          library: space.library,
          book: space.book,
          processing: ContentProcessing(
            rules: ReplaceRuleSet(titleRules: [], contentRules: [rule]),
            bookName: '本地书',
          ),
          pageCodeUnits: 32,
          unitCodeUnits: 64,
          readChunkCodeUnits: 32,
        );
        await reader.open();
        expect(reader.error, isNull);
        expect(reader.text, '　　分隔替换');
        expect(reader.position!.textOffset, bodyStart);
        expect(engine.separatorScans, 1);
        if (later.isNotEmpty) {
          await reader.next();
          expect(reader.text, '　　丙行');
          expect(reader.position!.textOffset, bodyStart + separator.length);
          await reader.previous();
          expect(reader.text, '　　分隔替换');
          expect(reader.position!.textOffset, bodyStart);
        }
      },
    );
  }

  test('deleted real body does not make a chapter separator-only', () async {
    final heading = '${'甲' * 65} 第1章 标题';
    final text = '$heading\n${' ' * 257}\n丙行\n';
    await file.writeAsString(text);
    final space = await admittedBook(file);
    addTearDown(space.store.close);
    final savedLine = text.indexOf('丙行');
    await space.library.saveProgressRecord(
      space.book.id,
      recordAt(text, savedLine),
    );
    final saved = await space.store.progressOf(space.book.id);
    final reader = LocalReader(
      engine: const NativeReaderEngine(),
      library: space.library,
      book: space.book,
      processing: literalProcessing([(pattern: '丙行', replacement: '')]),
      pageCodeUnits: 32,
      unitCodeUnits: 64,
      readChunkCodeUnits: 32,
    );
    await reader.open();
    expect(reader.error, isNull);
    expect(reader.text, isEmpty);
    expect(reader.position!.textOffset, isNot(0));
    expect(reader.notices, [LocalReaderNotice.readerDeletedPosition]);
    expect(await space.store.progressOf(space.book.id), saved);
  });

  test('真引擎：同一 TXT 冷重索引后仍显示被识别为标题的原行', () async {
    const heading = '第1章第2行，目标正文。';
    const text = '第1章 标题\n$heading\n第1章第3行，下一行。\n';
    await file.writeAsString(text);
    final space = await admittedBook(file);
    addTearDown(space.store.close);
    final engine = RecordingEngine(const NativeReaderEngine());
    await space.library.saveProgressRecord(
      space.book.id,
      recordAt(text, 7, chapterKey: '7', chapterIndex: 1),
    );
    final plain = LocalReader(
      engine: engine,
      library: space.library,
      book: space.book,
    );
    await plain.open();
    expect(plain.error, isNull);
    expect(plain.text, startsWith(heading));
    expect(engine.indexPasses, 1);
    final stored = await space.store.progressOf(space.book.id);

    // Invalidate the index, not the restored position: the TXT bytes are the
    // same, and the next session will get the TOC from the real scanner again.
    await file.setLastModified(
      (await file.lastModified()).subtract(const Duration(minutes: 1)),
    );
    final reopened = LocalReader(
      engine: engine,
      library: space.library,
      book: space.book,
      processing: literalProcessing([]),
    );
    await reopened.open();

    expect(reopened.error, isNull);
    expect(engine.indexPasses, 2);
    expect(reopened.notices, isEmpty);
    expect((reopened.position!.textOffset, reopened.text), (7, heading));
    expect((await space.store.bookById(space.book.id))!.needsRelink, isFalse);
    expect(await space.store.progressOf(space.book.id), stored);

    await reopened.save();
    final saved = (await space.library.progressRecordOf(space.book.id))!;
    expect(saved.textOffset, 7);
    expect(saved.lineIndex, 1);
    expect(saved.offsetInLine, 0);
    expect(saved.textLength, 32);
    expect(saved.chapterKey, '7');
    expect(saved.chapterIndex, 1);
    expect(saved.anchor, heading);
  });

  test('真引擎：Windows C4 冷开保留标题匹配之前的原行前缀', () async {
    const heading = 'C4 Alpha 第1章第2行，用于 Windows 书库迁移复验。';
    const text =
        '第1章 C4 Alpha\n'
        'C4 Alpha 第1章第1行，用于 Windows 书库迁移复验。\n'
        '$heading\n'
        'C4 Alpha 第1章第3行，用于 Windows 书库迁移复验。\n';
    await file.writeAsString(text);
    final space = await admittedBook(file);
    addTearDown(space.store.close);
    final engine = RecordingEngine(const NativeReaderEngine());
    await space.library.saveProgressRecord(
      space.book.id,
      recordAt(text, 48, chapterKey: '48', chapterIndex: 2),
    );
    final reader = LocalReader(
      engine: engine,
      library: space.library,
      book: space.book,
      processing: literalProcessing([]),
    );
    await reader.open();

    expect(engine.indexPasses, 1);
    expect(reader.error, isNull);
    expect(reader.notices, isEmpty);
    expect((reader.position!.textOffset, reader.text), (48, heading));
  });

  test('真引擎：重联后打开被删除的分隔行会提示，但不覆盖导入进度', () async {
    const heading = '第1章 标题';
    await file.writeAsString('$heading\n \n第2章 正文\n甲行\n');
    final space = await TestSpace.create();
    addTearDown(space.delete);
    const access = FileSystemLibraryAccess();
    final library = LocalLibrary(space.store, access: access);
    await LegadoFullBackupImport(space.store).importArchive(
      LegadoBackupArchive.decode(
        backupZip(
          books: [
            {
              ...localBook(
                'content://fixture/document/moved',
                originName: 'book.txt',
              ),
              'durChapterIndex': 0,
              'durChapterPos': 7,
              'durChapterTime': 42,
            },
          ],
        ),
      ),
    );
    await library.load();
    final unresolved = (await space.store.localBooks()).single;
    expect(unresolved.needsRelink, isTrue);
    final imported = (await space.store.progressOf(unresolved.id))!;
    expect(imported.textOffset, 7);
    final managed = await Directory('${space.directory.path}/library').create();
    Future<LibraryConflictChoice> unexpected(
      LibraryImportConflict conflict,
    ) async => throw StateError('Unexpected conflict: ${conflict.name}');
    await library.selectLocation(
      LibraryLocation(
        kind: LibraryLocationKind.filesystem,
        locator: managed.path,
        identity: managed.path,
        displayName: 'fixture',
      ),
      transfer: LibraryTransfer(id: 'separator-library'),
      resolveConflict: unexpected,
    );
    final linked = await library.relinkBook(
      unresolved.id,
      await access.source(file.path),
      transfer: LibraryTransfer(id: 'separator-relink'),
      resolveConflict: unexpected,
    );
    expect(linked.id, unresolved.id);
    expect(await space.store.progressOf(linked.id), imported);
    LocalReader reader() => LocalReader(
      engine: NativeReaderEngine(
        acquireRead: () async =>
            access.acquireRead((await library.fileReferenceOf(linked))!),
      ),
      library: library,
      book: linked,
      processing: literalProcessing([]),
    );
    final opened = reader();
    await opened.open();
    expect(opened.error, isNull);
    expect((opened.position!.textOffset, opened.text), (0, heading));
    expect(await space.store.progressOf(linked.id), imported);
    expect(opened.notices, [LocalReaderNotice.readerDeletedPosition]);

    await opened.save();
    expect((await space.store.progressOf(linked.id))!.textOffset, 0);
    final managedFile = File(linked.path);
    await managedFile.setLastModified(
      (await managedFile.lastModified()).subtract(const Duration(minutes: 1)),
    );
    final fromHeading = reader();
    await fromHeading.open();
    expect(fromHeading.error, isNull);
    expect(fromHeading.text, heading);
    expect(fromHeading.notices, isEmpty);
  });

  test('真引擎：跨 32 码元边界的 emoji 不破坏标题锚点和搬行恢复', () async {
    final prefix = '第1章${'甲' * 28}';
    final heading = '$prefix📚乙';
    final text = '$heading\n第2章 终点\n';
    await file.writeAsString(text);
    final space = await admittedBook(file);
    addTearDown(space.store.close);
    final engine = RecordingEngine(const NativeReaderEngine());
    LocalReader reader() => LocalReader(
      engine: engine,
      library: space.library,
      book: space.book,
      processing: literalProcessing([]),
      readChunkCodeUnits: 32,
    );
    final first = reader();
    await first.open();
    expect(first.error, isNull);
    expect(first.text, heading);
    await first.save();
    final saved = (await space.library.progressRecordOf(space.book.id))!;

    await file.writeAsString('前言\n$text');
    final reopened = reader();
    await reopened.open();

    expect(reopened.error, isNull);
    expect(engine.indexPasses, 2);
    expect(reopened.notices, [LocalReaderNotice.readerRestoreRelocated]);
    expect((reopened.position!.textOffset, reopened.text), (3, heading));
    expect(saved.anchor, prefix);
    expect(
      (await space.library.progressRecordOf(space.book.id))!.anchor,
      prefix,
    );
  });

  test('真引擎：仅标题前后翻页不拆开 emoji，也不移动原行进度', () async {
    final firstPage = '甲' * 4095;
    final secondPage = '📚${'乙' * 4093}';
    const lastPage = '📖 第1章 标题';
    final heading = '$firstPage$secondPage$lastPage';
    await file.writeAsString('$heading\n第2章 正文\n甲行\n');
    final space = await admittedBook(file);
    addTearDown(space.store.close);
    final reader = LocalReader(
      engine: const NativeReaderEngine(),
      library: space.library,
      book: space.book,
      processing: literalProcessing([]),
    );
    await reader.open();

    void expectTitlePage(String expected) {
      expect(reader.error, isNull);
      expect(reader.text, expected);
      expect(reader.position!.textOffset, 0);
      expect(reader.position!.anchor, '甲' * 32);
    }

    expectTitlePage(firstPage);
    await reader.next();
    expectTitlePage(secondPage);
    await reader.next();
    expectTitlePage(lastPage);
    await reader.next();
    expect(reader.text, '　　甲行');
    await reader.previous();
    expectTitlePage(lastPage);
    await reader.previous();
    expectTitlePage(secondPage);
    await reader.previous();
    expectTitlePage(firstPage);
    expect(reader.hasPrevious, isFalse);
    final saved = (await space.library.progressRecordOf(space.book.id))!;
    expect(saved.textOffset, 0);
    expect(saved.anchor, '甲' * 32);
  });

  test('真引擎：超长单行标题的首屏不物化整行', () async {
    final firstPage = '甲' * 4095;
    // The default TOC rule matches only the suffix, but the reader displays
    // the original line. The emoji straddles the default 4096-unit page cut.
    final text = '$firstPage📚${'乙' * 204800} 第1章 标题';
    await file.writeAsString(text);
    final space = await admittedBook(file);
    addTearDown(space.store.close);
    final stored = recordAt(text, 4100);
    await space.library.saveProgressRecord(space.book.id, stored);
    final engine = RecordingEngine(const NativeReaderEngine());
    final processing = _RecordingTitleProcessing();
    LocalReader openReader() => LocalReader(
      engine: engine,
      library: space.library,
      book: space.book,
      processing: processing,
    );
    final reader = openReader();
    expect(text.length, greaterThan(reader.unitCodeUnits));

    await reader.open();

    void expectRawPosition(ProgressRecord position) {
      expect((position.chapterKey, position.chapterIndex), ('0', 0));
      expect(
        (position.textOffset, position.lineIndex, position.offsetInLine),
        (stored.textOffset, stored.lineIndex, stored.offsetInLine),
      );
      expect(position.textLength, stored.textLength);
      expect(position.anchor, stored.anchor);
    }

    expect(reader.error, isNull);
    expect(reader.notices, isEmpty);
    expect(reader.text, firstPage);
    expect(reader.hasNext, isTrue);
    expectRawPosition(reader.position!);
    // Individually bounded engine windows used to be concatenated and the
    // entire document passed to the title entry as a single input.
    expect(processing.titleInputCodeUnits, isEmpty);
    expect(engine.largestRead, lessThanOrEqualTo(reader.pageCodeUnits + 2));

    final readsBeforeNext = engine.reads.length;
    await reader.next();
    expect(engine.reads.length - readsBeforeNext, 1);
    final secondPage = reader.text;
    expect(secondPage, startsWith('📚'));
    final readsBeforePrevious = engine.reads.length;
    await reader.previous();
    expect(engine.reads.length - readsBeforePrevious, 1);
    expect(reader.text, firstPage);
    await reader.next();
    expect(reader.text, secondPage);

    final rendered = StringBuffer(firstPage)..write(secondPage);
    while (reader.hasNext && rendered.length < text.length) {
      await reader.next();
      expect(reader.text, isNotEmpty);
      expect(reader.text, isNot(contains('\uFFFD')));
      expect(reader.text.length, lessThanOrEqualTo(reader.pageCodeUnits + 1));
      rendered.write(reader.text);
    }
    expect(rendered.toString(), text);
    expect(reader.text, endsWith(' 第1章 标题'));
    expect(reader.hasNext, isFalse);
    expectRawPosition(reader.position!);
    expect(processing.titleInputCodeUnits, isEmpty);
    await reader.save();
    expectRawPosition((await space.library.progressRecordOf(space.book.id))!);
    final stat = (await space.library.statBook(space.book))!;
    final index = await space.library.fileIndex(space.book);
    expect(index.describes(stat.modifiedAt), isTrue);

    final reopened = openReader();
    await reopened.open(); // Same mtime; the stored anchors contain no TOC.
    expect(engine.indexPasses, 2);
    expect(reopened.error, isNull);
    expect(reopened.notices, isEmpty);
    expect(reopened.text, firstPage);
    expectRawPosition(reopened.position!);
    expect(processing.titleInputCodeUnits, isEmpty);
  });

  test('真引擎：超长标题的原页与后续正文可以往返', () async {
    final firstPage = '甲' * 31;
    const suffix = ' 第1章 标题';
    final heading = '$firstPage📚${'乙' * 40}�$suffix';
    await file.writeAsString(
      '$heading\r\n第2章 正文\r\n书行\n第3章 后续\n${'普通正文\n' * 20}',
    );
    final space = await admittedBook(file);
    addTearDown(space.store.close);
    final engine = RecordingEngine(const NativeReaderEngine());
    final processing = _RecordingTitleProcessing();
    LocalReader makeReader() => LocalReader(
      engine: engine,
      library: space.library,
      book: space.book,
      processing: processing,
      pageCodeUnits: 32,
      unitCodeUnits: 64,
    );

    final reader = makeReader();
    await reader.open();
    expect(reader.error, isNull);
    expect(reader.text, firstPage);
    expect(reader.position!.anchor, firstPage);
    final beforeScript = engine.reads.length;
    await reader.applyScript(ConvertTarget.traditionalTaiwan);
    expect(engine.reads.length, beforeScript);
    expect(reader.text, firstPage);

    await reader.next();
    expect(reader.text, '📚${'乙' * 31}');
    await reader.next();
    final lastPage = '${'乙' * 9}�$suffix';
    expect(reader.text, lastPage);
    await reader.next();
    expect(reader.text, '　　書行');
    await reader.previous();
    expect(reader.text, lastPage);
    await reader.next();
    expect(reader.text, '　　書行');
    expect(processing.titleInputCodeUnits, isEmpty);

    final reopened = makeReader();
    await reopened.open();
    expect(reopened.error, isNull);
    expect(engine.indexPasses, 2, reason: '定位后续正文时经过超长行，补读一次目录');
  });

  test('真引擎：缓存打开后双向进入超长标题及其分隔行', () async {
    final before = '甲行\n';
    final firstPage = '甲' * 31;
    const suffix = ' 第1章 标题';
    final heading = '$firstPage📚${'乙' * 40}$suffix';
    const separator = ' \n';
    final text = '$before$heading\n$separator第2章 正文\n丙行\n';
    await file.writeAsString(text);
    final space = await admittedBook(file);
    addTearDown(space.store.close);
    final engine = RecordingEngine(const NativeReaderEngine());
    final processing = _RecordingTitleProcessing();
    LocalReader makeReader() => LocalReader(
      engine: engine,
      library: space.library,
      book: space.book,
      processing: processing,
      pageCodeUnits: 32,
      unitCodeUnits: 64,
    );

    // The first open writes only the anchors, not the TOC.
    await makeReader().open();
    final reader = makeReader();
    await reader.open();
    expect(reader.error, isNull);
    expect(reader.text, '　　甲行');
    expect(engine.indexPasses, 1);
    await reader.next();
    expect(reader.text, firstPage);
    expect(reader.position!.textOffset, before.length);
    expect(engine.indexPasses, 2);
    await reader.previous();
    expect(reader.text, '　　甲行');
    await reader.next();
    expect(reader.text, firstPage);
    expect(engine.indexPasses, 2);

    final lastPage = '${'乙' * 9}$suffix';
    await reader.next();
    expect(reader.text, '📚${'乙' * 31}');
    await reader.next();
    expect(reader.text, lastPage);
    await reader.next();
    expect(reader.text, '　　丙行');
    await reader.previous();
    expect(reader.text, lastPage);
    expect(engine.indexPasses, 2);

    // A cached open after the giant line must classify it before going back.
    final after = text.indexOf('丙行');
    await space.library.saveProgressRecord(
      space.book.id,
      recordAt(text, after),
    );
    final backwards = makeReader();
    await backwards.open();
    expect(backwards.text, '　　丙行');
    expect(engine.indexPasses, 3);
    await backwards.previous();
    expect(backwards.text, lastPage);
    expect(backwards.position!.textOffset, before.length);
    expect(engine.indexPasses, 3);

    final separatorStart = before.length + heading.length + 1;
    await space.library.saveProgressRecord(
      space.book.id,
      recordAt(text, separatorStart),
    );
    final fromSeparator = makeReader();
    await fromSeparator.open();
    expect(fromSeparator.error, isNull);
    expect(fromSeparator.text, firstPage);
    expect(fromSeparator.notices, [LocalReaderNotice.readerDeletedPosition]);
    expect(fromSeparator.position!.textOffset, before.length);
    expect(
      (await space.library.progressRecordOf(space.book.id))!.textOffset,
      separatorStart,
    );
    expect(processing.titleInputCodeUnits, isEmpty);
    expect(engine.largestRead, lessThanOrEqualTo(reader.unitCodeUnits));
  });

  test('真引擎：超长标题倒数第二页连按两次只到末页', () async {
    const suffix = ' 第1章 标题';
    final heading = '${'甲' * 31}📚${'乙' * 40}$suffix';
    await file.writeAsString(heading);
    final space = await admittedBook(file);
    addTearDown(space.store.close);
    final stored = recordAt(heading, 35).withAnchor('甲' * 31);
    await space.library.saveProgressRecord(space.book.id, stored);
    final engine = _GatedNativeReaderEngine();
    final reader = LocalReader(
      engine: engine,
      library: space.library,
      book: space.book,
      processing: literalProcessing([]),
      pageCodeUnits: 32,
      unitCodeUnits: 64,
    );
    await reader.open();
    await reader.next();
    final penultimate = '📚${'乙' * 31}';
    expect(reader.text, penultimate);

    final gate = engine.holdNextRead();
    final next = reader.next();
    await gate.entered.future;
    final extraNext = reader.next();
    gate.release.complete();
    await Future.wait([next, extraNext]);

    expect(reader.text, '${'乙' * 9}$suffix');
    expect(reader.hasNext, isFalse);
    expect(reader.position!.textOffset, stored.textOffset);
    expect(reader.position!.anchor, stored.anchor);
    final saved = (await space.library.progressRecordOf(space.book.id))!;
    expect(saved.textOffset, stored.textOffset);
    expect(saved.offsetInLine, stored.offsetInLine);
    expect(saved.anchor, stored.anchor);
    await reader.previous();
    expect(reader.text, penultimate);
    expect(reader.position!.textOffset, stored.textOffset);
  });

  test('真引擎：从缓存连按两次进入超长标题只补读一次目录', () async {
    const before = '甲行\n';
    final heading = '${'甲' * 31}📚${'乙' * 40} 第1章 标题';
    await file.writeAsString('$before$heading');
    final space = await admittedBook(file);
    addTearDown(space.store.close);
    final engine = _GatedNativeReaderEngine();
    LocalReader makeReader() => LocalReader(
      engine: engine,
      library: space.library,
      book: space.book,
      processing: literalProcessing([]),
      pageCodeUnits: 32,
      unitCodeUnits: 64,
    );

    await makeReader().open();
    final reader = makeReader();
    await reader.open();
    expect(reader.text, '　　甲行');
    expect(engine.indexPasses, 1);

    final gate = engine.holdNextIndex();
    final first = reader.next();
    final second = reader.next();
    await gate.entered.future;
    gate.release.complete();
    await Future.wait([first, second]);

    expect(engine.indexPasses, 2);
    final secondPage = '📚${'乙' * 31}';
    expect(reader.text, secondPage);
    expect(reader.position!.textOffset, before.length);

    final readGate = engine.holdNextRead();
    final next = reader.next();
    await readGate.entered.future;
    final previous = reader.previous();
    readGate.release.complete();
    await Future.wait([next, previous]);
    expect(reader.text, secondPage);
    expect(reader.position!.textOffset, before.length);
    expect(engine.indexPasses, 2);
  });

  test('真引擎：超长标题末页读取失败后，队列从上一成功页重试', () async {
    const suffix = ' 第1章 标题';
    final heading = '${'甲' * 31}📚${'乙' * 40}$suffix';
    await file.writeAsString(heading);
    final space = await admittedBook(file);
    addTearDown(space.store.close);
    final stored = recordAt(heading, 35).withAnchor('甲' * 31);
    await space.library.saveProgressRecord(space.book.id, stored);
    final engine = _GatedNativeReaderEngine();
    final reader = LocalReader(
      engine: engine,
      library: space.library,
      book: space.book,
      processing: literalProcessing([]),
      pageCodeUnits: 32,
      unitCodeUnits: 64,
    );
    await reader.open();
    await reader.next();
    expect(reader.text, '📚${'乙' * 31}');
    final failure = StateError('One-shot heading page read failure');
    final gate = engine.holdNextRead();
    final failed = expectLater(reader.next(), throwsA(same(failure)));
    await gate.entered.future;
    final next = reader.next();
    gate.release.completeError(failure);
    await Future.wait([failed, next]);

    expect(reader.text, '${'乙' * 9}$suffix');
    expect(reader.hasNext, isFalse);
    expect(reader.position!.textOffset, stored.textOffset);
    expect(reader.position!.anchor, stored.anchor);
    final saved = (await space.library.progressRecordOf(space.book.id))!;
    expect(saved.textOffset, stored.textOffset);
    expect(saved.offsetInLine, stored.offsetInLine);
    expect(engine.reads.last.textOffset, 63);
  });

  test('真引擎：首次进入超长标题的页面读取失败后可以原页重试', () async {
    const before = '甲行\n';
    final firstPage = '甲' * 30;
    final heading = '$firstPage甲📚${'乙' * 40} 第1章 标题';
    await file.writeAsString('$before$heading');
    final space = await admittedBook(file);
    addTearDown(space.store.close);
    final engine = _GatedNativeReaderEngine();
    LocalReader makeReader() => LocalReader(
      engine: engine,
      library: space.library,
      book: space.book,
      processing: literalProcessing([]),
      pageCodeUnits: 30,
      unitCodeUnits: 64,
    );
    await makeReader().open();
    final reader = makeReader();
    await reader.open();
    expect(reader.text, '　　甲行');
    expect(engine.indexPasses, 1);

    final failure = StateError('One-shot first heading page read failure');
    final gate = engine.holdNextRead(maxCodeUnits: reader.pageCodeUnits + 1);
    final failed = expectLater(reader.next(), throwsA(same(failure)));
    await gate.entered.future;
    final next = reader.next();
    gate.release.completeError(failure);
    await Future.wait([failed, next]);

    expect(reader.text, firstPage);
    expect(reader.position!.textOffset, before.length);
    expect(engine.indexPasses, 2);
    await reader.next();
    expect(reader.text, '甲📚${'乙' * 27}');
    expect(reader.position!.textOffset, before.length);
  });

  test(
    'native deep lookup keeps UTF-16, CRLF, and virtual EOF boundaries',
    () async {
      final text = '\uFEFF甲📚\n${'b' * 128}\r\n普通\n';
      await file.writeAsString(text);
      final engine = RecordingEngine(const NativeReaderEngine());
      final index = await engine.index(file.path);
      final lines = ReaderLines(
        engine: engine,
        path: file.path,
        windowCodeUnits: 16,
        index: ReaderIndex(
          encoding: index.encoding,
          codeUnitLength: index.codeUnitLength,
          anchors: const [],
        ),
      );
      expect(index.codeUnitLength, 137);
      for (final (offset, start, lineIndex, prefix) in [
        (1, 0, 0, '甲📚'),
        (2, 0, 0, '甲📚'),
        (100, 4, 1, 'b' * 16),
        (132, 4, 1, 'b' * 16),
        (133, 4, 1, 'b' * 16),
        (134, 134, 2, '普通'),
        (136, 134, 2, '普通'),
        (137, 137, 3, ''),
      ]) {
        engine.reads.clear();
        final line = await lines.lineAt(offset);
        expect(line.line.start, start);
        expect(line.line.lineIndex, lineIndex);
        expect(line.text, prefix);
        expect(engine.reads.length, lessThanOrEqualTo(2));
        expect(
          engine.reads.map((read) => read.textOffset),
          isNot(contains(137)),
        );
      }
    },
  );

  for (final (ending, suffix) in [
    ('EOF', ''),
    ('LF', '\n'),
    ('CRLF', '\r\n'),
    ('next chapter at sparse anchor', '\r\n第2章 后续\r\n后来。'),
    ('unanchored separator', '\r\n \r\n第2章 后续\r\n后来。'),
    ('unanchored body lines', '\r\n两人同行。\r\n他们过桥。\r\n第2章 后续\r\n后来。'),
  ]) {
    for (final cached in [true, false]) {
      final openKind = cached ? 'cached' : 'cold';
      test(
        '$openKind oversized heading after an unanchored intro ($ending)',
        () async {
          const intro = 'intro\n';
          final underStride = ending.startsWith('unanchored');
          final heading = underStride
              ? '${'a' * 30000} 第1章 标题'
              : '${'甲' * 31}📚${'乙' * 32768} 第1章 标题';
          final body = ending == 'unanchored body lines';
          final raw = '$intro$heading$suffix';
          final nextChapter = raw.indexOf('第2章');
          final afterHeading = intro.length + heading.length + 2;
          await file.writeAsString(raw);
          final space = await admittedBook(file);
          addTearDown(space.store.close);
          final engine = RecordingEngine(const NativeReaderEngine());
          final indexed = await engine.index(file.path);
          expect(indexed.chapters.map((chapter) => chapter.title), [
            '第1章 标题',
            if (nextChapter >= 0) '第2章 后续',
          ]);
          expect(indexed.chapters.first.codeUnitOffset, intro.length);
          expect(indexed.chapters.first.lineIndex, 1);
          final anchors = indexed.anchors.map(
            (anchor) => anchor.codeUnitOffset,
          );
          expect(anchors, isNot(contains(intro.length)));
          if (underStride) {
            expect(await file.length(), lessThan(32 * 1024));
            expect(anchors, [0], reason: 'no first post-heading anchor');
          } else if (nextChapter >= 0) {
            expect(anchors, contains(nextChapter));
          }
          LocalReader makeReader() => LocalReader(
            engine: engine,
            library: space.library,
            book: space.book,
            processing: literalProcessing([]),
            pageCodeUnits: 32,
            unitCodeUnits: 64,
            readChunkCodeUnits: body && !cached ? 64 : 64 * 1024,
          );
          if (cached) await makeReader().open();
          final headingPage = underStride ? 'a' * 32 : '甲' * 31;
          final stored = recordAt(
            raw,
            body ? afterHeading : 24582,
            chapterKey: '6',
            chapterIndex: 0,
          ).withAnchor(body ? '两人同行。\r' : headingPage);
          await space.library.saveProgressRecord(space.book.id, stored);
          engine.reads.clear();
          final passesBefore = engine.indexPasses;
          final reader = makeReader();
          await reader.open();
          final cost = engine.reads.fold<int>(
            0,
            (sum, read) => sum + read.textOffset + read.maxCodeUnits,
          );
          // Prefix proxy, not actual native bytes or timing. In particular, it
          // overcounts windows that can seek via a later sparse anchor.
          stdout.writeln(
            '$openKind $ending: reads=${engine.reads.length}, proxy=$cost',
          );
          expect(reader.error, isNull);
          expect(reader.notices, isEmpty);
          expect(reader.text, body ? '　　两人同行。\n　　他们过桥。' : headingPage);
          final position = reader.position!;
          expect(position.textOffset, stored.textOffset);
          expect(position.textLength, raw.length);
          expect(position.lineIndex, stored.lineIndex);
          expect(position.offsetInLine, stored.offsetInLine);
          expect(position.chapterKey, '6');
          expect(position.chapterIndex, 0);
          expect(position.anchor, stored.anchor);
          expect(engine.indexPasses - passesBefore, 1);
          expect(engine.reads.length, lessThan(30));
          expect(cost, lessThan(raw.length * 20));
          if (body && !cached) {
            expect(engine.largestRead, lessThanOrEqualTo(64));
          }
        },
      );
    }
  }

  test(
    'cached reopen on an oversized heading shows its first body page',
    () async {
      const intro = 'intro\n';
      final heading = '${'a' * 30000} 第1章 标题';
      const body = '两人同行。\r\n他们过桥。\r\n';
      final raw = '$intro$heading\r\n$body第2章 后续\r\n后来。';
      await file.writeAsString(raw);
      final space = await admittedBook(file);
      addTearDown(space.store.close);
      final engine = RecordingEngine(const NativeReaderEngine());
      LocalReader makeReader() => LocalReader(
        engine: engine,
        library: space.library,
        book: space.book,
        processing: literalProcessing([]),
        pageCodeUnits: 32,
        unitCodeUnits: 64,
        readChunkCodeUnits: 64,
      );
      await makeReader().open();
      final stored = recordAt(
        raw,
        intro.length,
        chapterKey: '6',
        chapterIndex: 0,
      );
      await space.library.saveProgressRecord(space.book.id, stored);

      engine.reads.clear();
      final reader = makeReader();
      await reader.open();
      expect(reader.error, isNull);
      expect(reader.text, '　　两人同行。\n　　他们过桥。');
      expect(reader.notices, [LocalReaderNotice.readerDeletedPosition]);
      expect(
        (await space.library.progressRecordOf(space.book.id))!.textOffset,
        stored.textOffset,
      );
      expect(reader.position!.textOffset, intro.length + heading.length + 2);
      expect(reader.position!.chapterKey, '6');
      expect(engine.largestRead, lessThanOrEqualTo(64));
      await reader.next();
      expect(reader.text, '　　后来。');
      await reader.previous();
      expect(reader.text, '　　两人同行。\n　　他们过桥。');
    },
  );

  for (final (changed, notice) in [
    (true, LocalReaderNotice.readerRestoreLineIndex),
    (false, LocalReaderNotice.readerRestoreRelocated),
  ]) {
    final prefix = changed ? 'changed' : 'retained';
    test(
      'cached reopen after same-mtime truncation ($prefix anchor prefix)',
      () async {
        final original = 'intro\n${'a' * 194}';
        await file.writeAsString(original);
        await setCachedMtime(file);
        final space = await admittedBook(file);
        addTearDown(space.store.close);
        final engine = RecordingEngine(const NativeReaderEngine());
        LocalReader makeReader() => LocalReader(
          engine: engine,
          library: space.library,
          book: space.book,
          pageCodeUnits: 32,
        );
        await makeReader().open();
        final stored = recordAt(original, 120);
        await space.library.saveProgressRecord(space.book.id, stored);
        final unit = changed ? 'b' : 'a';
        await file.writeAsString('intro\n${unit * 95}');
        await setCachedMtime(file);
        expect(
          (await space.library.fileIndex(space.book)).modifiedAt,
          cachedMtimeMs,
        );
        engine.reads.clear();
        final reader = makeReader();
        await reader.open();
        final cost = engine.reads.fold<int>(
          0,
          (sum, read) => sum + read.textOffset + read.maxCodeUnits,
        );
        stdout.writeln(
          'truncation $prefix: reads=${engine.reads.length}, proxy=$cost, '
          'error=${reader.error}',
        );
        expect(reader.error, isNull);
        expect(reader.notices, [notice]);
        expect(reader.text, unit * 32);
        expect(engine.indexPasses, 2);
        final row = await space.library.fileIndex(space.book);
        expect(row.textLength, 101);
        expect(
          (await space.store.bookById(space.book.id))!.needsRelink,
          isTrue,
        );
        final position = (await space.library.progressRecordOf(space.book.id))!;
        // The tolerant D4 tiers keep the displacement; display resumes at
        // the recovered line start, and the saved length is no longer stale.
        expect(position.textOffset, 120);
        expect(position.lineIndex, 1);
        expect(position.offsetInLine, 114);
        expect(position.textLength, 101);
        expect(position.anchor, unit * 32);
      },
    );
  }

  for (final processed in [false, true]) {
    test(
      'cached reopen retries on early EOF with an exact anchor (processed=$processed)',
      () async {
        const retained = 'alpha\nbeta\n';
        const original = '${retained}gamma\n';
        await file.writeAsString(original);
        await setCachedMtime(file);
        final space = await admittedBook(file);
        addTearDown(space.store.close);
        final engine = RecordingEngine(const NativeReaderEngine());
        LocalReader makeReader() => LocalReader(
          engine: engine,
          library: space.library,
          book: space.book,
          processing: processed ? literalProcessing([]) : null,
          pageCodeUnits: 32,
        );
        final initial = makeReader();
        await initial.open();
        expect(initial.error, isNull);
        await initial.save();
        expect(initial.position!.textLength, original.length);
        expect(initial.position!.anchor, 'alpha');

        await file.writeAsString(retained);
        await setCachedMtime(file);
        expect(
          (await space.library.fileIndex(space.book)).modifiedAt,
          cachedMtimeMs,
        );
        final reader = makeReader();
        await reader.open();
        expect(reader.error, isNull);
        expect(reader.text, processed ? '　　alpha\n　　beta' : retained);
        expect(reader.notices, [LocalReaderNotice.readerRestoreRelocated]);
        expect(reader.position!.textLength, retained.length);
        expect(engine.indexPasses, 2);
        expect(
          (await space.library.fileIndex(space.book)).textLength,
          retained.length,
        );
        expect(
          (await space.store.bookById(space.book.id))!.needsRelink,
          isTrue,
        );
        final saved = (await space.library.progressRecordOf(space.book.id))!;
        expect(saved.textOffset, 0);
        expect(saved.textLength, retained.length);
        expect(saved.anchor, 'alpha');
      },
    );
  }

  test(
    'cached reopen retries when the first body unit disproves the length',
    () async {
      const retained = '两人同行。\n他们过桥。\n';
      final original = '$retained${'a' * 102400}';
      await file.writeAsString(original);
      await setCachedMtime(file);
      final space = await admittedBook(file);
      addTearDown(space.store.close);
      final engine = RecordingEngine(const NativeReaderEngine());
      LocalReader makeReader() => LocalReader(
        engine: engine,
        library: space.library,
        book: space.book,
        processing: literalProcessing([]),
        pageCodeUnits: 32,
      );
      final initial = makeReader();
      await initial.open();
      expect(initial.error, isNull);
      await initial.save();
      expect(initial.position!.textLength, original.length);
      expect(initial.position!.anchor, '两人同行。');

      await file.writeAsString(retained);
      await setCachedMtime(file);
      expect(
        (await space.library.fileIndex(space.book)).modifiedAt,
        cachedMtimeMs,
      );
      final reader = makeReader();
      await reader.open();
      expect(reader.error, isNull);
      expect(reader.text, '　　两人同行。\n　　他们过桥。');
      expect(reader.notices, [LocalReaderNotice.readerRestoreRelocated]);
      expect(engine.indexPasses, 2);
      expect(
        (await space.library.fileIndex(space.book)).textLength,
        retained.length,
      );
      expect((await space.store.bookById(space.book.id))!.needsRelink, isTrue);
      final saved = (await space.library.progressRecordOf(space.book.id))!;
      expect(saved.textOffset, 0);
      expect(saved.textLength, retained.length);
      expect(saved.anchor, '两人同行。');
    },
  );

  test(
    'cached TOC recovery restores again when it discovers a new length',
    () async {
      const retained = '第1章 标题\n两人同行。\n';
      final original = '$retained${'他们过桥。\n' * 64}';
      await file.writeAsString(original);
      await setCachedMtime(file);
      final space = await admittedBook(file);
      addTearDown(space.store.close);
      final engine = RecordingEngine(const NativeReaderEngine());
      LocalReader makeReader() => LocalReader(
        engine: engine,
        library: space.library,
        book: space.book,
        processing: literalProcessing([]),
      );
      final initial = makeReader();
      await initial.open();
      await initial.save();
      final originalPosition = initial.position!;
      expect(originalPosition.chapterKey, '0');
      expect(originalPosition.anchor, '两人同行。');

      await file.writeAsString(retained);
      await setCachedMtime(file);
      final reader = makeReader();
      await reader.open();
      expect(reader.error, isNull);
      expect(reader.text, '　　两人同行。');
      expect(reader.notices, [LocalReaderNotice.readerRestoreRelocated]);
      expect(engine.indexPasses, 2);
      expect(
        (await space.library.fileIndex(space.book)).textLength,
        retained.length,
      );
      expect((await space.store.bookById(space.book.id))!.needsRelink, isTrue);
      final saved = (await space.library.progressRecordOf(space.book.id))!;
      expect(saved.textOffset, originalPosition.textOffset);
      expect(saved.textLength, retained.length);
      expect(saved.anchor, originalPosition.anchor);
    },
  );

  test(
    'cached reopen derives the line start after a same-length LF move',
    () async {
      final original = 'abc\n${'a' * 100}';
      await file.writeAsString(original);
      await setCachedMtime(file);
      final space = await admittedBook(file);
      addTearDown(space.store.close);
      final engine = RecordingEngine(const NativeReaderEngine());
      LocalReader makeReader() => LocalReader(
        engine: engine,
        library: space.library,
        book: space.book,
        pageCodeUnits: 32,
      );
      await makeReader().open();
      await file.writeAsString('ab\n${'a' * 101}');
      await setCachedMtime(file);
      expect(
        (await space.library.fileIndex(space.book)).modifiedAt,
        cachedMtimeMs,
      );
      for (final stored in [
        recordAt(original, 80),
        const ProgressRecord(
          textOffset: 80,
          lineIndex: 0,
          offsetInLine: 0,
          textLength: 0,
        ),
      ]) {
        await space.library.saveProgressRecord(space.book.id, stored);
        final reader = makeReader();
        await reader.open();
        expect(reader.error, isNull);
        expect(reader.notices, isEmpty);
        expect(reader.position!.textOffset, 80);
        expect(reader.position!.lineStart, 3);
        expect(reader.position!.lineIndex, 1);
        expect(reader.position!.offsetInLine, 77);
        expect(reader.position!.textLength, 104);
        expect(reader.window!.lineCodeUnitOffset, 3);
      }
      expect(engine.indexPasses, 1);
    },
  );

  test(
    'cached reopen reports same-mtime empty truncation but sees the refill',
    () async {
      final original = 'a' * 200;
      await file.writeAsString(original);
      await setCachedMtime(file);
      final space = await admittedBook(file);
      addTearDown(space.store.close);
      final engine = RecordingEngine(const NativeReaderEngine());
      LocalReader makeReader() => LocalReader(
        engine: engine,
        library: space.library,
        book: space.book,
        pageCodeUnits: 32,
      );
      await makeReader().open();
      await space.library.saveProgressRecord(
        space.book.id,
        recordAt(original, 120),
      );
      await file.writeAsString('');
      await setCachedMtime(file);
      expect(
        (await space.library.fileIndex(space.book)).modifiedAt,
        cachedMtimeMs,
      );
      engine.reads.clear();
      final reader = makeReader();
      await reader.open();
      expect(reader.error, '文件是空的');
      expect(engine.indexPasses, 2);
      expect(engine.reads.single.textOffset, 120);
      expect((await space.library.fileIndex(space.book)).textLength, 0);

      await file.writeAsString(original);
      await setCachedMtime(file);
      expect(
        (await space.library.fileIndex(space.book)).modifiedAt,
        cachedMtimeMs,
      );
      final refilled = makeReader();
      await refilled.open();
      expect(refilled.error, isNull);
      expect(refilled.notices, isEmpty);
      expect(refilled.text, 'a' * 32);
      expect(refilled.position!.textOffset, 120);
      expect(engine.indexPasses, 3);
      expect((await space.library.fileIndex(space.book)).textLength, 200);
    },
  );

  for (final cached in [false, true]) {
    test(
      '${cached ? 'cached' : 'cold'} open falls back from negative legacy progress',
      () async {
        const raw = 'First line\nSecond line';
        await file.writeAsString(raw);
        final space = await admittedBook(file);
        addTearDown(space.store.close);
        final engine = RecordingEngine(const NativeReaderEngine());
        LocalReader makeReader() => LocalReader(
          engine: engine,
          library: space.library,
          book: space.book,
          pageCodeUnits: 11,
        );
        if (cached) await makeReader().open();
        await space.library.saveProgressRecord(
          space.book.id,
          const ProgressRecord(
            textOffset: -1,
            lineIndex: 0,
            offsetInLine: 0,
            textLength: 0,
          ),
        );
        expect(
          (await space.library.progressRecordOf(space.book.id))!.textOffset,
          -1,
        );
        final reader = makeReader();
        await reader.open();
        expect(reader.error, isNull);
        expect(reader.notices, [LocalReaderNotice.readerRestoreLineIndex]);
        expect(reader.text, 'First line\n');
        expect(reader.position!.textOffset, 0);
        expect(reader.position!.textLength, 22);
        expect(
          (await space.library.progressRecordOf(space.book.id))!.textOffset,
          0,
        );
        expect(engine.indexPasses, cached ? 2 : 1);
        expect(engine.reads.every((read) => read.textOffset >= 0), isTrue);
      },
    );
  }

  test('cached reopen does not retry a native access error', () async {
    final raw = 'a' * 200;
    await file.writeAsString(raw);
    await setCachedMtime(file);
    final space = await admittedBook(file);
    addTearDown(space.store.close);
    var leasePath = file.path;
    final engine = RecordingEngine(
      NativeReaderEngine(
        acquireRead: () async => LibraryReadLease(path: leasePath),
      ),
    );
    LocalReader makeReader() =>
        LocalReader(engine: engine, library: space.library, book: space.book);
    await makeReader().open();
    await space.library.saveProgressRecord(space.book.id, recordAt(raw, 120));
    leasePath = '${root.path}/missing.txt';
    expect((await file.stat()).modified.millisecondsSinceEpoch, cachedMtimeMs);
    expect(
      (await space.library.fileIndex(space.book)).modifiedAt,
      cachedMtimeMs,
    );
    final reader = makeReader();
    await reader.open();
    expect(reader.error, startsWith('TextEngineError.io('));
    expect(reader.notices, isEmpty);
    expect(engine.indexPasses, 1);
    expect((await space.library.fileIndex(space.book)).textLength, 200);
  });

  test(
    'cached reopen does not retry a fresh resolve that is also out of range',
    () async {
      final original = 'a' * 200;
      await file.writeAsString(original);
      await setCachedMtime(file);
      final space = await admittedBook(file);
      addTearDown(space.store.close);
      final empty = await File('${root.path}/empty.txt').writeAsString('');
      var reopening = false;
      var reopenLeases = 0;
      final engine = RecordingEngine(
        NativeReaderEngine(
          acquireRead: () async {
            // Serve the shortened file to the cached probe and reindex, then
            // simulate a second shrink just as the fresh restore starts reading.
            final path = reopening && ++reopenLeases >= 3
                ? empty.path
                : file.path;
            return LibraryReadLease(path: path);
          },
        ),
      );
      LocalReader makeReader() =>
          LocalReader(engine: engine, library: space.library, book: space.book);
      await makeReader().open();
      await space.library.saveProgressRecord(
        space.book.id,
        recordAt(original, 120),
      );
      await file.writeAsString('a' * 101);
      await setCachedMtime(file);
      expect(
        (await space.library.fileIndex(space.book)).modifiedAt,
        cachedMtimeMs,
      );
      reopening = true;
      final reader = makeReader();
      await reader.open();
      expect(
        reader.error,
        'TextEngineError.offsetOutOfRange(offset: 0, codeUnitLength: 0)',
      );
      expect(reader.notices, isEmpty);
      expect(engine.indexPasses, 2);
      expect(reopenLeases, 3);
    },
  );

  test(
    'cached oversized single-line title restores without reading its suffix repeatedly',
    () async {
      final title = '第1章 ${'甲' * 8192}';
      await file.writeAsString(title);
      final space = await admittedBook(file);
      addTearDown(space.store.close);
      final engine = RecordingEngine(const NativeReaderEngine());
      LocalReader makeReader() => LocalReader(
        engine: engine,
        library: space.library,
        book: space.book,
        pageCodeUnits: 32,
        unitCodeUnits: 64,
      );
      final cold = makeReader();
      await cold.open();
      await cold.save();
      final before = engine.reads.length;
      final warm = makeReader();
      await warm.open();
      expect(warm.error, isNull);
      expect(warm.text, cold.text);
      expect(warm.position!.textOffset, 0);
      expect(warm.notices, isEmpty);
      expect(engine.reads.length - before, lessThan(40));
    },
  );

  test('真引擎：一本书只按窗口读，位置与锚点写回后又按原样恢复', () async {
    final text = novelText(chapters: 400, paragraphs: 9, repeats: 8);
    await file.writeAsString(text);
    final space = await admittedBook(file);
    final engine = RecordingEngine(const NativeReaderEngine());
    final reader = LocalReader(
      engine: engine,
      library: space.library,
      book: space.book,
    );

    await reader.open();

    expect(reader.error, isNull);
    expect(reader.notices, isEmpty);
    expect(reader.text, text.substring(0, reader.pageCodeUnits));
    expect(
      engine.largestRead,
      lessThanOrEqualTo(reader.pageCodeUnits),
      reason: '每一读都是一页',
    );
    expect(
      engine.largestRead * 8,
      lessThan(text.length),
      reason: '引擎拿到的是文件的一小段，不是整份文件',
    );
    expect(engine.indexPasses, 1);

    // A first page, then a page further in: the record the reader writes carries
    // every field of D4's five-field shape.
    await reader.next();
    final record = await space.library.progressRecordOf(space.book.id);
    expect(record, isNotNull);
    expect(record!.textOffset, greaterThan(0));
    expect(record.textLength, text.length);
    expect(record.offsetInLine, record.textOffset - record.lineStart);
    expect(record.anchor, isNotNull);
    expect(record.chapterKey, isNotNull, reason: '第N章 起点 是默认的目录规则');
    expect(record.chapterIndex, isNotNull);
    expect(reader.window!.textOffset, record.lineStart);

    // Reopening reads the stored index and the stored position: no new pass, and
    // the position is the one that was written.
    final reopened = LocalReader(
      engine: engine,
      library: space.library,
      book: space.book,
    );
    await reopened.open();

    expect(reopened.notices, isEmpty);
    expect(reopened.position!.textOffset, record.textOffset);
    expect(reopened.text, reader.text);
    expect(engine.indexPasses, 1, reason: '存下来的锚点就够第二次打开');

    // The file changes: the reader relocates the position instead of jumping,
    // and says so.
    final edited = '新插入的一行\n' * 40 + text;
    await file.writeAsString(edited);
    final afterEdit = LocalReader(
      engine: engine,
      library: space.library,
      book: space.book,
    );
    await afterEdit.open();

    expect(
      afterEdit.notices,
      contains(LocalReaderNotice.readerRestoreRelocated),
    );
    expect(afterEdit.position!.textLength, edited.length);
    expect(afterEdit.hasPrevious, isTrue);
    expect((await space.store.bookById(space.book.id))!.needsRelink, isTrue);
  });
}

class _NativeReadGate {
  final entered = Completer<void>();
  final release = Completer<void>();

  Future<void> wait() {
    entered.complete();
    return release.future;
  }
}

class _GatedNativeReaderEngine extends RecordingEngine {
  _GatedNativeReaderEngine() : super(const NativeReaderEngine());

  _NativeReadGate? _readGate;
  int? _gatedMaxCodeUnits;
  _NativeReadGate? _indexGate;

  _NativeReadGate holdNextRead({int? maxCodeUnits}) {
    _gatedMaxCodeUnits = maxCodeUnits;
    return _readGate = _NativeReadGate();
  }

  _NativeReadGate holdNextIndex() => _indexGate = _NativeReadGate();

  @override
  Future<ReaderIndex> index(String path) async {
    final gate = _indexGate;
    _indexGate = null;
    if (gate != null) await gate.wait();
    return super.index(path);
  }

  @override
  Future<ReaderWindow> readWindow({
    required String path,
    required String encoding,
    required int textOffset,
    required int maxCodeUnits,
    ReaderAnchor? anchor,
  }) async {
    final gate = _readGate;
    if (gate != null &&
        (_gatedMaxCodeUnits == null || maxCodeUnits == _gatedMaxCodeUnits)) {
      _readGate = null;
      await gate.wait();
    }
    return super.readWindow(
      path: path,
      encoding: encoding,
      textOffset: textOffset,
      maxCodeUnits: maxCodeUnits,
      anchor: anchor,
    );
  }
}

class _RecordingTitleProcessing extends ContentProcessing {
  _RecordingTitleProcessing()
    : super(
        rules: const ReplaceRuleSet(titleRules: [], contentRules: []),
        bookName: '本地书',
      );

  final titleInputCodeUnits = <int>[];

  @override
  Future<String> displayTitle(String title) {
    titleInputCodeUnits.add(title.length);
    return super.displayTitle(title);
  }
}
