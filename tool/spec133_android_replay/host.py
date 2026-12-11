"""Collect #133 Android product reports from the separately installed companion.

Run only after device use is authorized. Do not run two hosts concurrently:
the companion consumes one private request at a time. This tool never installs,
stops, cleans up, retries a row, or runs a comparator.
"""

import argparse
import base64
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import re
import shlex
import stat
import subprocess
import sys
import time
from zipfile import BadZipFile, ZipFile


REPO = Path(__file__).resolve().parents[2]
SERIAL = '3d7ec5ed'
PACKAGE_PREFIX = 'com.liber.liber.spec133replay.v'
ACTIVITY = 'com.liber.liber.MainActivity'
PRIVATE = 'files/spec133-destination'
LIBRARY_ENTRY = 'lib/arm64-v8a/libfjs.so'
BUILD_CODE = ('tool/spec133_android_replay.dart', 'tool/spec133_android_replay/build.ps1',
              'tool/spec133_android_replay/build.py')
TOKEN = r'[a-z0-9][a-z0-9-]{0,79}'
ROWS = {
    'json-multi-url': 'tool/json_multi_url_oracle/fixtures-selected.json',
    'jslib': 'tool/nested_oracle/jslib-fixtures-selected.json',
    'state-seed': 'tool/state_session/fixtures-selected.json',
    'state-restart': 'tool/state_session/fixtures-selected.json',
    'auth-wv159-seed': 'tool/auth_session/fixtures-selected-wv159.json',
    'auth-wv159-restart': 'tool/auth_session/fixtures-selected-wv159.json',
    'http': 'tool/http_boundary/fixtures-selected.json',
    **{name: f'tool/result_field_oracle/{name}-fixtures-selected.json' for name in (
        'book-url-markers', 'chapter-lifecycle', 'chapter-relative', 'chapter-identity',
        'reader-followthrough', 'reader-json-replace', 'reader-title-lifecycle',
    )},
    'html-scalar': 'tool/html_oracle/fixtures-selected.json',
    'html-list': 'tool/html_oracle/list-fixtures-selected.json',
    'reader-replace': 'tool/replace_rule_oracle/fixtures-selected.json',
}
START_TIMEOUT = 35
TERMINAL_TIMEOUT = 240
EXIT_TIMEOUT = 15
MISSING = 44
PROC_UNREADABLE = 45


class Refusal(ValueError):
    pass


def require(condition, detail):
    if not condition:
        raise Refusal(detail)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def file_sha(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def pin(value):
    return isinstance(value, str) and re.fullmatch(r'[0-9a-f]{64}', value) is not None


def strict(data):
    def members(pairs):
        value = {}
        for name, item in pairs:
            require(name not in value, f'duplicate JSON member: {name}')
            value[name] = item
        return value

    def bad_constant(value):
        raise Refusal(f'invalid JSON number: {value}')

    result = json.loads(data.decode('utf-8'), object_pairs_hook=members, parse_constant=bad_constant)
    require(isinstance(result, dict), 'expected a JSON object')
    return result


def json_bytes(value):
    return (json.dumps(value, indent=2) + '\n').encode('utf-8')


def save(path, data):
    with path.open('xb') as stream:
        stream.write(data)


def utc():
    return datetime.now(timezone.utc).isoformat()


def local_kind(path, kind):
    info = path.lstat()
    require(not getattr(info, 'st_file_attributes', 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT
            and kind(info.st_mode), f'path is not a plain file/directory: {path}')


def local_file(value):
    require(isinstance(value, str), 'receipt path must be a string')
    path = Path(value)
    require(path.is_absolute() and path.resolve(strict=True) == path,
            f'receipt path must be absolute and resolved: {value}')
    local_kind(path, stat.S_ISREG)
    return path


def source_paths(files):
    dirs = set()
    folded = set()
    for name, expected in files.items():
        parts = name.split('/')
        require(all(re.fullmatch(r'[A-Za-z0-9_][A-Za-z0-9_.-]*', p) and not p.endswith('.')
                    for p in parts) and pin(expected), f'invalid source path or hash: {name!r}')
        dirs.update('/'.join(parts[:i]) for i in range(1, len(parts)))
    for name in sorted(set(files) | dirs):
        require(name.lower() not in folded, f'case-colliding source paths: {name}')
        folded.add(name.lower())
    require(not files.keys() & dirs, 'source files overlap directories')
    return dirs


def verify_embedded_library(apk, expected):
    with ZipFile(apk) as archive:
        entries = [entry for entry in archive.infolist() if entry.filename == LIBRARY_ENTRY]
        require(len(entries) == 1, f'expected exactly one {LIBRARY_ENTRY} in APK')
        with archive.open(entries[0]) as stream:
            require(hashlib.file_digest(stream, 'sha256').hexdigest() == expected,
                    'bundled ARM64 library differs from its pin')


def verify_bundle(receipt_path, head):
    raw = local_file(str(receipt_path.absolute())).read_bytes()
    receipt = strict(raw)
    require(type(receipt.get('schemaVersion')) is int and receipt['schemaVersion'] == 1
            and receipt.get('status') == 'verified'
            and re.fullmatch(r'[0-9a-f]{40}', head) and receipt.get('commit') == head
            and receipt.get('package') == PACKAGE_PREFIX + head[:7],
            'build receipt does not match the verified schema, HEAD and exact companion package')
    code = receipt.get('companionCodeSha256')
    require(isinstance(code, dict) and set(code) == set(BUILD_CODE), 'build receipt code inventory differs')
    for path in BUILD_CODE:
        require(pin(code[path]) and file_sha(REPO / path) == code[path], f'companion build code differs: {path}')
    paths = {}
    for key in ('apk', 'library', 'inputs'):
        path = local_file(receipt.get(key))
        expected = receipt.get(key + 'Sha256')
        require(pin(expected) and file_sha(path) == expected, f'{key} SHA-256 differs')
        paths[key] = path
    verify_embedded_library(paths['apk'], receipt['librarySha256'])
    inputs = paths['inputs'].read_bytes()
    require(sha(inputs) == receipt['inputsSha256'], 'input manifest changed during verification')
    manifest = strict(inputs)
    require(set(manifest) == {'schemaVersion', 'commit', 'package', 'files'}
            and type(manifest['schemaVersion']) is int and manifest['schemaVersion'] == 1
            and manifest['commit'] == head and manifest['package'] == receipt['package']
            and isinstance(manifest['files'], dict), 'input manifest identity differs')
    files = manifest['files']
    require(set(ROWS.values()) <= files.keys(), 'input manifest is missing selected fixtures')
    dirs = source_paths(files)
    source = paths['inputs'].parent / 'source'
    local_kind(source, stat.S_ISDIR)
    data = {}

    def inspect(directory, prefix=''):
        for path in directory.iterdir():
            name = prefix + path.name
            if name in dirs:
                local_kind(path, stat.S_ISDIR)
                inspect(path, name + '/')
            else:
                require(name in files, f'unlisted source member: {name}')
                local_kind(path, stat.S_ISREG)
                content = path.read_bytes()
                require(sha(content) == files[name], f'input file SHA-256 differs: {name}')
                data[name] = content

    inspect(source)
    require(data.keys() == files.keys(), 'source tree is missing pinned files')
    fixtures = {name: strict(data[name]) for name in set(ROWS.values())}
    return raw, receipt, inputs, source, dirs, data, fixtures


def execution_plan(prefix, second_auth):
    require(re.fullmatch(TOKEN, prefix), 'invalid session prefix')
    result = []
    for row in [*ROWS, *(['auth-wv159-seed', 'auth-wv159-restart'] if second_auth else [])]:
        if row.startswith('state-'):
            session = prefix + '-state'
        elif row.startswith('auth-wv159-'):
            session = prefix + '-auth-wv159'
        else:
            session = prefix
        run_id = prefix + '-' + row
        if any(run['id'] == run_id for run in result):
            run_id += '-second'
            session += '-second'
        require(re.fullmatch(TOKEN, run_id) and re.fullmatch(TOKEN, session),
                'session prefix is too long for the companion request')
        result.append({'id': run_id, 'row': row, 'session': session})
    return result


class Transcript:
    def __init__(self, directory, commit):
        self.directory = directory
        self.package = PACKAGE_PREFIX + commit[:7]
        self.commands = []

    def call(self, label, *args, data=None, allowed=(0,), timeout=12):
        label = f'{len(self.commands):04d}-{label}'
        argv = ['adb', '-s', SERIAL, *args]
        result = {'argv': argv, 'timeoutSeconds': timeout, 'startedUtc': utc()}
        if data is not None:
            result['stdinSha256'] = sha(data)
        out = self.directory / (label + '.stdout')
        err = self.directory / (label + '.stderr')
        with out.open('xb') as stdout, err.open('xb') as stderr:
            try:
                stdin = {'input': data} if data is not None else {'stdin': subprocess.DEVNULL}
                process = subprocess.run(argv, **stdin, stdout=stdout, stderr=stderr, timeout=timeout)
                result['exitCode'] = process.returncode
            except (OSError, subprocess.TimeoutExpired) as error:
                result['error'] = str(error)
        result.update(stdoutSha256=file_sha(out), stderrSha256=file_sha(err), completedUtc=utc())
        meta = label + '.command.json'
        save(self.directory / meta, json_bytes(result))
        self.commands.append(meta)
        require('error' not in result, f'{label}: {result.get("error")}')
        code = result['exitCode']
        require(code in allowed, f'{label} failed ({code}); see {err.name}')
        return code, out.read_bytes()

    def shell(self, label, *args, **options):
        return self.call(label, 'shell', '-T', shlex.join(args), **options)

    def private(self, label, script, **options):
        return self.shell(label, 'run-as', self.package, '--user', '0', 'sh', '-c', 'set -e; ' + script, **options)


def private_dirs(path, *, create=False, missing=False):
    """Guard each component separately; test for links before testing existence."""
    steps = []
    segments = path.split('/')
    for i in range(1, len(segments) + 1):
        child = shlex.quote('/'.join(segments[:i]))
        steps.append(f'test ! -L {child}')
        if create:
            steps.append(f'if test ! -e {child}; then mkdir -- {child}; fi')
        elif missing:
            steps.append(f'if test ! -e {child}; then exit {MISSING}; fi')
        steps.append(f'test -d {child}')
    return '; '.join(steps) + '; '


def absent_path(trace, path):
    parent, _, _ = path.rpartition('/')
    target = shlex.quote(path)
    trace.private('absent', private_dirs(parent) + f'test ! -L {target}; test ! -e {target}')


def read_private(trace, label, path):
    parent, _, _ = path.rpartition('/')
    target = shlex.quote(path)
    code, data = trace.private(label, private_dirs(parent, missing=True) +
                               f'test ! -L {target}; if test ! -e {target}; then exit {MISSING}; fi; '
                               f'test -f {target}; base64 < {target}', allowed=(0, MISSING))
    return base64.b64decode(re.sub(rb'\s+', b'', data), validate=True) if code == 0 else None


def write_private(trace, label, path, pending_path, data, *, replace=False):
    target, pending = map(shlex.quote, (path, pending_path))
    parent, _, _ = path.rpartition('/')
    existing = f'test -f {target}' if replace else 'exit 1'
    encoded = base64.b64encode(data) + b'\n'
    trace.private(label, private_dirs(parent) + f'umask 077; test ! -L {target}; '
                  f'if test -e {target}; then {existing}; fi; '
                  f'test ! -L {pending}; test ! -e {pending}; '
                  f'set -C; base64 -d > {pending}; mv -fT -- {pending} {target}', data=encoded)
    require(read_private(trace, label + '-readback', path) == data, f'private readback differs: {path}')


def stage_inputs(trace, inputs, dirs, data):
    trace.private('prepare-private', 'umask 077; ' + ''.join(
        private_dirs(f'{PRIVATE}/{name}', create=True) for name in ('out', 'sessions', 'source')
    ) + ':')
    source = PRIVATE + '/source'
    for name in sorted(dirs):
        trace.private('prepare-source', 'umask 077; ' + private_dirs(f'{source}/{name}', create=True) + ':')
    files = {f'{source}/{name}': contents for name, contents in sorted(data.items())}
    files[f'{PRIVATE}/inputs.json'] = inputs
    for path, contents in files.items():
        current = read_private(trace, 'read-input', path)
        if current is None:
            write_private(trace, 'write-input', path, path + '.staging', contents)
        else:
            require(current == contents, f'pre-existing private input differs: {path}')
    _, inventory = trace.private('source-inventory', f'find {source} -mindepth 1 -print0')
    actual = inventory.split(b'\0')
    expected = sorted(f'{source}/{name}'.encode() for name in dirs | data.keys())
    require(actual[-1:] == [b''] and sorted(actual[:-1]) == expected, 'private source inventory differs')


def installed_path(trace):
    _, raw = trace.shell('package-path', 'pm', 'path', '--user', '0', trace.package)
    paths = raw.decode().splitlines()
    pattern = rf'package:(/data/app/(?:~~[A-Za-z0-9_+=-]+/)?{re.escape(trace.package)}-[A-Za-z0-9_+=-]+/base\.apk)'
    match = re.fullmatch(pattern, paths[0]) if len(paths) == 1 else None
    require(match is not None, 'expected a single base.apk path belonging to the exact companion')
    path = match[1]
    _, canonical = trace.shell('apk-realpath', 'realpath', path)
    require(canonical.splitlines() == [path.encode()], 'installed base.apk path is not canonical')
    return path


def check_remote_apk(trace, path, expected):
    _, data = trace.shell('apk-sha256', 'sha256sum', path, timeout=60)
    require(data.splitlines() == [f'{expected}  {path}'.encode()], 'installed base.apk SHA-256 differs')


def directory_identity(trace):
    logical = '/data/user/0/' + trace.package
    legacy = '/data/data/' + trace.package
    _, raw = trace.private('private-root', f'pwd -P; realpath {logical}')
    roots = raw.decode().splitlines()
    require(len(roots) == 2 and roots[0] == roots[1]
            and roots[0] in (logical, legacy), 'run-as private root differs')
    _, raw = trace.private('private-uid', 'id -u; stat -c %u .')
    owners = raw.decode().splitlines()
    require(len(owners) == 2 and owners[0] == owners[1] and re.fullmatch(r'[1-9][0-9]{4}', owners[0]),
            'run-as UID does not own the canonical user-0 app directory')
    admitted = [roots[0] + '/' + PRIVATE]
    other = legacy if roots[0] == logical else logical
    quoted = shlex.quote(other)
    _, alias_raw = trace.private(
        'private-alias',
        f'if test ! -L {quoted} && test -d {quoted}; then '
        f'realpath {quoted}; stat -c %d:%i:%u . {quoted}; fi',
    )
    alias_lines = alias_raw.decode().splitlines()
    if (len(alias_lines) == 3 and alias_lines[0] == other
            and alias_lines[1] == alias_lines[2]
            and alias_lines[1].endswith(':' + owners[0])):
        admitted.append(other + '/' + PRIVATE)
    return tuple(admitted), owners[0]


def package_process(trace):
    _, raw = trace.shell('ps', 'ps', '-A', '-o', 'PID,NAME')
    lines = raw.decode().splitlines()
    require(lines and lines[0].split() == ['PID', 'NAME'], 'invalid adb ps header')
    processes = []
    for line in lines[1:]:
        fields = line.split(None, 1)
        require(len(fields) == 2 and re.fullmatch(r'[1-9][0-9]*', fields[0]), 'invalid adb ps row')
        if fields[1].strip().split(':', 1)[0] == trace.package:
            processes.append((int(fields[0]), fields[1].strip()))
    require(not processes or len(processes) == 1 and processes[0][1] == trace.package,
            'ambiguous exact companion process inventory')
    return processes[0][0] if processes else None


def proc_start(trace, pid):
    path = f'/proc/{pid}'
    code, raw = trace.private('proc-stat', f'if test ! -d {path}; then exit {MISSING}; fi; '
                              f'if cat {path}/stat; then exit 0; fi; '
                              f'if test ! -d {path}; then exit {MISSING}; fi; exit {PROC_UNREADABLE}',
                              allowed=(0, MISSING, PROC_UNREADABLE))
    if code != 0:
        return None, 'absent-or-hidden' if code == MISSING else 'unreadable'
    match = re.fullmatch(rb'([1-9][0-9]*) \((.*)\) (.*)', raw.strip(), flags=re.S)
    require(match and int(match[1]) == pid, 'invalid /proc stat PID')
    fields = match[3].split()
    require(len(fields) > 19 and re.fullmatch(rb'[1-9][0-9]*', fields[19]), 'invalid /proc start ticks')
    return fields[19].decode(), 'read'


def poll_until(seconds, message, check):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        result = check()
        if result is not None:
            return result
        time.sleep(0.10)
    raise Refusal(message)


def validate_runtime_record(record, run, build, apk, private_roots):
    expected = {'schemaVersion': 1, **run, 'commit': build['commit'],
                'inputsSha256': build['inputsSha256'], 'platform': 'android',
                'librarySha256': build['librarySha256']}
    require(type(record.get('schemaVersion')) is int and all(record.get(k) == v for k, v in expected.items()),
            'companion receipt does not bind this request and build')
    pid, ticks = record.get('pid'), record.get('processStartTicks')
    require(type(pid) is int and pid > 0 and isinstance(ticks, str)
            and re.fullmatch(r'[1-9][0-9]*', ticks), 'companion process identity is invalid')
    admitted = (apk.rsplit('/', 1)[0] + '/lib/arm64/libfjs.so',
                *(f'{root}/out/{run["id"]}/libfjs.so' for root in private_roots))
    require(record.get('libraryPath') in admitted,
            'companion library is outside the admitted native paths')
    return pid, ticks


def session_family(row):
    if row.startswith('state-'):
        return 'state'
    if row.startswith('auth-wv159-'):
        return 'auth'
    return 'http' if row == 'http' else None


def session_root(run):
    return f'{PRIVATE}/sessions/{session_family(run["row"])}-{run["session"]}'


def product_binding(report, run, terminal, build, fixture, fixture_sha, private_roots):
    row = run['row']
    completed = terminal['status'] == 'completed'
    family = session_family(row)
    phase = row.rsplit('-', 1)[1] if family in ('state', 'auth') else None
    for key, expected in {'platform': 'android', 'pid': terminal['pid'], 'row': row,
                          'productCommit': build['commit'], 'captureKind': 'product'}.items():
        if key in report or completed and (key == 'platform' or (key == 'pid' and family)):
            require(report.get(key) == expected and (key != 'pid' or type(report[key]) is int),
                    f'product report {key} differs from the bound execution')
    if family:
        if 'product' in report or completed:
            require(report.get('product') == f'liber-{family}-'
                    + ('boundary-runner' if family == 'http' else 'session-runner'), 'product report runner differs')
        if family != 'http' and ('phase' in report or completed):
            require(report.get('phase') == phase, 'product report phase differs')
    if row == 'jslib' and ('mode' in report or completed):
        require(report.get('mode') == 'jslib-record', 'JSLIB is not a recording')
    identity = report.get('identity', {})
    require(isinstance(identity, dict), 'product identity is not an object')
    library = identity.get('library', {})
    require(isinstance(library, dict), 'product library identity is not an object')
    hashes = [report[k] for k in ('fjsSha256', 'librarySha256') if k in report]
    if 'sha256' in library:
        hashes.append(library['sha256'])
    require((hashes or not completed) and all(value == build['librarySha256'] for value in hashes),
            'product library hash differs')
    paths = [report[k] for k in ('libraryPath', 'library') if k in report]
    if 'path' in library:
        paths.append(library['path'])
    require(all(path == terminal['libraryPath'] for path in paths), 'product library path differs')
    for key in ('fixtureId', 'corpusFixtureId', 'corpusVersion', 'baselineCommit'):
        if key in report and (completed or report[key] not in ('', None)):
            require(report[key] == fixture.get('fixtureId' if key == 'corpusFixtureId' else key),
                    f'product fixture {key} differs')
    fixture_hashes = [carrier[k] for carrier, keys in (
        (report, ('fixtureSha256', 'fixturesSha256', 'fixturesSha256Lf', 'corpusSha256')),
        (identity, ('corpusRawSha256', 'corpusSha256Lf')),
    ) for k in keys if k in carrier]
    require((fixture_hashes or not completed) and all(value == fixture_sha for value in fixture_hashes),
            'product fixture SHA-256 differs')
    if completed:
        require(report.get('analysisFailure') is None, 'completed product contains an analysis failure')
    if completed and family:
        require(report.get('status') == 'completed', 'product session runner did not complete')
        isolation = report.get('isolation')
        rel = session_root(run).removeprefix(PRIVATE + '/')
        require(isinstance(isolation, dict) and any(all(isolation.get(k) == v for k, v in {
            'root': f'{base}/{rel}', 'database': f'{base}/{rel}/spaces/default/data.db',
            'workspaceManifest': f'{base}/{rel}/manifest.json', 'ownerFile': f'{base}/{rel}/owner.json',
        }.items()) for base in private_roots), 'product isolation paths escape the bound session root')


def prove_session(trace, run, report, build, output, seeds):
    family = session_family(run['row'])
    if not family:
        return None
    path = session_root(run)
    isolation, cleanup = report['isolation'], report.get('cleanup')
    restart = run['row'].endswith('-restart')
    seed = family != 'http' and not restart
    require(isolation.get('rootExistedAtStart') is restart and isolation.get('createdByThisRun') is (not restart)
            and isinstance(cleanup, dict) and cleanup.get('scratchRetained') is seed
            and cleanup.get('scratchRemoved') is (not seed) and cleanup.get('rootAbsentAfter') is (not seed),
            'session root creation/retention/removal receipt differs')
    if not seed:
        absent_path(trace, path)
    if family == 'http':
        return {'root': isolation['root'], 'absentAfter': True}
    owner = report.get('owner')
    run_id = report.get('runId')
    require(isinstance(run_id, str) and run_id and isinstance(owner, dict)
            and owner.get('complete') is True and owner.get('rootName') == path.rsplit('/', 1)[-1]
            and owner.get('written') is seed and owner.get('validated') is restart
            and cleanup.get('ownerWritten') is seed and isolation.get('validatedOwner') is restart
            and pin(owner.get('sha256')) and cleanup.get('ownerSha256') == owner['sha256'],
            'session owner receipt differs')
    if seed:
        owner_bytes = read_private(trace, 'seed-owner-after', path + '/owner.json')
        require(owner_bytes is not None, 'seed did not retain its private owner.json')
        save(output / 'owner.json', owner_bytes)
        require(sha(owner_bytes) == owner['sha256'], 'seed owner file readback SHA-256 differs')
        private_owner = strict(owner_bytes)
        expected = {'seedPid': report['pid'], 'seedRunId': run_id, 'rootName': owner['rootName'], 'complete': True}
        require(all(owner.get(k) == v and private_owner.get(k) == v for k, v in expected.items())
                and type(private_owner['seedPid']) is int and type(owner['seedPid']) is int
                and private_owner.get('librarySha256') == build['librarySha256'], 'private seed owner identity differs')
        seeds[run['session']] = dict(owner, root=isolation['root'])
    else:
        previous = seeds[run['session']]
        require(all(owner[k] == previous[k] for k in ('sha256', 'seedRunId', 'seedPid', 'rootName'))
                and isolation['root'] == previous['root'] and isolation.get('validatedOwnerSha256') == previous['sha256']
                and report['pid'] != previous['seedPid'] and run_id != previous['seedRunId'],
                'restart did not consume the same owner in a distinct OS process')
    return dict(owner, root=isolation['root'])


def collect_row(trace, run, build, apk, private_roots, uid, fixture, fixture_sha, seeds, seen, receipt):
    output = trace.directory
    app_out = f'{PRIVATE}/out/{run["id"]}'
    require(installed_path(trace) == apk, 'installed companion base path changed')
    absent_path(trace, app_out)
    family = session_family(run['row'])
    if run['row'].endswith('-restart'):
        raw = read_private(trace, 'restart-owner-before', session_root(run) + '/owner.json')
        require(raw is not None, 'restart owner.json is absent')
        save(output / 'owner-before.json', raw)
        require(sha(raw) == seeds[run['session']]['sha256'], 'restart owner readback differs from seed')
    elif family:
        absent_path(trace, session_root(run))
    require(package_process(trace) is None, 'companion already running; refusing to write request')
    receipt['process'] = {'psBefore': 'absent', 'psLive': 'not-observed', 'procLive': 'not-observed'}
    request = json_bytes({'schemaVersion': 1, **run, 'apkPath': apk, 'librarySha256': build['librarySha256']})
    save(output / 'request.json', request)
    write_private(trace, 'request', PRIVATE + '/request.json', f'{PRIVATE}/.request-{run["id"]}.tmp',
                  request, replace=True)
    require(package_process(trace) is None, 'companion process appeared before launch')
    _, raw_date = trace.shell('logcat-since', 'date', '+%m-%d %H:%M:%S.000')
    since = raw_date.decode().strip()
    require(re.fullmatch(r'\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.000', since), 'invalid device log time marker')
    observed_pid, live_ticks = None, None
    process = receipt['process']

    def observe():
        nonlocal observed_pid, live_ticks
        current = package_process(trace)
        if current is not None:
            require(observed_pid in (None, current), 'multiple OS processes appeared for one request')
            observed_pid = current
            process['psLive'] = current
            if process['procLive'] == 'not-observed':
                live_ticks, process['procLive'] = proc_start(trace, current)
                if live_ticks is not None:
                    process['procLiveTicks'] = live_ticks
        return current

    def read_started():
        observe()
        data = read_private(trace, 'started', app_out + '/started.json')
        if data is None:
            early = read_private(trace, 'early-terminal', app_out + '/terminal.json')
            if early is not None:
                recheck = read_private(trace, 'started-before-terminal', app_out + '/started.json')
                if recheck is not None:
                    return recheck
                save(output / 'terminal.json', early)
                raise Refusal('companion published terminal before measured startup')
        return data

    try:
        _, launch = trace.shell('launch', 'am', 'start', '-W', '--user', '0', '-n',
                                trace.package + '/' + ACTIVITY, timeout=35)
        launch_lines = launch.splitlines()
        require(launch.startswith(b'Starting: Intent ')
                and [line for line in launch_lines if line.startswith(b'Status:')] == [b'Status: ok']
                and not re.search(rb'(?im)^\s*(Error|Warning|Exception)\b', launch),
                'activity launch was not accepted by am start -W')
        receipt['activityStart'] = {'status': 'ok', 'command': trace.commands[-1]}
        raw = poll_until(START_TIMEOUT, 'companion did not publish started.json before timeout', read_started)
        save(output / 'started.json', raw)
        started = strict(raw)
        pid, ticks = validate_runtime_record(started, run, build, apk, private_roots)
        require((pid, ticks) not in seen, 'companion reused an OS process lifetime')
        seen.add((pid, ticks))
        process.update(pid=pid, processStartTicks=ticks)
        if live_ticks is None:
            measured, process['procAtStarted'] = proc_start(trace, pid)
            if measured is not None:
                require(measured == ticks, 'started receipt disagrees with /proc stat')
                process['procAtStartedTicks'] = measured

        def read_terminal():
            observe()
            require(observed_pid in (None, pid) and live_ticks in (None, ticks),
                    'companion receipt disagrees with observed ps or /proc identity')
            return read_private(trace, 'terminal', app_out + '/terminal.json')

        raw = poll_until(TERMINAL_TIMEOUT, 'companion did not publish terminal.json before timeout', read_terminal)
        save(output / 'terminal.json', raw)
        terminal = strict(raw)
        validate_runtime_record(terminal, run, build, apk, private_roots)
        require(all(terminal.get(key) == value for key, value in started.items()), 'started and terminal receipts differ')
        status, code = terminal.get('status'), terminal.get('exitCode')
        require(status in ('completed', 'failed') and type(code) is int and 0 <= code <= 255
                and (code == 0) == (status == 'completed'), 'terminal exit receipt is inconsistent')
        receipt['exitReceipt'] = {'status': status, 'exitCode': code, 'source': 'terminal.json'}

        def departed():
            if observe() is None:
                measured, visibility = proc_start(trace, pid)
                if measured == ticks:
                    return None
                # Same numeric PID may already belong to another process.
                process['procAfter'] = 'different-lifetime' if measured is not None else visibility
                if measured is not None:
                    process['procAfterTicks'] = measured
                require(observed_pid in (None, pid) and live_ticks in (None, ticks),
                        'observed companion process identity changed before exit')
                return True
            require(observed_pid == pid and live_ticks in (None, ticks), 'companion process changed after terminal')
            return None

        poll_until(EXIT_TIMEOUT, 'companion did not exit naturally after terminal', departed)
        process['psAfter'] = 'absent'
        report_name, report_sha = terminal.get('report'), terminal.get('reportSha256')
        require('report' in terminal and 'reportSha256' in terminal
                and (report_name == 'product.json' and pin(report_sha)
                     or report_name is None and report_sha is None and status == 'failed'),
                'terminal report path or hash is invalid')
        raw_report = read_private(trace, 'product', app_out + '/product.json')
        if raw_report is not None:
            save(output / 'product.json', raw_report)
        if report_name is not None:
            require(raw_report is not None and sha(raw_report) == report_sha, 'product report readback SHA-256 differs')
            receipt.update(report='product.json', reportSha256=report_sha)
            report = strict(raw_report)
            product_binding(report, run, terminal, build, fixture, fixture_sha, private_roots)
        else:
            require(raw_report is None, 'unreported product.json exists')
        require(terminal.get('privateLibraryRemoved') is True, 'private library cleanup is not attested')
        absent_path(trace, app_out + '/libfjs.so')
        require(status == 'completed', f'product runner failed with exit code {code}')
        binding = prove_session(trace, run, report, build, output, seeds)
        if binding is not None:
            receipt['sessionOwner'] = binding
    finally:
        try:
            log_code, _ = trace.shell('logcat', 'logcat', '-d', f'--uid={uid}', '-v', 'threadtime', '-T', since,
                                      allowed=(0, 1, 2, 255), timeout=15)
            receipt['logcat'] = {'command': trace.commands[-1], 'status': 'captured' if log_code == 0 else 'unavailable'}
        except Refusal as error:
            receipt['logcat'] = {'status': 'unavailable', 'error': str(error)}


def collect_batch(out, plan, bundle):
    raw, build, inputs, _, dirs, data, fixtures = bundle
    out.mkdir()
    save(out / 'build-receipt.json', raw)
    save(out / 'inputs.json', inputs)
    (out / 'rows').mkdir()
    trace = Transcript(out, build['commit'])
    batch = {'schemaVersion': 1, 'serial': SERIAL, 'activity': ACTIVITY, 'build': build,
             'startedUtc': utc(), 'status': 'failed'}
    rows = [dict(run, status='not-run') for run in plan]
    seeds, seen = {}, set()
    try:
        _, raw = trace.call('device', 'get-state')
        require(raw.strip() == b'device', 'approved ADB serial is not ready')
        apk = installed_path(trace)
        check_remote_apk(trace, apk, build['apkSha256'])
        readback = out / 'installed-base.apk'
        trace.call('apk-readback', 'pull', apk, str(readback), timeout=120)
        require(file_sha(readback) == build['apkSha256'], 'installed APK readback differs from build')
        verify_embedded_library(readback, build['librarySha256'])
        batch['installed'] = {'apkPath': apk, 'apkSha256': build['apkSha256'],
                              'readback': readback.name, 'libraryEntry': LIBRARY_ENTRY,
                              'librarySha256': build['librarySha256']}
        private_roots, uid = directory_identity(trace)
        batch['privateRoot'] = private_roots[0]
        batch['admittedPrivateRoots'] = list(private_roots)
        require(package_process(trace) is None, 'companion already running; refusing to stage inputs')
        stage_inputs(trace, inputs, dirs, data)
        for run in plan:
            absent_path(trace, f'{PRIVATE}/out/{run["id"]}')
        old_request = read_private(trace, 'previous-request', PRIVATE + '/request.json')
        if old_request is not None:
            save(out / 'previous-request.json', old_request)
            old_id = strict(old_request).get('id')
            require(isinstance(old_id, str) and re.fullmatch(TOKEN, old_id)
                    and all(old_id != run['id'] for run in plan), 'previous request is stale or already used this ID')

        for run, result in zip(plan, rows, strict=True):
            row_dir = out / 'rows' / run['id']
            row_dir.mkdir()
            row_trace = Transcript(row_dir, build['commit'])
            row_receipt = {'schemaVersion': 1, **run, 'status': 'failed', 'startedUtc': utc()}
            fixture = ROWS[run['row']]
            try:
                collect_row(row_trace, run, build, apk, private_roots, uid,
                            fixtures[fixture], sha(data[fixture]), seeds, seen, row_receipt)
                row_receipt['status'] = 'completed'
            except (ValueError, OSError) as error:
                row_receipt['error'] = str(error)
                raise
            finally:
                row_receipt.update(commands=row_trace.commands, completedUtc=utc())
                save(row_dir / 'receipt.json', json_bytes(row_receipt))
                relative = row_dir.relative_to(out).as_posix()
                result.update(status=row_receipt['status'], receipt=relative + '/receipt.json')
                if 'report' in row_receipt:
                    result.update(report=relative + '/product.json', reportSha256=row_receipt['reportSha256'])
        require(package_process(trace) is None, 'companion still running at the end of the batch')
        require(installed_path(trace) == apk, 'installed companion path changed during the batch')
        check_remote_apk(trace, apk, build['apkSha256'])
        batch['status'] = 'completed'
    except (ValueError, OSError, BadZipFile) as error:
        batch['error'] = str(error)
        raise
    finally:
        batch.update(commands=trace.commands, completedUtc=utc(), reports='reports.json',
                     plannedExecutions=len(rows), completedExecutions=sum(row['status'] == 'completed' for row in rows))
        save(out / 'reports.json', json_bytes(rows))
        save(out / 'batch.json', json_bytes(batch))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--build-receipt', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True, help='fresh evidence directory (parent must exist)')
    parser.add_argument('--session-prefix', required=True, help='unique lowercase token for this batch')
    parser.add_argument('--second-auth', action='store_true', help='record a second AUTH pair in a disjoint session')
    args = parser.parse_args()
    try:
        head = subprocess.check_output(['git', '--no-optional-locks', '-C', str(REPO), 'rev-parse', 'HEAD'],
                                       timeout=10).decode().strip()
        plan = execution_plan(args.session_prefix, args.second_auth)
        bundle = verify_bundle(args.build_receipt, head)
        out = args.output.resolve()
        require(not out.is_relative_to(bundle[3]), 'evidence output must be outside the source bundle')
        collect_batch(out, plan, bundle)
        print(out / 'batch.json')
    except (ValueError, OSError, BadZipFile, subprocess.SubprocessError) as error:
        print(f'Spec 133 Android replay refused: {error}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
