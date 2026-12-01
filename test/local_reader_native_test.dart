import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:liber/local/local_reader.dart';
import 'package:liber/local/reader_engine.dart';
import 'package:liber/source/native_library.dart';

import 'local_reader_support.dart';
import 'native_library.dart';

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

  setUp(() async {
    root = await Directory.systemTemp.createTemp('liber-reader-native-');
    file = File('${root.path}${Platform.pathSeparator}book.txt');
  });

  tearDown(() async {
    await deleteTempDirectory(root);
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
