import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../l10n/app_localizations.dart';
import 'book_source_webview_adapter.dart'
    show sourceWebViewUntrustedCertificateFailure;
import 'source_hatch.dart';
import 'source_tls_confirmation.dart';

/// The navigator the confirmed pages are pushed on. The composition root hands
/// it to `MaterialApp` (`lib/main.dart`), because a hatch happens inside a source
/// execution rather than in a page's own event handler, so the surface has no
/// `BuildContext` of its own.
final sourceHatchNavigatorKey = GlobalKey<NavigatorState>();

DialogRoute<T> _pushSourceHatchDialog<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  SourceHatchStop? stop,
  T? stoppedResult,
}) {
  final navigator = Navigator.of(context, rootNavigator: true);
  final route = DialogRoute<T>(
    context: context,
    builder: builder,
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    barrierColor:
        DialogTheme.of(context).barrierColor ??
        Theme.of(context).dialogTheme.barrierColor ??
        Colors.black54,
    traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
  );
  unawaited(navigator.push(route));
  // The wait can end before the dialog builder runs, or while another route
  // covers it. Only this dialog belongs to the stop.
  if (stop != null) {
    unawaited(
      stop.ended.then((_) {
        if (route.isActive) route.navigator?.removeRoute(route, stoppedResult);
      }),
    );
  }
  return route;
}

/// The confirmation one hatch asks before anything is shown.
///
/// It names the source and the address, states whether the source will wait, and
/// defaults to refusing: 取消 carries the focus, so Escape, Enter and a tap
/// outside all mean "do not show this".
///
/// With a [stop], the wait's end dismisses the confirmation as a refusal: a
/// source that has stopped waiting (its cap, or an analysis the user cancelled)
/// must not still be asking whether its page may be shown.
Future<bool> showSourceHatchConfirmation(
  BuildContext context,
  SourceHatchRequest request, {
  SourceHatchStop? stop,
}) async {
  final name = request.sourceName.isEmpty
      ? request.sourceRef
      : request.sourceName;
  final image = request.kind == SourceHatchKind.waitingImage;
  final route = _pushSourceHatchDialog<bool>(
    context,
    stop: stop,
    stoppedResult: false,
    builder: (context) {
      final l10n = AppLocalizations.of(context);
      final wait = request.waits ? l10n.hatchWaits : l10n.hatchDoesNotWait;
      return AlertDialog(
        title: Text(image ? l10n.hatchImageTitle : l10n.hatchPageTitle),
        content: SelectableText(
          image
              ? l10n.hatchPageBodyImage(name, request.url, wait)
              : l10n.hatchPageBodyPage(name, request.url, wait),
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(l10n.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(image ? l10n.hatchShowImage : l10n.hatchOpenPage),
          ),
        ],
      );
    },
  );
  return await route.popped ?? false;
}

/// Whether the confirmed page may load [host] despite the certificate the engine
/// rejected (ADR 0011 §5): the page's own server-trust decision.
///
/// [request] is the hatch's own request, so the confirmation reads and writes the
/// very source, name and host state the page belongs to. A stored exception
/// answers without asking, so a page whose source and host were already confirmed
/// does not ask again; without one the shared confirmation asks — the same dialog
/// the headless path reaches — and its "continue (unsafe)" answer stores the
/// exception. A refusal, and a process that carries no host state to store an
/// exception in, answer false, so the page's callback cancels the challenge.
Future<bool> confirmHatchPageCertificate(
  BuildContext context, {
  required SourceHatchRequest request,
  required String host,
  SourceHatchStop? stop,
}) => confirmTlsExceptionForPage(
  context: context,
  hostState: request.hostState,
  sourceRef: request.sourceRef,
  sourceName: request.sourceName,
  stop: stop,
  failure: sourceWebViewUntrustedCertificateFailure(
    sourceRef: request.sourceRef,
    host: host,
  ),
);

/// The verification-code dialog: the fetched image, the source it belongs to and
/// a field for the user's answer.
///
/// A blank answer or a closed dialog is the frozen empty result, which the
/// caller reports as 验证结果为空.
Future<SourceHatchAnswer> showSourceHatchImageDialog(
  BuildContext context, {
  required SourceHatchRequest request,
  required SourceHatchImage image,
  required SourceHatchStop stop,
}) async {
  final name = request.sourceName.isEmpty
      ? request.sourceRef
      : request.sourceName;
  TextEditingController? codeController;
  final route = _pushSourceHatchDialog<SourceHatchAnswer>(
    context,
    stop: stop,
    builder: (context) {
      final controller = codeController ??= TextEditingController();
      final l10n = AppLocalizations.of(context);
      return AlertDialog(
        title: Text(l10n.hatchCodeTitle),
        content: SizedBox(
          width: 360,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(l10n.hatchSource(name)),
                const SizedBox(height: 8),
                if (image.bytes != null)
                  Image.memory(
                    Uint8List.fromList(image.bytes!),
                    key: const ValueKey('hatch-image'),
                  )
                else
                  Text(
                    l10n.hatchImageFailed(image.failure),
                    key: const ValueKey('hatch-image-failure'),
                  ),
                const SizedBox(height: 8),
                SelectableText(request.url),
                const SizedBox(height: 12),
                TextField(
                  key: const ValueKey('hatch-code'),
                  controller: controller,
                  autofocus: true,
                  decoration: InputDecoration(labelText: l10n.hatchAnswer),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () =>
                Navigator.of(context).pop(SourceHatchAnswer.closed),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(
              SourceHatchAnswer(SourceHatchOutcome.answered, controller.text),
            ),
            child: Text(l10n.confirm),
          ),
        ],
      );
    },
  );
  unawaited(route.completed.then((_) => codeController?.dispose()));
  return await route.popped ?? SourceHatchAnswer.closed;
}
