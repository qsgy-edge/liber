import 'package:fjs/fjs.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';

import 'source_font_cache.dart';

/// The one native library behind both the JavaScript runtime and the HTML rule
/// adapter.
///
/// `LibFjs.init` wires the process-wide bridge, so it has to run exactly once;
/// both consumers therefore share this initializer instead of each opening the
/// library themselves. [libraryPath] is for hosts that load the library from an
/// explicit path (the desktop gates and `flutter test`); the product app leaves
/// it null and lets the platform loader find the bundled library.
class NativeLibrary {
  NativeLibrary._();

  static Future<void>? _init;

  static Future<void> initialize({String? libraryPath}) =>
      _init ??= LibFjs.init(
        externalLibrary: libraryPath == null
            ? null
            : ExternalLibrary.open(libraryPath),
      );

  static Future<void> get ready => initialize();

  /// Closes the process-wide bridge.
  ///
  /// Every consumer shares one initialization, so it also shares the one
  /// disposal: `LibFjs.dispose()` must not run while another consumer is still
  /// using the library, and leaving it out leaves the bridge's pending work
  /// alive, which keeps a Dart process (and a widget test) from settling.
  static void dispose() {
    if (_init == null) return;
    SourceFontCache.releaseAll();
    LibFjs.dispose();
    _init = null;
  }
}
