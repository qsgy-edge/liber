"""Prepare and attest the off-device Spec 133 Android replay companion."""

import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import tempfile
from zipfile import ZipFile


REPO = Path(__file__).resolve().parents[2]
ENTRY = 'tool/spec133_android_replay.dart'
BUILD_CODE = ('tool/spec133_android_replay/build.ps1', 'tool/spec133_android_replay/build.py')
A3_REGISTRY = 'tool/a3_consolidated_oracle/corpora.json'
GRADLE = 'android/app/build.gradle.kts'
LIBRARY_ENTRY = 'lib/arm64-v8a/libfjs.so'
OTHER_FIXTURES = (
    'tool/json_multi_url_oracle/fixtures-selected.json',
    'tool/nested_oracle/jslib-fixtures-selected.json',
    'tool/state_session/fixtures-selected.json',
    'tool/auth_session/fixtures-selected-wv159.json',
    'tool/http_boundary/fixtures-selected.json',
)
REPORT_SOURCES = (
    'tool/http_boundary/runner.dart', 'tool/state_session/runner.dart',
    'tool/auth_session/runner.dart', 'tool/replace_rule_oracle/compare.dart',
)
READER_SOURCES = (
    'lib/source/content_processing.dart', 'lib/source/content_re_segment.dart',
    'lib/source/java_regex.dart', 'lib/source/js_source_runtime.dart',
)
ROOT_BUILD_FILES = {'.metadata', 'pubspec.yaml', 'pubspec.lock', 'l10n.yaml', 'rust-toolchain.toml',
                    'book_sources/shudugu.json', A3_REGISTRY}
RUST_TARGETS = {'aarch64-linux-android', 'x86_64-linux-android'}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def write_json(path, value):
    pending = path.with_suffix('.tmp')
    pending.write_bytes((json.dumps(value, indent=2, sort_keys=True) + '\n').encode('utf-8'))
    pending.replace(path)


def capture(*args, env=None):
    return subprocess.check_output(args, env=env, stderr=subprocess.PIPE)


def git(*args):
    return capture('git', '--no-optional-locks', '-C', str(REPO), *args)


def check_checkout(commit):
    require(git('rev-parse', 'HEAD').decode().strip() == commit, 'checkout HEAD changed')
    changed = set(git('diff', '--name-only', '-z', 'HEAD', '--').decode().split('\0')) - {''}
    require(changed <= {ENTRY, *BUILD_CODE}, f'unexpected tracked checkout changes: {sorted(changed)}')


def checkout_file(path):
    file = REPO / path
    require(file.is_file() and file.resolve() == file, f'expected regular checkout file: {path}')
    return file


def mirror(commit, tree, package, prepare_only):
    copied = {}
    for row in git('ls-tree', '-rz', '--full-tree', commit).decode().split('\0'):
        if not row:
            continue
        meta, path = row.split('\t', 1)
        if not (path in ROOT_BUILD_FILES or path.startswith(('android/', 'lib/', 'packages/fjs/'))
                or (path.startswith('tool/') and path.endswith('.dart'))):
            continue
        require(meta.startswith(('100644 blob ', '100755 blob ')), f'not a regular Git file: {path}')
        copied[path] = checkout_file(path).read_bytes()
    if (REPO / ENTRY).exists() or not prepare_only:
        copied[ENTRY] = checkout_file(ENTRY).read_bytes()
    old_id = b'applicationId = "com.liber.liber"'
    require(copied[GRADLE].count(old_id) == 1, 'expected exactly one original applicationId')
    copied[GRADLE] = copied[GRADLE].replace(old_id, f'applicationId = "{package}"'.encode())
    for path, contents in copied.items():
        target = tree / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(contents)
    return {path: hashlib.sha256(data).hexdigest() for path, data in copied.items()}


def field_sources(tree):
    code = (tree / 'tool/result_field_runner.dart').read_text(encoding='utf-8')
    match = re.search(r'(?m)^const productSourcePaths = <String>\[([^\]]+)\];', code)
    require(match is not None, 'FIELDS productSourcePaths declaration differs')
    rows = [re.fullmatch(r"\s*'(lib/source/[a-z_]+\.dart)',\s*", row)
            for row in match[1].strip().splitlines()]
    require(rows and all(rows), 'FIELDS productSourcePaths contains an unexpected entry')
    return tuple(row[1] for row in rows)


def write_inputs(out, tree, commit, package):
    corpora = json.loads((tree / A3_REGISTRY).read_bytes())['corpora']
    fixtures = {row['fixture']: row['sha256Lf'] for row in corpora.values()}
    require(len(corpora) == len(fixtures) == 10, 'expected ten distinct A3 fixtures')
    fixtures.update(dict.fromkeys(OTHER_FIXTURES))
    require(len(fixtures) == 15, 'expected fifteen distinct selected fixtures')
    files = {}
    for path, pinned in fixtures.items():
        require(re.fullmatch(r'tool/[a-z_]+/[a-z0-9-]+\.json', path), f'unexpected fixture path: {path}')
        data = git('cat-file', 'blob', f'{commit}:{path}')
        require(b'\r' not in data and checkout_file(path).read_bytes().replace(b'\r\n', b'\n') == data,
                f'fixture checkout is not LF-equivalent to HEAD: {path}')
        sha = hashlib.sha256(data).hexdigest()
        require(pinned is None or sha == pinned, f'A3 fixture LF SHA differs: {path}')
        files[path] = data
    for path in (*REPORT_SOURCES, *field_sources(tree), *READER_SOURCES):
        files[path] = (tree / path).read_bytes()
        require(files[path] == checkout_file(path).read_bytes(), f'copied source differs: {path}')
    for path, data in files.items():
        dst = out / 'source' / path
        dst.parent.mkdir(parents=True, exist_ok=True)
        dst.write_bytes(data)
    inputs = out / 'inputs.json'
    write_json(inputs, {'schemaVersion': 1, 'commit': commit, 'package': package,
                        'files': {path: hashlib.sha256(data).hexdigest() for path, data in files.items()}})
    return inputs


def logged(out, log_name, args, *, cwd, env):
    log_path = out / log_name
    with log_path.open('wb') as stream:
        stream.write((subprocess.list2cmdline([str(arg) for arg in args]) + '\n').encode())
        stream.flush()
        code = subprocess.run(args, cwd=cwd, env=env, stdout=stream, stderr=subprocess.STDOUT).returncode
    require(code == 0, f'{log_name} command failed ({code}): {log_path}')
    return log_path


def toolchain(args, work, out):
    env = os.environ.copy()
    sdk, java = args.android_sdk.resolve(), args.java_home.resolve()
    flutter = shutil.which(args.flutter)
    require(flutter, f'Flutter not found: {args.flutter}')
    require((java / 'bin/java.exe').is_file(), f'JDK missing: {java}')
    require((Path(env['USERPROFILE']) / '.android/debug.keystore').is_file(), 'debug keystore missing')
    candidates = [p for p in (sdk / 'build-tools').iterdir()
                  if re.fullmatch(r'\d+\.\d+\.\d+', p.name)
                  and (p / 'aapt.exe').is_file() and (p / 'apksigner.bat').is_file()]
    require(candidates, f'no Android build-tools with aapt and apksigner: {sdk}')
    tools = max(candidates, key=lambda p: tuple(map(int, p.name.split('.'))))
    env.update(JAVA_HOME=str(java), ANDROID_HOME=str(sdk), ANDROID_SDK_ROOT=str(sdk),
               CARGO_BUILD_BUILD_DIR=str(work / 'c'),
               CARGOKIT_RUST_TOOLCHAIN=args.rust_toolchain, RUSTUP_TOOLCHAIN=args.rust_toolchain)
    env['PATH'] = str(java / 'bin') + os.pathsep + env['PATH']
    logged(out, 'java-version.log', [java / 'bin/java.exe', '-version'], cwd=work, env=env)

    rustc = Path(capture('rustup', 'which', '--toolchain', args.rust_toolchain, 'rustc', env=env)
                 .decode().strip())
    installed = rustc.parent.parent
    require(rustc.is_file() and installed.parent.name == 'toolchains', 'Rust toolchain is not installed')
    targets = ['rustup', 'target', 'list', '--toolchain', args.rust_toolchain, '--installed']
    require(RUST_TARGETS <= set(capture(*targets, env=env).decode().splitlines()),
            f'{args.rust_toolchain} must have these existing Android targets: {sorted(RUST_TARGETS)}')
    # An isolated Rustup home keeps invoked paths short without installing toolchains or targets.
    rustup_home = work / 'r'
    links = rustup_home / 'toolchains'
    links.mkdir(parents=True)
    logged(out, 'rustup-link.log', ['cmd.exe', '/d', '/c', 'mklink', '/J', links / installed.name, installed],
           cwd=work, env=env)
    env['RUSTUP_HOME'] = str(rustup_home)
    target_log = logged(out, 'rustup-targets.log', targets, cwd=work, env=env)
    require(RUST_TARGETS <= set(target_log.read_text().splitlines()), 'short Rustup home lost Android targets')
    rust_log = logged(out, 'rustc-version.log', ['rustup', 'run', args.rust_toolchain, 'rustc', '-Vv'],
                      cwd=work, env=env)
    return flutter, tools, env, {
        'androidSdk': str(sdk), 'androidBuildTools': str(tools), 'javaHome': str(java),
        'flutter': flutter, 'rustToolchain': args.rust_toolchain,
        'rustVersion': rust_log.read_text().splitlines()[1], 'rustupHome': str(rustup_home),
    }


def extract_library(apk, library):
    with ZipFile(apk) as archive:
        entries = [info for info in archive.infolist() if info.filename == LIBRARY_ENTRY]
        require(len(entries) == 1, f'APK must have exactly one {LIBRARY_ENTRY}')
        with archive.open(entries[0]) as src, library.open('xb') as dst:
            shutil.copyfileobj(src, dst)
    with library.open('rb') as stream:
        header = stream.read(64)
    require(len(header) == 64 and header[:7] == b'\x7fELF\x02\x01\x01'
            and struct.unpack_from('<HHI', header, 16) == (3, 183, 1),
            'embedded libfjs.so is not ELF64 LE ET_DYN for AArch64')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for flag in ('output-directory', 'temp-root', 'android-sdk', 'java-home'):
        parser.add_argument('--' + flag, required=True, type=Path)
    parser.add_argument('--flutter', required=True)
    parser.add_argument('--rust-toolchain', required=True)
    parser.add_argument('--prepare-only', action='store_true')
    args = parser.parse_args()
    require(os.name == 'nt', 'this companion build requires a Windows host')
    commit = git('rev-parse', 'HEAD').decode().strip()
    require(re.fullmatch(r'[0-9a-f]{40}', commit), 'expected a full Git SHA-1')
    package = 'com.liber.liber.spec133replay.v' + commit[:7]
    check_checkout(commit)
    evidence_root = (Path(os.environ['LOCALAPPDATA']) / 'liber-evidence/issue74-recapture/batch3b').resolve()
    out, temp_root = args.output_directory.resolve(), args.temp_root.resolve()
    require(evidence_root in out.parents and out != REPO and REPO not in out.parents,
            f'output must be a new directory below {evidence_root}')
    require(temp_root != REPO and REPO not in temp_root.parents and len(str(temp_root)) <= 24,
            'temporary parent must be short and outside the checkout')
    out.mkdir(parents=True)
    started = datetime.now(timezone.utc).isoformat()
    attempt_path = out / 'companion-build-attempt.json'
    attempt = {'schemaVersion': 1, 'commit': commit, 'package': package, 'startedUtc': started}

    def stage(name, **details):
        attempt.update(details, status=name)
        write_json(attempt_path, attempt)
        print(f'{name}: {attempt_path}', flush=True)

    stage('preparing')
    try:
        temp_root.mkdir(parents=True, exist_ok=True)
        work = Path(tempfile.mkdtemp(prefix='s133-', dir=temp_root))
        tree = work / 'p'
        stage('mirroring', buildTree=str(tree))
        tree_hashes = mirror(commit, tree, package, args.prepare_only)
        code_hashes = {path: digest(checkout_file(path)) for path in BUILD_CODE}
        if ENTRY in tree_hashes:
            code_hashes[ENTRY] = tree_hashes[ENTRY]
        inputs = write_inputs(out, tree, commit, package)
        inputs_sha = digest(inputs)
        mirror_index = out / 'build-mirror-sha256.json'
        write_json(mirror_index, tree_hashes)
        stage('preflighting', companionCodeSha256=code_hashes, inputs=str(inputs), inputsSha256=inputs_sha,
              buildMirror=str(mirror_index), buildMirrorSha256=digest(mirror_index))
        flutter, tools, env, metadata = toolchain(args, work, out)
        pub_log = logged(out, 'flutter-pub-get.log', [flutter, '--suppress-analytics', 'pub', 'get',
                         '--offline', '--enforce-lockfile'], cwd=tree, env=env)
        require((tree / '.dart_tool/package_config.json').is_file(), 'offline pub get did not resolve packages')
        stage('prepared', toolchain=metadata, pubGetLog=str(pub_log))
        if args.prepare_only:
            return

        flutter_args = [flutter, '--suppress-analytics', 'build', 'apk', '--debug', '--no-pub',
                        '--target-platform', 'android-arm64', '-t', ENTRY,
                        f'--dart-define=SPEC133_REPLAY_COMMIT={commit}',
                        f'--dart-define=SPEC133_REPLAY_INPUTS_SHA256={inputs_sha}']
        stage('building', command=flutter_args)
        build_log = logged(out, 'flutter-build.log', flutter_args, cwd=tree, env=env)
        stage('verifying', buildLog=str(build_log))
        apk = out / 'companion.apk'
        library = out / 'libfjs-arm64-v8a.so'
        shutil.copyfile(tree / 'build/app/outputs/flutter-apk/app-debug.apk', apk)
        extract_library(apk, library)
        signer = logged(out, 'apksigner.log', [tools / 'apksigner.bat', 'verify', '--verbose',
                        '--print-certs', apk], cwd=work, env=env)
        badging = logged(out, 'aapt-badging.log', [tools / 'aapt.exe', 'dump', 'badging', apk], cwd=work, env=env)
        names = re.findall(r"(?m)^package: name='([^']+)'", badging.read_text(encoding='utf-8', errors='replace'))
        require(names == [package], f'APK application ID differs: {names}')
        check_checkout(commit)
        require(digest(inputs) == inputs_sha, 'inputs.json changed during the build')
        for path, sha in json.loads(inputs.read_bytes())['files'].items():
            require(digest(out / 'source' / path) == sha, f'evidence input changed: {path}')
            if path in tree_hashes:
                require(digest(tree / path) == sha == digest(checkout_file(path)), f'bound build source changed: {path}')
        require(digest(tree / GRADLE) == tree_hashes[GRADLE], 'isolated Gradle application override changed')
        for path, sha in code_hashes.items():
            require(digest(checkout_file(path)) == sha, f'companion code changed: {path}')
        require(digest(tree / ENTRY) == code_hashes[ENTRY], 'mirrored companion entry changed')
        receipt = out / 'companion-build-receipt.json'
        write_json(receipt, dict(attempt, status='verified', completedUtc=datetime.now(timezone.utc).isoformat(),
                                 apk=str(apk), apkSha256=digest(apk), library=str(library),
                                 librarySha256=digest(library), libraryEntry=LIBRARY_ENTRY,
                                 libraryElf={'class': 64, 'byteOrder': 'little-endian', 'type': 'ET_DYN',
                                             'machine': 183}, apksignerLog=str(signer), aaptLog=str(badging)))
        stage('verified', receipt=str(receipt))
    except Exception as error:
        stage('failed', failedStage=attempt['status'], error=str(error))
        raise


if __name__ == '__main__':
    main()
