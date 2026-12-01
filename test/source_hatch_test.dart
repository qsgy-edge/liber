import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:liber/domain/contracts.dart';
import 'package:liber/source/book_source_service.dart';
import 'package:liber/source/book_source_webview_adapter.dart'
    show SourceWebViewUnavailable;
import 'package:liber/source/html_source_pipeline.dart';
import 'package:liber/source/inappwebview_source_hatch.dart';
import 'package:liber/source/js_source_runtime.dart';
import 'package:liber/source/linux_source_hatch.dart';
import 'package:liber/source/source_hatch.dart';
import 'package:liber/source/source_host_dispatcher.dart';
import 'package:liber/source/source_host_state.dart';
import 'package:liber/source/source_rate_limiter.dart';
import 'package:liber/store/shelf.dart';
import 'package:liber/store/workspace.dart';

import 'native_library.dart';
import 'temp_directory.dart';

import 'l10n_support.dart';

class _TestWebViewPlatform extends InAppWebViewPlatform {
  int creations = 0;

  @override
  PlatformInAppWebViewWidget createPlatformInAppWebViewWidget(
    PlatformInAppWebViewWidgetCreationParams params,
  ) {
    creations++;
    return _TestWebViewWidget(params);
  }
}

class _TestWebViewController extends Fake implements InAppWebViewController {}

class _TestWebViewWidget extends PlatformInAppWebViewWidget {
  _TestWebViewWidget(super.params) : super.implementation();

  @override
  Widget build(BuildContext context) => const SizedBox();

  @override
  T controllerFromPlatform<T>(PlatformInAppWebViewController controller) =>
      throw UnimplementedError();

  @override
  void dispose() {}
}

class _RoutePushObserver extends NavigatorObserver {
  int pushes = 0;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    pushes++;
  }
}

/// The confirmation surface a test installs: it records what the runtime asked
/// for — naming the source, the member and the address — and answers what the
/// test programs, so refuse, answer, timeout and cancel are all driven without a
/// window.
class _TestSurface implements SourceHatchSurface {
  _TestSurface({
    this.answer = SourceHatchAnswer.refused,
    this.blocking = false,
    this.delay = Duration.zero,
    this.fetchesImage = false,
  });

  SourceHatchAnswer answer;

  /// Whether the user never answers, so only the cap or the analysis's
  /// cancellation can end the wait.
  final bool blocking;

  /// How long the user works before answering.
  final Duration delay;

  /// Whether the surface drives the image request after the confirmation, as
  /// the application's own surface does.
  final bool fetchesImage;

  /// The cookie string the surface hands the source's jar for the confirmed
  /// page, the write the visible page's page-finished hook makes.
  String pageCookies = '';

  final requests = <SourceHatchRequest>[];
  final images = <SourceHatchImage>[];
  final stops = <SourceHatchStop>[];
  final entered = Completer<void>();
  bool stopped = false;

  @override
  Future<SourceHatchAnswer> interact(
    SourceHatchRequest request,
    SourceHatchStop stop,
  ) async {
    requests.add(request);
    stops.add(stop);
    unawaited(stop.ended.then((_) => stopped = true));
    if (!entered.isCompleted) entered.complete();
    if (pageCookies.isNotEmpty && request.onPageCookies != null) {
      await request.onPageCookies!(request.url, pageCookies);
    }
    if (fetchesImage && request.fetchImage != null) {
      images.add(await request.fetchImage!());
    }
    if (blocking) return Completer<SourceHatchAnswer>().future;
    if (delay > Duration.zero) await Future<void>.delayed(delay);
    return answer;
  }
}

/// One fixture site that also answers the source-host requests, so a pipeline
/// row can see what the image request and the verification refetch put on the
/// wire.
class _Transport implements SourceHttpTransport, BookSourceTransport {
  /// The one search page the fixture site answers, so the element rules have
  /// something to extract before the hatch runs.
  static const searchPage =
      '<div class="item"><h3><a href="/book/">书</a></h3></div>';

  final pages = <String, String>{};

  /// The bytes an image request answers, when a caller wants a response whose
  /// decoded text is not the same size as the bytes.
  Uint8List? imageBytes;

  final requests = <SourceHttpRequest>[];

  String _body(String path) =>
      pages[path] ?? (path == '/search' ? searchPage : 'refetched:$path');

  @override
  Future<String> request({
    required BookSourceStage stage,
    required String path,
  }) async => _body(Uri.parse(path).path);

  @override
  Future<SourceHttpResponse> send(SourceHttpRequest request) async {
    requests.add(request);
    final bytes = request.readBytes ? imageBytes : null;
    return SourceHttpResponse(
      statusCode: 200,
      // A binary response's decoded text is the transport's own business; this
      // fake answers the bytes as characters, which is what the escaping cap
      // sees.
      body: bytes == null
          ? _body(request.url.path)
          : String.fromCharCodes(bytes),
      url: request.url,
      headers: const {},
      // Only the verification-code image asks for bytes; the transport contract
      // answers them only then.
      bodyBytes:
          bytes ??
          (request.readBytes
              ? Uint8List.fromList(const [137, 80, 78, 71])
              : null),
    );
  }
}

Map<String, dynamic> _source(String nameRule) => {
  'bookSourceUrl': 'http://source.test',
  'bookSourceName': '验证源',
  'header': '{"X-Contract":"yes"}',
  'searchUrl': '/search?key={{key}}',
  'ruleSearch': {
    'bookList': 'class.item',
    'name': nameRule,
    'bookUrl': 'tag.a@href',
  },
};

const _codeUrl = 'http://source.test/captcha';
const _pageUrl = 'http://source.test/verify';

Future<Object?> _run(
  InProcessSourceScriptRuntime runtime,
  String script, {
  Duration timeout = const Duration(seconds: 15),
}) => runtime.evaluate(
  source: script,
  input: const {
    'sourceKey': 'http://source.test',
    'source': <String, Object?>{
      'bookSourceUrl': 'http://source.test',
      'bookSourceName': '验证源',
    },
    'headers': <String, String>{},
  },
  timeout: timeout,
);

void main() {
  setUpAll(
    () => InProcessSourceScriptRuntime.initialize(
      libraryPath: nativeLibraryPath(),
    ),
  );
  tearDownAll(InProcessSourceScriptRuntime.dispose);
  tearDown(() => SourceHatchSurface.installed = null);

  group('the confirmed hatches through a pipeline', () {
    test('a refused member fails the stage and nothing is shown', () async {
      final surface = _TestSurface();
      SourceHatchSurface.installed = surface;
      final pipeline = HtmlSourcePipeline(
        _source('tag.h3@tag.a@text@js:java.getVerificationCode("$_codeUrl")'),
        _Transport(),
      );

      await expectLater(
        pipeline.search('书'),
        throwsA(
          isA<SourceScriptError>()
              .having((error) => error.category, 'category', 'verification')
              .having(
                (error) => error.message,
                'message',
                contains('java.getVerificationCode'),
              ),
        ),
      );
      final asked = surface.requests.single;
      expect(asked.member, 'java.getVerificationCode');
      expect(asked.url, _codeUrl);
      expect(asked.sourceRef, 'http://source.test');
      expect(asked.sourceName, '验证源');
      expect(asked.waits, isTrue);
      // The image request happens only after the user agreed, and the user did
      // not.
      expect(surface.images, isEmpty);
    });

    test('an answered verification code becomes the rule value', () async {
      final surface = _TestSurface(
        answer: SourceHatchAnswer.answered('1234'),
        fetchesImage: true,
      );
      SourceHatchSurface.installed = surface;
      final transport = _Transport();
      final pipeline = HtmlSourcePipeline(
        _source('tag.h3@tag.a@text@js:java.getVerificationCode("$_codeUrl")'),
        transport,
      );

      final hits = await pipeline.search('书');
      expect(hits.single.title, '1234');
      // The image came through the source's own request path: the rule's header
      // rule reached the wire, and the bytes the surface got are the response's.
      expect(surface.images.single.bytes, [137, 80, 78, 71]);
      final imageRequest = transport.requests.last;
      expect('${imageRequest.url}', _codeUrl);
      expect(imageRequest.method, 'GET');
      expect(imageRequest.headers['X-Contract'], 'yes');
    });

    test('the image request goes through the source rate limiter', () async {
      final surface = _TestSurface(
        answer: SourceHatchAnswer.answered('1234'),
        fetchesImage: true,
      );
      SourceHatchSurface.installed = surface;
      final source = _source(
        'tag.h3@tag.a@text@js:java.getVerificationCode("$_codeUrl")',
      );
      source['bookSourceUrl'] = 'http://rate.test';
      source['concurrentRate'] = '1000';
      final pipeline = HtmlSourcePipeline(source, _Transport());

      await pipeline.search('书');
      // The frozen image loader does not pass `withLimit`; keeping the request
      // inside the source's own rate is this product's stricter path (ADR 0011
      // §4), and the record is what proves it was entered.
      expect(SourceRateLimiter.shared.recordOf('http://rate.test'), isNotNull);
    });

    test('a hatch request carries the host state its page consults', () async {
      // ADR 0011 §5: the visible page's server-trust decision reads and writes
      // the space's host state, so a request that carried none would never see a
      // stored per-source, per-host exception (#75).
      final state = SourceHostState();
      final surface = _TestSurface();
      SourceHatchSurface.installed = surface;
      final pipeline = HtmlSourcePipeline(
        _source('tag.h3@tag.a@text@js:java.getVerificationCode("$_codeUrl")'),
        _Transport(),
        hostState: state,
      );

      await expectLater(
        pipeline.search('书'),
        throwsA(isA<SourceScriptError>()),
      );
      expect(surface.requests.single.hostState, same(state));
    });

    test(
      'a hatch request inherits the stored Linux WebView lease and omits it for trials',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'liber-hatch-lease-',
        );
        addTearDown(() => deleteTempDirectory(root));
        final workspace = await Workspace.open(
          root: root,
          linuxWebViewProfiles: true,
        );
        addTearDown(workspace.close);
        final space = await workspace.openSpace();
        final source = _source(
          'tag.h3@tag.a@text@js:java.startBrowser("$_pageUrl", "标题"); "ok"',
        );
        await space.putSourceJson(source);
        final saved = (await ShelfService(space).sources()).single;
        final surface = _TestSurface(answer: SourceHatchAnswer.presented);
        SourceHatchSurface.installed = surface;

        await HtmlSourcePipeline(
          saved.data,
          _Transport(),
          linuxWebViewLease: saved.linuxWebViewLease,
        ).search('书');
        expect(
          surface.requests.single.linuxWebViewLease,
          same(saved.linuxWebViewLease),
        );

        await HtmlSourcePipeline(source, _Transport()).search('书');
        expect(surface.requests.last.linuxWebViewLease, isNull);
      },
    );

    test('startBrowserAwait refetches with the sources own headers', () async {
      final surface = _TestSurface(answer: SourceHatchAnswer.answered(''));
      SourceHatchSurface.installed = surface;
      final transport = _Transport();
      final pipeline = HtmlSourcePipeline(
        _source(
          'tag.h3@tag.a@text@js:java.startBrowserAwait("$_pageUrl", "标题").body()',
        ),
        transport,
      );

      final hits = await pipeline.search('书');
      expect(hits.single.title, 'refetched:/verify');
      final asked = surface.requests.single;
      expect(asked.kind, SourceHatchKind.waitingPage);
      expect(asked.title, '标题');
      expect(asked.refetchAfterSuccess, isTrue);
      final refetch = transport.requests.last;
      expect('${refetch.url}', _pageUrl);
      expect(refetch.headers['X-Contract'], 'yes');
    });

    test('startBrowserAwait answers the frozen response shape', () async {
      final surface = _TestSurface(answer: SourceHatchAnswer.answered(''));
      SourceHatchSurface.installed = surface;
      final pipeline = HtmlSourcePipeline(
        _source(
          'tag.h3@tag.a@text@js:const r = java.startBrowserAwait("$_pageUrl", "t"); '
          'String(r.code()) + "|" + r.url() + "|" + r.headers().get("x-path")',
        ),
        _Transport(),
      );

      final hits = await pipeline.search('书');
      // The frozen `StrResponse(url, body)`: 200, the address, no headers.
      expect(hits.single.title, '200|$_pageUrl|null');
    });

    test(
      'startBrowserAwait takes the pages own HTML when it is not refetching',
      () async {
        final surface = _TestSurface(
          answer: SourceHatchAnswer.answered('<html>页面</html>'),
        );
        SourceHatchSurface.installed = surface;
        final transport = _Transport();
        final pipeline = HtmlSourcePipeline(
          _source(
            'tag.h3@tag.a@text@js:java.startBrowserAwait("$_pageUrl", "t", false).body()',
          ),
          transport,
        );

        final hits = await pipeline.search('书');
        expect(hits.single.title, '<html>页面</html>');
        expect(surface.requests.single.refetchAfterSuccess, isFalse);
        expect(
          transport.requests.where((request) => '${request.url}' == _pageUrl),
          isEmpty,
        );
      },
    );

    test(
      'startBrowser and openUrl show the page and the stage goes on',
      () async {
        final surface = _TestSurface(answer: SourceHatchAnswer.presented);
        SourceHatchSurface.installed = surface;
        final browser = HtmlSourcePipeline(
          _source(
            'tag.h3@tag.a@text@js:java.startBrowser("$_pageUrl", "标题"); "shown"',
          ),
          _Transport(),
        );
        expect((await browser.search('书')).single.title, 'shown');
        expect(surface.requests.single.kind, SourceHatchKind.page);
        expect(surface.requests.single.waits, isFalse);

        final open = HtmlSourcePipeline(
          _source('tag.h3@tag.a@text@js:java.openUrl("$_pageUrl"); "opened"'),
          _Transport(),
        );
        expect((await open.search('书')).single.title, 'opened');
        expect(surface.requests.last.kind, SourceHatchKind.openUrl);
        expect(surface.requests.last.member, 'java.openUrl');
      },
    );

    test('a refused openUrl is not a stage failure', () async {
      final surface = _TestSurface();
      SourceHatchSurface.installed = surface;
      final pipeline = HtmlSourcePipeline(
        _source('tag.h3@tag.a@text@js:java.openUrl("$_pageUrl"); "opened"'),
        _Transport(),
      );
      // The frozen `openUrl` returns nothing whether or not the confirmation is
      // accepted; only the page is missing.
      expect((await pipeline.search('书')).single.title, 'opened');
      expect(surface.requests.single.member, 'java.openUrl');
    });

    test('the confirmed pages cookies reach the refetch', () async {
      final surface = _TestSurface(answer: SourceHatchAnswer.answered(''))
        ..pageCookies = 'sid=fromPage';
      SourceHatchSurface.installed = surface;
      final transport = _Transport();
      final pipeline = HtmlSourcePipeline(
        _source(
          'tag.h3@tag.a@text@js:'
          'java.startBrowserAwait("$_pageUrl", "t").body()',
        ),
        transport,
      );

      final hits = await pipeline.search('书');
      expect(hits.single.title, 'refetched:/verify');
      // The session the page established is the one the refetch carries: the
      // frozen `WebViewActivity.onPageFinished` writes it into the source's own
      // cookie store, and every later request reads that store.
      expect(transport.requests.last.headers['Cookie'], 'sid=fromPage');
    });

    test('a hatch address with an option tail is normalized', () async {
      final surface = _TestSurface(answer: SourceHatchAnswer.presented);
      SourceHatchSurface.installed = surface;
      final tail =
          ',${jsonEncode({
            'headers': {'X-Tail': '1'},
          })}';
      final pipeline = HtmlSourcePipeline(
        _source(
          'tag.h3@tag.a@text@js:'
          'java.startBrowser("$_pageUrl" + ${jsonEncode(tail)}, "标题"); '
          '"shown"',
        ),
        _Transport(),
      );

      expect((await pipeline.search('书')).single.title, 'shown');
      final asked = surface.requests.single;
      // The page loads (and the confirmation names) the address before the tail,
      // with the tail's own headers on the load — what the frozen `AnalyzeUrl`
      // normalizes and what `WebViewActivity` uses.
      expect(asked.url, _pageUrl);
      expect(asked.headers['X-Tail'], '1');
      expect(asked.headers['X-Contract'], 'yes');
      expect(asked.headers['User-Agent'], isNotNull);
    });

    test('a hatch address keeps its query through the shaping', () async {
      final surface = _TestSurface(answer: SourceHatchAnswer.presented);
      SourceHatchSurface.installed = surface;
      const url = 'http://source.test/verify?x=%E4%B9%A6&y=1';
      final pipeline = HtmlSourcePipeline(
        _source('tag.h3@tag.a@text@js:java.startBrowser("$url"); "ran"'),
        _Transport(),
      );

      expect((await pipeline.search('书')).single.title, 'ran');
      // The address the page loads is the script's own, query included: the
      // shaping strips the option tail and merges its headers, and touches
      // nothing else.
      expect(surface.requests.single.url, url);
    });

    test('cancelling the analysis ends a parked hatch', () async {
      final surface = _TestSurface(blocking: true);
      SourceHatchSurface.installed = surface;
      final pipeline = HtmlSourcePipeline(
        _source('tag.h3@tag.a@text@js:java.getVerificationCode("$_codeUrl")'),
        _Transport(),
      );

      final pending = pipeline.search('书');
      await surface.entered.future.timeout(const Duration(seconds: 5));
      pipeline.cancel();
      await expectLater(
        pending,
        throwsA(
          isA<SourceScriptError>().having(
            (error) => error.category,
            'category',
            'cancelled',
          ),
        ),
      );
      // The wait's end reaches the surface, so what it shows is closed instead
      // of outliving the analysis.
      expect(surface.stops.single.ended, completes);
      await surface.stops.single.ended;
    });
  });

  group('the hatches through the script runtime', () {
    test('the product cap is five minutes', () {
      expect(sourceHatchWaitCap, const Duration(minutes: 5));
      expect(InProcessSourceScriptRuntime().hatchWaitCap, sourceHatchWaitCap);
    });

    test('the attempt and its outcome are in the source log', () async {
      final surface = _TestSurface(
        answer: SourceHatchAnswer.answered('1234'),
        fetchesImage: true,
      );
      final runtime = InProcessSourceScriptRuntime(hatchSurface: surface);

      expect(
        await _run(runtime, 'java.getVerificationCode("$_codeUrl")'),
        '1234',
      );
      final log = runtime.messages
          .where((message) => message.kind == 'verification')
          .map((message) => message.message)
          .toList();
      expect(log.first, contains('java.getVerificationCode'));
      expect(log.first, contains(_codeUrl));
      expect(log.last, contains('用户已给出结果'));
    });

    test('a blank or closed answer is the frozen empty result', () async {
      final runtime = InProcessSourceScriptRuntime(
        hatchSurface: _TestSurface(answer: SourceHatchAnswer.answered('  ')),
      );
      await expectLater(
        _run(runtime, 'java.getVerificationCode("$_codeUrl")'),
        throwsA(
          isA<SourceScriptError>()
              .having((error) => error.category, 'category', 'verification')
              .having((error) => error.message, 'message', '验证结果为空'),
        ),
      );

      final closed = InProcessSourceScriptRuntime(
        hatchSurface: _TestSurface(answer: SourceHatchAnswer.closed),
      );
      await expectLater(
        _run(closed, 'java.getVerificationCode("$_codeUrl")'),
        throwsA(
          isA<SourceScriptError>().having(
            (error) => error.message,
            'message',
            '验证结果为空',
          ),
        ),
      );
    });

    test('the absolute cap ends a wait nobody answers', () async {
      final surface = _TestSurface(blocking: true);
      final runtime = InProcessSourceScriptRuntime(
        hatchSurface: surface,
        hatchWaitCap: const Duration(milliseconds: 120),
      );

      await expectLater(
        _run(runtime, 'java.startBrowserAwait("$_pageUrl", "t", false)'),
        throwsA(
          isA<SourceScriptError>()
              .having((error) => error.category, 'category', 'verification')
              .having(
                (error) => error.message,
                'message',
                contains('java.startBrowserAwait'),
              ),
        ),
      );
      expect(
        runtime.messages.any(
          (message) =>
              message.kind == 'verification' && message.message.contains('超过'),
        ),
        isTrue,
      );
      await surface.stops.single.ended;
    });

    test('a hatch wait keeps the scripts own deadline, which still ends it', () async {
      // The user works for 700 ms while the script's whole budget is 600 ms: the
      // 200 ms of the script's own work after the answer can only finish if the
      // parked time did not consume the budget.
      final surface = _TestSurface(
        answer: SourceHatchAnswer.answered('1234'),
        delay: const Duration(milliseconds: 700),
      );
      final runtime = InProcessSourceScriptRuntime(hatchSurface: surface);

      expect(
        await _run(
          runtime,
          'java.getVerificationCode("$_codeUrl"); '
          'const until = Date.now() + 200; while (Date.now() < until) {} "done"',
          timeout: const Duration(milliseconds: 600),
        ),
        'done',
      );

      // The same runtime is still bounded: a script that never returns after a
      // hatch dies at its own deadline.
      await expectLater(
        _run(
          runtime,
          'java.getVerificationCode("$_codeUrl"); while (true) {}',
          timeout: const Duration(milliseconds: 600),
        ),
        throwsA(
          isA<SourceScriptError>().having(
            (error) => error.category,
            'category',
            'timeout',
          ),
        ),
      );
    });

    test('the park is taken for the hatch and released when it ends', () async {
      final paused = <BigInt>[];
      final resumed = <BigInt>[];
      final surface = _TestSurface(
        answer: SourceHatchAnswer.answered('1234'),
        fetchesImage: true,
      );
      final runtime = InProcessSourceScriptRuntime(
        hatchSurface: surface,
        pauseDeadline: (id) async {
          paused.add(id);
          return true;
        },
        resumeDeadline: (id) async {
          resumed.add(id);
          return true;
        },
      );

      expect(
        await _run(runtime, 'java.getVerificationCode("$_codeUrl")'),
        '1234',
      );
      // One park around the interaction, released when the wait is over: a park
      // left behind would suspend the execution's deadline for good.
      expect(paused, hasLength(1));
      expect(resumed, paused);
    });

    test(
      'a hatch for an execution that is already gone shows nothing',
      () async {
        final surface = _TestSurface(
          answer: SourceHatchAnswer.answered('1234'),
        );
        var resumed = 0;
        final runtime = InProcessSourceScriptRuntime(
          hatchSurface: surface,
          pauseDeadline: (id) async => false,
          resumeDeadline: (id) async {
            resumed++;
            return false;
          },
        );

        await expectLater(
          _run(runtime, 'java.getVerificationCode("$_codeUrl")'),
          throwsA(
            isA<SourceScriptError>()
                .having((error) => error.category, 'category', 'policy')
                .having(
                  (error) => error.message,
                  'message',
                  contains('执行已经结束'),
                ),
          ),
        );
        // Nothing was shown for it, and nothing was released: there was no park.
        expect(surface.requests, isEmpty);
        expect(surface.images, isEmpty);
        expect(resumed, 0);
      },
    );

    test('the image cap counts the bytes that arrived', () async {
      // 40 NUL bytes are inside a 64-byte cap, but 240 characters once the
      // response's text is JSON-escaped; the transport's own cap is on bytes.
      final transport = _Transport()
        ..imageBytes = Uint8List.fromList(List<int>.filled(40, 0));
      final surface = _TestSurface(
        answer: SourceHatchAnswer.answered('1234'),
        fetchesImage: true,
      );
      final runtime = InProcessSourceScriptRuntime(
        dispatcher: SourceHostDispatcher(
          transport: transport,
          maxResponseBytes: 64,
        ),
        hatchSurface: surface,
      );
      expect(
        await _run(runtime, 'java.getVerificationCode("$_codeUrl")'),
        '1234',
      );
      expect(surface.images.single.bytes, hasLength(40));

      // The cap still bites when the bytes themselves exceed it: the image is
      // the dialog's placeholder, and the member still takes the user's answer.
      transport.imageBytes = Uint8List.fromList(List<int>.filled(80, 0));
      final over = _TestSurface(
        answer: SourceHatchAnswer.answered('5678'),
        fetchesImage: true,
      );
      final capped = InProcessSourceScriptRuntime(
        dispatcher: SourceHostDispatcher(
          transport: transport,
          maxResponseBytes: 64,
        ),
        hatchSurface: over,
      );
      expect(
        await _run(capped, 'java.getVerificationCode("$_codeUrl")'),
        '5678',
      );
      expect(over.images.single.bytes, isNull);
      expect(over.images.single.failure, contains('cap'));
    });
  });

  group('the visible surface', () {
    /// One request to show: the kind does not matter for these rows, because
    /// nothing may be shown at all.
    SourceHatchRequest request({
      SourceHatchKind kind = SourceHatchKind.openUrl,
      SourceHostState? hostState,
    }) => SourceHatchRequest(
      member: 'java.openUrl',
      kind: kind,
      sourceRef: 'http://source.test',
      sourceName: '验证源',
      url: _pageUrl,
      hostState: hostState,
    );

    /// One real PNG, encoded by the engine itself: `Image.memory` decodes it
    /// on every platform, so a broken fixture cannot pass as a rendered image
    /// (a hand-written PNG did exactly that on one platform).
    Future<Uint8List> pngBytes(WidgetTester tester) async {
      final bytes = await tester.runAsync(() async {
        final recorder = ui.PictureRecorder();
        Canvas(recorder).drawRect(
          const Rect.fromLTWH(0, 0, 60, 20),
          Paint()..color = const Color(0xFF3355AA),
        );
        final image = await recorder.endRecording().toImage(60, 20);
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        image.dispose();
        return data!.buffer.asUint8List();
      });
      return bytes!;
    }

    Future<void> pumpApp(
      WidgetTester tester, {
      NavigatorObserver? observer,
    }) async {
      final app = localizedApp(
        navigatorKey: sourceHatchNavigatorKey,
        home: const Scaffold(body: SizedBox()),
      );
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: app.navigatorKey,
          home: app.home,
          locale: app.locale,
          localizationsDelegates: app.localizationsDelegates,
          supportedLocales: app.supportedLocales,
          navigatorObservers: [?observer],
        ),
      );
      await tester.pump();
      addTearDown(
        () => sourceHatchNavigatorKey.currentState?.popUntil(
          (route) => route.isFirst,
        ),
      );
    }

    testWidgets('a wait that has already ended shows nothing', (tester) async {
      await pumpApp(tester);
      final stop = SourceHatchStop()..end();
      SourceHatchAnswer? answer;
      // The surface is driven through pumps rather than by awaiting it: a row
      // that awaited the call would sit on a dialog only the test's own frames
      // can close.
      unawaited(
        InAppWebViewSourceHatch()
            .interact(request(), stop)
            .then((value) => answer = value),
      );
      await tester.pump();
      // The confirmation included: a source that has stopped waiting is not
      // still asking whether its page may be shown, so not even a dialog is
      // built.
      expect(find.byType(AlertDialog), findsNothing);
      await tester.pump();
      expect(find.byType(SourceHatchPage), findsNothing);
      expect(answer?.outcome, SourceHatchOutcome.refused);
    });

    testWidgets('a stop while the confirmation is up refuses it', (
      tester,
    ) async {
      await pumpApp(tester);
      final stop = SourceHatchStop();
      SourceHatchAnswer? answer;
      unawaited(
        InAppWebViewSourceHatch()
            .interact(request(), stop)
            .then((value) => answer = value),
      );
      await tester.pump();
      expect(find.byType(AlertDialog), findsOneWidget);

      stop.end();
      await tester.pump();
      await tester.pump();
      expect(answer?.outcome, SourceHatchOutcome.refused);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.byType(SourceHatchPage), findsNothing);
    });

    testWidgets('stopping a pushed confirmation before build shows no prompt', (
      tester,
    ) async {
      await pumpApp(tester);
      final stop = SourceHatchStop();
      final navigator = sourceHatchNavigatorKey.currentState!;
      final prompt = find.byType(AlertDialog);
      SourceHatchAnswer? answer;
      expect(navigator.canPop(), isFalse);
      unawaited(
        InAppWebViewSourceHatch()
            .interact(request(), stop)
            .then((value) => answer = value),
      );
      expect(navigator.canPop(), isTrue);
      expect(prompt, findsNothing);

      stop.end();
      await tester.pump();
      expect(prompt, findsNothing);
      await tester.pumpAndSettle();
      expect(answer?.outcome, SourceHatchOutcome.refused);
    });

    testWidgets('stopping a covered confirmation preserves the newer route', (
      tester,
    ) async {
      await pumpApp(tester);
      final stop = SourceHatchStop();
      SourceHatchAnswer? answer;
      unawaited(
        InAppWebViewSourceHatch()
            .interact(request(), stop)
            .then((value) => answer = value),
      );
      await tester.pumpAndSettle();
      unawaited(
        showDialog<void>(
          context: sourceHatchNavigatorKey.currentContext!,
          builder: (_) => const AlertDialog(title: Text('Newer route')),
        ),
      );
      await tester.pumpAndSettle();
      stop.end();
      await tester.pumpAndSettle();
      expect(find.text('Newer route'), findsOneWidget);
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(answer?.outcome, SourceHatchOutcome.refused);
    });

    testWidgets('stopping a covered waiting page preserves the newer route', (
      tester,
    ) async {
      InAppWebViewPlatform.instance = _TestWebViewPlatform();
      await pumpApp(tester);
      final stop = SourceHatchStop();
      SourceHatchAnswer? answer;
      unawaited(
        InAppWebViewSourceHatch()
            .interact(request(kind: SourceHatchKind.waitingPage), stop)
            .then((value) => answer = value),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('打开页面'));
      await tester.pumpAndSettle();
      expect(find.byType(SourceHatchPage), findsOneWidget);
      final navigator = sourceHatchNavigatorKey.currentState!;
      unawaited(
        navigator.push<void>(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('Newer route')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      stop.end();
      await tester.pumpAndSettle();
      expect(find.text('Newer route'), findsOneWidget);
      expect(answer?.outcome, SourceHatchOutcome.ended);
      navigator.pop();
      await tester.pumpAndSettle();
      expect(find.byType(SourceHatchPage), findsNothing);
    });

    testWidgets(
      'stopping a pushed waiting page before build never creates its WebView',
      (tester) async {
        final platform = _TestWebViewPlatform();
        InAppWebViewPlatform.instance = platform;
        final observer = _RoutePushObserver();
        await pumpApp(tester, observer: observer);
        final stop = SourceHatchStop();
        SourceHatchAnswer? answer;
        unawaited(
          InAppWebViewSourceHatch()
              .interact(request(kind: SourceHatchKind.waitingPage), stop)
              .then((value) => answer = value),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('打开页面'));
        // Let the push complete without drawing the waiting page's first frame.
        await tester.idle();
        expect(observer.pushes, 3);
        expect(platform.creations, 0);
        final navigator = sourceHatchNavigatorKey.currentState!;
        unawaited(
          navigator.push<void>(
            MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('Newer route')),
            ),
          ),
        );
        stop.end();
        await tester.pumpAndSettle();
        expect(find.text('Newer route'), findsOneWidget);
        expect(answer?.outcome, SourceHatchOutcome.ended);
        navigator.pop();
        await tester.pumpAndSettle();
        expect(find.byType(SourceHatchPage), findsNothing);
        expect(platform.creations, 0);
      },
    );

    Future<void> openWaitingPage(
      WidgetTester tester,
      SourceHatchStop stop,
      SourceHatchRequest page,
      void Function(SourceHatchAnswer) onDone,
    ) async {
      InAppWebViewPlatform.instance = _TestWebViewPlatform();
      await pumpApp(tester);
      unawaited(InAppWebViewSourceHatch().interact(page, stop).then(onDone));
      await tester.pumpAndSettle();
      await tester.tap(find.text('打开页面'));
      await tester.pumpAndSettle();
    }

    Future<ServerTrustAuthResponse?> challengeWaitingPage(
      WidgetTester tester,
    ) =>
        tester
            .widget<InAppWebView>(find.byType(InAppWebView))
            .platform
            .params
            .onReceivedServerTrustAuthRequest!(
          _TestWebViewController(),
          ServerTrustChallenge(
            protectionSpace: URLProtectionSpace(host: 'source.test'),
          ),
        );

    testWidgets(
      'stopping a waiting page refuses only its covered trust prompt',
      (tester) async {
        final stop = SourceHatchStop();
        final state = SourceHostState();
        final page = request(
          kind: SourceHatchKind.waitingPage,
          hostState: state,
        );
        SourceHatchAnswer? answer;
        await openWaitingPage(tester, stop, page, (value) => answer = value);
        ServerTrustAuthResponseAction? action;
        unawaited(
          challengeWaitingPage(tester).then((value) => action = value?.action),
        );
        await tester.pumpAndSettle();
        final title = find.text('证书校验失败', skipOffstage: false);
        expect(title, findsOneWidget);

        unawaited(
          showDialog<void>(
            context: sourceHatchNavigatorKey.currentContext!,
            builder: (_) => const AlertDialog(title: Text('Newer dialog')),
          ),
        );
        await tester.pumpAndSettle();
        stop.end();
        await tester.pumpAndSettle();

        expect(answer?.outcome, SourceHatchOutcome.ended);
        expect(find.text('Newer dialog'), findsOneWidget);
        expect(
          (action, title.evaluate().length),
          (ServerTrustAuthResponseAction.CANCEL, 0),
        );
        expect(
          state.allowsInvalidCertificate(page.sourceRef, 'source.test'),
          isFalse,
        );
      },
    );

    testWidgets(
      'a trust answer queued before the waiting page stops is not stored',
      (tester) async {
        final stop = SourceHatchStop();
        final state = SourceHostState();
        final page = request(
          kind: SourceHatchKind.waitingPage,
          hostState: state,
        );
        SourceHatchAnswer? answer;
        await openWaitingPage(tester, stop, page, (value) => answer = value);
        ServerTrustAuthResponseAction? action;
        unawaited(
          challengeWaitingPage(tester).then((value) => action = value?.action),
        );
        await tester.pumpAndSettle();

        // Deliver the button answer without yielding to the decision's await.
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, '继续（不安全）'))
            .onPressed!();
        stop.end();
        await tester.pumpAndSettle();

        expect(answer?.outcome, SourceHatchOutcome.ended);
        expect(
          (
            action,
            state.allowsInvalidCertificate(page.sourceRef, 'source.test'),
          ),
          (ServerTrustAuthResponseAction.CANCEL, false),
        );
      },
    );

    testWidgets('a waiting page closes normally and ignores a later stop', (
      tester,
    ) async {
      InAppWebViewPlatform.instance = _TestWebViewPlatform();
      await pumpApp(tester);
      final stop = SourceHatchStop();
      SourceHatchAnswer? answer;
      unawaited(
        InAppWebViewSourceHatch()
            .interact(request(kind: SourceHatchKind.waitingPage), stop)
            .then((value) => answer = value),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('打开页面'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('hatch-page-close')));
      await tester.pumpAndSettle();
      expect(answer?.outcome, SourceHatchOutcome.closed);
      final navigator = sourceHatchNavigatorKey.currentState!;
      unawaited(
        navigator.push<void>(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('Newer route')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      stop.end();
      await tester.pumpAndSettle();
      expect(find.text('Newer route'), findsOneWidget);
    });

    testWidgets('an active waiting page can finish or be stopped', (
      tester,
    ) async {
      InAppWebViewPlatform.instance = _TestWebViewPlatform();
      await pumpApp(tester);
      for (final finish in [true, false]) {
        final stop = SourceHatchStop();
        SourceHatchAnswer? answer;
        unawaited(
          InAppWebViewSourceHatch()
              .interact(request(kind: SourceHatchKind.waitingPage), stop)
              .then((value) => answer = value),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('打开页面'));
        await tester.pumpAndSettle();
        if (finish) {
          await tester.tap(find.byKey(const ValueKey('hatch-page-done')));
        } else {
          stop.end();
        }
        await tester.pumpAndSettle();
        expect(
          answer?.outcome,
          finish ? SourceHatchOutcome.answered : SourceHatchOutcome.ended,
        );
        expect(find.byType(SourceHatchPage), findsNothing);
      }
    });

    testWidgets('the confirmations buttons answer what they name', (
      tester,
    ) async {
      await pumpApp(tester);

      // 取消 is the default the focus lands on; a tap on it answers no.
      bool? cancelled;
      unawaited(
        showSourceHatchConfirmation(
          sourceHatchNavigatorKey.currentContext!,
          request(kind: SourceHatchKind.waitingPage),
        ).then((value) => cancelled = value),
      );
      await tester.pump();
      await tester.tap(find.text('取消'));
      await tester.pump();
      await tester.pump();
      expect(cancelled, isFalse);

      // 打开页面 answers yes — the answer the page route is opened for.
      bool? confirmed;
      unawaited(
        showSourceHatchConfirmation(
          sourceHatchNavigatorKey.currentContext!,
          request(kind: SourceHatchKind.waitingPage),
        ).then((value) => confirmed = value),
      );
      await tester.pump();
      await tester.tap(find.text('打开页面'));
      await tester.pump();
      await tester.pump();
      expect(confirmed, isTrue);
    });

    testWidgets('the image dialog answers the code the user typed', (
      tester,
    ) async {
      await pumpApp(tester);
      SourceHatchAnswer? answer;
      unawaited(
        showSourceHatchImageDialog(
          sourceHatchNavigatorKey.currentContext!,
          request: request(kind: SourceHatchKind.waitingImage),
          image: SourceHatchImage(await pngBytes(tester)),
          stop: SourceHatchStop(),
        ).then((value) => answer = value),
      );
      await tester.pump();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.byKey(const ValueKey('hatch-image')), findsOneWidget);

      await tester.enterText(find.byKey(const ValueKey('hatch-code')), '测试码');
      await tester.tap(find.text('确定'));
      await tester.pump();
      await tester.pump();
      expect(answer?.outcome, SourceHatchOutcome.answered);
      expect(answer?.text, '测试码');
    });

    testWidgets('stopping a covered image preserves the newer route', (
      tester,
    ) async {
      await pumpApp(tester);
      final stop = SourceHatchStop();
      SourceHatchAnswer? answer;
      unawaited(
        showSourceHatchImageDialog(
          sourceHatchNavigatorKey.currentContext!,
          request: request(kind: SourceHatchKind.waitingImage),
          image: const SourceHatchImage.failed('offline'),
          stop: stop,
        ).then((value) => answer = value),
      );
      await tester.pumpAndSettle();
      unawaited(
        showDialog<void>(
          context: sourceHatchNavigatorKey.currentContext!,
          builder: (_) => const AlertDialog(title: Text('Newer route')),
        ),
      );
      await tester.pumpAndSettle();
      stop.end();
      await tester.pumpAndSettle();
      expect(find.text('Newer route'), findsOneWidget);
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(answer?.outcome, SourceHatchOutcome.closed);
    });

    testWidgets('a late image stop does not close a newer route', (
      tester,
    ) async {
      await pumpApp(tester);
      final stop = SourceHatchStop();
      unawaited(
        showSourceHatchImageDialog(
          sourceHatchNavigatorKey.currentContext!,
          request: request(kind: SourceHatchKind.waitingImage),
          image: const SourceHatchImage.failed('offline'),
          stop: stop,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      unawaited(
        showDialog<void>(
          context: sourceHatchNavigatorKey.currentContext!,
          builder: (_) => const AlertDialog(title: Text('Newer route')),
        ),
      );
      await tester.pumpAndSettle();
      stop.end();
      await tester.pumpAndSettle();
      expect(find.text('Newer route'), findsOneWidget);
    });

    testWidgets('a stopped image fetch never presents a late dialog', (
      tester,
    ) async {
      final app = localizedApp(home: const Scaffold());
      final observer = _RoutePushObserver();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: sourceHatchNavigatorKey,
          locale: app.locale,
          localizationsDelegates: app.localizationsDelegates,
          supportedLocales: app.supportedLocales,
          navigatorObservers: [observer],
          home: const Scaffold(),
        ),
      );
      await tester.pumpAndSettle();
      final stop = SourceHatchStop();
      final fetch = Completer<SourceHatchImage>();
      SourceHatchAnswer? answer;
      unawaited(
        InAppWebViewSourceHatch()
            .interact(
              SourceHatchRequest(
                member: 'java.getVerificationCode',
                kind: SourceHatchKind.waitingImage,
                sourceRef: 'http://source.test',
                sourceName: '验证源',
                url: _pageUrl,
                fetchImage: () => fetch.future,
              ),
              stop,
            )
            .then((value) => answer = value),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('显示图片'));
      await tester.pumpAndSettle();
      stop.end();
      unawaited(
        showDialog<void>(
          context: sourceHatchNavigatorKey.currentContext!,
          builder: (_) => const AlertDialog(title: Text('Newer route')),
        ),
      );
      await tester.pumpAndSettle();
      final pushesBeforeFetch = observer.pushes;
      fetch.complete(const SourceHatchImage.failed('offline'));
      await tester.pumpAndSettle();
      expect(observer.pushes, pushesBeforeFetch);
      expect(find.text('Newer route'), findsOneWidget);
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.byKey(const ValueKey('hatch-code')), findsNothing);
      expect(answer?.outcome, SourceHatchOutcome.closed);
    });

    testWidgets(
      'stopping a pushed image dialog before build shows no code field',
      (tester) async {
        await pumpApp(tester);
        final stop = SourceHatchStop();
        final fetch = Completer<SourceHatchImage>();
        final navigator = sourceHatchNavigatorKey.currentState!;
        final code = find.byKey(const ValueKey('hatch-code'));
        SourceHatchAnswer? answer;
        unawaited(
          InAppWebViewSourceHatch()
              .interact(
                SourceHatchRequest(
                  member: 'java.getVerificationCode',
                  kind: SourceHatchKind.waitingImage,
                  sourceRef: 'http://source.test',
                  sourceName: '验证源',
                  url: _pageUrl,
                  fetchImage: () => fetch.future,
                ),
                stop,
              )
              .then((value) => answer = value),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('显示图片'));
        await tester.pumpAndSettle();
        expect(navigator.canPop(), isFalse);

        fetch.complete(const SourceHatchImage.failed('offline'));
        // Flush the completed fetch and route push, but do not build a frame.
        await tester.idle();
        expect(navigator.canPop(), isTrue);
        expect(code, findsNothing);

        stop.end();
        await tester.pump();
        expect(code, findsNothing);
        await tester.pumpAndSettle();
        expect(answer?.outcome, SourceHatchOutcome.closed);
      },
    );

    testWidgets('both dialogs fit the window they are shown in', (
      tester,
    ) async {
      // A scaled 1280-wide display: the logical window is narrower than the
      // pixels, which is where an unbounded dialog runs off the screen.
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.5;
      addTearDown(tester.view.reset);
      await pumpApp(tester);

      final surface = Offset.zero & tester.view.physicalSize / 1.5;

      unawaited(
        showSourceHatchConfirmation(
          sourceHatchNavigatorKey.currentContext!,
          request(kind: SourceHatchKind.waitingPage),
        ),
      );
      await tester.pump();
      for (final label in ['取消', '打开页面']) {
        final rect = tester.getRect(find.text(label));
        expect(
          surface.contains(rect.topLeft) && surface.contains(rect.bottomRight),
          isTrue,
          reason: '$label is inside $surface, was $rect',
        );
      }
      await tester.tap(find.text('取消'));
      await tester.pump();
      await tester.pump();

      unawaited(
        showSourceHatchImageDialog(
          sourceHatchNavigatorKey.currentContext!,
          request: request(kind: SourceHatchKind.waitingImage),
          image: SourceHatchImage(await pngBytes(tester)),
          stop: SourceHatchStop(),
        ),
      );
      await tester.pump();
      for (final label in ['取消', '确定']) {
        final rect = tester.getRect(find.text(label));
        expect(
          surface.contains(rect.topLeft) && surface.contains(rect.bottomRight),
          isTrue,
          reason: '$label is inside $surface, was $rect',
        );
      }
      await tester.tap(find.text('取消'));
      await tester.pump();
      await tester.pump();
    });
  });

  group('Linux GTK visible hatch surface', () {
    const channel = MethodChannel('liber/linux_source_hatch');

    Future<void> pumpApp(
      WidgetTester tester, {
      NavigatorObserver? observer,
    }) async {
      final app = localizedApp(
        navigatorKey: sourceHatchNavigatorKey,
        home: const Scaffold(body: SizedBox()),
      );
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: app.navigatorKey,
          home: app.home,
          locale: app.locale,
          localizationsDelegates: app.localizationsDelegates,
          supportedLocales: app.supportedLocales,
          navigatorObservers: [?observer],
        ),
      );
      await tester.pump();
      addTearDown(
        () => sourceHatchNavigatorKey.currentState?.popUntil(
          (route) => route.isFirst,
        ),
      );
    }

    Future<Object?> invokeFromNative(
      WidgetTester tester,
      String method,
      Object? arguments,
    ) async {
      final completer = Completer<Object?>();
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(MethodCall(method, arguments)),
        (ByteData? reply) {
          if (reply == null) {
            completer.complete(null);
            return;
          }
          try {
            completer.complete(channel.codec.decodeEnvelope(reply));
          } on Object catch (error, stack) {
            completer.completeError(error, stack);
          }
        },
      );
      return completer.future;
    }

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      LinuxSourceHatch.resetForTesting();
    });

    testWidgets(
      'no-webkit build refuses browser hatches without prompting or minting a profile while keeping getVerificationCode',
      (tester) => tester.runAsync(() async {
        await pumpApp(tester);
        final root = await Directory.systemTemp.createTemp(
          'liber-linux-hatch-nowebkit-',
        );
        final workspace = await Workspace.open(
          root: root,
          linuxWebViewProfiles: true,
        );
        try {
          final space = await workspace.openSpace();
          final source = _source('tag.h3@tag.a@text');
          await space.putSourceJson(source);
          final saved = (await ShelfService(space).sources()).single;

          for (final kind in [
            SourceHatchKind.page,
            SourceHatchKind.waitingPage,
            SourceHatchKind.openUrl,
          ]) {
            await expectLater(
              LinuxSourceHatch().interact(
                SourceHatchRequest(
                  member: 'java.startBrowser',
                  kind: kind,
                  sourceRef: saved.id,
                  sourceName: '验证源',
                  url: _pageUrl,
                  linuxWebViewLease: saved.linuxWebViewLease,
                ),
                SourceHatchStop(),
              ),
              throwsA(isA<SourceWebViewUnavailable>()),
            );
            expect(find.byType(AlertDialog), findsNothing);
          }
          expect(
            await space.setting('linuxWebViewProfile.v1.sequence'),
            isNull,
          );

          // getVerificationCode uses Flutter dialogs + Dart HTTP, not WebKitGTK.
          SourceHatchAnswer? imageAnswer;
          unawaited(
            LinuxSourceHatch()
                .interact(
                  SourceHatchRequest(
                    member: 'java.getVerificationCode',
                    kind: SourceHatchKind.waitingImage,
                    sourceRef: saved.id,
                    sourceName: '验证源',
                    url: _codeUrl,
                    fetchImage: () async =>
                        const SourceHatchImage.failed('offline'),
                  ),
                  SourceHatchStop(),
                )
                .then((value) => imageAnswer = value),
          );
          await tester.pump();
          await tester.pump();
          await tester.tap(find.text('显示图片'));
          await tester.pump();
          await tester.pump();
          await tester.enterText(
            find.byKey(const ValueKey('hatch-code')),
            '4321',
          );
          await tester.tap(find.text('确定'));
          await tester.pump();
          await tester.pump();
          expect(imageAnswer?.outcome, SourceHatchOutcome.answered);
          expect(imageAnswer?.text, '4321');
        } finally {
          await workspace.close();
          await deleteTempDirectory(root);
        }
      }),
    );

    testWidgets(
      'startBrowser and openUrl pass stored partition and write back page cookies while non-blocking',
      (tester) => tester.runAsync(() async {
        await pumpApp(tester);
        final root = await Directory.systemTemp.createTemp(
          'liber-linux-hatch-open-',
        );
        final workspace = await Workspace.open(
          root: root,
          linuxWebViewProfiles: true,
        );
        try {
          final space = await workspace.openSpace();
          final source = _source('tag.h3@tag.a@text');
          await space.putSourceJson(source);
          final saved = (await ShelfService(space).sources()).single;

          final calls = <MethodCall>[];
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            (call) async {
              calls.add(call);
              return null;
            },
          );

          final state = SourceHostState();
          for (final kind in [SourceHatchKind.page, SourceHatchKind.openUrl]) {
            final done = Completer<SourceHatchAnswer>();
            unawaited(
              LinuxSourceHatch()
                  .interact(
                    SourceHatchRequest(
                      member: kind == SourceHatchKind.page
                          ? 'java.startBrowser'
                          : 'java.openUrl',
                      kind: kind,
                      sourceRef: saved.id,
                      sourceName: '验证源',
                      url: _pageUrl,
                      title: '登录页',
                      headers: const {
                        'Cookie': 'strip-me=1',
                        'User-Agent': 'CustomHatchUA/1.0',
                        'Host': 'spoof.invalid',
                        'X-Trace': 'ok',
                      },
                      hostState: state,
                      linuxWebViewLease: saved.linuxWebViewLease,
                      onPageCookies: (pageUrl, cookies) =>
                          state.cookiesFor(saved.id).set(pageUrl, cookies),
                    ),
                    SourceHatchStop(),
                  )
                  .then(done.complete),
            );
            await tester.pump();
            await tester.pump();
            await tester.tap(find.text('打开页面'));
            await tester.pump();
            final answer = await done.future.timeout(
              const Duration(seconds: 5),
            );
            await tester.pump();

            expect(answer.outcome, SourceHatchOutcome.presented);
            final openCall = calls.last;
            expect(openCall.method, 'openHatch');
            final args = openCall.arguments as Map;
            expect(args['url'], _pageUrl);
            expect(args['title'], '登录页');
            expect(args['waits'], isFalse);
            expect(args['userAgent'], 'CustomHatchUA/1.0');
            expect(args['headers'], {'X-Trace': 'ok'});
            expect(args['partition'], {
              'spaceId': space.spaceId,
              'profileId': matches(RegExp(r'^[0-9a-f]{32}$')),
            });

            final id = args['id'] as int;
            await invokeFromNative(tester, 'hatchPageCookies', {
              'id': id,
              'url': _pageUrl,
              'cookies': 'sid=gtk-${kind.name}',
            });
            expect(
              state.cookiesFor(saved.id).cookiesFor(_pageUrl),
              'sid=gtk-${kind.name}',
            );

            await invokeFromNative(tester, 'hatchCompleted', {
              'id': id,
              'outcome': 'closed',
            });
          }
        } finally {
          await workspace.close();
          await deleteTempDirectory(root);
        }
      }),
    );

    testWidgets(
      'startBrowserAwait submits via Flutter done button, awaits final cookies before returning, and handles close and stop',
      (tester) async {
        await pumpApp(tester);
        final calls = <MethodCall>[];
        final cookieWriteStarted = Completer<void>();
        final allowCookieWrite = Completer<void>();
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (call) async {
            calls.add(call);
            if (call.method == 'submitHatch') {
              final id = call.arguments as int;
              unawaited(
                invokeFromNative(tester, 'hatchCompleted', {
                  'id': id,
                  'outcome': 'answered',
                  'html': '<html>verified</html>',
                  'url': _pageUrl,
                  'cookies': 'verified=yes',
                }),
              );
            }
            return null;
          },
        );

        final state = SourceHostState();
        SourceHatchAnswer? answer;
        unawaited(
          LinuxSourceHatch()
              .interact(
                SourceHatchRequest(
                  member: 'java.startBrowserAwait',
                  kind: SourceHatchKind.waitingPage,
                  sourceRef: 'http://source.test',
                  sourceName: '验证源',
                  url: _pageUrl,
                  title: '人工验证',
                  refetchAfterSuccess: false,
                  hostState: state,
                  onPageCookies: (pageUrl, cookies) async {
                    if (!cookieWriteStarted.isCompleted) {
                      cookieWriteStarted.complete();
                    }
                    await allowCookieWrite.future;
                    await state
                        .cookiesFor('http://source.test')
                        .set(pageUrl, cookies);
                  },
                ),
                SourceHatchStop(),
              )
              .then((value) => answer = value),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('打开页面'));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('hatch-page-done')), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('hatch-page-done')));
        await tester.pump();
        await cookieWriteStarted.future;
        // Must wait for cookie persistence before settling the hatch answer.
        expect(answer, isNull);
        allowCookieWrite.complete();
        await tester.pumpAndSettle();
        expect(answer?.outcome, SourceHatchOutcome.answered);
        expect(answer?.text, '<html>verified</html>');
        expect(
          state.cookiesFor('http://source.test').cookiesFor(_pageUrl),
          'verified=yes',
        );
        expect(find.byKey(const ValueKey('hatch-page-done')), findsNothing);

        // Now verify stop.ended closes the native window and preserves a newer covered route.
        calls.clear();
        final stop = SourceHatchStop();
        SourceHatchAnswer? stoppedAnswer;
        unawaited(
          LinuxSourceHatch()
              .interact(
                const SourceHatchRequest(
                  member: 'java.startBrowserAwait',
                  kind: SourceHatchKind.waitingPage,
                  sourceRef: 'http://source.test',
                  sourceName: '验证源',
                  url: _pageUrl,
                ),
                stop,
              )
              .then((value) => stoppedAnswer = value),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('打开页面'));
        await tester.pumpAndSettle();
        final openId =
            (calls.firstWhere((c) => c.method == 'openHatch').arguments
                    as Map)['id']
                as int;

        unawaited(
          sourceHatchNavigatorKey.currentState!.push<void>(
            MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('Newer Linux route')),
            ),
          ),
        );
        await tester.pumpAndSettle();

        stop.end();
        await tester.pumpAndSettle();
        expect(stoppedAnswer?.outcome, SourceHatchOutcome.ended);
        expect(find.text('Newer Linux route'), findsOneWidget);
        expect(
          calls.where((c) => c.method == 'closeHatch').map((c) => c.arguments),
          contains(openId),
        );
        sourceHatchNavigatorKey.currentState!.pop();
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('hatch-page-done')), findsNothing);
      },
    );

    testWidgets(
      'confirmHatchTls prompts via shared Flutter dialog, persists exception, and skips prompt when already stored',
      (tester) async {
        await pumpApp(tester);
        final calls = <MethodCall>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (call) async {
            calls.add(call);
            return null;
          },
        );
        final state = SourceHostState();
        final stop = SourceHatchStop();
        SourceHatchAnswer? hatchAnswer;
        unawaited(
          LinuxSourceHatch()
              .interact(
                SourceHatchRequest(
                  member: 'java.startBrowserAwait',
                  kind: SourceHatchKind.waitingPage,
                  sourceRef: 'https://tls.test',
                  sourceName: 'TLS 源',
                  url: 'https://tls.test/verify',
                  hostState: state,
                ),
                stop,
              )
              .then((value) => hatchAnswer = value),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('打开页面'));
        await tester.pumpAndSettle();
        final id =
            (calls.firstWhere((c) => c.method == 'openHatch').arguments
                    as Map)['id']
                as int;

        // First TLS failure on cdn.tls.test -> refuses on cancel.
        Object? refused;
        unawaited(
          invokeFromNative(tester, 'confirmHatchTls', {
            'id': id,
            'host': 'cdn.tls.test',
          }).then((v) => refused = v),
        );
        await tester.pumpAndSettle();
        expect(find.text('证书校验失败'), findsOneWidget);
        expect(find.textContaining('cdn.tls.test'), findsOneWidget);
        expect(calls.any((c) => c.method == 'presentMainWindow'), isTrue);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(refused, isFalse);
        expect(
          state.allowsInvalidCertificate('https://tls.test', 'cdn.tls.test'),
          isFalse,
        );

        // Second TLS failure -> user clicks continue (unsafe), stored & returned true.
        Object? allowed;
        unawaited(
          invokeFromNative(tester, 'confirmHatchTls', {
            'id': id,
            'host': 'cdn.tls.test',
          }).then((v) => allowed = v),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('继续（不安全）'));
        await tester.pumpAndSettle();
        expect(allowed, isTrue);
        expect(
          state.allowsInvalidCertificate('https://tls.test', 'cdn.tls.test'),
          isTrue,
        );

        // Third TLS failure for same (source, host) -> proceeds silently without prompt or focus steal.
        calls.clear();
        final silent = await invokeFromNative(tester, 'confirmHatchTls', {
          'id': id,
          'host': 'cdn.tls.test',
        });
        expect(silent, isTrue);
        expect(find.text('证书校验失败'), findsNothing);
        expect(calls.where((c) => c.method == 'presentMainWindow'), isEmpty);

        // Native window close completes waiting page cleanly.
        await invokeFromNative(tester, 'hatchCompleted', {
          'id': id,
          'outcome': 'closed',
        });
        await tester.pumpAndSettle();
        expect(hatchAnswer?.outcome, SourceHatchOutcome.closed);
      },
    );

    testWidgets(
      'confirmHatchTls fails closed on stop or missing hostState without persisting',
      (tester) async {
        await pumpApp(tester);
        final calls = <MethodCall>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (call) async {
            calls.add(call);
            return null;
          },
        );

        // Missing hostState -> refuses silently without prompting.
        SourceHatchAnswer? noStateAnswer;
        final noStateStop = SourceHatchStop();
        unawaited(
          LinuxSourceHatch()
              .interact(
                const SourceHatchRequest(
                  member: 'java.startBrowserAwait',
                  kind: SourceHatchKind.waitingPage,
                  sourceRef: 'https://nostate.test',
                  sourceName: '无状态源',
                  url: 'https://nostate.test/verify',
                ),
                noStateStop,
              )
              .then((value) => noStateAnswer = value),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('打开页面'));
        await tester.pumpAndSettle();
        final noStateId =
            (calls.lastWhere((c) => c.method == 'openHatch').arguments
                    as Map)['id']
                as int;
        expect(
          await invokeFromNative(tester, 'confirmHatchTls', {
            'id': noStateId,
            'host': 'nostate.test',
          }),
          isFalse,
        );
        expect(find.text('证书校验失败'), findsNothing);
        noStateStop.end();
        await tester.pumpAndSettle();
        expect(noStateAnswer?.outcome, SourceHatchOutcome.ended);

        // Active TLS prompt dismissed by stop.ended -> false and not persisted.
        final state = SourceHostState();
        final stop = SourceHatchStop();
        SourceHatchAnswer? stoppedAnswer;
        unawaited(
          LinuxSourceHatch()
              .interact(
                SourceHatchRequest(
                  member: 'java.startBrowserAwait',
                  kind: SourceHatchKind.waitingPage,
                  sourceRef: 'https://stop.test',
                  sourceName: '停止源',
                  url: 'https://stop.test/verify',
                  hostState: state,
                ),
                stop,
              )
              .then((value) => stoppedAnswer = value),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('打开页面'));
        await tester.pumpAndSettle();
        final stopId =
            (calls.lastWhere((c) => c.method == 'openHatch').arguments
                    as Map)['id']
                as int;

        Object? tlsAllowed;
        unawaited(
          invokeFromNative(tester, 'confirmHatchTls', {
            'id': stopId,
            'host': 'stop.test',
          }).then((v) => tlsAllowed = v),
        );
        await tester.pumpAndSettle();
        expect(find.text('证书校验失败'), findsOneWidget);

        stop.end();
        await tester.pumpAndSettle();
        expect(tlsAllowed, isFalse);
        expect(stoppedAnswer?.outcome, SourceHatchOutcome.ended);
        expect(find.text('证书校验失败'), findsNothing);
        expect(
          state.allowsInvalidCertificate('https://stop.test', 'stop.test'),
          isFalse,
        );
      },
    );

    testWidgets(
      'native hatch close or retirement dismisses active TLS dialog for both non-waiting and waiting sessions',
      (tester) async {
        await pumpApp(tester);
        final calls = <MethodCall>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (call) async {
            calls.add(call);
            return null;
          },
        );
        final state = SourceHostState();

        // 1. Non-waiting startBrowser (no caller stop): retiring/closing the
        //    GTK window must dismiss an active TLS prompt and store nothing.
        final presentFuture = LinuxSourceHatch().interact(
          SourceHatchRequest(
            member: 'java.startBrowser',
            kind: SourceHatchKind.page,
            sourceRef: 'https://retired-nb.test',
            sourceName: '非等待退休源',
            url: 'https://retired-nb.test/login',
            hostState: state,
          ),
          SourceHatchStop(),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('打开页面'));
        await tester.pumpAndSettle();
        expect((await presentFuture).outcome, SourceHatchOutcome.presented);
        final nbId =
            (calls.lastWhere((c) => c.method == 'openHatch').arguments
                    as Map)['id']
                as int;

        Object? nbTlsAllowed;
        unawaited(
          invokeFromNative(tester, 'confirmHatchTls', {
            'id': nbId,
            'host': 'retired-nb.test',
          }).then((v) => nbTlsAllowed = v),
        );
        await tester.pumpAndSettle();
        expect(find.text('证书校验失败'), findsOneWidget);

        await invokeFromNative(tester, 'hatchCompleted', {
          'id': nbId,
          'outcome': 'cancelled',
        });
        await tester.pumpAndSettle();
        expect(nbTlsAllowed, isFalse);
        expect(find.text('证书校验失败'), findsNothing);
        expect(
          state.allowsInvalidCertificate(
            'https://retired-nb.test',
            'retired-nb.test',
          ),
          isFalse,
        );

        // 2. Waiting startBrowserAwait: closing the GTK window directly (caller
        //    stop still active) must also dismiss the active TLS prompt.
        SourceHatchAnswer? waitAnswer;
        unawaited(
          LinuxSourceHatch()
              .interact(
                SourceHatchRequest(
                  member: 'java.startBrowserAwait',
                  kind: SourceHatchKind.waitingPage,
                  sourceRef: 'https://closed-wait.test',
                  sourceName: '关闭等待源',
                  url: 'https://closed-wait.test/verify',
                  hostState: state,
                ),
                SourceHatchStop(),
              )
              .then((v) => waitAnswer = v),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('打开页面'));
        await tester.pumpAndSettle();
        final waitId =
            (calls.lastWhere((c) => c.method == 'openHatch').arguments
                    as Map)['id']
                as int;

        Object? waitTlsAllowed;
        unawaited(
          invokeFromNative(tester, 'confirmHatchTls', {
            'id': waitId,
            'host': 'closed-wait.test',
          }).then((v) => waitTlsAllowed = v),
        );
        await tester.pumpAndSettle();
        expect(find.text('证书校验失败'), findsOneWidget);

        await invokeFromNative(tester, 'hatchCompleted', {
          'id': waitId,
          'outcome': 'closed',
        });
        await tester.pumpAndSettle();
        expect(waitTlsAllowed, isFalse);
        expect(waitAnswer?.outcome, SourceHatchOutcome.closed);
        expect(find.text('证书校验失败'), findsNothing);
        expect(
          state.allowsInvalidCertificate(
            'https://closed-wait.test',
            'closed-wait.test',
          ),
          isFalse,
        );
      },
    );

    testWidgets(
      'pipeline startBrowserAwait through LinuxSourceHatch transfers cookies to refetch and resumes owning search',
      (tester) => tester.runAsync(() async {
        await pumpApp(tester);
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (call) async {
            if (call.method == 'submitHatch') {
              final id = call.arguments as int;
              unawaited(
                invokeFromNative(tester, 'hatchCompleted', {
                  'id': id,
                  'outcome': 'answered',
                  'html': '',
                  'url': _pageUrl,
                  'cookies': 'sid=linux-verified',
                }),
              );
            }
            return null;
          },
        );
        installLinuxSourceHatch();
        final state = SourceHostState();
        final transport = _Transport();
        final pipeline = HtmlSourcePipeline(
          _source(
            'tag.h3@tag.a@text@js:java.startBrowserAwait("$_pageUrl", "验证").body()',
          ),
          transport,
          hostState: state,
        );

        final searchFuture = pipeline.search('书');
        // Wait for Rust/QuickJS host callback to open the Flutter confirmation dialog.
        for (var i = 0; i < 40 && find.text('打开页面').evaluate().isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
          await tester.pump();
        }
        expect(find.text('打开页面'), findsOneWidget);
        await tester.tap(find.text('打开页面'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.byKey(const ValueKey('hatch-page-done')), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('hatch-page-done')));
        await tester.pump();
        final hits = await searchFuture.timeout(const Duration(seconds: 5));
        await tester.pump(const Duration(milliseconds: 500));

        expect(hits.single.title, 'refetched:/verify');
        expect(transport.requests.last.headers['Cookie'], 'sid=linux-verified');
        expect(
          state.cookiesFor('http://source.test').cookiesFor(_pageUrl),
          'sid=linux-verified',
        );
      }),
    );
  });
}
