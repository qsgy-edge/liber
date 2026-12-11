/// Test-only destination recorder. Launch one row per Android OS process.
library;

import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:flutter/widgets.dart';
import 'package:liber/source/js_source_runtime.dart';
import 'package:liber/source/native_library.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pointycastle/digests/sha256.dart';

import 'auth_session/runner.dart' as auth;
import 'html_adapter_gate.dart' as html;
import 'http_boundary/runner.dart' as http;
import 'json_multi_url_oracle/runner.dart' as json_pages;
import 'nested_oracle_compare.dart' as nested;
import 'replace_rule_oracle/compare.dart' as reader;
import 'result_field_replay.dart' as fields;
import 'result_field_runner.dart' show productSourcePaths;
import 'state_session/runner.dart' as state;

const _commit = String.fromEnvironment('SPEC133_REPLAY_COMMIT');
const _inputsSha = String.fromEnvironment('SPEC133_REPLAY_INPUTS_SHA256');
const _jsonFixture = 'tool/json_multi_url_oracle/fixtures-selected.json';
const _jslibFixture = 'tool/nested_oracle/jslib-fixtures-selected.json';
const _stateFixture = 'tool/state_session/fixtures-selected.json';
const _authFixture = 'tool/auth_session/fixtures-selected-wv159.json';
const _httpFixture = 'tool/http_boundary/fixtures-selected.json';
const _readerFixture = 'tool/replace_rule_oracle/fixtures-selected.json';
const _readerSources = [
  'lib/source/content_processing.dart',
  'lib/source/content_re_segment.dart',
  'lib/source/java_regex.dart',
  'lib/source/js_source_runtime.dart',
  'tool/replace_rule_oracle/compare.dart',
];
const _fields = {
  'book-url-markers',
  'chapter-lifecycle',
  'chapter-relative',
  'chapter-identity',
  'reader-followthrough',
  'reader-json-replace',
  'reader-title-lifecycle',
};
final _fixtures = {
  'json-multi-url': _jsonFixture,
  'jslib': _jslibFixture,
  'state-seed': _stateFixture,
  'state-restart': _stateFixture,
  'auth-wv159-seed': _authFixture,
  'auth-wv159-restart': _authFixture,
  'http': _httpFixture,
  for (final row in _fields)
    row: 'tool/result_field_oracle/$row-fixtures-selected.json',
  'html-scalar': 'tool/html_oracle/fixtures-selected.json',
  'html-list': 'tool/html_oracle/list-fixtures-selected.json',
  'reader-replace': _readerFixture,
};
const _apkEntry = 'lib/arm64-v8a/libfjs.so';

final _hash = RegExp(r'^[0-9a-f]{64}$');
final _token = RegExp(r'^[a-z0-9][a-z0-9-]{0,79}$');

Never _refuse(String message) => throw StateError(message);

String _sha(Uint8List bytes) => SHA256Digest()
    .process(bytes)
    .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
    .join();

Map<String, dynamic> _object(File file) =>
    jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;

void _publish(File file, Map<String, Object?> value) {
  final tmp = File('${file.path}.tmp');
  tmp.writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(value)}\n',
    flush: true,
  );
  tmp.renameSync(file.path);
}

String _startTicks() {
  final stat = File('/proc/self/stat').readAsStringSync();
  final end = stat.lastIndexOf(')');
  if (end < 0) _refuse('Missing process identity');
  final ticks = stat.substring(end + 1).trim().split(RegExp(r'\s+'))[19];
  if (!RegExp(r'^[1-9][0-9]*$').hasMatch(ticks)) {
    _refuse('Invalid process identity');
  }
  return ticks;
}

void _checkInputs(
  Directory source,
  Map<String, dynamic> inputs,
  String package,
) {
  if (inputs['schemaVersion'] != 1 ||
      inputs['commit'] != _commit ||
      inputs['package'] != package) {
    _refuse('Companion build/input identity differs');
  }
  final entries = inputs['files'] as Map<String, dynamic>;
  final expected = {
    ..._fixtures.values,
    ...productSourcePaths,
    ..._readerSources,
    'tool/state_session/runner.dart',
    'tool/auth_session/runner.dart',
    'tool/http_boundary/runner.dart',
  };
  if (entries.length != expected.length ||
      !expected.every(entries.containsKey)) {
    _refuse('Companion input inventory differs');
  }
  final root = source.resolveSymbolicLinksSync();
  if (root != source.path) {
    _refuse('Companion source must be a private directory');
  }
  for (final entry in entries.entries) {
    final file = File('$root/${entry.key}');
    if (file.resolveSymbolicLinksSync() != file.path ||
        _sha(file.readAsBytesSync()) != entry.value) {
      _refuse('Companion input differs: ${entry.key}');
    }
  }
}

File _installedLibrary(
  String apkPath,
  String package,
  String expectedSha,
  File privateCopy,
) {
  final escaped = RegExp.escape(package);
  if (!RegExp(
    '^/data/app/(?:~~[A-Za-z0-9_+=-]+/)?$escaped-[A-Za-z0-9_+=-]+/base\\.apk\$',
  ).hasMatch(apkPath)) {
    _refuse('Companion base APK path is outside its installed package');
  }
  final apk = File(apkPath);
  if (apk.resolveSymbolicLinksSync() != apk.path) {
    _refuse('Companion APK path differs');
  }
  final extracted = File('${apk.parent.path}/lib/arm64/libfjs.so');
  final input = InputFileStream(apk.path);
  try {
    final decoded = ZipDecoder().decodeStream(input);
    final entry = decoded.findFile(_apkEntry);
    if (entry == null || !entry.isFile) {
      _refuse('Companion is missing its bundled ARM64 library');
    }
    final bytes = entry.content;
    if (bytes.length < 64 ||
        bytes[0] != 0x7f ||
        bytes[1] != 0x45 ||
        bytes[2] != 0x4c ||
        bytes[3] != 0x46 ||
        bytes[4] != 2 ||
        bytes[5] != 1 ||
        bytes[16] != 3 ||
        bytes[17] != 0 ||
        bytes[18] != 183 ||
        bytes[19] != 0 ||
        _sha(bytes) != expectedSha) {
      _refuse('Bundled FJS bytes or ELF64 AArch64 identity differ');
    }
    if (extracted.existsSync()) {
      if (extracted.resolveSymbolicLinksSync() != extracted.path ||
          _sha(extracted.readAsBytesSync()) != expectedSha) {
        _refuse('Android-installed native library differs from the signed APK');
      }
      return extracted;
    }
    // APKs that map uncompressed SOs may not have an installed, hashable file
    // path. The runners require one. Load the exact signed entry by explicit
    // path, without accepting a host-supplied library or a staged replacement.
    return privateCopy..writeAsBytesSync(bytes, flush: true);
  } finally {
    input.closeSync();
  }
}

Future<void> _recordReader(
  String fixturePath,
  String library,
  String libSha,
  File report,
) async {
  final fixture = _object(File(fixturePath));
  await NativeLibrary.initialize(libraryPath: library);
  try {
    final rows = await reader.observeProduct(fixture);
    _publish(report, {
      'productReportSchemaVersion': 1,
      'platform': Platform.operatingSystem,
      'fixtureId': fixture['fixtureId'],
      'corpusVersion': fixture['corpusVersion'],
      'baselineCommit': fixture['baselineCommit'],
      'comparisonBoundary': fixture['comparisonBoundary'],
      'fixtureSha256': reader.sha256LfFile(File(fixturePath)),
      'goldenSha256': null,
      'librarySha256': libSha,
      'productCommit': _commit,
      'recordedAt': DateTime.now().toUtc().toIso8601String(),
      'sourceHashes': {
        for (final path in _readerSources)
          path: _sha(File(path).readAsBytesSync()),
      },
      'product': rows,
    });
  } finally {
    await InProcessSourceScriptRuntime.dispose();
  }
}

Future<void> _record(
  String row,
  String session,
  String root,
  String library,
  String libSha,
  File report,
) async {
  final fixture = _fixtures[row]!;
  final output = report.path;
  switch (row) {
    case 'json-multi-url':
      await json_pages.main(['--platform=android', library, fixture, output]);
    case 'jslib':
      await nested.main([
        '--jslib-record',
        '--corpus=$fixture',
        library,
        output,
      ]);
    case 'state-seed':
    case 'state-restart':
      await state.main([
        row.substring('state-'.length),
        library,
        '$root/sessions/state-$session',
        output,
        '--corpus=$fixture',
      ]);
    case 'auth-wv159-seed':
    case 'auth-wv159-restart':
      await auth.main([
        row.substring('auth-wv159-'.length),
        library,
        '$root/sessions/auth-$session',
        output,
        '--corpus=$fixture',
      ]);
    case 'http':
      await http.main([
        library,
        '$root/sessions/http-$session',
        output,
        '--corpus=$fixture',
      ]);
    case 'html-scalar':
    case 'html-list':
      try {
        await html.runHtmlAdapterGate(
          libraryPath: library,
          output: report,
          corpusPath: fixture,
        );
      } finally {
        NativeLibrary.dispose();
      }
    case 'reader-replace':
      await _recordReader(fixture, library, libSha, report);
    default:
      if (!_fields.contains(row)) _refuse('Unknown product row');
      await fields.main([library, '--fixture', fixture, '--out', output]);
  }
}

void _admitReport(String row, Map<String, dynamic> result, String libSha) {
  if (result['platform'] != 'android' || result['analysisFailure'] != null) {
    _refuse('Product report is not a complete Android recording');
  }
  final library = result['identity']?['library'];
  final measured =
      result['fjsSha256'] ?? result['librarySha256'] ?? library?['sha256'];
  if (measured != libSha) _refuse('Runner used different native library bytes');
  switch (row) {
    case 'state-seed':
    case 'state-restart':
    case 'auth-wv159-seed':
    case 'auth-wv159-restart':
      if (result['status'] != 'completed' ||
          result['requestCheck']?['match'] != true ||
          result['observationCheck']?['match'] != true) {
        _refuse(
          'Session runner did not match its declared requests and observations',
        );
      }
    case 'http':
      if ((result['observations'] as List).length != 46 ||
          (result['requests'] as List).length != 55 ||
          (result['unmatchedRequests'] as List).isNotEmpty ||
          result['cleanup']['ok'] != true) {
        _refuse(
          'HTTP is incomplete (46 observations / 55 requests / cleanup required)',
        );
      }
    case 'json-multi-url':
      if ((result['cases'] as List).length != 16 ||
          result['cleanup']['ok'] != true) {
        _refuse('JSON pagination is incomplete');
      }
    case 'jslib':
      if ((result['observations'] as List).length != 18 ||
          (result['requests'] as List).length != 7) {
        _refuse('JSLIB is incomplete');
      }
    default:
      if (_fields.contains(row) &&
          (result['status'] != 'pass' ||
              result['cleanup']['serverClosed'] != true)) {
        _refuse('FIELDS scenario failed');
      }
  }
}

Future<int> _replay() async {
  if (!Platform.isAndroid ||
      Abi.current() != Abi.androidArm64 ||
      !RegExp(r'^[0-9a-f]{40}$').hasMatch(_commit) ||
      !_hash.hasMatch(_inputsSha)) {
    _refuse('Companion requires an identity-bound Android ARM64 build');
  }
  final package = 'com.liber.liber.spec133replay.v${_commit.substring(0, 7)}';
  final files = await getApplicationSupportDirectory();
  final canonical = files.resolveSymbolicLinksSync();
  if (!canonical.endsWith('/$package/files')) {
    _refuse('Wrong companion sandbox');
  }
  final root = '$canonical/spec133-destination';
  for (final path in [root, '$root/out', '$root/sessions']) {
    final directory = Directory(path);
    if (directory.resolveSymbolicLinksSync() != path) {
      _refuse('Companion directory escapes its sandbox: $path');
    }
  }
  final inputs = File('$root/inputs.json');
  final inputBytes = inputs.readAsBytesSync();
  if (_sha(inputBytes) != _inputsSha) _refuse('Companion input seal differs');
  final source = Directory('$root/source');
  _checkInputs(
    source,
    jsonDecode(utf8.decode(inputBytes)) as Map<String, dynamic>,
    package,
  );
  final request = _object(File('$root/request.json'));
  final id = request['id'];
  final row = request['row'];
  final session = request['session'];
  final apkPath = request['apkPath'];
  final librarySha = request['librarySha256'];
  if (request['schemaVersion'] != 1 ||
      request.length != 6 ||
      id is! String ||
      !_token.hasMatch(id) ||
      row is! String ||
      !_fixtures.containsKey(row) ||
      session is! String ||
      !_token.hasMatch(session) ||
      apkPath is! String ||
      librarySha is! String ||
      !_hash.hasMatch(librarySha)) {
    _refuse('Invalid companion request');
  }
  final out = Directory('$root/out/$id');
  if (FileSystemEntity.typeSync(out.path, followLinks: false) !=
      FileSystemEntityType.notFound) {
    _refuse('Refusing to overwrite a previous run: $id');
  }
  out.createSync();
  final receipt = <String, Object?>{
    'schemaVersion': 1,
    'id': id,
    'row': row,
    'session': session,
    'commit': _commit,
    'inputsSha256': _inputsSha,
    'platform': Platform.operatingSystem,
    'pid': pid,
    'processStartTicks': _startTicks(),
  };
  final report = File('${out.path}/product.json');
  final privateCopy = File('${out.path}/libfjs.so');
  String? failure;
  var code = 1;
  try {
    final library = _installedLibrary(
      apkPath,
      package,
      librarySha,
      privateCopy,
    ).path;
    receipt.addAll({'libraryPath': library, 'librarySha256': librarySha});
    _publish(File('${out.path}/started.json'), receipt);
    Directory.current = source.path;
    exitCode = 0;
    await _record(row, session, root, library, librarySha, report);
    code = exitCode;
    if (code != 0) _refuse('Product runner exited with $code');
    _admitReport(row, _object(report), librarySha);
  } catch (error, stack) {
    failure = '$error';
    if (code == 0) code = 1;
    debugPrint('$error\n$stack');
  } finally {
    try {
      if (privateCopy.existsSync()) privateCopy.deleteSync();
    } on FileSystemException catch (error) {
      failure ??= '$error';
      if (code == 0) code = 1;
    }
  }
  final privateLibraryRemoved =
      FileSystemEntity.typeSync(privateCopy.path, followLinks: false) ==
      FileSystemEntityType.notFound;
  if (!privateLibraryRemoved) {
    failure ??= 'Private native library copy remains';
    if (code == 0) code = 1;
  }
  final hasReport = report.existsSync();
  _publish(File('${out.path}/terminal.json'), {
    ...receipt,
    'status': code == 0 ? 'completed' : 'failed',
    'exitCode': code,
    'report': hasReport ? 'product.json' : null,
    'reportSha256': hasReport ? _sha(report.readAsBytesSync()) : null,
    'privateLibraryRemoved': privateLibraryRemoved,
    'failure': ?failure,
  });
  return code;
}

Future<void> main() async {
  final binding = WidgetsFlutterBinding.ensureInitialized();
  runApp(const SizedBox.shrink());
  // Let a normal visible launch draw, but do not depend on vsync (screen off).
  await binding.endOfFrame.timeout(
    const Duration(seconds: 1),
    onTimeout: () {},
  );
  try {
    exit(await _replay());
  } catch (error, stack) {
    debugPrint('Companion refused: $error\n$stack');
    exit(1);
  }
}
