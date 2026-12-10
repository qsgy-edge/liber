import 'dart:convert';
import 'dart:io';

import 'package:pointycastle/digests/sha256.dart';

String _sha256(File file) => SHA256Digest()
    .process(file.readAsBytesSync())
    .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
    .join();

/// Re-admits the signed APK and its raw batch receipts. A JSON status supplied by
/// the caller cannot substitute for the verifier or for the observed bytes.
Map<String, dynamic> verifyA3Capture({
  required String receiptPath,
  required String fixturePath,
  required String goldenPath,
  required String frozenSource,
  required String javaHome,
  required String androidSdk,
}) {
  final fixture = File(fixturePath);
  final golden = File(goldenPath);
  final fixtureSha = _sha256(fixture);
  final goldenSha = _sha256(golden);
  final result = Process.runSync(
    'python',
    [
      'tool/a3_consolidated_oracle/capture.py',
      '--verify-batch',
      File(receiptPath).absolute.path,
      '--fixture',
      fixture.absolute.path,
      '--golden',
      golden.absolute.path,
      '--frozen-source',
      Directory(frozenSource).absolute.path,
      '--java-home',
      Directory(javaHome).absolute.path,
      '--android-sdk',
      Directory(androidSdk).absolute.path,
    ],
    environment: {'PYTHONDONTWRITEBYTECODE': '1', 'PYTHONUTF8': '1'},
  );
  if (result.exitCode != 0) {
    throw StateError('A3 raw-batch verification failed: ${result.stderr}');
  }
  final decoded = jsonDecode(result.stdout as String);
  if (decoded is! Map<String, dynamic> ||
      decoded['status'] != 'admitted' ||
      decoded['fixtureSha256'] != fixtureSha ||
      decoded['goldenSha256'] != goldenSha ||
      _sha256(fixture) != fixtureSha ||
      _sha256(golden) != goldenSha) {
    throw StateError('A3 verifier input binding differs');
  }
  return decoded;
}
