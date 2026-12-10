import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:path/path.dart' as path;

import 'target.dart';
import 'util.dart';
import 'windows_resource_snapshot.dart';

bool isWindowsNativeCargoTarget(Target target, {bool? isWindowsHost}) =>
    (isWindowsHost ?? Platform.isWindows) && target.rust.contains('-windows-');

List<String> ensureCargoVeryVerbose(List<String> args) {
  final result = List.of(args);
  final cargo = args.indexOf('cargo');
  final start = cargo == -1 ? 0 : cargo + 1;
  final flags = args.skip(start).takeWhile((arg) => arg != '--');
  var verbosity = 0;
  for (final arg in flags) {
    if (arg == '--verbose') {
      verbosity++;
    } else if (RegExp(r'^-v+$').hasMatch(arg)) {
      verbosity += arg.length - 1;
    }
  }
  if (verbosity < 2) {
    final build = args.indexOf('build', start);
    if (build < 0) throw ArgumentError('Missing cargo build subcommand');
    result.insert(build + 1, '-vv');
  }
  return result;
}

typedef CargoExcerptLine = ({String stream, String text});
typedef CargoResourceSample = ({
  int elapsedMilliseconds,
  WindowsResourceSnapshot snapshot
});

class WindowsCargoBuildFailureException implements Exception {
  WindowsCargoBuildFailureException({
    required this.executable,
    required this.arguments,
    required this.exitCode,
    required this.target,
    required this.configuration,
    required this.diagnosticsDir,
    required this.stdoutLogPath,
    required this.stderrLogPath,
    required this.summaryPath,
    required this.startSnapshot,
    required this.firstFailureSnapshot,
    required this.firstFailureTriggerLine,
    required this.exitSnapshot,
    required this.recentSamples,
    required this.excerptLines,
    required this.captureErrors,
  });

  final String executable;
  final List<String> arguments;
  final int exitCode;
  final String target;
  final String configuration;
  final String diagnosticsDir;
  final String stdoutLogPath;
  final String stderrLogPath;
  final String summaryPath;
  final WindowsResourceSnapshot startSnapshot;
  final WindowsResourceSnapshot? firstFailureSnapshot;
  final String? firstFailureTriggerLine;
  final WindowsResourceSnapshot exitSnapshot;
  final List<CargoResourceSample> recentSamples;
  final List<CargoExcerptLine> excerptLines;
  final List<String> captureErrors;

  @override
  String toString() {
    final firstFailure = firstFailureSnapshot;
    final summaries = [
      'Cargo build failed (exit code $exitCode; $target $configuration).',
      'Cargo stdout: $stdoutLogPath',
      'Cargo stderr: $stderrLogPath',
      'Diagnostics summary: $summaryPath',
      'start: ${startSnapshot.toSummaryString()}',
      'first_failure_signal: ${firstFailure?.toSummaryString() ?? 'not observed'}',
      'cargo_exit: ${exitSnapshot.toSummaryString()}',
      for (final error in captureErrors) 'Diagnostics incomplete: $error',
    ];
    return [
      for (final summary in summaries)
        'error cargokit: ${_singleLine(summary)}',
      for (final line in excerptLines)
        'error cargokit[${line.stream}]: ${line.text}',
    ].join('\n');
  }
}

class WindowsCargoDiagnosticsRunner {
  WindowsCargoDiagnosticsRunner({
    WindowsResourceCollector? resourceCollector,
    this.sampleInterval = const Duration(seconds: 2),
  }) : _resourceCollector =
            resourceCollector ?? NativeWindowsResourceCollector();

  final WindowsResourceCollector _resourceCollector;
  final Duration sampleInterval;
  static int _sequence = 0;
  static const _sampleLimit = 10;

  Future<void> run({
    required String executable,
    required List<String> arguments,
    String? workingDirectory,
    Map<String, String>? environment,
    required String target,
    required String configuration,
    required String targetTempDir,
  }) async {
    final resolved = resolveCommandExecutable(executable);
    final startedAtUtc = DateTime.now().toUtc();
    final stamp = startedAtUtc.toIso8601String().replaceAll(':', '');
    final directory = Directory(path.absolute(path.join(
        targetTempDir, 'diagnostics', '$stamp-pid$pid-${++_sequence}')));
    final stdoutLog = File(path.join(directory.path, 'cargo-stdout.log'));
    final stderrLog = File(path.join(directory.path, 'cargo-stderr.log'));
    final summary = File(path.join(directory.path, 'summary.json'));
    final captureErrors = <String>[];
    var directoryReady = false;
    try {
      directory.createSync(recursive: true);
      directoryReady = true;
    } on FileSystemException catch (error) {
      captureErrors.add('creating diagnostics directory: $error');
    }
    final clock = Stopwatch()..start();
    final start = _snapshot();
    final recentSamples = Queue<CargoResourceSample>();
    ({
      String stream,
      String line,
      DateTime observedAtUtc,
      int elapsedMilliseconds,
      WindowsResourceSnapshot snapshot
    })? firstFailure;
    WindowsResourceSnapshot? exitSnapshot;
    DateTime? endedAtUtc;
    var elapsedMilliseconds = 0;
    Timer? timer;
    late int code;

    void onLine(String stream, String line, bool failure, bool omitted) {
      if (!failure || omitted || firstFailure != null) return;
      firstFailure = (
        stream: stream,
        line: line,
        observedAtUtc: DateTime.now().toUtc(),
        elapsedMilliseconds: clock.elapsedMilliseconds,
        snapshot: _snapshot(includeProcesses: true),
      );
    }

    try {
      final process = await Process.start(
        resolved,
        arguments,
        workingDirectory: workingDirectory,
        environment: environment,
        includeParentEnvironment: true,
        runInShell: false,
      );
      timer = Timer.periodic(sampleInterval, (_) {
        if (recentSamples.length == _sampleLimit) recentSamples.removeFirst();
        recentSamples.add((
          elapsedMilliseconds: clock.elapsedMilliseconds,
          snapshot: _snapshot()
        ));
      });
      await Future.wait<void>([
        _capture(
            process.stdout,
            directoryReady ? stdoutLog : null,
            _CargoLines((line, failure, omitted) =>
                onLine('stdout', line, failure, omitted)),
            captureErrors),
        _capture(
            process.stderr,
            directoryReady ? stderrLog : null,
            _CargoLines((line, failure, omitted) =>
                onLine('stderr', line, failure, omitted)),
            captureErrors),
        process.exitCode.then((value) {
          code = value;
          endedAtUtc = DateTime.now().toUtc();
          elapsedMilliseconds = clock.elapsedMilliseconds;
          timer?.cancel();
          if (value != 0) exitSnapshot = _snapshot(includeProcesses: true);
        }),
      ]);
    } finally {
      timer?.cancel();
      clock.stop();
    }

    if (code == 0) {
      if (directoryReady) {
        try {
          await directory.delete(recursive: true);
        } on FileSystemException {
          // A sharing violation during log cleanup must not fail the build.
        }
      }
      return;
    }

    final samples = List<CargoResourceSample>.unmodifiable(recentSamples);
    final signal = firstFailure;
    final exit = exitSnapshot!;
    final excerpts = directoryReady
        ? [
            ...await _excerpt(stdoutLog, 'stdout', captureErrors),
            ...await _excerpt(stderrLog, 'stderr', captureErrors),
          ]
        : [if (signal != null) (stream: signal.stream, text: signal.line)];
    if (directoryReady &&
        signal != null &&
        !excerpts.contains((stream: signal.stream, text: signal.line))) {
      // The first signal may have arrived on a pipe whose file was unavailable.
      if (excerpts.length == 40) excerpts.removeLast();
      excerpts.insert(0, (stream: signal.stream, text: signal.line));
    }
    if (directoryReady) {
      final receipt = <String, Object?>{
        'schemaVersion': 1,
        'startedAtUtc': startedAtUtc.toIso8601String(),
        'endedAtUtc': endedAtUtc!.toIso8601String(),
        'elapsedMilliseconds': elapsedMilliseconds,
        'executable': executable,
        'arguments': arguments,
        'target': target,
        'configuration': configuration,
        'exitCode': code,
        'logs': {
          'stdout': await _logInfo(stdoutLog, captureErrors),
          'stderr': await _logInfo(stderrLog, captureErrors),
        },
        'firstFailure': signal == null
            ? null
            : {
                'stream': signal.stream,
                'line': signal.line,
                'observedAtUtc': signal.observedAtUtc.toIso8601String(),
                'elapsedMilliseconds': signal.elapsedMilliseconds,
              },
        'snapshots': {
          'start': start.toJson(),
          'firstFailure': signal?.snapshot.toJson(),
          'cargoExit': exit.toJson(),
        },
        'recentSamples': [
          for (final sample in samples)
            {
              'elapsedMilliseconds': sample.elapsedMilliseconds,
              'snapshot': sample.snapshot.toJson(),
            },
        ],
        'captureErrors': captureErrors,
      };
      try {
        await summary.writeAsString(
            '${const JsonEncoder.withIndent('  ').convert(receipt)}\n',
            flush: true);
      } on FileSystemException catch (error) {
        captureErrors.add('writing summary: $error');
      }
    }

    throw WindowsCargoBuildFailureException(
      executable: executable,
      arguments: List.unmodifiable(arguments),
      exitCode: code,
      target: target,
      configuration: configuration,
      diagnosticsDir: directory.path,
      stdoutLogPath: stdoutLog.path,
      stderrLogPath: stderrLog.path,
      summaryPath: summary.path,
      startSnapshot: start,
      firstFailureSnapshot: signal?.snapshot,
      firstFailureTriggerLine: signal?.line,
      exitSnapshot: exit,
      recentSamples: samples,
      excerptLines: List.unmodifiable(excerpts),
      captureErrors: List.unmodifiable(captureErrors),
    );
  }

  WindowsResourceSnapshot _snapshot({bool includeProcesses = false}) {
    try {
      return _resourceCollector.collect(includeProcesses: includeProcesses);
    } catch (error) {
      return WindowsResourceSnapshot(
          capturedAtUtc: DateTime.now().toUtc(), error: '$error');
    }
  }
}

Future<void> _capture(Stream<List<int>> stream, File? file, _CargoLines scanner,
    List<String> errors) async {
  IOSink? sink;
  var writable = false;
  try {
    if (file != null) {
      try {
        sink = file.openWrite();
        // Attach to the underlying file-open future before waiting on the pipe.
        unawaited(sink.done.then<void>((_) {}, onError: (Object _) {}));
        await sink.addStream(const Stream<List<int>>.empty());
        writable = true;
      } on FileSystemException catch (error) {
        sink = null;
        errors.add('opening ${file.path}: $error');
      }
    }
    await for (final bytes in stream) {
      scanner.addBytes(bytes);
      if (writable && sink != null) {
        try {
          sink.add(bytes);
          await sink.flush();
        } on FileSystemException catch (error) {
          // Keep draining this pipe so a failed log write cannot block Cargo.
          writable = false;
          errors.add('writing ${file?.path}: $error');
        }
      }
    }
  } on FileSystemException catch (error) {
    errors.add('reading Cargo pipe: $error');
  } finally {
    scanner.finish();
    if (sink != null) {
      try {
        await sink.flush();
      } on FileSystemException catch (error) {
        errors.add('flushing ${file?.path}: $error');
      } finally {
        try {
          await sink.close();
        } on FileSystemException catch (error) {
          errors.add('closing ${file?.path}: $error');
        }
      }
    }
  }
}

Future<Map<String, Object?>> _logInfo(File file, List<String> errors) async {
  int? bytes;
  try {
    bytes = await file.length();
  } on FileSystemException catch (error) {
    errors.add('measuring ${file.path}: $error');
  }
  return {'path': file.path, 'bytes': bytes};
}

Future<List<CargoExcerptLine>> _excerpt(
    File file, String stream, List<String> errors) async {
  const limit = 20;
  final diagnostics = Queue<CargoExcerptLine>();
  final context = Queue<CargoExcerptLine>();
  final scanner = _CargoLines((text, failure, omitted) {
    if (omitted || text.trim().isEmpty) return;
    final line = (stream: stream, text: text);
    if (failure) {
      if (diagnostics.length == limit) {
        // Keep the first diagnostic as well as the last few.
        final first = diagnostics.removeFirst();
        diagnostics.removeFirst();
        diagnostics.addFirst(first);
      }
      diagnostics.add(line);
    } else {
      if (context.length == limit) context.removeFirst();
      context.add(line);
    }
  });
  try {
    await file.openRead().forEach(scanner.addBytes);
    scanner.finish();
  } on FileSystemException catch (error) {
    errors.add('reading ${file.path}: $error');
  }
  return [
    ...diagnostics,
    ...context.skip(math.max(0, context.length - (limit - diagnostics.length)))
  ];
}

String _singleLine(String text) => text.replaceAll(RegExp(r'[\r\n]+'), ' ');

/// Keeps only a bounded display prefix and overlap, while writing the original
/// bytes separately. The decoder retains incomplete UTF-8 sequences at chunk boundaries.
class _CargoLines implements Sink<String> {
  _CargoLines(this._onLine);

  static const _displayLimit = 500;
  static const _overlap = 128;
  static final _failureSignal = RegExp(
    r'ToolExecError:|error occurred in cc-rs|failed to run custom build command|'
    r'command did not execute successfully|fatal error [A-Z]+\d+|'
    r':\s*error [A-Z]+\d+:|Command line error [A-Z]+\d+',
    caseSensitive: false,
  );
  static final _commandEcho = RegExp(
    r"^\s*(?:Running\s+`|(?:process didn't exit successfully|could not execute process):\s*`)",
    caseSensitive: false,
  );
  static final _setAssignment =
      RegExp(r'\bset\s+[a-z_][a-z0-9_]*=', caseSensitive: false);
  static final _envAssignment =
      RegExp(r'^\s*(?:\[[^\]]+\]\s*)?(?:env\s+)?[A-Z_][a-zA-Z0-9_-]*\s*=');
  final void Function(String line, bool failure, bool omitted) _onLine;
  late final _decoder =
      const Utf8Decoder(allowMalformed: true).startChunkedConversion(this);
  var _prefix = '';
  var _tail = '';
  var _matched = false;
  var _omitted = false;

  void addBytes(List<int> bytes) => _decoder.add(bytes);
  void finish() => _decoder.close();

  @override
  void add(String chunk) {
    var offset = 0;
    while (offset < chunk.length) {
      final newline = chunk.indexOf('\n', offset);
      final end = newline < 0 ? chunk.length : newline;
      final previewEnd =
          math.min(end, offset + _displayLimit + 1 - _prefix.length);
      _prefix += chunk.substring(offset, previewEnd);
      final searchable = _tail + chunk.substring(offset, end);
      _matched = _matched || _failureSignal.hasMatch(searchable);
      _omitted = _omitted || _setAssignment.hasMatch(searchable);
      _tail = searchable.substring(math.max(0, searchable.length - _overlap));
      if (newline < 0) return;
      _emit();
      offset = end + 1;
    }
  }

  @override
  void close() {
    if (_prefix.isNotEmpty) _emit();
  }

  void _emit() {
    var text = _prefix
        .replaceAll('\r', ' ')
        .replaceAll('\uFFFD', '?')
        .trimRight();
    if (text.length > _displayLimit) {
      text = '${text.substring(0, _displayLimit - 3)}...';
    }
    _onLine(
        text,
        _matched,
        _omitted ||
            _commandEcho.hasMatch(text) ||
            _envAssignment.hasMatch(text));
    _prefix = '';
    _tail = '';
    _matched = false;
    _omitted = false;
  }
}
