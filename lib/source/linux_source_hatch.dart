import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/app_localizations.dart';
import '../store/space_store.dart' show LinuxWebViewProfileRef;
import 'book_source_webview_adapter.dart' show SourceWebViewUnavailable;
import 'http_source_transport.dart' show sourceDefaultUserAgent;
import 'source_hatch.dart';
import 'source_hatch_dialogs.dart';

/// Installs the Linux GTK visible hatch surface as the model layer's binding.
///
/// Called once by the Linux composition root (`lib/main.dart`) alongside the
/// headless WebKitGTK adapter so browser verification windows reuse the owning
/// source's isolated WebKit profile and reach the shared Flutter confirmation
/// and TLS exception dialogs (ADR 0011 §4/§5).
void installLinuxSourceHatch() {
  LinuxSourceHatch._ensureNativeCallHandler();
  SourceHatchSurface.installed = LinuxSourceHatch();
}

/// Linux implementation of [SourceHatchSurface]:
/// - Confirmation, verification-code image, and TLS exception prompts reuse
///   Flutter's localized dialogs on [sourceHatchNavigatorKey].
/// - Confirmed browser pages (`startBrowser`, `startBrowserAwait`, `openUrl`)
///   open in a visible native GTK WebKitGTK window sharing the source's
///   WebKit profile partition.
/// - Waiting pages (`startBrowserAwait`) also push a lightweight synchronized
///   Flutter waiting route so either window can complete or close the session
///   without OS input automation.
class LinuxSourceHatch implements SourceHatchSurface {
  static const _channel = MethodChannel('liber/linux_source_hatch');
  static const _forbiddenHeaders = {
    'cookie',
    'user-agent',
    'host',
    'connection',
    'content-length',
    'transfer-encoding',
    'upgrade',
    'cookie2',
    'proxy-connection',
  };

  static int _nextId = 0;
  static final _sessions = <int, _LinuxHatchSession>{};
  static bool _handlerInstalled = false;

  static void _ensureNativeCallHandler() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    _channel.setMethodCallHandler(_handleNativeCall);
  }

  @visibleForTesting
  static void resetForTesting() {
    for (final session in _sessions.values) {
      session.markClosed();
    }
    _sessions.clear();
    _handlerInstalled = false;
    _channel.setMethodCallHandler(null);
  }

  static Future<Object?> _handleNativeCall(MethodCall call) async {
    final args = call.arguments;
    if (args is! Map) {
      return switch (call.method) {
        'confirmHatchTls' => false,
        'hatchPageCookies' || 'hatchCompleted' => null,
        _ => throw MissingPluginException('No handler for ${call.method}'),
      };
    }
    final id = args['id'];
    if (id is! int) {
      return call.method == 'confirmHatchTls' ? false : null;
    }
    final session = _sessions[id];
    switch (call.method) {
      case 'hatchPageCookies':
        if (session == null || session.closed) return null;
        final pageUrl = args['url'];
        final cookies = args['cookies'];
        if (pageUrl is String && cookies is String) {
          await session.storePageCookies(pageUrl, cookies);
        }
        return null;
      case 'confirmHatchTls':
        final host = args['host'];
        if (session == null ||
            session.closed ||
            session.tlsStop.isEnded ||
            host is! String ||
            host.isEmpty) {
          return false;
        }
        return _confirmSessionTls(session, host);
      case 'hatchCompleted':
        if (session == null || session.closed) return null;
        final outcome = args['outcome'];
        final html = args['html'];
        final pageUrl = args['url'];
        final cookies = args['cookies'];
        // Native window is closing or retired; dismiss any pending TLS prompt
        // immediately so it cannot outlive the session or deleted source.
        session.tlsStop.end();
        if (pageUrl is String && cookies is String) {
          unawaited(session.storePageCookies(pageUrl, cookies));
        }
        await session.drainCookies();
        if (session.closed) return null;
        if (outcome == 'answered') {
          if (session.stop?.isEnded == true) {
            session.complete(SourceHatchAnswer.ended);
          } else {
            session.complete(
              SourceHatchAnswer.answered(html is String ? html : ''),
            );
          }
        } else {
          if (session.onComplete != null) {
            session.complete(
              session.stop?.isEnded == true
                  ? SourceHatchAnswer.ended
                  : SourceHatchAnswer.closed,
            );
          } else {
            session.markClosed();
            _sessions.remove(id);
          }
        }
        return null;
      default:
        throw MissingPluginException('No handler for ${call.method}');
    }
  }

  static Future<bool> _confirmSessionTls(
    _LinuxHatchSession session,
    String host,
  ) async {
    final state = session.request.hostState;
    if (state == null || session.closed || session.tlsStop.isEnded) {
      return false;
    }
    await state.ready();
    if (session.closed || session.tlsStop.isEnded) return false;
    if (state.allowsInvalidCertificate(session.request.sourceRef, host)) {
      return true;
    }
    final context = sourceHatchNavigatorKey.currentContext;
    if (context == null || !context.mounted) return false;
    unawaited(_presentMainWindow());
    return confirmHatchPageCertificate(
      context,
      request: session.request,
      host: host,
      stop: session.tlsStop,
    );
  }

  static Future<void> _presentMainWindow() async {
    try {
      await _channel.invokeMethod<void>('presentMainWindow');
    } on MissingPluginException {
      // No native GTK channel in unit tests or no-webkit builds.
    } on PlatformException {
      // Best-effort focus hint only.
    }
  }

  static Future<void> _closeNative(int id) async {
    try {
      await _channel.invokeMethod<void>('closeHatch', id);
    } on MissingPluginException {
      // No native GTK window to close.
    } on PlatformException {
      // Already closed or tearing down.
    }
  }

  static Future<void> _submitNative(_LinuxHatchSession session) async {
    if (session.closed) return;
    try {
      await _channel.invokeMethod<void>('submitHatch', session.id);
    } on MissingPluginException {
      session.complete(SourceHatchAnswer.closed);
    } on PlatformException {
      session.complete(SourceHatchAnswer.closed);
    }
  }

  @override
  Future<SourceHatchAnswer> interact(
    SourceHatchRequest request,
    SourceHatchStop stop,
  ) async {
    final initialContext = sourceHatchNavigatorKey.currentContext;
    if (initialContext == null || !initialContext.mounted || stop.isEnded) {
      return SourceHatchAnswer.refused;
    }
    if (request.kind == SourceHatchKind.waitingImage) {
      if (!await showSourceHatchConfirmation(
        initialContext,
        request,
        stop: stop,
      )) {
        return SourceHatchAnswer.refused;
      }
      if (stop.isEnded) return SourceHatchAnswer.refused;
      return _showImage(request, stop);
    }

    _ensureNativeCallHandler();
    try {
      await _channel.invokeMethod<void>('checkAvailability');
    } on MissingPluginException {
      throw const SourceWebViewUnavailable();
    }
    if (stop.isEnded) return SourceHatchAnswer.refused;

    final confirmContext = sourceHatchNavigatorKey.currentContext;
    if (confirmContext == null || !confirmContext.mounted) {
      return SourceHatchAnswer.refused;
    }
    if (!await showSourceHatchConfirmation(
      confirmContext,
      request,
      stop: stop,
    )) {
      return SourceHatchAnswer.refused;
    }
    if (stop.isEnded) return SourceHatchAnswer.refused;

    LinuxWebViewProfileRef? profile;
    final lease = request.linuxWebViewLease;
    if (lease != null) {
      profile = await lease.reserveProfile();
      if (stop.isEnded) return SourceHatchAnswer.refused;
    }

    return switch (request.kind) {
      SourceHatchKind.waitingPage => _showWaitingPage(request, stop, profile),
      SourceHatchKind.page ||
      SourceHatchKind.openUrl => _presentPage(request, stop, profile),
      SourceHatchKind.waitingImage => _showImage(request, stop),
    };
  }

  Future<SourceHatchAnswer> _showImage(
    SourceHatchRequest request,
    SourceHatchStop stop,
  ) async {
    final context = sourceHatchNavigatorKey.currentContext;
    if (context == null || !context.mounted) return SourceHatchAnswer.closed;
    final image = await request.fetchImage!();
    if (!context.mounted || stop.isEnded) return SourceHatchAnswer.closed;
    return showSourceHatchImageDialog(
      context,
      request: request,
      image: image,
      stop: stop,
    );
  }

  Map<String, Object> _openArguments(
    int id,
    SourceHatchRequest request,
    AppLocalizations l10n,
    LinuxWebViewProfileRef? profile,
  ) {
    final parsed = Uri.tryParse(request.url);
    if (parsed == null ||
        (parsed.scheme != 'http' && parsed.scheme != 'https') ||
        parsed.host.isEmpty) {
      throw ArgumentError('Linux hatch requires an HTTP(S) URL');
    }
    final headers = <String, String>{};
    String? userAgent;
    for (final entry in request.headers.entries) {
      final lower = entry.key.toLowerCase();
      if (lower == 'user-agent') {
        userAgent ??= entry.value;
        continue;
      }
      if (_forbiddenHeaders.contains(lower)) continue;
      headers[entry.key] = entry.value;
    }
    final title = request.title.isEmpty ? l10n.hatchPageRoute : request.title;
    final args = <String, Object>{
      'id': id,
      'url': request.url,
      'title': title,
      'headers': headers,
      'userAgent': userAgent ?? sourceDefaultUserAgent,
      'waits': request.waits,
      'refetchAfterSuccess': request.refetchAfterSuccess,
      'doneLabel': l10n.done,
      'closeLabel': l10n.close,
      if (profile != null)
        'partition': {
          'spaceId': profile.spaceId,
          'profileId': profile.profileId,
        },
    };
    if (args.values.whereType<String>().any(_containsNul) ||
        headers.keys.any(_containsNul) ||
        headers.values.any(_containsNul)) {
      throw ArgumentError('Linux hatch inputs cannot contain NUL');
    }
    return args;
  }

  static bool _containsNul(String value) => value.contains('\u0000');

  Future<SourceHatchAnswer> _presentPage(
    SourceHatchRequest request,
    SourceHatchStop stop,
    LinuxWebViewProfileRef? profile,
  ) async {
    final context = sourceHatchNavigatorKey.currentContext;
    if (context == null || !context.mounted || stop.isEnded) {
      return SourceHatchAnswer.refused;
    }
    final l10n = AppLocalizations.of(context);
    final session = _LinuxHatchSession(
      id: ++_nextId,
      request: request,
      stop: null,
    );
    final args = _openArguments(session.id, request, l10n, profile);
    _sessions[session.id] = session;
    session.openSent = true;
    try {
      await _channel.invokeMethod<void>('openHatch', args);
    } on MissingPluginException {
      session.markClosed();
      _sessions.remove(session.id);
      throw const SourceWebViewUnavailable();
    } on PlatformException {
      session.markClosed();
      _sessions.remove(session.id);
      return SourceHatchAnswer.refused;
    }
    if (stop.isEnded) {
      session.markClosed();
      _sessions.remove(session.id);
      unawaited(_closeNative(session.id));
      return SourceHatchAnswer.ended;
    }
    return SourceHatchAnswer.presented;
  }

  Future<SourceHatchAnswer> _showWaitingPage(
    SourceHatchRequest request,
    SourceHatchStop stop,
    LinuxWebViewProfileRef? profile,
  ) async {
    final navigator = sourceHatchNavigatorKey.currentState;
    final context = sourceHatchNavigatorKey.currentContext;
    if (navigator == null || context == null || !context.mounted) {
      return SourceHatchAnswer.closed;
    }
    if (stop.isEnded) return SourceHatchAnswer.ended;

    final l10n = AppLocalizations.of(context);
    final session = _LinuxHatchSession(
      id: ++_nextId,
      request: request,
      stop: stop,
    );
    final args = _openArguments(session.id, request, l10n, profile);
    final settled = Completer<SourceHatchAnswer>();
    MaterialPageRoute<SourceHatchAnswer>? route;

    void finish(SourceHatchAnswer answer, {bool closeNative = false}) {
      if (session.closed) return;
      session.markClosed();
      _sessions.remove(session.id);
      if (closeNative && session.openSent) {
        unawaited(_closeNative(session.id));
      }
      final activeRoute = route;
      if (activeRoute != null && activeRoute.isActive) {
        if (activeRoute.isCurrent) {
          navigator.pop(answer);
        } else {
          navigator.removeRoute(activeRoute, answer);
        }
      }
      if (!settled.isCompleted) settled.complete(answer);
    }

    session.onComplete = finish;
    _sessions[session.id] = session;
    unawaited(
      stop.ended.then((_) {
        finish(SourceHatchAnswer.ended, closeNative: true);
      }),
    );

    route = MaterialPageRoute<SourceHatchAnswer>(
      builder: (context) => (stop.isEnded || session.closed)
          ? const SizedBox.shrink()
          : _LinuxSourceHatchPage(
              request: request,
              onSubmit: () => _submitNative(session),
              onClose: () =>
                  finish(SourceHatchAnswer.closed, closeNative: true),
            ),
    );
    unawaited(
      navigator.push(route).then((_) {
        if (!session.closed) {
          finish(SourceHatchAnswer.closed, closeNative: true);
        }
      }),
    );

    if (stop.isEnded || session.closed) {
      return settled.future;
    }
    session.openSent = true;
    try {
      await _channel.invokeMethod<void>('openHatch', args);
    } on MissingPluginException {
      session.openSent = false;
      finish(SourceHatchAnswer.closed);
      throw const SourceWebViewUnavailable();
    } on PlatformException {
      session.openSent = false;
      finish(stop.isEnded ? SourceHatchAnswer.ended : SourceHatchAnswer.closed);
    }
    return settled.future;
  }
}

class _LinuxHatchSession {
  _LinuxHatchSession({
    required this.id,
    required this.request,
    required this.stop,
  }) {
    if (stop != null) {
      if (stop!.isEnded) {
        tlsStop.end();
      } else {
        unawaited(stop!.ended.then((_) => tlsStop.end()));
      }
    }
  }

  final int id;
  final SourceHatchRequest request;
  final SourceHatchStop? stop;

  /// Lifetime signal for any Flutter TLS confirmation dialog belonging to this
  /// native GTK window: ends when the caller's [stop] ends OR when the native
  /// window closes, submits, or is retired (including `startBrowser`/`openUrl`
  /// sessions that have no caller wait [stop]).
  final SourceHatchStop tlsStop = SourceHatchStop();

  bool closed = false;
  bool openSent = false;
  Future<void> _cookieQueue = Future<void>.value();
  void Function(SourceHatchAnswer answer)? onComplete;

  void markClosed() {
    closed = true;
    tlsStop.end();
  }

  void complete(SourceHatchAnswer answer) => onComplete?.call(answer);

  Future<void> storePageCookies(String pageUrl, String cookies) {
    final sink = request.onPageCookies;
    if (sink == null) return Future<void>.value();
    final parsed = Uri.tryParse(pageUrl);
    if (parsed == null ||
        (parsed.scheme != 'http' && parsed.scheme != 'https') ||
        parsed.host.isEmpty) {
      return Future<void>.value();
    }
    final next = _cookieQueue.then((_) async {
      final hostState = request.hostState;
      if (hostState != null && !hostState.isLoaded) {
        await hostState.ready();
      }
      await sink(pageUrl, cookies);
    });
    _cookieQueue = next.catchError((Object _) {});
    return _cookieQueue;
  }

  Future<void> drainCookies() => _cookieQueue;
}

class _LinuxSourceHatchPage extends StatefulWidget {
  const _LinuxSourceHatchPage({
    required this.request,
    required this.onSubmit,
    required this.onClose,
  });

  final SourceHatchRequest request;
  final Future<void> Function() onSubmit;
  final VoidCallback onClose;

  @override
  State<_LinuxSourceHatchPage> createState() => _LinuxSourceHatchPageState();
}

class _LinuxSourceHatchPageState extends State<_LinuxSourceHatchPage> {
  bool _submitting = false;

  Future<void> _handleSubmit() async {
    if (_submitting) return;
    setState(() => _submitting = true);
    await widget.onSubmit();
    if (mounted) setState(() => _submitting = false);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final request = widget.request;
    final name = request.sourceName.isEmpty
        ? request.sourceRef
        : request.sourceName;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          request.title.isEmpty ? l10n.hatchPageRoute : request.title,
        ),
        actions: [
          TextButton(
            key: const ValueKey('hatch-page-done'),
            onPressed: _submitting ? null : _handleSubmit,
            child: Text(l10n.done),
          ),
          IconButton(
            key: const ValueKey('hatch-page-close'),
            onPressed: widget.onClose,
            icon: const Icon(Icons.close),
          ),
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l10n.hatchSource(name)),
            const SizedBox(height: 8),
            SelectableText(request.url),
            const SizedBox(height: 12),
            Text(l10n.hatchWaits),
          ],
        ),
      ),
    );
  }
}
