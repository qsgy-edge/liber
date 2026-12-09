"""Run the shared desktop gates with per-command logs and actual input hashes.

One list runs on Windows, Linux and macOS; only the native library differs.
`tool/runtime_limits_prototype/verify.py` imports `gate_commands` so the limits
harness and CI cannot drift apart.
"""
import argparse
import hashlib
import json
import os
import pathlib
import shutil
import subprocess
import time
from concurrent.futures import ThreadPoolExecutor

# The Dart VM prints this header when it reports a native fault. A crashed
# process can still exit 0 when the fault happens on a non-isolate thread
# during teardown, so the marker itself fails the gate.
CRASH_MARKER = '===== CRASH ====='

# Rows that assert the shared runtime, host surface, broker and the HTML
# adapter. Every desktop platform runs all of them through the same
# platform-neutral execution model (ADR 0009).
SHARED_GATES = [
    'runtime_gate',
    'runtime_host_integration',
    'host_surface_gate',
    'broker_lifecycle_regression',
    'broker_loader_regression',
    'scoped_runtime_gate',
    'nested_runtime_gate',
]
BROKER_MODES = ['queued-close', 'throw-start', 'throw-cancel', 'same-runtime-nested',
                'same-runtime-queued-release', 'same-runtime-cancel']
# The frozen APK's executed golden; the two differential rows compare the
# destination against it on every desktop platform.
ORACLE_GOLDEN = 'tool/nested_oracle/evidence/android-17-os4.0.0.25/'
STATE_GOLDEN = ORACLE_GOLDEN + 'state-expanded-golden.json'
NESTED_GOLDEN = ORACLE_GOLDEN + 'golden.json'
CI_OUTPUT = pathlib.Path('.ci-results')


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def gate_input_hashes(root):
    return {path: sha256(root / path) for path in (
        'tool/ci_runtime.py', 'pubspec.lock', 'tool/html_oracle/fixtures.json',
        'tool/nested_oracle/state-fixtures.json', 'tool/nested_oracle/fixtures.json',
        STATE_GOLDEN, NESTED_GOLDEN,
    )}


def dart_input_hash(root):
    # Include imported project code, not just the CLI entry points. Resolve
    # tracked and new Dart files from the worktree, not their HEAD blobs.
    files = subprocess.check_output([
        'git', 'ls-files', '-z', '--cached', '--others', '--exclude-standard',
        '--', ':(glob)**/*.dart', ':(glob)**/pubspec.yaml',
    ], cwd=root).decode('utf-8').split('\0')
    files = sorted(set(files) - {''} | {'.dart_tool/package_config.json'})
    inputs = {path: sha256(root / path) for path in files}
    return hashlib.sha256(json.dumps(inputs).encode('utf-8')).hexdigest()


def ci_job_identity():
    if os.environ.get('GITHUB_ACTIONS') != 'true':
        return None
    job = {name: os.environ.get(name) for name in (
        'GITHUB_REPOSITORY', 'GITHUB_RUN_ID', 'GITHUB_RUN_ATTEMPT', 'GITHUB_JOB',
    )}
    if not all(job.values()):
        raise ValueError('missing GitHub Actions job identity')
    return job


def dart_binary():
    """The `dart` interpreter, with the spelling trap below repaired."""
    dart = shutil.which('dart')
    if dart is None:
        raise SystemExit('dart is not on PATH')
    # Windows reports the case it launched with in Platform.resolvedExecutable,
    # and the Dart build-hooks runner appends '.exe' unless that path already
    # ends with those exact three characters. shutil.which builds its result
    # from PATHEXT, whose suffix is upper case, so the runner asks for
    # 'dart.EXE.exe' and every gate dies inside the sqlite3 hook. Restore the
    # suffix's spelling before the gates see it.
    if dart[-4:].lower() == '.exe':
        dart = dart[:-4] + '.exe'
    return dart


def library_path(platform, target):
    """The native library the gates load on this platform."""
    if platform == 'windows':
        candidates = [pathlib.Path('build/windows/x64/runner/Debug/fjs.dll')]
    else:
        name = 'libfjs.dylib' if platform == 'macos' else 'libfjs.so'
        candidates = [pathlib.Path('packages/fjs/libfjs/target') / target / 'debug' / name,
                      pathlib.Path('packages/fjs/libfjs/target') / 'debug' / name]
    for candidate in candidates:
        if candidate.exists():
            return candidate.resolve()
    raise SystemExit(f'no native library for {platform}/{target}: tried '
                     + ', '.join(str(candidate) for candidate in candidates))


def gate_commands(dart, library, output):
    """The one row list every desktop platform runs, with its own library."""
    commands = [(name, [dart, 'run', f'tool/{name}.dart', str(library)])
                for name in SHARED_GATES]
    # The HTML adapter corpus is platform-independent: the same rows run wherever
    # the native library builds, so each destination platform records its own row.
    commands += [('html-adapter', [dart, 'run', 'tool/html_adapter_gate.dart', str(library), '-',
                                   str(output / 'html-adapter.json')]),
                 ('library-files', [dart, 'run', 'packages/fjs/test/library_files_gate.dart',
                                    str(library)])]
    commands += [(f'broker_gate_regression-{mode}',
                  [dart, 'run', 'tool/broker_gate_regression.dart', str(library), mode])
                 for mode in BROKER_MODES]
    commands += [
        ('state-differential', [dart, 'run', 'tool/state_oracle_compare.dart', str(library),
                                STATE_GOLDEN,
                                str(output / 'state.json')]),
        ('nested-differential', [dart, 'run', 'tool/nested_oracle_compare.dart', str(library),
                                 NESTED_GOLDEN, str(output / 'nested.json')]),
    ]
    return commands


def gate_report(command, output):
    # Report-producing commands take their JSON output as the last argument.
    path = pathlib.Path(command[-1])
    return path if path.parent == output and path.suffix == '.json' else None


def run_command(row, output, timeout):
    name, command = row
    started = time.monotonic()
    log_path = output / (name + '.log')
    with log_path.open('w', encoding='utf-8') as log:
        try:
            result = subprocess.run(command, stdout=log, stderr=subprocess.STDOUT,
                                    timeout=timeout, check=False)
            code = result.returncode
        except subprocess.TimeoutExpired:
            code = 124
            log.write(f'\nCI command timed out after {timeout} seconds.\n')
    seconds = round(time.monotonic() - started, 3)
    report = gate_report(command, output)
    if code == 0 and report is not None and not report.is_file():
        with log_path.open('a', encoding='utf-8') as log:
            log.write(f'\nMissing runtime gate report: {report}\n')
        code = 1
    log_bytes = log_path.read_bytes()
    log_text = log_bytes.decode('utf-8', errors='replace')
    crash = CRASH_MARKER in log_text
    if crash:
        code = 1
    result = {'name': name, 'command': command, 'exitCode': code, 'dartVmCrashInLog': crash,
              'seconds': seconds, 'scriptSha256': sha256(pathlib.Path(command[2])),
              'logSha256': hashlib.sha256(log_bytes).hexdigest()}
    if report is not None and report.is_file():
        result['reportSha256'] = sha256(report)
    return result, log_text[-8000:] if code else ''


def run_commands(commands, output, manifest, *, workers, timeout=120):
    """Run independent rows concurrently; publish evidence in row order."""
    failed = False
    with ThreadPoolExecutor(max_workers=workers) as pool:
        for result, tail in pool.map(lambda row: run_command(row, output, timeout), commands):
            manifest['results'].append(result)
            name, code = result['name'], result['exitCode']
            failed |= code != 0
            if result['dartVmCrashInLog']:
                print(f'{name}: Dart VM crash marker in log', flush=True)
            print(f'{name}: exit {code}', flush=True)
            if code:
                print(tail, flush=True)
            (output / 'manifest.json').write_text(
                json.dumps(manifest, indent=2) + '\n', encoding='utf-8')
    return failed


def load_gate_receipt(root, platform, target, library, dart, digest):
    """Read only the receipt handed off by this CI job's runtime gate step."""
    job = ci_job_identity()
    if job is None:
        raise ValueError('runtime gate reuse requires GitHub Actions job identity')
    manifest_path = root / CI_OUTPUT / 'manifest.json'
    raw = manifest_path.read_bytes()
    if hashlib.sha256(raw).hexdigest() != digest:
        raise ValueError('manifest digest does not match the runtime gate step')
    manifest = json.loads(raw)
    commands = gate_commands(dart, library, CI_OUTPUT)
    expected = {
        'commit': subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=root,
                                          text=True).strip(),
        'platform': platform, 'target': target, 'ciJob': job,
        'librarySha256': sha256(library), 'inputHashes': gate_input_hashes(root),
        'dartInputsSha256': dart_input_hash(root),
        'rows': [name for name, _ in commands],
    }
    if not isinstance(manifest, dict):
        raise ValueError('manifest must be a JSON object')
    for key, value in expected.items():
        if manifest.get(key) != value:
            raise ValueError(f'manifest {key} does not match this run')
    results = manifest.get('results')
    if not isinstance(results, list) or len(results) != len(commands):
        raise ValueError('incomplete runtime gate results')

    gates = {}
    logs = []
    for (name, command), row in zip(commands, results):
        if (not isinstance(row, dict) or row.get('name') != name
                or row.get('command') != command
                or type(row.get('exitCode')) is not int or row['exitCode'] != 0
                or row.get('dartVmCrashInLog') is not False
                or row.get('scriptSha256') != sha256(root / command[2])):
            raise ValueError(f'failed or mismatched runtime gate: {name}')
        log = (root / CI_OUTPUT / (name + '.log')).read_bytes()
        if (hashlib.sha256(log).hexdigest() != row.get('logSha256')
                or CRASH_MARKER.encode() in log):
            raise ValueError(f'failed or mismatched runtime gate log: {name}')
        report = gate_report(command, CI_OUTPUT)
        if report is not None and sha256(root / report) != row.get('reportSha256'):
            raise ValueError(f'mismatched runtime gate report: {name}')
        if type(row.get('seconds')) not in (float, int) or not row['seconds'] >= 0:
            raise ValueError(f'missing or invalid runtime gate duration: {name}')
        gates[name] = {'exitCode': 0, 'timedOut': False, 'seconds': row['seconds']}
        logs.append(f'===== {name} (reused CI result, exit 0) =====\n'
                    f'{log.decode("utf-8", errors="replace")}\n')
    return gates, logs


def default_workers(platform):
    # On macOS, concurrent `dart run` invocations race inside Dart SDK's
    # `bundleNativeAssets` (`_copyAssets` + `otool-classic` rewriting
    # `.dart_tool/lib/libsqlite3.dylib`), causing transient ENOENT failures.
    if platform == 'macos':
        return 1
    return min(4, os.cpu_count() or 1)


def main():
    parser = argparse.ArgumentParser(description='Run desktop runtime gates against a built library.')
    parser.add_argument('platform', choices=('windows', 'linux', 'macos'))
    parser.add_argument('target', metavar='rust-target')
    parser.add_argument('--workers', type=int, default=None,
                        help='maximum parallel rows (default: 1 on macOS, '
                             'up to 4 bounded by CPU count elsewhere)')
    args = parser.parse_args()
    workers = default_workers(args.platform) if args.workers is None else args.workers
    if workers < 1:
        parser.error('--workers must be positive')
    platform, target = args.platform, args.target
    job = ci_job_identity()
    library = library_path(platform, target)
    dart = dart_binary()
    output = CI_OUTPUT
    shutil.rmtree(output, ignore_errors=True)
    output.mkdir(exist_ok=True)
    commands = gate_commands(dart, library, output)
    manifest = {'commit': subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip(),
                'platform': platform, 'target': target,
                'librarySha256': sha256(library),
                'inputHashes': gate_input_hashes(pathlib.Path.cwd()),
                'rows': [name for name, _ in commands],
                'results': []}
    if job is not None:
        manifest['ciJob'] = job
        manifest['dartInputsSha256'] = dart_input_hash(pathlib.Path.cwd())
    failed = run_commands(commands, output, manifest, workers=workers)
    if job is not None and not failed:
        if manifest['dartInputsSha256'] != dart_input_hash(pathlib.Path.cwd()):
            print('Dart inputs changed during the runtime gates.', flush=True)
            return 1
    return int(failed)


if __name__ == '__main__':
    raise SystemExit(main())
