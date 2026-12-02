import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart' show Builder, Text, TextButton;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show SizedBox;
import 'package:flutter_test/flutter_test.dart';
import 'package:liber/domain/contracts.dart';
import 'package:liber/source/book_source_pipeline.dart'
    show SourceChapter, openBookSourcePipeline;
import 'package:liber/source/book_source_service.dart';
import 'package:liber/source/book_source_webview_adapter.dart';
import 'package:liber/source/html_source_pipeline.dart';
import 'package:liber/source/js_source_runtime.dart';
import 'package:liber/source/linux_book_source_webview_adapter.dart';
import 'package:liber/source/precise_search_page.dart';
import 'package:liber/source/source_host_dispatcher.dart';
import 'package:liber/source/source_host_state.dart';
import 'package:liber/source/source_tls_confirmation.dart';
import 'package:liber/source/source_url_rules.dart';
import 'package:liber/store/host_state.dart';
import 'package:liber/store/shelf.dart';
import 'package:liber/store/space_store.dart';
import 'package:liber/store/workspace.dart';

import 'l10n_support.dart';
import 'native_library.dart';
import 'space_test_support.dart';
import 'temp_directory.dart';

/// One recorded adapter operation, answering with [responseFor] or — when
/// [blocking] is set — never completing until the test answers or destroys it.
class _FakeAdapter implements BookSourceWebViewAdapter {
  _FakeAdapter(this.responseFor, {this.blocking = false});

  final Future<SourceWebViewResponse> Function(SourceWebViewRequest request)
  responseFor;
  final bool blocking;
  final requests = <SourceWebViewRequest>[];
  int destroys = 0;
  Completer<SourceWebViewResponse>? _pending;

  @override
  Future<SourceWebViewResponse> load(SourceWebViewRequest request) {
    requests.add(request);
    if (!blocking) return responseFor(request);
    final completer = Completer<SourceWebViewResponse>();
    _pending = completer;
    return completer.future;
  }

  @override
  void destroy() {
    destroys++;
    final pending = _pending;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(const SourceWebViewCancelled());
    }
  }

  @override
  bool get isDisposed => destroys > 0;

  @override
  bool get hasWebView => destroys == 0;
}

class _FakeFactory extends BookSourceWebViewAdapterFactory {
  _FakeFactory(this.adapter, {super.sourceRef = 'http://source.test'});
  final _FakeAdapter adapter;
  @override
  BookSourceWebViewAdapter create() => adapter;
}

/// A transport whose pages the WebView path must not be asked for.
class _Pages implements BookSourceTransport {
  _Pages([this.pages]);

  /// Per-path pages; a path that is not listed answers the search page the
  /// single-stage tests use.
  final Map<String, String>? pages;
  final requests = <String>[];
  @override
  Future<String> request({
    required BookSourceStage stage,
    required String path,
  }) async {
    requests.add(path);
    return pages?[Uri.parse(path).path] ??
        '<div class="item"><h3><a href="/book/">transport book</a></h3></div>';
  }
}

class _NoHttp implements SourceHttpTransport {
  @override
  Future<SourceHttpResponse> send(SourceHttpRequest request) async {
    throw StateError('Unexpected HTTP request to ${request.url}');
  }
}

Map<String, dynamic> _source({String searchUrl = '/search?key={{key}}'}) => {
  'bookSourceUrl': 'https://a.test',
  'bookSourceName': 'webview source',
  'searchUrl': searchUrl,
  'ruleSearch': {
    'bookList': 'class.item',
    'name': 'tag.h3@tag.a@text',
    'bookUrl': 'tag.a@href',
  },
};

/// A source whose TOC rule appends `,{…}` options to each chapter address — the
/// idiom imported sources use (`href##$##,{…}`) and the carrier #58 made work.
Map<String, dynamic> _chapterSource(
  String chapterUrlRule, {
  String? nextContentUrl,
}) => {
  'bookSourceUrl': 'https://a.test',
  'bookSourceName': 'chapter webview source',
  'ruleBookInfo': {'name': 'class.title@text', 'tocUrl': 'tag.a@href'},
  'ruleToc': {
    'chapterList': 'class.chapter',
    'chapterName': 'tag.a@text',
    'chapterUrl': chapterUrlRule,
  },
  'ruleContent': {
    'content': 'class.body@text',
    'nextContentUrl': ?nextContentUrl,
  },
};

const _bookPage = '<div class="title">书</div><a href="/toc/1">目录</a>';
const _tocPage = '<div class="chapter"><a href="/chapter/1">第一章</a></div>';
const _renderedChapter = '<div class="body">渲染正文</div>';
const _httpChapter = '<div class="body">纯正文</div>';
const _chapterOptions =
    ',{"webView":true,"webJs":"document.body.innerText","webViewDelayTime":25}';

HtmlBook _chapterHit() =>
    HtmlBook(url: Uri.parse('https://a.test/book/1'), title: '书');

const _renderedBook =
    '<div class="item"><h3><a href="/book/">rendered book</a></h3></div>';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  _linuxChannelTests(binding.defaultBinaryMessenger);

  setUpAll(
    () => InProcessSourceScriptRuntime.initialize(
      libraryPath: nativeLibraryPath(),
    ),
  );
  tearDownAll(InProcessSourceScriptRuntime.dispose);
  tearDown(() => BookSourceWebViewAdapterFactory.engineBinding = null);

  test('the WebView path refuses by name where no engine is installed', () {
    final factory = BookSourceWebViewAdapterFactory(sourceRef: 'x');
    // A gate, a tool and a unit test run the model layer on a plain Dart VM,
    // which cannot link the platform plugin; the refusal names that, rather than
    // failing as a null dereference.
    expect(() => factory.create(), throwsA(isA<SourceWebViewUnavailable>()));
    // The per-source, per-host TLS exception is only honoured for the pair it
    // was confirmed for (ADR 0011 §5), and never for an empty host.
    expect(factory.allowsInvalidCertificate('a.test'), isFalse);
    expect(
      BookSourceWebViewAdapterFactory(
        sourceRef: 'http://source.test',
        hostState: SourceHostState(),
      ).allowsInvalidCertificate(''),
      isFalse,
    );
  });

  test(
    'rendered HTML and JSON paths keep only the supplied stored lease',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'liber-webview-factory-',
      );
      addTearDown(() => deleteTempDirectory(root));
      final workspace = await Workspace.open(
        root: root,
        linuxWebViewProfiles: true,
      );
      addTearDown(workspace.close);
      final space = await workspace.openSpace();
      final html = _source(searchUrl: '/search,{"webView":true}');
      final json = {
        ..._source(searchUrl: '/search-json,{"webView":true}'),
        'bookSourceUrl': 'https://a.test/another-source',
        'ruleSearch': {
          'bookList': r'@JSON:$[*]',
          'name': r'$.title',
          'bookUrl': r'$.url',
        },
      };
      await space.putSourceJson(html);
      await space.putSourceJson(json);
      final saved = await ShelfService(space).sources();
      final factories = <BookSourceWebViewAdapterFactory>[];
      BookSourceWebViewAdapterFactory.engineBinding = (scope) {
        factories.add(scope);
        return _FakeAdapter((request) async {
          final body = request.url!.endsWith('/search-json')
              ? '[{"title":"JSON book","url":"/book/"}]'
              : _renderedBook;
          return SourceWebViewResponse.page(request.url!, body);
        });
      };
      for (final source in saved) {
        final hits = await openBookSourcePipeline(
          source.data,
          _Pages(),
          linuxWebViewLease: source.linuxWebViewLease,
        ).search('keyword');
        expect(hits, hasLength(1));
        expect(
          factories.last.linuxWebViewLease,
          same(source.linuxWebViewLease),
        );
        expect(factories.last.sourceRef, source.id);
      }
      await openBookSourcePipeline(html, _Pages()).search('trial');
      expect(factories.last.linuxWebViewLease, isNull);
    },
  );

  testWidgets(
    'precise search opens the stored WebView partition',
    (tester) => tester.runAsync(() async {
      final root = await Directory.systemTemp.createTemp(
        'liber-precise-lease-',
      );
      addTearDown(() => deleteTempDirectory(root));
      final workspace = await Workspace.open(
        root: root,
        linuxWebViewProfiles: true,
      );
      addTearDown(workspace.close);
      final store = await workspace.openSpace();
      final source = _source(searchUrl: '/search,{"webView":true}');
      await store.putSourceJson(source);
      final called = Completer<BookSourceWebViewAdapterFactory>();
      BookSourceWebViewAdapterFactory.engineBinding = (factory) {
        called.complete(factory);
        return _FakeAdapter(
          (request) async =>
              SourceWebViewResponse.page(request.url!, _renderedBook),
        );
      };
      await tester.pumpWidget(
        localizedApp(
          home: PreciseSearchPage(
            service: ShelfService(store),
            initialName: 'rendered book',
            transport: _Pages(),
          ),
        ),
      );
      final factory = await called.future.timeout(const Duration(seconds: 8));
      final lease = factory.linuxWebViewLease;
      expect(lease, isNotNull);
      expect(lease!.sourceRef, source['bookSourceUrl']);
      expect(await store.reserveLinuxWebViewProfile(lease), isNotEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(tester.takeException(), isNull);
    }),
  );

  test(
    'direct Java WebView inherits the session lease, not the script key',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'liber-direct-webview-',
      );
      addTearDown(() => deleteTempDirectory(root));
      final workspace = await Workspace.open(
        root: root,
        linuxWebViewProfiles: true,
      );
      addTearDown(workspace.close);
      final space = await workspace.openSpace();
      await space.putSourceJson(_source());
      final saved = (await ShelfService(space).sources()).single;
      final host = SourceHostDispatcher(
        transport: _NoHttp(),
        sourceRef: saved.id,
        linuxWebViewLease: saved.linuxWebViewLease,
      );
      final runtime = InProcessSourceScriptRuntime(dispatcher: host);
      final factories = <BookSourceWebViewAdapterFactory>[];
      BookSourceWebViewAdapterFactory.engineBinding = (scope) {
        factories.add(scope);
        return _FakeAdapter(
          (request) async =>
              SourceWebViewResponse.page(request.url!, 'rendered'),
        );
      };
      expect(
        await runtime.evaluate(
          source: 'java.webView(null, "https://a.test/page", null)',
          input: {'sourceKey': 'https://a.test/forged'},
          timeout: const Duration(seconds: 5),
        ),
        'rendered',
      );
      expect(factories.single.sourceRef, saved.id);
      expect(factories.single.linuxWebViewLease, same(saved.linuxWebViewLease));
    },
  );

  test('the response keeps the frozen placeholder and synthetic redirect', () {
    expect(
      SourceWebViewResponse.page('not a url', 'body').url,
      'http://localhost/',
    );
    expect(
      SourceWebViewResponse.page('https://a.test/x', 'b').priorCode,
      isNull,
    );
    final redirected = SourceWebViewResponse.redirected(
      pageUrl: 'https://a.test/final',
      originUrl: 'https://a.test/start',
      body: 'b',
    );
    expect(redirected.code, 200);
    expect(redirected.priorCode, 302);
    expect(redirected.priorUrl, 'https://a.test/start');
  });

  test('a stage without the option goes over the transport', () async {
    final adapter = _FakeAdapter(
      (request) async =>
          SourceWebViewResponse.page(request.url!, _renderedBook),
    );
    final transport = _Pages();
    final pipeline = HtmlSourcePipeline(
      _source(),
      transport,
      webViewFactory: _FakeFactory(adapter),
    );
    final hits = await pipeline.search('keyword');
    expect(hits.single.title, 'transport book');
    expect(adapter.requests, isEmpty);
  });

  test('webView:true renders the stage through the adapter', () async {
    final adapter = _FakeAdapter(
      (request) async =>
          SourceWebViewResponse.page(request.url!, _renderedBook),
    );
    final transport = _Pages();
    final pipeline = HtmlSourcePipeline(
      _source(
        searchUrl:
            '/search?key={{key}},{"webView":true,"webJs":"document.title","webViewDelayTime":10}',
      ),
      transport,
      webViewFactory: _FakeFactory(adapter),
    );
    final hits = await pipeline.search('keyword');
    expect(hits.single.title, 'rendered book');
    expect(adapter.requests, hasLength(1));
    final request = adapter.requests.single;
    expect(request.url, 'https://a.test/search?key=keyword');
    expect(request.javaScript, 'document.title');
    expect(request.delayTime, 10);
    // The WebView path replaces the HTTP fetch for that stage, so the transport
    // saw nothing.
    expect(transport.requests, isEmpty);
  });

  test(
    'a chapter address carrying ,{webView:true} renders the content stage',
    () async {
      final adapter = _FakeAdapter(
        (request) async =>
            SourceWebViewResponse.page(request.url!, _renderedChapter),
      );
      final transport = _Pages({'/book/1': _bookPage, '/toc/1': _tocPage});
      final pipeline = HtmlSourcePipeline(
        _chapterSource('tag.a@href##\$##$_chapterOptions'),
        transport,
        webViewFactory: _FakeFactory(adapter),
      );
      final (_, chapters) = await pipeline.details(_chapterHit());

      // The TOC's own address text is what the chapter carries, options included,
      // and the request target is the resolved URL beside it.
      expect(chapters.single.address, '/chapter/1$_chapterOptions');
      expect('${chapters.single.url}', 'https://a.test/chapter/1');
      expect(chapters.single.options.webView, isTrue);

      final body = await pipeline.chapter(chapters.single);
      expect(body.text, '渲染正文');
      // The content stage is the stage that used the chapter's options, and the
      // request targets the bare URL.
      expect(adapter.requests, hasLength(1));
      expect(adapter.requests.single.url, 'https://a.test/chapter/1');
      expect(adapter.requests.single.javaScript, 'document.body.innerText');
      expect(adapter.requests.single.delayTime, 25);
      expect(transport.requests, isNot(contains('https://a.test/chapter/1')));
    },
  );

  test('a leniently written chapter option tail is applied', () async {
    // `webView:true` and `{'webJs': …}` are what imported sources write; strict
    // JSON rejects both, Gson (and now this reader) accept both.
    final adapter = _FakeAdapter(
      (request) async =>
          SourceWebViewResponse.page(request.url!, _renderedChapter),
    );
    final transport = _Pages({'/book/1': _bookPage, '/toc/1': _tocPage});
    final pipeline = HtmlSourcePipeline(
      _chapterSource("tag.a@href##\$##,{webView:true,webJs:'document.title'}"),
      transport,
      webViewFactory: _FakeFactory(adapter),
    );
    final (_, chapters) = await pipeline.details(_chapterHit());
    await pipeline.chapter(chapters.single);

    expect(adapter.requests.single.javaScript, 'document.title');
  });

  test('an unreadable chapter option tail fetches the bare URL', () async {
    // A tail the reader cannot read applies no option instead of failing the
    // chapter, the frozen `AnalyzeUrl.kt:222` behaviour.
    final adapter = _FakeAdapter(
      (request) async => throw StateError('the WebView path must not run'),
    );
    final transport = _Pages({
      '/book/1': _bookPage,
      '/toc/1': _tocPage,
      '/chapter/1': _httpChapter,
    });
    final pipeline = HtmlSourcePipeline(
      _chapterSource('tag.a@href##\$##,{webView:'),
      transport,
      webViewFactory: _FakeFactory(adapter),
    );
    final (_, chapters) = await pipeline.details(_chapterHit());
    final body = await pipeline.chapter(chapters.single);

    expect(body.text, '纯正文');
    expect(transport.requests, contains('https://a.test/chapter/1'));
    expect(adapter.requests, isEmpty);
  });

  test(
    'a chapter address without options keeps the HTTP content request',
    () async {
      final adapter = _FakeAdapter(
        (request) async => throw StateError('the WebView path must not run'),
      );
      final transport = _Pages({
        '/book/1': _bookPage,
        '/toc/1': _tocPage,
        '/chapter/1': _httpChapter,
      });
      final pipeline = HtmlSourcePipeline(
        _chapterSource('tag.a@href'),
        transport,
        webViewFactory: _FakeFactory(adapter),
      );
      final (_, chapters) = await pipeline.details(_chapterHit());
      expect(chapters.single.address, '/chapter/1');
      expect(chapters.single.options.webView, isFalse);
      // No option at all: the request is the one this stage has always made
      // (`SourceUrlOptions(retry: 0)` was every field's default).
      final options = chapters.single.options;
      expect(options.method, 'GET');
      expect(options.headers, isEmpty);
      expect(options.body, isNull);
      expect(options.retry, 0);
      expect(options.charset, isNull);
      expect(options.webJs, isNull);
      expect(options.webViewDelayTime, 0);

      final body = await pipeline.chapter(chapters.single);
      expect(body.text, '纯正文');
      expect(transport.requests, contains('https://a.test/chapter/1'));
      expect(adapter.requests, isEmpty);
    },
  );

  test(
    'HTML refuses an unsupported chapter option at the actual fetch',
    () async {
      const tail = ',{"unsupportedTestOption":true}';
      final pages = _Pages({'/book/1': _bookPage, '/toc/1': _tocPage});
      final pipeline = HtmlSourcePipeline(
        _chapterSource('tag.a@href##\$##$tail'),
        pages,
      );
      final (book, chapters) = await pipeline.details(_chapterHit());
      final chapter = chapters.single;
      expect(chapter.persistedAddress, endsWith(tail));
      final reopened = SourceChapter.fromAddress(
        chapter.name,
        chapter.persistedAddress,
        bookUrl: book.url,
        chapterKey: chapter.storeKey,
      );
      for (final candidate in [chapter, reopened]) {
        await expectLater(
          pipeline.chapter(candidate, book: book),
          throwsA(
            isA<UnsupportedError>().having(
              (error) => error.message,
              'option name',
              contains('unsupportedTestOption'),
            ),
          ),
        );
      }
      expect(pages.requests.map((url) => Uri.parse(url).path), [
        '/book/1',
        '/toc/1',
      ]);
    },
  );
  test(
    'a chapter address survives the shelf and comes back with its options',
    () async {
      final space = await TestSpace.create();
      try {
        final shelf = ShelfService(space.store);
        final adapter = _FakeAdapter(
          (request) async =>
              SourceWebViewResponse.page(request.url!, _renderedChapter),
        );
        final source = _chapterSource('tag.a@href##\$##$_chapterOptions');

        // The TOC's chapters are what the shelf writes; after that the rows are
        // the only carrier left.
        final first = HtmlSourcePipeline(
          source,
          _Pages({'/book/1': _bookPage, '/toc/1': _tocPage}),
          webViewFactory: _FakeFactory(adapter),
        );
        final (detail, chapters) = await first.details(_chapterHit());
        await shelf.add(source, detail, chapters);

        // A restart: a new store handle, a fresh pipeline, the stored rows only.
        final store = await space.reopen();
        final entry = (await ShelfService(
          store,
        ).find('https://a.test', '${detail.url}'))!;
        final row = entry.chapters.single;
        expect(row.chapterKey, 'https://a.test/chapter/1');
        expect(row.url, 'https://a.test/chapter/1$_chapterOptions');

        // The chapter the row describes keeps its options, and the content stage
        // of a fresh pipeline renders through the adapter because of them.
        final rebuilt = SourceChapter.fromAddress(
          row.name,
          row.url ?? row.chapterKey,
        );
        expect(rebuilt.options.webView, isTrue);
        final second = HtmlSourcePipeline(
          source,
          _Pages({'/chapter/1': _httpChapter}),
          webViewFactory: _FakeFactory(adapter),
        );
        final body = await second.chapter(rebuilt);
        expect(body.text, '渲染正文');
        expect(adapter.requests, hasLength(1));
        expect(adapter.requests.single.url, 'https://a.test/chapter/1');
        expect(adapter.requests.single.javaScript, 'document.body.innerText');
        expect(adapter.requests.single.delayTime, 25);
      } finally {
        await space.delete();
      }
    },
  );

  test('a next content page applies its own address options', () async {
    final adapter = _FakeAdapter(
      (request) async => SourceWebViewResponse.page(
        request.url!,
        '<div class="body">第二页渲染</div>',
      ),
    );
    final transport = _Pages({
      '/book/1': _bookPage,
      '/toc/1': _tocPage,
      '/chapter/1':
          '<div class="body">第一页</div>'
          '<a class="next" href="/chapter/2,{&quot;webView&quot;:true}">下一页</a>',
      '/chapter/2': '<div class="body">第二页纯 HTTP</div>',
    });
    final pipeline = HtmlSourcePipeline(
      _chapterSource('tag.a@href', nextContentUrl: 'class.next@href'),
      transport,
      webViewFactory: _FakeFactory(adapter),
    );
    final (_, chapters) = await pipeline.details(_chapterHit());
    final body = await pipeline.chapter(chapters.single);

    expect(body.pages, 2);
    expect(body.text, '第一页\n第二页渲染');
    expect(adapter.requests.single.url, 'https://a.test/chapter/2');
    expect(transport.requests, isNot(contains('https://a.test/chapter/2')));
  });

  test('a missing HTML toc URL value can append a fallback', () async {
    final source = _chapterSource('tag.a@href');
    source['ruleBookInfo'] = {
      'name': 'class.title@text',
      'tocUrl': 'class.missing@href##\$##/toc',
    };
    final transport = _Pages({
      '/book/1': '<div class="title">书</div>',
      '/toc': _tocPage,
    });
    final pipeline = HtmlSourcePipeline(source, transport);
    final (_, chapters) = await pipeline.details(_chapterHit());
    expect(chapters.single.url, Uri.parse('https://a.test/chapter/1'));
    expect(transport.requests, contains('https://a.test/toc'));
  });

  test(
    'unmatched search and chapter URL fields append their URL fallback',
    () async {
      final source = _chapterSource('a.absent@href##\$##/chapter/1');
      source['searchUrl'] = '/search?key={{key}}';
      source['ruleSearch'] = {
        'bookList': 'class.item',
        'name': 'tag.h3@tag.a@text',
        'bookUrl': 'a.absent@href##\$##/book/1',
      };
      final transport = _Pages({
        '/search': '<div class="item"><h3><a>书</a></h3></div>',
        '/book/1': _bookPage,
        '/toc/1': _tocPage,
        '/chapter/1': _httpChapter,
      });
      final pipeline = HtmlSourcePipeline(source, transport);
      final hits = await pipeline.search('书');
      expect(hits.single.url, Uri.parse('https://a.test/book/1'));
      final (_, chapters) = await pipeline.details(hits.single);
      expect(chapters.single.url, Uri.parse('https://a.test/chapter/1'));
      expect((await pipeline.chapter(chapters.single)).text, '纯正文');
    },
  );

  test('an absent next page append rule stops after the first page', () async {
    final transport = _Pages({
      '/book/1': _bookPage,
      '/toc/1': _tocPage,
      '/chapter/1': '<div class="body">第一页</div>',
    });
    final pipeline = HtmlSourcePipeline(
      _chapterSource(
        'tag.a@href',
        nextContentUrl: 'class.next@href##\$##,{"webView":true}',
      ),
      transport,
    );
    final (_, chapters) = await pipeline.details(_chapterHit());
    final body = await pipeline.chapter(chapters.single);
    expect(body.pages, 1);
    expect(body.text, '第一页');
    expect(
      transport.requests.where((url) => url.endsWith('/chapter/1')),
      hasLength(1),
    );
  });

  test('a matched next page append rule still carries its options', () async {
    final adapter = _FakeAdapter(
      (request) async => SourceWebViewResponse.page(
        request.url!,
        '<div class="body">第二页渲染</div>',
      ),
    );
    final transport = _Pages({
      '/book/1': _bookPage,
      '/toc/1': _tocPage,
      '/chapter/1':
          '<div class="body">第一页</div><a class="next" href="/chapter/2">下一页</a>',
    });
    final pipeline = HtmlSourcePipeline(
      _chapterSource(
        'tag.a@href',
        nextContentUrl: 'class.next@href##\$##,{"webView":true}',
      ),
      transport,
      webViewFactory: _FakeFactory(adapter),
    );
    final (_, chapters) = await pipeline.details(_chapterHit());
    final body = await pipeline.chapter(chapters.single);
    expect(body.text, '第一页\n第二页渲染');
    expect(body.pages, 2);
    expect(adapter.requests.single.url, 'https://a.test/chapter/2');
  });

  test('cancelling a rendered stage destroys the adapter', () async {
    final adapter = _FakeAdapter(
      (request) async =>
          SourceWebViewResponse.page(request.url!, _renderedBook),
      blocking: true,
    );
    final pipeline = HtmlSourcePipeline(
      _source(searchUrl: '/search?key={{key}},{"webView":true}'),
      _Pages(),
      webViewFactory: _FakeFactory(adapter),
    );
    final pending = pipeline.search('keyword');
    await Future<void>.delayed(Duration.zero);
    expect(adapter.requests, hasLength(1));
    pipeline.cancel();
    await expectLater(pending, throwsA(isA<SourceRequestCancelled>()));
    expect(adapter.destroys, greaterThan(0));
  });

  test('java.webView* run through the source-scoped factory', () async {
    final adapter = _FakeAdapter((request) async {
      if (request.sourceRegex != null) {
        return SourceWebViewResponse.page(
          request.url!,
          'https://a.test/res.js',
        );
      }
      if (request.overrideUrlRegex != null) {
        return SourceWebViewResponse.page(request.url!, 'https://a.test/next');
      }
      return SourceWebViewResponse.page(
        request.url ?? 'http://localhost/',
        'rendered:${request.javaScript}',
      );
    });
    final runtime = InProcessSourceScriptRuntime(
      webViewFactory: _FakeFactory(adapter),
    );
    Future<Object?> run(String script) => runtime.evaluate(
      source: script,
      input: {'sourceKey': 'http://source.test'},
      timeout: const Duration(seconds: 5),
    );
    expect(
      await run('java.webView("<html></html>", "https://a.test/page", "1+1")'),
      'rendered:1+1',
    );
    expect(
      await run(
        'java.webViewGetSource(null, "https://a.test/page", null, "res[.]js")',
      ),
      'https://a.test/res.js',
    );
    expect(
      await run(
        'java.webViewGetOverrideUrl(null, "https://a.test/page", null, "next")',
      ),
      'https://a.test/next',
    );
    expect(adapter.requests.first.html, '<html></html>');
    expect(adapter.requests.first.url, 'https://a.test/page');
    expect(adapter.requests[1].sourceRegex, 'res[.]js');
    expect(adapter.requests[2].overrideUrlRegex, 'next');
  });

  test('java.webView refuses by name without a source session', () async {
    final runtime = InProcessSourceScriptRuntime();
    await expectLater(
      runtime.evaluate(
        source: 'java.webView("<html></html>", "https://a.test/page", null)',
        input: {'sourceKey': 'http://source.test'},
        timeout: const Duration(seconds: 5),
      ),
      throwsA(
        predicate(
          (Object? error) => '$error'.contains(
            'webView is unavailable without a source session',
          ),
        ),
      ),
    );
  });

  test('the user-confirmed hatches refuse with the policy category', () async {
    final runtime = InProcessSourceScriptRuntime();
    Future<Object?> run(String script) => runtime.evaluate(
      source: script,
      input: {'sourceKey': 'http://source.test'},
      timeout: const Duration(seconds: 5),
    );
    const members = <String>[
      'java.startBrowser',
      'java.startBrowserAwait',
      'java.getVerificationCode',
      'java.openUrl',
    ];
    for (final member in members) {
      await expectLater(
        run('$member("https://a.test/verify")'),
        throwsA(
          isA<SourceScriptError>()
              .having((error) => error.category, 'category', 'policy')
              .having((error) => error.message, 'message', contains(member)),
        ),
      );
    }
    expect(
      runtime.messages.where((message) => message.kind == 'refused'),
      hasLength(members.length),
    );
  });
}

void _linuxChannelTests(TestDefaultBinaryMessenger messenger) {
  // This exercises the Dart binding/messenger contract, not GTK or WebKitGTK.
  const channel = MethodChannel('liber/linux_book_source_webview');
  const start = 'http://127.0.0.1:34001/start';
  const target = 'http://127.0.0.1:34001/final/index';
  const get = SourceWebViewRequest(url: start);

  LinuxBookSourceWebViewAdapter adapter() => LinuxBookSourceWebViewAdapter(
    BookSourceWebViewAdapterFactory(sourceRef: start, userAgent: 'scope UA'),
  );

  Future<SpaceStore> openTrackedSpace() async {
    final root = await Directory.systemTemp.createTemp(
      'liber-native-partition-',
    );
    addTearDown(() => deleteTempDirectory(root));
    final workspace = await Workspace.open(
      root: root,
      linuxWebViewProfiles: true,
      retireLinuxWebViewProfile: LinuxBookSourceWebViewAdapter.retireProfile,
    );
    addTearDown(workspace.close);
    return workspace.openSpace();
  }

  Map<String, Object> page(
    String url,
    String body, {
    bool redirected = false,
    String? cookies,
  }) => {
    'url': url,
    'body': Uint8List.fromList(utf8.encode(body)),
    'redirected': redirected,
    'cookies': ?cookies,
  };

  group('Linux WebView channel', () {
    tearDown(() => messenger.setMockMethodCallHandler(channel, null));

    test(
      'factory binding sends direct GET headers and maps final DOM',
      () async {
        final calls = <MethodCall>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return call.method == 'load'
              ? page(target, '<html>rendered\u0000正文</html>', redirected: true)
              : null;
        });
        installLinuxBookSourceWebViewAdapter();
        final view = BookSourceWebViewAdapterFactory(sourceRef: start).create();
        final result = await view.load(
          const SourceWebViewRequest(
            url: start,
            headers: {
              'CoOkIe': 'do not send',
              'uSeR-aGeNt': 'configured UA',
              'X-Source': 'reading',
            },
            delayTime: 10,
          ),
        );
        final request = calls.first.arguments as Map;
        expect(request, {
          'id': calls.last.arguments,
          'url': start,
          'headers': {'X-Source': 'reading'},
          'userAgent': 'configured UA',
          'script': 'document.documentElement.outerHTML',
          'delayTime': 10,
        });
        expect(result.url, target);
        expect(result.priorUrl, start);
        expect(result.priorCode, 302);
        expect(result.body, '<html>rendered\u0000正文</html>');
        expect(view.isDisposed, isTrue);
        expect(view.hasWebView, isFalse);
        view.destroy();
        expect(calls.map((c) => c.method), ['create', 'load']);
      },
    );

    test(
      'stored adapter sends only its space and committed profile id',
      () async {
        final space = await openTrackedSpace();
        final shelf = ShelfService(space);
        await space.putSourceJson(_source());
        final saved = (await shelf.sources()).single;
        final calls = <MethodCall>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          if (call.method == 'checkAvailability') {
            expect(call.arguments, isNull);
          }
          return call.method == 'load' ? page(target, 'rendered') : null;
        });
        installLinuxBookSourceWebViewAdapter();
        final factory = BookSourceWebViewAdapterFactory(
          sourceRef: 'https://different-raw-key.invalid',
          linuxWebViewLease: saved.linuxWebViewLease!,
        );
        await expectLater(
          factory.create().load(
            const SourceWebViewRequest(url: 'file:///tmp/a'),
          ),
          throwsArgumentError,
        );
        expect(calls, isEmpty);
        expect(await space.setting('linuxWebViewProfile.v1.sequence'), isNull);

        const loadMethods = ['checkAvailability', 'create', 'load'];
        for (var i = 0; i < 2; i++) {
          expect((await factory.create().load(get)).body, 'rendered');
        }
        expect(calls.map((call) => call.method), [
          ...loadMethods,
          ...loadMethods,
        ]);
        final creates = calls.where((call) => call.method == 'create').toList();
        final old = (creates.first.arguments as Map)['partition'] as Map;
        expect(old, {
          'spaceId': space.spaceId,
          'profileId': matches(RegExp(r'^[0-9a-f]{32}$')),
        });
        expect((creates.last.arguments as Map)['partition'], old);
        await shelf.deleteSource(saved.id);
        expect(calls.last.method, 'retireProfile');
        expect(calls.last.arguments, old);
        await space.putSourceJson(saved.data);
        final count = calls.length;
        await expectLater(factory.create().load(get), throwsStateError);
        expect(calls.skip(count).map((call) => call.method), [
          'checkAvailability',
        ]);

        final reimported = (await shelf.sources()).single;
        final freshFactory = BookSourceWebViewAdapterFactory(
          sourceRef: saved.id,
          linuxWebViewLease: reimported.linuxWebViewLease!,
        );
        final freshStart = calls.length;
        await freshFactory.create().load(get);
        expect(calls.skip(freshStart).map((call) => call.method), loadMethods);
        final fresh =
            (calls[freshStart + 1].arguments as Map)['partition'] as Map;
        expect(fresh['profileId'], isNot(old['profileId']));

        // Deletion must still retire an existing ID in a no-WebKitGTK build.
        messenger.setMockMethodCallHandler(channel, null);
        await shelf.deleteSource(saved.id);
        expect(await space.retiredLinuxWebViewProfiles(), [
          old['profileId'],
          fresh['profileId'],
        ]);
      },
    );

    test(
      'POST-bootstrap HTML uses the response URL and configured script',
      () async {
        Map? request;
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'create') request = call.arguments as Map;
          return call.method == 'load' ? page(target, 'rendered') : null;
        });
        installLinuxBookSourceWebViewAdapter();
        final loaded = await loadSourceWebView(
          factory: BookSourceWebViewAdapterFactory(
            sourceRef: start,
            userAgent: 'scope UA',
          ),
          options: const SourceUrlOptions(webJs: 'document.title'),
          url: Uri.parse(start),
          method: 'POST',
          headers: {'X-Bootstrap': 'already sent over HTTP'},
          cancellation: SourceCancellation(),
          bootstrap: () async => SourceHttpResponse(
            url: Uri.parse(target),
            body: '<title>rendered</title>',
            statusCode: 200,
            headers: const {},
          ),
        );
        expect(request, containsPair('url', target));
        expect(request, containsPair('html', '<title>rendered</title>'));
        expect(request, containsPair('headers', isEmpty));
        expect(request, containsPair('userAgent', 'scope UA'));
        expect(request, containsPair('script', 'document.title'));
        expect(loaded, (url: Uri.parse(target), body: 'rendered'));
      },
    );

    test(
      'empty POST bootstrap loads the effective response URL as GET',
      () async {
        final calls = <MethodCall>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return call.method == 'load' ? page(target, 'rendered GET') : null;
        });
        installLinuxBookSourceWebViewAdapter();
        final loaded = await loadSourceWebView(
          factory: BookSourceWebViewAdapterFactory(sourceRef: start),
          options: const SourceUrlOptions(),
          url: Uri.parse(start),
          method: 'POST',
          headers: {
            'X-Source': 'preserve on GET',
            'User-Agent': 'configured UA',
            'Cookie': 'do not send',
          },
          cancellation: SourceCancellation(),
          bootstrap: () async => SourceHttpResponse(
            url: Uri.parse(target),
            body: '',
            statusCode: 200,
            headers: const {},
          ),
        );
        expect(calls.map((call) => call.method), ['create', 'load']);
        final request = calls.first.arguments as Map;
        expect(request, containsPair('url', target));
        expect(request.keys, isNot(contains('html')));
        expect(
          request,
          containsPair('headers', {'X-Source': 'preserve on GET'}),
        );
        expect(request, containsPair('userAgent', 'configured UA'));
        expect(loaded, (url: Uri.parse(target), body: 'rendered GET'));
      },
    );

    test(
      'inline HTML without a base keeps the frozen placeholder URL',
      () async {
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'create') {
            expect(call.arguments, containsPair('url', ''));
            expect(call.arguments, containsPair('html', '<p>inline</p>'));
          }
          return call.method == 'load' ? page('about:blank', '') : null;
        });
        final result = await adapter().load(
          const SourceWebViewRequest(html: '<p>inline</p>', javaScript: "''"),
        );
        expect(result.url, 'http://localhost/');
        expect(result.body, '');
      },
    );

    for (final (mode, request, pattern) in [
      (
        'sourceRegex',
        const SourceWebViewRequest(
          url: start,
          sourceRegex: r'.*/asset\?token=abc',
          overrideUrlRegex: ' \t',
        ),
        r'.*/asset\?token=abc',
      ),
      (
        'overrideUrlRegex',
        const SourceWebViewRequest(
          url: start,
          html: '',
          javaScript: '',
          overrideUrlRegex: ' .*/asset ',
        ),
        ' .*/asset ',
      ),
    ]) {
      test(
        '$mode sends only its pattern and returns the matched URL',
        () async {
          final calls = <MethodCall>[];
          const matched = '$target?token=abc';
          messenger.setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return call.method == 'load' ? page(start, matched) : null;
          });
          final view = adapter();
          final result = await view.load(request);
          expect(calls.map((c) => c.method), ['create', 'load']);
          expect(calls.first.arguments, {
            'id': calls.last.arguments,
            'url': start,
            'headers': <String, String>{},
            'userAgent': 'scope UA',
            mode: pattern,
            'delayTime': 0,
          });
          expect(result.url, start);
          expect(result.body, matched);
          expect(result.code, 200);
          expect(result.priorCode, isNull);
          expect(result.priorUrl, isNull);
          expect(view.isDisposed, isTrue);
          expect(view.hasWebView, isFalse);
          view.destroy();
          expect(calls.map((c) => c.method), ['create', 'load']);
        },
      );
    }

    test('blank regexes leave DOM rendering unchanged', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'create') {
          final args = call.arguments as Map;
          expect(args, containsPair('script', 'document.title'));
          expect(args.keys, isNot(contains('sourceRegex')));
          expect(args.keys, isNot(contains('overrideUrlRegex')));
        }
        return call.method == 'load' ? page(start, 'DOM result') : null;
      });
      final result = await adapter().load(
        const SourceWebViewRequest(
          url: start,
          sourceRegex: '  ',
          overrideUrlRegex: '\t\n',
          javaScript: 'document.title',
        ),
      );
      expect(result.body, 'DOM result');
    });

    test('missing native module fails by name only on rendered use', () async {
      final view = adapter();
      await expectLater(
        view.load(get),
        throwsA(isA<SourceWebViewUnavailable>()),
      );
      expect(view.isDisposed, isTrue);
      expect(view.hasWebView, isFalse);
    });

    for (final (leaseState, stale) in [('current', false), ('stale', true)]) {
      test(
        'missing native module does not mint a profile for a $leaseState stored lease',
        () async {
          final space = await openTrackedSpace();
          await space.putSourceJson(_source());
          final shelf = ShelfService(space);
          final saved = (await shelf.sources()).single;
          if (stale) {
            await shelf.deleteSource(saved.id);
            await space.putSourceJson(saved.data);
          }
          final profileKey = 'linuxWebViewProfile.v1:${saved.id}';
          final profileBefore = await space.setting(profileKey);
          final view = LinuxBookSourceWebViewAdapter(
            BookSourceWebViewAdapterFactory(
              sourceRef: saved.id,
              linuxWebViewLease: saved.linuxWebViewLease!,
            ),
          );

          // Leave the messenger unhandled as on a build without WebKitGTK.
          await expectLater(
            view.load(get),
            throwsA(isA<SourceWebViewUnavailable>()),
          );
          expect(
            await space.setting('linuxWebViewProfile.v1.sequence'),
            isNull,
          );
          expect(await space.setting(profileKey), profileBefore);
        },
      );
    }

    test(
      'rejects unsupported or non-HTTP(S) requests before creation',
      () async {
        final calls = <String>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call.method);
          return null;
        });
        const unsupported = {
          'only one of sourceRegex or overrideUrlRegex': SourceWebViewRequest(
            url: start,
            sourceRegex: '.+',
            overrideUrlRegex: '.+',
          ),
          'inline HTML': SourceWebViewRequest(
            url: start,
            html: '<p>inline</p>',
            sourceRegex: '.+',
          ),
          'supplied JavaScript': SourceWebViewRequest(
            url: start,
            javaScript: 'location.assign("/final/index")',
            overrideUrlRegex: '.+',
          ),
          'UTF-8': SourceWebViewRequest(html: '<p>inline</p>', encoding: 'GBK'),
        };
        for (final entry in unsupported.entries) {
          await expectLater(
            adapter().load(entry.value),
            throwsA(
              isA<UnsupportedError>().having(
                (e) => e.message,
                'message',
                contains(entry.key),
              ),
            ),
          );
        }
        for (final url in [
          'file:///tmp/source',
          'content://provider/page',
          'https:/missing-host',
        ]) {
          await expectLater(
            adapter().load(SourceWebViewRequest(url: url)),
            throwsArgumentError,
          );
        }
        for (final request in [
          const SourceWebViewRequest(sourceRegex: '.+'),
          const SourceWebViewRequest(url: 'file:///tmp/a', sourceRegex: '.+'),
          const SourceWebViewRequest(url: start, sourceRegex: '.+\u0000'),
          SourceWebViewRequest(url: start, overrideUrlRegex: 'é' * 2049),
        ]) {
          await expectLater(adapter().load(request), throwsArgumentError);
        }
        expect(calls, isEmpty);
      },
    );

    test(
      'cancel while checking availability does not reserve a profile',
      () async {
        final space = await openTrackedSpace();
        await space.putSourceJson(_source());
        final saved = (await ShelfService(space).sources()).single;
        final calls = <String>[];
        final availability = Completer<void>();
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call.method);
          if (call.method == 'checkAvailability') await availability.future;
          return null;
        });
        final view = LinuxBookSourceWebViewAdapter(
          BookSourceWebViewAdapterFactory(
            sourceRef: saved.id,
            linuxWebViewLease: saved.linuxWebViewLease!,
          ),
        );
        final cancelled = expectLater(
          view.load(get),
          throwsA(isA<SourceWebViewCancelled>()),
        );
        expect(calls, ['checkAvailability']);
        view.destroy();
        await cancelled;
        availability.complete();
        await messenger.platformMessagesFinished;
        expect(await space.setting('linuxWebViewProfile.v1.sequence'), isNull);
        expect(calls, ['checkAvailability']);
      },
    );

    test('native sniffer refusals do not send load or cancel', () async {
      for (final code in ['invalidSnifferRegex', 'snifferUnavailable']) {
        final calls = <String>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call.method);
          if (call.method == 'create') throw PlatformException(code: code);
          return null;
        });
        final view = adapter();
        await expectLater(
          view.load(const SourceWebViewRequest(url: start, sourceRegex: '(')),
          throwsA(isA<PlatformException>().having((e) => e.code, 'code', code)),
        );
        expect(view.isDisposed, isTrue);
        expect(view.hasWebView, isFalse);
        view.destroy();
        expect(calls, ['create']);
      }
    });

    test(
      'cancel before create or while its acknowledgement is pending',
      () async {
        final calls = <MethodCall>[];
        final create = Completer<void>();
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          if (call.method == 'create') await create.future;
          return null;
        });
        final neverCreated = adapter()..destroy();
        await expectLater(
          neverCreated.load(get),
          throwsA(isA<SourceWebViewCancelled>()),
        );
        expect(calls, isEmpty);

        final view = adapter();
        final result = view.load(get);
        final cancelled = expectLater(
          result,
          throwsA(isA<SourceWebViewCancelled>()),
        );
        expect(view.hasWebView, isFalse);
        view.destroy();
        view.destroy();
        await cancelled;
        create.complete();
        await Future<void>.delayed(Duration.zero);
        expect(calls.map((c) => c.method), ['create', 'cancel']);
        expect(calls.last.arguments, (calls.first.arguments as Map)['id']);
        expect(view.hasWebView, isFalse);
      },
    );

    test(
      'cancel during native evaluation leaves the sibling operation intact',
      () async {
        final loading = <int, Completer<Object?>>{};
        final cancelledIds = <int>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          switch (call.method) {
            case 'load':
              return (loading[call.arguments as int] = Completer<Object?>())
                  .future;
            case 'cancel':
              cancelledIds.add(call.arguments as int);
          }
          return null;
        });
        final first = adapter();
        final second = adapter();
        final firstLoad = first.load(get);
        final secondLoad = second.load(get);
        await Future<void>.delayed(Duration.zero);
        expect(loading, hasLength(2));
        expect(first.hasWebView && second.hasWebView, isTrue);
        final cancelled = expectLater(
          firstLoad,
          throwsA(isA<SourceWebViewCancelled>()),
        );
        first.destroy();
        await cancelled;
        expect(cancelledIds, [loading.keys.first]);
        loading.values.first.complete(page(start, 'late'));
        expect(first.isDisposed, isTrue);
        expect(first.hasWebView, isFalse);
        expect(second.hasWebView, isTrue);
        loading.values.last.complete(page(target, 'sibling'));
        expect((await secondLoad).body, 'sibling');
        expect(second.isDisposed, isTrue);
      },
    );

    testWidgets(
      'unmatched sniffer times out, cancels, and ignores a late match',
      (tester) async {
        final calls = <MethodCall>[];
        final load = Completer<Object?>();
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return call.method == 'load' ? load.future : null;
        });
        final view = adapter();
        final timedOut = expectLater(
          view.load(
            const SourceWebViewRequest(url: start, overrideUrlRegex: '.*/late'),
          ),
          throwsA(isA<SourceWebViewTimeout>()),
        );
        await tester.pump();
        expect(view.hasWebView, isTrue);
        await tester.pump(const Duration(seconds: 60));
        await timedOut;
        expect(calls.map((c) => c.method), ['create', 'load', 'cancel']);
        expect(calls.last.arguments, calls[1].arguments);
        load.complete(page(start, '$start/late'));
        await tester.pump();
        expect(view.isDisposed, isTrue);
        expect(view.hasWebView, isFalse);
      },
    );

    test(
      'terminal replies keep renderable HTTP, network and TLS distinct',
      () async {
        String? failure;
        final calls = <String>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call.method);
          if (call.method != 'load') return null;
          if (failure != null) throw PlatformException(code: failure);
          return page(start, 'rendered HTTP 500 body');
        });
        expect((await adapter().load(get)).body, 'rendered HTTP 500 body');
        for (final code in [
          'networkFailure',
          'resultTooLarge',
          'snifferLimit',
        ]) {
          failure = code;
          final view = adapter();
          final request = code == 'snifferLimit'
              ? const SourceWebViewRequest(url: start, overrideUrlRegex: '.+')
              : get;
          await expectLater(
            view.load(request),
            throwsA(
              isA<PlatformException>().having((e) => e.code, 'code', code),
            ),
          );
          expect(view.isDisposed, isTrue);
          expect(view.hasWebView, isFalse);
        }
        failure = 'tlsRejected';
        await expectLater(
          adapter().load(get),
          throwsA(
            isA<SourceTlsCertificateFailure>()
                .having((e) => e.sourceRef, 'sourceRef', start)
                .having((e) => e.host, 'host', '127.0.0.1')
                .having(
                  (e) => e.reason,
                  'reason',
                  SourceTlsCertificateFailure.unspecifiedReason,
                ),
          ),
        );
        failure = 'jsTimeout';
        await expectLater(
          adapter().load(get),
          throwsA(isA<SourceWebViewJsTimeout>()),
        );
        // These are replies from a natively settled and removed operation.
        expect(calls, isNot(contains('cancel')));
      },
    );

    test(
      'non-empty native cookies persist via onPageCookies before load resolves',
      () async {
        final space = await openTrackedSpace();
        final state = SourceHostState(
          persistence: SpaceHostStatePersistence(space),
        );
        await state.ready();
        messenger.setMockMethodCallHandler(channel, (call) async {
          return call.method == 'load'
              ? page(
                  target,
                  '<html>ok</html>',
                  cookies: 'sid=from-page; js=from-js',
                )
              : null;
        });
        final factory = BookSourceWebViewAdapterFactory(
          sourceRef: start,
          userAgent: 'scope UA',
          hostState: state,
          onPageCookies: (pageUrl, cookies) =>
              state.cookiesFor(start).set(pageUrl, cookies),
        );
        final view = LinuxBookSourceWebViewAdapter(factory);
        await view.load(get);

        expect(
          state.cookiesFor(start).cookiesFor(target),
          'sid=from-page; js=from-js',
        );
        final freshState = SourceHostState(
          persistence: SpaceHostStatePersistence(space),
        );
        await freshState.ready();
        expect(
          freshState.cookiesFor(start).cookiesFor(target),
          'sid=from-page; js=from-js',
        );
      },
    );

    test(
      'empty native cookie string overwrites durable CookieStore on completion',
      () async {
        final space = await openTrackedSpace();
        final state = SourceHostState(
          persistence: SpaceHostStatePersistence(space),
        );
        await state.ready();
        await state.cookiesFor(start).set(target, 'sid=from-page; js=from-js');
        messenger.setMockMethodCallHandler(channel, (call) async {
          return call.method == 'load'
              ? page(target, '<html>echo</html>', cookies: '')
              : null;
        });
        final factory = BookSourceWebViewAdapterFactory(
          sourceRef: start,
          userAgent: 'scope UA',
          hostState: state,
          onPageCookies: (pageUrl, cookies) =>
              state.cookiesFor(start).set(pageUrl, cookies),
        );
        final view = LinuxBookSourceWebViewAdapter(factory);
        await view.load(get);

        expect(state.cookiesFor(start).cookiesFor(target), isEmpty);
        final freshState = SourceHostState(
          persistence: SpaceHostStatePersistence(space),
        );
        await freshState.ready();
        expect(freshState.cookiesFor(start).cookiesFor(target), isEmpty);
      },
    );

    test(
      'absent cookies key leaves CookieStore untouched for DOM and sniffer matches',
      () async {
        final state = SourceHostState();
        await state.cookiesFor(start).set(start, 'sid=keep');
        final writes = <(String, String)>[];
        var nextReply = page(target, '<html>no-key</html>');
        messenger.setMockMethodCallHandler(channel, (call) async {
          return call.method == 'load' ? nextReply : null;
        });
        final factory = BookSourceWebViewAdapterFactory(
          sourceRef: start,
          userAgent: 'scope UA',
          hostState: state,
          onPageCookies: (pageUrl, cookies) async {
            writes.add((pageUrl, cookies));
            await state.cookiesFor(start).set(pageUrl, cookies);
          },
        );
        await LinuxBookSourceWebViewAdapter(factory).load(get);

        nextReply = page(start, '$target?token=abc');
        await LinuxBookSourceWebViewAdapter(factory).load(
          const SourceWebViewRequest(url: start, sourceRegex: r'.*/final.*'),
        );

        expect(writes, isEmpty);
        expect(state.cookiesFor(start).cookiesFor(start), 'sid=keep');
      },
    );

    test(
      'non-HTTP(S) pageUrl ignores cookies and skips onPageCookies',
      () async {
        final writes = <(String, String)>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          return call.method == 'load'
              ? page('about:blank', '<p>inline</p>', cookies: 'a=1')
              : null;
        });
        final factory = BookSourceWebViewAdapterFactory(
          sourceRef: start,
          userAgent: 'scope UA',
          onPageCookies: (pageUrl, cookies) async {
            writes.add((pageUrl, cookies));
          },
        );
        final result = await LinuxBookSourceWebViewAdapter(
          factory,
        ).load(const SourceWebViewRequest(html: '<p>inline</p>'));

        expect(result.url, 'http://localhost/');
        expect(writes, isEmpty);
      },
    );

    test(
      'cancellation while onPageCookies is pending settles cancelled without double finish',
      () async {
        final calls = <MethodCall>[];
        final writeStarted = Completer<void>();
        final allowWriteFinish = Completer<void>();
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return call.method == 'load'
              ? page(target, '<html>ok</html>', cookies: 'sid=1')
              : null;
        });
        final factory = BookSourceWebViewAdapterFactory(
          sourceRef: start,
          userAgent: 'scope UA',
          onPageCookies: (pageUrl, cookies) {
            if (!writeStarted.isCompleted) writeStarted.complete();
            return allowWriteFinish.future;
          },
        );
        final view = LinuxBookSourceWebViewAdapter(factory);
        final pending = view.load(get);
        final cancelled = expectLater(
          pending,
          throwsA(isA<SourceWebViewCancelled>()),
        );
        await writeStarted.future;
        view.destroy();
        await cancelled;
        expect(view.isDisposed, isTrue);
        expect(view.hasWebView, isFalse);
        allowWriteFinish.complete();
        await Future<void>.delayed(Duration.zero);
        expect(calls.map((c) => c.method), ['create', 'load']);
      },
    );

    Future<Object?> invokeFromNative(String method, Object? arguments) async {
      final completer = Completer<Object?>();
      await messenger.handlePlatformMessage(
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

    test(
      'tlsRejected names the challenged redirect host in SourceTlsCertificateFailure',
      () async {
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'load') {
            throw PlatformException(
              code: 'tlsRejected',
              message:
                  'Linux WebView rejected the server certificate for cdn.a.test',
              details: 'cdn.a.test',
            );
          }
          return null;
        });
        await expectLater(
          adapter().load(get),
          throwsA(
            isA<SourceTlsCertificateFailure>()
                .having((e) => e.sourceRef, 'sourceRef', start)
                .having((e) => e.host, 'host', 'cdn.a.test')
                .having(
                  (e) => e.reason,
                  'reason',
                  SourceTlsCertificateFailure.unspecifiedReason,
                ),
          ),
        );
      },
    );

    test(
      'checkTlsException awaits persisted hostState and isolates source/host pairs',
      () async {
        final space = await openTrackedSpace();
        final writer = SourceHostState(
          persistence: SpaceHostStatePersistence(space),
        );
        await writer.allowInvalidCertificate('https://a.test', 'cdn.a.test');

        // Fresh state has not called ready() yet: native query must await it.
        final state = SourceHostState(
          persistence: SpaceHostStatePersistence(space),
        );
        expect(state.isLoaded, isFalse);

        final loadGate = <int, Completer<Object?>>{};
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'load') {
            return (loadGate[call.arguments as int] = Completer<Object?>())
                .future;
          }
          return null;
        });

        final viewA = LinuxBookSourceWebViewAdapter(
          BookSourceWebViewAdapterFactory(
            sourceRef: 'https://a.test',
            hostState: state,
          ),
        );
        final viewB = LinuxBookSourceWebViewAdapter(
          BookSourceWebViewAdapterFactory(
            sourceRef: 'https://b.test',
            hostState: state,
          ),
        );
        final pendingA = viewA.load(get);
        final pendingB = viewB.load(get);
        await Future<void>.delayed(Duration.zero);
        final ids = loadGate.keys.toList();
        expect(ids, hasLength(2));

        expect(
          await invokeFromNative('checkTlsException', {
            'id': ids.first,
            'host': 'cdn.a.test',
          }),
          isTrue,
        );
        expect(
          await invokeFromNative('checkTlsException', {
            'id': ids.first,
            'host': 'other.a.test',
          }),
          isFalse,
        );
        expect(
          await invokeFromNative('checkTlsException', {
            'id': ids.last,
            'host': 'cdn.a.test',
          }),
          isFalse,
        );
        expect(
          await invokeFromNative('checkTlsException', {
            'id': 999999,
            'host': 'cdn.a.test',
          }),
          isFalse,
        );

        loadGate[ids.first]!.complete(page(target, 'ok-a'));
        loadGate[ids.last]!.complete(page(target, 'ok-b'));
        expect((await pendingA).body, 'ok-a');
        expect((await pendingB).body, 'ok-b');
        // Once settled, late TLS queries must fail closed.
        expect(
          await invokeFromNative('checkTlsException', {
            'id': ids.first,
            'host': 'cdn.a.test',
          }),
          isFalse,
        );
      },
    );

    testWidgets(
      'headless Linux TLS confirmation remembers exception and retries to success',
      (tester) async {
        final state = SourceHostState();
        var attempts = 0;
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method != 'load') return null;
          attempts++;
          final id = call.arguments as int;
          final allowed = await invokeFromNative('checkTlsException', {
            'id': id,
            'host': 'selfsigned.test',
          });
          if (allowed == true) {
            return page('https://selfsigned.test/ok', '<html>allowed</html>');
          }
          throw PlatformException(
            code: 'tlsRejected',
            message: 'rejected',
            details: 'selfsigned.test',
          );
        });
        installLinuxBookSourceWebViewAdapter();
        final factory = BookSourceWebViewAdapterFactory(
          sourceRef: 'https://selfsigned.test',
          hostState: state,
        );
        String? body;
        Object? error;
        await tester.pumpWidget(
          localizedApp(
            home: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  try {
                    final response = await withTlsExceptionConfirmation(
                      context: context,
                      hostState: state,
                      sourceRef: 'https://selfsigned.test',
                      sourceName: 'Linux TLS 源',
                      run: () => factory.create().load(
                        const SourceWebViewRequest(
                          url: 'https://selfsigned.test/ok',
                        ),
                      ),
                    );
                    body = response.body;
                  } on Object catch (thrown) {
                    error = thrown;
                  }
                },
                child: const Text('run'),
              ),
            ),
          ),
        );

        await tester.tap(find.text('run'));
        await tester.pumpAndSettle();
        expect(find.text('证书校验失败'), findsOneWidget);
        expect(find.textContaining('selfsigned.test'), findsOneWidget);
        expect(
          state.allowsInvalidCertificate(
            'https://selfsigned.test',
            'selfsigned.test',
          ),
          isFalse,
        );

        await tester.tap(find.text('继续（不安全）'));
        await tester.pumpAndSettle();
        expect(error, isNull);
        expect(body, '<html>allowed</html>');
        expect(attempts, 2);
        expect(
          state.allowsInvalidCertificate(
            'https://selfsigned.test',
            'selfsigned.test',
          ),
          isTrue,
        );
      },
    );
  });
}
