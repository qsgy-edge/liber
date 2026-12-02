import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:liber/main.dart';
import 'package:liber/source/http_source_transport.dart';
import 'package:liber/source/json_source_pipeline.dart';
import 'package:liber/source/native_library.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(installApplicationBindings);
  tearDownAll(NativeLibrary.dispose);

  testWidgets(
    'Linux WebKitGTK structured webJs reaches the product JSON search stage',
    (tester) async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';
      final navigation = <String>[];
      server.listen((request) async {
        if (request.uri.path == '/page') {
          navigation.add('${request.method} ${request.uri.path}');
          request.response.headers.contentType = ContentType.html;
          request.response.write(
            '<!doctype html><p id="title">from native WebKit</p>',
          );
        } else {
          request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
      });
      final options = jsonEncode({
        'webView': true,
        'webJs':
            '([{title: document.getElementById("title").textContent, '
            'url: "/book/1"}, {title: "second", url: "/book/2"}])',
      });
      final pipeline = JsonSourcePipeline({
        'bookSourceUrl': origin,
        'searchUrl': '/page,$options',
        'ruleSearch': {
          'bookList': r'@JSON:$[*]',
          'name': r'$.title',
          'bookUrl': r'$.url',
        },
      }, HttpSourceTransport());
      addTearDown(pipeline.cancel);
      final result = await pipeline.search('fixture');
      expect(result.map((book) => book.title), [
        'from native WebKit',
        'second',
      ]);
      expect(result.map((book) => book.url.path), ['/book/1', '/book/2']);
      expect(navigation, ['GET /page']);
    },
    skip: !Platform.isLinux,
  );
}
