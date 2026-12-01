import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import '../store/space_store.dart' show LinuxWebViewProfileRef, SpaceStore;
import 'book_source_webview_adapter.dart';

void installLinuxBookSourceWebViewAdapter() {
  LinuxBookSourceWebViewAdapter._ensureNativeCallHandler();
  BookSourceWebViewAdapterFactory.engineBinding =
      LinuxBookSourceWebViewAdapter.new;
}

/// One GTK-thread operation. Stored sources use their own native WebKit
/// context; a detached view opens an independent ephemeral context.
class LinuxBookSourceWebViewAdapter implements BookSourceWebViewAdapter {
  LinuxBookSourceWebViewAdapter(this._scope);

  static const _channel = MethodChannel('liber/linux_book_source_webview');
  static const _maxSnifferPatternBytes = 4 * 1024;
  static int _nextId = 0;
  static final _active = <int, LinuxBookSourceWebViewAdapter>{};
  static bool _handlerInstalled = false;

  static void _ensureNativeCallHandler() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    _channel.setMethodCallHandler(_handleNativeCall);
  }

  static Future<Object?> _handleNativeCall(MethodCall call) async {
    if (call.method != 'checkTlsException') {
      throw MissingPluginException('No handler for ${call.method}');
    }
    final args = call.arguments;
    if (args is! Map) return false;
    final id = args['id'];
    final host = args['host'];
    if (id is! int || host is! String || host.isEmpty) return false;
    final adapter = _active[id];
    if (adapter == null || adapter._disposed) return false;
    final hostState = adapter._scope.hostState;
    if (hostState != null && !hostState.isLoaded) {
      await hostState.ready();
      if (adapter._disposed) return false;
    }
    return adapter._scope.allowsInvalidCertificate(host);
  }

  static Map<String, String> _partitionArgs(LinuxWebViewProfileRef profile) => {
    'spaceId': profile.spaceId,
    'profileId': profile.profileId,
  };

  static Future<void> retireProfile(LinuxWebViewProfileRef profile) async {
    try {
      await _channel.invokeMethod<void>(
        'retireProfile',
        _partitionArgs(profile),
      );
    } on MissingPluginException {
      // A build without WebKitGTK has no native contexts to retire.
    }
  }

  /// Runs before this space is exposed to the reader. An unqualified launch
  /// acknowledges nothing and never opens the on-disk profile directory.
  static Future<void> reclaimRetiredProfiles(SpaceStore store) async {
    final retired = await store.retiredLinuxWebViewProfiles();
    if (retired.isEmpty) return;
    try {
      final removed = await _channel
          .invokeListMethod<String>('reclaimProfiles', [
            for (final id in retired)
              _partitionArgs((spaceId: store.spaceId, profileId: id)),
          ]);
      if (removed != null) {
        await store.acknowledgeLinuxWebViewReclamation(
          retired.toSet().intersection(removed.toSet()),
        );
      }
    } on MissingPluginException {
      // Without WebKitGTK there is no native authority to reclaim anything.
    }
  }

  final BookSourceWebViewAdapterFactory _scope;
  final int _id = ++_nextId;
  Completer<SourceWebViewResponse>? _pending;
  Timer? _deadline;
  bool _disposed = false;
  bool _createSent = false;
  bool _hasWebView = false;

  @override
  bool get isDisposed => _disposed;

  @override
  bool get hasWebView => _hasWebView;

  @override
  Future<SourceWebViewResponse> load(SourceWebViewRequest request) {
    if (_disposed) return Future.error(const SourceWebViewCancelled());
    if (_pending != null) {
      return Future.error(StateError('A Linux WebView adapter loads once'));
    }
    _ensureNativeCallHandler();
    _active[_id] = this;
    final pending = _pending = Completer<SourceWebViewResponse>();
    _deadline = Timer(const Duration(seconds: 60), () {
      _finish(error: const SourceWebViewTimeout());
    });
    unawaited(_load(request));
    return pending.future;
  }

  Map<String, Object> _arguments(SourceWebViewRequest request) {
    final sourceRegex = _activeRegex(request.sourceRegex);
    final overrideUrlRegex = _activeRegex(request.overrideUrlRegex);
    final regex = sourceRegex ?? overrideUrlRegex;
    final html = request.html?.isEmpty == true ? null : request.html;
    final url = request.url;
    final script = request.javaScript;
    if (regex != null) {
      if (sourceRegex != null && overrideUrlRegex != null) {
        throw UnsupportedError(
          'Linux WebView supports only one of sourceRegex or overrideUrlRegex',
        );
      }
      final option = sourceRegex != null ? 'sourceRegex' : 'overrideUrlRegex';
      if (html != null || (script?.isNotEmpty ?? false)) {
        throw UnsupportedError(
          'Linux WebView $option requires a direct GET without inline HTML or '
          'supplied JavaScript',
        );
      }
      if (regex.length > _maxSnifferPatternBytes ||
          utf8.encode(regex).length > _maxSnifferPatternBytes) {
        throw ArgumentError('Linux WebView $option exceeds 4096 UTF-8 bytes');
      }
    }
    if (html != null && request.encoding.toLowerCase() != 'utf-8') {
      throw UnsupportedError('Linux WebView inline HTML requires UTF-8');
    }
    if (url != null && url.isNotEmpty) {
      final parsed = Uri.tryParse(url);
      if (parsed == null ||
          (parsed.scheme != 'http' && parsed.scheme != 'https') ||
          parsed.host.isEmpty) {
        throw ArgumentError('Linux WebView requires an HTTP(S) URL');
      }
    } else if (html == null) {
      throw ArgumentError('Linux WebView requires a URL or inline HTML');
    }
    final headers = <String, String>{};
    String? userAgent;
    for (final entry in request.headers.entries) {
      switch (entry.key.toLowerCase()) {
        case 'cookie':
          break;
        case 'user-agent':
          userAgent ??= entry.value;
        default:
          // The GET carries its headers; loading a nonempty HTML document
          // generates no initial request.
          if (html == null) headers[entry.key] = entry.value;
      }
    }
    final args = <String, Object>{
      'id': _id,
      'url': url ?? '',
      'html': ?html,
      'headers': headers,
      'userAgent': userAgent ?? _scope.userAgent,
      if (regex == null)
        'script': script == null || script.isEmpty
            ? 'document.documentElement.outerHTML'
            : script,
      'sourceRegex': ?sourceRegex,
      'overrideUrlRegex': ?overrideUrlRegex,
      'delayTime': request.delayTime,
    };
    // Flutter's Linux codec exposes strings to native code as C strings.
    if (args.values.whereType<String>().any(_containsNul) ||
        headers.keys.any(_containsNul) ||
        headers.values.any(_containsNul)) {
      throw ArgumentError('Linux WebView inputs cannot contain NUL');
    }
    return args;
  }

  static String? _activeRegex(String? value) =>
      value == null || value.trim().isEmpty ? null : value;

  static bool _containsNul(String value) => value.contains('\u0000');

  Future<void> _storePageCookies(String pageUrl, String cookies) async {
    final sink = _scope.onPageCookies;
    if (sink == null) return;
    final parsed = Uri.tryParse(pageUrl);
    if (parsed == null ||
        (parsed.scheme != 'http' && parsed.scheme != 'https') ||
        parsed.host.isEmpty) {
      return;
    }
    await sink(pageUrl, cookies);
  }

  Future<void> _load(SourceWebViewRequest request) async {
    try {
      final args = _arguments(request);
      final lease = _scope.linuxWebViewLease;
      if (lease != null) {
        // Builds without WebKitGTK have no handler. Detect that before writing
        // profile metadata or consulting a lease that may have been retired.
        await _channel.invokeMethod<void>('checkAvailability');
        if (_disposed) return;
        final profile = await lease.reserveProfile();
        if (_disposed) return;
        args['partition'] = _partitionArgs(profile);
      }
      _createSent = true;
      await _channel.invokeMethod<void>('create', args);
      if (_disposed) return;
      _hasWebView = true;
      final result = await _channel.invokeMapMethod<String, Object?>(
        'load',
        _id,
      );
      if (_disposed) return;
      _createSent = false; // Native load completion follows native teardown.
      final pageUrl = result!['url'] as String;
      final body = utf8.decode(result['body'] as Uint8List);
      final pageCookies = result['cookies'];
      if (pageCookies is String) {
        await _storePageCookies(pageUrl, pageCookies);
        if (_disposed) return;
      }
      _finish(
        response: result['redirected'] == true
            ? SourceWebViewResponse.redirected(
                pageUrl: pageUrl,
                originUrl: request.url?.isNotEmpty == true
                    ? request.url!
                    : pageUrl,
                body: body,
              )
            : SourceWebViewResponse.page(pageUrl, body),
      );
    } on MissingPluginException {
      _createSent = false;
      _finish(error: const SourceWebViewUnavailable());
    } on PlatformException catch (error) {
      _createSent = false;
      _finish(
        error: switch (error.code) {
          'timeout' => const SourceWebViewTimeout(),
          'jsTimeout' => const SourceWebViewJsTimeout(),
          'cancelled' => const SourceWebViewCancelled(),
          'tlsRejected' => _tlsRejectionError(error, request),
          _ => error,
        },
      );
    } catch (error, stack) {
      _finish(error: error, stack: stack);
    }
  }

  Object _tlsRejectionError(
    PlatformException error,
    SourceWebViewRequest request,
  ) {
    final details = error.details;
    final challengedHost = details is String && details.isNotEmpty
        ? details
        : Uri.tryParse(request.url ?? '')?.host ?? '';
    if (challengedHost.isEmpty) return error;
    return sourceWebViewUntrustedCertificateFailure(
      sourceRef: _scope.sourceRef,
      host: challengedHost,
    );
  }

  @override
  void destroy() => _finish(error: const SourceWebViewCancelled());

  void _finish({
    SourceWebViewResponse? response,
    Object? error,
    StackTrace? stack,
  }) {
    if (_disposed) return;
    _disposed = true;
    _hasWebView = false;
    _active.remove(_id);
    _deadline?.cancel();
    _deadline = null;
    if (_createSent) {
      _createSent = false;
      // MethodChannel is FIFO: cancel works even when create has not answered.
      unawaited(_cancelNative());
    }
    final pending = _pending;
    _pending = null;
    if (error != null) {
      pending?.completeError(error, stack);
    } else {
      pending?.complete(response!);
    }
  }

  Future<void> _cancelNative() async {
    try {
      await _channel.invokeMethod<void>('cancel', _id);
    } on MissingPluginException {
      // There is no native operation in a build without WebKitGTK.
    } on PlatformException {
      // Native also owns the deadline and tears down on the GTK window's close.
    }
  }
}
