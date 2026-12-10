"""Capture the installed selected oracle and promote only matching raw positives."""

import argparse
from collections import Counter
from hashlib import sha256
import base64
import json
from pathlib import Path
import re
import subprocess


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
CORPUS = HERE / 'fixtures-selected.json'
BASELINE = 'a7d37f1707a70a459ad708f4fe79341d1e42d716'
APK = '593cc00c7d588e78cc32775d85aeb4d05957c6fd56f4ba942096753e8a5283b5'
TARGET = 'com.legado.app.debug'
COMPONENT = 'io.liber.oracle.nested/io.liber.oracle.nested.SelectedJsonMultiUrlOracle'
MARKER = rb'(?m)^(?:INSTRUMENTATION_RESULT: stream=)?JSON_MULTI_URL_ORACLE_BASE64=([A-Za-z0-9+/=]+)\r?$'
DROP = 'toc-empty-list/root'
SOURCES = [
    'tool/nested_oracle/AndroidManifest.xml',
    'tool/nested_oracle/HostRuntimeInit.java',
    'tool/nested_oracle/NestedOracle.java',
    'tool/nested_oracle/SelectedJsonMultiUrlOracle.java',
    'tool/nested_oracle/ShortcutStartupGuard.java',
    'tool/nested_oracle/StateSessionOracle.java',
    'tool/nested_oracle/build.ps1',
    'tool/json_multi_url_oracle/capture.py',
]


def require(condition, detail):
    if not condition:
        raise ValueError(detail)


def digest(data):
    return sha256(data).hexdigest()


def json_bytes(data):
    return (json.dumps(data, indent=2, sort_keys=True, ensure_ascii=False) + '\n').encode()


def collect(serial, name, output, drop=None):
    adb = ['adb', '-s', serial]
    prefix = output / name
    args = ['shell', 'am', 'instrument', '-w', '-r']
    if drop is not None:
        args += ['-e', 'negative', 'drop=' + drop]
    require(not prefix.with_suffix('.stream.txt').exists(), f'{name} already captured')
    with prefix.with_suffix('.stream.txt').open('xb') as stream:
        result = subprocess.run(adb + args + [COMPONENT], stdout=stream,
                                stderr=subprocess.STDOUT, timeout=105, check=False)
    stream = prefix.with_suffix('.stream.txt').read_bytes()
    frames = re.findall(MARKER, stream)
    require(len(frames) == 1, f'{name}: expected exactly one instrumentation frame: {prefix}.stream.txt')
    raw = base64.b64decode(frames[0], validate=True)
    prefix.with_suffix('.json').write_bytes(raw)
    capture = json.loads(raw)
    if type(capture.get('pid')) is int:
        with prefix.with_suffix('.log').open('xb') as log:
            subprocess.run(adb + ['logcat', '-d', '--pid=' + str(capture['pid']), '-s',
                                  'JsonMultiUrlOracle:*'], stdout=log, stderr=subprocess.STDOUT,
                           timeout=15, check=True)
    require(result.returncode == 0 and re.search(rb'(?m)^INSTRUMENTATION_CODE: -1\r?$', stream),
            f'{name}: instrumentation did not complete: {capture.get("fatal")}; inspect {prefix}.json')
    return raw


def promote(raws, corpus_bytes, harness_hash):
    corpus = json.loads(corpus_bytes)
    captures = list(map(json.loads, raws))
    ids = [record['runId'] for record in captures]
    pids = [record['pid'] for record in captures]
    require(len(set(ids)) == 3 and len(set(pids)) == 3 and len(set(map(digest, raws))) == 3,
            'captures must be distinct instrumentation processes')
    routings = dict(schemaVersion=1, fixtureId='JSON-MULTI-URL-01', platform='android',
                    baselineCommit=BASELINE, targetPackage=TARGET, targetApkSha256=APK,
                    corpusSha256=digest(corpus_bytes), harnessApkSha256=harness_hash,
                    fingerprint=captures[0]['fingerprint'], sdk=36, fatal=None, completed=True)
    for i, raw in enumerate(captures):
        negative = i == 2
        require(all(raw.get(key) == value for key, value in routings.items()), f'run {i}: wrong identity or incomplete')
        require(raw['promotable'] is not negative and raw['drop'] == (DROP if negative else None),
                f'run {i}: unexpected capture role')
        require(raw['preferenceProbe']['verified'] and raw['hostInitialization']['verified'] and
                raw['startupContainment']['handled'] and raw['firebaseStartupContainment']['handled'],
                f'run {i}: unverified startup or storage routing')
        cleanup = raw['cleanup']
        require(all(cleanup[key] is True for key in ('ok', 'serverClosed', 'databaseOpened',
                    'databaseClosed', 'scratchRemoved', 'prefixedResidueAbsent')) and
                bool(cleanup['preferencesRemoved']) and
                all(row['ok'] is True for row in cleanup['preferencesRemoved']), f'run {i}: incomplete cleanup')
        require(len(raw['cases']) == len(corpus['cases']), f'run {i}: incomplete case roster')
        for fixture, row in zip(corpus['cases'], raw['cases']):
            case = fixture['id']
            cohort = fixture.get('cohort', [])
            expected = fixture['expectedRequests']
            routes = {route['id']: route for route in fixture['routes']}
            dropped = negative and DROP in expected
            require(row['id'] == case and row['terminal'] is True and row['serverErrors'] == [],
                    f'run {i}, {case}: incomplete replay')
            require(row['unmatchedRequests'] == ([DROP] if dropped else []), f'run {i}, {case}: unmatched')
            require(row['outcome'] == ('failure' if dropped else 'ok'), f'run {i}, {case}: wrong stage outcome')
            require(raw['threadCount'] >= max(len(cohort), 1), f'run {i}: insufficient measured thread count')
            arrivals = [rec['id'] for rec in row['requests']]
            prefix_len = len(expected) - len(cohort)
            require(arrivals[:prefix_len] == expected[:prefix_len] and
                    Counter(arrivals[prefix_len:]) == Counter(cohort) and
                    row['sendOrder'] == expected[:prefix_len] + cohort[::-1] and
                    row['inFlightPeak'] == max(len(cohort), 1), f'run {i}, {case}: trace/cohort did not match')
            for rec in row['requests']:
                route = routes[rec['id']]
                require(rec['path'] == route['path'] and rec['method'] == route.get('method', 'GET') and
                        rec['body'] == route.get('body', '') and rec['headers']['x-liber-fixture'] == [case] and
                        rec['status'] == (404 if dropped else 200), f'run {i}, {case}: wrong request')
            # Raw captures retain the real arrival order. Canonicalize only the
            # bounded unordered tail; never normalize sends or stage outputs.
            if cohort:
                row['requests'][prefix_len:] = sorted(row['requests'][prefix_len:],
                                                     key=lambda request: cohort.index(request['id']))
        for volatile in ('runId', 'pid', 'startedAtMillis', 'finishedAtMillis'):
            del raw[volatile]
    positive = json_bytes(captures[0])
    require(positive == json_bytes(captures[1]), 'the two normalized positives differ')
    manifest = {key: routings[key] for key in ('schemaVersion', 'fixtureId', 'baselineCommit',
                'targetPackage', 'targetApkSha256', 'harnessApkSha256', 'fingerprint', 'corpusSha256')}
    manifest.update(goldenSha256=digest(positive),
                    harnessSources={name: digest((ROOT / name).read_bytes()) for name in SOURCES},
                    positiveCaptureSha256=[digest(raw) for raw in raws[:2]],
                    negative=dict(captureSha256=digest(raws[2]), drop=DROP,
                                  unmatchedRequests=[DROP], promotable=False))
    return positive, json_bytes(manifest)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('serial')
    parser.add_argument('harness_apk', type=Path)
    parser.add_argument('raw_directory', type=Path)
    parser.add_argument('golden_directory', type=Path)
    parser.add_argument('--promote-only', action='store_true', help='verify saved captures without running adb')
    args = parser.parse_args()
    names = ('positive-1', 'positive-2', 'negative')
    args.raw_directory.mkdir(parents=True, exist_ok=True)
    corpus = CORPUS.read_bytes()
    harness = digest(args.harness_apk.read_bytes())
    if args.promote_only:
        raws = [(args.raw_directory / f'{name}.json').read_bytes() for name in names]
    else:
        require(not any((args.raw_directory / f'{name}.stream.txt').exists() for name in names),
                'use a fresh raw directory')
        raws = [collect(args.serial, name, args.raw_directory, DROP if name == 'negative' else None)
                for name in names]
    golden, manifest = promote(raws, corpus, harness)
    args.golden_directory.mkdir(parents=True, exist_ok=True)
    for name, data in [('golden.json', golden), ('manifest.json', manifest)]:
        (args.golden_directory / name).write_bytes(data)
        print(f'{digest(data)}  {name}')


if __name__ == '__main__':
    main()
