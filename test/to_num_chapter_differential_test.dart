import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:liber/domain/contracts.dart';
import 'package:liber/source/book_source_service.dart';
import 'package:liber/source/js_source_runtime.dart';
import 'package:liber/source/source_host_dispatcher.dart';
import 'package:pointycastle/digests/sha1.dart';

import 'native_library.dart';

/// The frozen comparison for `java.toNumChapter` (the Chinese-numeral row).
///
/// Both goldens execute the frozen `AppPattern.kt` and `StringUtils.kt` on a
/// host JVM (`tool/tonum_chapter_oracle/`):
/// the frozen bytes hold the pattern and the numeral conversion, and the member
/// that composes them is a transcription the harness verifies against
/// `JsExtensions.kt` on every run. This test runs the product's own
/// `java.toNumChapter` member — through the script-runtime entry a Book Source
/// reaches, not a Dart helper — over the same corpus and compares the two.
///
/// The corpus holds no declared divergence and no `notCompared` row: every case
/// in `fixtures.json` has one golden value here, and the first test is what
/// keeps that true if the corpus grows. The device row stays `not-run`
/// (`evidence/jvm-host/manifest.json`), so this is a host-JVM source execution,
/// not the four-stage device golden.
void main() {
  const fixturesPath = 'tool/tonum_chapter_oracle/fixtures.json';
  const goldenPath = 'tool/tonum_chapter_oracle/evidence/jvm-host/golden.json';

  final fixtures = (jsonDecode(File(fixturesPath).readAsStringSync()) as Map)
      .cast<String, dynamic>();
  final cases = (fixtures['cases'] as List).cast<Map>();
  final golden = (jsonDecode(File(goldenPath).readAsStringSync()) as Map)
      .cast<String, dynamic>();

  const selectedPath = 'tool/tonum_chapter_oracle/evidence/jvm-host-selected';
  const selectedBaseline = 'a7d37f1707a70a459ad708f4fe79341d1e42d716';

  late InProcessSourceScriptRuntime runtime;

  setUpAll(
    () => InProcessSourceScriptRuntime.initialize(
      libraryPath: nativeLibraryPath(),
    ),
  );
  tearDownAll(InProcessSourceScriptRuntime.dispose);
  setUp(
    () => runtime = InProcessSourceScriptRuntime(
      dispatcher: SourceHostDispatcher(transport: _NoHostCalls()),
    ),
  );

  Future<Object?> run(String script) => runtime.evaluate(
    source: script,
    input: const {'sourceKey': 'http://to.num.chapter'},
    timeout: const Duration(seconds: 5),
  );

  test('every case in the corpus has a golden row', () {
    expect(golden.keys.toSet(), {for (final c in cases) c['name'] as String});
  });

  test('the frozen corpus names its own provenance', () {
    expect(fixtures['baseline'], '14dd24945b2914ce2708b8abaa4ee67ceef892af');
    final sources = (fixtures['frozenSources'] as List).cast<Map>();
    expect(
      sources.map((s) => s['path']).whereType<String>(),
      containsAll(<String>[
        'app/src/main/java/io/legado/app/help/JsExtensions.kt',
        'app/src/main/java/io/legado/app/constant/AppPattern.kt',
        'app/src/main/java/io/legado/app/utils/StringUtils.kt',
      ]),
    );
  });

  test('historical and selected manifests retain distinct provenance', () {
    final historical =
        jsonDecode(
              File(
                'tool/tonum_chapter_oracle/evidence/jvm-host/manifest.json',
              ).readAsStringSync(),
            )
            as Map;
    final selected =
        jsonDecode(File('$selectedPath/manifest.json').readAsStringSync())
            as Map;
    expect(historical['baseline'], '14dd24945b2914ce2708b8abaa4ee67ceef892af');
    expect(selected['baseline'], selectedBaseline);
    expect(selected['fixtures'], fixturesPath);
    expect(selected['golden'], '$selectedPath/golden.json');
    expect(
      historical['goldenSha1'],
      '250bccb5446b08f1e571abcecd17639627daa71a',
    );
    expect(selected['goldenSha1'], '250bccb5446b08f1e571abcecd17639627daa71a');
    expect(
      selected['fixturesSha1'],
      'cc9017d6f7f0d044e20a81b7a2f3f485071dbadf',
    );
    expect(selected['fixturesBaseline'], fixtures['baseline']);
    expect(selected['pins'], 'tool/tonum_chapter_oracle/frozen-selected.sha1');
    expect(
      selected['harness'],
      'tool/tonum_chapter_oracle/ToNumChapterOracle.kt',
    );
    String sha1(String path) => SHA1Digest()
        .process(
          utf8.encode(File(path).readAsStringSync().replaceAll('\r\n', '\n')),
        )
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    expect(sha1(goldenPath), historical['goldenSha1']);
    expect(sha1('$selectedPath/golden.json'), selected['goldenSha1']);
    expect(sha1(fixturesPath), selected['fixturesSha1']);
    expect(sha1(selected['pins'] as String), selected['pinsSha1']);
    expect(sha1(selected['harness'] as String), selected['harnessSha1']);
    expect(
      sha1('tool/tonum_chapter_oracle/FrozenDebugStub.kt'),
      selected['stubSha1'],
    );
    expect(
      sha1('tool/tonum_chapter_oracle/run_golden.sh'),
      selected['scriptSha1'],
    );
    expect((historical['deviceRow'] as Map)['status'], 'not-run');
    expect((selected['deviceRow'] as Map)['status'], 'not-run');
    final sources = (selected['frozenSources'] as List).cast<Map>();
    expect(
      {for (final source in sources) source['path']: source['sha1']},
      {
        'app/src/main/java/io/legado/app/help/JsExtensions.kt':
            '41b34fae7ca1d6f9c8d4241d3c61e2b12066c93b',
        'app/src/main/java/io/legado/app/constant/AppPattern.kt':
            '3b2969f6be727cd03ee2b53b91c9cb282ac47803',
        'app/src/main/java/io/legado/app/utils/StringUtils.kt':
            '8dbf018c04ffcf117794593beaeebe7b717b0d81',
      },
    );
  });

  test('selected golden covers the unchanged corpus', () {
    final selected =
        jsonDecode(File('$selectedPath/golden.json').readAsStringSync()) as Map;
    expect(selected.keys.toSet(), {for (final c in cases) c['name'] as String});
    expect(cases.length, 26);
  });

  test(
    'the product member matches the selected member for every case',
    () async {
      final selected =
          jsonDecode(File('$selectedPath/golden.json').readAsStringSync())
              as Map;
      for (final c in cases) {
        final input = c['input'];
        final actual = await run('java.toNumChapter(${jsonEncode(input)})');
        expect(
          actual,
          selected[c['name']],
          reason: '${c['name']} ($input): ${c['note']}',
        );
      }
      stdout.writeln(
        'toNumChapter a7d37f17 compared: ${cases.length}, notCompared: 0',
      );
    },
  );

  test('the product member matches the frozen member for every case', () async {
    for (final c in cases) {
      final name = c['name'] as String;
      final input = c['input'];
      final actual = await run('java.toNumChapter(${jsonEncode(input)})');
      expect(actual, golden[name], reason: '$name ($input): ${c['note']}');
    }
    stdout.writeln(
      'toNumChapter 14dd2494 compared: ${cases.length}, notCompared: 0',
    );
  });
}

/// The member reads no network, cache or cookie state, so any host call is a
/// fixture defect rather than a compared observation.
class _NoHostCalls implements SourceHttpTransport, BookSourceTransport {
  @override
  Future<SourceHttpResponse> send(SourceHttpRequest request) =>
      throw StateError(
        'java.toNumChapter reached the HTTP transport: ${request.url}',
      );

  @override
  Future<String> request({
    required BookSourceStage stage,
    required String path,
  }) => throw StateError(
    'java.toNumChapter reached the book-source transport: $path',
  );
}
