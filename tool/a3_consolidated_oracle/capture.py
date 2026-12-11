"""Host admission and serial capture of the selected A3 collector (Windows)."""

import argparse
import base64
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import zipfile

sys.dont_write_bytecode = True
from batch_capture import (Transcript, as_app, emit, namespace_of, no_processes,
                           package_path, protected_inventory, remote_sha, verify_terminal)
from native_reports import check_html, check_reader
import prepare_build as builder

KIT = Path(__file__).resolve().parent
REPO = KIT.parent.parent
PACKAGE = 'io.liber.oracle.a3'
TARGET = 'com.legado.app.debug'
BASELINE = 'a7d37f1707a70a459ad708f4fe79341d1e42d716'
TARGET_SHA = '593cc00c7d588e78cc32775d85aeb4d05957c6fd56f4ba942096753e8a5283b5'
SIGNER = '954abf2c4e9528b2226457d598e2ff9d1b608f83ac00c52ad66e023d61b2f2ad'
SERIAL = '3d7ec5ed'
FINGERPRINT = 'Redmi/socrates/socrates:16/BP2A.250605.031.A3/OS3.0.304.0.WMKCNXM:user/release-keys'
WEBVIEW = 'com.google.android.webview'
WEBVIEW_VERSION = '159.0.8154.33'
WEBVIEW_BUILD = '815403313'
WEBVIEW_SIGNER = '6faf3c4140407473400934d117815a21af1cfefc5c0bee61c858bc3d72ba6fe5'
FIREBASE = {'provider': 'com.google.firebase.provider.FirebaseInitProvider',
            'intercepted': 1, 'handled': True, 'beforeBinding': True}
PRIVATE_ROOT = '/data/user/0/' + TARGET
SCHEMA = 'a3-selected-batch-v1'


def require(value, detail):
    if not value:
        raise ValueError(detail)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def sha(path):
    with Path(path).open('rb') as file:
        return hashlib.file_digest(file, 'sha256').hexdigest()


def lf(data):
    return data.replace(b'\r\n', b'\n')


def sha_pin(value):
    return isinstance(value, str) and re.fullmatch(r'[0-9a-f]{64}', value) is not None


def strict(data):
    def pairs(rows):
        result = {}
        for key, value in rows:
            require(key not in result, 'duplicate JSON member: ' + key)
            result[key] = value
        return result
    return json.loads(data, object_pairs_hook=pairs)


def publish(path, value):
    with path.open('xb') as stream:
        stream.write((json.dumps(value, indent=2, ensure_ascii=False) + '\n').encode('utf-8'))


def load_legacy(name, directory):
    spec = importlib.util.spec_from_file_location(name, REPO / 'tool' / directory / 'capture.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


FIELDS = load_legacy('fields', 'result_field_oracle')
HTML = load_legacy('html_capture', 'html_oracle')
READER = load_legacy('reader_capture', 'replace_rule_oracle')


def run(command, timeout=90, permitted=(0,)):
    args = list(map(str, command))
    result = subprocess.run(args, capture_output=True, timeout=timeout,
                            env={**os.environ, 'GIT_OPTIONAL_LOCKS': '0'})
    require(result.returncode in permitted,
            f'{args[0]} {args[1]} exited {result.returncode}: {result.stderr.decode(errors="replace")[-900:]}')
    return result.stdout


def signer(apk, java, sdk):
    output = run([java / 'bin/java.exe', '-jar', sdk / 'build-tools/35.0.1/lib/apksigner.jar',
                  'verify', '--print-certs', apk]).decode()
    matches = re.findall(r'^Signer #(\d+) certificate SHA-256 digest: ([0-9a-f]{64})\r?$', output, re.M)
    require(len(matches) == 1 and matches[0][0] == '1', 'expected exactly one verified APK signer')
    return matches[0][1]


def within(root, name):
    require(isinstance(name, str) and '/' not in name and '\\' not in name and name not in ('', '.', '..'),
            'invalid batch artifact basename')
    path = root / name
    require(not path.is_symlink() and path.is_file(), 'batch artifact missing: ' + str(path))
    return path


def native_profile_projection(report, actual_root, actual_prefix, legacy_root, legacy_prefix):
    """Map measured namespace values for old *semantic* validators only.

    Admission of the actual namespace/owner, APK and bytes runs independently;
    the projection is never emitted, stored, or accepted as capture evidence.
    """
    if isinstance(report, list):
        return [native_profile_projection(x, actual_root, actual_prefix, legacy_root, legacy_prefix)
                for x in report]
    if isinstance(report, dict):
        return {k: native_profile_projection(v, actual_root, actual_prefix, legacy_root, legacy_prefix)
                for k, v in report.items()}
    if isinstance(report, str):
        if report == actual_root or report.startswith(actual_root + '/'):
            return legacy_root + report[len(actual_root):]
        if report.startswith(actual_prefix):
            return legacy_prefix + report[len(actual_prefix):]
    return report


def require_firebase(report):
    receipt = report.get('firebaseStartupContainment')
    require(receipt == FIREBASE and type(receipt['intercepted']) is int,
            'missing or invalid Firebase pre-binding containment')


def verify_fields_preferences(prefix, owner, reported):
    require(isinstance(reported, list) and prefix + 'probe' in reported
            and all(isinstance(n, str) and re.fullmatch(re.escape(prefix) + r'[A-Za-z0-9][A-Za-z0-9_.:+-]*', n)
                    for n in reported)
            and len(set(reported)) == len(reported), 'FIELDS owned preference names differ')
    require(owner == reported, 'FIELDS owner and report preference inventories differ')


def validate_fields(fixture, report, profile, owner, private_root):
    isolation = report['isolation']
    cleanup = report['cleanup']
    actual_root = private_root + '/' + profile['scratchRoot']
    prefix = profile['preferencePrefix']
    require(report['analysisFailure'] is None and report['caseFailures'] == {}
            and report['unmatchedRequests'] == [] and report['serverErrors'] == [], 'field failure or unmatched replay requests')
    require(report['platform'] == 'android' and report['origin'] == fixture['origin']
            and type(report['corpusVersion']) is int and report['corpusVersion'] == fixture['corpusVersion']
            and all(report[k] == fixture[k] for k in ('fixtureId', 'baselineCommit', 'entryPoint')),
            'FIELDS reference identity differs')
    require(isolation['bound'] is True and isolation['filesRouted'] is True and isolation['databaseRouted'] is True
            and isolation['deviceProtected'] is False and isolation['rootExistedAtStart'] is False
            and isolation['scratchRoot'] == actual_root and isolation['preferencesPrefix'] == prefix,
            'FIELDS scratch routing differs')
    probe = isolation['preferenceProbe']
    require(probe['name'] == prefix + 'probe' and probe['installationFile'] is False
            and all(probe[k] is True for k in ('registered', 'committed', 'scopedFile')),
            'FIELDS preference routing differs')
    require([row['id'] for row in report['cases']] == [c['id'] for c in fixture['cases']], 'FIELDS case order differs')
    for row, declared in zip(report['cases'], fixture['cases'], strict=True):
        FIELDS._admit_native_case(row, declared, 'A3 FIELDS ' + declared['id'], isolation)
    for request, expected, response in zip(report['requests'], fixture['expectedRequests'], fixture['responses'], strict=True):
        FIELDS._admit_native_request(request, 'A3 FIELDS request')
        require(FIELDS._request_identity(request, 'A3 FIELDS request') ==
                (expected['method'], expected['path'], expected.get('query', {}))
                and request['rawQuery'] == FIELDS._canonical_raw_query(expected), 'FIELDS request identity differs')
        receipt = request['receipt']
        require(receipt['responseId'] == response['id'] and type(receipt['status']) is int
                and receipt['status'] == response.get('status', 200)
                and receipt['redirect'] == (response.get('headers') or {}).get('Location'),
                'FIELDS replay response differs')
    trace = report['stageTrace']
    require(trace and all(r['stage'] in ('search', 'bookInfo', 'tableOfContents', 'content') and
                          isinstance(r['path'], str) and r['path'] for r in trace), 'FIELDS native trace differs')
    FIELDS._admit_native_causality(report['cases'], report['requests'], trace, fixture)
    FIELDS._admit_native_operations(report['cases'], report['requests'], trace, fixture)
    projected = native_profile_projection(report, actual_root, prefix,
                                          private_root + '/cache/liber-fields-02', 'liber_fields_02_')
    FIELDS._admit_selected_runtime(projected, fixture, {'targetPrivateRoot': private_root})
    require(cleanup['scratchRoot'] == actual_root and cleanup['reportPath'] == actual_root + '/field-oracle.json'
            and all(cleanup[k] is True for k in ('serverClosed', 'ownerComplete', 'rootRetained', 'preferencesFenced'))
            and cleanup['fixtureId'] == fixture['fixtureId'] and cleanup['corpusVersion'] == fixture['corpusVersion'],
            'FIELDS closure or report path differs')
    require(owner['complete'] is True and owner['seedRunId'] == cleanup['ownerRunId'] and owner['seedRunId']
            and owner['seedPid'] == report['a3']['pid'] and owner['harnessPackage'] == PACKAGE
            and owner['harnessApkSha256'] == isolation['harnessApkSha256']
            and owner['targetPackage'] == TARGET and owner['targetApkSha256'] == TARGET_SHA
            and all(owner[k] == isolation[k] for k in ('corpusSha256Lf',))
            and all(owner[k] == fixture[k] for k in ('fixtureId', 'corpusVersion')),
            'FIELDS owner is not this closed run')
    verify_fields_preferences(prefix, owner['preferences'], cleanup['ownedPreferences'])


def check_signature_abi(target, sdk, temporary):
    tools = sdk / 'build-tools/35.0.1'
    with zipfile.ZipFile(target) as archive:
        reference_dex = archive.read('classes19.dex')
    dex_path = temporary / 'classes19.dex'
    dex_path.write_bytes(reference_dex)
    text = run([tools / 'dexdump.exe', dex_path]).decode(errors='replace')
    blocks = re.split(r'(?=Class #\d+\s+-)', text)
    webbook = next((p for p in blocks if "Class descriptor  : 'Lio/legado/app/model/webBook/WebBook;'" in p), '')
    suffix = 'Lkotlin/coroutines/Continuation;)Ljava/lang/Object;'
    source = '(Lio/legado/app/data/entities/BookSource;'
    book = 'Lio/legado/app/data/entities/Book;'
    expected = {
        'searchBookAwait': source + 'Ljava/lang/String;Ljava/lang/Integer;Lkotlin/jvm/functions/Function3;Lkotlin/jvm/functions/Function1;' + suffix,
        'getBookInfoAwait': source + book + 'Z' + suffix,
        'getChapterListAwait-yxL6bBk': source + book + 'ZZ' + suffix,
        'getContentAwait': source + book + 'Lio/legado/app/data/entities/BookChapter;Ljava/lang/String;Z' + suffix,
    }
    for method, signature in expected.items():
        require(len(re.findall(r"name\s+: '" + re.escape(method) + r"'\s+type\s+: '" + re.escape(signature) +
                               r"'\s+access\s+: 0x0011 \(PUBLIC FINAL\)", webbook)) == 1,
                'selected native ABI differs: ' + method)
    return digest(reference_dex)


def inspect_apk(apk, target_apk, source, java_home, sdk):
    registry = strict((KIT / 'corpora.json').read_bytes())
    require(registry['package'] == PACKAGE and registry['targetPackage'] == TARGET
            and registry['baselineCommit'] == BASELINE and registry['targetApkSha256'] == TARGET_SHA
            and registry['signerSha256'] == SIGNER and registry['device'] == {
                'serial': SERIAL, 'user': 0, 'fingerprint': FINGERPRINT}
            and registry['webView'] == {'package': WEBVIEW, 'versionName': WEBVIEW_VERSION,
                                        'versionCode': int(WEBVIEW_BUILD), 'signerSha256': WEBVIEW_SIGNER},
            'the fixed A3 profile differs')
    require(sha(target_apk) == TARGET_SHA and signer(target_apk, java_home, sdk) == SIGNER,
            'target APK bytes or signer differ')
    require(builder.git(source, 'rev-parse', 'HEAD').decode().strip() == BASELINE
            and builder.git(source, 'rev-parse', 'HEAD^{tree}').decode().strip() == '0f69dc7004012a969551ce271dc4e11051637d32'
            and not builder.git(source, 'status', '--porcelain=v1').strip(), 'frozen source identity differs')
    apk_sha = sha(apk)
    tools = sdk / 'build-tools/35.0.1'
    with zipfile.ZipFile(apk) as archive:
        signed_bytes = archive.read('assets/build-receipt.json')
        signed = strict(signed_bytes)
        manifest = archive.read('AndroidManifest.xml')
        dex = archive.read('classes.dex')
        assets = {n[len('assets/'):]: archive.read(n) for n in archive.namelist() if n.startswith('assets/')}
    source_commit = signed['sourceCommit']
    require(re.fullmatch(r'[0-9a-f]{40}', source_commit), 'collector source commit is malformed')
    sources = signed['sources']
    registry_keys = set(registry) - {'corpora'}
    require(all(signed[k] == registry[k] for k in registry_keys)
            and set(signed['corpora']) == set(registry['corpora']), 'signed registry differs')
    source_paths = set(builder.NEW_INPUTS) | set(builder.LEGACY_JAVA) | {
        p for group in builder.LEGACY_PROVENANCE.values() for p in group}
    require(set(sources) == source_paths, 'signed collector source inventory differs')
    for path in sorted(source_paths):
        require(sources[path] == builder.measure((REPO / path).read_bytes()), 'collector source bytes differ: ' + path)
    require(signed['dex'] == builder.measure(dex) and signed['manifest'] == builder.measure(manifest)
            and signed['generatedConfig'] == builder.measure(builder.java_config(registry)),
            'signed Android manifest, DEX or generated config pin differs')
    expected_assets = {'build-receipt.json'}
    profiles = {}
    for key, row, raw, _, references in builder.fixture_inputs(registry, source_commit, source):
        pin = signed['corpora'][key]
        require(all(pin[k] == v for k, v in row.items()) and pin['bytes'] == len(raw)
                and pin['referenceHashes'] == references, 'signed corpus identity differs: ' + key)
        require(assets[row['asset']] == raw and digest(raw) == row['sha256'], 'wrong raw asset SHA: ' + key)
        provenance = strict(assets[row['provenanceAsset']])
        prov_sha = digest(assets[row['provenanceAsset']])
        require(provenance == builder.provenance(row, raw, sources, references, registry, dex)
                and pin['provenance'] == {'asset': row['provenanceAsset'], **builder.measure(assets[row['provenanceAsset']])},
                'corpus provenance differs: ' + key)
        expected_assets.update((row['asset'], row['provenanceAsset']))
        profiles[key] = dict(row, bytes=len(raw), scratchRoot='cache/' + row['root'],
                             preferencePrefix=row['prefix'], fixtureData=strict(raw),
                             provenance=provenance, provenanceSha256=prov_sha, apkSha256=apk_sha)
    require(set(assets) == expected_assets, 'unexpected APK asset path')
    with tempfile.TemporaryDirectory(prefix='liber-a3-preflight-') as temp:
        temp = Path(temp)
        builder.verify_apk(apk, manifest, dex, assets, registry, java_home / 'bin/java.exe', tools, temp)
        (temp / 'classes.dex').write_bytes(dex)
        dump = lf(run([tools / 'dexdump.exe', '-d', temp / 'classes.dex'])).decode(errors='replace')
        dex_proof = builder.describe_dex(dump, registry)
        webbook_dex = check_signature_abi(target_apk, sdk, temp)
        title_abi = FIELDS._admit_reflected_abi(
            target_apk, tools, lambda _name, command, errors: run(command).decode(errors=errors), [],
            FIELDS._admit_harness_abi(dump))
    require(sha(apk) == apk_sha and sha(target_apk) == TARGET_SHA, 'APK bytes changed during preflight')
    public = {'schema': SCHEMA, 'status': 'preflight-passed', 'deviceRuntimeStatus': 'not-run',
              'apkSha256': apk_sha, 'targetApkSha256': TARGET_SHA, 'dexSha256': digest(dex),
              'manifestSha256': digest(manifest), 'buildReceiptSha256': digest(signed_bytes),
              'signerSha256': SIGNER, 'sourceCommit': source_commit, 'sources': sources,
              'webBookDexSha256': webbook_dex, 'dexProof': dex_proof, 'titleReflectedAbi': title_abi,
              'corpora': {k: {f: p[f] for f in ('component', 'asset', 'bytes', 'sha256', 'sha256Lf',
                                                  'provenanceSha256', 'scratchRoot', 'preferencePrefix')}
                          for k, p in profiles.items()}}
    return public, profiles


def validate_native(key, profile, report, owner=None, process_owner=None):
    require_firebase(report)
    require(report['webViewProvider'] == {'package': WEBVIEW, 'versionName': WEBVIEW_VERSION,
                                          'versionCode': int(WEBVIEW_BUILD), 'signerSha256': WEBVIEW_SIGNER},
            'measured WebView candidate differs')
    a3 = report['a3']
    require(set(a3) == {'key', 'component', 'pid', 'processStartTicks', 'collectorSha256'}
            and a3['key'] == key and a3['component'] == profile['component']
            and type(a3['pid']) is int and a3['pid'] > 0
            and re.fullmatch(r'[1-9][0-9]*', a3['processStartTicks'])
            and a3['collectorSha256'] == profile['apkSha256'], 'wrong component/corpus or process identity')
    require(report['fingerprint'] == FINGERPRINT, 'captured device differs')
    require(report.get('failure') is None and report.get('analysisFailure') is None
            and report.get('cleanupFailure') is None, 'collector reported failure')
    declared = profile['fixtureData']
    family = profile['family']
    identity = report['isolation'] if family == 'fields' else report['identity']
    require(identity['harnessPackage'] == PACKAGE and identity['harnessApkSha256'] == profile['apkSha256']
            and identity['targetPackage'] == TARGET and identity['targetApkSha256'] == TARGET_SHA
            and identity['corpusSha256Lf'] == profile['sha256Lf'], 'wrong target, harness or corpus binding')
    if family in ('fields', 'html'):
        actual = report['corpus']
        require(actual['asset'] == profile['asset'] and actual['sha256'] == profile['sha256']
                and type(actual['bytes']) is int and actual['bytes'] == profile['bytes'], 'wrong native asset path or digest')
    if family == 'fields':
        require(actual['sha256Lf'] == profile['sha256Lf'] and owner is not None and process_owner == a3,
                'FIELDS asset or process owner differs')
        validate_fields(declared, report, profile, owner, PRIVATE_ROOT)
    else:
        require(identity['corpusAssetSha256'] == profile['sha256']
                and identity['provenanceAssetSha256'] == profile['provenanceSha256']
                and report['provenance'] == profile['provenance'], 'native asset or provenance differs')
        prefs = report['cleanup']['registeredPreferences']
        require(prefs and all(isinstance(name, str) and name.startswith(profile['preferencePrefix']) for name in prefs),
                'native cleanup preference namespace differs')
        if family == 'html':
            check_html(HTML, native_profile_projection, require, declared, report, profile, profile, PRIVATE_ROOT)
        else:
            check_reader(READER, native_profile_projection, require, declared, report, profile, profile, PRIVATE_ROOT)
    return a3



def runtime(trace, label, collector_path, apk_sha):
    require(trace.call(label + '-sdk', 'shell', 'getprop', 'ro.build.version.sdk').strip() == b'36'
            and trace.call(label + '-fingerprint', 'shell', 'getprop', 'ro.build.fingerprint').decode().strip() == FINGERPRINT
            and trace.call(label + '-user', 'shell', 'am', 'get-current-user').strip() == b'0',
            'live device/fingerprint/user differs')
    target_path = package_path(trace, label + '-target-path', TARGET, require)
    remote_sha(trace, label + '-target-sha', target_path, TARGET_SHA, require)
    provider_state = trace.call(label + '-webview', 'shell', 'dumpsys', 'webviewupdate').decode()
    current = re.findall(r'(?m)^\s*Current WebView package \(name, version\): \(([^()]*)\)\s*$', provider_state)
    provider_version = trace.call(label + '-webview-version', 'shell', 'dumpsys', 'package', WEBVIEW).decode()
    require(current == [WEBVIEW + ', ' + WEBVIEW_VERSION]
            and re.findall(r'(?m)^\s*versionName=(\S+)\s*$', provider_version)
            and WEBVIEW_VERSION in re.findall(r'(?m)^\s*versionName=(\S+)\s*$', provider_version)
            and re.search(r'\bversionCode=' + WEBVIEW_BUILD + r'\b', provider_version),
            'live WebView provider/version/build differs')
    if collector_path is not None:
        current_path = package_path(trace, label + '-collector-path', PACKAGE, require)
        require(current_path == collector_path, 'installed collector path changed')
        remote_sha(trace, label + '-collector-sha', collector_path, apk_sha, require)


def capture_one(trace, key, profile, baseline):
    runtime(trace, 'pre', profile['installedPath'], profile['apkSha256'])
    no_processes(trace, 'before-processes', (TARGET, PACKAGE), require)
    before = protected_inventory(trace, 'before-private', PRIVATE_ROOT, TARGET, FIELDS)
    require(before == baseline and not namespace_of(before, profile), 'private baseline or scratch differs before ' + key)
    # adb forwards these arguments through the remote shell. Without quoting,
    # it expands the '$InnerClass' in all ten fixed VM component names.
    component = shlex.quote(PACKAGE + '/' + profile['component'])
    output = trace.call('instrument', 'shell', 'am', 'instrument', '--user', '0', '-w', '-r',
                        '-e', 'corpus', key, component, timeout=185)
    raw_report = verify_terminal(output, profile, profile['cases'],
                                 len(profile['fixtureData'].get('expectedRequests', [])), require)
    no_processes(trace, 'after-processes', (TARGET, PACKAGE), require)
    owner = process_owner = None
    if profile['family'] == 'fields':
        root = profile['scratchRoot']
        raw_report = base64.b64decode(
            re.sub(rb'\s+', b'', as_app(trace, 'read-report', 'base64 < ' + shlex.quote(root + '/field-oracle.json'), TARGET)),
            validate=True,
        )
        raw_owner = base64.b64decode(
            re.sub(rb'\s+', b'', as_app(trace, 'read-owner', 'base64 < ' + shlex.quote(root + '/owner.json'), TARGET)),
            validate=True,
        )
        raw_process_owner = base64.b64decode(
            re.sub(rb'\s+', b'', as_app(trace, 'read-process-owner', 'base64 < ' + shlex.quote(root + '/a3-owner.json'), TARGET)),
            validate=True,
        )
        owner, process_owner = strict(raw_owner), strict(raw_process_owner)
    report_path = emit('report.json', trace, raw_report)
    report = strict(raw_report)
    observed = validate_native(key, profile, report, owner, process_owner)
    if profile['family'] == 'fields':
        owned_snapshot = protected_inventory(trace, 'owned-inventory', PRIVATE_ROOT, TARGET, FIELDS)
        owned = namespace_of(owned_snapshot, profile)
        require({k: v for k, v in owned_snapshot.items() if k not in owned} == before,
                'unowned filesystem changed before removal; preserving residue')
        expected = {root+'/field-oracle.json': raw_report, root+'/owner.json': raw_owner,
                    root+'/a3-owner.json': raw_process_owner}
        require(all(owned.get(path) == ('F', digest(data)) for path, data in expected.items()),
                'readback bytes do not match the post-process private inventory')
        names = report['cleanup']['ownedPreferences']
        allowed_prefs = {'shared_prefs/' + n + extension for n in names for extension in ('.xml', '.xml.bak')}
        actual_prefs = {n for n in owned if n.startswith('shared_prefs/')}
        require(actual_prefs <= allowed_prefs and all(owned[p][0] == 'F' for p in actual_prefs),
                'unregistered preference residue; preserving it')
        # Only the already verified private namespace may be removed. Refuse if the
        # owner bytes changed between measurement and cleanup.
        owner_path = shlex.quote(root + '/owner.json')
        process_path = shlex.quote(root + '/a3-owner.json')
        cleanup = (f'set -e; test "$(sha256sum {owner_path})" = {shlex.quote(digest(raw_owner)+"  "+root+"/owner.json")}; '
                   f'test "$(sha256sum {process_path})" = {shlex.quote(digest(raw_process_owner)+"  "+root+"/a3-owner.json")}; '
                   f'rm -r -- {shlex.quote(root)}; rm -f -- ' + ' '.join(shlex.quote(n) for n in sorted(allowed_prefs)))
        no_processes(trace, 'cleanup-processes', (TARGET, PACKAGE), require)
        require(not as_app(trace, 'clean-owned', cleanup, TARGET).strip(), 'cleanup returned unexpected output')
    after = protected_inventory(trace, 'after-private', PRIVATE_ROOT, TARGET, FIELDS)
    require(after == before and not namespace_of(after, profile), 'private bytes or residue differ after ' + key)
    require(sha(report_path) == digest(raw_report), 'raw report bytes changed')
    return {'commands': trace.sequence, 'reportSha256': digest(raw_report), 'process': observed,
            'cleanup': 'verified', 'inventoryBeforeSha256': sha(trace.directory / 'before-private.stdout'),
            'inventoryAfterSha256': sha(trace.directory / 'after-private.stdout')}


def batch_work(out, profiles, apk_sha, java_home, sdk, install_path, replay=False, reuse_installed=False):
    trace = Transcript(out, SERIAL, replay)
    no_processes(trace, 'prebatch-processes', (TARGET, PACKAGE), require)
    require(trace.call('device', 'get-state').strip() == b'device', 'ADB target is not ready')
    runtime(trace, 'batch', None, apk_sha)
    require(trace.call('private-root', 'shell', 'run-as', TARGET, 'pwd').decode().strip() == PRIVATE_ROOT,
            'target-private root differs')
    if not reuse_installed:
        package_path(trace, 'not-installed', PACKAGE, require, absent=True)
    baseline = protected_inventory(trace, 'private-baseline', PRIVATE_ROOT, TARGET, FIELDS)
    require(all(baseline.get(path, (None,))[0] == 'F' for path in FIELDS.FROZEN_APP_STORE)
            and all(baseline.get(path, (None,))[0] == 'D' for path in ('.', 'cache', 'databases', 'shared_prefs', 'files')),
            'protected private inventory is incomplete')
    require(all(not namespace_of(baseline, profile) for profile in profiles.values()), 'pre-existing owned paths; refusing')
    if not reuse_installed:
        print_status = trace.call('install', 'install', '--user', '0', '-t', install_path, timeout=120)
        require(print_status.decode().splitlines()[-1:] == ['Success'], 'collector installation success not proved')
    installed = package_path(trace, 'installed-path', PACKAGE, require)
    remote_sha(trace, 'installed-sha', installed, apk_sha, require)
    installed_copy = out / 'installed.apk'
    # The offline transcript binds the name used on the capture host separately
    # from this copy's current location. Moving the directory leaves it verifiable.
    capture_directory = Path(install_path).parent
    trace.call('installed-copy', 'pull', installed, capture_directory / 'installed.apk', timeout=120)
    require(sha(installed_copy) == apk_sha and signer(installed_copy, java_home, sdk) == SIGNER,
            'installed collector readback differs in bytes or signer')
    captures = {}
    seen = set()
    for key, profile in profiles.items():
        child_dir = out / key
        if not replay:
            child_dir.mkdir()
        require(child_dir.is_dir() and not child_dir.is_symlink(), 'invalid capture directory: ' + key)
        receipt = capture_one(Transcript(child_dir, SERIAL, replay), key,
                              dict(profile, installedPath=installed), baseline)
        identity = receipt['process']
        process = identity['pid'], identity['processStartTicks']
        require(process not in seen, 'reused process lifetime')
        seen.add(process)
        captures[key] = receipt
    no_processes(trace, 'postbatch-processes', (TARGET, PACKAGE), require)
    require(trace.call('uninstall', 'uninstall', '--user', '0', PACKAGE, timeout=45).decode().splitlines()[-1:] == ['Success'],
            'collector uninstall success not proved')
    package_path(trace, 'removed', PACKAGE, require, absent=True)
    after = protected_inventory(trace, 'private-final', PRIVATE_ROOT, TARGET, FIELDS)
    require(after == baseline, 'protected post-batch inventory differs')
    runtime(trace, 'final', None, apk_sha)
    return {'installedApkSha256': apk_sha, 'commands': trace.sequence, 'captures': captures,
            'privateBaselineSha256': sha(out / 'private-baseline.stdout'),
            'privateFinalSha256': sha(out / 'private-final.stdout')}


def verify_batch(receipt, fixture, golden, source, java_home, sdk):
    out = receipt.parent
    data = strict(receipt.read_bytes())
    require(data['schema'] == SCHEMA and data['status'] == 'captured', 'A3 batch was not finalized')
    require(Path(data['installPath']).is_absolute() and Path(data['installPath']).name == 'a3-oracle.apk',
            'recorded install source is not the exact APK')
    apk = within(out, 'a3-oracle.apk')
    target = within(out, 'target.apk')
    record, profiles = inspect_apk(apk, target, source, java_home, sdk)
    require(data['preflight'] == record, 'signed APK/preflight identity differs from batch')
    fixture_bytes = fixture.read_bytes()
    chosen_sha = digest(fixture_bytes)
    # The APK is always verified against the exact committed asset. A controller
    # may read the same fixture through a CRLF checkout, just like the builder.
    chosen_lf = digest(lf(fixture_bytes))
    choices = [(key, profile) for key, profile in profiles.items() if profile['sha256Lf'] == chosen_lf]
    require(len(choices) == 1, 'fixture content is not a selected A3 asset')
    key, profile = choices[0]
    member = within(out / key, 'report.json')
    golden_sha = sha(golden)
    require(golden_sha == sha(member) and golden_sha == data['captures'][key]['reportSha256'],
            'golden is not this reference capture (role or hash differs)')
    install_mode = data.get('installMode', 'install')
    require(install_mode in ('install', 'reuse-installed'), 'invalid A3 installMode')
    trace_data = batch_work(out, profiles, record['apkSha256'], java_home, sdk, data['installPath'],
                            replay=True, reuse_installed=(install_mode == 'reuse-installed'))
    require(all(data.get(k) == v for k, v in trace_data.items()), 'batch transcript differs from receipt')
    admitted = {'status': 'admitted', 'schema': SCHEMA, 'captureCommit': record['sourceCommit'],
                'goldenSha256': golden_sha, 'fixtureSha256': chosen_sha, 'fixtureSha256Lf': profile['sha256Lf'],
                'corpusKey': key, 'apkSha256': record['apkSha256'], 'asset': profile['asset'],
                'corpusAsset': profile['asset'], 'fingerprint': FINGERPRINT, 'scratchRoot': profile['scratchRoot'],
                'preferencePrefix': profile['preferencePrefix'], 'provenance': profile['provenance'],
                'provenanceSha256': profile['provenanceSha256']}
    comparator_path = {'html': 'tool/html_adapter_gate.dart',
                       'reader': 'tool/replace_rule_oracle/compare.dart'}.get(profile['family'])
    if comparator_path is not None:
        admitted['comparatorSha256'] = record['sources'][comparator_path]['sha256']
    return admitted


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--preflight-only', action='store_true', help='offline; no ADB commands')
    mode.add_argument('--capture', action='store_true', help='install, instrument and uninstall the collector')
    mode.add_argument('--verify-batch', type=Path, help='replay a completed batch offline')
    parser.add_argument('--apk', type=Path)
    parser.add_argument('--target-apk', type=Path)
    parser.add_argument('--serial', default=SERIAL, choices=[SERIAL])
    parser.add_argument('--output', type=Path)
    parser.add_argument('--fixture', type=Path)
    parser.add_argument('--golden', type=Path)
    parser.add_argument('--reuse-installed', action='store_true',
                        help='verify and reuse an already-installed exact A3 collector APK')
    parser.add_argument('--frozen-source', type=Path, required=True)
    parser.add_argument('--java-home', type=Path, required=True)
    parser.add_argument('--android-sdk', type=Path, required=True)
    args = parser.parse_args()
    if args.verify_batch:
        if not args.fixture or not args.golden or args.output or args.apk or args.target_apk:
            parser.error('--verify-batch requires --fixture and --golden and never writes into the bundle')
        print(json.dumps(verify_batch(args.verify_batch.resolve(), args.fixture, args.golden,
                                     args.frozen_source, args.java_home, args.android_sdk), ensure_ascii=False))
        return
    if not args.apk or not args.target_apk or not args.output or args.fixture or args.golden:
        parser.error('preflight/capture require --apk, --target-apk and --output')
    record, profiles = inspect_apk(args.apk.resolve(), args.target_apk.resolve(), args.frozen_source,
                                   args.java_home, args.android_sdk)
    if args.preflight_only:
        publish(args.output, record)
        print('Preflight passed; device execution not run.')
        return
    out = args.output.resolve()
    require(REPO not in out.parents and out != REPO, 'batch evidence must be outside the checkout')
    out.mkdir(exist_ok=False)
    for src, dest in ((args.apk, 'a3-oracle.apk'), (args.target_apk, 'target.apk')):
        shutil.copyfile(src, out / dest)
    require(sha(out/'a3-oracle.apk') == record['apkSha256'] and sha(out/'target.apk') == TARGET_SHA,
            'capture input changed after preflight')
    publish(out / 'preflight.json', record)
    install = str(out / 'a3-oracle.apk')
    data = batch_work(out, profiles, record['apkSha256'], args.java_home, args.android_sdk, install,
                      reuse_installed=args.reuse_installed)
    receipt_body = {'schema': SCHEMA, 'status': 'captured', 'preflight': record, 'installPath': install, **data}
    if args.reuse_installed:
        receipt_body['installMode'] = 'reuse-installed'
    publish(out / 'batch-receipt.json', receipt_body)
    print('Captured and finalized: ' + str(out / 'batch-receipt.json'))


if __name__ == '__main__':
    try:
        main()
    except (ValueError, KeyError, TypeError, OSError, subprocess.SubprocessError) as error:
        print(f'A3 admission refused: {error}', file=sys.stderr)
        sys.exit(1)
