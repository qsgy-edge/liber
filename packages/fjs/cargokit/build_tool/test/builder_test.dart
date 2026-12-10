import 'dart:io';

import 'package:build_tool/src/builder.dart';
import 'package:build_tool/src/cargo.dart';
import 'package:build_tool/src/options.dart';
import 'package:build_tool/src/target.dart';
import 'package:build_tool/src/util.dart';
import 'package:build_tool/src/windows_cargo_diagnostics.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

class _DiagnosticsRunner extends WindowsCargoDiagnosticsRunner {
  final calls = <TestRunCommandArgs>[];
  Object? failure;
  String? targetTriple;
  String? profile;
  String? buildDirectory;

  @override
  Future<void> run({
    required String executable,
    required List<String> arguments,
    String? workingDirectory,
    Map<String, String>? environment,
    required String target,
    required String configuration,
    required String targetTempDir,
  }) async {
    calls.add(TestRunCommandArgs(
        executable: executable,
        arguments: arguments,
        workingDirectory: workingDirectory,
        environment: environment));
    targetTriple = target;
    profile = configuration;
    buildDirectory = targetTempDir;
    if (failure case final error?) throw error;
  }
}

void main() {
  const windowsTriple = 'x86_64-pc-windows-msvc';
  const androidTriple = 'aarch64-linux-android';
  const ndkVersion = '27.0.12077973';
  const configuredToolchain = 'fixture-toolchain';
  final windows = Target.forRustTriple(windowsTriple)!;
  final android = Target.forRustTriple(androidTriple)!;
  late Directory scratch;
  late String targetDir;
  late _DiagnosticsRunner diagnostics;
  late List<TestRunCommandArgs> normalCommands;

  setUp(() {
    scratch = Directory.systemTemp.createTempSync('cargokit-builder-');
    targetDir = path.join(scratch.path, 'target');
    diagnostics = _DiagnosticsRunner();
    normalCommands = [];
    testRunCommandOverride = (command) {
      normalCommands.add(command);
      return TestRunCommandResult(stdout: ' fixture-rustc\r\n');
    };
  });
  tearDown(() {
    testRunCommandOverride = null;
    scratch.deleteSync(recursive: true);
  });

  RustBuilder builder(Target target,
          {required bool windowsHost,
          List<String> flags = const [],
          BuildConfiguration configuration = BuildConfiguration.debug}) =>
      RustBuilder(
        target: target,
        toolchain: configuredToolchain,
        isWindowsHostOverride: windowsHost,
        windowsCargoRunner: diagnostics,
        environment: BuildEnvironment(
          configuration: configuration,
          crateOptions: CargokitCrateOptions(cargo: {
            configuration:
                CargoBuildOptions(toolchain: Toolchain.stable, flags: flags),
          }),
          targetTempDir: targetDir,
          manifestDir: scratch.path,
          crateInfo: CrateInfo(packageName: 'fixture-crate'),
          isAndroid: target.android != null,
          androidSdkPath: scratch.path,
          androidNdkVersion: ndkVersion,
          androidMinSdkVersion: 23,
        ),
      );

  List<String> expectedArgs(String triple, List<String> flags,
          {bool verbose = false, bool release = false}) =>
      [
        'run',
        configuredToolchain,
        'cargo',
        'build',
        if (verbose) '-vv',
        if (Platform.environment['CI'] == 'true') '--locked',
        ...flags,
        '--manifest-path',
        path.join(scratch.path, 'Cargo.toml'),
        '-p',
        'fixture-crate',
        if (release) '--release',
        '--target',
        triple,
        '--target-dir',
        targetDir,
      ];

  test(
      'Windows Cargo receives -vv on its only invocation and retains the build request',
      () async {
    final output = await builder(windows,
            windowsHost: true,
            flags: const ['--offline'],
            configuration: BuildConfiguration.release)
        .build();
    expect(normalCommands.single.arguments,
        ['which', '--toolchain', configuredToolchain, 'rustc']);
    final call = diagnostics.calls.single;
    expect(call.executable, 'rustup');
    expect(call.workingDirectory, isNull);
    expect(
        call.arguments,
        expectedArgs(windowsTriple, ['--offline'],
            verbose: true, release: true));
    expect(call.environment, {
      'RUSTC': 'fixture-rustc',
      'CARGO_BUILD_BUILD_DIR': Platform.environment['CARGO_BUILD_BUILD_DIR'] ??
          '{cargo-cache-home}/liber/build',
    });
    expect(diagnostics.targetTriple, windowsTriple);
    expect(diagnostics.profile, 'release');
    expect(diagnostics.buildDirectory, targetDir);
    expect(output, path.join(targetDir, windowsTriple, 'release'));
  });

  test('existing -vv is preserved and failure does not retry', () async {
    final error = StateError('fixture Cargo failure');
    diagnostics.failure = error;
    await expectLater(
        builder(windows, windowsHost: true, flags: const ['-vv']).build(),
        throwsA(same(error)));
    expect(diagnostics.calls.single.arguments,
        expectedArgs(windowsTriple, ['-vv']));
    expect(normalCommands, hasLength(1));
  });

  test('a Windows target on a non-Windows host keeps the ordinary command',
      () async {
    await builder(windows, windowsHost: false).build();
    expect(diagnostics.calls, isEmpty);
    expect(normalCommands.last.arguments, expectedArgs(windowsTriple, []));
  });

  test(
      'Android on a Windows host keeps the ordinary command and NDK environment',
      () async {
    final host = Platform.isMacOS
        ? 'darwin-x86_64'
        : (Platform.isLinux ? 'linux-x86_64' : 'windows-x86_64');
    final ar = File(path.joinAll([
      scratch.path,
      'ndk',
      ndkVersion,
      'toolchains',
      'llvm',
      'prebuilt',
      host,
      'bin',
      'llvm-ar'
    ]))
      ..createSync(recursive: true);
    await builder(android, windowsHost: true).build();
    expect(diagnostics.calls, isEmpty);
    expect(normalCommands.last.arguments, expectedArgs(androidTriple, []));
    expect(normalCommands.last.environment?['AR_$androidTriple'], ar.path);
  });

  test('verbosity is counted before -- and leaves the source arguments intact',
      () {
    for (final flags in [
      const ['-vv'],
      const ['-vvv'],
      const ['-v', '--verbose']
    ]) {
      final original = List<String>.unmodifiable(
          ['run', 'stable', 'cargo', 'build', ...flags]);
      expect(ensureCargoVeryVerbose(original), original);
    }
    const original = ['build', '-v', '--', '--verbose', '-vv'];
    expect(ensureCargoVeryVerbose(original),
        ['build', '-vv', ...original.skip(1)]);
  });
}
