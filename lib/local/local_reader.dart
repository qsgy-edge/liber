import 'dart:math' as math;

import 'package:fjs/fjs.dart'
    show ConvertTarget, TextEngineError_OffsetOutOfRange, TextSeparatorSpan;

import '../domain/contracts.dart';
import '../source/content_processing.dart';
import '../store/local_library.dart';
import '../store/progress.dart';
import 'library_access.dart';
import 'reader_engine.dart';
import 'reader_offset_map.dart';
import 'reader_restore.dart';
import 'text_engine.dart';

/// The chapter a position falls in: the last boundary at or before it, keyed by
/// its own start offset — D4's stable local chapter key — with its index in the
/// TOC. Null when the file has no chaptering at all.
({String key, int index})? chapterAt(
  List<ReaderChapter> chapters,
  int textOffset,
) {
  ({String key, int index})? found;
  for (var index = 0; index < chapters.length; index++) {
    if (chapters[index].codeUnitOffset > textOffset) break;
    found = (key: '${chapters[index].codeUnitOffset}', index: index);
  }
  return found;
}

const _anchorCodeUnits = 32;

/// The anchor a record keeps: the line's first code units, verbatim, capped at
/// the 32 the schema documents. A line with no text has no anchor to find, and
/// null says so.
String? anchorOf(String lineText) {
  final newline = lineText.indexOf('\n');
  final line = newline < 0 ? lineText : lineText.substring(0, newline);
  if (line.isEmpty) return null;
  return line.substring(0, math.min(_anchorCodeUnits, line.length));
}

/// One thing the local reader has to say about the position it opened at, as a
/// code the page renders (#73).
///
/// The engine has no `AppLocalizations` and does not reach the widget layer, so
/// it reports *what* it noticed rather than the interface's words: each value's
/// name is also the ARB key its copy lives under
/// (`LocalReaderNotice.readerRestoreRelocated` ↔
/// `AppLocalizations.readerRestoreRelocated`), so one concept has one spelling
/// across the boundary — the split #72 established for the store layer.
///
/// The reader keeps its own code set rather than reusing #72's `StoreMessage`: a
/// notice here takes no arguments, is reported fresh at every open instead of
/// being read back from a stored report, and `StoreMessageCode` is the store's
/// and the source layer's vocabulary — sharing it would put the reader's words in
/// the store's enum and carry argument, JSON and literal-fallback machinery that
/// nothing on this path uses.
enum LocalReaderNotice {
  /// The stored anchor was near the record but not on it, and the position was
  /// relocated by the anchor it did find (`RestoreTier.relocated`).
  readerRestoreRelocated,

  /// The stored anchor was gone from the file and the position was searched for
  /// (`RestoreTier.searched`).
  readerRestoreSearched,

  /// The file was replaced and only the line number still identified the
  /// position (`RestoreTier.lineIndex`).
  readerRestoreLineIndex,

  /// The file was replaced and only the percentage still identified the position
  /// (`RestoreTier.percentage`).
  readerRestorePercentage,

  /// The replace rules rewrote or deleted the line the position was on: the
  /// deleted-offset policy (`reader_offset_map.dart`) put the reader on the
  /// run's own text instead. The position itself is not lost — it is still the
  /// raw file's offset — but what it shows has moved, and D4 reports that
  /// instead of moving silently.
  readerDeletedPosition,
}

/// What the reader has to say about the position it restored, or null when the
/// stored position still held.
///
/// D4: the fallback tiers report the change instead of jumping silently, and so
/// do the tolerant ones — a relocated position is worth saying out loud.
LocalReaderNotice? restoreNotice(RestoreTier tier) => switch (tier) {
  RestoreTier.exact => null,
  RestoreTier.relocated => LocalReaderNotice.readerRestoreRelocated,
  RestoreTier.searched => LocalReaderNotice.readerRestoreSearched,
  RestoreTier.lineIndex => LocalReaderNotice.readerRestoreLineIndex,
  RestoreTier.percentage => LocalReaderNotice.readerRestorePercentage,
};

/// The local reader's one open book: the file's index, the position the reader
/// is at, and the one bounded window on screen (D4/D10).
///
/// Nothing here reads the file as a document. The index is one streaming pass
/// the store keeps in `text_index` and `local_files`, the position is the
/// five-field `progress` row, and every page is a window of [pageCodeUnits] code
/// units that seeks to the nearest stored anchor.
///
/// When a [processing] instance is set, the page is not the file's own text: the
/// reader materialises the bounded **unit** the position falls in (a chapter, or
/// a capped slice of one), and shows a window of the body produced by
/// [ContentProcessing.content]. If a chapter has only a heading and processing
/// yields no body, it shows [ContentProcessing.displayTitle], anchored to that
/// same raw line. An oversized title-only line bypasses whole-title processing
/// and is paged verbatim. For a body, the unit's [ReaderOffsetMap] translates
/// the raw file's position to and from processed text, so a record written before
/// the rules ran stays valid when the rules change.
/// That translation is exact: it reads the edit script the entry returns for the
/// unit, so a rule that inserts or deletes lines moves the lines after it by
/// exactly what it changed. A position inside a line the rules rewrote or
/// deleted has no image of its own; the map's deleted-offset policy puts the
/// reader on the rewritten run's own boundary and the reader reports it with
/// [LocalReaderNotice.readerDeletedPosition].
/// With [processing] null the reader is the plain window reader it was, the way
/// the online page falls back to the source's own text while its rules load.
class LocalReader {
  LocalReader({
    required this.engine,
    required this.library,
    required this.book,
    this.processing,
    this.script,
    this.pageCodeUnits = 4096,
    this.relocateLines = 200,
    this.unitCodeUnits = 102400,
    this.readChunkCodeUnits = 64 * 1024,
  });

  final ReaderEngine engine;
  final LocalLibrary library;
  final LocalBook book;

  /// The user's replace rules for this book, applied through #17's one text
  /// entry. Null shows the file's own text; a book opens with none until the
  /// space's rules are read, the way the online page does.
  ///
  /// [applyScript] sets the conversion on this instance and on [processing], so
  /// the processed and the unprocessed paths always render one target.
  final ContentProcessing? processing;

  /// The script the page renders, or null for the file's own characters. Which
  /// target a reader wants is `lib/settings/reader_script.dart`'s resolution.
  /// In processed mode the conversion is [processing]'s (it converts its own
  /// output); [applyScript] keeps this field and that instance in step.
  ConvertTarget? script;

  /// A page: a few thousand code units, not a document.
  final int pageCodeUnits;

  /// D4's "±N lines" for the near restore tier.
  final int relocateLines;

  /// The materialisation target, snapped to a line start. A single body line
  /// can exceed it; an oversized title-only line is paged instead. It matches
  /// the frozen reader's `maxLengthWithToc` (102400) measured in bytes.
  final int unitCodeUnits;

  /// How much raw text one materialisation read asks the engine for. A unit is
  /// assembled from bounded reads of this size, never one document read.
  final int readChunkCodeUnits;

  ReaderIndex? _index;
  ReaderLines? _lines;
  bool _indexLacksToc = false;
  bool _openingCachedPage = false;
  ReaderWindow? _window;
  ProgressRecord? _position;
  List<LocalReaderNotice> _notices = const <LocalReaderNotice>[];
  String? _error;
  bool _busy = true;
  Future<void> _operations = Future.value();

  // Keep ignoring script changes requested during an open, even if the open
  // is still queued. The initial script setting before open must get through.
  int _pendingOpens = 0;

  _ReaderUnit? _unit;
  // For raw headings this is the grid cut before surrogate adjustment.
  int _pageStart = 0;
  final Map<int, List<int>> _unitBoundaries = {};

  bool get _processed => processing != null;

  /// The bounded window on screen. In processed mode its text is the processed
  /// text and its offsets are processed offsets; otherwise both are the file's.
  ReaderWindow? get window => _window;

  /// The page as it is rendered.
  String get text => _window == null
      ? ''
      : (_processed ? _window!.text : engine.render(_window!.text, script));

  /// Where the reader is, as the five-field record. Always the raw file's space.
  ProgressRecord? get position => _position;

  /// What the reader had to change about the stored position: the restore
  /// tier's code and, when the replace rules rewrote the line the position was
  /// on, [LocalReaderNotice.readerDeletedPosition] after it. Empty when the
  /// stored position still held.
  List<LocalReaderNotice> get notices => _notices;

  /// Why the book could not be opened, or null.
  String? get error => _error;

  bool get busy => _busy || _pendingOpens != 0;

  bool get hasPrevious {
    if (_processed) {
      final unit = _unit;
      if (unit == null) return false;
      return !(unit.rawStart == 0 && _pageStart == 0);
    }
    return (_position?.lineStart ?? 0) > 0;
  }

  bool get hasNext {
    final index = _index;
    if (index == null) return false;
    if (_processed) {
      final unit = _unit;
      if (unit == null) return false;
      return _hasMorePages(unit) || unit.rawEnd < index.codeUnitLength;
    }
    final window = _window;
    if (window == null) return false;
    return !window.atEnd &&
        window.textOffset + window.text.length < index.codeUnitLength;
  }

  bool _hasMorePages(_ReaderUnit unit) => unit.heading?.rawLength != null
      ? _window?.atEnd == false
      : _pageStart + (_window?.text.length ?? 0) < unit.processedText.length;

  // A turn reads the current boundary, updates the page and saves progress as
  // one operation. Check availability after earlier turns, not when queued.
  Future<void> _serialize(Future<void> Function() action) {
    final result = _operations.then((_) => action());
    _operations = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  /// Opens the book at its stored position, through D4's tiers.
  ///
  /// The stored index is trusted only while the file's modification time still
  /// matches; when it does not — or when the anchor is not where the record
  /// says it is — the file is indexed again, and the record is restored against
  /// the file as it is now.
  Future<void> open() {
    _pendingOpens += 1;
    return _serialize(_open);
  }

  Future<void> _open() async {
    _busy = true;
    _error = null;
    try {
      final file = await library.statBook(book);
      if (file == null) {
        // D4's loudest case: the path itself is gone. That is a relink, and the
        // reader says so instead of showing a file that is not there.
        await library.setNeedsRelink(book, true);
        _error = '文件不存在，需要重新关联本地文件';
        return;
      }
      final modifiedAt = file.modifiedAt;
      final facts = await library.fileIndex(book);
      final stored = await library.progressRecordOf(book.id);
      // Recheck a cached empty file: it may have been refilled at the same mtime.
      final cached = facts.describes(modifiedAt) && facts.textLength != 0
          ? _asIndex(facts)
          : null;
      var openedFromCache = false;
      ReaderIndex? fresh;
      if (cached != null) {
        _indexLacksToc = true;
        _openingCachedPage = true;
        try {
          final restored = stored == null
              ? null
              : await _resolve(cached, stored);
          if (restored == null || !restored.changed) {
            await _showInitialPage(cached, stored, restored);
            openedFromCache = true;
          }
        } on _CachedTocLengthChanged catch (change) {
          fresh = change.index;
        } on EarlyReaderEof {
          // The anchor can still match even when a read proves the old length
          // wrong. Reindex and rerun D4 before publishing the initial page.
        } on TextEngineError_OffsetOutOfRange {
          if (!_indexLacksToc) rethrow;
          // The initial page needed a boundary past EOF. Restore again once.
        } finally {
          _openingCachedPage = false;
        }
      }
      if (openedFromCache) {
        _lines = _linesFor(_index!);
        await library.setNeedsRelink(book, false);
        return;
      }

      final index = fresh ?? await engine.index(book.path);
      await library.putFileIndex(
        book,
        encoding: index.encoding,
        codeUnitLength: index.codeUnitLength,
        modifiedAt: modifiedAt,
        anchors: index.anchors,
      );
      if (index.codeUnitLength == 0) {
        _error = '文件是空的';
        return;
      }
      _indexLacksToc = false;
      final restored = stored == null ? null : await _resolve(index, stored);
      // D4's change detection feeds the relink flag.
      await library.setNeedsRelink(book, restored != null && restored.changed);
      await _showInitialPage(index, stored, restored);
      if (restored != null && restored.changed) await _save();
    } on LibraryAccessFailure catch (error) {
      if (error.code == LibraryAccessError.permission ||
          error.code == LibraryAccessError.missing) {
        await library.setNeedsRelink(book, true);
      }
      _error = '$error';
    } on Object catch (error) {
      _error = '$error';
    } finally {
      _busy = false;
      _pendingOpens -= 1;
    }
  }

  Future<void> _showInitialPage(
    ReaderIndex index,
    ProgressRecord? stored,
    RestoredPosition? restored,
  ) async {
    _useIndex(index);
    if (_processed && _indexLacksToc) {
      final lineStart = restored?.line.start ?? 0;
      final savedChapter = int.tryParse(stored?.chapterKey ?? '');
      // A saved chapter also determines the page's bounds and body rules
      // when the restored line is not itself a title.
      if (await _mightBeShortHeading(lineStart) ||
          (savedChapter != null &&
              savedChapter >= 0 &&
              savedChapter < lineStart &&
              await _mightBeShortHeading(savedChapter))) {
        index = await _recoverCachedToc();
      }
    }
    final restoredNotice = restored == null
        ? null
        : restoreNotice(restored.tier);
    var notices = restoredNotice == null
        ? const <LocalReaderNotice>[]
        : <LocalReaderNotice>[restoredNotice];
    final position = restored == null
        ? _startPosition(index)
        : _recordAt(
            index,
            stored: stored!,
            line: restored.line,
            offsetInLine: restored.offsetInLine,
          );
    if (_processed) {
      final lineStart = position.lineStart;
      final unit = await _materialiseInitialUnit(lineStart);
      final heading = unit.heading;
      // A displayed heading survived, but separator lines still belong to
      // the body and its edit script determines whether they were deleted.
      if ((heading == null || lineStart >= heading.rawEnd) &&
          unit.bodyMap.imageOf(lineStart) == null) {
        notices = <LocalReaderNotice>[
          ...notices,
          LocalReaderNotice.readerDeletedPosition,
        ];
      }
      final pageStart = heading == null
          ? _processedLineStartAt(
              unit.processedText,
              unit.bodyMap.processedForRaw(lineStart),
            )
          : 0;
      await _showProcessedPage(unit, pageStart, position);
    } else {
      await _readRawPage(position);
    }
    _notices = notices;
  }

  /// The next page.
  ///
  /// In the file's own text it is the line the current window ends in, so the
  /// reader advances by whole lines while the offset stays a code-unit index. In
  /// processed mode it is the next window of the unit's processed text, and past
  /// the unit it materialises the next unit.
  Future<void> next() => _serialize(_next);

  Future<void> _next() async {
    if (!_processed) {
      final window = _window;
      final lines = _lines;
      if (window == null || lines == null || !hasNext) return;
      final raw = window.textOffset + window.text.length;
      await _move(await lines.lineAt(raw), raw: raw);
      return;
    }
    final unit = _unit;
    final index = _index;
    if (unit == null || index == null || !hasNext) return;
    if (_hasMorePages(unit)) {
      final sliceEnd = _pageStart + _window!.text.length;
      final int pageStart;
      if (unit.heading?.rawLength != null) {
        pageStart = _pageStart + _rawHeadingPageStride;
      } else if (unit.heading == null) {
        final start = _processedLineStartAt(unit.processedText, sliceEnd);
        pageStart = start > _pageStart
            ? start
            : _nextProcessedLineStart(unit.processedText, _pageStart);
      } else {
        pageStart = sliceEnd;
      }
      await _showProcessedPage(unit, pageStart, _position!);
      await _save();
      return;
    }
    if (unit.rawEnd >= index.codeUnitLength) return;
    final next = await _materialise(unit.rawEnd);
    await _showProcessedPage(next, 0, _position!);
    await _save();
  }

  /// The previous page.
  Future<void> previous() => _serialize(_previous);

  Future<void> _previous() async {
    if (!_processed) {
      final position = _position;
      final lines = _lines;
      if (position == null || lines == null || !hasPrevious) return;
      final raw = math.max(0, position.lineStart - pageCodeUnits);
      await _move(await lines.lineAt(raw), raw: raw);
      return;
    }
    final unit = _unit;
    if (unit == null || !hasPrevious) return;
    if (_pageStart > 0) {
      final heading = unit.heading;
      final pageStart = heading?.rawLength != null
          ? _pageStart - _rawHeadingPageStride
          : heading != null
          ? heading.pageStarts.lastWhere((start) => start < _pageStart)
          : _processedLineStartAt(
              unit.processedText,
              math.max(0, _pageStart - pageCodeUnits),
            );
      await _showProcessedPage(unit, pageStart, _position!);
      await _save();
      return;
    }
    final boundary = unit.rawStart;
    var raw = boundary - 1;
    while (raw >= 0) {
      final previous = await _materialise(
        await _unitStartFor(raw),
        containing: raw,
        previousBoundary: boundary,
      );
      final heading = previous.heading;
      final rawLength = heading?.rawLength;
      final text = previous.processedText;
      var pageStart = rawLength != null
          ? (rawLength - 1) ~/ _rawHeadingPageStride * _rawHeadingPageStride
          : heading?.pageStarts.last ??
                _processedLineStartAt(
                  text,
                  math.max(0, text.length - pageCodeUnits),
                );
      if (heading == null) {
        // TOC recovery can put both pages in one unit. Only count visible
        // text that is inside the rendered page and before the old boundary.
        final prefixEnd = previous.processedPrefixEnd ?? text.length;
        pageStart = _processedLineStartAt(
          text,
          math.min(pageStart, prefixEnd - 1),
        );
        bool hasVisiblePredecessor(int start) {
          final end = math.min(prefixEnd, _bodyPageEnd(text, start));
          return end > start && text.substring(start, end).trim().isNotEmpty;
        }

        while (pageStart > 0 && !hasVisiblePredecessor(pageStart)) {
          pageStart = _processedLineStartAt(text, pageStart - 1);
        }
        if (!hasVisiblePredecessor(pageStart)) {
          raw = previous.rawStart - 1;
          continue;
        }
      }
      await _showProcessedPage(previous, pageStart, _position!);
      await _save();
      return;
    }
  }

  /// Writes the position the reader is at as its five-field record.
  Future<void> save() => _serialize(_save);

  Future<void> _save() async {
    final position = _position;
    if (position == null) return;
    await library.saveProgressRecord(book.id, position);
  }

  /// Re-renders the current page in [target] without reopening the book: the
  /// file is not indexed again and the stored position does not move, so only
  /// the characters on screen change.
  ///
  /// In the file's own text the page is re-rendered from the window the reader
  /// already holds; in processed mode the unit is materialised again to convert
  /// its body or title. A book that is still opening ignores the call and
  /// opens with the script it was already given.
  Future<void> applyScript(ConvertTarget? target) async {
    if (_pendingOpens != 0) return;
    await _serialize(() => _applyScript(target));
  }

  Future<void> _applyScript(ConvertTarget? target) async {
    processing?.script = target;
    if (script == target) return;
    script = target;
    final unit = _unit;
    final position = _position;
    if (!_processed ||
        _index == null ||
        unit == null ||
        position == null ||
        unit.heading?.rawLength != null) {
      return;
    }
    _busy = true;
    try {
      final next = await _materialise(unit.rawStart);
      final heading = next.heading;
      final pageStart = heading == null
          ? _processedLineStartAt(
              next.processedText,
              next.bodyMap.processedForRaw(position.lineStart),
            )
          : unit.heading != null
          ? heading.pageStarts.lastWhere((start) => start <= _pageStart)
          : 0;
      await _showProcessedPage(next, pageStart, position);
    } on Object catch (error) {
      _error = '$error';
    } finally {
      _busy = false;
    }
  }

  // --- The file's own text (processing is null) ----------------------------

  /// Moves to the line [target] was found in, keeping how far into that line
  /// [raw] is — D4's intra-line offset, which a line alone cannot carry.
  Future<void> _move(WindowedLine target, {required int raw}) async {
    final index = _index;
    final position = _position;
    if (index == null || position == null) return;
    await _readRawPage(
      _recordAt(
        index,
        stored: position,
        line: target.line,
        offsetInLine: raw - target.line.start,
      ),
    );
    await _save();
  }

  /// Reads the window that shows the reader's line and keeps the anchor the
  /// record is written with.
  Future<void> _readRawPage(ProgressRecord position) async {
    final lines = _lines!;
    final window = await lines.read(
      position.lineStart,
      maxCodeUnits: pageCodeUnits,
    );
    _window = window;
    _position = position.withAnchor(anchorOf(window.text));
  }

  // --- The processed text (processing is set) ------------------------------

  Future<_ReaderUnit> _materialiseInitialUnit(int lineStart) async {
    final unit = await _materialise(
      await _unitStartFor(lineStart),
      containing: lineStart,
    );
    // A unit starting beyond the target was already checked from its heading.
    if (!unit.isInvisibleSeparator ||
        !_hasWholeUnitBodyTransforms ||
        lineStart < unit.rawStart) {
      return unit;
    }
    final region = _regionAt(lineStart);
    final chapter = region.headingAt(region.start, _index!);
    if (chapter == null || unit.rawStart == region.start) return unit;
    final range = await _unitRange(region.start, region);
    return await _oversizedHeadingFallback(chapter, region, range, unit) ??
        unit;
  }

  /// Materialises the unit [rawStart] begins and processes it through the one
  /// text entry.
  ///
  /// A unit that begins at a chapter boundary strips the heading line before
  /// the body reaches the entry, as the frozen `TextFile.getContent` does.
  Future<_ReaderUnit> _materialise(
    int rawStart, {
    int? containing,
    int? previousBoundary,
  }) async {
    final index = _index!;
    final region = _regionAt(rawStart);
    final range = await _unitRange(rawStart, region);
    // The boundary lookup can recover the missing TOC. Recompute the region
    // before concatenating text so a giant heading never becomes body input.
    if (index != _index) {
      return _materialiseAfterToc(rawStart, containing, previousBoundary);
    }
    final chapter = region.headingAt(rawStart, index);
    final rawEnd = range.end;
    final bodyStart = range.bodyStart;
    // When a stripped heading fills the unit, show the first body unit.
    // Walking backward from that body must stay before its boundary.
    if (chapter != null &&
        rawEnd == bodyStart &&
        rawEnd < region.end &&
        (previousBoundary == null || rawEnd < previousBoundary)) {
      final first = await _materialise(
        bodyStart,
        previousBoundary: previousBoundary,
      );
      if (_hasWholeUnitBodyTransforms &&
          (previousBoundary == null || previousBoundary >= region.end)) {
        return await _oversizedHeadingFallback(chapter, region, range, first) ??
            first;
      }
      return first;
    }
    final body = range.discardedBlankBody
        ? ''
        : range.trimmedSeparatorLine ??
              range.blankBody ??
              await _readRange(
                bodyStart,
                rawEnd,
                preserveSurrogates: _indexLacksToc,
              );
    // A cached unit can run past a short title into another chapter. Recover
    // the directory before that line is passed to body rules or displayed.
    if (_indexLacksToc && _possibleHeading.hasMatch(body)) {
      await _recoverCachedToc();
      return _materialiseAfterToc(rawStart, containing, previousBoundary);
    }
    final trimmedLength = range.trimmedSeparatorLine == null
        ? 0
        : rawEnd - bodyStart - body.length;
    final rawPrefixEnd = previousBoundary != null && previousBoundary < rawEnd
        ? (previousBoundary - bodyStart - trimmedLength).clamp(0, body.length)
        : null;
    final processed = range.discardedBlankBody
        ? ProcessedContent(
            text: '',
            edits: [ContentEdit(start: 0, end: rawEnd - bodyStart, length: 0)],
          )
        : await processing!.content(
            body,
            chapterTitle: region.title,
            rawPrefixEnd: rawPrefixEnd,
          );
    // The entry's own edit script names the ranges the run rewrote, so no
    // text has to be compared to tell which raw positions were deleted.
    final map = ReaderOffsetMap.fromEdits(
      trimmedLength == 0
          ? processed.edits
          : _restoreLeadingTrim(processed.edits, trimmedLength),
      rawBase: bodyStart,
    );
    // The frozen TXT reader considers separator whitespace after a heading
    // blank. Require the whole raw chapter and still let body rules produce
    // text before falling back to the heading.
    final isInvisibleSeparator = processed.text.isEmpty && body.trim().isEmpty;
    if (chapter != null && rawEnd == region.end && isInvisibleSeparator) {
      return _headingUnit(
        chapter,
        region,
        rawEnd: rawEnd,
        bodyStart: bodyStart,
        rawLength: range.oversizedHeadingLength,
        bodyMap: map,
      );
    }
    return _ReaderUnit(
      rawStart: rawStart,
      rawEnd: rawEnd,
      processedText: processed.text,
      bodyMap: map,
      processedPrefixEnd: processed.processedPrefixEnd,
      isInvisibleSeparator: isInvisibleSeparator,
    );
  }

  /// Both chapter entry and restore require the same whole-chapter proof. Keep
  /// the target unit, and process each other real paging unit at most once.
  Future<_ReaderUnit?> _oversizedHeadingFallback(
    ReaderChapter chapter,
    _Region region,
    _UnitRange range,
    _ReaderUnit known,
  ) async {
    final headingLength = range.oversizedHeadingLength;
    final bodyStart = range.bodyStart;
    if (headingLength == null || range.end != bodyStart) return null;
    for (var offset = bodyStart; offset < region.end;) {
      final unit = offset == known.rawStart
          ? known
          : await _materialise(offset);
      if (!unit.isInvisibleSeparator) return null;
      offset = unit.rawEnd;
    }
    return _headingUnit(
      chapter,
      region,
      rawEnd: region.end,
      bodyStart: bodyStart,
      rawLength: headingLength,
      bodyMap: ReaderOffsetMap.fromEdits([
        ContentEdit(start: 0, end: region.end - bodyStart, length: 0),
      ], rawBase: bodyStart),
    );
  }

  /// Translate edits of the compact line (empty or LF) back to the raw line.
  /// Adjacent edits are joined just as the processing trace joins them.
  Iterable<ContentEdit> _restoreLeadingTrim(
    List<ContentEdit> edits,
    int trim,
  ) sync* {
    if (edits.isEmpty || edits.first.start != 0) {
      yield ContentEdit(start: 0, end: trim, length: 0);
    }
    for (var i = 0; i < edits.length; i++) {
      final edit = edits[i];
      yield ContentEdit(
        start: i == 0 && edit.start == 0 ? 0 : trim + edit.start,
        end: trim + edit.end,
        length: edit.length,
      );
    }
  }

  Future<_ReaderUnit> _headingUnit(
    ReaderChapter chapter,
    _Region region, {
    required int rawEnd,
    required int bodyStart,
    required int? rawLength,
    required ReaderOffsetMap bodyMap,
  }) async {
    // A TOC title can be just a regex match. Use the original line, but do
    // not concatenate an oversized one for whole-title processing.
    final rawStart = chapter.codeUnitOffset;
    final heading = rawLength != null
        ? (await _lines!.read(
            rawStart,
            maxCodeUnits: math.min(_anchorCodeUnits + 1, rawLength),
          )).text
        : await _readRange(rawStart, bodyStart, preserveSurrogates: true);
    final title = rawLength != null
        ? ''
        : await processing!.displayTitle(heading);
    return _ReaderUnit(
      rawStart: rawStart,
      rawEnd: rawEnd,
      processedText: title,
      bodyMap: bodyMap,
      heading: _ReaderHeading(
        rawEnd: bodyStart,
        anchor: _headingAnchorOf(heading),
        lineIndex: chapter.lineIndex,
        chapterIndex: region.chapterIndex!,
        rawLength: rawLength,
        pageStarts: rawLength != null ? const [] : _titlePageStarts(title),
      ),
    );
  }

  Future<_ReaderUnit> _materialiseAfterToc(
    int rawStart,
    int? containing,
    int? previousBoundary,
  ) async {
    final start = containing == null
        ? rawStart
        : await _unitStartFor(containing);
    return _materialise(start, previousBoundary: previousBoundary);
  }

  Future<_UnitRange> _unitRange(int start, _Region region) async {
    final chapter = region.headingAt(start, _index!);
    final headingEnd = chapter == null
        ? start
        : await _endOfHeading(chapter, region.end);
    // A heading at or beyond the cap already supplies the next line start.
    final boundary = headingEnd >= start + unitCodeUnits
        ? (end: math.min(headingEnd, region.end), separatorLine: null)
        : await _nextBoundary(start, region);
    final end = boundary.end;
    final bodyStart = math.min(headingEnd, end);
    if (bodyStart - start > unitCodeUnits) {
      final length = await _headingTextLength(start, bodyStart);
      if (length > unitCodeUnits) {
        // A giant heading can still own a bounded, separator-only body.
        // Keep it in this unit so the body rules and deleted-position map
        // see the separators before the reader falls back to the heading.
        if (end < region.end) {
          if (region.end - bodyStart <= unitCodeUnits) {
            final tail = await _readRange(bodyStart, region.end);
            if (tail.trim().isEmpty) {
              return _UnitRange(
                end: region.end,
                bodyStart: bodyStart,
                oversizedHeadingLength: length,
                blankBody: tail,
              );
            }
          } else if (await _discardsBlankRange(bodyStart, region)) {
            return _UnitRange(
              end: region.end,
              bodyStart: bodyStart,
              oversizedHeadingLength: length,
              discardedBlankBody: true,
            );
          }
        }
        return _UnitRange(
          end: end,
          bodyStart: bodyStart,
          oversizedHeadingLength: length,
        );
      }
    }
    return _UnitRange(
      end: end,
      bodyStart: bodyStart,
      trimmedSeparatorLine: switch (boundary.separatorLine) {
        null => null,
        TextSeparatorSpan(:final endsWithLf) => endsWithLf ? '\n' : '',
      },
    );
  }

  bool get _hasWholeUnitBodyTransforms {
    final processor = processing!;
    return processor.useReSegment ||
        (processor.useReplaceRule &&
            processor.rules.contentRules.any(
              (rule) => rule.pattern.isNotEmpty,
            ));
  }

  // Dart trim's documented candidates, filtered by the actual runtime (which
  // may differ on NEL). Without line trim only the paragraph cutset can shape
  // a separator to nothing. As with body.trim(), controls aren't separators.
  static final _lineTrimChars = String.fromCharCodes(
    '\u0009\u000a\u000b\u000c\u000d\u0020\u0085\u00a0\u1680'
            '\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a'
            '\u2028\u2029\u202f\u205f\u3000\ufeff'
        .codeUnits
        .where((unit) => String.fromCharCode(unit).trim().isEmpty),
  );
  static final _shapeTrimChars = String.fromCharCodes(
    _lineTrimChars.codeUnits.where((unit) => unit <= 0x20 || unit == 0x3000),
  );

  ReaderSeparatorScanner? get _separatorScanner {
    final processor = processing!;
    final reader = engine;
    // The native converter does not turn separators into content. A custom
    // converter still needs to see the original text.
    if (reader case ReaderSeparatorScanner scanner
        when processor.script == null ||
            processor.convert == TextEngine.convertTo) {
      return scanner;
    }
    return null;
  }

  Future<TextSeparatorSpan?> _scanSeparator(
    ReaderSeparatorScanner scanner,
    int start,
    int end, {
    bool stopAtLf = false,
  }) {
    final lines = _lines!;
    return scanner.scanSeparatorRange(
      path: lines.path,
      encoding: lines.index.encoding,
      textOffset: start,
      length: end - start,
      trimChars: processing!.useReplaceRule ? _lineTrimChars : _shapeTrimChars,
      stopAtLf: stopAtLf,
      anchor: lines.anchorBefore(start),
    );
  }

  Future<bool> _discardsBlankRange(int start, _Region region) async {
    if (_hasWholeUnitBodyTransforms) return false;
    final scanner = _separatorScanner;
    if (scanner != null) {
      return await _scanSeparator(scanner, start, region.end) != null;
    }
    final processor = processing!;
    final maxChunk = math.min(readChunkCodeUnits, unitCodeUnits);
    for (var offset = start; offset < region.end;) {
      final part = await _lines!.read(
        offset,
        maxCodeUnits: math.min(maxChunk, region.end - offset),
      );
      if (part.text.isEmpty || part.text.trim().isNotEmpty) return false;
      final shaped = await processor.content(
        part.text,
        chapterTitle: region.title,
      );
      if (shaped.text.isNotEmpty) return false;
      offset += part.text.length;
    }
    return true;
  }

  Future<int> _endOfHeading(ReaderChapter chapter, int regionEnd) async {
    final lines = _lines!;
    final start = chapter.codeUnitOffset;
    final span = regionEnd - start;
    final nextLine = chapter.lineIndex + 1;
    final anchor = lines.anchorAtLine(nextLine);
    if (anchor != null && anchor.lineIndex == nextLine) {
      return anchor.codeUnitOffset;
    }

    final first = await lines.read(
      start,
      maxCodeUnits: math.min(pageCodeUnits, span),
    );
    final newline = first.text.indexOf('\n');
    if (newline >= 0) return start + newline + 1;
    if (first.text.length == span) return regionEnd;

    // A fresh TOC's unanchored successor is within the default 32 KiB byte
    // stride of the preceding anchor, hence at most 32 Ki UTF-16 units away.
    var upper = math.min(regionEnd, start + 32 * 1024);
    if (span > unitCodeUnits &&
        (lines.anchorBefore(regionEnd - 1)?.lineIndex ?? 0) < nextLine) {
      final tail = await lines.read(regionEnd - 1, maxCodeUnits: 1);
      if (tail.lineIndex == chapter.lineIndex) return regionEnd;
      if (tail.lineIndex == nextLine) return tail.lineCodeUnitOffset;
      upper = math.min(upper, tail.lineCodeUnitOffset);
    }

    var lower = start + first.text.length;
    if (upper - lower <= readChunkCodeUnits) {
      if (upper <= lower) return regionEnd;
      final rest = await lines.read(lower, maxCodeUnits: upper - lower);
      final end = rest.text.indexOf('\n');
      return end < 0 ? regionEnd : lower + end + 1;
    }

    // A small read budget cannot cover the remaining prefix in one call.
    // Narrow by line metadata instead of re-decoding growing page prefixes.
    while (lower < upper) {
      final middle = (lower + upper) ~/ 2;
      final probe = await lines.read(middle, maxCodeUnits: 1);
      if (probe.lineIndex == nextLine) return probe.lineCodeUnitOffset;
      if (probe.lineIndex < nextLine) {
        if (probe.text == '\n') return middle + 1;
        lower = middle + 1;
      } else {
        upper = probe.lineCodeUnitOffset;
      }
    }
    return regionEnd;
  }

  /// The heading's raw length without its line terminator.
  Future<int> _headingTextLength(int start, int end) async {
    final tailStart = math.max(start, end - 2);
    final tail = await _lines!.read(tailStart, maxCodeUnits: end - tailStart);
    final terminator = tail.text.endsWith('\r\n')
        ? 2
        : tail.text.endsWith('\n') || tail.text.endsWith('\r')
        ? 1
        : 0;
    return end - start - terminator;
  }

  /// A heading anchor comes from the raw line. Read at least one unit beyond
  /// the anchor when available so the native window does not split its pair.
  String? _headingAnchorOf(String heading) {
    final prefix = anchorOf(heading);
    if (prefix == null ||
        !_isHighSurrogate(prefix.codeUnitAt(prefix.length - 1))) {
      return prefix;
    }
    return prefix.substring(0, prefix.length - 1);
  }

  static bool _isHighSurrogate(int codeUnit) => (codeUnit & 0xfc00) == 0xd800;

  /// Reads the raw code units `[start, end)` in bounded windows. Oversized
  /// headings are paged separately; a single body line can exceed the cap.
  Future<String> _readRange(
    int start,
    int end, {
    bool preserveSurrogates = false,
  }) async {
    final buffer = StringBuffer();
    final chunkCodeUnits = preserveSurrogates
        ? math.max(2, readChunkCodeUnits)
        : readChunkCodeUnits;
    var offset = start;
    while (offset < end) {
      final window = await _lines!.read(
        offset,
        maxCodeUnits: math.min(chunkCodeUnits, end - offset),
      );
      var text = window.text;
      if (text.isEmpty) break;
      if (preserveSurrogates && !window.atEnd && offset + text.length < end) {
        final last = text.codeUnitAt(text.length - 1);
        if (text.length > 1 && (last == 0xfffd || _isHighSurrogate(last))) {
          // Native windows turn a cut surrogate into U+FFFD. Read that last
          // unit again with its neighbour; a literal U+FFFD is kept as well.
          text = text.substring(0, text.length - 1);
        }
      }
      buffer.write(text);
      offset += text.length;
      if (window.atEnd) break;
    }
    return buffer.toString();
  }

  /// Publish the proposed processed page and its raw position only after all
  /// reads succeed, so a queued turn starts from the last successful page.
  Future<void> _showProcessedPage(
    _ReaderUnit unit,
    int pageStart,
    ProgressRecord position,
  ) async {
    final heading = unit.heading;
    final rawLength = heading?.rawLength;
    final ReaderWindow window;
    final ProgressRecord nextPosition;
    var start = pageStart;
    if (rawLength != null) {
      window = await _readRawHeadingPage(unit, start, rawLength);
      nextPosition = _headingPosition(unit, heading!, position);
    } else {
      final length = unit.processedText.length;
      start = start.clamp(0, length);
      if (start == length && length > 0) {
        // The deleted-offset policy can land past the text left by a run.
        // Show the last line the run kept instead.
        start = _processedLineStartAt(unit.processedText, length);
      }
      final end = heading == null
          ? _bodyPageEnd(unit.processedText, start)
          : _titlePageEnd(unit.processedText, start);
      window = ReaderWindow(
        text: unit.processedText.substring(start, end),
        textOffset: start,
        lineCodeUnitOffset: _processedLineStartAt(unit.processedText, start),
        lineIndex: _processedLineIndex(unit.processedText, start),
        atEnd: end >= length,
      );
      if (heading == null) {
        final line = await _lines!.lineAt(unit.bodyMap.rawForProcessed(start));
        nextPosition = _recordAt(
          _index!,
          stored: position,
          line: line.line,
          offsetInLine: 0,
        ).withAnchor(anchorOf(line.text));
      } else {
        nextPosition = _headingPosition(unit, heading, position);
      }
    }
    _unit = unit;
    _pageStart = start;
    _window = window;
    _position = nextPosition;
  }

  int get _rawHeadingPageStride => math.max(2, pageCodeUnits);

  /// Use a fixed grid so previous and next agree without storing page starts.
  /// Snap a cut between surrogates back one unit, which can make the next page
  /// one unit longer than the stride. Read both cuts with the page in one seek.
  Future<ReaderWindow> _readRawHeadingPage(
    _ReaderUnit unit,
    int start,
    int length,
  ) async {
    final end = math.min(length, start + _rawHeadingPageStride);
    final probeStart = math.max(0, start - 1);
    final probeEnd = math.min(length, end + 1);
    final window = await _lines!.read(
      unit.rawStart + probeStart,
      maxCodeUnits: probeEnd - probeStart,
    );
    int cutAt(int offset) {
      final cut = offset - probeStart;
      return _splitsSurrogatePair(window.text, cut) ? cut - 1 : cut;
    }

    final pageStart = cutAt(start);
    return ReaderWindow(
      text: window.text.substring(pageStart, cutAt(end)),
      textOffset: probeStart + pageStart,
      lineCodeUnitOffset: 0,
      lineIndex: 0,
      atEnd: end == length,
    );
  }

  ProgressRecord _headingPosition(
    _ReaderUnit unit,
    _ReaderHeading heading,
    ProgressRecord position,
  ) {
    // Every title page belongs to the same raw line. A restored separator
    // position belongs to the body instead, even when it is blank.
    final offsetInLine =
        position.lineStart == unit.rawStart &&
            position.textOffset < heading.rawEnd
        ? position.offsetInLine
        : 0;
    return ProgressRecord(
      textOffset: unit.rawStart + offsetInLine,
      lineIndex: heading.lineIndex,
      offsetInLine: offsetInLine,
      textLength: _index!.codeUnitLength,
      chapterKey: '${unit.rawStart}',
      chapterIndex: heading.chapterIndex,
      anchor: heading.anchor,
    );
  }

  /// The chapter region the raw offset falls in: `[start, end)` between two TOC
  /// boundaries, with the chapter that owns it, or the preface before the first
  /// boundary when no chapter starts at or before the offset.
  _Region _regionAt(int rawOffset) {
    final index = _index!;
    final chapters = index.chapters;
    var low = 0;
    var high = chapters.length - 1;
    var found = -1;
    while (low <= high) {
      final middle = (low + high) >> 1;
      if (chapters[middle].codeUnitOffset <= rawOffset) {
        found = middle;
        low = middle + 1;
      } else {
        high = middle - 1;
      }
    }
    final end = found + 1 < chapters.length
        ? chapters[found + 1].codeUnitOffset
        : index.codeUnitLength;
    if (found < 0) {
      return _Region(
        start: 0,
        end: end,
        chapterStart: null,
        chapterIndex: null,
        title: '',
      );
    }
    return _Region(
      start: chapters[found].codeUnitOffset,
      end: end,
      chapterStart: chapters[found].codeUnitOffset,
      chapterIndex: found,
      title: chapters[found].title,
    );
  }

  /// The start of the capped unit that holds [rawOffset], walking the region's
  /// boundaries from its start only as far as [rawOffset]. The boundaries are
  /// cached, so paging back and forth continues the walk instead of repeating
  /// it.
  Future<int> _unitStartFor(int rawOffset) async {
    while (true) {
      final index = _index;
      final region = _regionAt(rawOffset);
      final boundaries = await _boundariesFor(region, rawOffset);
      if (index != _index) continue;
      var start = region.start;
      for (final boundary in boundaries) {
        if (boundary > rawOffset) break;
        start = boundary;
      }
      return start;
    }
  }

  /// The region's boundaries from its start up to the first boundary past
  /// [upTo].
  ///
  /// The cached list is always a **prefix** of the region's true boundary
  /// sequence, so a later call with a larger [upTo] continues the walk from the
  /// last boundary instead of treating the prefix as the whole region. [upTo] is
  /// what keeps opening a deep position in a region that spans a whole file from
  /// enumerating every unit (D4: no whole-document scan).
  Future<List<int>> _boundariesFor(_Region region, int upTo) async {
    final index = _index;
    final boundaries = _unitBoundaries.putIfAbsent(
      region.start,
      () => <int>[region.start],
    );
    while (boundaries.last < upTo && boundaries.last < region.end) {
      final next = (await _unitRange(boundaries.last, region)).end;
      if (index != _index || next <= boundaries.last) break;
      boundaries.add(next);
    }
    return boundaries;
  }

  /// The line start a unit that begins at [start] ends before: the last line
  /// start at or before `start + unitCodeUnits`, or the region's end. A single
  /// line longer than the cap advances to the next line start so a unit always
  /// grows.
  Future<({int end, TextSeparatorSpan? separatorLine})> _nextBoundary(
    int start,
    _Region region,
  ) async {
    final want = start + unitCodeUnits;
    if (want >= region.end) return (end: region.end, separatorLine: null);
    final lines = _lines!;
    final line = await lines.lineAt(want);
    if (line.line.start > start) {
      return (end: line.line.start, separatorLine: null);
    }
    if (_indexLacksToc) {
      final probe = await lines.read(
        want,
        maxCodeUnits: math.min(2, region.end - want),
      );
      if (!probe.text.startsWith('\n') &&
          !probe.text.startsWith('\r\n') &&
          probe.text != '\r') {
        // The cached index has only anchors. Recover the TOC once, when a
        // single oversized line would otherwise have to be processed as body.
        await _recoverCachedToc();
        return (end: start, separatorLine: null);
      }
    }
    final processor = processing!;
    final scanner = _separatorScanner;
    if (scanner != null &&
        start > region.start &&
        region.title.trim().isNotEmpty &&
        processor.useReplaceRule &&
        !processor.useReSegment) {
      // An oversized separator line is its own unit. Per-line trim leaves
      // exactly its LF (if any); rules still run once on that entire unit.
      // Its nonblank chapter title cannot match the raw separator line.
      final separator = await _scanSeparator(
        scanner,
        start,
        region.end,
        stopAtLf: true,
      );
      if (separator != null) {
        return (end: start + separator.length, separatorLine: separator);
      }
    }
    final next = await lines.offsetOfLine(line.line.lineIndex + 1);
    final nextStart = next?.start ?? region.end;
    return (
      end: nextStart > start ? nextStart : region.end,
      separatorLine: null,
    );
  }

  /// Reuse the forward page boundaries when walking backward or re-rendering.
  List<int> _titlePageStarts(String title) {
    final starts = <int>[0];
    for (
      var end = _titlePageEnd(title, 0);
      end < title.length;
      end = _titlePageEnd(title, end)
    ) {
      starts.add(end);
    }
    return starts;
  }

  int _titlePageEnd(String title, int start) {
    final pageBudget = math.max(1, pageCodeUnits);
    final end = math.min(title.length, start + pageBudget);
    if (_splitsSurrogatePair(title, end)) {
      // Keep a valid pair on one page, even if the configured budget is 1.
      return end - start == 1 ? end + 1 : end - 1;
    }
    return end;
  }

  static bool _splitsSurrogatePair(String text, int cut) =>
      cut > 0 &&
      cut < text.length &&
      _isHighSurrogate(text.codeUnitAt(cut - 1)) &&
      (text.codeUnitAt(cut) & 0xfc00) == 0xdc00;

  int _bodyPageEnd(String text, int start) =>
      math.min(text.length, start + pageCodeUnits);

  /// The largest line start at or before [offset] in the processed text.
  int _processedLineStartAt(String text, int offset) {
    if (offset <= 0) return 0;
    final capped = math.min(offset, text.length);
    return text.lastIndexOf('\n', capped - 1) + 1;
  }

  /// The next line start after [start] in the processed text.
  int _nextProcessedLineStart(String text, int start) {
    final newline = text.indexOf('\n', start);
    return newline < 0 ? text.length : newline + 1;
  }

  int _processedLineIndex(String text, int offset) {
    var count = 0;
    for (var unit = 0; unit < offset && unit < text.length; unit++) {
      if (text.codeUnitAt(unit) == 0x0a) count += 1;
    }
    return count;
  }

  // --- Shared --------------------------------------------------------------

  /// The record a moved position produces: the line, the intra-line offset it
  /// keeps, the length of the file as it is now, and the chapter the offset
  /// falls in when the chapter list is at hand.
  ProgressRecord _recordAt(
    ReaderIndex index, {
    required ProgressRecord stored,
    required ReaderLine line,
    required int offsetInLine,
  }) {
    final textOffset = line.start + offsetInLine;
    final chapter = chapterAt(index.chapters, textOffset);
    return ProgressRecord(
      textOffset: textOffset,
      lineIndex: line.lineIndex,
      offsetInLine: offsetInLine,
      textLength: index.codeUnitLength,
      chapterKey: chapter?.key ?? stored.chapterKey,
      chapterIndex: chapter?.index ?? stored.chapterIndex,
      anchor: stored.anchor,
    );
  }

  /// Where a book that was never read starts: its first line.
  ProgressRecord _startPosition(ReaderIndex index) {
    final chapter = chapterAt(index.chapters, 0);
    return ProgressRecord(
      textOffset: 0,
      lineIndex: 0,
      offsetInLine: 0,
      textLength: index.codeUnitLength,
      chapterKey: chapter?.key,
      chapterIndex: chapter?.index,
    );
  }

  Future<RestoredPosition> _resolve(ReaderIndex index, ProgressRecord stored) =>
      PositionRestore(
        lines: _linesFor(index),
        stored: stored,
        relocateLines: relocateLines,
      ).resolve();

  // This only selects when to recover the cached TOC. Classification still
  // uses the native scanner's default TXT rules, including its lookbehind.
  static final _possibleHeading = RegExp(
    r'(?:^|\p{White_Space})(?:序章|楔子|正文(?!完|结)|终章|后记|尾声|番外|'
    r'第(?:(?!\n)\p{White_Space}){0,4}[\p{Nd}〇零一二两三四五六七八九十百千万壹贰叁肆伍陆柒捌玖拾佰仟]+'
    r'(?:(?!\n)\p{White_Space}){0,4}(?:章|节(?!课)|卷|集(?![合和])|部(?![分赛游])|篇(?!张)))',
    multiLine: true,
    unicode: true,
  );

  Future<bool> _mightBeShortHeading(int offset) async {
    final remaining = _index!.codeUnitLength - offset;
    if (remaining <= 0) return false;
    final window = await _lines!.read(
      offset,
      maxCodeUnits: math.min(unitCodeUnits, remaining),
    );
    final newline = window.text.indexOf('\n');
    final line = newline < 0 ? window.text : window.text.substring(0, newline);
    if (!_possibleHeading.hasMatch(line)) return false;
    if (newline >= 0 || remaining <= window.text.length) return true;
    final terminator = await _lines!.read(
      offset + window.text.length,
      maxCodeUnits: math.min(2, remaining - window.text.length),
    );
    return terminator.text.startsWith('\n') ||
        terminator.text.startsWith('\r\n');
  }

  Future<ReaderIndex> _recoverCachedToc() async {
    final index = await engine.index(book.path);
    if (_openingCachedPage && index.codeUnitLength != _index!.codeUnitLength) {
      // Abort materialisation before using a position restored against stale
      // length or anchors. Open can reuse this pass to run D4's tiers again.
      throw _CachedTocLengthChanged(index);
    }
    _useIndex(index);
    _indexLacksToc = false;
    return index;
  }

  ReaderLines _linesFor(ReaderIndex index) => ReaderLines(
    engine: engine,
    path: book.path,
    index: index,
    windowCodeUnits: pageCodeUnits,
    rejectEarlyEof: _openingCachedPage,
  );

  void _useIndex(ReaderIndex index) {
    _index = index;
    _lines = _linesFor(index);
    _unitBoundaries.clear();
  }

  static ReaderIndex _asIndex(LocalFileIndex facts) => ReaderIndex(
    encoding: facts.encoding,
    codeUnitLength: facts.textLength!,
    anchors: facts.anchors,
  );
}

class _CachedTocLengthChanged implements Exception {
  const _CachedTocLengthChanged(this.index);

  final ReaderIndex index;
}

/// One chapter region: the file range between two TOC boundaries.
class _Region {
  const _Region({
    required this.start,
    required this.end,
    required this.chapterStart,
    required this.chapterIndex,
    required this.title,
  });

  final int start;
  final int end;
  final int? chapterStart;
  final int? chapterIndex;
  final String title;

  ReaderChapter? headingAt(int rawStart, ReaderIndex index) =>
      rawStart == chapterStart ? index.chapters[chapterIndex!] : null;
}

class _UnitRange {
  const _UnitRange({
    required this.end,
    required this.bodyStart,
    this.oversizedHeadingLength,
    this.blankBody,
    this.trimmedSeparatorLine,
    this.discardedBlankBody = false,
  });

  final int end;
  final int bodyStart;
  final int? oversizedHeadingLength;
  final String? blankBody;
  final String? trimmedSeparatorLine;
  final bool discardedBlankBody;
}

/// One materialised unit: its raw range, body edits, and display text. A
/// title-only unit displays the heading, not the mapped body.
class _ReaderUnit {
  const _ReaderUnit({
    required this.rawStart,
    required this.rawEnd,
    required this.processedText,
    required this.bodyMap,
    this.heading,
    this.processedPrefixEnd,
    this.isInvisibleSeparator = false,
  });

  final bool isInvisibleSeparator;
  final int? processedPrefixEnd;
  final int rawStart;
  final int rawEnd;
  final String processedText;
  final ReaderOffsetMap bodyMap;
  final _ReaderHeading? heading;
}

class _ReaderHeading {
  const _ReaderHeading({
    required this.rawEnd,
    required this.anchor,
    required this.lineIndex,
    required this.chapterIndex,
    required this.rawLength,
    required this.pageStarts,
  });

  final int rawEnd;
  final String? anchor;
  final int lineIndex;
  final int chapterIndex;
  final int? rawLength;
  final List<int> pageStarts;
}
