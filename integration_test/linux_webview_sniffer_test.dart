import 'dart:io';

import 'package:flutter/services.dart';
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

  for (final override in [false, true]) {
    for (final bytes in [8192, 8193, 65537]) {
      final mode = override ? 'override' : 'resource';
      testWidgets(
        'Linux $mode sniffer handles a $bytes-byte HTTP callback URL',
        (tester) async {
          // Observe raw bytes: an HTTP parser might reject an oversized request
          // line before it ever invokes its handler.
          final target = await ServerSocket.bind(
            InternetAddress.loopbackIPv4,
            0,
          );
          final targetSockets = <Socket>[];
          addTearDown(() async {
            await target.close();
            for (final socket in targetSockets) {
              socket.destroy();
            }
          });
          var bytesOnWire = 0;
          target.listen((socket) {
            targetSockets.add(socket);
            socket.listen((chunk) {
              bytesOnWire += chunk.length;
              socket.destroy();
            }, onError: (Object _) => socket.destroy());
          });
          final prefix = 'http://127.0.0.1:${target.port}/asset?q=';
          final candidate = '$prefix${'a' * (bytes - prefix.length)}';
          final pattern = '${RegExp.escape(prefix)}a+';
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => server.close(force: true));
          final start = 'http://127.0.0.1:${server.port}/start';
          server.listen((request) async {
            if (request.uri.path == '/start') {
              request.response.headers.contentType = ContentType.html;
              request.response.write(
                override
                    ? '<!doctype html><script>location.href="$candidate"</script>'
                    : '<!doctype html><script src="$candidate"></script>',
              );
            } else {
              request.response.statusCode = HttpStatus.notFound;
            }
            await request.response.close();
          });

          final view = BookSourceWebViewAdapterFactory(
            sourceRef: start,
          ).create();
          addTearDown(view.destroy);
          final load = view.load(
            SourceWebViewRequest(
              url: start,
              sourceRegex: override ? null : pattern,
              overrideUrlRegex: override ? pattern : null,
            ),
          );
          if (bytes == 8192) {
            final result = await load;
            expect(result.url, start);
            expect(result.body, candidate);
            expect(result.code, 200);
            expect(result.priorCode, isNull);
          } else {
            await expectLater(
              load,
              throwsA(
                isA<PlatformException>().having(
                  (error) => error.code,
                  'code',
                  'snifferLimit',
                ),
              ),
            );
          }
          expect(view.isDisposed, isTrue);
          expect(view.hasWebView, isFalse);
          if (override) {
            await Future<void>.delayed(const Duration(seconds: 1));
            expect(bytesOnWire, 0);
          }
        },
        skip: !Platform.isLinux,
        timeout: const Timeout(Duration(seconds: 20)),
      );
    }
  }
}
