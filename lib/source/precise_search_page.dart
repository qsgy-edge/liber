import 'dart:async';
import 'dart:convert';

import 'package:fjs/fjs.dart' show ConvertTarget;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../local/text_engine.dart';
import '../l10n/app_localizations.dart';
import '../l10n/store_message_text.dart';
import '../settings/reader_script.dart';
import '../source/content_processing.dart';
import '../store/database.dart' show ReplaceRule;
import '../store/shelf.dart';
import '../store/space_store.dart' show matchesBookIdentity;
import 'book_source_pipeline.dart';
import 'book_source_service.dart';
import 'chapter_position.dart';
import 'html_source_browser.dart';
import 'http_source_transport.dart';
import 'js_source_runtime.dart' show SourceHostMessage;
import 'precise_search.dart';
import 'source_notice.dart';
import 'source_tls_confirmation.dart';

/// The space-global setting the frozen `AppConfig.changeSourceLoadWordCount` is
/// kept in: `''` off, `'1'` on — the frozen preference's own two states
/// (`AppConfig.kt:373-377`), in the existing settings table (D2's key/value
/// row), so no schema change carries the switch.
const String _loadWordCountSettingKey = 'changeSourceLoadWordCount';
const String _loadWordCountSettingOn = '1';

/// The frozen `SourceConfig`'s book-score key (`SourceConfig.kt:19`,
/// `"${origin}_${name}_${author}"`) as one settings key: the source URL, book
/// name and author encoded as a JSON tuple, so separators inside any field
/// cannot make two books collide. The value is the book's *absolute* score, as
/// the frozen stores; the source's own key is its URL alone, the frozen
/// `putInt(origin, …)` (`:17`), and its value is the running sum of those books'
/// score changes rather than a score of its own.
const String _bookScorePrefix = 'bookScore:';

/// The frozen `chapterNumRegex` (`ChangeBookSourceViewModel.kt:83`,
/// `Kotlin Regex("^\\[(\\d+)]")`): the ordinal the word-count line starts with,
/// or -1 when the line carries none.
final RegExp _chapterNumberPattern = RegExp(r'^\[(\d+)]');

/// The product's one multi-source search entry: the frozen precise search over
/// the selected Book Sources, with the candidates a reader can pick from.
///
/// Two frozen flows come through here (`lib/source/precise_search.dart` carries
/// the mapping):
///
/// * opened with no book, it is the search entry: type a name and an author,
///   search the selected sources, and picking a candidate opens it
///   (`HtmlSourceBrowser`'s detail and table-of-contents stages), the way a
///   source trial's search result does;
/// * opened from a shelf book ([switchBook]), it is switch-source: the same
///   search runs on the book's own name and author, and picking a candidate
///   re-points that book at it — `ShelfService.switchSource` moves the reading
///   position onto the candidate's table of contents, the way the frozen
///   `ChangeBookSourceDialog` plus `Book.migrateTo` do.
///
/// Every source is searched, several at a time, and each source's answer
/// appears on the page as it arrives (#108): the walk is the frozen dialog's
/// `mapParallel(threadCount)` — nine sources in flight by default, its pool
/// being `min(threadCount, MAX_THREAD)` — and a source that does not answer
/// within the frozen's own 60 s is reported as one that failed. Each source's
/// own requests are serialized per source by the rate limiter the transport
/// already applies (#42).
///
/// Verified against that dialog for #103, frozen checkout `14dd24945`:
///
/// * **Which sources.** `ChangeBookSourceViewModel.startSearch` fills
///   `bookSourceParts` from `appDb.bookSourceDao.allEnabledPart`
///   (`select ... where enabled = 1 order by customOrder asc`), falling back to
///   it when the selected `AppConfig.searchGroup` is blank (its default). This
///   page reads the same store rows and `bookSourceJson` as
///   `ShelfService.sources()` — every source in the space,
///   `customOrder` then `bookSourceUrl` — and keeps only the enabled ones, all
///   of them selected, so the default set and its order are the frozen ones.
/// * **A disabled source is not searched (#114).** `allEnabledPart` is
///   `enabled = 1` and the dialog has no way to add a disabled source to the
///   run; this page lists no chip for a disabled source, so no selection can
///   reach it. The set is read from the store each time the page loads, so a
///   source whose stored `enabled` has become true is searched the next time.
///   Like `allEnabledPart`, the filter is the enabled flag alone — no
///   `bookSourceType` filter; that one is `allTextEnabledPart`'s, which the
///   automatic switch (`auto_change_source.dart`) follows.
/// * **Source groups (#113).** `ChangeBookSourceViewModel.startSearch`
///   (`:195-208`) uses `getEnabledPartByGroup` for a nonblank `searchGroup`,
///   and clears an empty eligible group before searching all enabled sources.
///   The space-global `searchGroup` setting serves both page modes here. The
///   menu follows `ChangeBookSourceDialog.initLiveData` (`:260-265`), whose
///   `flowEnabledGroups` includes only enabled sources' groups. Membership
///   uses the store's split/trimmed `groupNames`, not SQL LIKE: whitespace and
///   wildcard/case behavior can differ. String imports split on `[,;，；]`
///   (#118); array entries keep punctuation within each group name. After the
///   all-sources entry, ICU4X `zh-u-co-pinyin` matches the measured primary
///   `cnCompare` order from Legado `a7d37f17` (240 enabled labels and synthetic
///   labels). Collation-equal labels stay distinct, with UTF-16 order as the
///   deterministic second key.
///   A populated group whose searches all succeed but return no hits asks
///   before searching all groups; request failures are shown, not treated as
///   proof that the group has no results. Cancel keeps the selected group.
/// * **What admits a hit.** The dialog's filter is `fName == name &&
///   (!checkAuthor || fAuthor.contains(author))` with
///   `AppConfig.changeSourceCheckAuthor` defaulting to false;
///   [PreciseSearchHit.exact] is the same comparison and the `checkAuthor`
///   checkbox the same default.
/// * **The pick.** The dialog's `changeSource` reads the candidate's own
///   information when its `tocUrl` is empty and then its table of contents
///   before it calls `changeTo`; [pick] runs the same two stages as one
///   `pipeline.details` call and writes through `ShelfService.switchSource`.
/// * **The position.** `changeTo` (`ReadBookViewModel.kt:259-277`) copies the
///   old position through `Book.migrateTo` → `BookHelp.getDurChapter`
///   (`Book.kt:341-358`, `BookHelp.kt:495-542`); `ShelfService.switchSource`
///   applies the ported `mapChapterIndex`, pinned in `chapter_position_test.dart`.
/// * **The candidate row.** `ChangeBookSourceAdapter.convert` (`:56-131`) prints
///   the hit's source name, its author, its latest chapter through
///   `SearchBook.getDisplayLastChapterTitle` (`SearchBook.kt:89-96`, which
///   answers `无最新章节信息` for an empty field), ticks the current source's row
///   (`oldBookUrl == bookUrl`, `:63-67` — both sides the resolved target, which
///   is what the frozen resolves the rule's `bookUrl` into at
///   `BookList.kt:272`), and — with
///   `AppConfig.changeSourceLoadWordCount` — shows the computed
///   `chapterWordCountText` and `R.string.respondTime` lines (`:120-131`).
///   This row shows those fields too: the title stays the row's identity, the
///   line under it carries non-empty source/author fields and the exact-match
///   marker, the latest chapter is its own line, and the optional lines appear
///   only while the switch is on.
/// * **The word-count switch.** The dialog's `menu_load_word_count` toggles
///   `AppConfig.changeSourceLoadWordCount` (`ChangeBookSourceDialog.kt:171-176`)
///   and, turned on, loads the word count of every candidate that has none yet
///   (`ChangeBookSourceViewModel.onLoadWordCountChecked` → `startRefreshList`,
///   `:346-370`). This page carries the same switch as a space-global setting
///   (`changeSourceLoadWordCount`, off by default, the frozen
///   `AppConfig.changeSourceLoadWordCount`): off, no candidate costs a request
///   beyond its search; on, each candidate's own information, its table of
///   contents and the chosen chapter are fetched — the frozen
///   `loadBookInfo`/`loadBookToc`/`loadBookWordCount` chain (`:262-343`) — and
///   the chapter is the one the reading position maps onto
///   (the frozen `fromReadBookActivity` through `BookHelp.getDurChapter`,
///   [mapChapterIndex]) when the page was opened on a book, and the last one
///   otherwise.
///
/// Implementation notes and remaining differences:
///
/// * **Empty candidate fields.** Empty author and source-name fields stay blank,
///   matching the frozen row; the latest chapter uses the frozen
///   `无最新章节信息` placeholder.
/// * **Word count (operator decision #119 B).** The selected chapter body passes
///   through `ContentProcessing.content` with `includeTitle: false`. Rules are
///   selected for the candidate's own title and source URL. Conversion follows
///   `ReaderScriptSetting.resolve`: the existing book override in switch mode,
///   and the global choice in plain search. Re-segmentation remains off, the
///   product reader's current default. A processing notice produces the frozen
///   failure line; no `onRuleDisabled` callback is supplied, so displaying a
///   count never persists a rule change.
/// * **The scores and the order.** The frozen comparator
///   (`ChangeBookSourceViewModel.kt:84-95`) reads `getBookScore`, then
///   `SourceConfig.getSourceScore(it.origin)`, then — while
///   `AppConfig.changeSourceLoadWordCount` is on — `chapterWordCount > 1000`,
///   the parsed `^\[(\d+)]` chapter number and the descending word count, and
///   finally `it.originOrder` ascending. This page orders the same way, over the
///   space's two score settings — the book's own absolute score under
///   `bookScore:<JSON tuple [origin, name, author]>` and the source's running sum
///   under its URL (`SourceConfig.kt:9-29`). Both default to 0 in a fresh space;
///   the comparator also uses the word-count fields #115 fetches. The frozen
///   row's good/bad pair
///   (`ChangeBookSourceAdapter.kt:85-118` and its listeners, `:135-176`, whose
///   values are the frozen 1/0/-1) is the score control in switch mode: the
///   accent colour is the chosen direction, the faded one is not, and tapping
///   the direction already chosen clears the score to 0. A tap writes the book's
///   own row and moves the source's by the difference between the new score and
///   the old one, exactly `SourceConfig.setBookScore` (`:9-21`), and re-orders
///   the list in place — no new search, no field already fetched dropped. The
///   frozen's `originOrder` is this page's `customOrder`-then-URL source order
///   (`SpaceStore.allSources`).
/// * **The tick's two address texts.** A book imported from Legado may retain
///   the verbatim `bookUrl`, option tail included (`legado_full_backup.dart:466`);
///   a book picked in this product stores the resolved URL. The marker accepts
///   either `HtmlBook.address` or the resolved `HtmlBook.url`, without relying on
///   URI normalization to recreate the imported text.
/// * **A candidate whose details or table of contents do not answer.** The
///   frozen chain throws out of its source's `forEach` (`:251-260`), so with the
///   switch on that candidate never reaches the list at all; this page keeps it
///   — admission stays #113/#114's — with no optional line until the word count
///   can be computed.
/// * **What the switch leaves behind for the pick.** The frozen's `loadBookToc`
///   keeps the candidate's book and chapter list in `bookMap`/`tocMap`
///   (`:301-309`) and `changeSource` reads them back
///   (`ChangeBookSourceDialog.kt:301-306`), so a pick after a word-count load
///   fetches nothing; this page's pick always runs the details and
///   table-of-contents stages, so it reads them again.
/// * **Where the score control shows.** Every frozen row carries the good/bad
///   pair because every row is the change-source dialog's; this page shows it in
///   switch mode only, because its plain entry is the product's own search where
///   nothing is being switched. The comparator itself runs in both modes, so a
///   plain search is ordered by whatever scores the space already holds.
/// * **The score column's rendering.** The frozen hides the icon of the
///   direction that does not hold (`ivBad.gone()` / `ivGood.gone()`) and stacks
///   the pair in a fixed-height row; this row keeps both in place and lets the
///   tint say it, and puts them side by side because a `ListTile`'s leading is
///   capped at 48 logical pixels on this product's platform — a stacked pair
///   would either overflow or need touch targets below the framework's own
///   minimum. The tap values are the frozen's.
/// * **The score mirror.** The page holds the two score maps for its own
///   lifetime and writes through them, so a re-order needs no store read where
///   the frozen reads its two preferences synchronously — a score another page
///   writes meanwhile is picked up on the next page load, not mid-list.
/// * **A failed pick.** The frozen logs `换源获取目录出错` and keeps the dialog;
///   this page shows `switchSourceFailed`.
///
/// The one divergence the operator met is the flow's *shape*, not a field: the
/// frozen has no user-invoked first-that-answers walk — its only such walk is
/// `ReadBookViewModel.autoChangeSource`, internal and keyed to
/// `ReadBook.bookSource == null` (`:139-142`) — and this product's only such
/// walk is the #69 automatic entry on a `sourceMissing` shelf row. The operator
/// was asked whether to expose that walk as a manual 换源 action and declined
/// (不做, 2026-09-25); this page's entry stays the candidate list, and no later
/// session re-opens it without a new decision.
class PreciseSearchPage extends StatefulWidget {
  const PreciseSearchPage({
    super.key,
    required this.service,
    this.switchBook,
    this.recentSourceIds,
    this.initialName,
    this.initialAuthor,
    this.transport,
    this.openPipeline,
    this.openDeferredPipeline,
    this.convert,
  });

  /// The space's shelf: the sources that can be searched, the host surface the
  /// analyses run over, and the book row a switch writes.
  final ShelfService service;

  /// The shelf book this page re-points when a candidate is picked. Null for
  /// the plain search entry.
  final ShelfEntry? switchBook;

  /// Session-owned, most recent manual picks first. Resolve each ID against
  /// the current eligible sources; never keep a source or its lease here.
  final List<String>? recentSourceIds;

  /// The name and author to search with; the switch flow takes them from the
  /// book it was opened on.
  final String? initialName;
  final String? initialAuthor;

  /// The transport a pipeline this page builds sends through; null takes a real
  /// HTTP transport, and a test hands a scripted one, the way the browser and
  /// the shelf already take one.
  final BookSourceTransport? transport;

  /// How this page builds the pipeline for one source's search.
  ///
  /// Null builds it the way every other page does — `openBookSourcePipeline`
  /// over the source's rules, the space's host state and [transport] — and a
  /// test substitutes a scripted pipeline, because a widget test cannot load the
  /// native rule adapter (the binding never settles flutter_rust_bridge's
  /// pending work).
  final BookSourcePipeline Function(Map<String, dynamic> source)? openPipeline;

  /// How this page builds the *deferred* candidate pipeline a switch analysis
  /// (details/TOC, word-count preview) runs on (#132). Null falls back to
  /// [openPipeline], and the real path passes `deferEntityVariables: true` to
  /// `openBookSourcePipeline`, so a preview of a stored row and a pick that is
  /// cancelled or fails cannot mutate the row before the switch publishes.
  final BookSourcePipeline Function(Map<String, dynamic> source)?
  openDeferredPipeline;

  /// Conversion boundary shared with [ContentProcessing]; null uses the native
  /// reader engine.
  final String Function(String text, ConvertTarget target)? convert;

  @override
  State<PreciseSearchPage> createState() => _PreciseSearchPageState();
}

class _PreciseSearchPageState extends State<PreciseSearchPage> {
  final _name = TextEditingController();
  final _author = TextEditingController();
  final _sourceFilter = TextEditingController();
  final _searchFocus = FocusNode();
  bool _choosingSource = false;
  late bool _showOptions = _author.text.isNotEmpty;
  late final _recent = widget.recentSourceIds ?? <String>[];
  Map<String, ImportedBookSource> _sourceById = const {};
  String? _submittedName;

  /// The pipelines this page's running search owns; disposing the page cancels
  /// them, the way the browser cancels the analysis it owns. A finished run's
  /// pipelines have already been cancelled by the runner and are dropped from
  /// here when the run ends.
  final _pipelines = <BookSourcePipeline>[];

  List<ImportedBookSource> sources = const <ImportedBookSource>[];
  final Set<String> selected = <String>{};
  bool loadingSources = true;
  bool running = false;
  bool picking = false;
  bool checkAuthor = false;

  /// The frozen `AppConfig.changeSourceLoadWordCount`, as this space's
  /// `changeSourceLoadWordCount` setting: off by default, and the frozen
  /// default too (`AppConfig.kt:373-377`).
  bool loadWordCount = false;

  String searchGroup = '';
  List<String> sourceGroups = const [];

  // A group change cancels the old walk and waits for its in-flight work to
  // settle before starting another. Rapid changes coalesce to the latest
  // generation; they cannot multiply the walk's concurrency bound.
  int _generation = 0;
  Future<void> _sourceLoad = Future<void>.value();
  Future<void> _searchTask = Future<void>.value();

  /// What the page last did, or null before it has read the sources: the
  /// initial line is the build's, because it is copy (`lib/l10n/`).
  String? status;
  String? error;

  /// The running search's outcomes, one slot per searched source, filled as the
  /// walk streams them in. The slots keep the page in **source order** however
  /// the answers arrive, which is the order the candidate list has always had.
  List<PreciseSearchOutcome?> placed = const <PreciseSearchOutcome?>[];

  /// Where each mid-flight answer's source sits in [placed]: the walk streams a
  /// source's ref, and a run of thousands of answers must not search a list of
  /// thousands of sources for each one.
  Map<String, int> slotOf = const <String, int>{};

  /// Every candidate the run has admitted so far, in **source order** — the
  /// canonical order every other order is derived from, and the one
  /// [_ordered]'s stable last key speaks in. `_place` never reorders it, so a
  /// candidate keeps its canonical position however often the list is re-sorted.
  List<PreciseSearchHit> hits = const <PreciseSearchHit>[];

  /// The admitted candidates in the order the rows are drawn in: the frozen
  /// comparator's ([_ordered]).
  List<PreciseSearchHit> listed = const <PreciseSearchHit>[];

  /// The space's per-book scores: the frozen `SourceConfig.getBookScore`
  /// (`SourceConfig.kt:23-25`), keyed the frozen way —
  /// [_bookScoreKey] over `(origin, name, author)` — whose absent row is 0. Read
  /// once per candidate when it is admitted ([_loadScores]) and written through
  /// when a control is tapped ([setBookScore]), so sorting never goes to the
  /// store.
  final Map<String, int> bookScores = <String, int>{};

  /// The space's per-source scores: the frozen `SourceConfig.getSourceScore`
  /// (`:27-29`), keyed by the source's own URL and holding the running sum of
  /// its books' score changes.
  final Map<String, int> sourceScores = <String, int>{};

  /// Every source that has failed to answer, in source order.
  List<PreciseSearchOutcome> failures = const <PreciseSearchOutcome>[];

  /// How many of the run's sources have answered, for the progress line.
  int answered = 0;

  @override
  void initState() {
    super.initState();
    _name.text = widget.switchBook?.title ?? widget.initialName ?? '';
    _author.text = widget.switchBook?.book.author ?? widget.initialAuthor ?? '';
    unawaited(_loadSources());
  }

  @override
  void dispose() {
    _generation++;
    for (final pipeline in _pipelines) {
      pipeline.cancel();
    }
    _name.dispose();
    _author.dispose();
    _searchFocus.dispose();
    _sourceFilter.dispose();
    super.dispose();
  }

  /// Re-reads eligibility on every load. Serializing the store work also keeps
  /// a superseded preference write from overwriting the latest group choice.
  Future<void> _loadSources({String? group}) {
    if (!mounted || picking) return Future<void>.value();
    final generation = ++_generation;
    for (final pipeline in _pipelines) {
      pipeline.cancel();
    }
    final previousSearch = _searchTask;
    setState(() {
      loadingSources = true;
      running = false;
      error = null;
      hits = const [];
      listed = const [];
      failures = const [];
    });
    return _sourceLoad = _sourceLoad.then((_) async {
      await previousSearch;
      if (!_isCurrent(generation)) return;
      await _readSources(generation, group);
    });
  }

  bool _isCurrent(int generation) => mounted && generation == _generation;

  Future<void> _readSources(int generation, String? group) async {
    try {
      final store = widget.service.store;
      final stored = await store.sourceSnapshots();
      if (!_isCurrent(generation)) return;
      // Keep #114's raw-vs-typed authority exactly as ShelfService.sources
      // does, and use the store's already normalized group membership.
      final loaded = [
        for (final snapshot in stored)
          ImportedBookSource(
            id: snapshot.row.bookSourceUrl,
            data: bookSourceJson(snapshot.row),
            linuxWebViewLease: snapshot.webViewLease,
          ),
      ];
      final enabled = [
        for (final source in loaded)
          if (source.data['enabled'] != false) source,
      ];
      final groupsBySource = {
        for (final snapshot in stored)
          snapshot.row.bookSourceUrl:
              (jsonDecode(snapshot.row.groupNames) as List).cast<String>(),
      };
      final groups = await TextEngine.sortChineseLabels(
        enabled.expand((source) => groupsBySource[source.id]!).toSet().toList(),
      );
      if (!_isCurrent(generation)) return;
      final requested = group ?? await store.setting('searchGroup') ?? '';
      // Read on every load, like the search group: the setting is the space's,
      // not this page instance's.
      final wordCount =
          await store.setting(_loadWordCountSettingKey) ==
          _loadWordCountSettingOn;
      var chosenGroup = requested.trim().isEmpty ? '' : requested;
      var eligible = [
        for (final source in enabled)
          if (chosenGroup.isEmpty ||
              groupsBySource[source.id]!.contains(chosenGroup))
            source,
      ];
      // Frozen startSearch: an absent/disabled-only group resets to all. The
      // control shows the reset before the replacement search begins.
      if (eligible.isEmpty && chosenGroup.isNotEmpty) {
        chosenGroup = '';
        eligible = enabled;
      }
      if (!_isCurrent(generation)) return;
      if (group != null || requested != chosenGroup) {
        await store.putSetting('searchGroup', chosenGroup);
      }
      if (!mounted || !_isCurrent(generation)) return;
      final l10n = AppLocalizations.of(context);
      setState(() {
        searchGroup = chosenGroup;
        sourceGroups = groups;
        sources = eligible;
        loadWordCount = wordCount;
        selected.clear();
        if (widget.switchBook != null) {
          selected.addAll(eligible.map((source) => source.id));
        } else {
          _sourceById = {for (final source in eligible) source.id: source};
        }
        loadingSources = false;
        status = loaded.isEmpty
            ? l10n.noSourcesInSpace
            : enabled.isEmpty
            ? l10n.noEnabledSourcesInSpace
            : widget.switchBook == null
            ? ''
            : l10n.chooseSourcesToSearch;
      });
      // Scope changes may re-run a submitted title, never a draft.
      final title = _name.text.trim();
      if (title.isNotEmpty &&
          eligible.isNotEmpty &&
          (widget.switchBook != null ||
              title == _submittedName ||
              (group == null && title == widget.initialName?.trim()))) {
        unawaited(search());
      }
    } on Object catch (failure) {
      if (_isCurrent(generation)) {
        setState(() {
          loadingSources = false;
          error = AppLocalizations.of(context).loadSourcesFailed('$failure');
        });
      }
    }
  }

  /// A pipeline for one analysis of [source], built the way the source's rules
  /// need — a JSON source gets the JSON adapter — and tracked so this page can
  /// cancel what it owns.
  ///
  /// A page that is gone does not start one: the analysis could no longer be
  /// cancelled, its notices would have nowhere to go, and its confirmation
  /// could not be shown. [search]'s `isCancelled` stops a run at its next
  /// source, and this refuses the call even if some path reaches it.
  BookSourcePipeline _openPipeline(
    ImportedBookSource snapshot, {
    bool deferEntityVariables = false,
  }) {
    if (!mounted) {
      throw StateError('页面已销毁，不能再开始书源分析');
    }
    final injected = deferEntityVariables
        ? (widget.openDeferredPipeline ?? widget.openPipeline)
        : widget.openPipeline;
    final pipeline =
        injected?.call(snapshot.data) ??
        openBookSourcePipeline(
          snapshot.data,
          widget.transport ?? HttpSourceTransport(store: widget.service.store),
          hostState: widget.service.hostState,
          androidId: widget.service.androidId,
          linuxWebViewLease: snapshot.linuxWebViewLease,
          deferEntityVariables: deferEntityVariables,
          onHostMessage: _showHostNotice,
        );
    _pipelines.add(pipeline);
    return pipeline;
  }

  /// Shows a source's rate-limited `toast`/`longToast` notice on this page; a
  /// disposed page drops it silently.
  void _showHostNotice(SourceHostMessage message) {
    if (!mounted) return;
    showSourceNotice(context, message);
  }

  Future<void> search() async {
    if (!mounted || running || loadingSources || picking || _choosingSource) {
      return;
    }
    final generation = _generation;
    final task = _runSearch(generation);
    _searchTask = task.then((_) {});
    final completed = await task;
    if (!completed ||
        !_isCurrent(generation) ||
        hits.isNotEmpty ||
        failures.isNotEmpty ||
        searchGroup.isEmpty) {
      return;
    }
    if (!mounted) {
      return;
    }
    final group = searchGroup;
    final l10n = AppLocalizations.of(context);
    final allGroups = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.sourceGroupNoResultsTitle),
        content: Text(l10n.sourceGroupNoResults(group)),
        actions: [
          TextButton(
            key: const ValueKey('precise-group-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            key: const ValueKey('precise-group-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.confirm),
          ),
        ],
      ),
    );
    if (allGroups == true && _isCurrent(generation)) {
      await _loadSources(group: '');
    }
  }

  Future<bool> _runSearch(int generation) async {
    final l10n = AppLocalizations.of(context);
    final name = _name.text.trim();
    final author = _author.text.trim();
    if (name.isEmpty) {
      setState(() => status = l10n.enterBookName);
      return false;
    }
    // In Find books an empty tag list means the entire active group.
    // The switch dialog instead carries an explicit set of checked sources.
    final wholeGroup = widget.switchBook == null && selected.isEmpty;
    final chosen = [
      for (final source in sources)
        if (wholeGroup || selected.contains(source.id)) source,
    ];
    if (chosen.isEmpty) {
      setState(() => status = l10n.chooseSourcesToSearchStatus);
      return false;
    }
    setState(() {
      _submittedName = name;
      running = true;
      error = null;
      placed = List<PreciseSearchOutcome?>.filled(chosen.length, null);
      slotOf = {
        for (var index = 0; index < chosen.length; index++)
          chosen[index].id: index,
      };
      hits = const <PreciseSearchHit>[];
      listed = const <PreciseSearchHit>[];
      failures = const <PreciseSearchOutcome>[];
      answered = 0;
      status = l10n.searchingSources(chosen.length);
    });
    // A switch re-search is a candidate analysis: its search response can be a
    // detail page whose rules write book variables, and no candidate has been
    // accepted yet, so it runs through the deferred factory like the details
    // preview (#132). A plain search keeps the ordinary factory.
    final BookSourcePipeline Function(ImportedBookSource) openSearch =
        widget.switchBook == null
        ? _openPipeline
        : (source) => _openPipeline(source, deferEntityVariables: true);
    final search = PreciseSearch(
      name: name,
      author: author,
      openPipeline: openSearch,
      checkAuthor: checkAuthor,
      // ADR 0011 §5: one certificate confirmation per source, around that
      // source's own search.
      confirm: <T>(source, run) => withTlsExceptionConfirmation<T>(
        context: context,
        hostState: widget.service.hostState,
        sourceRef: '${source['bookSourceUrl'] ?? ''}',
        sourceName: '${source['bookSourceName'] ?? ''}',
        run: run,
      ),
    );
    try {
      // The page's lifetime is the run's lifetime: a disposed page stops the
      // walk — no source behind the ones already in flight is started, and those
      // sources' pipelines are cancelled — instead of walking the rest of the
      // list under a State that no longer exists.
      final answers = search.searchAll(
        chosen,
        isCancelled: () => !_isCurrent(generation),
      );
      await for (final outcome in answers) {
        if (!_isCurrent(generation)) break;
        // The scores the order is made of are read before the answer is placed,
        // so a row never appears in one order and jumps to another.
        await _loadScores(outcome.hits);
        if (!_isCurrent(generation)) break;
        setState(() {
          _place(outcome);
          // The frozen dialog's own progress line: what this run has found so
          // far, how many of the sources have answered, and the one that just
          // did.
          status = l10n.searchProgress(
            hits.length,
            answered,
            chosen.length,
            outcome.sourceName,
          );
        });
      }
      if (!_isCurrent(generation)) return false;
      // The frozen chain loads each candidate's word count before it is
      // admitted; this page admits as the answers arrive (#108) and loads what
      // the optional lines need once the walk is done.
      if (loadWordCount) await _loadWordCounts(generation);
      if (!_isCurrent(generation)) return false;
      setState(() {
        running = false;
        status = _summary(l10n, name, author);
      });
      return true;
    } on Object catch (failure) {
      if (_isCurrent(generation)) {
        setState(() {
          running = false;
          error = AppLocalizations.of(context).searchFailed('$failure');
        });
      }
      return false;
    } finally {
      // The run's own pipelines cancel themselves when their source finishes
      // (`PreciseSearch._readSource`), and the walk cancels the ones left in
      // flight when it stops; a cancelled pipeline is inert, so cancelling
      // again is safe and keeps the list from dropping anything that could
      // still be open.
      for (final pipeline in _pipelines) {
        pipeline.cancel();
      }
      _pipelines.clear();
    }
  }

  /// The frozen `menu_load_word_count` (`ChangeBookSourceDialog.kt:171-176`):
  /// the switch is written to the space's `changeSourceLoadWordCount` setting,
  /// and turning it on loads the word count of the candidates that have none
  /// yet, exactly the set `ChangeBookSourceViewModel.startRefreshList(true)`
  /// visits (`:355-363`). Turning it off only hides the lines: the frozen loads
  /// nothing and drops nothing.
  Future<void> setLoadWordCount(bool value) async {
    setState(() {
      loadWordCount = value;
      // The comparator's word-count keys are read only while the mode is on, so
      // turning it off is the frozen base order again — the frozen picks
      // `defaultComparator` in exactly that case (`:135-138`) — with no request
      // and no field dropped.
      listed = _ordered(hits);
    });
    await widget.service.store.putSetting(
      _loadWordCountSettingKey,
      value ? _loadWordCountSettingOn : '',
    );
    // A run already in flight reaches the fill at the end of its own walk; an
    // idle page starts it here, which is the frozen `startRefreshList(true)`.
    if (value && !running && hits.isNotEmpty) {
      unawaited(_loadWordCounts(_generation));
    }
  }

  /// Loads the word count of every candidate that has none yet, in list order
  /// and one candidate at a time.
  ///
  /// The frozen `startRefreshList(true)` refreshes exactly the candidates whose
  /// `chapterWordCountText` is still null (`:355-363`); a candidate whose count
  /// is already there is not asked for again. The fill stops when the page's
  /// run is superseded or the switch is turned off, and `running` holds the
  /// page's own busy state around it, the way the frozen's refresh holds its
  /// list.
  Future<void> _loadWordCounts(int generation) async {
    final pending = [
      for (final hit in hits)
        if (hit.chapterWordCountText == null) hit,
    ];
    if (pending.isEmpty) return;
    if (mounted) setState(() => running = true);
    try {
      final replaceRules = await widget.service.store.replaceRules();
      final script = await ReaderScriptSetting.resolve(
        widget.service.store,
        bookId: widget.switchBook?.book.id ?? '',
      );
      for (final hit in pending) {
        if (!_isCurrent(generation) || !loadWordCount) return;
        await _loadWordCount(
          hit,
          generation,
          replaceRules: replaceRules,
          script: script,
        );
        if (mounted) setState(() {});
      }
    } on Object catch (failure) {
      if (_isCurrent(generation)) {
        setState(
          () => error = AppLocalizations.of(context).searchFailed('$failure'),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          // The word-count fields are order keys now, so the list settles into
          // the frozen word-count order once the counts are in.
          listed = _ordered(hits);
          running = false;
        });
      }
    }
  }

  /// One candidate's word-count stage: the frozen
  /// `loadBookInfo` → `loadBookToc` → `loadBookWordCount` chain
  /// (`ChangeBookSourceViewModel.kt:262-343`), which is what the switch buys.
  ///
  /// The chapter is the one the reading position maps onto when the page was
  /// opened on a book — the frozen `fromReadBookActivity` through
  /// `BookHelp.getDurChapter` ([mapChapterIndex]) — and the last one otherwise
  /// (the frozen `chapters.lastIndex`). The frozen measures the content stage's
  /// own failure into `获取字数失败` and `-1` rather than failing the search, and
  /// this does the same; its `startTime` starts after the table of contents, so
  /// [PreciseSearchHit.respondTime] covers fetching and processing the chosen
  /// chapter. A details or TOC stage that does not answer leaves all three fields
  /// and the candidate keeps its place in the list.
  Future<void> _loadWordCount(
    PreciseSearchHit hit,
    int generation, {
    required List<ReplaceRule> replaceRules,
    required ConvertTarget? script,
  }) async {
    final l10n = AppLocalizations.of(context);
    final book = widget.switchBook;
    final pipeline = _openPipeline(
      hit.sourceSnapshot,
      deferEntityVariables: true,
    );
    Future<T> run<T>(Future<T> Function() analysis) =>
        withTlsExceptionConfirmation<T>(
          context: context,
          hostState: widget.service.hostState,
          sourceRef: hit.sourceRef,
          sourceName: hit.sourceName,
          run: analysis,
        );
    // The same candidate carrier the switch would publish: a same-source
    // candidate starts from the stored row's variables overlaid by the search
    // map, a cross-source one from the search map alone (#132).
    final candidate = book == null
        ? hit.book
        : widget.service.associationCandidate(book, hit.source, hit.book);
    try {
      final (_, chapters) = await run(() => pipeline.details(candidate));
      if (!_isCurrent(generation) || chapters.isEmpty) return;
      final index = book == null
          ? chapters.length - 1
          : mapChapterIndex(
              oldIndex: book.chapterIndex,
              oldTitle: book.chapterName,
              newTitles: [for (final chapter in chapters) chapter.name],
              oldChapterCount: book.chapters.length,
            );
      final chapter = chapters[index];
      final nextChapterUrl = index + 1 < chapters.length
          ? '${chapters[index + 1].url}'
          : null;
      final title = chapter.name.trim();
      final started = DateTime.now();
      try {
        final body = await run(
          () => pipeline.chapter(
            chapter,
            book: candidate,
            nextChapterUrl: nextChapterUrl,
          ),
        );
        String? processingFailure;
        final processed = await ContentProcessing(
          rules: ReplaceRuleSet.forBook(
            replaceRules,
            bookName: hit.book.title,
            bookOrigin: hit.sourceRef,
          ),
          bookName: hit.book.title,
          script: script,
          convert: widget.convert ?? TextEngine.convertTo,
          useReplaceRule: true,
          useReSegment: false,
          onNotice: (message) {
            processingFailure ??= message.text(l10n);
          },
          // Word-count display must report a timed-out rule, not disable it.
        ).content(body.text, chapterTitle: chapter.name, includeTitle: false);
        if (!_isCurrent(generation) || !loadWordCount) return;
        if (processingFailure case final failure?) {
          hit.chapterWordCount = -1;
          hit.chapterWordCountText = '[${index + 1}] $title\n获取字数失败：$failure';
        } else {
          hit.chapterWordCount = processed.text.length;
          hit.chapterWordCountText =
              '[${index + 1}] $title\n字数：${processed.text.length}';
        }
      } on Object catch (failure) {
        hit.chapterWordCount = -1;
        hit.chapterWordCountText = '[${index + 1}] $title\n获取字数失败：$failure';
      }
      hit.respondTime = DateTime.now().difference(started).inMilliseconds;
    } on Object {
      // The frozen chain throws out of its source's own loop here, so nothing
      // of this candidate's word count is recorded: `chapterWordCountText`
      // stays null and the row shows neither optional line.
    } finally {
      pipeline.cancel();
      _pipelines.remove(pipeline);
    }
  }

  /// Puts one streamed answer in its own source's slot and refreshes the two
  /// ordered lists the page's slivers read.
  ///
  /// The walk streams in completion order; the slots are what keep [hits] in
  /// source order. The lists are rebuilt only when an answer adds a row, so the
  /// thousands of sources that find nothing do not each rescan the run.
  void _place(PreciseSearchOutcome outcome) {
    final slot = slotOf[outcome.sourceRef];
    if (slot != null) placed[slot] = outcome;
    answered++;
    if (outcome.hits.isNotEmpty) {
      hits = [for (final slot in placed) ...?slot?.hits];
      listed = _ordered(hits);
    }
    if (outcome.failure != null) {
      failures = [
        for (final slot in placed)
          if (slot?.failure != null) slot!,
      ];
    }
  }

  /// What the search found, in the frozen flow's words: the exact match is the
  /// hit `preciseSearchAwait` filters for, and a search that admitted nothing
  /// anywhere is the frozen `没有搜索到<$name>$author`.
  String _summary(AppLocalizations l10n, String name, String author) {
    final admitted = hits;
    if (admitted.isEmpty) {
      return failures.isEmpty
          ? l10n.noResults(name, author)
          : l10n.noResultsWithFailures(name, author, failures.length);
    }
    final exact = admitted.where((hit) => hit.exact).length;
    return l10n.candidatesFound(admitted.length, exact);
  }

  // --- The frozen scores and list order ------------------------------------

  /// Reads the scores of the candidates just admitted: one settings read per key
  /// not already held, so a book's score is read once per page rather than once
  /// per comparison. The frozen reads its two `SourceConfig` preferences
  /// synchronously on every comparison; this is the async store's answer, with
  /// the page as the mirror that keeps sorting synchronous.
  Future<void> _loadScores(Iterable<PreciseSearchHit> admitted) async {
    final store = widget.service.store;
    for (final hit in admitted) {
      final sourceKey = _sourceScoreKey(hit);
      if (!sourceScores.containsKey(sourceKey)) {
        sourceScores[sourceKey] = _storedScore(await store.setting(sourceKey));
      }
      final bookKey = _bookScoreKey(hit);
      if (!bookScores.containsKey(bookKey)) {
        bookScores[bookKey] = _storedScore(await store.setting(bookKey));
      }
    }
  }

  /// The frozen `SharedPreferences.getInt(key, 0)` stand-in: a row that is
  /// absent, empty or not a number is 0 (the operator's backup carries no
  /// `SourceConfig` rows at all).
  int _storedScore(String? stored) => int.tryParse(stored ?? '') ?? 0;

  /// The frozen `SourceConfig.getBookScore`'s key (`SourceConfig.kt:11-19`):
  /// the source's URL, the book's *own* name and its author, packed as one
  /// JSON tuple under [_bookScorePrefix]. It is the
  /// candidate's identity as the search page produced it, which is the frozen
  /// `SearchBook`'s own `origin`/`name`/`author`.
  String _bookScoreKey(PreciseSearchHit hit) =>
      '$_bookScorePrefix${jsonEncode([hit.sourceRef, hit.book.title, hit.book.author])}';

  /// The frozen `SourceConfig.getSourceScore`'s key (`SourceConfig.kt:17`,
  /// `putInt(origin, …)`): the source's own URL, a key no other setting of this
  /// space uses.
  String _sourceScoreKey(PreciseSearchHit hit) => hit.sourceRef;

  /// The frozen `SourceConfig.getBookScore` for this candidate's book row.
  int _bookScore(PreciseSearchHit hit) => bookScores[_bookScoreKey(hit)] ?? 0;

  /// The frozen `SourceConfig.getSourceScore` for this candidate's source row.
  int _sourceScore(PreciseSearchHit hit) =>
      sourceScores[_sourceScoreKey(hit)] ?? 0;

  /// The frozen good/bad tap (`ChangeBookSourceAdapter.registerListener`,
  /// `:135-176`, whose values are 1/0/-1) through
  /// `ChangeBookSourceViewModel.setBookScore` → `SourceConfig.setBookScore`
  /// (`SourceConfig.kt:9-21`): the book's own row takes the *absolute* [score]
  /// and the source's row moves by the difference between the new score and the
  /// old one — `putInt(origin, getSourceScore(origin) + (score - preScore))`, so
  /// the source's value is the running sum of its books' changes, and clearing
  /// one book takes back only that book's own change. The list then re-orders —
  /// the frozen `searchCallback?.upAdapter()` — without a new search and without
  /// dropping a field already fetched.
  ///
  /// The in-memory maps are updated first and are what a second tap reads, so
  /// two quick taps accumulate exactly as the frozen's synchronous preference
  /// reads do; the store rows follow.
  Future<void> setBookScore(PreciseSearchHit hit, int score) async {
    final bookKey = _bookScoreKey(hit);
    final sourceKey = _sourceScoreKey(hit);
    final previous = _bookScore(hit);
    final moved = _sourceScore(hit) + score - previous;
    setState(() {
      bookScores[bookKey] = score;
      sourceScores[sourceKey] = moved;
      listed = _ordered(hits);
    });
    final store = widget.service.store;
    await store.putSetting(bookKey, '$score');
    await store.putSetting(sourceKey, '$moved');
  }

  /// The admitted candidates in the frozen comparator's order
  /// (`ChangeBookSourceViewModel.kt:84-95`).
  ///
  /// The canonical order is carried in as the last key because `sortedWith` is
  /// a stable sort and `List.sort` is not: it is what the frozen's stability
  /// would have decided for two candidates of one source, and for two sources
  /// that share a `customOrder`, where the frozen keeps the order the store
  /// handed it.
  List<PreciseSearchHit> _ordered(List<PreciseSearchHit> admitted) {
    final indexed = [
      for (var index = 0; index < admitted.length; index++)
        (index, admitted[index]),
    ];
    indexed.sort((a, b) {
      final byKeys = _compareCandidates(a.$2, b.$2);
      return byKeys != 0 ? byKeys : a.$1 - b.$1;
    });
    return [for (final entry in indexed) entry.$2];
  }

  /// One pair of candidates in the frozen's own order: descending book score,
  /// descending source score, then — in word-count mode — `chapterWordCount >
  /// 1000`, the parsed chapter number and the word count descending, and finally
  /// the source's order ascending (`originOrder`).
  int _compareCandidates(PreciseSearchHit a, PreciseSearchHit b) {
    final byBookScore = _bookScore(b) - _bookScore(a);
    if (byBookScore != 0) return byBookScore;
    final bySourceScore = _sourceScore(b) - _sourceScore(a);
    if (bySourceScore != 0) return bySourceScore;
    if (loadWordCount) {
      final byLongChapter = _overThousand(b) - _overThousand(a);
      if (byLongChapter != 0) return byLongChapter;
      final byChapterNumber = _chapterNumber(b) - _chapterNumber(a);
      if (byChapterNumber != 0) return byChapterNumber;
      final byWordCount = b.chapterWordCount - a.chapterWordCount;
      if (byWordCount != 0) return byWordCount;
    }
    return _sourceRank(a) - _sourceRank(b);
  }

  /// The frozen `it.chapterWordCount > 1000`, as a comparator key.
  int _overThousand(PreciseSearchHit hit) =>
      hit.chapterWordCount > 1000 ? 1 : 0;

  /// The frozen `getChapterNum` (`ChangeBookSourceViewModel.kt:566-569`): the
  /// ordinal in `[3] 第三章`'s leading brackets, or -1 when there is none —
  /// which is the value a candidate whose word count never ran has.
  int _chapterNumber(PreciseSearchHit hit) {
    final text = hit.chapterWordCountText;
    if (text == null) return -1;
    return int.tryParse(
          _chapterNumberPattern.firstMatch(text)?.group(1) ?? '',
        ) ??
        -1;
  }

  /// The frozen `it.originOrder`: the source's own position in the run, which is
  /// this page's `customOrder`-then-URL order (`SpaceStore.allSources`).
  int _sourceRank(PreciseSearchHit hit) => slotOf[hit.sourceRef] ?? 0;

  /// Picks a candidate: switches the book onto it in the switch flow, and opens
  /// it in the plain search flow.
  Future<void> pick(PreciseSearchHit hit) async {
    final l10n = AppLocalizations.of(context);
    final book = widget.switchBook;
    if (book == null) {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => HtmlSourceBrowser(
            source: hit.source,
            linuxWebViewLease: hit.sourceSnapshot.linuxWebViewLease,
            keyword: '',
            directBook: hit.book,
            service: widget.service,
            transport: widget.transport,
          ),
        ),
      );
      // The candidates do not change by opening one, so the list stays as it
      // is; adding the book wrote to the shelf, which the shelf page re-reads
      // when this page is popped.
      return;
    }
    setState(() {
      running = true;
      picking = true;
      error = null;
      status = l10n.readingSourceToc(hit.sourceName);
    });
    final pipeline = _openPipeline(
      hit.sourceSnapshot,
      deferEntityVariables: true,
    );
    try {
      final candidate = widget.service.associationCandidate(
        book,
        hit.source,
        hit.book,
      );
      final (details, chapters) = await withTlsExceptionConfirmation(
        context: context,
        hostState: widget.service.hostState,
        sourceRef: hit.sourceRef,
        sourceName: hit.sourceName,
        run: () => pipeline.details(candidate),
      );
      // Cancellation immediately before publication: a page popped while its
      // candidate analysis was in flight cannot commit a late result (#132).
      // The liveness signal rides the write as well, so a pop between this
      // check and the queued transaction still refuses the publication.
      if (!mounted) return;
      final switched = await widget.service.switchSource(
        book.id,
        hit.source,
        details,
        chapters,
        isCancelled: () => !mounted,
      );
      if (!mounted) return;
      Navigator.of(context).pop(true);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            l10n.switchedSource(
              hit.sourceName,
              switched.title,
              switched.chapterName ?? l10n.notReadYet,
              switched.textOffset,
            ),
          ),
        ),
      );
    } on Object catch (failure) {
      if (mounted) {
        setState(() {
          running = false;
          error = AppLocalizations.of(context).switchSourceFailed('$failure');
        });
      }
    } finally {
      pipeline.cancel();
      _pipelines.remove(pipeline);
      if (mounted) setState(() => picking = false);
    }
  }

  // Swapping controllers keeps source text out of both the book query and
  // searches restarted by a group change.
  void _openScope([String query = '']) {
    _sourceFilter.value = TextEditingValue(
      text: query,
      selection: TextSelection.collapsed(offset: query.length),
    );
    setState(() => _choosingSource = true);
    _searchFocus.requestFocus();
  }

  void _closeScope() {
    setState(() => _choosingSource = false);
    _searchFocus.requestFocus();
  }

  void _inputChanged(String value) {
    if (_choosingSource) {
      setState(() {});
      return;
    }
    if (!_name.value.composing.isCollapsed) return;
    final caret = _name.selection.extentOffset;
    if (caret <= 0) return;
    final at = value.lastIndexOf('@', caret - 1);
    if (at < 0) return;
    // Only the shortcut through the caret is a filter. Keep the rest of
    // the title if the user invoked it from the middle of the text.
    _name.value = TextEditingValue(
      text: value.replaceRange(at, caret, ''),
      selection: TextSelection.collapsed(offset: at),
    );
    _openScope(value.substring(at + 1, caret));
  }

  void _toggleSource(String id) {
    setState(() {
      if (!selected.remove(id)) {
        selected.add(id);
        _recent
          ..remove(id)
          ..insert(0, id);
        if (_recent.length > 6) _recent.removeLast();
      }
      // Do not leave candidates for a different scope under the new tags.
      hits = const [];
      listed = const [];
      failures = const [];
      error = null;
      status = '';
    });
    _closeScope();
  }

  String _sourceName(ImportedBookSource source) {
    final name = '${source.data['bookSourceName'] ?? ''}';
    return name.trim().isEmpty ? source.id : name;
  }

  List<ImportedBookSource> _matches() {
    final query = _sourceFilter.text.trim().toLowerCase();
    if (query.isEmpty) return sources;
    return [
      for (final source in sources)
        if (_sourceName(source).toLowerCase().contains(query) ||
            source.id.toLowerCase().contains(query))
          source,
    ];
  }

  Widget _searchField(AppLocalizations l10n) {
    return TextField(
      key: const ValueKey('precise-name'),
      controller: _choosingSource ? _sourceFilter : _name,
      focusNode: _searchFocus,
      textInputAction: _choosingSource
          ? TextInputAction.done
          : TextInputAction.search,
      onChanged: _inputChanged,
      onSubmitted: (_) {
        if (!_choosingSource) {
          unawaited(search());
        } else if (_sourceFilter.text.trim().isEmpty) {
          _closeScope();
        } else if (!running && !loadingSources && !picking) {
          final matches = _matches();
          if (matches.isNotEmpty) _toggleSource(matches.first.id);
        }
      },
      decoration: InputDecoration(
        filled: true,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(24),
          borderSide: BorderSide.none,
        ),
        contentPadding: const EdgeInsets.symmetric(horizontal: 16),
        prefixText: _choosingSource ? '@ ' : null,
        hintText: _choosingSource ? l10n.findBookSources : l10n.searchTitleHint,
        suffixIcon: _choosingSource
            ? IconButton(
                tooltip: l10n.cancel,
                onPressed: _closeScope,
                icon: const Icon(Icons.close),
              )
            : IconButton(
                key: const ValueKey('precise-search'),
                tooltip: l10n.search,
                onPressed: loadingSources || running || picking ? null : search,
                icon: const Icon(Icons.search),
              ),
      ),
    );
  }

  Widget _scopeTags(AppLocalizations l10n) {
    final busy = running || loadingSources || picking;
    return Wrap(
      spacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (searchGroup.isNotEmpty)
          InputChip(
            avatar: const Icon(Icons.folder_outlined),
            label: Text(searchGroup, overflow: TextOverflow.ellipsis),
            onPressed: picking ? null : _openScope,
            onDeleted: picking ? null : () => _loadSources(group: ''),
          ),
        for (final id in selected)
          if (_sourceById[id] case final source?)
            InputChip(
              key: ValueKey('selected-source-${source.id}'),
              tooltip: source.id,
              label: Text(_sourceName(source), overflow: TextOverflow.ellipsis),
              onDeleted: busy ? null : () => _toggleSource(source.id),
            ),
        if (selected.isEmpty && searchGroup.isEmpty)
          ActionChip(
            key: const ValueKey('precise-source-group'),
            avatar: const Icon(Icons.expand_more),
            label: Text(l10n.allSources),
            onPressed: picking ? null : _openScope,
          )
        else
          IconButton.outlined(
            key: const ValueKey('precise-source-group'),
            tooltip: l10n.addSearchSource,
            icon: const Icon(Icons.add),
            onPressed: picking ? null : _openScope,
          ),
      ],
    );
  }

  List<Widget> _sourcePicker(AppLocalizations l10n) {
    final matches = _matches();
    final filtering = _sourceFilter.text.trim().isNotEmpty;
    final busy = loadingSources || running || picking;
    final heading = Theme.of(context).textTheme.titleSmall;
    final recent = [
      if (!filtering)
        for (final id in _recent)
          if (!selected.contains(id)) ?_sourceById[id],
    ];
    return [
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
        sliver: SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (recent.isNotEmpty) ...[
                Text(l10n.recentSearchSources, style: heading),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final source in recent)
                      ActionChip(
                        key: ValueKey('recent-source-${source.id}'),
                        tooltip: source.id,
                        label: Text(
                          _sourceName(source),
                          overflow: TextOverflow.ellipsis,
                        ),
                        onPressed: busy ? null : () => _toggleSource(source.id),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
              ],
              if (!filtering &&
                  (sourceGroups.isNotEmpty || selected.isNotEmpty)) ...[
                Text(l10n.sourceGroup, style: heading),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final group in ['', ...sourceGroups])
                      ChoiceChip(
                        key: ValueKey('precise-group-$group'),
                        selected: searchGroup == group && selected.isEmpty,
                        label: Text(
                          group.isEmpty ? l10n.allSources : group,
                          overflow: TextOverflow.ellipsis,
                        ),
                        onSelected: (_) {
                          _closeScope();
                          unawaited(_loadSources(group: group));
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 12),
              ],
              if (loadingSources)
                const LinearProgressIndicator()
              else if (matches.isEmpty)
                Text(
                  sources.isEmpty
                      ? error ?? status ?? l10n.noSourcesInSpace
                      : l10n.noMatchingBookSources,
                )
              else
                Text(
                  filtering
                      ? l10n.matchingSearchSources
                      : searchGroup.isEmpty
                      ? l10n.allSources
                      : searchGroup,
                  style: heading,
                ),
            ],
          ),
        ),
      ),
      if (!loadingSources)
        SliverList.builder(
          itemCount: matches.length,
          itemBuilder: (_, index) {
            final source = matches[index];
            final active = selected.contains(source.id);
            return ListTile(
              key: ValueKey('precise-source-${source.id}'),
              title: Text(
                _sourceName(source),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                source.id,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              selected: active,
              trailing: Icon(active ? Icons.check : Icons.add),
              enabled: !busy,
              onTap: () => _toggleSource(source.id),
            );
          },
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context);
    final status = this.status ?? l10n.readingSources;
    final book = widget.switchBook;
    final page = Scaffold(
      appBar: AppBar(
        toolbarHeight: book == null ? 72 : null,
        titleSpacing: book == null ? 4 : null,
        title: book == null
            ? _searchField(l10n)
            : Text(l10n.switchSourceTitle(book.title)),
        actions: [
          if (book == null)
            IconButton(
              tooltip: l10n.searchOptions,
              icon: const Icon(Icons.tune),
              isSelected: _showOptions,
              onPressed: _choosingSource
                  ? null
                  : () => setState(() => _showOptions = !_showOptions),
            )
          else
            PopupMenuButton<String>(
              key: const ValueKey('precise-source-group'),
              tooltip: l10n.sourceGroup,
              enabled: !picking,
              initialValue: searchGroup,
              onSelected: (group) => unawaited(_loadSources(group: group)),
              itemBuilder: (_) => [
                for (final group in ['', ...sourceGroups])
                  CheckedPopupMenuItem<String>(
                    key: ValueKey('precise-group-$group'),
                    value: group,
                    checked: group == searchGroup,
                    child: Text(group.isEmpty ? l10n.allSources : group),
                  ),
              ],
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: MediaQuery.sizeOf(context).width * 0.4,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          searchGroup.isEmpty ? l10n.allSources : searchGroup,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const Icon(Icons.arrow_drop_down),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
      body: CustomScrollView(
        key: ValueKey(_choosingSource),
        slivers: _choosingSource
            ? _sourcePicker(l10n)
            : [
                if (book == null)
                  SliverPadding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    sliver: SliverToBoxAdapter(child: _scopeTags(l10n)),
                  )
                else
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(24, 24, 24, 0),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            l10n.currentSourceLine(
                              book.source?.name ?? book.sourceRef,
                              book.textOffset,
                            ),
                            key: const ValueKey('switch-source-current'),
                          ),
                          if (loadingSources)
                            const Padding(
                              padding: EdgeInsets.symmetric(vertical: 12),
                              child: LinearProgressIndicator(),
                            )
                          else ...[
                            Text(
                              l10n.searchedSources,
                              style: theme.textTheme.titleMedium,
                            ),
                            const SizedBox(height: 8),
                          ],
                        ],
                      ),
                    ),
                  ),
                if (book != null && !loadingSources)
                  SliverPadding(
                    padding: const EdgeInsets.symmetric(horizontal: 24),
                    sliver: SliverGrid.builder(
                      gridDelegate:
                          const SliverGridDelegateWithMaxCrossAxisExtent(
                            maxCrossAxisExtent: 240,
                            mainAxisExtent: 48,
                            crossAxisSpacing: 8,
                            mainAxisSpacing: 8,
                          ),
                      itemCount: sources.length,
                      itemBuilder: (_, index) {
                        final source = sources[index];
                        return Align(
                          alignment: Alignment.centerLeft,
                          child: FilterChip(
                            key: ValueKey('precise-source-${source.id}'),
                            label: Text(
                              '${source.data['bookSourceName'] ?? source.id}',
                            ),
                            selected: selected.contains(source.id),
                            onSelected: running || loadingSources
                                ? null
                                : (value) => setState(() {
                                    if (value) {
                                      selected.add(source.id);
                                    } else {
                                      selected.remove(source.id);
                                    }
                                  }),
                          ),
                        );
                      },
                    ),
                  ),
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(24, 4, 24, 24),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (book != null)
                          TextField(
                            controller: _name,
                            key: const ValueKey('precise-name'),
                            decoration: InputDecoration(
                              labelText: l10n.bookName,
                            ),
                            onSubmitted: (_) => search(),
                          ),
                        if (book != null || _showOptions) ...[
                          TextField(
                            controller: _author,
                            key: const ValueKey('precise-author'),
                            decoration: InputDecoration(
                              labelText: l10n.authorName,
                            ),
                            onSubmitted: (_) => search(),
                          ),
                          const SizedBox(height: 8),
                          Row(
                            children: [
                              Checkbox(
                                value: checkAuthor,
                                key: const ValueKey('precise-check-author'),
                                onChanged: running || loadingSources
                                    ? null
                                    : (value) => setState(
                                        () => checkAuthor = value ?? false,
                                      ),
                              ),
                              Expanded(child: Text(l10n.mustMatchAuthor)),
                            ],
                          ),
                          Row(
                            children: [
                              Checkbox(
                                value: loadWordCount,
                                key: const ValueKey('precise-load-word-count'),
                                onChanged: loadingSources || picking
                                    ? null
                                    : (value) => unawaited(
                                        setLoadWordCount(value ?? false),
                                      ),
                              ),
                              Expanded(child: Text(l10n.loadWordCount)),
                            ],
                          ),
                          const SizedBox(height: 8),
                        ],
                        if (book != null)
                          Row(
                            children: [
                              FilledButton.icon(
                                key: const ValueKey('precise-search'),
                                onPressed: running || loadingSources
                                    ? null
                                    : search,
                                icon: const Icon(Icons.search),
                                label: Text(l10n.search),
                              ),
                              const SizedBox(width: 12),
                              if (running)
                                const SizedBox(
                                  width: 20,
                                  height: 20,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                ),
                            ],
                          ),
                        if (book == null && (running || loadingSources))
                          const LinearProgressIndicator(),
                        const SizedBox(height: 12),
                        Text(status, key: const ValueKey('precise-status')),
                        if (error != null)
                          Text(error!, key: const ValueKey('precise-error')),
                        const SizedBox(height: 8),
                      ],
                    ),
                  ),
                ),
                // A walk over thousands of sources admits its candidates as they
                // arrive; each row below is built when the viewport reaches it and no
                // sooner (#86's lesson: 8 716 rows are not built one per frame), and
                // an answer that adds a row rebuilds the rows on screen only.
                SliverPadding(
                  padding: const EdgeInsets.symmetric(horizontal: 24),
                  sliver: SliverList.builder(
                    itemCount: failures.length,
                    itemBuilder: (_, index) => Text(
                      l10n.sourceErrorLine(
                        failures[index].sourceName,
                        '${failures[index].failure}',
                      ),
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                ),
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
                  sliver: SliverList.builder(
                    itemCount: listed.length,
                    itemBuilder: (_, index) =>
                        _candidate(listed[index], l10n, running),
                  ),
                ),
              ],
      ),
    );
    if (book != null) return page;
    return PopScope(
      canPop: !_choosingSource,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _choosingSource) _closeScope();
      },
      child: CallbackShortcuts(
        bindings: {
          if (_choosingSource)
            const SingleActivator(LogicalKeyboardKey.escape): _closeScope,
        },
        child: page,
      ),
    );
  }

  /// One candidate of the candidate list, in the frozen row's fields
  /// (`ChangeBookSourceAdapter.convert`, `:56-131`).
  ///
  /// The product's own identity and affordances stay: the title is the row's
  /// identity, the exact-match marker stays in the line under it, and the row
  /// is still picked by tapping it. What the frozen row shows and this one did
  /// not is the hit's own latest chapter — its placeholder included — the tick
  /// on the book's own current source, the good/bad score pair in switch mode,
  /// and, with the word-count switch on, the computed word-count and
  /// respond-time lines.
  Widget _candidate(PreciseSearchHit hit, AppLocalizations l10n, bool running) {
    final book = widget.switchBook;
    // Use the store's identity rule for raw, encoded and legacy bare-target
    // rows, just as the switch's clash lookup does.
    final current =
        book != null &&
        matchesBookIdentity(book.book.sourceBookUrl, hit.book.identityAddress);
    final wordCountText = hit.chapterWordCountText;
    return Card(
      child: ListTile(
        key: ValueKey('precise-hit-${hit.sourceRef}-${hit.book.url}'),
        leading: book == null
            ? Icon(hit.exact ? Icons.check_circle : Icons.circle_outlined)
            : _scoreControls(hit, l10n),
        title: Text(hit.book.title),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              [
                if (hit.book.author.isNotEmpty) hit.book.author,
                if (hit.sourceName.isNotEmpty) hit.sourceName,
                if (hit.exact) l10n.exactMatch,
              ].join(' · '),
            ),
            // `SearchBook.getDisplayLastChapterTitle`.
            Text(
              hit.book.lastChapter.isEmpty
                  ? l10n.noLatestChapter
                  : hit.book.lastChapter,
            ),
            // The frozen `AppConfig.changeSourceLoadWordCount &&
            // !chapterWordCountText.isNullOrBlank()` and its `respondTime >= 0`
            // (`:120-131`).
            if (loadWordCount && (wordCountText ?? '').isNotEmpty)
              Text(wordCountText!),
            if (loadWordCount && hit.respondTime >= 0)
              Text(l10n.respondTime(hit.respondTime)),
          ],
        ),
        trailing: current
            ? Icon(
                Icons.check,
                key: ValueKey(
                  'precise-current-source-${hit.sourceRef}-${hit.book.url}',
                ),
              )
            : const Icon(Icons.arrow_forward),
        onTap: running ? null : () => pick(hit),
      ),
    );
  }

  /// The frozen row's score column (`ChangeBookSourceAdapter.convert`, `:85-118`
  /// and its listeners, `:135-176`): the good/bad pair, each an accent colour
  /// while its own direction holds and the faded colour otherwise, and each tap
  /// the frozen tap's value — tapping the direction already chosen clears the
  /// score to 0 again, which is how the frozen's three states are reached.
  ///
  /// The pair sits **side by side**, and neither control sizes itself. A
  /// `ListTile` caps its leading at `(isDense ? 48 : 56) + density`
  /// (`ListTile.maxIconHeightConstraint`), which on this product's platform is
  /// 48 — 56 plus the desktop theme's compact density — so a stacked pair cannot
  /// hold two accessible targets, and overriding the size with `constraints` or
  /// `MaterialTapTargetSize.shrinkWrap` would put the touch target below the
  /// framework's own minimum (48 with the density adjustment: 40 here).
  ///
  /// The frozen hides the icon of the direction that does not hold; this row
  /// keeps both in place and lets the tint say it.
  Widget _scoreControls(PreciseSearchHit hit, AppLocalizations l10n) {
    final score = _bookScore(hit);
    final ref = '${hit.sourceRef}-${hit.book.url}';
    return Row(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        IconButton(
          key: ValueKey('precise-score-good-$ref'),
          tooltip: l10n.likeSource,
          onPressed: () => unawaited(setBookScore(hit, score > 0 ? 0 : 1)),
          iconSize: 18,
          padding: EdgeInsets.zero,
          icon: Icon(
            Icons.thumb_up,
            color: score > 0 ? Colors.redAccent : Colors.red.shade100,
          ),
        ),
        IconButton(
          key: ValueKey('precise-score-bad-$ref'),
          tooltip: l10n.notLikeSource,
          onPressed: () => unawaited(setBookScore(hit, score < 0 ? 0 : -1)),
          iconSize: 18,
          padding: EdgeInsets.zero,
          icon: Icon(
            Icons.thumb_down,
            color: score < 0 ? Colors.blueAccent : Colors.blue.shade100,
          ),
        ),
      ],
    );
  }
}
