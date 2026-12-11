"""Serial device transport and replayable command receipts for A3."""

import base64
import hashlib
import json
from pathlib import Path
import re
import shlex
import subprocess
import time


class Transcript:
    def __init__(self, directory, serial, replay=False):
        self.directory = directory
        self.device = ['adb', '-s', serial]
        self.replay = replay
        self.sequence = []

    def call(self, name, *args, permitted=(0,), timeout=45):
        command = [*self.device, *map(str, args)]
        meta = self.directory / (name + '.command.json')
        out = self.directory / (name + '.stdout')
        err = self.directory / (name + '.stderr')
        if self.replay:
            receipt = json.loads(meta.read_bytes())
            if command != receipt['command'] or name in self.sequence:
                raise ValueError('recorded command differs: ' + name)
            stdout, stderr = out.read_bytes(), err.read_bytes()
        else:
            if name in self.sequence:
                raise ValueError('duplicate capture command: ' + name)
            with out.open('xb') as stdout_file, err.open('xb') as stderr_file:
                try:
                    result = subprocess.run(command, stdout=stdout_file, stderr=stderr_file, timeout=timeout)
                    code = result.returncode
                except subprocess.TimeoutExpired:
                    code = 124
            stdout, stderr = out.read_bytes(), err.read_bytes()
            receipt = {'command': command, 'exitCode': code, 'stdoutSha256': self.hash(stdout),
                       'stderrSha256': self.hash(stderr)}
            with meta.open('xb') as stream:
                stream.write((json.dumps(receipt, indent=2) + '\n').encode())
        if receipt['exitCode'] not in permitted or receipt['stdoutSha256'] != self.hash(stdout) \
                or receipt['stderrSha256'] != self.hash(stderr):
            raise ValueError(f'capture command {name} failed/admission refused: exit {receipt["exitCode"]}')
        self.sequence.append(name)
        return stdout

    @staticmethod
    def hash(data):
        return hashlib.sha256(data).hexdigest()


def emit(relative, trace, data):
    path = trace.directory / relative
    if trace.replay:
        if path.read_bytes() != data:
            raise ValueError('recorded report differs from its device stream: ' + relative)
    else:
        with path.open('xb') as stream:
            stream.write(data)
    return path


def no_processes(trace, label, packages, require):
    # Instrumentation runs in the target process, not a Flutter/Dart isolate.
    # Reject every target process name/colon subprocess and the collector.
    for attempt in range(12):
        result = trace.call(f'{label}-{attempt}', 'shell', 'ps', '-A', '-o', 'PID,NAME')
        lines = result.decode().splitlines()
        require(lines and lines[0].split() == ['PID', 'NAME'], 'invalid ps inventory')
        names = []
        for line in lines[1:]:
            match = re.fullmatch(r'\s*([1-9][0-9]*)\s+(\S.*)', line)
            require(match, 'cannot parse ps row')
            names.append(match.group(2).strip())
        busy = [name for name in names if any(name.split(':')[0] == p for p in packages)]
        if not busy:
            return
        if not trace.replay:
            time.sleep(0.4)
    raise ValueError('target/collector process did not exit; leaving device untouched')


def package_path(trace, label, package, require, absent=False, allow_splits=False):
    output = trace.call(label, 'shell', 'pm', 'path', '--user', '0', package,
                        permitted=(0, 1) if absent else (0,))
    names = output.decode().splitlines()
    if absent:
        require(not names, 'package is already installed: ' + package)
        return None
    require(names and (allow_splits or len(names) == 1)
            and all(re.fullmatch(r'package:/data/app/[A-Za-z0-9_./=~+-]+\.apk', n) for n in names)
            and '..' not in ''.join(names), 'installed APK paths differ: ' + package)
    bases = [n[len('package:'):] for n in names if n.endswith('/base.apk')]
    require(len(bases) == 1, 'installed base APK path differs: ' + package)
    return bases[0]


def remote_sha(trace, label, path, expected, require):
    result = trace.call(label, 'shell', 'sha256sum', path).decode().strip()
    require(result == expected + '  ' + path, 'installed bytes differ: ' + label)


def as_app(trace, label, script, target, timeout=90):
    return trace.call(label, 'shell', f'run-as {target} sh -c ' + shlex.quote(script), timeout=timeout)


def protected_inventory(trace, label, root, target, legacy):
    data = as_app(trace, label, legacy._fields_snapshot_script(root), target)
    return legacy._snapshot_records(data, label)


def namespace_of(entries, profile):
    root = profile['scratchRoot']
    prefix = 'shared_prefs/' + profile['preferencePrefix']
    return {path: kind for path, kind in entries.items()
            if path == root or path.startswith(root + '/') or path.startswith(prefix)}


def verify_terminal(data, profile, cases, requests, require):
    frames = re.findall(rb'(?m)^INSTRUMENTATION_CODE: (-?\d+)\r?$', data)
    require(frames == [b'-1'] and b'INSTRUMENTATION_FAILED' not in data,
            'instrumentation did not emit exactly one successful terminal')
    if profile['streamPrefix'] is None:
        expected = f'Fields oracle recorded {requests} requests and {cases} cases'.encode()
        require(len(re.findall(rb'(?m)^INSTRUMENTATION_RESULT: stream=' + re.escape(expected) + rb'\r?$', data)) == 1,
                'FIELDS terminal counts do not match')
        return None
    tokens = re.findall(rb'(?m)^INSTRUMENTATION_RESULT: stream=' + re.escape(profile['streamPrefix'].encode())
                        + rb'([A-Za-z0-9+/=]+)\r?$', data)
    require(len(tokens) == 1, 'missing/ambiguous raw report in instrumentation stream')
    return base64.b64decode(tokens[0], validate=True)
