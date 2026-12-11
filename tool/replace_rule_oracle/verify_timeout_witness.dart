/// Offline admission of the selected Reader #17 supplemental evidence bundle.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as path;
import 'package:pointycastle/digests/sha256.dart';

const _reader = 'tool/replace_rule_oracle';
const _batchSha =
    '994097be24c8cd808d024975b5a50906c4b8ef8705ff044cce442467ac2fe7d2';
const _referenceSha =
    '483f5e41cab23a5a0fac959ae128cfe5256b0f6076b0198b2fc28d77f1a55eb4';
const _corpusSha =
    '6d73f51c2a03a93b728075a2d2acb4b8a4c8e31f454961b6a4eb7c3e318a1548';
const _witnessSha =
    'b64b42d366be001097e2a1860e7d297425121ed8fdec0442ddb0b7c5c92141d0';
const _targetSha =
    '593cc00c7d588e78cc32775d85aeb4d05957c6fd56f4ba942096753e8a5283b5';
const _fingerprint =
    'Redmi/socrates/socrates:16/BP2A.250605.031.A3/'
    'OS3.0.304.0.WMKCNXM:user/release-keys';
const _baseline = 'a7d37f1707a70a459ad708f4fe79341d1e42d716';
const _productCommit = '115f55e84be96660cc79b375d15c6bb10f7d1898';
const _failure =
    'java.lang.IllegalStateException: reader attempted an activity launch';
const _role = 'timeout-policy-witness';
const _target = 'com.legado.app.debug';
const _harness = 'io.liber.oracle.replace_timeout';
const _scratch = 'cache/liber-replace-timeout';
const _prefs = 'liber_replace_timeout_';
const _rawContent = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab';
const _observation = 'raw-capture/observation.json';
const _before = 'raw-capture/private-before.json';
const _after = 'raw-capture/private-after.json';
const _afterRecovery = 'controller-recovery/private-after-recovery.json';
const _tar = 'controller-recovery/owned-scratch-before-removal.tar';
const _recovery = 'controller-recovery/result.json';
const _stdout = 'raw-capture/instrumentation.stdout';
const _counts = {'pass': 13, 'fail': 0, 'notCompared': 1, 'not-run': 1};
const _firebase = {
  'provider': 'com.google.firebase.provider.FirebaseInitProvider',
  'intercepted': 1,
  'handled': true,
  'beforeBinding': true,
};
const _destinations = {
  'windows': (
    library: '4a22f0c4d4e0e3d5b683f593e25ea2ead3dec04c06bd88b5a92500dc66931a80',
    comparison:
        '5fe94a8e5e7738da5ce075f5bda105838e21138490e830362335c35357a24ee7',
  ),
  'linux': (
    library: '237efd9d30271945e4c44a7812d3757193018f30d196f837d276158b024f99d0',
    comparison:
        '650837b9bd457c19e36cb8246e3549a39aa7ba5b25fc2607dfceb5bd3caa231a',
  ),
  'android': (
    library: '49c2aa842193255acae3778ff84204fd8daaadeb58d2088f712c2b4734b0ae57',
    comparison:
        '31868458f4f8f89244a77acb2f7f019dc141fad043cf8e5542e5bf8915e97410',
  ),
};

void main(List<String> args) {
  try {
    const names = {'--a3-batch', '--witness', '--destinations', '--out'};
    final options = <String, String>{};
    for (var i = 0; i + 1 < args.length; i += 2) {
      if (!names.contains(args[i]) || options.containsKey(args[i])) break;
      options[args[i]] = args[i + 1];
    }
    _require(
      args.length == 8 &&
          options.length == 4 &&
          options.values.every((v) => v.isNotEmpty && !v.startsWith('--')),
      'usage: --a3-batch <dir> --witness <dir> --destinations <manifest> --out <new report.json>',
    );
    final fixtureBytes = _read('$_reader/fixtures-selected.json');
    _require(
      _sha(utf8.encode(utf8.decode(fixtureBytes).replaceAll('\r\n', '\n'))) ==
          _corpusSha,
      'Reader corpus LF hash differs',
    );
    final fixture = _decode(fixtureBytes);
    final ids = (fixture['cases'] as List)
        .map((row) => row['id'] as String)
        .toList();
    final boundary = fixture['comparisonBoundary'];
    final comparator = _verifyA3(options['--a3-batch']!, ids, boundary);
    final witness = _verifyWitness(options['--witness']!, boundary);
    final destinations = _verifyDestinations(
      options['--destinations']!,
      ids,
      boundary,
      comparator,
    );
    final report = {
      'schema': 'liber-replace-timeout-attestation.v1',
      'verdict': 'timeout-witness-and-three-platform-policy-verified',
      'complete': false,
      'timeout': 'notCompared',
      'refusal': 'notCompared',
      'frozenFinalReturn': 'unproved',
      'frozenSuccessfulRestart': 'unproved',
      'a3BatchReceiptSha256': _batchSha,
      'a3ReaderReportSha256': _referenceSha,
      'corpusSha256Lf': _corpusSha,
      'witness': witness,
      'destinations': destinations,
    };
    _publish(
      options['--out']!,
      '${const JsonEncoder.withIndent('  ').convert(report)}\n',
    );
  } on Exception catch (error) {
    stderr.writeln('Reader timeout evidence rejected: $error');
    exitCode = 1;
  } on TypeError {
    stderr.writeln(
      'Reader timeout evidence rejected: malformed evidence schema',
    );
    exitCode = 1;
  }
}

// dart:io does not offer an exclusive writable handle. Publish a finished
// sibling file with a platform operation that cannot replace an existing path.
void _publish(String output, String text) {
  final out = File(output).absolute;
  _require(
    Platform.isWindows || Platform.isLinux,
    'report publication requires a Windows or Linux host',
  );
  final staging = out.parent.createTempSync('.liber-timeout-');
  try {
    final report = File(path.join(staging.path, 'report.json'));
    report.writeAsStringSync(text, flush: true);
    final ProcessResult result;
    if (Platform.isWindows) {
      String literal(String value) =>
          "[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('${base64Encode(utf8.encode(value))}'))";
      // The two-argument .NET Move refuses an existing destination. The source
      // is in a sibling directory, so publication stays on the same volume.
      final script =
          '\$ErrorActionPreference="Stop"; '
          '[IO.File]::Move((${literal(report.path)}), (${literal(out.path)}))';
      final encoded = base64Encode([
        for (final unit in script.codeUnits) ...[unit & 255, unit >> 8],
      ]);
      result = Process.runSync('powershell.exe', [
        '-NoProfile',
        '-NonInteractive',
        '-EncodedCommand',
        encoded,
      ]);
    } else {
      result = Process.runSync('ln', ['-T', '--', report.path, out.path]);
    }
    _require(
      result.exitCode == 0,
      'cannot publish report without replacing an existing path: ${out.path}',
    );
  } finally {
    staging.deleteSync(recursive: true);
  }
}

void _require(bool ok, String label) {
  if (!ok) throw FormatException(label);
}

Uint8List _read(String name) {
  _require(
    FileSystemEntity.typeSync(name, followLinks: false) ==
        FileSystemEntityType.file,
    'missing or non-regular evidence file: $name',
  );
  return File(name).readAsBytesSync();
}

Map<String, dynamic> _decode(List<int> bytes) =>
    jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;

String _sha(List<int> bytes) => SHA256Digest()
    .process(bytes is Uint8List ? bytes : Uint8List.fromList(bytes))
    .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
    .join();

bool _isSha(Object? value) =>
    value is String && RegExp(r'^[0-9a-f]{64}$').hasMatch(value);

bool _same(Object? a, Object? b) {
  if (a is Map && b is Map) {
    return a.length == b.length &&
        a.keys.every((key) => b.containsKey(key) && _same(a[key], b[key]));
  }
  if (a is List && b is List) {
    return a.length == b.length &&
        Iterable<int>.generate(a.length).every((i) => _same(a[i], b[i]));
  }
  if (a is num && b is num && (a is int) != (b is int)) return false;
  return a == b;
}

void _fields(Map actual, Map expected, String label) {
  for (final key in expected.keys) {
    _require(
      actual.containsKey(key) && _same(actual[key], expected[key]),
      '$label: $key differs',
    );
  }
}

bool _safePath(String name) =>
    !name.contains(RegExp(r'[:\\\x00-\x1f]')) &&
    name
        .split('/')
        .every((part) => part.isNotEmpty && part != '.' && part != '..');

String _verifyA3(String root, List<String> ids, Object? boundary) {
  final batchBytes = _read(path.join(root, 'batch-receipt.json'));
  _require(_sha(batchBytes) == _batchSha, 'A3 batch receipt hash differs');
  final batch = _decode(batchBytes);
  final preflight = batch['preflight'] as Map;
  final sources = preflight['sources'] as Map;
  for (final name in ['tool/html_adapter_gate.dart', '$_reader/compare.dart']) {
    final bytes = _read(name);
    final lfSha = _sha(
      utf8.encode(utf8.decode(bytes).replaceAll('\r\n', '\n')),
    );
    _require(
      lfSha == sources[name]['sha256Lf'] &&
          (!Platform.isWindows || _sha(bytes) == sources[name]['sha256']),
      'sealed source bytes differ: $name',
    );
  }
  final capture = batch['captures']['reader-replace'] as Map;
  _fields(capture, {
    'reportSha256': _referenceSha,
    'cleanup': 'verified',
  }, 'A3 Reader capture');
  _require(
    preflight['targetApkSha256'] == _targetSha &&
        preflight['corpora']['reader-replace']['sha256Lf'] == _corpusSha,
    'A3 reference binding differs',
  );
  final referenceBytes = _read(
    path.join(root, 'reader-replace', 'report.json'),
  );
  _require(
    _sha(referenceBytes) == _referenceSha,
    'A3 Reader report hash differs',
  );
  final reference = _decode(referenceBytes);
  final selected = ids.where((id) => id != 'timeout').toList();
  _fields(reference, {
    'fixtureId': 'REPLACE-17',
    'corpusVersion': 2,
    'baselineCommit': _baseline,
    'fixtureSha256': _corpusSha,
    'boundary': boundary,
    'fingerprint': _fingerprint,
    'partition': {'role': 'reader-non-timeout', 'caseIds': selected},
  }, 'A3 Reader report');
  _fields(reference['identity'] as Map, {
    'targetPackage': _target,
    'targetApkSha256': _targetSha,
  }, 'A3 target');
  final rows = (reference['rows'] as List).cast<Map>();
  _require(
    selected.length == 14 &&
        selected.contains('refusal') &&
        _same(rows.map((row) => row['id']).toList(), selected) &&
        rows.every((row) => row['status'] == 'observed'),
    'A3 Reader success partition differs',
  );
  return sources['$_reader/compare.dart']['sha256'] as String;
}

Map<String, Object?> _verifyWitness(String root, Object? boundary) {
  final manifestBytes = _read(path.join(root, 'witness-manifest.json'));
  final manifest = _decode(manifestBytes);
  _fields(manifest, {
    'schema': 'liber-replace-timeout-witness-bundle.v1',
    'role': _role,
    'device_serial': '3d7ec5ed',
    'device_fingerprint': _fingerprint,
    'target_package': _target,
    'target_apk_sha256': _targetSha,
    'harness_package': _harness,
    'corpus_sha256_lf': _corpusSha,
    'instrumentation_code': 1,
  }, 'witness manifest');
  final pins = manifest['files'] as Map<String, dynamic>;
  const files = {
    _observation,
    _stdout,
    'raw-capture/instrumentation.stderr',
    _before,
    _after,
    _tar,
    _afterRecovery,
    _recovery,
  };
  _require(
    pins.keys.toSet().containsAll(files) && files.containsAll(pins.keys),
    'witness file inventory differs',
  );
  final artifacts = <String, Uint8List>{};
  for (final name in files) {
    final bytes = _read(path.join(root, name));
    _require(_sha(bytes) == pins[name], 'witness artifact hash differs: $name');
    artifacts[name] = bytes;
  }
  final harnessSha = manifest['harness_apk_sha256'];
  final dexSha = manifest['harness_dex_sha256'];
  final nonce = manifest['run_nonce'];
  final owner = manifest['process_owner'] as Map;
  final pid = owner['pid'];
  final ticks = owner['start_ticks'];
  _require(
    _isSha(harnessSha) &&
        _isSha(dexSha) &&
        nonce is String &&
        RegExp(r'^[0-9a-f]{32}$').hasMatch(nonce) &&
        pid is int &&
        pid > 0 &&
        ticks is int &&
        ticks > 0,
    'invalid witness owner or harness identity',
  );
  final packages = {
    'targetPackage': _target,
    'targetApkSha256': _targetSha,
    'harnessPackage': _harness,
    'harnessApkSha256': harnessSha,
  };
  final process = {
    ...packages,
    'runNonce': nonce,
    'pid': pid,
    'processStartTicks': '$ticks',
  };
  _verifyStream(
    artifacts[_stdout]!,
    artifacts[_observation]!,
    pid,
    ticks,
    nonce,
    harnessSha as String,
  );
  final observation = _decode(artifacts[_observation]!);
  _fields(observation, {
    'fixtureId': 'REPLACE-17',
    'corpusVersion': 2,
    'baselineCommit': _baseline,
    'fixtureSha256': _corpusSha,
    'boundary': boundary,
    'fingerprint': _fingerprint,
    'firebaseStartupContainment': _firebase,
    'processOwner': process,
    'partition': {
      'role': _role,
      'caseIds': ['timeout'],
    },
    'failure': _failure,
  }, 'witness observation');
  const corpus = {
    'fixtureId': 'REPLACE-17',
    'corpusVersion': 2,
    'corpusSha256Lf': _corpusSha,
  };
  _fields(observation['identity'] as Map, {
    ...packages,
    ...corpus,
    'corpusAssetSha256': _corpusSha,
    'runNonce': nonce,
  }, 'witness identity');
  _fields(observation['provenance'] as Map, {
    ...corpus,
    'role': _role,
    'baselineCommit': _baseline,
    'corpusAssetSha256': _corpusSha,
    'compiledDexSha256': dexSha,
  }, 'witness provenance');
  _fields(observation['isolation'] as Map, {
    'verified': true,
    'scratchRoot': '/data/user/0/$_target/$_scratch',
    'preferencesPrefix': _prefs,
    'application': 'io.liber.oracle.nested.GuardedReaderApplication',
  }, 'witness isolation');
  _fields(observation['settingsBefore'] as Map, {
    'backupPath': null,
  }, 'witness backup isolation');
  final rows = observation['rows'] as List;
  _require(rows.length == 1, 'witness must have exactly one row');
  final row = rows.single as Map;
  _fields(row, {
    'id': 'timeout',
    'status': 'error',
    'error': _failure,
  }, 'witness timeout row');
  _require(
    ![
      'content',
      'terminal',
      'disabledRules',
      'textList',
      'effectiveRules',
    ].any(row.containsKey),
    'witness claims an unobserved reader return or terminal',
  );
  _fields(observation['cleanup'] as Map, {
    'databaseClosed': false,
    'terminalProved': false,
    'activityLaunchAttempts': 1,
    'scratchRemoved': false,
    'scratchRetained': true,
  }, 'witness cleanup');
  final crashSha = _verifyRecovery(root, artifacts, {
    ...packages,
    ...corpus,
  }, process);
  _require(
    _sha(manifestBytes) == _witnessSha,
    'witness manifest hash differs from the approved capture',
  );
  return {
    'manifestSha256': _witnessSha,
    'observationSha256': pins[_observation],
    'crashLogSha256': crashSha,
    'deviceSerial': '3d7ec5ed',
    'deviceFingerprint': _fingerprint,
    'targetApkSha256': _targetSha,
    'harnessApkSha256': harnessSha,
    'privateInventorySha256': pins[_before],
    'activityLaunchAttempts': 1,
  };
}

void _verifyStream(
  Uint8List bytes,
  Uint8List observation,
  int pid,
  int ticks,
  String nonce,
  String harnessSha,
) {
  final text = utf8.decode(bytes).replaceAll('\r\n', '\n');
  final ownerBlock = [
    'INSTRUMENTATION_STATUS: timeoutWitnessHarnessApk=$harnessSha',
    'INSTRUMENTATION_STATUS: timeoutWitnessPid=$pid',
    'INSTRUMENTATION_STATUS: timeoutWitnessRunNonce=$nonce',
    'INSTRUMENTATION_STATUS: timeoutWitnessStartTicks=$ticks',
    'INSTRUMENTATION_STATUS: timeoutWitnessTargetApk=$_targetSha',
    'INSTRUMENTATION_STATUS: timeoutWitnessTargetPackage=$_target',
    'INSTRUMENTATION_STATUS_CODE: 2',
  ].join('\n');
  final pattern = RegExp(
    '^${RegExp.escape(ownerBlock)}\n'
    r'INSTRUMENTATION_RESULT: stream=READER_ORACLE_BASE64=([A-Za-z0-9+/=]+)\n\nINSTRUMENTATION_CODE: 1\n$',
  );
  final match = pattern.firstMatch(text);
  _require(
    match != null && match.end == text.length,
    'witness owner block or instrumentation terminal differs',
  );
  _require(
    _same(base64Decode(match![1]!), observation),
    'witness stream observation bytes differ',
  );
}

Map<String, String> _inventory(Uint8List bytes) {
  return _decode(bytes).map((name, record) {
    _require(
      _safePath(name) &&
          record is Map &&
          record['type'] == 'file' &&
          _isSha(record['sha256']) &&
          record.length == 2,
      'invalid private inventory entry: $name',
    );
    return MapEntry(name, record['sha256'] as String);
  });
}

String _verifyRecovery(
  String root,
  Map<String, Uint8List> artifacts,
  Map identity,
  Map process,
) {
  final recovery = _decode(artifacts[_recovery]!);
  _fields(recovery, {
    'schema': 'liber-replace-timeout-recovery.v1',
    'original_attempt_status': 'failed-controlled-timeout-witness',
    'golden_promoted': false,
    'original_attempt_unmodified': true,
    'retried': false,
    'restart_allowed': false,
    'owned_scratch_tar': _tar,
    'owned_scratch_tar_sha256': _sha(artifacts[_tar]!),
    'harness_uninstalled': true,
    'private_inventory_identical_after_recovery': true,
    'target_apk_sha256_unchanged': _targetSha,
  }, 'witness recovery');
  final before = _inventory(artifacts[_before]!);
  final after = _inventory(artifacts[_after]!);
  _require(
    _same(artifacts[_before], artifacts[_afterRecovery]) &&
        before.length == recovery['baseline_private_files_count'] &&
        before.isNotEmpty,
    'private baseline and recovery inventories differ',
  );
  _require(
    before.entries.every(
      (e) =>
          after[e.key] == e.value &&
          !e.key.startsWith('$_scratch/') &&
          !e.key.startsWith('shared_prefs/$_prefs'),
    ),
    'private baseline changed or already contained owned residue',
  );
  final archive = _tarFiles(artifacts[_tar]!);
  final scratchOwner = _decode(archive['$_scratch/owner.json']!);
  _fields(scratchOwner, identity, 'archived scratch owner');
  _require(
    _same(_decode(archive['$_scratch/timeout-owner.json']!), process),
    'archived process owner differs',
  );
  final preferences = (scratchOwner['preferences'] as List).cast<String>();
  _require(
    preferences.isNotEmpty &&
        preferences.toSet().length == preferences.length &&
        preferences.every(
          RegExp(r'^liber_replace_timeout_[A-Za-z0-9_.:+-]+$').hasMatch,
        ),
    'invalid archived preference ownership',
  );
  final allowedPrefs = preferences
      .map((name) => 'shared_prefs/$name.xml')
      .toSet();
  final additions = after.keys.toSet().difference(before.keys.toSet());
  final removed = recovery['owned_paths_removed'] as List;
  _require(
    removed.length == additions.length &&
        removed.toSet().containsAll(additions),
    'removed paths differ from the private inventory delta',
  );
  final scratchFiles = additions
      .where((name) => name.startsWith('$_scratch/'))
      .toSet();
  _require(
    additions.difference(scratchFiles).every(allowedPrefs.contains),
    'unowned private addition',
  );
  _require(
    archive.length == scratchFiles.length &&
        archive.entries.every(
          (e) => scratchFiles.contains(e.key) && _sha(e.value) == after[e.key],
        ) &&
        archive.length == recovery['owned_paths_archived_count'],
    'owned tar contents differ from the private inventory',
  );
  final crashPaths = archive.keys
      .where(
        RegExp(
          '^$_scratch/external-cache/crash/crash-[0-9-]+\\.log\$',
        ).hasMatch,
      )
      .toList();
  _require(
    crashPaths.length == 1 && crashPaths.single == recovery['crash_log_member'],
    'crash log path missing or ambiguous',
  );
  final crash = archive[crashPaths.single]!;
  final hash = _sha(crash);
  _require(
    hash == recovery['crash_log_sha256'] &&
        crash.length == recovery['crash_log_bytes'] &&
        _same(
          crash,
          _read(path.join(root, 'controller-recovery', 'extracted-crash.log')),
        ),
    'crash log bytes differ',
  );
  final lines = const LineSplitter().convert(utf8.decode(crash));
  _require(
    lines.any(
          (line) =>
              line.startsWith('io.legado.app.exception.RegexTimeoutException:'),
        ) &&
        lines.contains('规则名称:slow') &&
        lines.contains('替换规则:(a+)+\$') &&
        lines.contains('替换内容:$_rawContent'),
    'crash log lacks the exact timeout rule and input',
  );
  return hash;
}

// Read raw entries rather than Archive, which can merge duplicate names. GNU
// long names are used by this capture; no other metadata or links are needed.
Map<String, Uint8List> _tarFiles(Uint8List bytes) {
  final files = <String, Uint8List>{};
  final seen = <String>{};
  final stream = InputMemoryStream(bytes);
  String? longName;
  while (stream.position + 512 <= bytes.length) {
    final start = stream.position;
    final header = Uint8List.sublistView(bytes, start, start + 512);
    if (header.every((byte) => byte == 0)) {
      _require(
        longName == null &&
            bytes.length - start >= 1024 &&
            Uint8List.sublistView(bytes, start).every((byte) => byte == 0),
        'invalid tar trailer',
      );
      return files;
    }
    final type = header[156];
    _require(
      type == 48 || type == 53 || type == 76,
      'unsupported tar entry (links are forbidden)',
    );
    var checksum = 0;
    for (var i = 0; i < header.length; i++) {
      checksum += i >= 148 && i < 156 ? 32 : header[i];
    }
    final entry = TarFile.read(stream, encoding: utf8);
    final next = start + 512 + ((entry.size + 511) ~/ 512) * 512;
    _require(
      entry.checksum == checksum &&
          next <= bytes.length &&
          stream.position == next,
      'invalid tar entry checksum or size',
    );
    final rawName = _tarName(header, 0, 100);
    if (type == 76) {
      final data = entry.contentBytes!;
      _require(
        longName == null &&
            rawName == '././@LongLink' &&
            data.length > 1 &&
            data.last == 0,
        'invalid GNU tar long name',
      );
      longName = utf8.decode(data.sublist(0, data.length - 1));
      continue;
    }
    final isUstar = _tarName(header, 257, 6) == 'ustar';
    final prefix = isUstar ? _tarName(header, 345, 155) : '';
    final headerPath = prefix.isEmpty ? rawName : '$prefix/$rawName';
    String directoryName(String name) => type == 53 && name.endsWith('/')
        ? name.substring(0, name.length - 1)
        : name;
    final name = directoryName(longName ?? headerPath);
    longName = null;
    _require(
      _safePath(directoryName(headerPath)) &&
          _safePath(name) &&
          (name == _scratch || name.startsWith('$_scratch/')) &&
          seen.add(name) &&
          _tarName(header, 157, 100).isEmpty,
      'unsafe, out-of-scratch, or duplicate tar path',
    );
    if (type == 48) {
      files[name] = entry.contentBytes!;
    } else {
      _require(entry.size == 0, 'tar directory contains data');
    }
  }
  throw const FormatException('missing tar end blocks');
}

String _tarName(Uint8List header, int start, int length) {
  final field = Uint8List.sublistView(header, start, start + length);
  final end = field.indexOf(0);
  return utf8.decode(end < 0 ? field : Uint8List.sublistView(field, 0, end));
}

Map<String, Object?> _verifyDestinations(
  String manifest,
  List<String> ids,
  Object? boundary,
  String comparator,
) {
  final spec = _decode(_read(manifest));
  _fields(spec, {
    'schema': 'liber-replace-timeout-destinations.v1',
  }, 'destination manifest');
  final result = <String, Object?>{};
  for (final item in (spec['destinations'] as List).cast<Map>()) {
    final platform = item['platform'] as String;
    final pins = _destinations[platform];
    _require(
      pins != null && !result.containsKey(platform),
      'unknown or duplicate destination: $platform',
    );
    _require(
      item['librarySha256'] == pins!.library,
      '$platform library pin differs',
    );
    final productBytes = _read(
      path.join(path.dirname(manifest), item['productPath'] as String),
    );
    final reportBytes = _read(
      path.join(path.dirname(manifest), item['comparePath'] as String),
    );
    final product = _decode(productBytes);
    final comparison = _decode(reportBytes);
    final identity = {
      'fixtureId': 'REPLACE-17',
      'corpusVersion': 2,
      'fixtureSha256': _corpusSha,
      'baselineCommit': _baseline,
      'comparisonBoundary': boundary,
      'productCommit': _productCommit,
      'platform': platform,
      'librarySha256': pins.library,
      'productReportSchemaVersion': 1,
    };
    _fields(product, {
      ...identity,
      'goldenSha256': null,
    }, '$platform raw recording');
    final rawRows = (product['product'] as List).cast<Map>();
    _require(
      ids.length == 15 &&
          _same(rawRows.map((row) => row['id']).toList(), ids) &&
          rawRows.every((row) => row['status'] == 'observed'),
      '$platform product cases differ',
    );
    final timeout = rawRows.singleWhere((row) => row['id'] == 'timeout');
    _fields(timeout, {
      'status': 'observed',
      'selection': {
        'title': [],
        'content': ['slow'],
      },
      'disabledRules': ['slow'],
      'content': '\u3000\u3000$_rawContent',
    }, '$platform observed timeout');
    _fields(comparison, {
      ...identity,
      'batchReceiptSha256': _batchSha,
      'goldenSha256': _referenceSha,
      'comparatorSha256': comparator,
      'productReportSha256': _sha(productBytes),
      'product': rawRows,
      'counts': _counts,
      'complete': false,
      'status': 'partial-missing-timeout-witness',
    }, '$platform A3 comparison');
    final rows = (comparison['rows'] as List).cast<Map>();
    _require(
      _same(rows.map((row) => row['id']).toList(), ids),
      '$platform comparison cases differ',
    );
    for (final row in rows) {
      final status = switch (row['id']) {
        'timeout' => 'not-run',
        'refusal' => 'notCompared',
        _ => 'pass',
      };
      _require(
        row['status'] == status,
        '$platform comparison disposition differs for ${row['id']}',
      );
      if (row['id'] == 'timeout') {
        _fields(row, {
          'frozenStatus': 'not-run',
          'productStatus': 'observed',
          'comparison': 'notCompared',
        }, '$platform compared timeout');
      } else if (row['id'] == 'refusal') {
        _require(
          row['policy'] is String &&
              (row['policy'] as String).contains('possessive-quantifier'),
          '$platform named refusal differs',
        );
      }
    }
    final reportSha = _sha(reportBytes);
    _require(
      reportSha == pins.comparison,
      '$platform approved comparison hash differs',
    );
    result[platform] = {
      'productReportSha256': comparison['productReportSha256'],
      'comparisonSha256': reportSha,
      'librarySha256': pins.library,
      'counts': _counts,
      'timeoutPolicy': 'disabled-slow-preserved-text',
    };
  }
  _require(
    result.keys.toSet().containsAll(_destinations.keys),
    'missing destination platform',
  );
  return result;
}
