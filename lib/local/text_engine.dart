import 'package:fjs/fjs.dart';

import '../source/native_library.dart';

/// The local-file text engine: what a file is, one pass that indexes it, bounded
/// window reads, and the Chinese conversion the reader and the Book Source host
/// surface share.
///
/// D10 puts the work in a Rust crate (`packages/fjs/liber_text`) behind the same
/// native library as the JavaScript runtime and the HTML rule adapter, and D4
/// fixes the shape: a whole TXT is decoded once into sparse byte ↔ code-unit
/// anchors plus chapter boundaries, and afterwards only windows of a few tens of
/// KB are read. The indexing and window calls are asynchronous because their
/// decoding must not run on the UI isolate; [t2s] and [s2t] are synchronous
/// because a Book Source rule calls `java.t2s` inside its own script.
///
/// The conversion tables and their measured divergence from the frozen reader
/// are recorded in ADR 0010, and the fixtures in
/// `packages/fjs/liber_text/assets/conversion_fixtures.tsv` pin them.
class TextEngine {
  TextEngine._();

  /// Detects [path]'s encoding without indexing the whole file.
  static Future<TextDetection> detectEncoding(String path, {int? fd}) async {
    await NativeLibrary.ready;
    return fd == null
        ? textDetectEncoding(path: path)
        : textDetectEncodingFd(fd: fd);
  }

  /// Indexes a local file in one pass.
  ///
  /// [options] defaults to the frozen reader's own: one anchor per 32 KiB, its
  /// two enabled default TXT chapter rules, and a 4 MiB window-scan limit.
  static Future<TextIndex> index(
    String path, {
    TextIndexOptions? options,
    int? fd,
  }) async {
    await NativeLibrary.ready;
    final resolvedOptions = options ?? textDefaultOptions();
    return fd == null
        ? textIndexFile(path: path, options: resolvedOptions)
        : textIndexFd(fd: fd, options: resolvedOptions);
  }

  /// Reads at most [maxCodeUnits] starting exactly at [codeUnitOffset], seeking
  /// to [anchor] first.
  ///
  /// Pass the nearest stored anchor — the whole point of the sparse index — or
  /// `null` to start at the beginning of the file. A read whose scan from the
  /// anchor would exceed [maxScanBytes] fails with
  /// [TextEngineError_AnchorTooFar] rather than quietly reading the book.
  static Future<TextWindow> readWindow({
    required String path,
    required String encoding,
    required int codeUnitOffset,
    required int maxCodeUnits,
    required int maxScanBytes,
    TextAnchor? anchor,
    int? fd,
  }) async {
    await NativeLibrary.ready;
    if (fd != null) {
      return textReadWindowFdV2(
        request: TextDescriptorWindowRequest(
          fd: fd,
          encoding: encoding,
          anchor: anchor,
          codeUnitOffset: codeUnitOffset,
          maxCodeUnits: maxCodeUnits,
          maxScanBytes: maxScanBytes,
        ),
      );
    }
    return textReadWindowV2(
      request: TextWindowRequest(
        path: path,
        encoding: encoding,
        anchor: anchor,
        codeUnitOffset: codeUnitOffset,
        maxCodeUnits: maxCodeUnits,
        maxScanBytes: maxScanBytes,
      ),
    );
  }

  /// Checks the raw separator range with one forward decode and no text buffer.
  static Future<TextSeparatorSpan?> scanSeparatorRange({
    required String path,
    required String encoding,
    required int codeUnitOffset,
    required int length,
    required String trimChars,
    bool stopAtLf = false,
    required int maxScanBytes,
    TextAnchor? anchor,
    int? fd,
  }) async {
    await NativeLibrary.ready;
    return textScanSeparatorRangeV2(
      path: path,
      fd: fd,
      encoding: encoding,
      anchor: anchor,
      codeUnitOffset: codeUnitOffset,
      length: length,
      trimChars: trimChars,
      stopAtLf: stopAtLf,
      maxScanBytes: maxScanBytes,
    );
  }

  /// Traditional to Simplified, the frozen `java.t2s`.
  ///
  /// Synchronous, so the native library must already be initialized — the
  /// JavaScript runtime and every caller here initialize it through
  /// [NativeLibrary] before their first call.
  static String t2s(String text) =>
      textConvert(text: text, direction: TextDirection.traditionalToSimplified);

  /// Simplified to Traditional, the frozen `java.s2t`.
  static String s2t(String text) =>
      textConvert(text: text, direction: TextDirection.simplifiedToTraditional);

  /// Renders [text] for a reader: characters plus the regional wording the
  /// target asks for (`liber_text::convert_to`, ADR 0010).
  ///
  /// This is deliberately not [t2s]: the character-only direction exists for a
  /// Book Source rule (`java.t2s`), which matches on what it returns, while a
  /// reader wants 简体 with mainland wording and 繁體 in the norm and wording of
  /// the place it reads in. Synchronous for the same reason [t2s] is — the
  /// caller already holds the native library through [NativeLibrary].
  static String convertTo(String text, ConvertTarget target) =>
      textConvertTo(text: text, target: target);
}
