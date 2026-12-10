"""Admission for native A3 reports; executed by the host batch verifier only."""


def check_html(legacy, normalize, require, fixture, report, profile, artifact, private_root):
    isolation = report['isolation']
    actual_root = private_root + '/' + profile['scratchRoot']
    require(isolation['scratchRoot'] == actual_root
            and isolation['preferenceProbe']['name'] == profile['preferencePrefix'] + 'html_probe',
            'HTML scratch belongs to another component')
    copy = normalize(report, actual_root, profile['preferencePrefix'],
                     private_root + '/cache/liber-html-selected', 'liber_html_selected_')
    for key in ('a3', 'firebaseStartupContainment', 'webViewProvider'):
        copy.pop(key)
    copy['fingerprint'] = legacy.FINGERPRINT
    copy['corpus']['asset'] = 'html-fixtures.json'
    copy['identity']['harnessPackage'] = legacy.PACKAGE
    legacy.validate_observation(fixture, copy, {
        'corpusBytes': artifact['bytes'], 'corpusSha256': artifact['sha256'],
        'provenanceSha256': artifact['provenanceSha256'], 'provenance': artifact['provenance'],
        'harnessApkSha256': artifact['apkSha256'],
    })


def check_reader(legacy, normalize, require, fixture, report, profile, artifact, private_root):
    isolation = report['isolation']
    root = private_root + '/' + profile['scratchRoot']
    prefix = profile['preferencePrefix']
    require(isolation['scratchRoot'] == root and isolation['preferencesPrefix'] == prefix,
            'Reader scratch belongs to another component')
    copy = normalize(report, root, prefix, private_root + '/cache/liber-replace-selected',
                     'liber_replace_selected_')
    copy['identity']['harnessPackage'] = 'io.liber.oracle.replace.selected'
    copy['fingerprint'] = legacy.SELECTED_FINGERPRINT
    provenance = artifact['provenance']
    binding = {k: provenance[k] for k in ('sourceHashes', 'sourceHashesLf', 'referenceHashes',
                                          'corpusAssetSha256', 'corpusSha256Lf', 'dexSha256')}
    binding.update(harnessApkSha256=artifact['apkSha256'], provenanceAssetSha256=artifact['provenanceSha256'])
    legacy.check_selected_report(fixture, copy, binding)