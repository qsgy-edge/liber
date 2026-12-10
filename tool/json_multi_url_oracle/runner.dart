import 'dart:async';
import 'dart:convert';
import 'dart:io';

// The SDK's lockfile supplies crypto via Flutter's dependencies.
// ignore: depend_on_referenced_packages
import 'package:crypto/crypto.dart';
import 'package:liber/domain/contracts.dart';
import 'package:liber/source/book_source_pipeline.dart';
import 'package:liber/source/http_source_transport.dart';
import 'package:liber/source/json_source_pipeline.dart';
import 'package:liber/source/native_library.dart';
import 'package:liber/source/source_url_rules.dart';

const _origin = 'http://127.0.0.1:18779';

// Refuse all destinations outside replay before opening a socket. The replay
// only emits 200/404, so transport-level redirects cannot escape this boundary.
class _ReplayTransport extends HttpSourceTransport {
  _ReplayTransport() : super(timeout: const Duration(seconds: 5));

  @override
  Future<SourceHttpResponse> send(SourceHttpRequest request) {
    final uri = request.url;
    if (uri.scheme != 'http' ||
        uri.host != '127.0.0.1' ||
        uri.port != 18779 ||
        uri.userInfo.isNotEmpty) {
      throw StateError('Offline replay refused destination: $uri');
    }
    return super.send(request);
  }
}

Future<Object> _stage(JsonSourcePipeline pipeline, Map fixture) async {
  final id = fixture['id'] as String;
  final bookUrl = Uri.parse('$_origin/$id/book');
  final start = Uri.parse('$_origin${fixture['start']}');
  final book = HtmlBook(url: bookUrl, title: id);
  if (fixture['stage'] == 'toc') {
    final (_, chapters) = await pipeline.tableOfContents(
      SourceBookInfo(
        book: book,
        tocAddress: '$start',
        tocBase: start,
        bookUrl: bookUrl,
        bookOptions: const SourceUrlOptions(),
        bookAddress: '$bookUrl',
        keyword: '',
        page: null,
      ),
    );
    return {
      'chapters': [
        for (var i = 0; i < chapters.length; i++)
          {
            'index': i,
            'title': chapters[i].name,
            'url': '${chapters[i].url}',
            'address': chapters[i].address,
          },
      ],
    };
  }
  if (fixture['stage'] != 'content') {
    throw FormatException('Unknown stage: ${fixture['stage']}');
  }
  final body = await pipeline.chapter(
    SourceChapter(id, start),
    book: book,
    nextChapterUrl: fixture['nextChapterUrl'] as String?,
  );
  return {'text': body.text};
}

class _Replay {
  _Replay(this.server, this.fixture) {
    server.listen((request) {
      final done = _handle(request);
      pending.add(done);
      unawaited(done.whenComplete(() => pending.remove(done)));
    }, onError: (Object error) => errors.add('$error'));
  }
  final HttpServer server;
  final Map fixture;
  final pending = <Future<void>>{};
  final requests = <Map<String, Object?>>[];
  final unmatched = <String>[];
  final sends = <String>[];
  final errors = <String>[];
  int active = 0;
  int peak = 0;

  Future<void> _handle(HttpRequest request) async {
    try {
      final bytes = await request.fold(<int>[], (a, b) => a..addAll(b));
      final body = utf8.decode(bytes);
      final headers = <String, List<String>>{};
      request.headers.forEach((key, values) => headers[key] = List.of(values));
      final path = request.uri.toString();
      final routes = (fixture['routes'] as List).cast<Map>();
      final marker = headers['x-liber-fixture'];
      final route = marker?.length == 1 && marker!.single == fixture['id']
          ? routes
                .where(
                  (entry) =>
                      entry['path'] == path &&
                      (entry['method'] ?? 'GET') == request.method &&
                      (entry['body'] ?? '') == body,
                )
                .singleOrNull
          : null;
      final id = route == null ? path : route['id'] as String;
      final status = route == null ? 404 : 200;
      if (route == null) unmatched.add(id);
      requests.add({
        'id': id,
        'path': path,
        'method': request.method,
        'body': body,
        'headers': headers,
        'status': status,
      });
      active++;
      if (active > peak) peak = active;
      try {
        request.response.statusCode = status;
        request.response.headers.contentType = ContentType.json;
        final response = utf8.encode(jsonEncode(route?['response'] ?? {}));
        request.response.contentLength = response.length;
        request.response.add(response);
        await request.response.close();
        sends.add(id);
      } finally {
        active--;
      }
    } catch (error) {
      errors.add('$error');
      try {
        await request.response.close();
      } catch (_) {
        // The original replay error is already in the report.
      }
    }
  }

  Future<void> close() async {
    await Future.wait(pending.toList()).timeout(const Duration(seconds: 5));
  }
}

Future<Map<String, Object?>> _runCase(Map fixture) async {
  final id = fixture['id'] as String;
  final next = fixture['nextRule'] as String;
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 18779);
  final replay = _Replay(server, fixture);
  final pipeline = JsonSourcePipeline({
    'bookSourceName': id,
    'bookSourceUrl': '$_origin/$id',
    'header': jsonEncode({'X-Liber-Fixture': id}),
    'ruleToc': {
      'chapterList': r'$.chapters',
      'chapterName': r'$.title',
      'chapterUrl': r'$.url',
      'nextTocUrl': next,
    },
    'ruleContent': {'content': r'$.body', 'nextContentUrl': next},
  }, _ReplayTransport());
  Object? value;
  Object? error;
  try {
    value = await _stage(pipeline, fixture);
    await replay.close();
  } catch (caught) {
    error = caught;
  } finally {
    pipeline.cancel();
    await server.close(force: true);
  }
  return {
    'id': id,
    'outcome': error == null ? 'ok' : 'failure',
    'category': error == null
        ? null
        : error is StateError && error.message == 'TOC page cycle'
        ? 'page-cycle'
        : 'stage-error',
    'value': value,
    'error': error?.toString(),
    'requests': replay.requests,
    'sendOrder': replay.sends,
    'inFlightPeak': replay.peak,
    'unmatchedRequests': replay.unmatched,
    'terminal': replay.errors.isEmpty && replay.pending.isEmpty,
    'serverErrors': replay.errors,
  };
}

Future<void> main(List<String> args) async {
  const platformOption = '--platform=';
  const platforms = {'windows', 'linux', 'android'};
  final platform = Platform.operatingSystem;
  final positional = <String>[];
  String? expectedPlatform;
  for (final arg in args) {
    if (arg.startsWith(platformOption) && expectedPlatform == null) {
      expectedPlatform = arg.substring(platformOption.length);
    } else if (arg.startsWith('--')) {
      stderr.writeln('Unknown or repeated option: $arg');
      exitCode = 64;
      return;
    } else {
      positional.add(arg);
    }
  }
  if (positional.length != 3 ||
      !platforms.contains(platform) ||
      (expectedPlatform != null && expectedPlatform != platform)) {
    stderr.writeln(
      'Usage: runner.dart [--platform=windows|linux|android] '
      '<FJS library> <fixtures.json> <output.json> '
      '(--platform must match the running platform: $platform)',
    );
    exitCode = 64;
    return;
  }
  final output = <String, Object?>{'schemaVersion': 1, 'platform': platform};
  final cases = <Map<String, Object?>>[];
  var bridgeClosed = false;
  try {
    final bytes = await File(positional[1]).readAsBytes();
    final corpus = jsonDecode(utf8.decode(bytes)) as Map;
    if (bytes.contains(13) ||
        corpus['schemaVersion'] != 1 ||
        corpus['fixtureId'] != 'JSON-MULTI-URL-01' ||
        corpus['origin'] != _origin) {
      throw const FormatException('Unsupported corpus identity, EOL or origin');
    }
    final library = File(positional[0]).absolute;
    output.addAll({
      'fixtureId': corpus['fixtureId'],
      'corpusSha256': sha256.convert(bytes).toString(),
      'fjsSha256': sha256.convert(await library.readAsBytes()).toString(),
    });
    try {
      await NativeLibrary.initialize(libraryPath: library.path);
      for (final fixture in (corpus['cases'] as List).cast<Map>()) {
        final result = await _runCase(fixture);
        cases.add(result);
        stdout.writeln('${fixture['id']}: ${result['outcome']}');
      }
    } finally {
      NativeLibrary.dispose();
      bridgeClosed = true;
    }
  } catch (error, stack) {
    output['infrastructureErrors'] = ['$error'];
    stderr.writeln('$error\n$stack');
    exitCode = 2;
  }
  output['cases'] = cases;
  output['cleanup'] = {
    'ok':
        bridgeClosed &&
        !output.containsKey('infrastructureErrors') &&
        cases.every((row) => row['terminal'] == true),
    'nativeBridgeDisposed': bridgeClosed,
    'persistentStore': 'not-opened',
  };
  await File(
    positional[2],
  ).writeAsString('${const JsonEncoder.withIndent('  ').convert(output)}\n');
}
