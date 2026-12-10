import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:pointycastle/digests/sha256.dart';

typedef _Json = Map<String, Object?>;

const _fixtureId = 'JSON-MULTI-URL-01';
const _origin = 'http://127.0.0.1:18779';
const _baselineCommit = 'a7d37f1707a70a459ad708f4fe79341d1e42d716';
const _targetPackage = 'com.legado.app.debug';
const _targetApkSha256 =
    '593cc00c7d588e78cc32775d85aeb4d05957c6fd56f4ba942096753e8a5283b5';
const _fixtureHeader = 'x-liber-fixture';
const _cycleError = 'Bad state: TOC page cycle';

final _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');
final _httpToken = RegExp(r"^[!#$%&'*+.^_`|~0-9A-Za-z-]+$");

Never _invalid(String path, String reason) =>
    throw FormatException('$path: $reason');

void _require(bool ok, String path, String reason) {
  if (!ok) _invalid(path, reason);
}

_Json _object(Object? value, String path) => switch (value) {
  Map<String, Object?> value => value,
  _ => _invalid(path, 'expected an object'),
};

List<Object?> _list(Object? value, String path) => switch (value) {
  List<Object?> value => value,
  _ => _invalid(path, 'expected an array'),
};

String _string(Object? value, String path, {bool empty = false}) =>
    switch (value) {
      String value when empty || value.trim().isNotEmpty => value,
      _ => _invalid(
        path,
        empty ? 'expected a string' : 'expected a nonblank string',
      ),
    };

List<String> _strings(Object? value, String path, {bool empty = false}) {
  final list = _list(value, path);
  return [
    for (var i = 0; i < list.length; i++)
      _string(list[i], '$path[$i]', empty: empty),
  ];
}

int _integer(Object? value, String path, {int min = 0, int? max}) =>
    switch (value) {
      int value when value >= min && (max == null || value <= max) => value,
      _ => _invalid(
        path,
        'expected an integer >= $min${max == null ? '' : ' and <= $max'}',
      ),
    };

bool _boolean(Object? value, String path) => switch (value) {
  bool value => value,
  _ => _invalid(path, 'expected a boolean'),
};

String _hash(Object? value, String path) {
  final hash = _string(value, path);
  _require(_sha256Pattern.hasMatch(hash), path, 'expected a lowercase SHA-256');
  return hash;
}

String _sha256(Uint8List bytes) => SHA256Digest()
    .process(bytes)
    .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
    .join();

({String hash, _Json data}) _readArtifact(String filename, String label) {
  final bytes = File(filename).readAsBytesSync();
  try {
    return (
      hash: _sha256(bytes),
      data: _object(jsonDecode(utf8.decode(bytes)), label),
    );
  } on FormatException catch (error) {
    _invalid(label, error.message);
  }
}

bool _equal(Object? left, Object? right) {
  if (left is Map && right is Map) {
    return left.length == right.length &&
        left.keys.every(
          (key) => right.containsKey(key) && _equal(left[key], right[key]),
        );
  }
  if (left is List && right is List) {
    return left.length == right.length &&
        left.indexed.every((entry) => _equal(entry.$2, right[entry.$1]));
  }
  return left.runtimeType == right.runtimeType && left == right;
}

void _pin(_Json object, String key, Object? expected, String path) {
  final observed = object[key];
  if (!_equal(expected, observed) || !object.containsKey(key)) {
    _invalid(
      '$path.$key',
      'expected ${jsonEncode(expected)}, observed ${jsonEncode(observed)}',
    );
  }
}

void _identity(_Json root, String path) {
  _pin(root, 'schemaVersion', 1, path);
  _pin(root, 'fixtureId', _fixtureId, path);
}

void _referencePins(_Json root, String path) {
  _pin(root, 'baselineCommit', _baselineCommit, path);
  _pin(root, 'targetPackage', _targetPackage, path);
  _pin(root, 'targetApkSha256', _targetApkSha256, path);
}

String _routePath(Object? value, String label) {
  final path = _string(value, label);
  _require(
    path.startsWith('/') &&
        !path.startsWith('//') &&
        !path.contains('#') &&
        !path.contains('\\'),
    label,
    'expected an origin-relative path',
  );
  return path;
}

String _method(Object? value, String path) {
  final method = _string(value, path);
  _require(_httpToken.hasMatch(method), path, 'expected an HTTP method token');
  return method;
}

typedef _Route = ({String path, String method, String body, _Json response});

typedef _Case = ({
  String id,
  String stage,
  List<String> expectedRequests,
  List<String> cohort,
  bool cycle,
  Map<String, _Route> routes,
});

List<_Case> _validateCorpus(_Json corpus) {
  _identity(corpus, 'fixtures');
  _pin(corpus, 'baselineCommit', _baselineCommit, 'fixtures');
  _pin(corpus, 'origin', _origin, 'fixtures');
  final target = _object(corpus['target'], 'fixtures.target');
  _pin(target, 'package', _targetPackage, 'fixtures.target');
  _pin(target, 'apkSha256', _targetApkSha256, 'fixtures.target');

  final cases = _list(corpus['cases'], 'fixtures.cases');
  _require(cases.isNotEmpty, 'fixtures.cases', 'expected at least one case');
  final ids = <String>{};
  final result = <_Case>[];
  for (final (i, raw) in cases.indexed) {
    final path = 'fixtures.cases[$i]';
    final fixture = _object(raw, path);
    final id = _string(fixture['id'], '$path.id');
    _require(ids.add(id), '$path.id', 'duplicate case $id');
    final stage = _string(fixture['stage'], '$path.stage');
    _require(
      stage == 'toc' || stage == 'content',
      '$path.stage',
      'expected toc or content',
    );
    final start = _routePath(fixture['start'], '$path.start');
    final nextRule = _string(fixture['nextRule'], '$path.nextRule');
    if (fixture.containsKey('nextChapterUrl')) {
      final url = Uri.tryParse(
        _string(fixture['nextChapterUrl'], '$path.nextChapterUrl'),
      );
      _require(
        stage == 'content' && url != null && url.isAbsolute && url.hasAuthority,
        '$path.nextChapterUrl',
        'expected an absolute content guard URL',
      );
    }
    final routes = <String, _Route>{};
    final selectors = <(String, String, String)>{};
    for (final (j, rawRoute) in _list(
      fixture['routes'],
      '$path.routes',
    ).indexed) {
      final routePath = '$path.routes[$j]';
      final route = _object(rawRoute, routePath);
      final routeId = _string(route['id'], '$routePath.id');
      _require(
        !routes.containsKey(routeId),
        '$routePath.id',
        'duplicate route $routeId',
      );
      final url = _routePath(route['path'], '$routePath.path');
      final method = route.containsKey('method')
          ? _method(route['method'], '$routePath.method')
          : 'GET';
      final body = route.containsKey('body')
          ? _string(route['body'], '$routePath.body', empty: true)
          : '';
      _require(
        selectors.add((url, method, body)),
        routePath,
        'duplicate path/method/body selector',
      );
      routes[routeId] = (
        path: url,
        method: method,
        body: body,
        response: _object(route['response'], '$routePath.response'),
      );
    }
    final expected = _strings(
      fixture['expectedRequests'],
      '$path.expectedRequests',
    );
    _require(
      expected.isNotEmpty && expected.every(routes.containsKey),
      '$path.expectedRequests',
      'expected a nonempty sequence of declared route IDs',
    );
    _require(
      routes[expected.first]!.path == start,
      '$path.start',
      'must match the first expected route',
    );
    final cohort = fixture.containsKey('cohort')
        ? _strings(fixture['cohort'], '$path.cohort')
        : const <String>[];
    if (fixture.containsKey('cohort')) {
      _require(
        cohort.length >= 2 &&
            cohort.toSet().length == cohort.length &&
            cohort.length < expected.length &&
            _equal(expected.sublist(expected.length - cohort.length), cohort),
        '$path.cohort',
        'must be the unique multi-member tail of expectedRequests, in declared order',
      );
    }
    final requestCounts = _counts(expected);
    if (requestCounts.length != expected.length) {
      final repeated = requestCounts.entries.where((entry) => entry.value > 1);
      _require(
        id == 'content-declared-self' &&
            expected.length == cohort.length + 1 &&
            repeated.length == 1 &&
            repeated.single.key == expected.first &&
            repeated.single.value == 2 &&
            cohort.contains(expected.first),
        '$path.expectedRequests',
        'only the content-declared-self prime route may repeat in its cohort',
      );
    }
    final cycle = fixture.containsKey('cycle');
    if (cycle) {
      _pin(fixture, 'cycle', true, path);
      // Only this simple two-page fixture is approved for cycle refusal. Check
      // the actual links, not just the flag or an error containing "cycle".
      _require(
        stage == 'toc' &&
            cohort.isEmpty &&
            nextRule == r'$.next[*]' &&
            expected.length == 2 &&
            expected[0] != expected[1],
        '$path.cycle',
        'expected a two-page sequential TOC cycle',
      );
      final first = routes[expected[0]]!;
      final second = routes[expected[1]]!;
      bool linksTo(_Route from, _Route to) {
        final next = from.response['next'];
        return next is List &&
            next.length == 1 &&
            next.single is String &&
            Uri.parse('$_origin${from.path}').resolve(next.single as String) ==
                Uri.parse('$_origin${to.path}');
      }

      _require(
        first.path != second.path &&
            linksTo(first, second) &&
            linksTo(second, first),
        '$path.cycle',
        'expected the two routes to link A -> B -> A',
      );
    }
    result.add((
      id: id,
      stage: stage,
      expectedRequests: expected,
      cohort: cohort,
      cycle: cycle,
      routes: routes,
    ));
  }
  return result;
}

void _validateManifest(
  _Json manifest,
  List<_Case> cases, {
  required String corpusHash,
  required String goldenHash,
}) {
  const path = 'manifest';
  _identity(manifest, path);
  _referencePins(manifest, path);
  _pin(manifest, 'corpusSha256', corpusHash, path);
  _pin(manifest, 'goldenSha256', goldenHash, path);
  _hash(manifest['harnessApkSha256'], '$path.harnessApkSha256');
  _string(manifest['fingerprint'], '$path.fingerprint');

  final sources = _object(manifest['harnessSources'], '$path.harnessSources');
  _require(
    const {
      'tool/nested_oracle/AndroidManifest.xml',
      'tool/nested_oracle/HostRuntimeInit.java',
      'tool/nested_oracle/NestedOracle.java',
      'tool/nested_oracle/SelectedJsonMultiUrlOracle.java',
      'tool/nested_oracle/ShortcutStartupGuard.java',
      'tool/nested_oracle/StateSessionOracle.java',
      'tool/nested_oracle/build.ps1',
      'tool/json_multi_url_oracle/capture.py',
    }.every(sources.containsKey),
    '$path.harnessSources',
    'missing collector or promotion source pins',
  );
  final root = Directory.current.resolveSymbolicLinksSync();
  for (final entry in sources.entries) {
    final name = entry.key;
    final label = '$path.harnessSources[$name]';
    _require(
      !name.contains('\\') &&
          !name.contains(':') &&
          name
              .split('/')
              .every((part) => part.isNotEmpty && part != '.' && part != '..'),
      label,
      'expected a repository-relative path',
    );
    final expected = _hash(entry.value, label);
    final file = File(p.join(root, name));
    _require(
      p.isWithin(root, file.resolveSymbolicLinksSync()),
      label,
      'source resolves outside the repository',
    );
    final actual = _sha256(file.readAsBytesSync());
    _require(actual == expected, label, 'expected $expected, observed $actual');
  }

  // The raw capture files are not CLI inputs. These pins are capture-script
  // attestations, unlike the corpus, golden and current files checked above.
  final positive = _list(
    manifest['positiveCaptureSha256'],
    '$path.positiveCaptureSha256',
  );
  _require(
    positive.length == 2,
    '$path.positiveCaptureSha256',
    'expected two raw capture pins',
  );
  final positiveHashes = [
    for (final (i, hash) in positive.indexed)
      _hash(hash, '$path.positiveCaptureSha256[$i]'),
  ];
  _require(
    positiveHashes.toSet().length == 2,
    '$path.positiveCaptureSha256',
    'captures must be distinct',
  );
  final negative = _object(manifest['negative'], '$path.negative');
  final negativeHash = _hash(
    negative['captureSha256'],
    '$path.negative.captureSha256',
  );
  _require(
    !positiveHashes.contains(negativeHash),
    '$path.negative.captureSha256',
    'must differ from both positives',
  );
  _pin(negative, 'promotable', false, '$path.negative');
  final drop = _string(negative['drop'], '$path.negative.drop');
  _require(
    cases
            .expand((fixture) => fixture.expectedRequests)
            .where((id) => id == drop)
            .length ==
        1,
    '$path.negative.drop',
    'must identify one expected route',
  );
  _pin(negative, 'unmatchedRequests', [drop], '$path.negative');
}

List<_Json> _validateReport(
  _Json report,
  List<_Case> cases, {
  required String corpusHash,
  _Json? referenceManifest,
}) {
  // Input role comes from the CLI slot, not from the platform: the product can
  // run on Android too. Only a golden is bound to a reference manifest.
  final path = referenceManifest == null ? 'destination' : 'golden';
  _identity(report, path);
  _pin(report, 'corpusSha256', corpusHash, path);
  if (referenceManifest != null) {
    _pin(report, 'platform', 'android', path);
    _pin(report, 'promotable', true, path);
    // The promoted projection may omit these raw-capture fields; if present,
    // they must not contradict its positive, completed role.
    for (final (key, value) in [
      ('completed', true),
      ('drop', null),
      ('fatal', null),
    ]) {
      if (report.containsKey(key)) _pin(report, key, value, path);
    }
    _referencePins(report, path);
    _pin(
      report,
      'harnessApkSha256',
      referenceManifest['harnessApkSha256'],
      path,
    );
    _pin(report, 'fingerprint', referenceManifest['fingerprint'], path);
    final minThreads = cases.fold(
      1,
      (min, fixture) =>
          fixture.cohort.length > min ? fixture.cohort.length : min,
    );
    _integer(report['threadCount'], '$path.threadCount', min: minThreads);
  } else {
    _require(
      const {'windows', 'linux', 'android'}.contains(report['platform']),
      '$path.platform',
      'expected windows, linux or android',
    );
    _hash(report['fjsSha256'], '$path.fjsSha256');
    for (final key in [
      'baselineCommit',
      'targetPackage',
      'targetApkSha256',
      'harnessApkSha256',
      'fingerprint',
      'promotable',
      'completed',
      'fatal',
      'drop',
      'threadCount',
    ]) {
      _require(!report.containsKey(key), '$path.$key', 'reference-only field');
    }
  }
  final cleanup = _object(report['cleanup'], '$path.cleanup');
  _boolean(cleanup['ok'], '$path.cleanup.ok');
  _infrastructureErrors(report, path);

  final rows = _list(report['cases'], '$path.cases');
  _require(
    rows.length == cases.length,
    '$path.cases.length',
    'expected ${cases.length}, observed ${rows.length}',
  );
  return [
    for (final (i, row) in rows.indexed)
      _validateRow(row, cases[i], '$path.cases[$i]'),
  ];
}

List<String> _infrastructureErrors(_Json row, String path) =>
    row.containsKey('infrastructureErrors')
    ? _strings(row['infrastructureErrors'], '$path.infrastructureErrors')
    : const [];

_Json _validateRow(Object? raw, _Case fixture, String path) {
  final row = _object(raw, path);
  _pin(row, 'id', fixture.id, path);
  final outcome = _string(row['outcome'], '$path.outcome');
  if (outcome == 'ok') {
    _pin(row, 'category', null, path);
    _pin(row, 'error', null, path);
    final value = _object(row['value'], '$path.value');
    if (fixture.stage == 'toc') {
      final chapters = _list(value['chapters'], '$path.value.chapters');
      for (final (i, rawChapter) in chapters.indexed) {
        final chapterPath = '$path.value.chapters[$i]';
        final chapter = _object(rawChapter, chapterPath);
        _integer(chapter['index'], '$chapterPath.index');
        for (final key in ['title', 'url', 'address']) {
          _string(chapter[key], '$chapterPath.$key', empty: true);
        }
      }
    } else {
      _string(value['text'], '$path.value.text', empty: true);
    }
  } else {
    _require(outcome == 'failure', '$path.outcome', 'expected ok or failure');
    _require(
      row['category'] == 'page-cycle' || row['category'] == 'stage-error',
      '$path.category',
      'expected page-cycle or stage-error',
    );
    _pin(row, 'value', null, path);
    _string(row['error'], '$path.error');
  }
  for (final (i, rawRequest) in _list(
    row['requests'],
    '$path.requests',
  ).indexed) {
    final requestPath = '$path.requests[$i]';
    final request = _object(rawRequest, requestPath);
    _string(request['id'], '$requestPath.id');
    _string(request['path'], '$requestPath.path');
    _method(request['method'], '$requestPath.method');
    _string(request['body'], '$requestPath.body', empty: true);
    _integer(request['status'], '$requestPath.status', min: 100, max: 599);
    final headers = _object(request['headers'], '$requestPath.headers');
    for (final entry in headers.entries) {
      final name = entry.key;
      _require(
        _httpToken.hasMatch(name) && name == name.toLowerCase(),
        '$requestPath.headers',
        'expected lowercase header names',
      );
      _strings(entry.value, '$requestPath.headers.$name', empty: true);
    }
  }
  _strings(row['sendOrder'], '$path.sendOrder');
  _integer(row['inFlightPeak'], '$path.inFlightPeak');
  _strings(row['unmatchedRequests'], '$path.unmatchedRequests');
  _boolean(row['terminal'], '$path.terminal');
  _infrastructureErrors(row, path);
  if (row.containsKey('infrastructureError')) {
    _string(row['infrastructureError'], '$path.infrastructureError');
  }
  if (row.containsKey('serverErrors')) {
    _strings(row['serverErrors'], '$path.serverErrors');
  }
  return row;
}

class _Differences {
  final items = <_Json>[];

  void add(String path, Object? frozen, Object? liber) {
    if (!_equal(frozen, liber)) {
      items.add({'path': path, 'frozen': frozen, 'liber': liber});
    }
  }

  void value(String path, Object? frozen, Object? liber) {
    if (frozen is _Json && liber is _Json) {
      for (final key in {...frozen.keys, ...liber.keys}) {
        if (!frozen.containsKey(key) || !liber.containsKey(key)) {
          // An absent field must differ even from an explicitly null field.
          add(
            '$path.$key',
            frozen.containsKey(key) ? {key: frozen[key]} : <String, Object?>{},
            liber.containsKey(key) ? {key: liber[key]} : <String, Object?>{},
          );
        } else {
          value('$path.$key', frozen[key], liber[key]);
        }
      }
    } else if (frozen is List && liber is List) {
      add('$path.length', frozen.length, liber.length);
      for (var i = 0; i < frozen.length || i < liber.length; i++) {
        value(
          '$path[$i]',
          i < frozen.length ? frozen[i] : null,
          i < liber.length ? liber[i] : null,
        );
      }
    } else {
      add(path, frozen, liber);
    }
  }
}

List<_Json> _requests(_Json row) => (row['requests'] as List).cast<_Json>();

List<String> _arrivals(_Json row) => [
  for (final request in _requests(row)) request['id'] as String,
];

Map<String, int> _counts(List<String> ids) {
  final counts = <String, int>{};
  for (final id in ids) {
    counts.update(id, (count) => count + 1, ifAbsent: () => 1);
  }
  return counts;
}

void _orderDifferences(
  _Differences differences,
  String path,
  _Case fixture,
  List<String> actual, {
  required bool allowCohortPermutation,
}) {
  final expected = fixture.expectedRequests;
  final collection = path == 'requests.arrivalOrder' ? 'requests' : path;
  differences.add('$collection.length', expected.length, actual.length);
  differences.add('$collection.countById', _counts(expected), _counts(actual));
  if (allowCohortPermutation &&
      fixture.cohort.isNotEmpty &&
      expected.length == actual.length) {
    // Check the prefix by position, even when the root is also a cohort
    // member. A later request to that route cannot stand in for the seed.
    final tail = expected.length - fixture.cohort.length;
    if (_equal(expected.sublist(0, tail), actual.sublist(0, tail)) &&
        _equal(_counts(fixture.cohort), _counts(actual.sublist(tail)))) {
      return;
    }
  }
  differences.add(path, expected, actual);
}

_Differences _traceDifferences(
  _Case fixture,
  _Json row, {
  required bool canonicalArrivals,
}) {
  final d = _Differences();
  d.add('terminal', true, row['terminal']);
  d.add('unmatchedRequests', const <String>[], row['unmatchedRequests']);
  d.add('infrastructureError', null, row['infrastructureError']);
  d.add(
    'serverErrors',
    const <String>[],
    row['serverErrors'] ?? const <String>[],
  );
  d.add(
    'infrastructureErrors',
    const <String>[],
    row['infrastructureErrors'] ?? const <String>[],
  );
  _orderDifferences(
    d,
    'requests.arrivalOrder',
    fixture,
    _arrivals(row),
    allowCohortPermutation: !canonicalArrivals,
  );
  _orderDifferences(
    d,
    'sendOrder',
    fixture,
    (row['sendOrder'] as List).cast<String>(),
    allowCohortPermutation: true,
  );
  for (final (i, request) in _requests(row).indexed) {
    final path = 'requests[$i]';
    d.add('$path.status', 200, request['status']);
    final headers = request['headers'] as _Json;
    d.add('$path.headers.$_fixtureHeader', [
      fixture.id,
    ], headers[_fixtureHeader]);
    final route = fixture.routes[request['id']];
    if (route != null) {
      d.add('$path.path', route.path, request['path']);
      d.add('$path.method', route.method, request['method']);
      d.add('$path.body', route.body, request['body']);
    }
  }
  final peak = row['inFlightPeak'] as int;
  if (fixture.cohort.isEmpty) {
    d.add('inFlightPeak', 1, peak);
  } else if (peak < 1 || peak > fixture.cohort.length) {
    d.add('inFlightPeak', {
      'minimum': 1,
      'maximum': fixture.cohort.length,
    }, peak);
  }
  return d;
}

_Differences _runDifferences(_Json row) {
  final d = _Differences();
  d.add('cleanup.ok', true, (row['cleanup'] as _Json)['ok']);
  d.add(
    'infrastructureErrors',
    const <String>[],
    row['infrastructureErrors'] ?? const <String>[],
  );
  return d;
}

void _validateGolden(_Json golden, List<_Case> cases, List<_Json> rows) {
  final run = _runDifferences(golden);
  _require(run.items.isEmpty, 'golden', jsonEncode(run.items));
  for (final (i, fixture) in cases.indexed) {
    final row = rows[i];
    final path = 'golden.cases[$i] (${fixture.id})';
    _pin(row, 'outcome', 'ok', path);
    final trace = _traceDifferences(fixture, row, canonicalArrivals: true);
    _require(trace.items.isEmpty, path, jsonEncode(trace.items));
    if (fixture.cohort.isNotEmpty) {
      // The Android replay holds the whole cohort, then flushes its responses
      // in reverse. The promoted golden must retain that measured evidence.
      final prefixLength =
          fixture.expectedRequests.length - fixture.cohort.length;
      _pin(row, 'sendOrder', [
        ...fixture.expectedRequests.take(prefixLength),
        ...fixture.cohort.reversed,
      ], path);
      _pin(row, 'inFlightPeak', fixture.cohort.length, path);
    }
    if (fixture.cycle) {
      final chapters = (row['value'] as _Json)['chapters'] as List;
      _require(
        chapters.isNotEmpty,
        '$path.value.chapters',
        'cycle reference must publish chapters',
      );
    }
  }
}

_Json _compareCase(_Case fixture, _Json frozen, _Json liber) {
  final trace = _traceDifferences(fixture, liber, canonicalArrivals: false);
  final values = _Differences();
  for (final key in ['outcome', 'category', 'error', 'value']) {
    values.value(key, frozen[key], liber[key]);
  }
  final cycle =
      fixture.cycle &&
      trace.items.isEmpty &&
      liber['outcome'] == 'failure' &&
      liber['category'] == 'page-cycle' &&
      liber['error'] == _cycleError;
  final schedule = _Differences();
  if (fixture.cohort.isNotEmpty && trace.items.isEmpty) {
    schedule.add('requests.arrivalOrder', _arrivals(frozen), _arrivals(liber));
    schedule.add('sendOrder', frozen['sendOrder'], liber['sendOrder']);
    schedule.add('inFlightPeak', frozen['inFlightPeak'], liber['inFlightPeak']);
  }
  final fail = trace.items.isNotEmpty || (values.items.isNotEmpty && !cycle);
  final names = <String>[
    if (!fail && schedule.items.isNotEmpty) 'page-list-scheduling',
    if (cycle) 'sequential-cycle-refusal',
  ];
  return {
    'id': fixture.id,
    'stage': fixture.stage,
    'status': fail
        ? 'fail'
        : names.isNotEmpty
        ? 'notCompared'
        : 'pass',
    'names': names,
    'differences': [...trace.items, ...values.items, ...schedule.items],
    if (fail || names.isNotEmpty) ...{
      'frozenTrace': frozen,
      'liberTrace': liber,
    },
  };
}

void main(List<String> args) {
  if (args.length != 5) {
    stderr.writeln(
      'Usage: dart run tool/json_multi_url_oracle/compare.dart '
      '<fixtures.json> <golden.json> <manifest.json> <destination.json> <report.json>',
    );
    exitCode = 2;
    return;
  }
  try {
    final corpus = _readArtifact(args[0], 'fixtures');
    final golden = _readArtifact(args[1], 'golden');
    final manifest = _readArtifact(args[2], 'manifest');
    final destination = _readArtifact(args[3], 'destination');
    final cases = _validateCorpus(corpus.data);
    _validateManifest(
      manifest.data,
      cases,
      corpusHash: corpus.hash,
      goldenHash: golden.hash,
    );
    final frozenRows = _validateReport(
      golden.data,
      cases,
      corpusHash: corpus.hash,
      referenceManifest: manifest.data,
    );
    _validateGolden(golden.data, cases, frozenRows);
    final liberRows = _validateReport(
      destination.data,
      cases,
      corpusHash: corpus.hash,
    );
    final rows = [
      for (final (i, fixture) in cases.indexed)
        _compareCase(fixture, frozenRows[i], liberRows[i]),
    ];
    final run = _runDifferences(destination.data);
    final counts = {
      for (final status in ['pass', 'notCompared', 'fail'])
        status: rows.where((row) => row['status'] == status).length,
    };
    final fail = counts['fail']! > 0 || run.items.isNotEmpty;
    final report = <String, Object?>{
      'schemaVersion': 1,
      'fixtureId': _fixtureId,
      'baselineCommit': _baselineCommit,
      'corpusSha256': corpus.hash,
      'goldenSha256': golden.hash,
      'manifestSha256': manifest.hash,
      'destinationPlatform': destination.data['platform'],
      'destinationSha256': destination.hash,
      if (destination.data['platform'] == 'windows')
        'windowsSha256': destination.hash,
      'fjsSha256': destination.data['fjsSha256'],
      'comparisonBoundary': {
        'headers':
            'Only $_fixtureHeader is set by the Book Source. Other request headers '
            'are HTTP client defaults or transport/framing metadata (e.g. User-Agent, '
            'Host, Content-Length, Accept-Encoding and Connection); Android OkHttp and '
            'Liber dart:io need not emit them identically. Raw headers are retained in traces.',
        'scheduling':
            'Golden requests are canonicalized only within the declared cohort tail; '
            'Android raw arrivals are in the two raw positive captures. sendOrder and '
            'inFlightPeak are measured at replay; client dispatch has no independent probe. '
            'No cohort membership, count, prefix or stage value is exempt.',
        'externalPins':
            'Android APKs, raw captures and the destination FJS library are not CLI inputs. '
            'Their hashes are recorded pins, not rehashed here.',
      },
      'status': fail
          ? 'fail'
          : counts['notCompared']! > 0
          ? 'notCompared'
          : 'pass',
      'counts': counts,
      'cases': rows,
      'differences': run.items,
      if (run.items.isNotEmpty) ...{
        'frozenRun': golden.data,
        'liberRun': destination.data,
      },
    };
    File(args[4]).writeAsStringSync(
      '${const JsonEncoder.withIndent('  ').convert(report)}\n',
    );
    stdout.writeln('${report['status']}: ${jsonEncode(counts)}');
    exitCode = fail ? 1 : 0;
  } on FormatException catch (error) {
    stderr.writeln('Invalid artifact: ${error.message}');
    exitCode = 2;
  } on FileSystemException catch (error) {
    stderr.writeln('Artifact I/O: $error');
    exitCode = 2;
  }
}
