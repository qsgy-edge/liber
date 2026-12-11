/// Offline A3 cross-platform comparator for recorded HTML and Reader reports.
///
/// Leaves `tool/html_adapter_gate.dart` and `tool/replace_rule_oracle/compare.dart`
/// untouched so the signed A3 collector provenance pins remain intact, while
/// enforcing identical raw-batch admission, golden identity, library SHA-256,
/// platform binding, and observation/row comparison across destination platforms
/// (`windows`, `linux`, `android`, `macos`, `ios`).
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pointycastle/digests/sha256.dart';

import 'verify.dart';

const _admittedPlatforms = {'windows', 'linux', 'android', 'macos', 'ios'};
const _htmlComparatorPath = 'tool/html_adapter_gate.dart';
const _readerComparatorPath = 'tool/replace_rule_oracle/compare.dart';
const _htmlSchemaVersion = 1;
const _selectedHtmlPins = {
  'HTML-SELECTED-01':
      '5b5bca0204fba6e1da4abdb8fd64fb7b0017dab5bf560098ef4b97f36117c266',
  'HTML-LIST-SELECTED-01':
      '837228894594decc6dcf195cd565365ef461c760f02cbb6b02e32f0fa7f6eb01',
};
const _readerBaseline = 'a7d37f1707a70a459ad708f4fe79341d1e42d716';
const _readerTargetSha =
    '593cc00c7d588e78cc32775d85aeb4d05957c6fd56f4ba942096753e8a5283b5';
const _readerFixtureShaLf =
    '6d73f51c2a03a93b728075a2d2acb4b8a4c8e31f454961b6a4eb7c3e318a1548';
const _readerSourcePaths = [
  'lib/source/content_processing.dart',
  'lib/source/content_re_segment.dart',
  'lib/source/java_regex.dart',
  'lib/source/js_source_runtime.dart',
  _readerComparatorPath,
];

final _shaPattern = RegExp(r'^[0-9a-f]{64}$');
final _commitPattern = RegExp(r'^[0-9a-f]{40}$');

String _sha256Bytes(List<int> bytes) => SHA256Digest()
    .process(bytes is Uint8List ? bytes : Uint8List.fromList(bytes))
    .map((b) => b.toRadixString(16).padLeft(2, '0'))
    .join();

String _sha256File(File file) => _sha256Bytes(file.readAsBytesSync());

String _sha256LfFile(File file) {
  final text = file.readAsStringSync().replaceAll('\r\n', '\n');
  return _sha256Bytes(utf8.encode(text));
}

bool _isHash(Object? value) => value is String && _shaPattern.hasMatch(value);

bool _isStringList(Object? value) =>
    value is List && value.every((item) => item is String);

bool _deepEqual(Object? a, Object? b) {
  if (a is Map && b is Map) {
    return a.length == b.length &&
        a.keys.every((key) => b.containsKey(key) && _deepEqual(a[key], b[key]));
  }
  if (a is List && b is List) {
    return a.length == b.length &&
        List.generate(a.length, (i) => i).every((i) => _deepEqual(a[i], b[i]));
  }
  return a == b;
}

Map<String, Object?> _decodeObject(List<int> bytes, String label) {
  final decoded = jsonDecode(utf8.decode(bytes));
  if (decoded is! Map<String, Object?>) {
    throw FormatException('$label must be a JSON object');
  }
  return decoded;
}

({String kind, Object? payload}) _htmlOutcome(Map item, String context) {
  final hasValue = item.containsKey('value');
  final hasError = item.containsKey('error');
  if (hasValue == hasError) {
    throw StateError('$context must carry exactly one of value or error');
  }
  return hasValue
      ? (kind: 'value', payload: item['value'])
      : (kind: 'error', payload: item['error']);
}

Map<String, Map<String, Object?>> _validateHtmlRows(
  Object? observations,
  List<Map<String, Object?>> cases, {
  required String side,
}) {
  if (observations is! List) {
    throw StateError('$side observations missing');
  }
  final methods = <String, String>{
    for (final entry in cases)
      entry['id']! as String: entry['method'] as String? ?? 'getString',
  };
  final rows = <String, Map<String, Object?>>{};
  for (final item in observations) {
    if (item is! Map<String, Object?>) {
      throw StateError('$side observation must be an object');
    }
    final id = item['id'];
    if (id is! String || id.isEmpty) {
      throw StateError('$side observation id must be nonempty');
    }
    if (rows.containsKey(id)) {
      throw StateError('Duplicate $side observation id: $id');
    }
    final method = methods[id];
    if (method == null) {
      throw StateError('$side observation id is not declared: $id');
    }
    final context = '$side observation $id';
    final outcome = _htmlOutcome(item, context);
    final value = outcome.payload;
    if (outcome.kind == 'error') {
      if (value is! String || value.trim().isEmpty) {
        throw StateError('$context error must be a nonempty string');
      }
    } else if (method == 'getStringList' || method == 'getStringListUrl') {
      if (value != null &&
          (value is! List || value.any((entry) => entry is! String))) {
        throw StateError('$context value must be a string list or null');
      }
    } else if (value != null && value is! String) {
      throw StateError('$context value must be a string or null');
    }
    rows[id] = item;
  }
  if (rows.length != cases.length) {
    throw StateError(
      '$side observation ids differ from the declared corpus ids',
    );
  }
  return rows;
}

int _compareHtml({
  required String targetPlatform,
  required String libraryPath,
  required String goldenPath,
  required String fixturePath,
  required String productReportPath,
  required String batchReceiptPath,
  required String frozenSource,
  required String javaHome,
  required String androidSdk,
  required File output,
}) {
  final fixtureFile = File(fixturePath);
  final fixtureBytes = fixtureFile.readAsBytesSync();
  final corpus = _decodeObject(fixtureBytes, 'HTML fixture');
  final fixtureId = corpus['fixtureId'];
  final corpusVersion = corpus['corpusVersion'];
  final corpusSha256 = _sha256Bytes(fixtureBytes);
  if (fixtureId is! String ||
      _selectedHtmlPins[fixtureId] != corpusSha256 ||
      corpusVersion is! int ||
      corpusVersion != 1) {
    throw const FormatException('Selected HTML corpus identity or pin differs');
  }
  final cases = (corpus['cases']! as List).cast<Map<String, Object?>>();

  final goldenBytes = File(goldenPath).readAsBytesSync();
  final goldenSha256 = _sha256Bytes(goldenBytes);
  final golden = _decodeObject(goldenBytes, 'HTML golden');

  final receipt = verifyA3Capture(
    receiptPath: batchReceiptPath,
    fixturePath: fixturePath,
    goldenPath: goldenPath,
    frozenSource: frozenSource,
    javaHome: javaHome,
    androidSdk: androidSdk,
  );
  final comparatorSha256 = _sha256File(File(_htmlComparatorPath));
  final captureCommit = receipt['captureCommit'];
  final asset = receipt['asset'];
  final fingerprint = receipt['fingerprint'];
  if (receipt['status'] != 'admitted' ||
      receipt['goldenSha256'] != goldenSha256 ||
      receipt['comparatorSha256'] != comparatorSha256 ||
      captureCommit is! String ||
      captureCommit.isEmpty ||
      asset is! String ||
      asset.isEmpty ||
      fingerprint is! String ||
      fingerprint.isEmpty) {
    throw const FormatException('A3 HTML raw-batch admission differs');
  }

  final goldenCorpus = golden['corpus'];
  if (golden['baselineCommit'] != corpus['baselineCommit'] ||
      golden['entryPoint'] != corpus['entryPoint'] ||
      goldenCorpus is! Map ||
      goldenCorpus['asset'] != asset ||
      goldenCorpus['bytes'] != fixtureBytes.length ||
      goldenCorpus['sha256'] != corpusSha256 ||
      goldenCorpus['fixtureId'] != fixtureId ||
      goldenCorpus['corpusVersion'] != corpusVersion ||
      goldenCorpus['schemaVersion'] != _htmlSchemaVersion ||
      golden['fingerprint'] != fingerprint) {
    throw StateError('Frozen HTML golden identity mismatch');
  }
  final frozenRows = _validateHtmlRows(
    golden['observations'],
    cases,
    side: 'Frozen golden',
  );

  final librarySha256 = _sha256File(File(libraryPath));
  final productBytes = File(productReportPath).readAsBytesSync();
  final productReportSha256 = _sha256Bytes(productBytes);
  final product = _decodeObject(productBytes, 'HTML product report');
  if (product['frozenGolden'] != 'not-run' ||
      product['platform'] != targetPlatform ||
      product['corpusFixtureId'] != fixtureId ||
      product['corpusVersion'] != corpusVersion ||
      product['corpusSha256'] != corpusSha256 ||
      product['fixturesSha256'] != corpusSha256 ||
      product['baselineCommit'] != corpus['baselineCommit'] ||
      product['entryPoint'] != corpus['entryPoint'] ||
      product['cases'] != cases.length ||
      product['librarySha256'] != librarySha256) {
    throw const FormatException(
      'HTML product report corpus, platform or library binding differs',
    );
  }
  final observedMap = _validateHtmlRows(
    product['observations'],
    cases,
    side: 'Product report',
  );
  for (final entry in cases) {
    final id = entry['id']! as String;
    if (observedMap[id]!['rule'] != entry['rule']) {
      throw FormatException('Product report observation $id rule differs');
    }
  }
  final observations = observedMap.values.toList();

  final expectedFailures = <String>[];
  for (final entry in cases) {
    if (!entry.containsKey('expected')) continue;
    final id = entry['id']! as String;
    final outcome = _htmlOutcome(observedMap[id]!, 'Observation $id');
    if (outcome.kind != 'value' ||
        jsonEncode(outcome.payload) != jsonEncode(entry['expected'])) {
      expectedFailures.add(
        '$id\n  expected: ${jsonEncode(entry['expected'])}\n  observed: '
        '${jsonEncode(outcome.payload)} (${outcome.kind})',
      );
    }
  }

  final mismatches = <String>[];
  for (final item in observations) {
    final id = item['id']! as String;
    final frozenOutcome = _htmlOutcome(
      frozenRows[id]!,
      'Frozen observation $id',
    );
    final observedOutcome = _htmlOutcome(item, 'Observation $id');
    if (frozenOutcome.kind != observedOutcome.kind ||
        jsonEncode(frozenOutcome.payload) !=
            jsonEncode(observedOutcome.payload)) {
      mismatches.add(
        '$id: frozen=${jsonEncode(frozenOutcome.payload)} '
        '(${frozenOutcome.kind}) $targetPlatform='
        '${jsonEncode(observedOutcome.payload)} (${observedOutcome.kind})',
      );
    }
  }
  final failed = mismatches.isNotEmpty;
  final report = <String, Object?>{
    'comparer': 'tool/a3_consolidated_oracle/compare_recorded.dart',
    'platform': targetPlatform,
    'comparisonHostPlatform': Platform.operatingSystem,
    'corpusPath': fixturePath,
    'corpusFixtureId': fixtureId,
    'corpusVersion': corpusVersion,
    'corpusSha256': corpusSha256,
    'baselineCommit': corpus['baselineCommit'],
    'entryPoint': corpus['entryPoint'],
    'status': failed ? 'fail' : 'pass',
    'frozenGolden': goldenPath,
    'goldenSha256': goldenSha256,
    'captureCommit': captureCommit,
    'comparatorSha256': comparatorSha256,
    'batchReceiptSha256': _sha256File(File(batchReceiptPath)),
    'productReportPath': productReportPath,
    'productReportSha256': productReportSha256,
    'librarySha256': librarySha256,
    'fixturesSha256': corpusSha256,
    'cases': cases.length,
    'observations': observations,
    'expectationMismatches': expectedFailures,
    'frozenMismatches': mismatches,
  };
  output.parent.createSync(recursive: true);
  output.writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(report)}\n',
  );
  stdout.writeln(
    'a3-recorded html ($targetPlatform): ${report['status']} '
    '(${cases.length} cases, ${mismatches.length} mismatches) -> ${output.path}',
  );
  return failed ? 1 : 0;
}

bool _isReaderProductOutcome(Map<String, Object?> row) {
  final selection = row['selection'];
  if (row['id'] is! String ||
      selection is! Map ||
      selection.length != 2 ||
      !_isStringList(selection['title']) ||
      !_isStringList(selection['content']) ||
      !_isStringList(row['notices']) ||
      !_isStringList(row['disabledRules'])) {
    return false;
  }
  return switch (row['status']) {
    'observed' =>
      row['title'] is String &&
          row['content'] is String &&
          !row.containsKey('error'),
    'error' =>
      row['error'] is String &&
          (row['error']! as String).trim().isNotEmpty &&
          (!row.containsKey('title') || row['title'] is String) &&
          !row.containsKey('content'),
    _ => false,
  };
}

int _compareReader({
  required String targetPlatform,
  required String libraryPath,
  required String goldenPath,
  required String fixturePath,
  required String productReportPath,
  required String batchReceiptPath,
  required String frozenSource,
  required String javaHome,
  required String androidSdk,
  required String? productSourceRoot,
  required File output,
}) {
  final fixtureFile = File(fixturePath);
  final fixture = _decodeObject(
    fixtureFile.readAsBytesSync(),
    'Reader fixture',
  );
  final fixtureSha256 = _sha256LfFile(fixtureFile);
  final target = fixture['target'];
  if (fixture['fixtureId'] != 'REPLACE-17' ||
      fixture['corpusVersion'] != 2 ||
      fixture['baselineCommit'] != _readerBaseline ||
      target is! Map ||
      target['package'] != 'com.legado.app.debug' ||
      target['apkSha256'] != _readerTargetSha ||
      fixtureSha256 != _readerFixtureShaLf) {
    throw const FormatException('Selected Reader corpus identity differs');
  }

  final goldenBytes = File(goldenPath).readAsBytesSync();
  final goldenSha256 = _sha256Bytes(goldenBytes);
  final golden = _decodeObject(goldenBytes, 'Reader golden');

  final receipt = verifyA3Capture(
    receiptPath: batchReceiptPath,
    fixturePath: fixturePath,
    goldenPath: goldenPath,
    frozenSource: frozenSource,
    javaHome: javaHome,
    androidSdk: androidSdk,
  );
  final comparatorSha256 = _sha256File(File(_readerComparatorPath));
  final captureCommit = receipt['captureCommit'];
  final fingerprint = receipt['fingerprint'];
  final scratchRoot = receipt['scratchRoot'];
  final preferencePrefix = receipt['preferencePrefix'];
  if (receipt['status'] != 'admitted' ||
      receipt['goldenSha256'] != goldenSha256 ||
      receipt['comparatorSha256'] != comparatorSha256 ||
      captureCommit is! String ||
      captureCommit.isEmpty ||
      fingerprint is! String ||
      fingerprint.isEmpty ||
      scratchRoot is! String ||
      scratchRoot.isEmpty ||
      preferencePrefix is! String ||
      preferencePrefix.isEmpty) {
    throw const FormatException('A3 Reader raw-batch admission differs');
  }

  // Validate golden identity, initialization, isolation, cleanup & 14-row partition.
  final identity = golden['identity'];
  final provenance = golden['provenance'];
  final initialization = golden['hostInitialization'];
  final isolation = golden['isolation'];
  final startup = golden['startupContainment'];
  final owner = golden['terminalOwner'];
  final entryPoints = golden['entryPoints'];
  final referenceSources = (fixture['frozenSources']! as List).cast<Map>();
  final requiredWrappers = {
    for (final row
        in ((fixture['hostInitialization']! as Map)['registrations']! as List)
            .cast<Map>())
      row['type']: row['factory'],
  };
  final probe = isolation is Map ? isolation['preferenceProbe'] : null;
  if (golden['fixtureId'] != fixture['fixtureId'] ||
      golden['corpusVersion'] != fixture['corpusVersion'] ||
      golden['baselineCommit'] != fixture['baselineCommit'] ||
      golden['boundary'] != fixture['comparisonBoundary'] ||
      golden['fixtureSha256'] != fixtureSha256 ||
      golden['fingerprint'] != fingerprint ||
      golden['paragraphIndent'] != '　　' ||
      golden.containsKey('hostCapture') ||
      golden['a3'] is! Map ||
      golden['firebaseStartupContainment'] is! Map ||
      identity is! Map ||
      !_isHash(identity['harnessApkSha256']) ||
      !_isHash(identity['corpusAssetSha256']) ||
      !_isHash(identity['provenanceAssetSha256']) ||
      identity['targetPackage'] != 'com.legado.app.debug' ||
      identity['targetApkSha256'] != _readerTargetSha ||
      identity['harnessPackage'] != 'io.liber.oracle.a3' ||
      identity['corpusSha256Lf'] != fixtureSha256 ||
      provenance is! Map ||
      provenance['baselineCommit'] != _readerBaseline ||
      provenance['corpusSha256Lf'] != fixtureSha256 ||
      provenance['corpusAssetSha256'] != identity['corpusAssetSha256'] ||
      !_isHash(provenance['dexSha256']) ||
      provenance['referenceHashes'] is! Map ||
      !referenceSources.every(
        (row) =>
            (provenance['referenceHashes'] as Map)[row['path']] ==
            row['sha256'],
      ) ||
      initialization is! Map ||
      initialization['verified'] != true ||
      initialization['applicationAttached'] != false ||
      initialization['method'] !=
          (fixture['hostInitialization']! as Map)['method'] ||
      !_deepEqual(initialization['registeredWrappers'], requiredWrappers) ||
      isolation is! Map ||
      isolation['verified'] != true ||
      isolation['application'] !=
          'io.liber.oracle.nested.GuardedReaderApplication' ||
      isolation['preferencesPrefix'] != preferencePrefix ||
      isolation['scratchRoot'] is! String ||
      !(isolation['scratchRoot'] as String).endsWith('/$scratchRoot') ||
      probe is! Map ||
      probe['registered'] != true ||
      probe['committed'] != true ||
      probe['scopedFile'] != true ||
      probe['installationFile'] != false ||
      startup is! Map ||
      startup['intercepted'] != 1 ||
      startup['handled'] != 1 ||
      startup['beforeBinding'] != true ||
      owner is! Map ||
      owner['scope'] != 'Coroutine.DEFAULT' ||
      owner['rootActive'] != true ||
      owner['rootCompleted'] != false ||
      owner['baselineChildren'] != 0 ||
      entryPoints is! Map ||
      entryPoints['getContentArity'] != 10 ||
      entryPoints['getDisplayTitleArity'] != 4 ||
      golden['settingsBefore'] is! Map ||
      !(golden['settingsBefore'] as Map).containsKey('backupPath') ||
      (golden['settingsBefore'] as Map)['backupPath'] != null) {
    throw const FormatException(
      'Selected Reader golden identity or isolation is unverified',
    );
  }
  final cleanup = golden['cleanup'];
  if (cleanup is! Map ||
      cleanup['databaseClosed'] != true ||
      cleanup['scratchRemoved'] != true ||
      cleanup['terminalProved'] != true ||
      cleanup['activityLaunchAttempts'] != 0 ||
      cleanup['scratchRetained'] != false) {
    throw const FormatException('Selected Reader golden cleanup is unverified');
  }

  final cases = (fixture['cases']! as List).cast<Map<String, Object?>>();
  final ids = [for (final item in cases) item['id']];
  final frozen = (golden['rows']! as List).cast<Map<String, Object?>>();
  if (!_deepEqual(
    frozen.map((row) => row['id']).toList(),
    ids.where((id) => id != 'timeout').toList(),
  )) {
    throw const FormatException(
      'Selected Reader frozen partition identity/order differs',
    );
  }
  for (final row in frozen) {
    if (row['status'] != 'observed') {
      throw FormatException('Frozen Reader row ${row['id']} is not observed');
    }
  }

  final librarySha256 = _sha256File(File(libraryPath));
  final productBytes = File(productReportPath).readAsBytesSync();
  final productReportSha256 = _sha256Bytes(productBytes);
  final recording = _decodeObject(productBytes, 'Reader product report');
  final productCommit = recording['productCommit'];
  final sourceHashes = recording['sourceHashes'];
  final recordedAt = recording['recordedAt'];
  if (recording['productReportSchemaVersion'] != 1 ||
      recording['platform'] != targetPlatform ||
      !recording.containsKey('goldenSha256') ||
      recording['goldenSha256'] != null ||
      recording['fixtureId'] != fixture['fixtureId'] ||
      recording['corpusVersion'] != fixture['corpusVersion'] ||
      recording['baselineCommit'] != fixture['baselineCommit'] ||
      recording['comparisonBoundary'] != fixture['comparisonBoundary'] ||
      recording['fixtureSha256'] != fixtureSha256 ||
      recording['librarySha256'] != librarySha256 ||
      productCommit is! String ||
      !_commitPattern.hasMatch(productCommit) ||
      sourceHashes is! Map ||
      sourceHashes.length != _readerSourcePaths.length ||
      !_readerSourcePaths.every((path) => _isHash(sourceHashes[path])) ||
      recordedAt is! String ||
      DateTime.tryParse(recordedAt) == null) {
    throw const FormatException(
      'Reader product report corpus, platform, library or recording identity differs',
    );
  }
  if (productSourceRoot != null) {
    final root = Directory(productSourceRoot);
    for (final rel in _readerSourcePaths) {
      final expected = _sha256File(File('${root.path}/$rel'));
      if (sourceHashes[rel] != expected) {
        throw FormatException('Reader product source hash differs: $rel');
      }
    }
  }
  final rawProduct = recording['product'];
  if (rawProduct is! List || rawProduct.length != cases.length) {
    throw const FormatException('Reader product report rows missing');
  }
  final product = <Map<String, Object?>>[
    for (final row in rawProduct)
      if (row is Map<String, Object?> && _isReaderProductOutcome(row))
        row
      else
        throw const FormatException(
          'Reader product report has invalid outcome',
        ),
  ];
  if (!_deepEqual(product.map((row) => row['id']).toList(), ids)) {
    throw const FormatException('Reader product case order differs');
  }

  final rows = <Map<String, Object?>>[];
  for (var i = 0; i < cases.length; i++) {
    final input = cases[i];
    final actual = product[i];
    final isTimeout = input['id'] == 'timeout';
    final expected = isTimeout
        ? null
        : frozen.singleWhere((row) => row['id'] == input['id']);
    final differences = <Map<String, Object?>>[];
    final observations = <String, Object?>{};
    final policy = switch (input['id']) {
      'timeout' =>
        'ADR 0011: no verified timeout-policy witness; the A3 success '
            'partition excludes timeout and comparison is partial.',
      'refusal' =>
        'Named unsupported possessive-quantifier refusal; #49 JS '
            'execution is integrated, not a blanket JS refusal.',
      _ => null,
    };
    for (final field in ['title', 'content', 'selection', 'disabledRules']) {
      if (expected == null || expected['status'] != 'observed') {
        observations[field] = 'not-run';
        continue;
      }
      if (!expected.containsKey(field) || !actual.containsKey(field)) {
        throw FormatException('${input['id']} missing $field');
      }
      final equal = _deepEqual(actual[field], expected[field]);
      observations[field] = equal ? 'pass' : 'fail';
      if (!equal) {
        differences.add({
          'field': field,
          'frozen': expected[field],
          'product': actual[field],
        });
      }
    }
    final status = actual['status'] != 'observed'
        ? 'fail'
        : isTimeout
        ? 'not-run'
        : differences.isEmpty
        ? 'pass'
        : policy != null &&
              differences.every((diff) => diff['field'] == 'content')
        ? 'notCompared'
        : 'fail';
    rows.add({
      'id': input['id'],
      'status': status,
      'frozenStatus': expected?['status'] ?? 'not-run',
      'productStatus': actual['status'],
      'observations': observations,
      'differences': differences,
      'policy': ?policy,
      if (expected != null) ...{
        'frozenReturnFields': {
          'textList': expected['textList'],
          'sameTitleRemoved': expected['sameTitleRemoved'],
          'effectiveRules': expected['effectiveRules'],
        },
        'frozenReturnFieldsComparison':
            'notCompared: product exposes final text only',
      },
      if (isTimeout) ...{
        'comparison': 'notCompared',
        'restartObservation': 'not-run',
        'timeoutCoverage':
            'not-run: A3 excludes timeout and no witness was supplied',
      },
    });
  }
  final counts = {
    for (final state in ['pass', 'fail', 'notCompared', 'not-run'])
      state: rows.where((row) => row['status'] == state).length,
  };
  final hasFail = counts['fail']! > 0;
  final status = hasFail ? 'fail' : 'partial-missing-timeout-witness';
  final report = <String, Object?>{
    'comparer': 'tool/a3_consolidated_oracle/compare_recorded.dart',
    'fixtureId': fixture['fixtureId'],
    'fixtureSha256': fixtureSha256,
    'comparisonBoundary': fixture['comparisonBoundary'],
    'rows': rows,
    'counts': counts,
    'complete': false,
    'timeoutWitnessStatus': 'partial-missing-timeout-witness',
    'status': status,
    'productReportSchemaVersion': 1,
    'platform': targetPlatform,
    'comparisonHostPlatform': Platform.operatingSystem,
    'corpusVersion': fixture['corpusVersion'],
    'baselineCommit': fixture['baselineCommit'],
    'product': product,
    'librarySha256': librarySha256,
    'goldenSha256': goldenSha256,
    'productReportPath': productReportPath,
    'productReportSha256': productReportSha256,
    'captureCommit': captureCommit,
    'comparatorSha256': comparatorSha256,
    'batchReceiptSha256': _sha256File(File(batchReceiptPath)),
    'productCommit': productCommit,
    'recordedAt': recordedAt,
    'sourceHashes': sourceHashes,
  };
  output.parent.createSync(recursive: true);
  output.writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(report)}\n',
  );
  stdout.writeln(
    'a3-recorded reader ($targetPlatform): $status '
    '(${jsonEncode(counts)}) -> ${output.path}',
  );
  return hasFail ? 1 : 2;
}

void main(List<String> args) {
  final options = <String, String>{};
  for (final arg in args) {
    final split = arg.indexOf('=');
    if (!arg.startsWith('--') || split == -1 || split == arg.length - 1) {
      stderr.writeln('Invalid option: $arg');
      exitCode = 64;
      return;
    }
    final key = arg.substring(0, split);
    if (options.containsKey(key)) {
      stderr.writeln('Duplicate option: $key');
      exitCode = 64;
      return;
    }
    options[key] = arg.substring(split + 1);
  }
  String need(String key) {
    final value = options[key];
    if (value == null || value.isEmpty) {
      throw ArgumentError('Missing required option: $key');
    }
    return value;
  }

  try {
    final family = need('--family');
    final targetPlatform = need('--target-platform');
    if (!_admittedPlatforms.contains(targetPlatform)) {
      throw ArgumentError('Unsupported --target-platform: $targetPlatform');
    }
    final output = File(need('--out'));
    if (output.existsSync()) {
      throw StateError('Refusing to overwrite evidence: ${output.path}');
    }
    exitCode = switch (family) {
      'html' => _compareHtml(
        targetPlatform: targetPlatform,
        libraryPath: need('--library'),
        goldenPath: need('--golden'),
        fixturePath: need('--fixture'),
        productReportPath: need('--product-report'),
        batchReceiptPath: need('--batch-receipt'),
        frozenSource: need('--frozen-source'),
        javaHome: need('--java-home'),
        androidSdk: need('--android-sdk'),
        output: output,
      ),
      'reader' => _compareReader(
        targetPlatform: targetPlatform,
        libraryPath: need('--library'),
        goldenPath: need('--golden'),
        fixturePath: need('--fixture'),
        productReportPath: need('--product-report'),
        batchReceiptPath: need('--batch-receipt'),
        frozenSource: need('--frozen-source'),
        javaHome: need('--java-home'),
        androidSdk: need('--android-sdk'),
        productSourceRoot: options['--product-source-root'],
        output: output,
      ),
      _ => throw ArgumentError('Unsupported --family: $family'),
    };
  } catch (error) {
    stderr.writeln('A3 recorded comparison refused: $error');
    exitCode = 2;
  }
}
