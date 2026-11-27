import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:liber/main.dart';
import 'package:liber/source/book_source_webview_adapter.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(installApplicationBindings);

  testWidgets(
    'Linux override allows the bootstrap and substring but vetoes a whole URL match',
    (tester) async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';
      const landing = '/start';
      const substringOnly = '/hit?token=abc&extra=1';
      const wholeMatch = '/hit?token=abc';
      final requests = <String>[];
      server.listen((request) async {
        final target = request.uri.toString();
        if (target != '/favicon.ico') requests.add('${request.method} $target');
        request.response.headers.contentType = ContentType.html;
        switch (target) {
          case landing:
            request.response.write(
              '<!doctype html><script>location.href="$substringOnly"</script>',
            );
          case substringOnly:
            request.response.write(
              '<!doctype html><script>location.href="$wholeMatch"</script>',
            );
          default:
            request.response.write('<!doctype html><p>unexpected request</p>');
        }
        await request.response.close();
      });

      final view = BookSourceWebViewAdapterFactory(sourceRef: origin).create();
      addTearDown(view.destroy);
      final result = await view.load(
        SourceWebViewRequest(
          url: '$origin$landing',
          overrideUrlRegex:
              '${RegExp.escape(origin)}'
              r'/(?:start|hit\?token=abc)',
        ),
      );
      expect(result.url, '$origin$landing');
      expect(result.body, '$origin$wholeMatch');
      expect(result.code, 200);
      expect(result.priorCode, isNull);
      expect(result.priorUrl, isNull);
      expect(view.isDisposed, isTrue);
      expect(view.hasWebView, isFalse);
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(requests, ['GET $landing', 'GET $substringOnly']);
    },
    skip: !Platform.isLinux,
    timeout: const Timeout(Duration(seconds: 20)),
  );
}
