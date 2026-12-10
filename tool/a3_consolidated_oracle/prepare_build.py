"""Build and verify A3 entirely off-device. The only source adaptations are below."""

import argparse
import difflib
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import xml.etree.ElementTree as ET
import zipfile

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
TOOL = 'tool/a3_consolidated_oracle/'
FIELDS = 'tool/result_field_oracle/'
HTML = 'tool/html_oracle/'
READER = 'tool/replace_rule_oracle/'
NESTED = 'tool/nested_oracle/'
FIELD_BODY = FIELDS + 'FieldOracle.java'
HTML_BODY = HTML + 'SelectedHtmlOracle.java'
READER_BODY = READER + 'SelectedReaderOracle.java'
MANIFEST = TOOL + 'AndroidManifest.xml'

# Only these exact legacy Java inputs are admitted (with checkout EOL normalized
# for comparison). Shared startup, storage and engine sources are never edited.
LEGACY_JAVA = {
    FIELD_BODY: 'e23d5a03a507d943d7e7bd9cc78d31b0e8c1449cb54d0b2700141ecb1de0c451',
    HTML_BODY: '378bdc083e03206aaf9d18dd46b69a5cf2279d7dc2de389a3f336823a9aeb242',
    READER_BODY: 'ed2def19fb1691751763df515308cc688f24e257520ced77870c123e472b2265',
    READER + 'ReaderOracle.java': '96b66f1069c76c2776c4014c115525977a995bfd47ec8cb93965294f9604f767',
    READER + 'GuardedReaderApplication.java': '321462e97c43ef9006bbb5a5e9b56f77096ca5323c83ff71ed4e25090b1c8161',
    FIELDS + 'SelectedFieldHostBridge.java': '6980f77d301554a7ac376d9529a6c758ea71f78ef58d40ab335f47d8ccba9397',
    NESTED + 'StateSessionOracle.java': '4a260d8f29876273546cf9d1f2e36b46fefe18b692c58e3ef4d8819dc9a490e6',
    NESTED + 'HostRuntimeInit.java': 'db1dc8df1d8a3f722c3fbc6f5df79ff35a207d68b9f925274df80430c6619cb0',
    NESTED + 'ShortcutStartupGuard.java': '37bf5a84006a3510a163ab6cbe581fadebf2ba789248fc384a240e7c821aea54',
}
SCRATCH_JAVA = (
    NESTED + 'StateSessionOracle.java', NESTED + 'HostRuntimeInit.java',
    NESTED + 'ShortcutStartupGuard.java', READER + 'GuardedReaderApplication.java',
)
LEGACY_PROVENANCE = {
    'fields': (*SCRATCH_JAVA, FIELD_BODY, FIELDS + 'SelectedFieldHostBridge.java',
               FIELDS + 'AndroidManifest.xml', FIELDS + 'AndroidManifest-selected.xml',
               FIELDS + 'build.ps1', FIELDS + 'capture.py'),
    'html': (*SCRATCH_JAVA, HTML_BODY, HTML + 'AndroidManifest-selected.xml',
             HTML + 'build.ps1', HTML + 'capture.py', 'tool/html_adapter_gate.dart'),
    'reader': (*SCRATCH_JAVA, READER_BODY, READER + 'ReaderOracle.java',
               READER + 'AndroidManifest-selected.xml', READER + 'build.ps1',
               READER + 'capture.py', READER + 'compare.dart'),
}
HTML_EXTRA_REFERENCES = tuple('app/src/main/java/io/legado/app/' + name for name in (
    'model/analyzeRule/SourceHtmlParser.kt', 'model/SharedJsScope.kt',
    'help/coroutine/Coroutine.kt', 'App.kt',
))
NEW_INPUTS = tuple(TOOL + name for name in (
    'AndroidManifest.xml', 'A3Entries.java', 'A3Run.java', 'build.ps1', 'corpora.json', 'prepare_build.py',
))
# The A3 comparison consumers are measured from the working tree, not compiled
# into the APK. Their raw and LF digests bind the current batch alongside HEAD.
A3_COMPARISON_INPUTS = {'tool/html_adapter_gate.dart', READER + 'compare.dart'}


def require(condition, detail):
    if not condition:
        raise ValueError(detail)


def lf(data):
    return data.replace(b'\r\n', b'\n')


def sha(data):
    return hashlib.sha256(data).hexdigest()


def measure(data):
    return {'sha256': sha(data), 'sha256Lf': sha(lf(data)), 'bytes': len(data)}


def json_bytes(value):
    return (json.dumps(value, indent=2, sort_keys=True, ensure_ascii=False) + '\n').encode('utf-8')


def run(*args):
    return subprocess.run([str(arg) for arg in args], check=True, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT).stdout


def git(repo, *args):
    return run('git', '--no-optional-locks', '-C', repo, *args)


def swap(source, before, after):
    require(source.count(before) == 1, 'legacy adaptation anchor differs: ' + before.splitlines()[0])
    return source.replace(before, after, 1)


def splice(source, start, following, replacement):
    require(source.count(start) == 1 and source.count(following) == 1,
            'legacy adaptation boundary differs: ' + start.splitlines()[0])
    offset = source.index(start)
    end = source.index(following)
    require(offset < end, 'legacy adaptation boundary order differs')
    return source[:offset] + replacement + source[end:]


# FIELDS keeps its original worker, write-to-file reporting and cleanup. This
# replaces the old multi-family startup selector, not the native driving code.
def adapt_fields(source):
    source = swap(source, 'import io.liber.oracle.nested.StateSessionOracle;',
                  'import io.liber.oracle.nested.A3Run;\nimport io.liber.oracle.nested.StateSessionOracle;')
    source = swap(source, 'public final class FieldOracle extends Instrumentation {',
                  'public abstract class FieldOracle extends Instrumentation {\n'
                  '    private final A3Run a3;\n\n'
                  '    protected FieldOracle(A3Run a3) {\n'
                  '        this.a3 = a3;\n'
                  '        titleLifecycleSelection = a3.isTitleLifecycle();\n'
                  '    }')
    for line in ('private static final String ASSET = "field-fixtures.json";',
                 'private static final String FIELDS_01 = "FIELDS-01";',
                 'private static final String SCRATCH_ROOT_NAME = "liber-fields-02";',
                 'private static final String PREFERENCE_PREFIX = "liber_fields_02_";'):
        source = swap(source, '    ' + line + '\n', '')
    source = swap(source, '    private boolean newFamily;\n    private boolean selectedReference;',
                  '    private final boolean newFamily = true;\n    private final boolean selectedReference = true;')
    source = swap(source, 'private boolean titleLifecycleSelection;', 'private final boolean titleLifecycleSelection;')
    source = splice(source, '    @Override\n    public Application newApplication(',
                    '    private static boolean declaresRuleField', '''    @Override
    public Application newApplication(ClassLoader cl, String name, Context context)
            throws InstantiationException, IllegalAccessException, ClassNotFoundException {
        try {
            JSONObject selection = new JSONObject(new String(a3.readCorpus(getContext()), StandardCharsets.UTF_8));
            JSONObject target = selection.getJSONObject("target");
            if (!FIELDS_02.equals(selection.getString("fixtureId"))
                    || !Integer.valueOf(1).equals(selection.opt("corpusVersion"))
                    || !SELECTED_BASELINE.equals(selection.getString("baselineCommit"))
                    || !SELECTED_TARGET.equals(target.getString("package"))
                    || !SELECTED_APK.equals(target.getString("apkSha256"))
                    || titleLifecycleSelection != (selection.optJSONObject("titleLifecycle") != null)) {
                throw new IllegalStateException("A3 FIELDS asset selection differs");
            }
            validateFields02Selection(selection);
        } catch (Exception error) {
            throw new IllegalStateException("cannot read A3 FIELDS asset selection", error);
        }
        Application application = a3.newApplication(this, context);
        scratch = a3.scratch();
        return application;
    }

    @Override
    public boolean onException(Object object, Throwable error) {
        return a3.onException(object, error) || super.onException(object, error);
    }

''')
    source = swap(source, '    public void onCreate(Bundle args) {\n        super.onCreate(args);',
                  '    public void onCreate(Bundle args) {\n'
                  '        if (!a3.admitCorpus(this, args)) return;\n        super.onCreate(args);')
    source = swap(source, 'report, caseFailures, corpus, failure);', 'report, caseFailures, corpus, failure, a3);')
    source = swap(source, 'JSONObject report, JSONObject caseFailures, JSONObject corpus, Throwable failure) {',
                  'JSONObject report, JSONObject caseFailures, JSONObject corpus, Throwable failure, A3Run a3) {')
    source = swap(source, '            writeReportFile(target, minimal);',
                  '            a3.decorateReport(minimal);\n            writeReportFile(target, minimal);')
    source = swap(source, 'byte[] asset = readAssetBytes(ASSET);', 'byte[] asset = a3.readCorpus(getContext());')
    source = swap(source, '.put("asset", ASSET)', '.put("asset", a3.asset())')
    source = swap(source, '                .put("analysisFailure", JSONObject.NULL);',
                  '                .put("analysisFailure", JSONObject.NULL);\n            a3.decorateReport(report);')
    source = swap(source, 'sha256(new File(getContext().getPackageCodePath()))', 'a3.collectorSha256()')
    source = splice(source, '        scratch.bind("seed", identity);', '        // The application and storage ownership proof',
                    '        scratch.bind("seed", identity);\n'
                    '        JSONObject startup = a3.afterBind(true);\n'
                    '        if (titleLifecycleSelection) firebaseStartupIsolationProof = startup;\n')
    source = splice(source, '    /** The title-only startup proof, taken once at the binding boundary. */\n'
                    '    private JSONObject titleStartupProof()', '    /** Emits the proof taken at the binding boundary', '')
    return splice(source, '    private static JSONObject readAssetObject(', '    private static String sha256(byte[]', '')


# HTML/reader keep their exact extraction/processing and base64 stream. Both
# continue to prove terminal quiescence and remove scratch before success.
def adapt_stream(source, name, base, worker_start, asset, old_package, old_prefix, old_hash):
    source = swap(source, f'public final class {name} extends {base} {{',
                  f'public abstract class {name} extends {base} {{\n'
                  f'    private final A3Run a3;\n'
                  f'    protected {name}(A3Run a3) {{ this.a3 = a3; }}')
    source = swap(source, f'private static final String PACKAGE = "{old_package}";',
                  'private static final String PACKAGE = A3Corpora.PACKAGE;')
    source = swap(source, f'    private static final String PREFIX = "{old_prefix}";\n', '')
    source = splice(source, '    @Override public Application newApplication(', '    @Override public void onCreate(',
                    '''    @Override public Application newApplication(ClassLoader loader, String name, Context context)
            throws InstantiationException, IllegalAccessException, ClassNotFoundException {
        Application application = a3.newApplication(this, context);
        scratch = a3.scratch();
        return application;
    }

    @Override public boolean onException(Object object, Throwable error) {
        return a3.onException(object, error) || super.onException(object, error);
    }

''')
    source = swap(source, '    @Override public void onCreate(Bundle args) {\n        ' + worker_start,
                  '    @Override public void onCreate(Bundle args) {\n'
                  '        if (!a3.admitCorpus(this, args)) return;\n        ' + worker_start)
    source = swap(source, f'byte[] bytes = {asset};',
                  'a3.decorateReport(report);\n            byte[] bytes = a3.readCorpus(getContext());')
    source = swap(source, 'open("provenance.json")', 'open(a3.provenanceAsset())')
    source = swap(source, old_hash, 'a3.collectorSha256()')
    source = swap(source, '            scratch.bindRun(identity);',
                  '            scratch.bindRun(identity);\n            a3.afterBind(false);\n            a3.decorateReport(report);')
    return source


def adapt_html(source):
    source = adapt_stream(source, 'SelectedHtmlOracle', 'Instrumentation', 'super.onCreate(args);',
                          'read(getContext().getAssets().open("html-fixtures.json"))',
                          'io.liber.oracle.html.selected', 'liber_html_selected_', 'fileHash(harnessPath)')
    source = swap(source, '!("HTML-SELECTED-01".equals(fixture) || "HTML-LIST-SELECTED-01".equals(fixture))',
                  '!a3.fixtureId().equals(fixture)')
    return swap(source, '.put("asset", "html-fixtures.json")', '.put("asset", a3.asset())')


def adapt_reader(source):
    source = adapt_stream(source, 'SelectedReaderOracle', 'ReaderOracle', 'startInstrumentation(args);',
                          'readAll(getContext().getAssets().open("fixtures-selected.json"))',
                          'io.liber.oracle.replace.selected', 'liber_replace_selected_', 'fileHash(harnessApk)')
    return swap(source, '.put("preferencesPrefix", PREFIX)', '.put("preferencesPrefix", a3.preferencePrefix())')


ADAPT = {FIELD_BODY: adapt_fields, HTML_BODY: adapt_html, READER_BODY: adapt_reader}


def java_config(registry):
    def string(value):
        return json.dumps(value, ensure_ascii=True)

    def enum_name(key):
        return key.replace('-', '_').upper()

    columns = ('component', 'asset', 'provenanceAsset', 'root', 'prefix', 'fixtureId', 'sha256')
    rows = ',\n'.join('    ' + enum_name(key) + '(' + ', '.join(map(string, (key, *(row[c] for c in columns)))) + ')'
                      for key, row in registry['corpora'].items())
    device, webview = registry['device'], registry['webView']
    return f'''package io.liber.oracle.nested;

// Generated from the signed-build registry. Each public entry chooses one constant in its constructor.
enum A3Corpora {{
{rows};

    static final String PACKAGE = {string(registry['package'])};
    static final String TARGET = {string(registry['targetPackage'])};
    static final String FINGERPRINT = {string(device['fingerprint'])};
    static final int USER_UID = {device['user'] * 100000};
    static final String WEBVIEW_PACKAGE = {string(webview['package'])};
    static final String WEBVIEW_VERSION = {string(webview['versionName'])};
    static final long WEBVIEW_VERSION_CODE = {webview['versionCode']}L;
    static final String WEBVIEW_SIGNER = {string(webview['signerSha256'])};

    final String key, component, asset, provenanceAsset, root, prefix, fixtureId, sha256;

    A3Corpora(String key, String component, String asset, String provenanceAsset,
            String root, String prefix, String fixtureId, String sha256) {{
        this.key = key;
        this.component = component;
        this.asset = asset;
        this.provenanceAsset = provenanceAsset;
        this.root = root;
        this.prefix = prefix;
        this.fixtureId = fixtureId;
        this.sha256 = sha256;
    }}
}}
'''.encode('utf-8')


def validate_manifest(source, registry):
    ns = '{http://schemas.android.com/apk/res/android}'
    root = ET.fromstring(source)
    require(root.attrib == {'package': registry['package']}, 'manifest package differs')
    expected = [{ns + 'name': row['component'], ns + 'targetPackage': registry['targetPackage']}
                for row in registry['corpora'].values()]
    require([e.attrib for e in root.findall('instrumentation')] == expected,
            'manifest does not expose precisely the declared fixed components')
    require([e.tag for e in root] == ['uses-sdk', 'application'] + ['instrumentation'] * 10,
            'manifest contains unexpected declarations')
    require(root.find('uses-sdk').attrib == {ns + 'minSdkVersion': '26', ns + 'targetSdkVersion': '35'},
            'manifest SDK contract differs')
    require(len(root.find('application')) == 0, 'harness application cannot declare runtime components')


def fixture_inputs(registry, source_commit, frozen):
    references, field_blobs = {}, {}
    for key, row in registry['corpora'].items():
        require(re.fullmatch(r'[a-z]+(?:-[a-z]+)+', key) and row['asset'] == key + '-fixtures.json'
                and row['provenanceAsset'] == key + '-provenance.json'
                and row['root'] == 'liber-a3-' + key and row['prefix'] == 'liber_a3_' + key.replace('-', '_') + '_',
                'invalid or not isolated corpus namespace: ' + key)
        raw = git(REPO, 'cat-file', 'blob', source_commit + ':' + row['fixture'])
        checkout = (REPO / row['fixture']).read_bytes()
        require(sha(raw) == row['sha256'] and sha(lf(raw)) == row['sha256Lf'] and lf(checkout) == lf(raw),
                'fixture does not match its exact committed bytes: ' + key)
        doc = json.loads(raw)
        require(doc['fixtureId'] == row['fixtureId'] and doc['corpusVersion'] == row['corpusVersion']
                and doc['baselineCommit'] == registry['baselineCommit'] and len(doc['cases']) == row['cases']
                and doc['target']['package'] == registry['targetPackage']
                and doc['target']['apkSha256'] == registry['targetApkSha256'], 'fixture identity differs: ' + key)
        ref_map = {}
        for entry in doc['frozenSources']:
            name = entry['path']
            if name not in references:
                references[name] = (frozen / name).read_bytes()
            content = references[name]
            if row['family'] == 'fields':
                # FIELDS declares Git object IDs, not plain file SHA-1 digests.
                if name not in field_blobs:
                    field_blobs[name] = git(frozen, 'hash-object', name).decode('ascii').strip()
                require(field_blobs[name] == entry['sha1'], 'frozen FIELDS blob differs: ' + name)
            else:
                require(sha(content) == entry['sha256'] and hashlib.sha1(content).hexdigest() == entry['sha1'],
                        'frozen source differs: ' + name)
            ref_map[name] = sha(content)
        if row['family'] == 'html':
            for name in HTML_EXTRA_REFERENCES:
                if name not in references:
                    content = (frozen / name).read_bytes()
                    require(lf(content) == lf(git(frozen, 'cat-file', 'blob', registry['baselineCommit'] + ':' + name)),
                            'additional HTML frozen source differs: ' + name)
                    references[name] = content
                ref_map[name] = sha(references[name])
        yield key, row, raw, checkout, ref_map


def provenance(row, data, sources, references, registry, dex):
    paths = LEGACY_PROVENANCE[row['family']]
    if row['family'] == 'fields':
        return {'schemaVersion': 1, 'fixtureId': row['fixtureId'],
                'corpus': {'asset': row['asset'], **measure(data), 'fixtureId': row['fixtureId'],
                           'corpusVersion': row['corpusVersion']},
                'sources': {Path(p).name: sources[p]['sha256'] for p in paths}}
    return {'baselineCommit': registry['baselineCommit'], 'corpusAssetSha256': sha(data),
            'corpusSha256Lf': sha(lf(data)), 'referenceHashes': references, 'dexSha256': sha(dex),
            'sourceHashes': {p: sources[p]['sha256'] for p in paths},
            'sourceHashesLf': {p: sources[p]['sha256Lf'] for p in paths}}


def describe_dex(text, registry):
    def descriptor(name):
        return 'L' + name.replace('.', '/') + ';'

    def class_body(name):
        marker = f"  Class descriptor  : '{descriptor(name)}'"
        matches = [section for section in re.split(r'^Class #\d+ +-$', text, flags=re.M) if marker in section]
        require(len(matches) == 1, 'DEX class descriptor absent or repeated: ' + name)
        return matches[0]

    def calls(name, method, *needles):
        body = class_body(name)
        pattern = rf'^\w+: +\|\[\w+\] {re.escape(name + "." + method)}:.*\n((?:^\w+:.*\n)+)'
        match = re.search(pattern, body, flags=re.M)
        require(match is not None, 'DEX method body absent: ' + name + '.' + method)
        matched = [line.strip() for line in match[1].splitlines() if any(needle in line for needle in needles)]
        require(all(any(needle in line for line in matched) for needle in needles),
                'DEX method is missing expected operations: ' + name + '.' + method)
        return matched

    wrapper = 'io.liber.oracle.nested.A3Run'
    config = 'io.liber.oracle.nested.A3Corpora'
    scratch = 'io.liber.oracle.nested.StateSessionOracle$ScratchContext'
    bases = {'fields': 'io.liber.oracle.fields.FieldOracle',
             'html': 'io.liber.oracle.nested.SelectedHtmlOracle',
             'reader': 'io.liber.oracle.nested.SelectedReaderOracle'}
    entries = {}
    for key, row in registry['corpora'].items():
        name = row['component']
        base = bases[row['family']]
        body = class_body(name)
        require(re.search(r'Access flags +: .*\(PUBLIC FINAL\)', body) is not None
                and f"Superclass        : '{descriptor(base)}'" in body
                and re.search(r"name +: '<init>'\n +type +: '\(\)V'\n +access +: .*\(PUBLIC CONSTRUCTOR\)", body),
                'DEX fixed entry does not have the expected public constructor: ' + name)
        entries[key] = {'descriptor': descriptor(name), 'base': descriptor(base), 'constructor': calls(
            name, '<init>', f'{descriptor(config)}.{key.replace("-", "_").upper()}:{descriptor(config)}',
            f'{descriptor(base)}.<init>:({descriptor(wrapper)})V')}
    routes = {}
    for family, name in bases.items():
        method = 'bindScratch' if family == 'fields' else 'runSelected'
        report = 'runBody' if family == 'fields' else 'runSelected'
        routes[family] = {
            'newApplication': calls(name, 'newApplication', descriptor(wrapper) + '.newApplication:'),
            'onException': calls(name, 'onException', descriptor(wrapper) + '.onException:'),
            'onCreate': calls(name, 'onCreate', descriptor(wrapper) + '.admitCorpus:'),
            'bind': calls(name, method, descriptor(wrapper) + '.afterBind:'),
            'report': calls(name, report, descriptor(wrapper) + '.decorateReport:'),
        }
    # D8's call consumes both booleans from the last two registers listed. This
    # fixed build shape proves they are both set to true immediately beforehand.
    startup = calls(wrapper, 'newApplication', 'Landroid/os/Build$VERSION;.SDK_INT:I', '#int 36 ',
                    f'{descriptor(config)}.root:', f'{descriptor(config)}.prefix:',
                    'const/4', descriptor(scratch) + '.<init>:(Landroid/content/Context;Ljava/lang/String;Ljava/lang/String;ZZ)V',
                    'Landroid/app/Instrumentation;.newApplication:')
    call = next(line for line in startup if descriptor(scratch) + '.<init>:' in line)
    registers = re.search(r'\{v\d+, v\d+, v\d+, v\d+, (v\d+), (v\d+)\}', call)
    require(registers and all(re.search(rf'const/4 {reg}, #int 1\b', line) for reg, line in
                              zip(registers.groups(), startup[startup.index(call) - 2:startup.index(call)])),
            'DEX scratch constructor does not enable both exact startup guards')
    return {'entries': entries, 'routes': routes, 'sharedBoundary': {
        'newApplication': startup,
        'onException': calls(wrapper, 'onException',
                             descriptor(scratch) + '.handleFirebaseStartupException:(Ljava/lang/Object;Ljava/lang/Throwable;)Z'),
        'afterBind': calls(wrapper, 'afterBind', descriptor(scratch) + '.firebaseStartupReceipt:()Lorg/json/JSONObject;'),
        'providerCandidate': calls(wrapper, 'verifyWebViewCandidate',
                                   'Landroid/webkit/WebView;.getCurrentWebViewPackage:()Landroid/content/pm/PackageInfo;'),
        'providerResourceRead': calls(scratch, 'getResources', 'FirebaseStartupIsolation;.intercept:(ZZ)V'),
    }}


def verify_apk(apk, manifest, dex, assets, registry, java, sdk, output):
    # APK v2+ signing covers the build-receipt asset (which cannot include its own
    # APK hash). The actual final APK hash is recorded separately after verification.
    signature = run(java, '-jar', sdk / 'lib/apksigner.jar', 'verify', '--verbose', '--print-certs', apk)
    (output / 'apksigner.log').write_bytes(signature)
    require(re.search(rb'^Verified using v[23] scheme .*: true\r?$', signature, re.M),
            'APK must cover the receipt with v2 or v3 signing')
    signers = re.findall(rb'^Signer #\d+ certificate SHA-256 digest: ([0-9a-f]{64})\r?$', signature, re.M)
    require(signers == [registry['signerSha256'].encode('ascii')], 'APK signer does not match the reference')
    run(sdk / 'zipalign.exe', '-c', '-p', '4', apk)
    with zipfile.ZipFile(apk) as archive:
        names = archive.namelist()
        require(len(names) == len(set(names)), 'duplicate APK members')
        require([name for name in names if re.fullmatch(r'classes\d*\.dex', name)] == ['classes.dex'],
                'APK does not contain exactly one DEX')
        require({name for name in names if name.startswith('assets/')} == {'assets/' + name for name in assets},
                'APK asset membership differs')
        expected = {'AndroidManifest.xml': manifest, 'classes.dex': dex,
                    **{'assets/' + name: data for name, data in assets.items()}}
        for name, value in expected.items():
            require(archive.read(name) == value, 'signed APK member differs: ' + name)
    decoded = run(sdk / 'aapt.exe', 'dump', 'xmltree', apk, 'AndroidManifest.xml')
    (output / 'manifest.log').write_bytes(decoded)
    text = decoded.decode('utf-8')
    require(re.findall(r'^    A: package="([^"]+)"', text, re.M) == [registry['package']],
            'signed APK package differs')
    blocks = re.split(r'^    E: instrumentation[^\n]*\n', text, flags=re.M)[1:]
    require(len(blocks) == 10, 'signed manifest does not have exactly ten instrumentation declarations')
    for block, row in zip(blocks, registry['corpora'].values()):
        for attr, value in (('name', row['component']), ('targetPackage', registry['targetPackage'])):
            found = re.findall(rf'^      A: android:{attr}\(0x[\da-f]+\)="([^"]+)"', block, re.M)
            require(found == [value], 'signed manifest instrumentation differs: ' + row['component'])


def build(args):
    output = args.output_directory.resolve()
    local = Path(os.environ['LOCALAPPDATA']).resolve()
    require(local in output.parents and REPO not in output.parents, 'build only under external %LOCALAPPDATA%')
    require(not output.exists(), 'use a fresh output directory')
    registry = json.loads((REPO / (TOOL + 'corpora.json')).read_bytes())
    frozen = args.frozen_source.resolve(strict=True)
    android = args.android_sdk.resolve(strict=True)
    sdk = android / 'build-tools/35.0.1'
    android_jar = android / 'platforms/android-35/android.jar'
    java = args.java_home.resolve(strict=True) / 'bin/java.exe'
    javac = java.with_name('javac.exe')
    jar = java.with_name('jar.exe')
    java_version = run(java, '-version')
    javac_version = run(javac, '-version')
    require(re.search(rb'version "17(?:\.|\")', java_version) and re.match(rb'javac 17(?:\.|\s)', javac_version),
            'this collector requires Java and javac 17')
    source_commit = git(REPO, 'rev-parse', 'HEAD').decode('ascii').strip()
    require(git(frozen, 'rev-parse', 'HEAD').decode('ascii').strip() == registry['baselineCommit']
            and not git(frozen, 'status', '--porcelain=v1').strip(), 'frozen checkout must be clean and exactly pinned')
    paths = sorted(set(NEW_INPUTS) | set(LEGACY_JAVA) | {p for group in LEGACY_PROVENANCE.values() for p in group})
    sources = {p: measure((REPO / p).read_bytes()) for p in paths}
    for p in set(paths) - set(NEW_INPUTS) - A3_COMPARISON_INPUTS:
        require(sources[p]['sha256Lf'] == sha(lf(git(REPO, 'cat-file', 'blob', source_commit + ':' + p))),
                'existing source input differs from the recorded checkout revision: ' + p)
    manifest_src = (REPO / MANIFEST).read_bytes()
    validate_manifest(manifest_src, registry)
    require(len(registry['corpora']) == 10, 'exactly ten A3 corpora are required')
    fixtures = list(fixture_inputs(registry, source_commit, frozen))
    output.mkdir(parents=True)
    generated, classes, dex_dir, asset_dir = (output / name for name in ('generated', 'classes', 'dex', 'assets'))
    for directory in (generated, classes, dex_dir, asset_dir):
        directory.mkdir()
    (output / 'java-version.log').write_bytes(java_version + javac_version)
    config = java_config(registry)
    (generated / 'A3Corpora.java').write_bytes(config)
    compile_paths = [generated / 'A3Corpora.java', HERE / 'A3Entries.java', HERE / 'A3Run.java']
    adapted_sources, difference = {}, []
    for path, pin in LEGACY_JAVA.items():
        legacy = REPO / path
        require(sources[path]['sha256Lf'] == pin, 'legacy Java pin differs: ' + path)
        if path not in ADAPT:
            compile_paths.append(legacy)
            continue
        old = lf(legacy.read_bytes()).decode('utf-8')
        new = ADAPT[path](old)
        new_path = generated / legacy.name
        new_path.write_bytes(new.encode('utf-8'))
        adapted_sources[path] = measure(new_path.read_bytes())
        difference.extend(difflib.unified_diff(old.splitlines(True), new.splitlines(True),
                                               fromfile=path, tofile='generated/' + legacy.name))
        compile_paths.append(new_path)
    (output / 'adaptations.diff').write_bytes(''.join(difference).encode('utf-8'))
    run(javac, '-encoding', 'UTF-8', '-source', '8', '-target', '8', '-Xlint:-options',
        '-classpath', android_jar, '-d', classes, *compile_paths)
    jar_path = output / 'classes.jar'
    run(jar, 'cf', jar_path, '-C', classes, '.')
    run(java, '-cp', sdk / 'lib/d8.jar', 'com.android.tools.r8.D8', '--lib', android_jar,
        '--min-api', '26', '--output', dex_dir, jar_path)
    require(sorted(path.name for path in dex_dir.iterdir()) == ['classes.dex'], 'expected one classes.dex')
    dex_path = dex_dir / 'classes.dex'
    dex = dex_path.read_bytes()
    disassembly = run(sdk / 'dexdump.exe', '-d', dex_path)
    (output / 'dexdump.log').write_bytes(disassembly)
    (output / 'dex-proof.json').write_bytes(json_bytes(describe_dex(lf(disassembly).decode('utf-8', errors='replace'), registry)))

    unsigned = output / 'unsigned.apk'
    run(sdk / 'aapt.exe', 'package', '-f', '-M', REPO / MANIFEST, '-I', android_jar, '-F', unsigned)
    with zipfile.ZipFile(unsigned) as archive:
        manifest = archive.read('AndroidManifest.xml')
    receipts, assets = {}, {}
    for key, row, raw, checkout, ref_map in fixtures:
        prov = json_bytes(provenance(row, raw, sources, ref_map, registry, dex))
        assets[row['asset']] = raw
        assets[row['provenanceAsset']] = prov
        receipts[key] = {**row, 'bytes': len(raw), 'checkout': measure(checkout), 'referenceHashes': ref_map,
                         'provenance': {'asset': row['provenanceAsset'], **measure(prov)}}
    receipt = {**registry, 'sourceCommit': source_commit, 'sources': sources, 'adaptedSources': adapted_sources,
               'generatedConfig': measure(config), 'dex': measure(dex), 'manifest': measure(manifest), 'corpora': receipts}
    assets['build-receipt.json'] = json_bytes(receipt)
    (output / 'build-receipt.json').write_bytes(assets['build-receipt.json'])
    with zipfile.ZipFile(unsigned, 'a') as archive:
        archive.writestr('classes.dex', dex)
        for name, data in assets.items():
            (asset_dir / name).write_bytes(data)
            archive.writestr('assets/' + name, data, compress_type=zipfile.ZIP_DEFLATED)
    aligned = output / 'aligned.apk'
    apk = output / 'a3-oracle.apk'
    run(sdk / 'zipalign.exe', '-p', '4', unsigned, aligned)
    run(java, '-jar', sdk / 'lib/apksigner.jar', 'sign', '--ks', args.debug_keystore.resolve(strict=True),
        '--ks-key-alias', 'androiddebugkey', '--ks-pass', 'pass:android', '--key-pass', 'pass:android',
        '--v4-signing-enabled', 'false', '--out', apk, aligned)
    verify_apk(apk, manifest, dex, assets, registry, java, sdk, output)
    require(sources == {p: measure((REPO / p).read_bytes()) for p in paths}
            and source_commit == git(REPO, 'rev-parse', 'HEAD').decode('ascii').strip()
            and all((REPO / row['fixture']).read_bytes() == checkout for _, row, _, checkout, _ in fixtures)
            and all(sha((frozen / p).read_bytes()) == digest for *_, ref_map in fixtures for p, digest in ref_map.items()),
            'source or fixture inputs changed during the build')
    apk_hash = sha(apk.read_bytes())
    (output / 'a3-oracle.apk.sha256').write_bytes(f'{apk_hash}  a3-oracle.apk\n'.encode('ascii'))
    print(f'{apk_hash}  {apk}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ('output-directory', 'java-home', 'android-sdk', 'debug-keystore', 'frozen-source'):
        parser.add_argument('--' + option, required=True, type=Path)
    try:
        build(parser.parse_args())
    except subprocess.CalledProcessError as error:
        parser.exit(1, f"{error}\n{error.output.decode('utf-8', errors='replace')}\n")
    except (OSError, ValueError) as error:
        parser.exit(1, f'{error}\n')


if __name__ == '__main__':
    main()
