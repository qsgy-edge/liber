import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:build_tool/src/windows_cargo_diagnostics.dart';
import 'package:build_tool/src/windows_resource_snapshot.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

const _child = r'''
import 'dart:io';

Future<void> main(List<String> args) async {
  if (args.single == 'success') {
    final block = List.filled(70 * 1024, 120);
    for (var i = 0; i < 3; i++) {
      stdout.add(block);
      stderr.add(block);
      await Future.wait([stdout.flush(), stderr.flush()]);
    }
    return;
  }
  await Future<void>.delayed(const Duration(milliseconds: 100));
  stdout.add([0xff, 0xd6, 0xd0, 0x0d, 0x0a]);
  stdout.write('file.c(1): fatal error C1189: fixture\r\n');
  await stdout.flush();
  await Future<void>.delayed(const Duration(milliseconds: 100));
  stderr.write('   Running `set SECRET=abc&& cargo ...`\r\n');
  stderr.write("  process didn't exit successfully: `set SECRET=abc&& x` (exit code: 1)\n");
  for (var i = 0; i < 50; i++) {
    stderr.writeln('progress $i');
  }
  stderr.write('env SECRET=abc TOKEN=xyz command\n');
  stderr.write('[rquickjs-sys 0.12.1] CFLAGS_x86_64-pc-windows-msvc = Some(target-specific-fixture)\n');
  stderr.writeln(List.filled(700, 'x').join());
  stderr.write('ToolExecError: compiler exited without a final newline');
  await stderr.flush();
  exit(23);
}
''';

class _Collector implements WindowsResourceCollector {
  _Collector({this.fail = false});

  final bool fail;
  final detailsRequested = <bool>[];

  @override
  WindowsResourceSnapshot collect({bool includeProcesses = false}) {
    detailsRequested.add(includeProcesses);
    if (fail) throw StateError('fixture collection error');
    return WindowsResourceSnapshot(
      capturedAtUtc: DateTime.now().toUtc(),
      physicalAvailableBytes: 8192,
      commitAvailableBytes: 4096,
      processCount: 5,
      processes:
          includeProcesses ? [const WindowsBuildProcess('cl.exe', 7, 8)] : null,
    );
  }
}

final class _DeniedStdoutLog extends IOOverrides {
  _DeniedStdoutLog(this.directory);

  final String directory;

  @override
  File createFile(String filePath) => super.createFile(
      path.basename(filePath) == 'cargo-stdout.log' ? directory : filePath);
}

void main() {
  late Directory scratch;
  late String script;
  late Directory diagnostics;
  late _Collector collector;
  late WindowsCargoDiagnosticsRunner runner;

  setUp(() {
    scratch = Directory.systemTemp.createTempSync('cargokit-diagnostics-');
    script = path.join(scratch.path, 'child.dart');
    File(script).writeAsStringSync(_child);
    diagnostics = Directory(path.join(scratch.path, 'diagnostics'));
    collector = _Collector();
    runner = WindowsCargoDiagnosticsRunner(
      resourceCollector: collector,
      sampleInterval: const Duration(milliseconds: 10),
    );
  });
  tearDown(() => scratch.deleteSync(recursive: true));

  Future<void> run(String mode) => runner.run(
        executable: Platform.resolvedExecutable,
        arguments: [script, mode],
        workingDirectory: scratch.path,
        environment: {'SECRET': 'abc'},
        target: 'x86_64-pc-windows-msvc',
        configuration: 'debug',
        targetTempDir: scratch.path,
      );

  Future<WindowsCargoBuildFailureException> failure() async {
    try {
      await run('failure');
    } on WindowsCargoBuildFailureException catch (error) {
      return error;
    }
    throw StateError('fixture must fail');
  }

  test('drains both large streams quietly and removes only its own directory',
      () async {
    final previous = Directory(path.join(diagnostics.path, 'prior-failure'))
      ..createSync(recursive: true);
    final printed = <String>[];
    await runZoned(() => run('success'),
        zoneSpecification: ZoneSpecification(
          print: (_, __, ___, line) => printed.add(line),
        ));
    expect(printed, isEmpty);
    expect(diagnostics.listSync().map((entry) => entry.path), [previous.path]);
  });

  test(
      'preserves failed bytes, snapshots, exit code and a visible safe excerpt',
      () async {
    final error = await failure();
    expect(error.exitCode, 23);
    expect(File(error.stdoutLogPath).readAsBytesSync(), [
      0xff,
      0xd6,
      0xd0,
      0x0d,
      0x0a,
      ...utf8.encode('file.c(1): fatal error C1189: fixture\r\n'),
    ]);
    final stderr = [
      '   Running `set SECRET=abc&& cargo ...`\r\n',
      "  process didn't exit successfully: `set SECRET=abc&& x` (exit code: 1)\n",
      for (var i = 0; i < 50; i++) 'progress $i\n',
      'env SECRET=abc TOKEN=xyz command\n',
      '[rquickjs-sys 0.12.1] CFLAGS_x86_64-pc-windows-msvc = Some(target-specific-fixture)\n',
      '${'x' * 700}\n',
      'ToolExecError: compiler exited without a final newline',
    ].join();
    expect(File(error.stderrLogPath).readAsBytesSync(), utf8.encode(stderr));
    final jsonText = File(error.summaryPath).readAsStringSync();
    expect(jsonText, isNot(contains('SECRET=abc')));
    final summary = jsonDecode(jsonText) as Map<String, dynamic>;
    expect(summary['schemaVersion'], 1);
    expect(summary['exitCode'], 23);
    expect(summary['arguments'], [script, 'failure']);
    expect(summary['target'], 'x86_64-pc-windows-msvc');
    expect(summary['configuration'], 'debug');
    expect(summary['startedAtUtc'], endsWith('Z'));
    expect(summary['elapsedMilliseconds'], greaterThanOrEqualTo(0));
    expect(summary['logs']['stdout']['path'], error.stdoutLogPath);
    expect(summary['logs']['stderr']['bytes'], utf8.encode(stderr).length);
    expect(summary['firstFailure']['stream'], 'stdout');
    expect(summary['firstFailure']['line'], contains('fatal error C1189'));
    expect(summary['firstFailure']['observedAtUtc'], endsWith('Z'));
    expect(summary['firstFailure']['elapsedMilliseconds'],
        greaterThanOrEqualTo(0));
    expect(summary['snapshots']['start']['processes'], isNull);
    expect(summary['snapshots']['firstFailure']['processes'][0]['pid'], 7);
    expect(summary['snapshots']['cargoExit']['processes'][0]['parentPid'], 8);
    expect(summary['recentSamples'], hasLength(10));
    expect(error.recentSamples, hasLength(10));
    expect(collector.detailsRequested.where((value) => value), hasLength(2));
    expect(error.startSnapshot.processCount, 5);
    expect(error.firstFailureSnapshot?.physicalAvailableBytes, 8192);
    expect(error.firstFailureTriggerLine, contains('fatal error C1189'));
    expect(error.exitSnapshot.commitAvailableBytes, 4096);
    expect(error.excerptLines.length, lessThanOrEqualTo(40));
    expect(error.excerptLines.map((line) => line.text.length),
        everyElement(lessThanOrEqualTo(500)));
    expect(error.excerptLines.any((line) => line.text.endsWith('...')), isTrue);
    final errorMatcher = RegExp(
        r'(:\s*(?:warning|(?:fatal )?error).*?:)|Error detected in pubspec\.yaml:|No file or variants found for asset:');
    final text = error.toString();
    expect(text, isNot(contains('\u2026')));
    expect(text, isNot(contains('\uFFFD')));
    expect(
        text, contains('error cargokit[stdout]: file.c(1): fatal error C1189'));
    expect(
        text,
        contains(
            'error cargokit[stderr]: ToolExecError: compiler exited without a final newline'));
    expect(text, contains(error.stdoutLogPath));
    expect(text, contains(error.stderrLogPath));
    expect(text, contains(error.summaryPath));
    expect(text, contains('processCount=5'));
    expect(text, isNot(contains('SECRET=abc')));
    expect(text, isNot(contains('target-specific-fixture')));
    for (final line in const LineSplitter().convert(text)) {
      expect(errorMatcher.hasMatch('SEVERE: $line'), isTrue, reason: line);
    }
  });

  test('two failures remain independently retrievable after a later success',
      () async {
    final first = await failure();
    final second = await failure();
    expect(first.diagnosticsDir, isNot(second.diagnosticsDir));
    await run('success');
    expect(diagnostics.listSync().map((entry) => entry.path),
        unorderedEquals([first.diagnosticsDir, second.diagnosticsDir]));
    expect(File(first.summaryPath).existsSync(), isTrue);
    expect(File(second.summaryPath).existsSync(), isTrue);
  });

  test('a blocked diagnostics directory preserves both Cargo outcomes',
      () async {
    final obstruction = File(diagnostics.path)..writeAsStringSync('keep');
    final error = await failure();
    expect(error.exitCode, 23);
    expect(
        error.captureErrors.join(), contains('creating diagnostics directory'));
    expect(error.firstFailureTriggerLine, contains('fatal error C1189'));
    await run('success');
    expect(obstruction.readAsStringSync(), 'keep');
  });

  test('a log-open failure drains both pipes and preserves Cargo exit',
      () async {
    final error = await IOOverrides.runWithIOOverrides(
        failure, _DeniedStdoutLog(scratch.path));
    expect(error.exitCode, 23);
    expect(error.captureErrors.where((entry) => entry.contains('opening')),
        hasLength(1));
    expect(error.captureErrors.join(), isNot(contains('flushing')));
    expect(error.captureErrors.join(), isNot(contains('closing')));
    expect(error.firstFailureTriggerLine, contains('fatal error C1189'));
    expect(File(error.stderrLogPath).readAsStringSync(),
        contains('ToolExecError'));
  });

  test('collector errors leave Cargo exit and report unavailable metrics',
      () async {
    runner = WindowsCargoDiagnosticsRunner(
        resourceCollector: _Collector(fail: true));
    final error = await failure();
    expect(error.exitCode, 23);
    for (final snapshot in [
      error.startSnapshot,
      error.firstFailureSnapshot!,
      error.exitSnapshot
    ]) {
      expect(snapshot.error, contains('fixture collection error'));
      expect(snapshot.physicalAvailableBytes, isNull);
      expect(snapshot.commitAvailableBytes, isNull);
      expect(snapshot.processCount, isNull);
    }
    expect(error.toString(), contains('processCount=unavailable'));
  });
}
