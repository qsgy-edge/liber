import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:fjs/fjs.dart' show ConvertTarget;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:liber/domain/contracts.dart';
import 'package:liber/source/book_source_management_page.dart';
import 'package:liber/source/book_source_pipeline.dart';
import 'package:liber/source/book_source_service.dart';
import 'package:liber/settings/reader_script.dart';
import 'package:liber/source/html_source_pipeline.dart';
import 'package:liber/source/js_source_runtime.dart' show variableMapOf;
import 'package:liber/source/native_library.dart';
import 'package:liber/source/precise_search.dart';
import 'package:liber/source/precise_search_page.dart';
import 'package:liber/store/database.dart';
import 'package:liber/store/shelf.dart';
import 'package:liber/store/space_store.dart';

import 'l10n_support.dart';
import 'native_library.dart';
import 'space_test_support.dart';

/// The text a variable write stores, the frozen `GSON.toJson(variableMap)`
/// shape (#132).
String variableText(Map<String, String?> map) =>
    JsonEncoder.withIndent('  ').convert({
      for (final entry in map.entries)
        if (entry.value != null) entry.key: entry.value,
    });

/// One source's scripted answers: what its search returns, what its details
/// stage answers with, whether its content stage answers, and how often each
/// was asked.
class FakeSource {
  FakeSource(
    this.source, {
    List<HtmlBook>? hits,
    this.failure,
    List<String>? titles,
    this.contentFailure,
    this.delay,
    this.chapterBody,
  }) : hits = hits ?? <HtmlBook>[],
       titles = titles ?? <String>[];

  final Map<String, dynamic> source;
  final List<HtmlBook> hits;
  Object? failure;
  final List<String> titles;
  Object? contentFailure;

  /// The raw chapter body this source answers with, or null for
  /// `'<章名>的正文'`. The displayed count is measured after content processing.
  String? chapterBody;

  /// The book variable text this source's details stage returns, or null to
  /// keep the carrier it was handed (#132).
  String? detailsVariable;

  /// The chapter variable text every chapter the details stage returns carries
  /// (#132).
  String? chapterVariable;

  /// How long this source's search takes, for the walk's own rows.
  final Duration? delay;

  /// Whether this source's pipeline was already cancelled when its search
  /// returned from its own delay — the walk's cancellation, seen from inside a
  /// search that was in flight.
  bool? cancelledDuringSearch;
  int searchCalls = 0;
  int detailsCalls = 0;
  int contentCalls = 0;
  final keywords = <String>[];

  /// Holds this source's search response so a page can be disposed while its
  /// analysis is in flight.
  Completer<void>? gate;

  /// Holds this source's details response, so a switch analysis can be held
  /// while its owner is disposed (#132).
  Completer<void>? detailsGate;
}

class _UnusedTransport implements BookSourceTransport {
  const _UnusedTransport();
  @override
  Future<String> request({
    required BookSourceStage stage,
    required String path,
  }) => throw StateError('该测试不经过传输层');
}

class ScriptedPipeline extends HtmlSourcePipeline {
  ScriptedPipeline(this.fake, {this.onSearch})
    : super(fake.source, const _UnusedTransport());
  final FakeSource fake;

  /// Runs after this source's search answers, so a row can stand in for a rule
  /// write the ordinary search fallback would make (the #132 repair).
  final Future<void> Function()? onSearch;

  @override
  Future<List<HtmlBook>> search(String keyword, {int page = 1}) async {
    fake.searchCalls++;
    fake.keywords.add(keyword);
    if (fake.gate != null) await fake.gate!.future;
    if (fake.failure != null) throw fake.failure!;
    await onSearch?.call();
    return fake.hits;
  }

  @override
  Future<(HtmlBook, List<SourceChapter>)> details(HtmlBook hit) async {
    fake.detailsCalls++;
    final detailsGate = fake.detailsGate;
    if (detailsGate != null) await detailsGate.future;
    final sourceUrl = '${fake.source['bookSourceUrl']}';
    return (
      fake.detailsVariable == null
          ? hit
          : hit.withVariable(fake.detailsVariable),
      [
        for (var i = 0; i < fake.titles.length; i++)
          SourceChapter(
            fake.titles[i],
            Uri.parse('$sourceUrl/chapter/$i'),
            variable: fake.chapterVariable,
          ),
      ],
    );
  }

  @override
  Future<HtmlChapterBody> chapter(
    SourceChapter chapter, {
    HtmlBook? book,
    String? nextChapterUrl,
  }) async {
    fake.contentCalls++;
    if (fake.contentFailure != null) throw fake.contentFailure!;
    return HtmlChapterBody(fake.chapterBody ?? '${chapter.name}的正文', 1);
  }
}

/// How many of a run's sources are being searched at the same time, and what
/// has happened to them — the #108 rows' own instrument. The pipeline below
/// feeds it, so a row can assert the bound the walk kept and when answers
/// arrived rather than only what the page ended up showing.
class WalkWatch {
  /// Sources whose search has begun.
  int started = 0;

  /// Sources whose search is running right now.
  int inFlight = 0;

  /// The most that were ever running at once — the walk's real bound.
  int maxInFlight = 0;

  /// Sources whose search has returned.
  int completed = 0;

  void begin() {
    started++;
    inFlight++;
    if (inFlight > maxInFlight) maxInFlight = inFlight;
  }

  void end() {
    inFlight--;
    completed++;
  }
}

/// A scripted source whose search answers after [fake]'s own [FakeSource.delay]
/// and which reports to [watch] — the timing, cancellation and timeout rows of
/// #108 drive this one.
class TimedPipeline extends ScriptedPipeline {
  TimedPipeline(super.fake, this.watch);

  final WalkWatch watch;

  @override
  Future<List<HtmlBook>> search(String keyword, {int page = 1}) async {
    watch.begin();
    try {
      final delay = fake.delay;
      if (delay != null) await Future<void>.delayed(delay);
      fake.cancelledDuringSearch = cancelled;
      return await super.search(keyword, page: page);
    } finally {
      watch.end();
    }
  }
}

/// The multi-source search entry (#40): the frozen precise search across the
/// selected sources, its candidates, its early stop and its no-match answer,
/// driven through scripted pipelines.
///
/// The real adapters cannot run in a widget test (the binding never settles
/// flutter_rust_bridge's pending work), so what these drive is the entry's own
/// decisions: which sources are searched, in what order, which hits are
/// admitted, where the early stop cuts, and what the switch writes. The search
/// stage's own rule semantics have their coverage in the pipeline tests.
void main() {
  late SpaceStore store;
  late ShelfService shelf;

  const name = '凡人修仙传';
  const author = '忘语';

  HtmlBook candidate(
    String sourceUrl,
    String id,
    String title,
    String by, {
    String? rawAddress,
  }) => HtmlBook(
    url: Uri.parse('$sourceUrl/book/$id'),
    rawAddress: rawAddress,
    title: title,
    author: by,
  );

  late FakeSource sourceA;
  late FakeSource sourceB;
  late FakeSource sourceC;

  Map<String, FakeSource> byRef = {};

  BookSourcePipeline open(Map<String, dynamic> source) =>
      ScriptedPipeline(byRef['${source['bookSourceUrl']}']!);

  /// One scripted source as the walk takes it.
  ImportedBookSource imported(FakeSource fake) => ImportedBookSource(
    id: '${fake.source['bookSourceUrl']}',
    data: fake.source,
  );

  /// [count] more scripted sources past 甲/乙/丙, in the store and in [byRef]:
  /// the #108 rows need more sources than the walk's own bound, so that there
  /// is a queue behind the sources already in flight.

  /// The application's own theme (`LiberApp.build`, `lib/main.dart:102-105`) at
  /// the density the desktop platforms give it.
  ///
  /// `ThemeData`'s density default is the platform's, and every desktop platform
  /// is `VisualDensity.compact` — which is what makes a `ListTile` cap its
  /// leading at `(isDense ? 48 : 56) + density` = 48 logical pixels
  /// (`ListTile.maxIconHeightConstraint`) instead of the widget test binding's
  /// own Android 56. The suite pins it so a row that overflows the real window
  /// fails here: #116's stacked score column fitted Android's 56/56 and overflowed
  /// the Windows app's 50/48 by 2.3 px. The seed colour is the product's own and
  /// decides nothing about the layout.
  final ThemeData testProductTheme = ThemeData(
    colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xff315c72)),
    useMaterial3: true,
    visualDensity: VisualDensity.compact,
  );

  setUpAll(() => NativeLibrary.initialize(libraryPath: nativeLibraryPath()));
  tearDownAll(NativeLibrary.dispose);

  setUp(() async {
    // A widget test cannot await a background-isolate database
    // (`SpaceDatabase.file`), so this drives an in-memory store in the test's
    // own isolate, the way `html_source_browser_test.dart` does.
    store = SpaceStore(SpaceDatabase(NativeDatabase.memory()));
    shelf = ShelfService(store);
    await ReaderScriptSetting.putGlobal(store, ReaderScriptChoice.none);
    sourceA = FakeSource({
      'bookSourceUrl': 'https://a.test',
      'bookSourceName': '甲源',
    });
    sourceB = FakeSource({
      'bookSourceUrl': 'https://b.test',
      'bookSourceName': '乙源',
    });
    sourceC = FakeSource({
      'bookSourceUrl': 'https://c.test',
      'bookSourceName': '丙源',
    });
    byRef = {
      'https://a.test': sourceA,
      'https://b.test': sourceB,
      'https://c.test': sourceC,
    };
    for (final fake in byRef.values) {
      await store.putSourceJson(fake.source);
    }
  });

  Future<List<FakeSource>> moreSources(int count) async {
    final more = <FakeSource>[];
    for (var i = 0; i < count; i++) {
      final fake = FakeSource({
        'bookSourceUrl': 'https://s$i.test',
        'bookSourceName': '源$i',
      });
      byRef['https://s$i.test'] = fake;
      await store.putSourceJson(fake.source);
      more.add(fake);
    }
    return more;
  }

  tearDown(() => store.close());
  final verticalList = find
      .byWidgetPredicate(
        (widget) =>
            widget is Scrollable && widget.axisDirection == AxisDirection.down,
      )
      .first;

  Future<void> openPicker(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('precise-source-group')));
    await tester.pumpAndSettle();
  }

  Iterable<String> pickerGroups(WidgetTester tester) => tester
      .widgetList<ChoiceChip>(find.byType(ChoiceChip))
      .map(
        (chip) => (chip.key as ValueKey<String>).value.substring(
          'precise-group-'.length,
        ),
      );

  Future<void> pumpEntry(
    WidgetTester tester, {
    String Function(String text, ConvertTarget target)? convert,
  }) async {
    await tester.pumpWidget(
      localizedApp(
        theme: testProductTheme,
        home: PreciseSearchPage(
          service: shelf,
          initialName: name,
          initialAuthor: author,
          openPipeline: open,
          convert: convert,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('搜索按书源顺序进行，每源只收录到第一处精确命中', (tester) async {
    sourceA.hits.addAll([
      candidate('https://a.test', '1', name, '别人的作者'),
      candidate('https://a.test', '2', name, author),
      candidate('https://a.test', '3', name, '第三本'),
    ]);
    sourceB.hits.add(candidate('https://b.test', '1', name, '别人的作者'));

    await pumpEntry(tester);

    expect(sourceA.keywords, [name], reason: '冻结用书名搜索');
    expect(sourceB.searchCalls, 1);
    expect(sourceC.searchCalls, 1);
    // 甲源 list order: the inexact hit before the exact one is a candidate, and
    // the early stop drops the one after it.
    expect(find.text('第三本'), findsNothing);
    expect(
      find.byKey(
        const ValueKey('precise-hit-https://a.test-https://a.test/book/1'),
      ),
      findsOneWidget,
    );
    expect(find.textContaining('· 精确匹配'), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('precise-status'))).data,
      '候选 3 本，其中精确匹配 1 本',
    );
    // Both inexact candidates must be present by the time we reach 乙源.
    await tester.scrollUntilVisible(
      find.byKey(
        const ValueKey('precise-hit-https://b.test-https://b.test/book/1'),
      ),
      200,
      scrollable: verticalList,
    );
    expect(find.textContaining('别人的作者'), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('书源搜索出错只记录该书源，其他书源的结果照常列出', (tester) async {
    sourceA.failure = StateError('页面读取失败');
    sourceB.hits.add(candidate('https://b.test', '1', name, author));

    await pumpEntry(tester);

    expect(find.textContaining('甲源 出错：'), findsOneWidget);
    expect(find.textContaining('页面读取失败'), findsOneWidget);
    expect(find.textContaining('· 精确匹配'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('没有命中时给出冻结的没有搜索到', (tester) async {
    sourceA.hits.add(candidate('https://a.test', '1', '另一本书', author));
    sourceB.hits.add(candidate('https://b.test', '2', name, '别人的作者'));

    await pumpEntry(tester);

    // 乙源's hit carries the right name but another author: with the frozen
    // default `changeSourceCheckAuthor` off it is still a candidate.
    expect(find.textContaining('候选 1 本，其中精确匹配 0 本'), findsOneWidget);

    // The author check on turns it away, and then nothing matched at all.
    await tester.tap(find.byKey(const ValueKey('precise-check-author')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('precise-search')));
    await tester.pumpAndSettle();

    expect(
      tester.widget<Text>(find.byKey(const ValueKey('precise-status'))).data,
      '没有搜索到<$name>$author',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('同一输入框按名称和网址选源，保留书名；移除最后一个标签恢复全部', (tester) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      localizedApp(
        home: PreciseSearchPage(service: shelf, openPipeline: open),
      ),
    );
    await tester.pumpAndSettle();
    final field = find.byKey(const ValueKey('precise-name'));
    final submit = find.byKey(const ValueKey('precise-search'));
    await tester.enterText(field, '$name@甲');
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);
    expect(find.text('乙源'), findsNothing);
    await tester.tap(find.text('甲源'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, name);
    await openPicker(tester);
    await tester.enterText(field, 'B.TEST');
    await tester.pumpAndSettle();
    expect(find.text('乙源'), findsOneWidget);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.byType(InputChip), findsNWidgets(2));
    expect(sourceA.searchCalls, 0);
    await tester.tap(submit);
    await tester.pumpAndSettle();
    expect(sourceA.keywords, [name]);
    expect(sourceB.keywords, [name]);
    expect(sourceC.searchCalls, 0);

    for (final label in ['乙源', '甲源']) {
      final tag = find.widgetWithText(InputChip, label);
      await tester.tapAt(tester.getRect(tag).centerRight - const Offset(16, 0));
      await tester.pumpAndSettle();
    }
    expect(find.text('全部书源'), findsOneWidget);
    await tester.tap(submit);
    await tester.pumpAndSettle();
    expect(sourceC.keywords, [name]);
    await openPicker(tester);
    expect(find.text('最近使用'), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey('recent-source-https://b.test')),
    );
    await tester.pumpAndSettle();
    expect(find.widgetWithText(InputChip, '乙源'), findsOneWidget);
    await tester.tap(submit);
    await tester.pumpAndSettle();
    expect(sourceA.searchCalls, 2);
    expect(sourceB.searchCalls, 3);
    expect(sourceC.searchCalls, 1);
  });

  testWidgets('取消选源、切组均不提交草稿；最近使用排除已停用书源', (tester) async {
    await store.putSourceJson({...sourceA.source, 'bookSourceGroup': '常用'});
    await store.putSourceJson({...sourceB.source, 'enabled': false});
    await tester.pumpWidget(
      localizedApp(
        home: PreciseSearchPage(
          service: shelf,
          recentSourceIds: ['https://b.test', 'https://c.test'],
          openPipeline: open,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final field = find.byKey(const ValueKey('precise-name'));
    await tester.tap(field);
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '前@半',
        selection: TextSelection.collapsed(offset: 2),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('取消'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, '前半');
    await tester.enterText(field, '$name@不存在');
    await tester.pumpAndSettle();
    expect(find.byType(ListTile), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, name);
    await openPicker(tester);
    expect(find.text('乙源'), findsNothing);
    expect(find.widgetWithText(ActionChip, '丙源'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('precise-group-常用')));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, name);
    expect(byRef.values.every((fake) => fake.searchCalls == 0), isTrue);
    await openPicker(tester);
    expect(find.text('丙源'), findsNothing);
    expect(find.text('甲源'), findsOneWidget);
  });

  /// 乙源 as the operator's backup carries a disabled used source (#107: 5 of
  /// 150): grouped, ordered, a text source, and `enabled: false`.
  Map<String, dynamic> disabledUsedStyle(FakeSource fake) => {
    ...fake.source,
    'bookSourceGroup': '精品,常用',
    'bookSourceType': 0,
    'customOrder': 1,
    'enabled': false,
  };

  testWidgets('换源列表：停用的书源不列出、不被搜索，启用的照常搜索（冻结 allEnabledPart）', (tester) async {
    // The frozen dialog searches only `enabled = 1` (`allEnabledPart`) and has
    // no way to add a disabled source to the run (#114).
    await store.putSourceJson(disabledUsedStyle(sourceB));
    sourceA.hits.add(candidate('https://a.test', '1', name, '别人的作者'));
    sourceB.hits.add(candidate('https://b.test', '1', name, author));

    await pumpEntry(tester);

    expect(sourceA.searchCalls, 1, reason: '启用的书源照常搜索一次');
    expect(sourceC.searchCalls, 1, reason: '启用的书源照常搜索一次');
    expect(sourceB.searchCalls, 0, reason: '停用的书源不被搜索');
    await openPicker(tester);
    expect(
      find.byKey(const ValueKey('precise-source-https://b.test')),
      findsNothing,
      reason: '停用的书源没有筛选项，也就无从选中',
    );
    expect(
      find.byKey(const ValueKey('precise-source-https://a.test')),
      findsOneWidget,
    );
    await tester.tap(find.byTooltip('取消'));
    await tester.pumpAndSettle();
    expect(find.textContaining('· 精确匹配'), findsNothing);
    expect(find.textContaining('候选 1 本，其中精确匹配 0 本'), findsOneWidget);

    // Searching again from the page still leaves the disabled source out.
    await tester.tap(find.byKey(const ValueKey('precise-search')));
    await tester.pumpAndSettle();
    expect(sourceB.searchCalls, 0, reason: '再搜一次也不搜停用的书源');
    expect(sourceA.searchCalls, 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('换源：停用的书源在库里被启用后，下一次打开页面就能被搜索', (tester) async {
    // The management page writes both authorities; the next search page reads
    // eligibility again without reimporting the source or changing its groups.
    await store.putSourceJson(disabledUsedStyle(sourceB));
    sourceB.hits.add(candidate('https://b.test', '1', name, author));

    await pumpEntry(tester);
    expect(sourceB.searchCalls, 0);

    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    await tester.pumpWidget(
      localizedApp(home: BookSourceManagementPage(service: shelf)),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('book-source-enabled-https://b.test')),
    );
    await tester.pumpAndSettle();
    expect((await store.sourceByUrl('https://b.test'))!.enabled, isTrue);
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));

    await pumpEntry(tester);
    expect(sourceB.searchCalls, 1, reason: '重新启用后下一次搜索就包括它');
    expect(find.textContaining('· 精确匹配'), findsOneWidget);
    await openPicker(tester);
    expect(
      find.byKey(const ValueKey('precise-source-https://b.test')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('书源没有 raw 时仍按存储的 enabled 排除停用源', (tester) async {
    await store.deleteSource('https://b.test');
    await store.putSource(
      SourcesCompanion.insert(
        bookSourceUrl: 'https://b.test',
        name: '乙源',
        enabled: const Value(false),
      ),
    );
    expect((await store.sourceByUrl('https://b.test'))!.raw, isNull);

    await pumpEntry(tester);

    expect(sourceB.searchCalls, 0);
    expect(sourceA.searchCalls, 1);
    expect(sourceC.searchCalls, 1);
    await openPicker(tester);
    expect(
      find.byKey(const ValueKey('precise-source-https://b.test')),
      findsNothing,
    );
    expect(await shelf.sources(), hasLength(3), reason: '仅搜索页过滤，不删除存储的书源');
    expect(tester.takeException(), isNull);
  });

  testWidgets('空间里的书源全部停用：不搜索，并说明没有启用的书源', (tester) async {
    for (final fake in byRef.values) {
      await store.putSourceJson({...fake.source, 'enabled': false});
    }

    await pumpEntry(tester);

    expect(byRef.values.every((fake) => fake.searchCalls == 0), isTrue);
    expect(find.byType(FilterChip), findsNothing);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('precise-status'))).data,
      '空间里没有启用的书源',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('页面销毁后不再为后面的书源发起搜索，在飞的分析被取消', (tester) async {
    // The walk searches several sources at once (#108), so the "sources after
    // the one in flight" are the ones behind its own bound: the page is given
    // more sources than that bound, so there is a queue that must never start.
    // Every source is held, so nothing settles until this row says so.
    // 甲/乙/丙 plus enough for a queue behind the walk's own bound.
    final more = await moreSources(PreciseSearch.defaultConcurrency);
    final all = [...byRef.values];
    expect(all, hasLength(3 + more.length));
    expect(
      all.length,
      greaterThan(PreciseSearch.defaultConcurrency),
      reason: '比走查自己的上界多出几个书源，队列才有意义',
    );
    for (final fake in all) {
      fake.gate = Completer<void>();
    }
    final created = <ScriptedPipeline>[];
    BookSourcePipeline openRecording(Map<String, dynamic> source) {
      final pipeline = ScriptedPipeline(byRef['${source['bookSourceUrl']}']!);
      created.add(pipeline);
      return pipeline;
    }

    await tester.pumpWidget(
      localizedApp(
        theme: testProductTheme,
        home: PreciseSearchPage(
          service: shelf,
          initialName: name,
          initialAuthor: author,
          openPipeline: openRecording,
        ),
      ),
    );
    for (
      var i = 0;
      i < 50 && created.length < PreciseSearch.defaultConcurrency;
      i++
    ) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    int searched() => all.where((fake) => fake.searchCalls > 0).length;
    expect(
      created,
      hasLength(PreciseSearch.defaultConcurrency),
      reason: '一次最多这么多个书源在飞',
    );
    expect(searched(), PreciseSearch.defaultConcurrency);

    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    expect(
      created.every((pipeline) => pipeline.cancelled),
      isTrue,
      reason: '在飞的分析随页面销毁取消',
    );

    // Every held source answers now: the queue behind the walk must still not
    // be started, and no pipeline may be opened for it.
    for (final fake in all) {
      fake.gate!.complete();
    }
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }

    expect(
      created,
      hasLength(PreciseSearch.defaultConcurrency),
      reason: '销毁后不得再新建 pipeline',
    );
    expect(
      searched(),
      PreciseSearch.defaultConcurrency,
      reason: '销毁后不得再为后面的书源发起搜索',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('换源：选中的候选把书换到新书源并带着进度', (tester) async {
    final bookId = await shelf.ensureBook(
      sourceA.source,
      HtmlBook(
        url: Uri.parse('https://a.test/book/1'),
        title: name,
        author: author,
      ),
    );
    await shelf.add(
      sourceA.source,
      HtmlBook(
        url: Uri.parse('https://a.test/book/1'),
        title: name,
        author: author,
      ),
      [
        for (var i = 0; i < 5; i++)
          SourceChapter('第${i + 1}章', Uri.parse('https://a.test/chapter/$i')),
      ],
    );
    await shelf.saveProgress(
      bookId,
      chapterKey: 'https://a.test/chapter/2',
      chapterIndex: 2,
      textOffset: 42,
    );
    sourceB.hits.add(candidate('https://b.test', '1', name, author));
    sourceB.titles.addAll(const ['第一章', '第二章', '第三章', '第四章']);

    final entry = (await shelf.find(
      'https://a.test',
      'https://a.test/book/1',
    ))!;
    expect(entry.chapterName, '第3章');

    var popped = false;
    await tester.pumpWidget(
      localizedApp(
        theme: testProductTheme,
        home: Builder(
          builder: (context) => ElevatedButton(
            onPressed: () async {
              final switched = await Navigator.of(context).push<bool>(
                MaterialPageRoute(
                  builder: (_) => PreciseSearchPage(
                    service: shelf,
                    switchBook: entry,
                    openPipeline: open,
                  ),
                ),
              );
              popped = switched == true;
            },
            child: const Text('打开换源'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开换源'));
    await tester.pumpAndSettle();

    expect(find.textContaining('当前书源：甲源'), findsOneWidget);
    // 甲源's own copy of the book matches too, so pick 乙源's card by its key.
    await tester.tap(
      find.byKey(
        const ValueKey('precise-hit-https://b.test-https://b.test/book/1'),
      ),
    );
    await tester.pumpAndSettle();

    expect(popped, isTrue);
    final switched = (await store.bookById(bookId))!;
    expect(switched.sourceRef, 'https://b.test');
    expect(switched.sourceBookUrl, 'https://b.test/book/1');
    final progress = (await store.progressOf(bookId))!;
    expect(progress.chapterIndex, 2);
    expect(progress.chapterKey, 'https://b.test/chapter/2');
    expect(progress.textOffset, 42);
    expect((await shelf.onlineShelf()).single.chapterName, '第三章');
    expect(tester.takeException(), isNull);
  });

  /// A book on 甲源, read at the third of five chapters (偏移 42) — the row a
  /// switch re-points. The rows below drive the switch flow through it.
  Future<ShelfEntry> shelvedBook() async {
    await shelf.add(
      sourceA.source,
      HtmlBook(
        url: Uri.parse('https://a.test/book/1'),
        title: name,
        author: author,
      ),
      [
        for (var i = 0; i < 5; i++)
          SourceChapter(
            '第${['一', '二', '三', '四', '五'][i]}章',
            Uri.parse('https://a.test/chapter/$i'),
          ),
      ],
    );
    final entry = (await shelf.find(
      'https://a.test',
      'https://a.test/book/1',
    ))!;
    await shelf.saveProgress(
      entry.id,
      chapterKey: 'https://a.test/chapter/2',
      chapterIndex: 2,
      textOffset: 42,
    );
    return (await shelf.find('https://a.test', 'https://a.test/book/1'))!;
  }

  ShelfEntry withSourceBookUrl(ShelfEntry entry, String sourceBookUrl) =>
      ShelfEntry(
        book: entry.book.copyWith(sourceBookUrl: Value(sourceBookUrl)),
        source: entry.source,
        chapters: entry.chapters,
        progress: entry.progress,
      );

  /// Opens the switch-source page on [entry] through a pushed route, so a
  /// pick's `pop(true)` has somewhere to go.
  Future<void> pumpSwitchEntry(
    WidgetTester tester,
    ShelfEntry entry, {
    void Function(bool)? onPopped,
    String Function(String text, ConvertTarget target)? convert,
    BookSourcePipeline Function(Map<String, dynamic>)? openPipeline,
    BookSourcePipeline Function(Map<String, dynamic>)? openDeferredPipeline,
  }) async {
    await tester.pumpWidget(
      localizedApp(
        theme: testProductTheme,
        home: Builder(
          builder: (context) => ElevatedButton(
            onPressed: () async {
              final switched = await Navigator.of(context).push<bool>(
                MaterialPageRoute(
                  builder: (_) => PreciseSearchPage(
                    service: shelf,
                    switchBook: entry,
                    openPipeline: openPipeline ?? open,
                    openDeferredPipeline: openDeferredPipeline,
                    convert: convert,
                  ),
                ),
              );
              onPopped?.call(switched == true);
            },
            child: const Text('打开换源'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开换源'));
    await tester.pumpAndSettle();
  }

  testWidgets('换源搜索走延迟工厂：详情页回退的写不落已存目标行', (tester) async {
    final entry = await shelvedBook();
    await store.putBookVariable(
      'https://a.test',
      'https://a.test/book/1',
      variableText({'persisted': 'P'}),
    );
    sourceA.hits.add(candidate('https://a.test', '1', name, author));
    sourceA.titles.addAll(const ['第一章', '第二章']);
    var ordinaryOpens = 0;
    var deferredOpens = 0;

    await pumpSwitchEntry(
      tester,
      entry,
      openPipeline: (source) {
        ordinaryOpens++;
        // The ordinary search's detail-page fallback writes the stored row the
        // response names; the repaired call site must not select this factory
        // for a switch search.
        return ScriptedPipeline(
          byRef['${source['bookSourceUrl']}']!,
          onSearch: () => store.putBookVariable(
            'https://a.test',
            'https://a.test/book/1',
            variableText({'persisted': 'P', 'searchWrite': 'new'}),
          ),
        );
      },
      openDeferredPipeline: (source) {
        deferredOpens++;
        return open(source);
      },
    );

    expect(ordinaryOpens, 0, reason: '换源搜索是候选分析，走延迟工厂');
    expect(deferredOpens, greaterThan(0));
    expect(
      variableMapOf(
        await store.bookVariable('https://a.test', 'https://a.test/book/1'),
      ),
      {'persisted': 'P'},
      reason: '未选候选前详情页回退的规则写不落已存目标行',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('换源：选中的同源候选把旧变量与新写入一起发布到书和章节行', (tester) async {
    final entry = await shelvedBook();
    await store.putBookVariable(
      'https://a.test',
      'https://a.test/book/1',
      variableText({'old': 'O'}),
    );
    // The candidate is the same source's copy: the seed keeps the stored map
    // and the details stage's own write rides the final carrier (#132).
    sourceA.hits.add(candidate('https://a.test', '1', name, author));
    sourceA.titles.addAll(const ['楔子', '第一章', '第二章', '第三章']);
    sourceA.detailsVariable = variableText({'old': 'O', 'written': 'W'});
    sourceA.chapterVariable = variableText({'c': 'T'});

    await pumpSwitchEntry(tester, entry);
    await tester.tap(
      find.byKey(
        const ValueKey('precise-hit-https://a.test-https://a.test/book/1'),
      ),
    );
    await tester.pumpAndSettle();

    final switched = (await store.bookById(entry.id))!;
    expect(switched.sourceBookUrl, 'https://a.test/book/1');
    expect(
      variableMapOf(
        await store.bookVariable('https://a.test', 'https://a.test/book/1'),
      ),
      {'old': 'O', 'written': 'W'},
    );
    expect(
      variableMapOf(
        await store.chapterVariable(
          'https://a.test',
          'https://a.test/book/1',
          'https://a.test/chapter/0',
        ),
      ),
      {'c': 'T'},
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('换源：候选预览走延迟分析，预览的写不落到已存的目标行', (tester) async {
    final entry = await shelvedBook();
    await store.putBookVariable(
      'https://a.test',
      'https://a.test/book/1',
      variableText({'old': 'O'}),
    );
    await store.putSetting('changeSourceLoadWordCount', '1');
    sourceA.hits.add(candidate('https://a.test', '1', name, author));
    sourceA.titles.addAll(const ['第一章', '第二章']);
    sourceA.detailsVariable = variableText({'preview': 'P'});
    sourceA.chapterVariable = variableText({'pc': 'PC'});
    var deferredOpened = 0;

    await pumpSwitchEntry(
      tester,
      entry,
      openDeferredPipeline: (source) {
        deferredOpened++;
        return open(source);
      },
    );

    // The word-count preview ran through the deferred builder...
    expect(deferredOpened, greaterThan(0));
    // ...and neither the row nor its variable moved: previewing is not a switch.
    final still = (await store.bookById(entry.id))!;
    expect(still.sourceBookUrl, 'https://a.test/book/1');
    expect(
      variableMapOf(
        await store.bookVariable('https://a.test', 'https://a.test/book/1'),
      ),
      {'old': 'O'},
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('换源：候选分析还在飞时页面被销毁，迟到的结果不写换源', (tester) async {
    final entry = await shelvedBook();
    sourceA.hits.add(candidate('https://a.test', '1', name, author));
    sourceA.titles.addAll(const ['第一章', '第二章']);
    final gate = Completer<void>();
    sourceA.detailsGate = gate;

    await pumpSwitchEntry(tester, entry);
    await tester.tap(
      find.byKey(
        const ValueKey('precise-hit-https://a.test-https://a.test/book/1'),
      ),
    );
    await tester.pump();
    expect(sourceA.detailsCalls, 1, reason: '候选分析已经开始');

    // The owner goes away while the analysis is in flight.
    await tapBack(tester);
    gate.complete();
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }

    final still = (await store.bookById(entry.id))!;
    expect(still.sourceRef, 'https://a.test', reason: '迟到的结果不写换源');
    expect((await store.chaptersOf(entry.id)).length, 5);
  });

  testWidgets('换源：发布事务排队时页面被销毁，迟到的结果不写换源', (tester) async {
    // The setUp store is replaced by one whose publication transaction can be
    // held open, so the page can be popped between the finished analysis and
    // the queued write (#132); only one database is ever open at a time.
    await store.close();
    final gate = GateableSpaceStore();
    store = gate;
    shelf = ShelfService(gate);

    final entry = await shelvedBook();
    sourceA.hits.add(candidate('https://a.test', '1', name, author));
    sourceA.titles.addAll(const ['第一章', '第二章']);

    await pumpSwitchEntry(tester, entry);
    gate.holdNextTransaction = true;
    await tester.tap(
      find.byKey(
        const ValueKey('precise-hit-https://a.test-https://a.test/book/1'),
      ),
    );
    for (var i = 0; i < 100 && !gate.entered.isCompleted; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(gate.entered.isCompleted, isTrue, reason: '换源已经在等它的事务');

    // The owner goes away while the publication is queued.
    await tapBack(tester);
    gate.release.complete();
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }

    final still = (await store.bookById(entry.id))!;
    expect(still.sourceRef, 'https://a.test', reason: '迟到的结果不写换源');
    expect((await store.chaptersOf(entry.id)).length, 5);
    expect((await store.progressOf(entry.id))!.textOffset, 42);
    expect(tester.takeException(), isNull);
  });

  Future<void> groupedSources({bool hits = true}) async {
    await store.putSourceJson({
      ...sourceA.source,
      'bookSourceGroup': '常用, 精品 ,常用',
    });
    await store.putSourceJson({
      ...disabledUsedStyle(sourceB),
      'bookSourceGroup': '精品,停用组',
    });
    await store.putSourceJson({...sourceC.source, 'bookSourceGroup': '备用'});
    if (hits) {
      sourceA.hits.add(candidate('https://a.test', '1', name, author));
      sourceC.hits.add(candidate('https://c.test', '1', name, author));
    }
  }

  // Fixed pumps allow using the real menu while a search is still in flight;
  // pumpAndSettle would wait forever on the walk's progress indicator.
  Future<void> chooseGroup(WidgetTester tester, String group) async {
    await tester.tap(find.byKey(const ValueKey('precise-source-group')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(ValueKey('precise-group-$group')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
  }

  /// A surface tall enough for two candidate rows at once: the rows carry the
  /// frozen card's fields (#115/#116), the list is lazy (#86) and only builds
  /// what the viewport reaches, so an order assertion over two rows needs more
  /// room than the default viewport has.
  void tallSurface(WidgetTester tester) {
    tester.view.physicalSize = const Size(1000, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  /// The candidate rows the viewport has built, in the order they are drawn —
  /// the frozen list order, read off the tree rather than off two positions.
  List<String> listedHits(WidgetTester tester) => [
    for (final tile in tester.widgetList<ListTile>(find.byType(ListTile)))
      if (tile.key case final ValueKey<String> key) key.value,
  ];

  /// Every score control the page has drawn: the frozen row's good/bad pair.
  final scoreControls = find.byWidgetPredicate((widget) {
    final key = widget.key;
    return key is ValueKey<String> && key.value.startsWith('precise-score-');
  });

  /// The page's collision-safe tuple key for one frozen `(origin, name, author)`
  /// score row.
  String bookScoreKey(String origin, String bookName, String bookAuthor) =>
      'bookScore:${jsonEncode([origin, bookName, bookAuthor])}';

  testWidgets('分组：仅启用的成员可选，菜单排除停用组，切组持久化并跨入口重读', (tester) async {
    final entry = await shelvedBook();
    await groupedSources();
    await store.putSetting('searchGroup', '精品');
    await pumpSwitchEntry(tester, entry);

    expect(sourceA.searchCalls, 1);
    expect(sourceB.searchCalls, 0);
    expect(sourceC.searchCalls, 0);
    expect(
      find.byKey(const ValueKey('precise-source-https://a.test')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('precise-source-https://b.test')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('precise-source-https://c.test')),
      findsNothing,
    );
    await tester.tap(find.byKey(const ValueKey('precise-source-group')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('precise-group-停用组')), findsNothing);
    expect(find.byKey(const ValueKey('precise-group-常用')), findsOneWidget);
    final items = tester
        .widgetList<CheckedPopupMenuItem<String>>(
          find.byType(CheckedPopupMenuItem<String>),
        )
        .map((item) => item.value)
        .toList();
    expect(items, ['', '备用', '常用', '精品']);
    await tester.tap(find.byKey(const ValueKey('precise-group-备用')));
    await tester.pumpAndSettle();

    expect(sourceA.searchCalls, 1);
    expect(sourceC.searchCalls, 1);
    expect(await store.setting('searchGroup'), '备用');
    expect(
      find.byKey(const ValueKey('precise-source-https://a.test')),
      findsNothing,
    );
    expect(
      find.byKey(
        const ValueKey('precise-hit-https://a.test-https://a.test/book/1'),
      ),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('precise-source-https://c.test')),
      findsOneWidget,
    );
    // Close the pushed switch route before opening the plain search entry;
    // swapping in a bare MaterialApp would strip its localization delegates
    // while Navigator still owns that route.
    await tapBack(tester);
    expect(find.byType(PreciseSearchPage), findsNothing);
    await pumpEntry(tester);
    expect(sourceC.searchCalls, 2, reason: '普通搜索入口共享空间分组设置');
    expect(sourceA.searchCalls, 1);
    expect(find.text('备用'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'source group separators feed the enabled exact-membership menu and filter',
    (tester) async {
      await store.putSourceJsons([
        {
          ...sourceA.source,
          'bookSourceGroup': ' 常用; 精品，备用； 常用, ',
          'bookSourceType': 1,
        },
        {...disabledUsedStyle(sourceB), 'bookSourceGroup': '精品；停用组'},
        {
          ...sourceC.source,
          'bookSourceGroup': ['精品扩展', '合,并'],
        },
      ]);
      sourceA.hits.add(candidate('https://a.test', '1', name, author));
      sourceC.hits.add(candidate('https://c.test', '1', name, author));
      await store.putSetting('searchGroup', '精品');
      await pumpEntry(tester);

      expect(await store.setting('searchGroup'), '精品');
      expect(sourceA.searchCalls, 1, reason: '启用成员不受书源类型限制');
      expect(sourceB.searchCalls, 0, reason: '停用成员不搜索');
      expect(sourceC.searchCalls, 0, reason: '精品扩展不是精品的精确成员');
      await openPicker(tester);
      expect(
        find.byKey(const ValueKey('precise-source-https://a.test')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('precise-source-https://b.test')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('precise-source-https://c.test')),
        findsNothing,
      );
      final items = pickerGroups(tester);
      expect(items, [
        '',
        '备用',
        '常用',
        '合,并',
        '精品',
        '精品扩展',
      ], reason: '中文排序；仅启用成员；数组名称里的逗号保留');
      await tester.tap(find.byKey(const ValueKey('precise-group-合,并')));
      await tester.pumpAndSettle();
      expect(await store.setting('searchGroup'), '合,并');
      expect(sourceA.searchCalls, 1);
      expect(sourceB.searchCalls, 0);
      expect(sourceC.searchCalls, 1);
      expect(tester.takeException(), isNull);
    },
  );

  for (final reversed in [false, true]) {
    testWidgets('分组：中文排序保留等价标签，反转来源顺序=$reversed', (tester) async {
      tallSurface(tester);
      final rows = [
        {
          ...sourceA.source,
          'customOrder': reversed ? 2 : 1,
          'bookSourceGroup': ['合', 'A', '2', '!', 'e\u0301', 'ab', '中'],
        },
        {
          ...sourceC.source,
          'customOrder': reversed ? 1 : 2,
          'bookSourceGroup': [
            '备',
            'a',
            '10',
            '😀',
            'é',
            'a\u200bb',
            '中\ufe0f',
            '中\u200b',
          ],
        },
      ];
      await store.putSourceJsons(reversed ? rows.reversed.toList() : rows);
      sourceA.hits.add(candidate('https://a.test', '1', name, author));
      sourceC.hits.add(candidate('https://c.test', '1', name, author));
      await pumpEntry(tester);

      await tester.tap(find.byKey(const ValueKey('precise-source-group')));
      await tester.pumpAndSettle();
      expect(pickerGroups(tester), [
        '',
        '!',
        '😀',
        '10',
        '2',
        '备',
        '合',
        '中',
        '中\u200b',
        '中\ufe0f',
        'a',
        'A',
        'ab',
        'a\u200bb',
        'e\u0301',
        'é',
      ]);

      await tester.tap(find.byKey(const ValueKey('precise-group-e\u0301')));
      await tester.pumpAndSettle();
      expect(await store.setting('searchGroup'), 'e\u0301');
      expect(sourceA.searchCalls, 2);
      expect(sourceC.searchCalls, 1, reason: 'é 不属于 e + 组合重音的分组');
      expect(tester.takeException(), isNull);
    });
  }

  for (final missingGroup in ['不存在', '停用组', '精']) {
    testWidgets('分组 $missingGroup 无启用成员：可见重置为全部并持久化，不弹空结果确认', (tester) async {
      await groupedSources();
      await store.putSetting('searchGroup', missingGroup);
      await pumpEntry(tester);
      expect(await store.setting('searchGroup'), '');
      expect(find.text('全部书源'), findsOneWidget);
      expect(sourceA.searchCalls, 1);
      expect(sourceC.searchCalls, 1);
      expect(sourceB.searchCalls, 0);
      expect(find.byType(AlertDialog), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  for (final confirm in [false, true]) {
    testWidgets('分组有书源但无结果：${confirm ? '确认才搜索全部' : '取消保持分组且不重搜'}', (
      tester,
    ) async {
      final entry = await shelvedBook();
      await groupedSources(hits: false);
      sourceC.hits.add(candidate('https://c.test', '1', name, author));
      await store.putSetting('searchGroup', '精品');
      await pumpSwitchEntry(tester, entry);
      expect(find.text('精品分组搜索结果为空，是否切换到全部分组？'), findsOneWidget);
      expect(sourceA.searchCalls, 1);
      expect(sourceC.searchCalls, 0);
      await tester.tap(
        find.byKey(
          ValueKey(confirm ? 'precise-group-confirm' : 'precise-group-cancel'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(sourceA.searchCalls, confirm ? 2 : 1);
      expect(sourceB.searchCalls, 0);
      expect(sourceC.searchCalls, confirm ? 1 : 0);
      expect(await store.setting('searchGroup'), confirm ? '' : '精品');
      expect(find.text(confirm ? '全部书源' : '精品'), findsOneWidget);
      expect((await store.bookById(entry.id))!.sourceRef, 'https://a.test');
      expect((await store.progressOf(entry.id))!.textOffset, 42);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('所选分组的请求失败时不误提示切换到全部分组', (tester) async {
    final entry = await shelvedBook();
    await groupedSources(hits: false);
    sourceA.failure = StateError('分组书源搜索失败');
    await store.putSetting('searchGroup', '精品');

    await pumpSwitchEntry(tester, entry);

    expect(sourceA.searchCalls, 1);
    expect(sourceB.searchCalls, 0);
    expect(sourceC.searchCalls, 0);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.textContaining('甲源 出错：'), findsOneWidget);
    expect(await store.setting('searchGroup'), '精品');
    expect(tester.takeException(), isNull);
  });

  testWidgets('所有源停用时也重置已存分组，不搜索、不弹确认', (tester) async {
    await groupedSources();
    for (final fake in byRef.values) {
      await store.putSourceJson({
        ...fake.source,
        'enabled': false,
        'bookSourceGroup': '精品',
      });
    }
    await store.putSetting('searchGroup', '精品');
    await pumpEntry(tester);
    expect(await store.setting('searchGroup'), '');
    expect(find.text('全部书源'), findsOneWidget);
    expect(find.text('空间里没有启用的书源'), findsOneWidget);
    expect(byRef.values.every((fake) => fake.searchCalls == 0), isTrue);
    expect(find.byType(AlertDialog), findsNothing);
  });

  for (final rapid in [false, true]) {
    testWidgets('搜索中${rapid ? '快速连续' : ''}切组：旧任务取消排空后才搜最新组，过期结果不污染', (
      tester,
    ) async {
      final old = [sourceA, ...await moreSources(12)];
      for (final fake in old) {
        fake.gate = Completer<void>();
        await store.putSourceJson({...fake.source, 'bookSourceGroup': '旧组'});
      }
      sourceA.hits.add(candidate('https://a.test', '1', name, author));
      await store.putSourceJson({...sourceB.source, 'bookSourceGroup': '中组'});
      await store.putSourceJson({...sourceC.source, 'bookSourceGroup': '新组'});
      sourceB.hits.add(candidate('https://b.test', '1', name, author));
      sourceC.hits.add(candidate('https://c.test', '1', name, author));
      await store.putSetting('searchGroup', '旧组');
      final created = <ScriptedPipeline>[];
      await tester.pumpWidget(
        localizedApp(
          theme: testProductTheme,
          home: PreciseSearchPage(
            service: shelf,
            initialName: name,
            initialAuthor: author,
            openPipeline: (source) {
              final pipeline = ScriptedPipeline(
                byRef['${source['bookSourceUrl']}']!,
              );
              created.add(pipeline);
              return pipeline;
            },
          ),
        ),
      );
      for (
        var i = 0;
        i < 50 && created.length < PreciseSearch.defaultConcurrency;
        i++
      ) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(created, hasLength(PreciseSearch.defaultConcurrency));
      await chooseGroup(tester, '中组');
      if (rapid) await chooseGroup(tester, '新组');
      expect(created.every((pipeline) => pipeline.cancelled), isTrue);
      expect(sourceB.searchCalls, 0, reason: '等待旧的在飞请求结束，不叠加新走查');
      expect(sourceC.searchCalls, 0);
      for (final fake in old) {
        fake.gate!.complete();
      }
      await tester.pumpAndSettle();
      expect(
        old.fold<int>(0, (count, fake) => count + fake.searchCalls),
        PreciseSearch.defaultConcurrency,
        reason: '取消后旧组队列没有继续启动',
      );
      expect(created, hasLength(PreciseSearch.defaultConcurrency + 1));
      expect(sourceB.searchCalls, rapid ? 0 : 1);
      expect(sourceC.searchCalls, rapid ? 1 : 0);
      expect(await store.setting('searchGroup'), rapid ? '新组' : '中组');
      expect(find.byType(AlertDialog), findsNothing, reason: '过期走查不能弹空结果提示');
      expect(
        find.byKey(
          const ValueKey('precise-hit-https://a.test-https://a.test/book/1'),
        ),
        findsNothing,
      );
      expect(find.text('候选 1 本，其中精确匹配 1 本'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('切组等待旧请求时销毁页面，不再启动新组或弹出确认', (tester) async {
    await groupedSources(hits: false);
    sourceA.gate = Completer<void>();
    await store.putSetting('searchGroup', '精品');
    await tester.pumpWidget(
      localizedApp(
        theme: testProductTheme,
        home: PreciseSearchPage(
          service: shelf,
          initialName: name,
          initialAuthor: author,
          openPipeline: open,
        ),
      ),
    );
    for (var i = 0; i < 50 && sourceA.searchCalls == 0; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(sourceA.searchCalls, 1);
    await chooseGroup(tester, '备用');
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    sourceA.gate!.complete();
    await tester.pumpAndSettle();
    expect(sourceC.searchCalls, 0);
    expect(find.byType(AlertDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('分组内数百筛选项保持惰性，滚动后的取消选择不丢失', (tester) async {
    final more = await moreSources(300);
    for (var i = 0; i < more.length; i++) {
      await store.putSourceJson({
        ...more[i].source,
        'bookSourceGroup': '规模',
        'customOrder': i,
      });
    }
    await store.putSetting('searchGroup', '规模');
    await tester.pumpWidget(
      localizedApp(
        theme: testProductTheme,
        home: PreciseSearchPage(service: shelf, openPipeline: open),
      ),
    );
    await tester.pumpAndSettle();
    await openPicker(tester);
    final first = find.byKey(const ValueKey('precise-source-https://s0.test'));
    final last = find.byKey(const ValueKey('precise-source-https://s299.test'));
    expect(find.byType(ListTile).evaluate().length, lessThan(40));
    expect(last, findsNothing);
    await tester.tap(first);
    await tester.pumpAndSettle();
    await openPicker(tester);
    await tester.scrollUntilVisible(
      last,
      600,
      maxScrolls: 60,
      scrollable: verticalList,
    );
    expect(tester.widget<ListTile>(last).selected, isFalse);
    await tester.tap(last);
    await tester.pumpAndSettle();
    expect(find.byType(InputChip), findsNWidgets(3));
    await openPicker(tester);
    expect(tester.widget<ListTile>(first).selected, isTrue);
    await tester.tap(first);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('selected-source-https://s0.test')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('selected-source-https://s299.test')),
      findsOneWidget,
    );
    await openPicker(tester);
    expect(tester.widget<ListTile>(first).selected, isFalse);
    expect(find.byType(ListTile).evaluate().length, lessThan(60));
    expect(
      find.byKey(const ValueKey('precise-source-https://a.test')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('手动换源只列出并搜索启用源，保留冻结 allEnabledPart 的类型范围', (tester) async {
    final entry = await shelvedBook();
    await store.putSourceJson(disabledUsedStyle(sourceB));
    // allEnabledPart has no bookSourceType predicate. This pins eligibility,
    // not support for reading a non-text source (the real pipeline owns that).
    await store.putSourceJson({...sourceC.source, 'bookSourceType': 1});
    sourceB.hits.add(candidate('https://b.test', '1', name, author));
    sourceC.hits.add(candidate('https://c.test', '1', name, author));

    await pumpSwitchEntry(tester, entry);

    expect(sourceA.searchCalls, 1);
    expect(sourceB.searchCalls, 0);
    expect(sourceC.searchCalls, 1);
    expect(
      find.byKey(const ValueKey('precise-source-https://b.test')),
      findsNothing,
    );
    expect(
      find.byKey(
        const ValueKey('precise-hit-https://b.test-https://b.test/book/1'),
      ),
      findsNothing,
    );
    expect(find.textContaining('· 精确匹配'), findsOneWidget);
    expect((await store.sourceByUrl('https://b.test'))!.enabled, isFalse);
    expect(await shelf.sources(), hasLength(3));
    expect((await store.bookById(entry.id))!.sourceRef, 'https://a.test');
    expect((await store.progressOf(entry.id))!.textOffset, 42);
    expect(tester.takeException(), isNull);
  });

  testWidgets('换源列表：一个书源出错或没有精确命中，后面的候选照常按书源顺序入列', (tester) async {
    tallSurface(tester);
    final entry = await shelvedBook();
    sourceA.failure = StateError('页面读取失败');
    sourceB.hits.add(candidate('https://b.test', '1', name, '别人的作者'));
    sourceC.hits.add(candidate('https://c.test', '1', name, author));

    await pumpSwitchEntry(tester, entry);

    // The failing source is reported on its own line and does not stop the
    // others: 乙源's name-match and 丙源's exact hit are both candidates.
    expect(find.textContaining('甲源 出错：'), findsOneWidget);
    expect(find.textContaining('别人的作者'), findsOneWidget);
    expect(find.textContaining('· 精确匹配'), findsOneWidget);
    // The list keeps the source order: 乙源's card sits above 丙源's.
    final b = find.byKey(
      const ValueKey('precise-hit-https://b.test-https://b.test/book/1'),
    );
    final c = find.byKey(
      const ValueKey('precise-hit-https://c.test-https://c.test/book/1'),
    );
    expect(tester.getTopLeft(b).dy, lessThan(tester.getTopLeft(c).dy));
    expect(tester.takeException(), isNull);
  });

  testWidgets('换源列表：没有候选时给出冻结的“没有搜索到”，书一行不动', (tester) async {
    final entry = await shelvedBook();
    sourceA.hits.add(candidate('https://a.test', '9', '另一本书', author));
    sourceB.hits.add(candidate('https://b.test', '2', '另一本书', '别人的作者'));

    await pumpSwitchEntry(tester, entry);

    expect(
      tester.widget<Text>(find.byKey(const ValueKey('precise-status'))).data,
      '没有搜索到<$name>$author',
    );
    // Nothing was written: the book still resolves 甲源, with its chapters and
    // its position.
    expect((await store.bookById(entry.id))!.sourceRef, 'https://a.test');
    expect(await store.chaptersOf(entry.id), hasLength(5));
    expect((await store.progressOf(entry.id))!.textOffset, 42);
    expect(tester.takeException(), isNull);
  });

  testWidgets('换源：新目录顺序变了，进度按冻结的映射落到同一章', (tester) async {
    final entry = await shelvedBook();
    sourceB.hits.add(candidate('https://b.test', '1', name, author));
    await store.putSourceJson({...sourceB.source, 'bookSourceGroup': '精品'});
    await store.putSetting('searchGroup', '精品');
    // 乙源 prepends a 楔子, so the old 第三章 is at index 3 — only the frozen
    // name-and-number mapping finds it; carrying the old index would land on
    // 第二章.
    sourceB.titles.addAll(const ['楔子', '第一章', '第二章', '第三章', '第四章']);

    var popped = false;
    await pumpSwitchEntry(tester, entry, onPopped: (value) => popped = value);
    await tester.tap(
      find.byKey(
        const ValueKey('precise-hit-https://b.test-https://b.test/book/1'),
      ),
    );
    await tester.pumpAndSettle();

    expect(popped, isTrue);
    final progress = (await store.progressOf(entry.id))!;
    expect(progress.chapterIndex, 3, reason: '第三章落在新目录的下标 3');
    expect(progress.chapterKey, 'https://b.test/chapter/3');
    expect(progress.textOffset, 42, reason: '冻结的 durChapterPos 原样带过去');
    expect((await shelf.onlineShelf()).single.chapterName, '第三章');
    expect(tester.takeException(), isNull);
  });

  testWidgets('换源列表按搜索命中收录候选：正文取不到的候选也入列并被选中换源', (tester) async {
    final entry = await shelvedBook();
    sourceB.hits.add(candidate('https://b.test', '1', name, author));
    sourceB.titles.addAll(const ['第一章', '第二章', '第三章']);
    sourceB.contentFailure = StateError('正文分页读取失败');

    var popped = false;
    await pumpSwitchEntry(tester, entry, onPopped: (value) => popped = value);
    await tester.tap(
      find.byKey(
        const ValueKey('precise-hit-https://b.test-https://b.test/book/1'),
      ),
    );
    await tester.pumpAndSettle();

    // The list admits a search hit the way the frozen dialog does — it makes no
    // content request at all — so a source whose content stage would fail is
    // still a candidate, and the switch writes it.
    expect(sourceB.contentCalls, 0, reason: '列表流程不取正文');
    expect(popped, isTrue);
    expect((await store.bookById(entry.id))!.sourceRef, 'https://b.test');
    expect(tester.takeException(), isNull);
  });

  /// Scrolls the candidate list until the row for [url] on [sourceUrl] is
  /// built: the list is lazy (#86), so a row below the fold is not in the tree
  /// yet.
  Future<void> showHit(WidgetTester tester, String sourceUrl, String url) =>
      tester.scrollUntilVisible(
        find.byKey(ValueKey('precise-hit-$sourceUrl-$url')),
        200,
        scrollable: verticalList,
      );

  testWidgets('候选行给出冻结的最新章节，空值答冻结的无最新章节信息', (tester) async {
    // `SearchBook.getDisplayLastChapterTitle`: the field as the search page
    // answered it, or 无最新章节信息 when it is empty.
    sourceA.hits.add(
      HtmlBook(
        url: Uri.parse('https://a.test/book/1'),
        title: name,
        author: '别人的作者',
        lastChapter: '第 1300 章 大战',
      ),
    );
    sourceB.hits.add(candidate('https://b.test', '1', name, author));

    await pumpEntry(tester);

    await showHit(tester, 'https://a.test', 'https://a.test/book/1');
    expect(find.text('第 1300 章 大战'), findsOneWidget);
    await showHit(tester, 'https://b.test', 'https://b.test/book/1');
    expect(find.text('无最新章节信息'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('候选行的空作者和空书源名保持空白，不显示占位文本', (tester) async {
    await store.putSourceJson({...sourceB.source, 'bookSourceName': ''});
    sourceB.hits.add(candidate('https://b.test', '1', name, ''));

    await pumpEntry(tester);

    final row = find.byKey(
      const ValueKey('precise-hit-https://b.test-https://b.test/book/1'),
    );
    final texts = tester
        .widgetList<Text>(find.descendant(of: row, matching: find.byType(Text)))
        .map((text) => text.data)
        .toList();
    expect(texts, hasLength(3));
    expect(texts[1], isEmpty);
    expect(texts.any((text) => text?.contains('作者') ?? false), isFalse);
    expect(texts.any((text) => text?.startsWith(' · ') ?? false), isFalse);
    expect(
      texts.any((text) => text?.contains('https://b.test') ?? false),
      isFalse,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('换源：当前书源的那一行带冻结的逐行勾选（oldBookUrl == bookUrl）', (tester) async {
    final entry = await shelvedBook();
    sourceA.hits.add(candidate('https://a.test', '1', name, author));
    sourceB.hits.add(candidate('https://b.test', '1', name, author));

    await pumpSwitchEntry(tester, entry);

    expect(
      find.byKey(
        const ValueKey(
          'precise-current-source-https://a.test-https://a.test/book/1',
        ),
      ),
      findsOneWidget,
      reason: '甲源正是这本书当前的来源',
    );
    expect(
      find.byKey(
        const ValueKey(
          'precise-current-source-https://b.test-https://b.test/book/1',
        ),
      ),
      findsNothing,
      reason: '乙源不是当前来源',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('换源：规则的相对地址也点亮当前源标记（比较解析后的目标）', (tester) async {
    final entry = await shelvedBook();
    // 搜索规则给的是相对 href：冻结的 BookList 先把它绝对化（isUrl = true），
    // 库里落的是同一个解析目标，所以标记必须比 url，而不是规则原文。
    sourceA.hits.add(
      HtmlBook(
        url: Uri.parse('https://a.test/book/1'),
        preOptionUrl: Uri.parse('https://a.test/book/1'),
        rawAddress: 'book/1',
        title: name,
        author: author,
      ),
    );
    sourceB.hits.add(candidate('https://b.test', '1', name, author));

    await pumpSwitchEntry(tester, entry);

    expect(
      find.byKey(
        const ValueKey(
          'precise-current-source-https://a.test-https://a.test/book/1',
        ),
      ),
      findsOneWidget,
      reason: '规则原文是相对地址，解析目标正是库里存的那个',
    );
    expect(
      find.byKey(
        const ValueKey(
          'precise-current-source-https://b.test-https://b.test/book/1',
        ),
      ),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  for (final rawAddress in [
    'https://a.test/book/1,{"webView":true}',
    'HTTPS://A.TEST/book/1',
  ]) {
    testWidgets('换源：导入的原始地址 $rawAddress 仍点亮当前源标记', (tester) async {
      final entry = withSourceBookUrl(await shelvedBook(), rawAddress);
      sourceA.hits.add(
        candidate('https://a.test', '1', name, author, rawAddress: rawAddress),
      );

      await pumpSwitchEntry(tester, entry);

      expect(
        find.byKey(
          const ValueKey(
            'precise-current-source-https://a.test-https://a.test/book/1',
          ),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  }

  for (final (label, stored, marked) in <(String, String, bool)>[
    ('resolved raw', 'https://a.test/book/1,{"js":"result"}', true),
    (
      'encoded',
      Uri.parse('https://a.test/book/1,{"js":"result"}').toString(),
      true,
    ),
    ('legacy bare target', 'https://a.test/book/1', true),
    ('different book', 'https://a.test/book/2', false),
  ]) {
    testWidgets('current-source marker uses store identity for $label', (
      tester,
    ) async {
      final entry = withSourceBookUrl(await shelvedBook(), stored);
      sourceA.hits.add(
        HtmlBook(
          url: Uri.parse('https://a.test/book/1'),
          preOptionUrl: Uri.parse('https://a.test/book/1'),
          rawAddress: '/book/1,{"js":"result"}',
          title: name,
          author: author,
        ),
      );
      await pumpSwitchEntry(tester, entry);
      expect(
        find.byKey(
          const ValueKey(
            'precise-current-source-https://a.test-https://a.test/book/1',
          ),
        ),
        marked ? findsOneWidget : findsNothing,
      );
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('换源：解析目标与库里不同的候选不点亮标记', (tester) async {
    final entry = await shelvedBook(); // 库里是 https://a.test/book/1
    sourceA.hits.add(candidate('https://a.test', '2', name, author));

    await pumpSwitchEntry(tester, entry);

    expect(
      find.byKey(
        const ValueKey('precise-hit-https://a.test-https://a.test/book/2'),
      ),
      findsOneWidget,
      reason: '候选本身照常入列',
    );
    expect(
      find.byKey(
        const ValueKey(
          'precise-current-source-https://a.test-https://a.test/book/2',
        ),
      ),
      findsNothing,
      reason: '解析目标不是库里那本书',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('加载字数默认关闭：候选行没有字数与响应时间行，候选不多取一次正文', (tester) async {
    final entry = await shelvedBook();
    sourceB.hits.add(candidate('https://b.test', '1', name, author));
    sourceB.titles.addAll(const ['第一章', '第二章', '第三章']);

    await pumpSwitchEntry(tester, entry);

    expect(
      tester
          .widget<Checkbox>(
            find.byKey(const ValueKey('precise-load-word-count')),
          )
          .value,
      isFalse,
      reason: '冻结的 AppConfig.changeSourceLoadWordCount 默认关着',
    );
    expect(sourceB.detailsCalls, 0, reason: '关着时读搜索页答复的字段，不读详情');
    expect(sourceB.contentCalls, 0, reason: '关着时不取正文');
    expect(find.textContaining('响应时间：'), findsNothing);
    expect(find.textContaining('字数：'), findsNothing);
    // 最新章节的空值占位仍在
    expect(find.text('无最新章节信息'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('加载字数打开：候选行给出冻结的字数行与响应时间，每个候选取一次正文', (tester) async {
    final entry = await shelvedBook();
    sourceB.hits.add(candidate('https://b.test', '1', name, author));
    sourceB.titles.addAll(const ['第一章', '第二章', '第三章', '第四章']);

    await pumpSwitchEntry(tester, entry);
    await tester.tap(find.byKey(const ValueKey('precise-load-word-count')));
    await tester.pumpAndSettle();
    await showHit(tester, 'https://b.test', 'https://b.test/book/1');
    // 进度映射到第三章；ContentProcessing 去重后再按阅读正文排版计数。
    expect(find.text('[3] 第三章\n字数：5'), findsOneWidget);
    expect(find.textContaining('响应时间：'), findsOneWidget);
    expect(sourceB.detailsCalls, 1, reason: '每个候选读一次自己的目录');
    expect(sourceB.contentCalls, 1, reason: '每个候选取一次正文');
    expect(tester.takeException(), isNull);
  });

  testWidgets('普通搜索字数按候选书源规则和全局阅读转换计算', (tester) async {
    sourceA.hits.add(candidate('https://a.test', '1', name, author));
    sourceB.hits.add(candidate('https://b.test', '1', name, author));
    sourceA.titles.add('第三章');
    sourceB.titles.add('第三章');
    sourceA.chapterBody = '台AD';
    sourceB.chapterBody = '台AD';
    await store.putReplaceRule(
      ReplaceRulesCompanion.insert(
        id: 'source-b-content-rule',
        name: '乙源正文规则',
        pattern: 'AD',
        replacement: const Value('X'),
        scope: const Value('https://b.test'),
        isRegex: const Value(false),
      ),
    );
    await ReaderScriptSetting.putGlobal(store, ReaderScriptChoice.simplified);
    final targets = <ConvertTarget>[];

    await pumpEntry(
      tester,
      convert: (text, target) {
        targets.add(target);
        return text.replaceAll('台', 'tai');
      },
    );
    await tester.tap(find.byKey(const ValueKey('precise-load-word-count')));
    await tester.pumpAndSettle();

    await showHit(tester, 'https://a.test', 'https://a.test/book/1');
    expect(find.text('[1] 第三章\n字数：7'), findsOneWidget);
    await showHit(tester, 'https://b.test', 'https://b.test/book/1');
    expect(find.text('[1] 第三章\n字数：6'), findsOneWidget);
    expect(targets, [
      ConvertTarget.simplifiedMainland,
      ConvertTarget.simplifiedMainland,
    ]);
    expect(sourceA.contentCalls, 1);
    expect(sourceB.contentCalls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('换源字数遵循当前书的阅读转换覆盖', (tester) async {
    final entry = await shelvedBook();
    sourceB.hits.add(candidate('https://b.test', '1', name, author));
    sourceB.titles.addAll(const ['第一章', '第二章', '第三章']);
    sourceB.chapterBody = '台AD';
    await store.putReplaceRule(
      ReplaceRulesCompanion.insert(
        id: 'source-b-content-rule',
        name: '乙源正文规则',
        pattern: 'AD',
        replacement: const Value('X'),
        scope: const Value('https://b.test'),
        isRegex: const Value(false),
      ),
    );
    await ReaderScriptSetting.putGlobal(store, ReaderScriptChoice.simplified);
    await ReaderScriptSetting.putBook(store, entry.id, ReaderScriptChoice.none);
    final targets = <ConvertTarget>[];

    await pumpSwitchEntry(
      tester,
      entry,
      convert: (text, target) {
        targets.add(target);
        return text.replaceAll('台', 'tai');
      },
    );
    await tester.tap(find.byKey(const ValueKey('precise-load-word-count')));
    await tester.pumpAndSettle();

    await showHit(tester, 'https://b.test', 'https://b.test/book/1');
    expect(find.text('[3] 第三章\n字数：4'), findsOneWidget);
    expect(targets, isEmpty, reason: '当前书的 none 覆盖全局简化转换');
    expect((await store.replaceRules()).single.isEnabled, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('加载字数开关跨页面重开仍然有效', (tester) async {
    sourceA.hits.add(candidate('https://a.test', '1', name, author));
    sourceA.titles.addAll(const ['第一章', '第二章', '第三章']);

    await pumpEntry(tester);
    await tester.tap(find.byKey(const ValueKey('precise-load-word-count')));
    await tester.pumpAndSettle();
    expect(await store.setting('changeSourceLoadWordCount'), '1');
    expect(sourceA.contentCalls, 1);
    // 没有换源的入口就没有阅读进度，冻结取目录的最后一章（chapters.lastIndex）
    await showHit(tester, 'https://a.test', 'https://a.test/book/1');
    expect(find.text('[3] 第三章\n字数：5'), findsOneWidget);

    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    sourceA.detailsCalls = 0;
    await pumpEntry(tester);

    expect(
      tester
          .widget<Checkbox>(
            find.byKey(const ValueKey('precise-load-word-count')),
          )
          .value,
      isTrue,
    );
    // 重开的页面已经把开关读回来了，按冻结的链自己补上字数
    expect(sourceA.detailsCalls, 1);
    expect(sourceA.contentCalls, 2);
    await showHit(tester, 'https://a.test', 'https://a.test/book/1');
    expect(find.text('[3] 第三章\n字数：5'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('加载字数关掉后可选行隐藏，也不再多发请求', (tester) async {
    final entry = await shelvedBook();
    sourceB.hits.add(candidate('https://b.test', '1', name, author));
    sourceB.titles.addAll(const ['第一章', '第二章', '第三章']);

    await pumpSwitchEntry(tester, entry);
    await tester.tap(find.byKey(const ValueKey('precise-load-word-count')));
    await tester.pumpAndSettle();
    expect(sourceB.contentCalls, 1);

    await tester.tap(find.byKey(const ValueKey('precise-load-word-count')));
    await tester.pumpAndSettle();

    expect(await store.setting('changeSourceLoadWordCount'), '');
    expect(sourceB.contentCalls, 1, reason: '关掉不再发请求');
    expect(find.textContaining('响应时间：'), findsNothing);
    expect(find.textContaining('字数：'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('取正文失败时仍给冻结的获取字数失败行', (tester) async {
    final entry = await shelvedBook();
    sourceB.hits.add(candidate('https://b.test', '1', name, author));
    sourceB.titles.addAll(const ['第一章', '第二章', '第三章']);
    sourceB.contentFailure = StateError('正文分页读取失败');

    await pumpSwitchEntry(tester, entry);
    await tester.tap(find.byKey(const ValueKey('precise-load-word-count')));
    await tester.pumpAndSettle();

    await showHit(tester, 'https://b.test', 'https://b.test/book/1');
    expect(find.textContaining('[3] 第三章\n获取字数失败：'), findsOneWidget);
    expect(find.textContaining('响应时间：'), findsOneWidget);
    // 候选仍在列表里：字数取不到不改变收录
    expect(
      find.byKey(
        const ValueKey('precise-hit-https://b.test-https://b.test/book/1'),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('换源：行上的评分控件只在换源模式出现（当前行只有一对）', (tester) async {
    final entry = await shelvedBook();
    sourceA.hits.add(candidate('https://a.test', '1', name, author));

    await pumpSwitchEntry(tester, entry);

    expect(scoreControls, findsNWidgets(2), reason: '一行一对正/负，冻结的 ivGood/ivBad');
    expect(
      find.byKey(
        const ValueKey(
          'precise-score-good-https://a.test-https://a.test/book/1',
        ),
      ),
      findsOneWidget,
    );
    // 行里的约束就是产品的约束（setUp 钉的平台）：ListTile 给 leading 的上限是 48，
    // 评分列必须落在里面（溢出由框架当错误上报），而每个点击区不得低于框架自己的
    // 最小值（48 减紧凑密度 8 = 40，不是这里自己缩出来的）。
    expect(tester.takeException(), isNull, reason: '评分列不得溢出');
    for (final side in const ['good', 'bad']) {
      final size = tester.getSize(
        find.byKey(
          ValueKey('precise-score-$side-https://a.test-https://a.test/book/1'),
        ),
      );
      expect(size.height, greaterThanOrEqualTo(40.0));
      expect(size.width, greaterThanOrEqualTo(40.0));
    }
  });

  testWidgets('普通搜索入口的行上没有评分控件', (tester) async {
    sourceA.hits.add(candidate('https://a.test', '1', name, author));

    await pumpEntry(tester);

    expect(scoreControls, findsNothing, reason: '没有换源对象，也就没有可评的源');
    expect(find.text(name), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('换源：给后面的候选点赞后它按源分升到前面，不重搜也不丢字段', (tester) async {
    tallSurface(tester);
    final entry = await shelvedBook();
    sourceB.hits.add(candidate('https://b.test', '1', name, '别人的作者'));
    sourceC.hits.add(candidate('https://c.test', '1', name, '别人的作者'));

    await pumpSwitchEntry(tester, entry);
    expect(listedHits(tester), [
      'precise-hit-https://b.test-https://b.test/book/1',
      'precise-hit-https://c.test-https://c.test/book/1',
    ], reason: '初始是冻结的源序');

    await tester.tap(
      find.byKey(
        const ValueKey(
          'precise-score-good-https://c.test-https://c.test/book/1',
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(listedHits(tester), [
      'precise-hit-https://c.test-https://c.test/book/1',
      'precise-hit-https://b.test-https://b.test/book/1',
    ], reason: '源分 1 > 0，源序在后的候选升到前面');
    expect(
      await store.setting(bookScoreKey('https://c.test', name, '别人的作者')),
      '1',
    );
    expect(await store.setting('https://c.test'), '1');
    expect(sourceB.searchCalls, 1, reason: '重排不重搜');
    expect(sourceC.searchCalls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('换源：书分相同时按源分降序（SourceConfig 的源分是各本书分之和）', (tester) async {
    tallSurface(tester);
    final entry = await shelvedBook();
    // 冻结按 (origin, name, author) 给书计分，所以同一源的两本书要有不同的作者才是
    // 两行分数（同书名同作者是同一个键）。
    sourceB.hits.addAll([
      candidate('https://b.test', '1', name, '甲作者'),
      candidate('https://b.test', '2', name, '乙作者'),
    ]);
    sourceC.hits.add(candidate('https://c.test', '1', name, '别人的作者'));

    await pumpSwitchEntry(tester, entry);
    expect(listedHits(tester), [
      'precise-hit-https://b.test-https://b.test/book/1',
      'precise-hit-https://b.test-https://b.test/book/2',
      'precise-hit-https://c.test-https://c.test/book/1',
    ]);

    // 乙源 一本赞、一本踩：书分 +1/-1，源分回到 0；丙源 一本赞：源分 1。
    for (final key in const [
      'precise-score-good-https://b.test-https://b.test/book/1',
      'precise-score-bad-https://b.test-https://b.test/book/2',
      'precise-score-good-https://c.test-https://c.test/book/1',
    ]) {
      await tester.tap(find.byKey(ValueKey(key)));
      await tester.pumpAndSettle();
    }

    expect(
      await store.setting(bookScoreKey('https://b.test', name, '甲作者')),
      '1',
    );
    expect(
      await store.setting(bookScoreKey('https://b.test', name, '乙作者')),
      '-1',
    );
    expect(await store.setting('https://b.test'), '0');
    expect(await store.setting('https://c.test'), '1');
    expect(listedHits(tester), [
      'precise-hit-https://c.test-https://c.test/book/1',
      'precise-hit-https://b.test-https://b.test/book/1',
      'precise-hit-https://b.test-https://b.test/book/2',
    ], reason: '书分 1 的两本先比源分（丙源 1 > 乙源 0），书分 -1 的排最后');
    expect(tester.takeException(), isNull);
  });

  testWidgets('换源：书分与源分都相同时回到源序（冻结的稳定排序）', (tester) async {
    tallSurface(tester);
    final entry = await shelvedBook();
    sourceB.hits.add(candidate('https://b.test', '1', name, '别人的作者'));
    sourceC.hits.add(candidate('https://c.test', '1', name, '别人的作者'));

    await pumpSwitchEntry(tester, entry);
    await tester.tap(
      find.byKey(
        const ValueKey(
          'precise-score-good-https://c.test-https://c.test/book/1',
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(
        const ValueKey(
          'precise-score-good-https://b.test-https://b.test/book/1',
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(listedHits(tester), [
      'precise-hit-https://b.test-https://b.test/book/1',
      'precise-hit-https://c.test-https://c.test/book/1',
    ], reason: '两边都是书分 1、源分 1，回落到源序');
    expect(tester.takeException(), isNull);
  });

  testWidgets('换源：评分是冻结的三态值（再点已选方向回到中性）', (tester) async {
    final entry = await shelvedBook();
    sourceB.hits.add(candidate('https://b.test', '1', name, '别人的作者'));

    await pumpSwitchEntry(tester, entry);

    final good = find.byKey(
      const ValueKey('precise-score-good-https://b.test-https://b.test/book/1'),
    );
    final bad = find.byKey(
      const ValueKey('precise-score-bad-https://b.test-https://b.test/book/1'),
    );
    Future<int> stored() async => int.parse(
      (await store.setting(bookScoreKey('https://b.test', name, '别人的作者'))) ??
          '0',
    );
    Future<String?> sourceScore() => store.setting('https://b.test');

    await tester.tap(good);
    await tester.pumpAndSettle();
    expect(await stored(), 1);
    expect(await sourceScore(), '1');

    await tester.tap(good);
    await tester.pumpAndSettle();
    expect(await stored(), 0, reason: '再点已选的正方向回到中性');
    expect(await sourceScore(), '0');

    await tester.tap(bad);
    await tester.pumpAndSettle();
    expect(await stored(), -1);
    expect(await sourceScore(), '-1');

    await tester.tap(bad);
    await tester.pumpAndSettle();
    expect(await stored(), 0, reason: '再点已选的负方向也回到中性');

    await tester.tap(good);
    await tester.pumpAndSettle();
    expect(await stored(), 1, reason: '从 0 再点正方向是 1');
    expect(tester.takeException(), isNull);
  });

  testWidgets('书分键对包含分隔符的源地址和作者仍无歧义', (tester) async {
    tallSurface(tester);
    const originB = 'https://a.test/?x=';
    final originA = 'https://a.test/?x=|$name';
    const firstAuthor = '作者';
    final secondAuthor = '$name|作者';

    await store.close();
    store = SpaceStore(SpaceDatabase(NativeDatabase.memory()));
    shelf = ShelfService(store);
    sourceA = FakeSource({
      'bookSourceUrl': originA,
      'bookSourceName': '甲源',
      'customOrder': 0,
    });
    sourceB = FakeSource({
      'bookSourceUrl': originB,
      'bookSourceName': '乙源',
      'customOrder': 1,
    });
    sourceC = FakeSource({
      'bookSourceUrl': 'https://c.test',
      'bookSourceName': '丙源',
    });
    byRef = {originA: sourceA, originB: sourceB};
    await store.putSourceJson(sourceA.source);
    await store.putSourceJson(sourceB.source);
    sourceA.hits.addAll([
      HtmlBook(
        url: Uri.parse('https://books.test/a1'),
        title: name,
        author: firstAuthor,
      ),
      HtmlBook(
        url: Uri.parse('https://books.test/a2'),
        title: name,
        author: author,
      ),
    ]);
    sourceB.hits.addAll([
      HtmlBook(
        url: Uri.parse('https://books.test/b1'),
        title: name,
        author: secondAuthor,
      ),
      HtmlBook(
        url: Uri.parse('https://books.test/b2'),
        title: name,
        author: author,
      ),
    ]);

    final legacyKeyA = 'bookScore:$originA|$name|$firstAuthor';
    final legacyKeyB = 'bookScore:$originB|$name|$secondAuthor';
    expect(legacyKeyA, legacyKeyB, reason: '复现旧分隔符拼接的真实键碰撞');
    final keyA = bookScoreKey(originA, name, firstAuthor);
    final keyB = bookScoreKey(originB, name, secondAuthor);
    expect(keyA, isNot(keyB));
    await store.putSetting(keyA, '-1');
    await store.putSetting(keyB, '1');

    await pumpEntry(tester);

    final rows = listedHits(tester);
    final firstCandidate = 'precise-hit-$originA-https://books.test/a1';
    final secondCandidate = 'precise-hit-$originB-https://books.test/b1';
    expect(rows, containsAll([firstCandidate, secondCandidate]));
    expect(
      rows.indexOf(secondCandidate),
      lessThan(rows.indexOf(firstCandidate)),
      reason: '第二本的 +1 分应压过第一本的 -1 分',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('换源：字数模式按冻结的比较器排序，关掉开关恢复基础序且不多请求', (tester) async {
    tallSurface(tester);
    final entry = await shelvedBook();
    sourceB.chapterBody = '短' * 500;
    sourceC.chapterBody = '长' * 1200;
    sourceB.hits.add(candidate('https://b.test', '1', name, '别人的作者'));
    sourceC.hits.add(candidate('https://c.test', '1', name, '别人的作者'));
    for (final fake in [sourceB, sourceC]) {
      fake.titles.addAll(const ['第一章', '第二章', '第三章']);
    }

    await pumpSwitchEntry(tester, entry);
    expect(listedHits(tester), [
      'precise-hit-https://b.test-https://b.test/book/1',
      'precise-hit-https://c.test-https://c.test/book/1',
    ], reason: '基础序是冻结的源序');

    await tester.tap(find.byKey(const ValueKey('precise-load-word-count')));
    await tester.pumpAndSettle();

    expect(listedHits(tester), [
      'precise-hit-https://c.test-https://c.test/book/1',
      'precise-hit-https://b.test-https://b.test/book/1',
    ], reason: '丙源正文 1200 > 1000，字数模式排到前面');
    expect(find.text('[3] 第三章\n字数：1202'), findsOneWidget);
    expect(sourceB.contentCalls, 1);
    expect(sourceC.contentCalls, 1);

    await tester.tap(find.byKey(const ValueKey('precise-load-word-count')));
    await tester.pumpAndSettle();

    expect(listedHits(tester), [
      'precise-hit-https://b.test-https://b.test/book/1',
      'precise-hit-https://c.test-https://c.test/book/1',
    ], reason: '关掉开关回到基础序');
    expect(sourceB.contentCalls, 1, reason: '关掉不再发请求');
    expect(sourceC.contentCalls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('换源：改分重排是冻结的先后（书分在字数模式之前），已取字段不丢', (tester) async {
    tallSurface(tester);
    final entry = await shelvedBook();
    sourceB.chapterBody = '短' * 500;
    sourceC.chapterBody = '长' * 1200;
    sourceB.hits.add(candidate('https://b.test', '1', name, '别人的作者'));
    sourceC.hits.add(candidate('https://c.test', '1', name, '别人的作者'));
    for (final fake in [sourceB, sourceC]) {
      fake.titles.addAll(const ['第一章', '第二章', '第三章']);
    }

    await pumpSwitchEntry(tester, entry);
    await tester.tap(find.byKey(const ValueKey('precise-load-word-count')));
    await tester.pumpAndSettle();
    expect(listedHits(tester).first, contains('c.test'));

    await tester.tap(
      find.byKey(
        const ValueKey(
          'precise-score-good-https://b.test-https://b.test/book/1',
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      listedHits(tester).first,
      'precise-hit-https://b.test-https://b.test/book/1',
      reason: '冻结的书分在最前，压过字数模式的次序',
    );
    expect(find.text('[3] 第三章\n字数：502'), findsOneWidget, reason: '已取的字数行不丢');
    expect(find.textContaining('响应时间：'), findsNWidgets(2));
    expect(sourceB.contentCalls, 1, reason: '重排不重取正文');
    expect(sourceC.contentCalls, 1);
    expect(sourceB.searchCalls, 1, reason: '重排不重搜');
    expect(tester.takeException(), isNull);
  });

  testWidgets('换源：源分是同一源各本书分变化量的累计，取消评分只减掉自己那一份', (tester) async {
    tallSurface(tester);
    final entry = await shelvedBook();
    sourceB.hits.addAll([
      candidate('https://b.test', '1', name, '甲作者'),
      candidate('https://b.test', '2', name, '乙作者'),
    ]);

    await pumpSwitchEntry(tester, entry);
    final first = find.byKey(
      const ValueKey('precise-score-good-https://b.test-https://b.test/book/1'),
    );
    final second = find.byKey(
      const ValueKey('precise-score-good-https://b.test-https://b.test/book/2'),
    );

    await tester.tap(first);
    await tester.pumpAndSettle();
    expect(await store.setting('https://b.test'), '1', reason: '第一次 +1');

    await tester.tap(second);
    await tester.pumpAndSettle();
    expect(
      await store.setting(bookScoreKey('https://b.test', name, '甲作者')),
      '1',
    );
    expect(
      await store.setting(bookScoreKey('https://b.test', name, '乙作者')),
      '1',
    );
    expect(await store.setting('https://b.test'), '2', reason: '两次增量的和');

    // 取消第一本的评分：只减掉它自己的增量，第二本的书分与源的累计都不动。
    await tester.tap(first);
    await tester.pumpAndSettle();
    expect(
      await store.setting(bookScoreKey('https://b.test', name, '甲作者')),
      '0',
    );
    expect(
      await store.setting(bookScoreKey('https://b.test', name, '乙作者')),
      '1',
    );
    expect(await store.setting('https://b.test'), '1');
    expect(tester.takeException(), isNull);
  });

  testWidgets('换源：已存的分数在下一个页面上照样决定顺序', (tester) async {
    tallSurface(tester);
    await store.putSetting(bookScoreKey('https://c.test', name, '别人的作者'), '1');
    await store.putSetting('https://c.test', '1');
    sourceB.hits.add(candidate('https://b.test', '1', name, '别人的作者'));
    sourceC.hits.add(candidate('https://c.test', '1', name, '别人的作者'));

    await pumpEntry(tester);

    expect(listedHits(tester), [
      'precise-hit-https://c.test-https://c.test/book/1',
      'precise-hit-https://b.test-https://b.test/book/1',
    ], reason: '设置表里的分数一开页就生效，普通入口也一样');
    expect(tester.takeException(), isNull);
  });

  test('第一个精确命中的书源之后的书源不再被搜索', () async {
    sourceA.hits.add(candidate('https://a.test', '1', name, author));
    sourceB.hits.add(candidate('https://b.test', '1', name, author));

    final search = PreciseSearch(
      name: name,
      author: author,
      openPipeline: (source) => open(source.data),
    );
    final hit = await search.firstExact([
      for (final fake in byRef.values)
        ImportedBookSource(
          id: '${fake.source['bookSourceUrl']}',
          data: fake.source,
        ),
    ]);

    expect(hit!.sourceRef, 'https://a.test');
    expect(sourceA.searchCalls, 1);
    expect(sourceB.searchCalls, 0, reason: '冻结的 preciseSearch 在第一个命中处返回');
    expect(sourceC.searchCalls, 0);
  });

  test('没有任何书源精确命中时 preciseSearch 给出空结果', () async {
    sourceA.hits.add(candidate('https://a.test', '1', name, '别人的作者'));

    final search = PreciseSearch(
      name: name,
      author: author,
      openPipeline: (source) => open(source.data),
    );
    final hit = await search.firstExact([
      ImportedBookSource(
        id: '${sourceA.source['bookSourceUrl']}',
        data: sourceA.source,
      ),
    ]);

    expect(hit, isNull);
  });

  /// The walk's own rows (#108) drive timed scripted pipelines: this file's
  /// transport is a scripted pipeline, because the native rule adapter cannot
  /// load in a widget test and a real loopback site cannot be searched without
  /// it. What the timings pin is the walk's own shape, not a site's speed.
  List<FakeSource> timedSources(List<Duration> delays) => [
    for (var i = 0; i < delays.length; i++)
      FakeSource({
        'bookSourceUrl': 'https://t$i.test',
        'bookSourceName': '源$i',
      }, delay: delays[i]),
  ];

  BookSourcePipeline Function(ImportedBookSource) timedOpen(
    List<FakeSource> fakes,
    WalkWatch watch,
  ) {
    final byUrl = {
      for (final fake in fakes) '${fake.source['bookSourceUrl']}': fake,
    };
    return (source) => TimedPipeline(byUrl[source.id]!, watch);
  }

  test('并发上界：9 个书源、最慢的排在最前，耗时由并发而不是 N×最慢决定', () async {
    final watch = WalkWatch();
    // Slowest first, so a sequential walk would take their sum — 900 ms — while
    // three at a time take three rounds of it.
    final fakes = timedSources([
      for (var i = 0; i < 9; i++) Duration(milliseconds: 120 - i * 5),
    ]);
    final search = PreciseSearch(
      name: name,
      author: author,
      openPipeline: timedOpen(fakes, watch),
      // The frozen's own bound, made small so the row walks nine sources.
      concurrency: 3,
    );

    final arrived = <PreciseSearchOutcome>[];
    var startedAtFirstAnswer = -1;
    final stopwatch = Stopwatch()..start();
    await for (final outcome in search.searchAll([
      for (final fake in fakes) imported(fake),
    ])) {
      if (arrived.isEmpty) startedAtFirstAnswer = watch.started;
      arrived.add(outcome);
    }
    stopwatch.stop();

    expect(arrived, hasLength(9));
    expect(watch.maxInFlight, 3, reason: '一次只有三个书源在飞');
    expect(
      startedAtFirstAnswer,
      lessThan(9),
      reason: '第一条结果在走查结束之前就到了：还有书源没有开始',
    );
    expect(
      stopwatch.elapsed,
      lessThan(const Duration(milliseconds: 600)),
      reason: '串行会是 900ms（九个书源耗时之和）',
    );
  });

  test('取消订阅：不再问后面的书源，且等三个在飞的书源结束后才完成', () async {
    final watch = WalkWatch();
    final fakes = timedSources([
      for (var i = 0; i < 6; i++) const Duration(milliseconds: 150),
    ]);
    final byUrl = {
      for (final fake in fakes) '${fake.source['bookSourceUrl']}': fake,
    };
    final created = <TimedPipeline>[];
    final search = PreciseSearch(
      name: name,
      author: author,
      openPipeline: (source) {
        final pipeline = TimedPipeline(byUrl[source.id]!, watch);
        created.add(pipeline);
        return pipeline;
      },
      concurrency: 3,
    );

    final received = <PreciseSearchOutcome>[];
    final answers = search
        .searchAll([for (final fake in fakes) imported(fake)])
        .listen(received.add);
    for (var i = 0; i < 100 && watch.started < 3; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    expect(watch.started, 3, reason: '一次三个书源在飞');
    expect(watch.inFlight, 3);

    await answers.cancel();

    expect(watch.started, 3, reason: '取消后不再问后面的书源');
    expect(watch.inFlight, 0);
    expect(watch.completed, 3, reason: '取消要等在飞的书源结束，调用方拿到它时它们已经结束');
    expect(received, isEmpty);
    expect(created, hasLength(3));
    expect(
      created.every((pipeline) => pipeline.cancelled),
      isTrue,
      reason: '在飞的分析被取消',
    );
    expect(
      [for (final fake in fakes.take(3)) fake.cancelledDuringSearch],
      everyElement(isTrue),
      reason: '取消时这三个书源的搜索还在飞，走查已经把它们停了',
    );
  });

  test('一个书源超过限时：记为失败，请求停下，位置让给下一个书源', () async {
    final held = Completer<void>();
    final hanging = FakeSource({
      'bookSourceUrl': 'https://hang.test',
      'bookSourceName': '挂源',
    })..gate = held;
    final answering = FakeSource(
      {'bookSourceUrl': 'https://ok.test', 'bookSourceName': '好源'},
      hits: [candidate('https://ok.test', '1', name, author)],
    );
    final watch = WalkWatch();
    final fakes = [hanging, answering];
    final byUrl = {
      for (final fake in fakes) '${fake.source['bookSourceUrl']}': fake,
    };
    TimedPipeline? hangingPipeline;
    final search = PreciseSearch(
      name: name,
      author: author,
      openPipeline: (source) {
        final pipeline = TimedPipeline(byUrl[source.id]!, watch);
        if (source.id == 'https://hang.test') {
          hangingPipeline = pipeline;
        }
        return pipeline;
      },
      concurrency: 1,
      // The frozen's own per-source budget, made short enough to wait for: the
      // dialog bounds one source at 60000L (`ChangeBookSourceViewModel.kt:237-243`).
      sourceTimeout: const Duration(milliseconds: 50),
    );

    final outcomes = <PreciseSearchOutcome>[];
    bool? stoppedWhenTimedOut;
    final stopwatch = Stopwatch()..start();
    final answers = search
        .searchAll([for (final fake in fakes) imported(fake)])
        .listen((outcome) {
          outcomes.add(outcome);
          if (outcome.failure != null) {
            // Read while the walk is still running: 好源 has not answered yet,
            // so nothing has closed the run's pipelines at this point.
            stoppedWhenTimedOut = hangingPipeline!.cancelled;
          }
        });
    await answers.asFuture<void>();
    stopwatch.stop();

    expect(outcomes, hasLength(2));
    expect(outcomes.first.sourceRef, 'https://hang.test');
    expect(outcomes.first.failure, contains('书源搜索超时'));
    expect(outcomes.first.hits, isEmpty);
    expect(outcomes.last.sourceRef, 'https://ok.test', reason: '限时后位置让给下一个书源');
    expect(outcomes.last.hits.single.book.title, name);
    expect(
      stoppedWhenTimedOut,
      isTrue,
      reason: '限时一到这本书源的请求就停了（冻结的 withTimeout 一样取消调用）',
    );
    expect(stopwatch.elapsed, greaterThan(const Duration(milliseconds: 50)));
    expect(
      stopwatch.elapsed,
      lessThan(const Duration(milliseconds: 1000)),
      reason: '一个挂住的书源不把走查拖在它身上',
    );

    // The abandoned search settles after the walk is over and must not touch a
    // closed stream.
    held.complete();
    await Future<void>.delayed(Duration.zero);
    expect(outcomes, hasLength(2));
  });

  testWidgets('走查还在进行时命中就上屏，进度行说出已经走过多少书源', (tester) async {
    // All three sources are held, so this row can look at the page while the
    // walk is still running: the bound must be visible before anyone answers,
    // the candidates must appear as their sources answer, and the run must
    // still be running when they do.
    sourceA.gate = Completer<void>();
    sourceB.gate = Completer<void>();
    sourceC.gate = Completer<void>();
    sourceB.hits.add(candidate('https://b.test', '1', name, author));
    sourceC.hits.add(candidate('https://c.test', '1', name, author));

    await tester.pumpWidget(
      localizedApp(
        theme: testProductTheme,
        home: PreciseSearchPage(
          service: shelf,
          initialName: name,
          initialAuthor: author,
          openPipeline: open,
        ),
      ),
    );
    for (var i = 0; i < 40 && sourceC.searchCalls == 0; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    await tester.pump();
    expect(sourceC.searchCalls, 1, reason: '三个书源一起开始');
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('precise-status'))).data,
      '正在搜索 3 个书源',
      reason: '还没人回答时也看得见这一次走查多少书源',
    );

    // 乙源 and 丙源 answer while 甲源 stays held.
    sourceB.gate!.complete();
    sourceC.gate!.complete();
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }

    expect(
      find.textContaining('· 精确匹配'),
      findsNWidgets(2),
      reason: '走查还在跑，命中已经在页面上',
    );
    expect(
      find.byType(LinearProgressIndicator),
      findsOneWidget,
      reason: '走查还没结束',
    );
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('precise-status'))).data,
      '结果 2, 当前进度 2 / 3: 丙源',
      reason: '冻结换源对话框自己的进度行',
    );

    sourceA.gate!.complete();
    await tester.pumpAndSettle();
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('precise-status'))).data,
      '候选 2 本，其中精确匹配 2 本',
    );
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('先回答的书源不插队：候选还是按书源顺序列', (tester) async {
    // 甲源 answers last, 乙源 first — the walk streams in completion order, and
    // the list must still be the sources' own order.
    sourceA.gate = Completer<void>();
    sourceA.hits.add(candidate('https://a.test', '1', name, author));
    sourceB.hits.add(candidate('https://b.test', '1', name, author));

    await tester.pumpWidget(
      localizedApp(
        theme: testProductTheme,
        home: PreciseSearchPage(
          service: shelf,
          initialName: name,
          initialAuthor: author,
          openPipeline: open,
        ),
      ),
    );
    for (var i = 0; i < 40 && sourceB.searchCalls == 0; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    final fromA = find.byKey(
      const ValueKey('precise-hit-https://a.test-https://a.test/book/1'),
    );
    final fromB = find.byKey(
      const ValueKey('precise-hit-https://b.test-https://b.test/book/1'),
    );
    expect(fromB, findsOneWidget, reason: '乙源先回答，先上屏');
    expect(fromA, findsNothing);

    sourceA.gate!.complete();
    await tester.pumpAndSettle();

    expect(fromA, findsOneWidget);
    expect(
      tester.getTopLeft(fromA).dy,
      lessThan(tester.getTopLeft(fromB).dy),
      reason: '甲源后回答，但排在乙源前面',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('几百本候选只构建可见的几行', (tester) async {
    // #86's lesson: a run over thousands of sources can admit hundreds of
    // candidates, and building every one of them on every answer is what makes
    // such a page unusable. 300 rows make "the rows on screen" and "all of
    // them" unmistakable.
    for (var i = 0; i < 300; i++) {
      sourceA.hits.add(candidate('https://a.test', '$i', name, '别人的作者'));
    }

    await pumpEntry(tester);

    expect(find.textContaining('候选 300 本'), findsOneWidget);
    expect(
      find.byType(Card).evaluate().length,
      lessThan(40),
      reason: '300 行里只有可见的几十行被构建',
    );
    final last = find.byKey(
      const ValueKey('precise-hit-https://a.test-https://a.test/book/299'),
    );
    expect(last, findsNothing, reason: '视口之外的行根本没有建');

    await tester.scrollUntilVisible(
      last,
      600,
      maxScrolls: 60,
      scrollable: verticalList,
    );
    expect(last, findsOneWidget);
    expect(
      find.byType(Card).evaluate().length,
      lessThan(40),
      reason: '滚到末尾也一样',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('几百个书源只构建可见的书源筛选项', (tester) async {
    // Source rows must have the same viewport-backed construction as the
    // candidate rows: the last of 300 extra sources is not built at first.
    await moreSources(300);

    await tester.pumpWidget(
      localizedApp(
        theme: testProductTheme,
        home: PreciseSearchPage(service: shelf),
      ),
    );
    await tester.pumpAndSettle();
    await openPicker(tester);

    expect(
      find.byType(ListTile).evaluate().length,
      lessThan(40),
      reason: '303 个书源里只有可见的几十个筛选项被构建',
    );
    final last = find.byKey(const ValueKey('precise-source-https://s299.test'));
    expect(last, findsNothing, reason: '视口之外的书源筛选项根本没有建');

    await tester.scrollUntilVisible(
      last,
      600,
      maxScrolls: 60,
      scrollable: verticalList,
    );
    expect(last, findsOneWidget);
    expect(
      find.byType(ListTile).evaluate().length,
      lessThan(60),
      reason: '滚到末尾也只构建视口和缓存附近的书源筛选项',
    );
    expect(tester.takeException(), isNull);
  });

  group('formatSearchBookName / formatSearchBookAuthor', () {
    test('去掉搜索页写在书名里的作者与作者字段的前后缀', () {
      expect(formatSearchBookName('凡人修仙传 作者 忘语'), '凡人修仙传');
      expect(formatSearchBookName('凡人修仙传 忘语 著'), '凡人修仙传');
      expect(formatSearchBookName(' 凡人修仙传 '), '凡人修仙传');
      expect(formatSearchBookAuthor('作者：忘语'), '忘语');
      expect(formatSearchBookAuthor('忘语 著'), '忘语');
      expect(formatSearchBookAuthor('忘语著'), '忘语著', reason: '冻结的规则要求空格');
    });
  });
}
