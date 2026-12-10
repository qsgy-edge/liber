import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fjs/fjs.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:liber/domain/contracts.dart';
import 'package:liber/source/book_source_pipeline.dart';
import 'package:liber/source/http_source_transport.dart';
import 'package:liber/source/js_source_runtime.dart';
import 'package:liber/source/native_library.dart';
import 'package:liber/source/source_font_cache.dart';
import 'package:liber/source/source_host_dispatcher.dart';
import 'package:liber/source/source_host_state.dart';

import 'native_library.dart';

/// Builds a minimal valid TrueType font carrying the requested `cmap` format-6
/// segments and simple single-point glyph records (index 0 is `.notdef`).
Uint8List buildSyntheticTtf({
  required List<({int firstCode, List<int> glyphIds})> cmap6Segments,
  required List<List<int>> glyphRecords,
  String namePadding = '',
}) {
  Uint8List words(List<int> values) {
    final out = ByteData(values.length * 2);
    for (var i = 0; i < values.length; i++) {
      out.setUint16(i * 2, values[i] & 0xffff, Endian.big);
    }
    return out.buffer.asUint8List();
  }

  Uint8List u32(int value) {
    final out = ByteData(4)..setUint32(0, value, Endian.big);
    return out.buffer.asUint8List();
  }

  // `name` table: format=0, count=0, stringOffset=6 (+ optional padding bytes).
  final nameBytes = BytesBuilder()
    ..add(words([0, 0, 6]))
    ..add(utf8.encode(namePadding));

  // `head` table: 54 bytes, indexToLocFormat = 1 (long 32-bit offsets).
  final headBytes = Uint8List(54);
  ByteData.sublistView(headBytes).setInt16(50, 1, Endian.big);

  // `maxp` table: 32 bytes, numGlyphs and maxContours.
  final maxpBytes = Uint8List(32);
  final maxpView = ByteData.sublistView(maxpBytes);
  maxpView.setUint16(4, glyphRecords.length, Endian.big);
  maxpView.setUint16(8, 4, Endian.big);

  // `cmap` table: format-6 subtables in order.
  final subtables = <Uint8List>[];
  for (final seg in cmap6Segments) {
    final length = 10 + seg.glyphIds.length * 2;
    subtables.add(
      words([6, length, 0, seg.firstCode, seg.glyphIds.length, ...seg.glyphIds]),
    );
  }
  final cmapBuilder = BytesBuilder()
    ..add(words([0, subtables.length]));
  var subtableOffset = 4 + subtables.length * 8;
  for (final subtable in subtables) {
    cmapBuilder
      ..add(words([3, 1]))
      ..add(u32(subtableOffset));
    subtableOffset += subtable.length;
  }
  for (final subtable in subtables) {
    cmapBuilder.add(subtable);
  }

  // `loca` (32-bit offsets) and `glyf`.
  final locaBuilder = BytesBuilder();
  final glyfBuilder = BytesBuilder();
  for (final record in glyphRecords) {
    locaBuilder.add(u32(glyfBuilder.length));
    glyfBuilder.add(record);
    if (glyfBuilder.length.isOdd) glyfBuilder.addByte(0);
  }
  locaBuilder.add(u32(glyfBuilder.length));

  final tableEntries = <(String, Uint8List)>[
    ('name', nameBytes.toBytes()),
    ('head', headBytes),
    ('cmap', cmapBuilder.toBytes()),
    ('loca', locaBuilder.toBytes()),
    ('maxp', maxpBytes),
    ('glyf', glyfBuilder.toBytes()),
  ];

  final out = BytesBuilder()..add(words([1, 0, tableEntries.length, 0, 0, 0]));
  var dataOffset = 12 + tableEntries.length * 16;
  for (final (tag, data) in tableEntries) {
    out
      ..add(ascii.encode(tag))
      ..add(u32(0))
      ..add(u32(dataOffset))
      ..add(u32(data.length));
    dataOffset += data.length;
  }
  for (final (_, data) in tableEntries) {
    out.add(data);
  }
  return out.toBytes();
}

/// Builds a 1-contour, 1-point simple glyph whose relative delta is `(dx, dy)`.
List<int> simplePointGlyph(int dx, [int dy = 0]) {
  final header = ByteData(14)
    ..setInt16(0, 1, Endian.big) // numberOfContours = 1
    ..setInt16(2, 0, Endian.big)
    ..setInt16(4, 0, Endian.big)
    ..setInt16(6, 0, Endian.big)
    ..setInt16(8, 0, Endian.big)
    ..setUint16(10, 0, Endian.big) // endPtsOfContours[0] = 0 (1 point)
    ..setUint16(12, 0, Endian.big); // instructionLength = 0
  // flag = 0x01 (on-curve; 16-bit signed dx and dy)
  final coords = ByteData(5)
    ..setUint8(0, 0x01)
    ..setInt16(1, dx, Endian.big)
    ..setInt16(3, dy, Endian.big);
  return [...header.buffer.asUint8List(), ...coords.buffer.asUint8List()];
}

Uint8List singleCharFont(int codePoint, int dx) => buildSyntheticTtf(
  cmap6Segments: [(firstCode: codePoint, glyphIds: [1])],
  glyphRecords: [[], simplePointGlyph(dx, dx + 1)],
);

void main() {
  setUpAll(() => NativeLibrary.initialize(libraryPath: nativeLibraryPath()));
  tearDownAll(NativeLibrary.dispose);

  group('SourceFontCache', () {
    test(
      'isolates cached fonts and URL aliases per source and evicts LRU safely',
      () async {
        final state = SourceHostState();
        final fonts = <SourceFontHandle>[];
        for (var i = 0; i < 5; i++) {
          final parsed = await fontParse(bytes: singleCharFont(0x4e00 + i, i + 1));
          fonts.add(SourceFontHandle(parsed));
        }

        final genA = state.fontCache.generation('https://a.test');
        final h0 = state.fontCache.put(
          'https://a.test',
          fonts[0],
          generation: genA,
          urlKey: 'url-0',
        );
        expect(state.fontCache.contentHashForUrl('https://a.test', 'url-0'), h0.contentHash);
        expect(state.fontCache.contentHashForUrl('https://b.test', 'url-0'), isNull);
        expect(state.fontCache.retainByHash('https://b.test', h0.contentHash), isNull);

        // Putting the same content again for the same source reuses the canonical handle.
        final dupParsed = await fontParse(bytes: singleCharFont(0x4e00, 1));
        final dup = SourceFontHandle(dupParsed);
        final canonical = state.fontCache.put(
          'https://a.test',
          dup,
          generation: genA,
          urlKey: 'url-0-alias',
        );
        expect(identical(canonical, h0), isTrue);
        expect(dup.isDisposed, isTrue);
        expect(
          state.fontCache.contentHashForUrl('https://a.test', 'url-0-alias'),
          h0.contentHash,
        );
        canonical.release();

        // Fill past the 4-entry per-source cap so h0 is evicted from cache while
        // the caller still retains h0.
        final retained = <SourceFontHandle>[h0];
        for (var i = 1; i < 5; i++) {
          retained.add(
            state.fontCache.put('https://a.test', fonts[i], generation: genA),
          );
        }
        expect(state.fontCache.retainByHash('https://a.test', h0.contentHash), isNull);
        expect(state.fontCache.contentHashForUrl('https://a.test', 'url-0'), isNull);
        // Caller's live reference survives cache eviction until explicitly released.
        expect(h0.isDisposed, isFalse);
        expect(h0.font.getGlyfByUnicode(unicode: 0x4e00), '1,2');
        h0.release();
        expect(h0.isDisposed, isTrue);

        // deleteSource revokes cached fonts and blocks late publishes from old generations.
        final staleGen = state.fontCache.generation('https://a.test');
        await state.deleteSource('https://a.test');
        expect(state.fontCache.retainByHash('https://a.test', retained[1].contentHash), isNull);

        final lateParsed = await fontParse(bytes: singleCharFont(0x4e99, 99));
        final lateHandle = SourceFontHandle(lateParsed);
        final lateReturned = state.fontCache.put(
          'https://a.test',
          lateHandle,
          generation: staleGen,
          urlKey: 'late-url',
        );
        expect(identical(lateReturned, lateHandle), isTrue);
        expect(state.fontCache.retainByHash('https://a.test', lateHandle.contentHash), isNull);
        expect(state.fontCache.contentHashForUrl('https://a.test', 'late-url'), isNull);

        lateReturned.release();
        for (final handle in retained.skip(1)) {
          handle.release();
          expect(handle.isDisposed, isTrue);
        }
      },
    );

    test(
      'clear invalidates unseen source generations and releaseAll disposes active caches',
      () async {
        final state = SourceHostState();
        final unseenGen = state.fontCache.generation('https://unseen.test');
        state.fontCache.clear();

        final lateParsed = await fontParse(bytes: singleCharFont(0x4e10, 10));
        final lateHandle = SourceFontHandle(lateParsed);
        final returned = state.fontCache.put(
          'https://unseen.test',
          lateHandle,
          generation: unseenGen,
          urlKey: 'late-url',
        );
        expect(identical(returned, lateHandle), isTrue);
        expect(
          state.fontCache.retainByHash('https://unseen.test', lateHandle.contentHash),
          isNull,
        );
        expect(
          state.fontCache.contentHashForUrl('https://unseen.test', 'late-url'),
          isNull,
        );
        returned.release();
        expect(lateHandle.isDisposed, isTrue);

        final freshGen = state.fontCache.generation('https://unseen.test');
        final cachedHandle = SourceFontHandle(
          await fontParse(bytes: singleCharFont(0x4e11, 11)),
        );
        final owned = state.fontCache.put(
          'https://unseen.test',
          cachedHandle,
          generation: freshGen,
        );
        owned.release();
        expect(cachedHandle.isDisposed, isFalse);

        SourceFontCache.releaseAll();
        expect(cachedHandle.isDisposed, isTrue);
        expect(
          state.fontCache.retainByHash('https://unseen.test', cachedHandle.contentHash),
          isNull,
        );
      },
    );
  });

  group('JavaScript queryTTF and replaceFont host surface', () {
    late _FontFakeTransport transport;
    late SourceHostState hostState;
    late InProcessSourceScriptRuntime runtime;

    // Fixture pair:
    // - errorFont maps: 'A'(0x41) -> glyph 1 (10,20), 'B'(0x42) -> glyph 2 (30,40),
    //   'C'(0x43) -> glyph 3 (50,60), U+10001 -> glyph 4 (70,80), 'D'(0x44) -> glyph 0 (.notdef empty)
    // - correctFont maps: '甲'(0x7532) -> glyph 1 (10,20), '乙'(0x4e59) -> glyph 2 (30,40),
    //   U+10000 -> glyph 3 (70,80); glyph (50,60) has NO match in correctFont.
    final errorFontBytes = buildSyntheticTtf(
      cmap6Segments: [
        (firstCode: 'A'.codeUnitAt(0), glyphIds: [1, 2, 3, 0]),
        (firstCode: 0xffff, glyphIds: [0, 0, 4]),
      ],
      glyphRecords: [
        [],
        simplePointGlyph(10, 20),
        simplePointGlyph(30, 40),
        simplePointGlyph(50, 60),
        simplePointGlyph(70, 80),
      ],
      namePadding: '<meta charset="not-a-real-charset">',
    );
    final correctFontBytes = buildSyntheticTtf(
      cmap6Segments: [
        (firstCode: '甲'.codeUnitAt(0), glyphIds: [1]),
        (firstCode: '乙'.codeUnitAt(0), glyphIds: [2]),
        (firstCode: 0xffff, glyphIds: [0, 3]),
      ],
      glyphRecords: [
        [],
        simplePointGlyph(10, 20),
        simplePointGlyph(30, 40),
        simplePointGlyph(70, 80),
      ],
    );

    setUp(() {
      transport = _FontFakeTransport();
      hostState = SourceHostState();
      runtime = InProcessSourceScriptRuntime(
        dispatcher: SourceHostDispatcher(
          transport: transport,
          hostState: hostState,
          sourceRef: 'https://source.test',
        ),
        hostState: hostState,
      );
    });

    tearDown(() {
      hostState.clearFontCache();
    });

    Future<Object?> run(
      String script, {
      String sourceKey = 'https://source.test',
      InProcessSourceScriptRuntime? using,
    }) => (using ?? runtime).evaluate(
      source: script,
      input: {
        'sourceKey': sourceKey,
        'source': {
          'bookSourceUrl': sourceKey,
          'bookSourceName': '字体测试源',
          'header': '{"X-Font-Header":"yes"}',
        },
        'baseUrl': sourceKey,
      },
      timeout: const Duration(seconds: 10),
    );

    test(
      'fixture pair decodes obfuscated text with and without filter and preserves blanks',
      () async {
        final errorB64 = base64Encode(errorFontBytes);
        final correctB64 = base64Encode(correctFontBytes);
        final rawText = 'A?BC D\t\n\u{3000}\u{10001}';
        final answer = await run('''
          const err = java.queryTTF(${jsonEncode(errorB64)});
          const ok = java.queryTTF(${jsonEncode(correctB64)});
          JSON.stringify({
            noFilterDefault: java.replaceFont(${jsonEncode(rawText)}, err, ok),
            noFilterFalse: java.replaceFont(${jsonEncode(rawText)}, err, ok, false),
            filtered: java.replaceFont(${jsonEncode(rawText)}, err, ok, true),
            emptyText: java.replaceFont("", err, ok, true),
            hasCacheGetQueryTTF: "getQueryTTF" in cache,
          })
        ''');
        final decoded = jsonDecode(answer! as String) as Map<String, dynamic>;
        // 'A'->'甲', '?' absent from errorFont, 'B'->'乙', 'C' in errorFont but unmatched in correctFont (kept!),
        // ' ' and '\t' are blank (always kept), 'D' maps to glyph 0 (dropped when filter=true),
        // '\n' and '\u3000' are NOT in QueryTTF.isBlankUnicode (dropped when filter=true),
        // U+10001 -> U+10000 (supplementary scalar).
        expect(decoded['noFilterDefault'], '甲?乙C D\t\n\u{3000}\u{10000}');
        expect(decoded['noFilterFalse'], '甲?乙C D\t\n\u{3000}\u{10000}');
        expect(decoded['filtered'], '甲乙C \t\u{10000}');
        expect(decoded['emptyText'], '');
        expect(decoded['hasCacheGetQueryTTF'], isFalse);
      },
    );

    test(
      'URL, base64 and byte array inputs reach the exact same handle and cache repeats',
      () async {
        transport.binaryResponses['/error.ttf'] = errorFontBytes;
        final errorB64 = base64Encode(errorFontBytes);
        final signedBytes = [
          for (final b in errorFontBytes) b > 127 ? b - 256 : b,
        ];
        final answer = await run('''
          const fromUrl1 = java.queryTTF("https://cdn.test/error.ttf");
          const fromUrl2 = java.queryTTF("https://cdn.test/error.ttf");
          const fromB64 = java.queryTTF(${jsonEncode(errorB64)});
          const fromSignedArray = java.queryTTF(${jsonEncode(signedBytes)});
          const fromUint8 = java.queryTTF(new Uint8Array(${jsonEncode(errorFontBytes)}));
          const fromInt8 = java.queryTTF(new Int8Array(${jsonEncode(signedBytes)}));
          const fromDeprecated = java.queryBase64TTF("https://cdn.test/error.ttf");
          const uncached = java.queryTTF("https://cdn.test/error.ttf", false);
          JSON.stringify({
            urlCachedSame: fromUrl1 === fromUrl2,
            urlMatchesB64: fromUrl1 === fromB64,
            urlMatchesSigned: fromUrl1 === fromSignedArray,
            urlMatchesUint8: fromUrl1 === fromUint8,
            urlMatchesInt8: fromUrl1 === fromInt8,
            deprecatedSame: fromUrl1 === fromDeprecated,
            uncachedDistinct: uncached !== null && uncached !== fromUrl1,
            uncachedWorks: uncached.getGlyfByUnicode(65),
          })
        ''');
        final decoded = jsonDecode(answer! as String) as Map<String, dynamic>;
        expect(decoded['urlCachedSame'], isTrue);
        expect(decoded['urlMatchesB64'], isTrue);
        expect(decoded['urlMatchesSigned'], isTrue);
        expect(decoded['urlMatchesUint8'], isTrue);
        expect(decoded['urlMatchesInt8'], isTrue);
        expect(decoded['deprecatedSame'], isTrue);
        expect(decoded['uncachedDistinct'], isTrue);
        expect(decoded['uncachedWorks'], '10,20');

        // Only two HTTP requests: the initial cached fetch and the explicit useCache=false bypass.
        expect(transport.requests, hasLength(2));
        expect(transport.requests.first.readBytes, isTrue);
        expect(transport.requests.first.decodeBody, isFalse);
        expect(transport.requests.first.headers['X-Font-Header'], 'yes');
        expect(
          runtime.messages.any(
            (m) => m.kind == 'log' && m.message.contains('queryBase64TTF'),
          ),
          isTrue,
        );
      },
    );

    test(
      'QueryTTF handle exposes the five frozen query methods without mutable maps',
      () async {
        final errorB64 = base64Encode(errorFontBytes);
        final answer = await run('''
          const f = java.queryTTF(${jsonEncode(errorB64)});
          let oobMessage = null;
          try { f.getGlyfById(99); } catch (e) { oobMessage = String(e); }
          JSON.stringify({
            idA: f.getGlyfIdByUnicode(65),
            idMissing: f.getGlyfIdByUnicode(90),
            glyfA: f.getGlyfByUnicode(65),
            glyfMissing: f.getGlyfByUnicode(90),
            glyfById1: f.getGlyfById(1),
            glyfById0: f.getGlyfById(0),
            unicodeHit: f.getUnicodeByGlyf("30,40"),
            unicodeMiss: f.getUnicodeByGlyf("999,999"),
            unicodeNull: f.getUnicodeByGlyf(null),
            blankSpace: f.isBlankUnicode(0x20),
            blankIdeographic: f.isBlankUnicode(0x3000),
            oobThrew: oobMessage !== null,
            noMaps: f.unicodeToGlyph === undefined &&
                    f.glyphToUnicode === undefined &&
                    f.unicodeToGlyphId === undefined,
          })
        ''');
        final decoded = jsonDecode(answer! as String) as Map<String, dynamic>;
        expect(decoded['idA'], 1);
        expect(decoded['idMissing'], 0);
        expect(decoded['glyfA'], '10,20');
        expect(decoded['glyfMissing'], isNull);
        expect(decoded['glyfById1'], '10,20');
        expect(decoded['glyfById0'], isNull);
        expect(decoded['unicodeHit'], 66);
        expect(decoded['unicodeMiss'], 0);
        expect(decoded['unicodeNull'], 0);
        expect(decoded['blankSpace'], isTrue);
        expect(decoded['blankIdeographic'], isFalse);
        expect(decoded['oobThrew'], isTrue);
        expect(decoded['noMaps'], isTrue);
      },
    );

    test(
      'preserves frozen failure shapes for missing fonts, invalid inputs, and forged handles',
      () async {
        final errorB64 = base64Encode(errorFontBytes);
        transport.statusByPath['/missing.ttf'] = 404;
        transport.binaryResponses['/missing.ttf'] = Uint8List.fromList(
          utf8.encode('<html>Not Found</html>'),
        );
        transport.statusByPath['/404-valid.ttf'] = 404;
        transport.binaryResponses['/404-valid.ttf'] = errorFontBytes;

        final answer = await run('''
          const valid = java.queryTTF(${jsonEncode(errorB64)});
          const caught = fn => { try { fn(); return false; } catch (e) { return true; } };
          JSON.stringify({
            nullInput: java.queryTTF(null),
            undefInput: java.queryTTF(undefined),
            numberInput: java.queryTTF(42),
            objInput: java.queryTTF({}),
            emptyStr: java.queryTTF(""),
            blankStr: java.queryTTF("   \\t\\n "),
            replaceNullError: java.replaceFont("abc", null, valid),
            replaceNullCorrect: java.replaceFont("abc", valid, null),
            replaceBothNull: java.replaceFont("abc", null, null, true),
            emptyBytesThrows: caught(() => java.queryTTF([])),
            emptyUint8Throws: caught(() => java.queryTTF(new Uint8Array(0))),
            invalidBase64Throws: caught(() => java.queryTTF("not-valid-url-safe_base64!")),
            corruptTtfThrows: caught(() => java.queryTTF("AAAA")),
            missing404HtmlThrows: caught(() => java.queryTTF("https://cdn.test/missing.ttf")),
            valid404Succeeds: java.queryTTF("https://cdn.test/404-valid.ttf") === valid,
            forgedErrorThrows: caught(() => java.replaceFont("A", {}, valid)),
            forgedCorrectThrows: caught(() => java.replaceFont("A", valid, {getGlyfByUnicode: () => "10,20"})),
            forgedErrorNullCorrectThrows: caught(() => java.replaceFont("A", {}, null)),
            forgedCorrectNullErrorThrows: caught(() => java.replaceFont("A", null, {})),
            badByteArrayThrows: caught(() => java.queryTTF([256])),
            sparseArrayThrows: caught(() => { const a = []; a[2] = 1; java.queryTTF(a); }),
          })
        ''');
        final decoded = jsonDecode(answer! as String) as Map<String, dynamic>;
        expect(decoded['nullInput'], isNull);
        expect(decoded['undefInput'], isNull);
        expect(decoded['numberInput'], isNull);
        expect(decoded['objInput'], isNull);
        expect(decoded['emptyStr'], isNull);
        expect(decoded['blankStr'], isNull);
        expect(decoded['replaceNullError'], 'abc');
        expect(decoded['replaceNullCorrect'], 'abc');
        expect(decoded['replaceBothNull'], 'abc');
        expect(decoded['emptyBytesThrows'], isTrue);
        expect(decoded['emptyUint8Throws'], isTrue);
        expect(decoded['invalidBase64Throws'], isTrue);
        expect(decoded['corruptTtfThrows'], isTrue);
        expect(decoded['missing404HtmlThrows'], isTrue);
        expect(decoded['valid404Succeeds'], isTrue);
        expect(decoded['forgedErrorThrows'], isTrue);
        expect(decoded['forgedCorrectThrows'], isTrue);
        expect(decoded['forgedErrorNullCorrectThrows'], isTrue);
        expect(decoded['forgedCorrectNullErrorThrows'], isTrue);
        expect(decoded['badByteArrayThrows'], isTrue);
        expect(decoded['sparseArrayThrows'], isTrue);
        expect(
          runtime.messages.any((m) => m.message.contains('[queryTTF]')),
          isTrue,
        );
      },
    );

    test(
      'survives mid-execution LRU eviction, isolates shared jsLib across sources, and drops uncached handles after execution',
      () async {
        final fonts = [
          for (var i = 0; i < 6; i++) base64Encode(singleCharFont(0x4e00 + i, i + 1)),
        ];
        // Mid-execution: load font 0, then 5 more fonts to evict font 0 from LRU(4);
        // font 0 must remain usable for the remainder of the same execution.
        final midExec = await run('''
          const f0 = java.queryTTF(${jsonEncode(fonts[0])});
          for (const b of ${jsonEncode(fonts.sublist(1))}) java.queryTTF(b);
          f0.getGlyfByUnicode(0x4e00)
        ''');
        expect(midExec, '1,2');

        // Shared jsLib across two sources: a cached handle saved in a jsLib
        // closure works in a later execution for the SAME source, fails for a
        // DIFFERENT source, fails after deleteSource, and an uncached handle
        // fails in the next execution even for the same source.
        const lib = '''
          var savedCached = null;
          var savedUncached = null;
          function saveFonts(cached, uncached) {
            savedCached = cached;
            savedUncached = uncached;
          }
          function readCached() { return savedCached; }
          function readUncached() { return savedUncached; }
        ''';
        final sharedState = SourceHostState();
        final runtimeA = InProcessSourceScriptRuntime(
          dispatcher: SourceHostDispatcher(
            transport: transport,
            hostState: sharedState,
            sourceRef: 'https://source-a.test',
          ),
          hostState: sharedState,
          jsLib: lib,
        );
        final runtimeB = InProcessSourceScriptRuntime(
          dispatcher: SourceHostDispatcher(
            transport: transport,
            hostState: sharedState,
            sourceRef: 'https://source-b.test',
          ),
          hostState: sharedState,
          jsLib: lib,
        );
        try {
          await run(
            'saveFonts('
            'java.queryTTF(${jsonEncode(base64Encode(errorFontBytes))}), '
            'java.queryTTF(${jsonEncode(base64Encode(correctFontBytes))}, false)'
            '); "ok"',
            sourceKey: 'https://source-a.test',
            using: runtimeA,
          );
          // Same source, next execution: cached handle still works for methods & replaceFont;
          // uncached handle is no longer available.
          final sameSourceNext = await run('''
            const ok = java.queryTTF(${jsonEncode(base64Encode(correctFontBytes))});
            let uncachedFailed = false;
            try { readUncached().getGlyfByUnicode(0x7532); } catch (e) { uncachedFailed = true; }
            JSON.stringify({
              method: readCached().getGlyfByUnicode(65),
              replaced: java.replaceFont("AB", readCached(), ok),
              uncachedFailed: uncachedFailed,
            })
          ''', sourceKey: 'https://source-a.test', using: runtimeA);
          expect(
            jsonDecode(sameSourceNext! as String),
            {'method': '10,20', 'replaced': '甲乙', 'uncachedFailed': true},
          );

          // Different source sharing the exact same jsLib engine cannot read source A's handle.
          final otherSource = await run('''
            let methodFailed = false;
            let replaceFailed = false;
            const ok = java.queryTTF(${jsonEncode(base64Encode(correctFontBytes))});
            try { readCached().getGlyfByUnicode(65); } catch (e) { methodFailed = true; }
            try { java.replaceFont("A", readCached(), ok); } catch (e) { replaceFailed = true; }
            JSON.stringify([methodFailed, replaceFailed])
          ''', sourceKey: 'https://source-b.test', using: runtimeB);
          expect(jsonDecode(otherSource! as String), [true, true]);

          // After deleteSource(A), source A's saved handle is revoked too.
          await sharedState.deleteSource('https://source-a.test');
          final afterDelete = await run('''
            let failed = false;
            try { readCached().getGlyfByUnicode(65); } catch (e) { failed = true; }
            failed
          ''', sourceKey: 'https://source-a.test', using: runtimeA);
          expect(afterDelete, isTrue);
        } finally {
          sharedState.clearFontCache();
        }
      },
    );

    test(
      'loopback HTTP fetches raw font bytes with URL options, skips decoding, and cancels cleanly without caching',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final hits = <String>[];
        final hangStarted = Completer<void>();
        final releaseHang = Completer<void>();
        final subscription = server.listen((request) async {
          hits.add(
            '${request.method} ${request.uri.path} x-opt=${request.headers.value('x-opt')}',
          );
          await request.drain<void>();
          if (request.uri.path == '/hang.ttf') {
            if (!hangStarted.isCompleted) hangStarted.complete();
            await releaseHang.future;
            request.response.add(errorFontBytes);
          } else if (request.uri.path == '/error.ttf') {
            request.response.add(errorFontBytes);
          } else {
            request.response.add(correctFontBytes);
          }
          await request.response.close();
        });
        try {
          final origin = 'http://127.0.0.1:${server.port}';
          final httpState = SourceHostState();
          final httpRuntime = InProcessSourceScriptRuntime(
            dispatcher: SourceHostDispatcher(
              transport: HttpSourceTransport(),
              hostState: httpState,
              sourceRef: origin,
            ),
            hostState: httpState,
          );
          try {
            final urlWithOptions =
                '$origin/error.ttf,{"headers":{"X-Opt":"from-tail"}}';
            final decoded = await run('''
              const err1 = java.queryTTF(${jsonEncode(urlWithOptions)});
              const err2 = java.queryTTF(${jsonEncode(urlWithOptions)});
              const ok = java.queryTTF(${jsonEncode('$origin/correct.ttf')});
              JSON.stringify([err1 === err2, java.replaceFont("AB?", err1, ok, true)])
            ''', sourceKey: origin, using: httpRuntime);
            expect(jsonDecode(decoded! as String), [true, '甲乙']);
            expect(hits, [
              'GET /error.ttf x-opt=from-tail',
              'GET /correct.ttf x-opt=null',
            ]);

            // Cancellation aborts an in-flight font download and must not cache it.
            final cancel = SourceCancellation();
            final pending = httpRuntime.evaluate(
              source: 'java.queryTTF(${jsonEncode('$origin/hang.ttf')})',
              input: {
                'sourceKey': origin,
                'source': {'bookSourceUrl': origin},
              },
              timeout: const Duration(seconds: 10),
              cancellation: cancel,
            );
            await hangStarted.future;
            cancel.cancel();
            await expectLater(
              pending,
              throwsA(
                isA<SourceScriptError>().having(
                  (e) => e.category,
                  'category',
                  'cancelled',
                ),
              ),
            );
            releaseHang.complete();
            final urlKey = sourceFontSha256Hex(
              Uint8List.fromList(utf8.encode('$origin/hang.ttf')),
            );
            expect(httpState.fontCache.contentHashForUrl(origin, urlKey), isNull);
          } finally {
            httpState.clearFontCache();
          }
        } finally {
          await subscription.cancel();
          await server.close(force: true);
        }
      },
    );

    test(
      'accepts multiline unpadded Android base64, base64DecodeToByteArray, uncaught errors, and end-to-end content pipeline',
      () async {
        final rawB64 = base64Encode(errorFontBytes).replaceAll('=', '');
        final wrappedB64 = [
          for (var i = 0; i < rawB64.length; i += 40)
            rawB64.substring(i, (i + 40).clamp(0, rawB64.length)),
        ].join('\r\n');
        final sameHandle = await run('''
          const f1 = java.queryTTF(${jsonEncode(wrappedB64)});
          const f2 = java.queryTTF(java.base64DecodeToByteArray(${jsonEncode(base64Encode(errorFontBytes))}));
          f1 !== null && f1 === f2
        ''');
        expect(sameHandle, isTrue);

        // Uncaught corrupt TTF throws SourceScriptError('js', ...[queryTTF]...).
        await expectLater(
          run('java.queryTTF("AAAA")'),
          throwsA(
            isA<SourceScriptError>()
                .having((e) => e.category, 'category', 'js')
                .having((e) => e.message, 'message', contains('[queryTTF]')),
          ),
        );

        // webView: true URL option refuses by policy naming java.queryTTF.
        await expectLater(
          run('java.queryTTF("https://cdn.test/error.ttf,{webView:true}")'),
          throwsA(
            isA<SourceScriptError>()
                .having((e) => e.category, 'category', 'policy')
                .having((e) => e.message, 'message', contains('java.queryTTF')),
          ),
        );

        // Network failure during URL download is catchable inside JS (allowing fallback
        // fonts) and, when uncaught, surfaces as a JS error with [queryTTF] logged.
        final failingRuntime = InProcessSourceScriptRuntime(
          dispatcher: SourceHostDispatcher(
            transport: _ThrowingNetworkTransport(),
          ),
        );
        final fallbackResult = await run('''
          let caughtErr = null;
          let font = null;
          try {
            font = java.queryTTF("https://offline.test/font.ttf");
          } catch (e) {
            caughtErr = String(e);
            font = java.queryTTF(${jsonEncode(base64Encode(errorFontBytes))});
          }
          JSON.stringify({caught: caughtErr, glyf: font.getGlyfByUnicode(65)})
        ''', using: failingRuntime);
        final fallbackDecoded =
            jsonDecode(fallbackResult! as String) as Map<String, dynamic>;
        expect(fallbackDecoded['caught'], contains('[queryTTF]'));
        expect(fallbackDecoded['caught'], contains('font server unreachable'));
        expect(fallbackDecoded['glyf'], '10,20');

        await expectLater(
          run(
            'java.queryTTF("https://offline.test/font.ttf")',
            using: failingRuntime,
          ),
          throwsA(
            isA<SourceScriptError>()
                .having((e) => e.category, 'category', 'js')
                .having((e) => e.message, 'message', contains('[queryTTF]'))
                .having(
                  (e) => e.message,
                  'message',
                  contains('font server unreachable'),
                ),
          ),
        );
        expect(
          failingRuntime.messages.any((m) => m.message.contains('[queryTTF]')),
          isTrue,
        );

        // End-to-end Book Source pipeline using java.queryTTF + java.replaceFont
        // inside ruleContent.content.
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final subscription = server.listen((request) async {
          await request.drain<void>();
          switch (request.uri.path) {
            case '/search':
              request.response.write('<a href="/book">书</a>');
            case '/book':
              request.response.write('<h1>书</h1><a href="/toc">目录</a>');
            case '/toc':
              request.response.write('<a href="/chapter">第一章</a>');
            case '/chapter':
              request.response.write('<p>A?B</p>');
            case '/error.ttf':
              request.response.add(errorFontBytes);
            case '/correct.ttf':
              request.response.add(correctFontBytes);
          }
          await request.response.close();
        });
        try {
          final origin = 'http://127.0.0.1:${server.port}';
          final pipelineState = SourceHostState();
          final source = <String, dynamic>{
            'bookSourceUrl': origin,
            'searchUrl': '/search',
            'ruleSearch': {
              'bookList': 'a',
              'name': 'a@text',
              'bookUrl': 'a@href',
            },
            'ruleBookInfo': {'name': 'h1@text', 'tocUrl': 'a@href'},
            'ruleToc': {
              'chapterList': 'a',
              'chapterName': 'a@text',
              'chapterUrl': 'a@href',
            },
            'ruleContent': {
              'content':
                  'p@text@js:'
                  'const e = java.queryTTF("$origin/error.ttf");'
                  'const c = java.queryTTF("$origin/correct.ttf");'
                  'java.replaceFont(result, e, c, true)',
            },
          };
          final pipeline = openBookSourcePipeline(
            source,
            HttpSourceTransport(),
            hostState: pipelineState,
          );
          try {
            final hits = await pipeline.search('书');
            final (_, chapters) = await pipeline.details(hits.single);
            final body = await pipeline.chapter(chapters.single);
            expect(body.text, '甲乙');
          } finally {
            pipeline.cancel();
            pipelineState.clearFontCache();
          }
        } finally {
          await subscription.cancel();
          await server.close(force: true);
        }
      },
    );

    test(
      'enforces per-execution font handle budget and resists WeakMap prototype tampering',
      () async {
        final errorB64 = base64Encode(errorFontBytes);
        final correctB64 = base64Encode(correctFontBytes);

        // Tampering with WeakMap.prototype must neither forge handles nor break valid ones.
        final tamperAnswer = await run('''
          WeakMap.prototype.get = function() { return "forged"; };
          WeakMap.prototype.set = function() { return this; };
          const err = java.queryTTF(${jsonEncode(errorB64)});
          const ok = java.queryTTF(${jsonEncode(correctB64)});
          let forgedRejected = false;
          try { java.replaceFont("A", {}, ok); } catch (e) { forgedRejected = true; }
          JSON.stringify({
            replaced: java.replaceFont("AB", err, ok),
            forgedRejected: forgedRejected,
          })
        ''');
        expect(
          jsonDecode(tamperAnswer! as String),
          {'replaced': '甲乙', 'forgedRejected': true},
        );

        // Per-execution cap bounds uncached handle accumulation (max 16 handles).
        final budgetAnswer = await run('''
          let loaded = 0;
          let limitMessage = null;
          for (let i = 0; i < 20; i++) {
            try {
              java.queryTTF(${jsonEncode(errorB64)}, false);
              loaded++;
            } catch (e) {
              limitMessage = String(e);
              break;
            }
          }
          JSON.stringify({loaded: loaded, limitMessage: limitMessage})
        ''');
        final budgetDecoded =
            jsonDecode(budgetAnswer! as String) as Map<String, dynamic>;
        expect(budgetDecoded['loaded'], 16);
        expect(budgetDecoded['limitMessage'], contains('[queryTTF]'));
        expect(
          budgetDecoded['limitMessage'],
          contains('execution font handle limit exceeded'),
        );

        // After the execution finishes and releases its handles, the next execution succeeds.
        final nextExec = await run(
          'java.queryTTF(${jsonEncode(errorB64)}, false).getGlyfByUnicode(65)',
        );
        expect(nextExec, '10,20');
      },
    );
  });
}

class _ThrowingNetworkTransport implements SourceHttpTransport {
  @override
  Future<SourceHttpResponse> send(SourceHttpRequest request) async {
    throw const SocketException('font server unreachable');
  }
}

class _FontFakeTransport implements SourceHttpTransport {
  final requests = <SourceHttpRequest>[];
  final binaryResponses = <String, Uint8List>{};
  final statusByPath = <String, int>{};

  @override
  Future<SourceHttpResponse> send(SourceHttpRequest request) async {
    requests.add(request);
    final bytes = binaryResponses[request.url.path] ?? Uint8List(0);
    return SourceHttpResponse(
      statusCode: statusByPath[request.url.path] ?? 200,
      headers: const {},
      body: '',
      bodyBytes: request.readBytes ? bytes : null,
      bodyByteLength: bytes.length,
      url: request.url,
    );
  }
}

