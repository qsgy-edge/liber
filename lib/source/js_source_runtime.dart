import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fjs/fjs.dart';

import '../domain/contracts.dart';
import '../local/text_engine.dart';
import 'book_source_webview_adapter.dart';
import 'http_source_transport.dart' show sourceDefaultUserAgent;
import 'native_library.dart';
import 'source_font_cache.dart';
import 'source_host_dispatcher.dart';
import 'source_host_state.dart';
import 'source_http_uri.dart';
import 'source_hatch.dart';
import 'source_login.dart';
import 'source_url_rules.dart';
import 'source_stage_diagnostic.dart';

typedef SourceHostCall =
    Future<Object?> Function(
      String method,
      Object? payload,
      SourceCancellation cancellation,
    );

/// One hatch's park step: asks the Rust deadline clock to suspend one
/// execution's deadline for as long as the user works, or to release it and
/// give the parked budget back. `false` means the execution is gone.
typedef SourceDeadlinePark = Future<bool> Function(BigInt executionId);

/// The four frozen `AnalyzeRule` members a rule reaches through `java`
/// (`AnalyzeRule.kt:159,246,252,259,328,363`): one rule read against the
/// analysis's content object.
enum SourceRuleForm { string, stringList, element, elements }

/// One `@js:`/`<js>` segment of a rule a member asked for: the value the
/// previous segment produced is bound as `result`, exactly as the frozen
/// `AnalyzeRule.evalJS(rule, result)` does (`AnalyzeRule.kt:749-768`).
typedef SourceRuleScript =
    Future<Object?> Function(String script, Object? result);

/// One `java.getString`/`getStringList`/`getElement`/`getElements` call, as the
/// pipeline that owns the running analysis reads it.
class SourceRuleRead {
  const SourceRuleRead({
    required this.member,
    required this.form,
    required this.rule,
    required this.content,
    required this.analysisContent,
    required this.evaluateScript,
  });

  /// The member that asked (`java.getString`), as its refusal names it.
  final String member;
  final SourceRuleForm form;

  /// The nonempty rule text; the façade handles empty rules before this read.
  /// Its retained null/omitted getElements guard is a documented frozen mismatch.
  final String rule;

  /// The content object the rule is evaluated against: the analysis's own
  /// content, or the argument the source passed.
  final Object? content;

  /// The analysis instance's original `src`, distinct from an explicit read
  /// target and any intermediate result. Null is preserved as actual null.
  final Object? analysisContent;

  final SourceRuleScript evaluateScript;
}

/// One rule evaluated by the pipeline that owns the analysis: the frozen
/// `AnalyzeRule.getString` and its three siblings *are* that pipeline's rule
/// evaluator, so the host member calls into it instead of starting a second
/// engine (ADR 0012's "three edits" seam).
typedef SourceRuleEvaluator = Future<Object?> Function(SourceRuleRead read);

/// Read-only operations over the product's HTML tree: selection count,
/// text/serialization extraction and a distinct raw attribute read.
enum SourceDomOp { count, extract, attribute }

/// A selection step uses the preceding Elements job's final vector.
typedef SourceDomSelectionStep = ({
  String rule,
  int? parentIndex,
  bool cssSelect,
});

/// Decodes the existing node descriptor at its untrusted input boundary.
/// An empty path is the document façade; legacy __rule is one selection step.
List<SourceDomSelectionStep> sourceDomSelectionOf(Map descriptor) {
  if (!descriptor.containsKey('__selection')) {
    final rule = descriptor['__rule'];
    if (rule != null && rule is! String) {
      throw const SourceScriptError(
        'host-input',
        'invalid HTML selection rule',
      );
    }
    return rule == null
        ? const []
        : [(rule: rule as String, parentIndex: null, cssSelect: false)];
  }
  final selection = descriptor['__selection'];
  if (selection is! List) {
    throw const SourceScriptError('host-input', 'invalid HTML selection path');
  }
  final steps = <SourceDomSelectionStep>[];
  for (final step in selection) {
    if (step is! Map || step['rule'] is! String) {
      throw const SourceScriptError(
        'host-input',
        'invalid HTML selection step',
      );
    }
    final index = step['parentIndex'];
    if (index != null &&
        (index is! int || index < 0 || index > 0x7fffffff || steps.isEmpty)) {
      throw const SourceScriptError('host-input', 'invalid HTML parentIndex');
    }
    final cssSelect = step.containsKey('cssSelect') ? step['cssSelect'] : false;
    if (cssSelect is! bool) {
      throw const SourceScriptError('host-input', 'invalid HTML cssSelect');
    }
    steps.add((
      rule: step['rule'] as String,
      parentIndex: index as int?,
      cssSelect: cssSelect,
    ));
  }
  return steps;
}

/// One node-façade call against its original document and ordered selection.
class SourceDomRead {
  const SourceDomRead({
    required this.op,
    required this.html,
    required this.selection,
    required this.extract,
  });

  final SourceDomOp op;
  final String html;
  final List<SourceDomSelectionStep> selection;
  final String extract;
}

/// One node-façade read by the pipeline that owns the analysis. Like
/// [SourceRuleEvaluator] it is that pipeline's own adapter call (the Rust HTML
/// adapter, ADR 0008), not a second HTML parser, so a pipeline with no HTML
/// tree leaves it null and the façade refuses by name.
typedef SourceDomEvaluator = Future<Object?> Function(SourceDomRead read);

/// The minimal node façade's member list (#100): `Jsoup.parse` and the node
/// operations the measured used set reaches. The host-surface gate and the
/// façade's own rows read this list, so a method cannot appear silently; a name
/// outside it refuses by name. The frozen call sites are `Jsoup.parse`
/// (`AnalyzeByJSoup.kt:37`), `Element.select` (`:101`), `Elements.select`,
/// `Element.selectFirst` (jsoup 1.16.2 `Element.selectFirst`) and `Element.attr`
/// / `Element.text`.
const sourceDomMembers = <String>[
  'parse',
  'select',
  'selectFirst',
  'attr',
  'text',
];

/// One stage response as the pipeline reads it and as a source's `loginCheckJs`
/// sees it.
///
/// It is the frozen `StrResponse` (`help/http/StrResponse.kt`): the body the
/// stage's rules parse, the URL the request resolved to, and — for a script
/// that reads them — the status and headers. [toJson] is the same response as
/// the JavaScript boundary carries it, and the shape the check script's
/// `result.body()`/`result.url()`/`result.headers()` accessors read.
class SourceStageResponse {
  const SourceStageResponse({
    required this.body,
    required this.url,
    this.statusCode = 200,
    this.headers = const {},
    this.httpResponse,
    this.wasRedirected,
  });

  /// The frozen `StrResponse(analyzeUrl.url, body)` a rendered document comes
  /// back as (`BackstageWebView`): status 200 and no headers, because the
  /// frozen WebView path has no HTTP response of its own to report.
  factory SourceStageResponse.webView({
    required String body,
    required Uri url,
  }) => SourceStageResponse(body: body, url: url);

  /// The response a `loginCheckJs` returned, as the script's payload crossed
  /// the boundary. A value that is not a response never reaches this — the
  /// frozen cast `as StrResponse` is what it fails — so a payload that does not
  /// carry a response's fields is a boundary error.
  factory SourceStageResponse.fromJson(Object? value) {
    if (value is! Map) {
      throw const SourceScriptError(
        'host-input',
        'loginCheckJs must return a response object',
      );
    }
    final body = value['body'];
    final url = value['url'];
    if (body is! String || url is! String) {
      throw const SourceScriptError(
        'host-input',
        'loginCheckJs must return a response object',
      );
    }
    final status = value['statusCode'];
    final headers = value['headers'];
    return SourceStageResponse(
      body: body,
      url: SourceHttpUri.parse(url),
      statusCode: status is num ? status.toInt() : 200,
      headers: headers is Map
          ? {
              for (final entry in headers.entries)
                if (entry.value is List)
                  '${entry.key}': [
                    for (final item in entry.value as List) '$item',
                  ],
            }
          : const {},
    );
  }

  final String body;
  final Uri url;
  final int statusCode;

  /// The response's header values by name, as the transport reported them.
  final Map<String, List<String>> headers;

  /// Trusted transport facts; never serialized into the source's payload.
  final SourceStageHttpDetails? httpResponse;

  /// Trusted transport redirect provenance; null for legacy/source payloads.
  final bool? wasRedirected;

  Map<String, Object?> toJson() => {
    'statusCode': statusCode,
    'headers': headers,
    'body': body,
    'url': '$url',
  };
}

/// Only one loginCheck invocation owns these handles. Bodies and source
/// payloads stay out of the table, and source JSON never registers a handle.
class _StageResponseProvenance {
  final _details = <int, SourceStageHttpDetails?>{};
  final _redirects = <int, bool?>{};
  int _next = 0;

  int? register(SourceStageHttpDetails? details, bool? wasRedirected) {
    if (details == null && wasRedirected == null) return null;
    final handle = _next++;
    _details[handle] = details;
    _redirects[handle] = wasRedirected;
    return handle;
  }

  Map<String, Object?> encode(SourceStageResponse response) => {
    'payload': response.toJson(),
    'handle': register(response.httpResponse, response.wasRedirected),
  };

  SourceStageResponse selected(Object? envelope) {
    if (envelope is! Map) {
      throw const SourceScriptError('host-input', 'invalid check response');
    }
    final response = SourceStageResponse.fromJson(envelope['payload']);
    final handle = envelope['handle'];
    return SourceStageResponse(
      body: response.body,
      url: response.url,
      statusCode: response.statusCode,
      headers: response.headers,
      httpResponse: handle is num && handle.isFinite ? _details[handle] : null,
      wasRedirected: handle is num && handle.isFinite
          ? _redirects[handle]
          : null,
    );
  }

  void clear() {
    _details.clear();
    _redirects.clear();
  }
}

/// The two things only the pipeline can do for a `loginCheckJs` hook.
///
/// The frozen check script's `java` is the stage's own `AnalyzeUrl`
/// (`AnalyzeUrl.kt:139,465-526`): `java.getStrResponse()`/`java.getResponse()`
/// repeat the request the stage made, and `java.initUrl()` re-runs its address
/// analysis. The runtime owns the `java` surface and the pipeline owns the
/// request, so the pipeline hands both operations over for the duration of one
/// check.
class SourceStageRequest {
  const SourceStageRequest({
    required this.resend,
    required this.reanalyze,
    this.initialResponse,
  });

  final SourceStageResponse? initialResponse;

  /// Sends the stage's current request again and answers its response.
  final Future<SourceStageResponse> Function() resend;

  /// Re-runs the address analysis of the stage's own address text.
  final Future<void> Function() reanalyze;
}

abstract interface class SourceScriptRuntime {
  Future<Object?> evaluate({
    required String source,
    required Map<String, Object?> input,
    required Duration timeout,
    SourceCancellation? cancellation,
  });

  /// Evaluates one source's `loginCheckJs` against one stage response — the
  /// frozen `res = analyzeUrl.evalJS(checkJs, res) as StrResponse`
  /// (`WebBook.kt:71,121,178,253,336`).
  ///
  /// [input] is the same binding set a rule script of that stage gets, with the
  /// stage response as `result`; [stage] is what `java.getStrResponse()`,
  /// `java.getResponse()` and `java.initUrl()` reach. A script that throws, or
  /// whose value is not a response, fails the stage.
  Future<SourceStageResponse> evaluateLoginCheck({
    required String script,
    required Map<String, Object?> input,
    required SourceStageRequest stage,
    required Duration timeout,
    SourceCancellation? cancellation,
  });

  /// Evaluates one source's login script — the frozen `BaseSource.login()`
  /// (`BaseSource.kt:84-96`): the `loginUrl`'s script with the `login` function
  /// it has to define applied, failing with the frozen
  /// `Function login not implements!!!` when it defines none.
  ///
  /// The same call evaluates a `loginUi` button's `action`, which the frozen
  /// dialog builds as the source's login script followed by the action
  /// (`SourceLoginDialog.kt:126-153`); [input] carries the form's collected data
  /// as `result` there and nothing for the login script. A failure is recorded
  /// in the source log as a `login` message — the frozen dialog's 登录出错 — and
  /// carried to the caller with the script's own error.
  Future<void> evaluateLogin({
    required String script,
    required Map<String, Object?> input,
    required Duration timeout,
    SourceCancellation? cancellation,
  });
}

/// One `java.toast`/`java.log` message a source produced, one refusal it
/// asked for, or one `loginCheckJs` failure the source log has to keep.
class SourceHostMessage {
  const SourceHostMessage(this.kind, this.message);
  final String kind;
  final String message;
}

/// The bound on one source's message log. ADR 0011 §6 says the log is
/// "bounded" and does not fix a number: 200 is this product's choice. The
/// newest entries are kept and the oldest dropped, so a runaway `java.log`
/// loop cannot grow the process's memory; the log is in memory only and
/// persisted growth is #37's.
const sourceMessageLogLimit = 200;

/// The minimum interval between the two *displayed* notices of one source
/// (ADR 0011 §6: `toast`/`longToast` are "shown rate-limited"). Every notice is
/// recorded in the log; only the user-facing delivery is limited.
const sourceNoticeWindowMillis = 3000;

/// The rate limit on a source's user-facing notices: at most one delivery per
/// [windowMillis], so a source that repeats itself cannot flood the user. Every
/// message is recorded in the log whether or not it is delivered.
class SourceNoticeLimiter {
  SourceNoticeLimiter({this.windowMillis = sourceNoticeWindowMillis});

  final int windowMillis;
  int? _lastDeliveredAt;

  /// Whether a notice that arrives at [nowMillis] may be shown.
  bool allows(int nowMillis) {
    final last = _lastDeliveredAt;
    if (last != null && nowMillis - last < windowMillis) return false;
    _lastDeliveredAt = nowMillis;
    return true;
  }
}

/// The store key one rule variable lives under: the frozen `BaseSource`
/// variables (`BaseSource.kt:220-233`) that `java.get`/`java.put`,
/// `source.get`/`source.put` and the rule-field `@get:`/`@put:` all read and
/// write. One spelling, because a source that writes a variable one way must
/// read it back the other.
String sourceRuleVariableKey(String sourceRef, String key) =>
    'v_${sourceRef}_$key';

/// The map a `Book`/`BookChapter` `variable` column holds, read the way the
/// frozen entity reads its own column (`Book.kt:137`): the `variable` text
/// parsed into a `HashMap<String, String>`, with the `getOrNull() ?:
/// hashMapOf()` fallback and the registered `StringJsonDeserializer`
/// (`utils/GsonExtensions.kt:118-130`) — a primitive value becomes its text, a
/// `null` stays null, and a structured value becomes its JSON text. Any text
/// that is not a JSON object leaves the empty map, which is what the frozen
/// `?: hashMapOf()` does with a failed parse.
///
/// Recorded divergences, not smoothed: the frozen reader is Gson's **lenient**
/// one (it accepts an unquoted name or a single-quoted string, which this
/// reader refuses — both writers of the column, the frozen and this product,
/// emit strict JSON), and this reader gives a number its Dart text where Gson
/// keeps the source token's text (1e3).
Map<String, String?> variableMapOf(String? text) {
  if (text == null || text.isEmpty) return <String, String?>{};
  final Object? decoded;
  try {
    decoded = jsonDecode(text);
  } on FormatException {
    return <String, String?>{};
  }
  if (decoded is! Map) return <String, String?>{};
  final map = <String, String?>{};
  for (final entry in decoded.entries) {
    final key = entry.key;
    if (key is! String) return <String, String?>{};
    final value = entry.value;
    map[key] = switch (value) {
      null => null,
      String() => value,
      num() || bool() => '$value',
      _ => jsonEncode(value),
    };
  }
  return map;
}

/// The text a write stores, which the frozen's own write-back produces: the map
/// written by `GSON.toJson(variableMap)` (`BaseBook.kt:19-31`), a Gson built
/// with two-space pretty printing and without HTML escaping
/// (`utils/GsonExtensions.kt:26-41`), so the text is indented and a null-valued
/// entry is omitted (`serializeNulls` is off, which is why a null value behaves
/// as a missing key). A flat string map's text is byte-identical to that
/// writer's.
String variableTextOf(Map<String, String?> map) =>
    JsonEncoder.withIndent('  ').convert({
      for (final entry in map.entries)
        if (entry.value != null) entry.key: entry.value,
    });

class SourceScriptError implements Exception {
  const SourceScriptError(this.category, [this.message = ''])
    : _mustPropagate = false;
  const SourceScriptError._(this.category, this.message, this._mustPropagate);

  final String category;
  final String message;

  // Some faults and refusals share a public category with ordinary rule errors.
  final bool _mustPropagate;

  /// The same failure as the rule field that hit it reports it: [field] is the
  /// rule field's name (`ruleBookInfo.kind`), and the runtime's own message is
  /// kept behind it, so a rule-path script failure says where the script
  /// failed and what the engine said. The category is untouched — callers
  /// branch on it — and a failure with no field or no message is unchanged.
  SourceScriptError inRuleField(String field) =>
      field.isEmpty || message.isEmpty
      ? this
      : SourceScriptError._(category, '$field: $message', _mustPropagate);

  @override
  String toString() => message.isEmpty ? category : '$category: $message';
}

/// Whether one `ruleContent.title` failure is the ordinary rule/script error
/// the approved disposition keeps local to the title (issue #138 comment
/// 6738724387): the selected content stage wraps its title read in
/// `runCatching`, logs the failure and keeps the readable body and the incoming
/// chapter name (`BookContent.kt:169-201`).
///
/// Ordinary means the source's own rule or script was wrong: a JavaScript error
/// (the closed `js` category, which keeps the engine's message), a host input
/// the script passed to a member (`host-input`), or malformed rule text the
/// evaluator refused with [FormatException]. Everything else propagates
/// unchanged, because the disposition does not authorize a catch-all:
/// cancellation, a real timeout, named refusals, native setup failures, and
/// the runtime's `host-method`, I/O-cap, `network`, `host` and `cleanup` failures
/// belong to the stage, not the title.
bool sourceTitleFailureIsOrdinary(Object error) => switch (error) {
  SourceScriptError(:final category, :final _mustPropagate) =>
    !_mustPropagate && (category == 'js' || category == 'host-input'),
  FormatException() => true,
  _ => false,
};

/// Shared libraries keep their engine and closures; each eval gets fresh bindings.
class InProcessSourceScriptRuntime implements SourceScriptRuntime {
  InProcessSourceScriptRuntime({
    this.maxScriptBytes = 64 * 1024,
    this.maxHostBytes = 8 * 1024 * 1024,
    this.maxOutputBytes = 8 * 1024 * 1024,
    this.memoryLimitBytes = 64 * 1024 * 1024,
    this.hostCall,
    this.dispatcher,
    this.jsLib = '',
    this.androidId = '',
    this.onMessage,
    this.ruleEvaluator,
    this.domEvaluator,
    SourceHostState? hostState,
    this.entityVariables,
    this.webViewFactory,
    this.hatchSurface,
    this.hatchWaitCap = sourceHatchWaitCap,
    SourceDeadlinePark? pauseDeadline,
    SourceDeadlinePark? resumeDeadline,
  }) : _providedState = hostState,
       pauseDeadline = pauseDeadline ?? _pauseExecution,
       resumeDeadline = resumeDeadline ?? _resumeExecution;
  final String jsLib;

  /// The installation's opaque `androidId` this runtime answers `java.androidId`
  /// with (ADR 0011 §6), or an empty string when the caller has no installation
  /// (a gate or a tool). It is never a platform identifier.
  final String androidId;

  /// Where a user-facing `toast`/`longToast` notice goes, when the caller wants
  /// to show it. The runtime has already rate-limited the delivery
  /// ([sourceNoticeWindowMillis]); every message is recorded in [messages]
  /// whether or not this is called. Defaults to no-op so existing callers are
  /// untouched.
  final void Function(SourceHostMessage message)? onMessage;
  final int maxScriptBytes;
  final int maxHostBytes;
  final int maxOutputBytes;
  final int memoryLimitBytes;
  final SourceHostCall? hostCall;
  final SourceHostDispatcher? dispatcher;
  final SourceHostState? _providedState;

  /// The candidate-scoped book/chapter variables this run reads and writes
  /// instead of the space's rows (#132), or null when the run reads and writes
  /// the rows through [hostState]. The four variable members are the only
  /// members this store replaces: cookies, cache entries and `java.put`/`get`
  /// stay on the shared host surface.
  final SourceEntityVariableStore? entityVariables;

  /// The rule evaluator `java.getString`/`getStringList`/`getElement`/
  /// `getElements` run through: the pipeline's own rule path over the content
  /// object the member was given (ADR 0012). Null when this runtime owns no
  /// analysis — a gate, a tool, a login script — and then a member that carries
  /// a content object refuses by name instead of reading it with an engine of
  /// its own.
  final SourceRuleEvaluator? ruleEvaluator;

  /// The node evaluator `Jsoup.parse`/`select`/`selectFirst`/`attr`/`text` run
  /// through (#100): the pipeline's own HTML adapter, over the tree the node
  /// came from. Null when this runtime owns no analysis, or owns one without an
  /// HTML tree (the JSON pipeline), and then every façade call refuses by name.
  final SourceDomEvaluator? domEvaluator;

  /// The rendered-document adapter factory the `java.webView*` helpers use. Null
  /// builds one from [dispatcher]'s source scope; a test substitutes its own,
  /// because the helpers' wiring is what it checks.
  final BookSourceWebViewAdapterFactory? webViewFactory;

  /// The user-confirmed surface the hatches (ADR 0011 §4) run on. Null uses the
  /// composition root's binding ([SourceHatchSurface.installed]); a test
  /// substitutes its own, and a process with neither refuses the hatches by
  /// name.
  final SourceHatchSurface? hatchSurface;

  /// The absolute cap on one hatch interaction. [sourceHatchWaitCap] in the
  /// product; a test shortens it so the cap's own outcome is observable.
  final Duration hatchWaitCap;

  /// The park this runtime performs around one hatch interaction. The product
  /// passes the Rust deadline clock's own functions; a test substitutes its own,
  /// because the park's answer and its release are what it checks.
  final SourceDeadlinePark pauseDeadline;
  final SourceDeadlinePark resumeDeadline;

  static Future<bool> _pauseExecution(BigInt id) =>
      pauseScopedExecutionGlobal(id: id);

  static Future<bool> _resumeExecution(BigInt id) =>
      resumeScopedExecutionGlobal(id: id);

  /// The host surface this runtime reads and writes (ADR 0011 §3): what the
  /// caller passed, the dispatcher's when a transport is attached — the
  /// pipelines wire one state into both — or one of its own, which is what the
  /// gates and the tools run on.
  late final SourceHostState hostState =
      _providedState ?? dispatcher?.hostState ?? SourceHostState();

  /// Messages a source logged or toasted during this runtime's lifetime, newest
  /// last, capped at [sourceMessageLogLimit] entries.
  final messages = <SourceHostMessage>[];

  final _noticeLimiter = SourceNoticeLimiter();

  /// Frozen `CacheManager` storage used to be a process-wide map here; it is
  /// the space's now ([SourceHostState]), which is what makes an entry belong to
  /// the source that wrote it.
  static int _active = 0;
  static Future<void> initialize({String? libraryPath}) =>
      NativeLibrary.initialize(libraryPath: libraryPath);
  static final _sessions = <(String, int), Future<_ScriptSession>>{};
  static Future<_ScriptSession> _shared(String library, int limit) {
    final key = (library, limit);
    final existing = _sessions.remove(key);
    if (existing != null) return _sessions[key] = existing;
    final evicted = _sessions.length >= 16
        ? _sessions.remove(_sessions.keys.first)
        : null;
    return _sessions[key] = () async {
      if (evicted != null) {
        final old = await evicted;
        await old.tail;
        await old.engine.close();
      }
      return _ScriptSession.create(library, limit);
    }();
  }

  static Future<void> dispose() async {
    if (_active != 0) throw StateError('Source executions are still active');
    for (final session in _sessions.values.toList()) {
      await (await session).engine.closeGracefully();
    }
    _sessions.clear();
    NativeLibrary.dispose();
  }

  @override
  Future<Object?> evaluate({
    required String source,
    required Map<String, Object?> input,
    required Duration timeout,
    SourceCancellation? cancellation,
  }) => _evaluate(
    source: source,
    input: input,
    timeout: timeout,
    cancellation: cancellation,
  );

  @override
  Future<SourceStageResponse> evaluateLoginCheck({
    required String script,
    required Map<String, Object?> input,
    required SourceStageRequest stage,
    required Duration timeout,
    SourceCancellation? cancellation,
  }) async {
    try {
      final value = await _evaluate(
        source: script,
        input: input,
        timeout: timeout,
        cancellation: cancellation,
        checkResponse: true,
        stage: stage,
      );
      return value as SourceStageResponse;
    } catch (error) {
      // The frozen `evalJS` throws straight through the `as StrResponse` cast
      // and the stage fails; this product keeps the script's own message, puts
      // it in the source's log, and shows it as a source notice, so a source
      // that fails at a stage says why. A failure happens at most once per
      // stage, so the toast rate limit does not apply to it.
      final failure = error is SourceScriptError ? error : _classify(error);
      final message = SourceHostMessage('loginCheckJs', '$failure');
      _record(message);
      onMessage?.call(message);
      throw failure;
    }
  }

  @override
  Future<void> evaluateLogin({
    required String script,
    required Map<String, Object?> input,
    required Duration timeout,
    SourceCancellation? cancellation,
  }) async {
    try {
      await _evaluate(
        source: script,
        input: input,
        timeout: timeout,
        cancellation: cancellation,
      );
    } catch (error) {
      // The frozen dialog logs 登录出错 with the script's own message and keeps
      // the dialog open; this product keeps the same message in the source's log
      // and hands it to the surface that ran the action.
      final failure = error is SourceScriptError
          ? error
          : _classifyScript(error);
      final message = SourceHostMessage('login', '$failure');
      _record(message);
      onMessage?.call(message);
      throw failure;
    }
  }

  Future<Object?> _evaluate({
    required String source,
    required Map<String, Object?> input,
    required Duration timeout,
    SourceCancellation? cancellation,
    bool checkResponse = false,
    SourceStageRequest? stage,
  }) async {
    // Consume Dart-only stage metadata before exposing the input to scripts.
    input = {...input};
    final elementsResult = input.remove('__elementsResult') == true;
    final chapterTitle = input.remove('__ruleField') == 'ruleContent.title';
    final chapterVariableRowKey =
        input.remove('__chapterVariableRowKey') as String?;
    final provenance = checkResponse ? _StageResponseProvenance() : null;
    final initialHandle = provenance?.register(
      stage?.initialResponse?.httpResponse,
      stage?.initialResponse?.wasRedirected,
    );
    final sourceRef = input['sourceKey'] is String
        ? input['sourceKey'] as String
        : '';
    // A cookie or a cache entry another run wrote is on disk until it is read
    // back, and the jar's reads inside one JavaScript call are synchronous.
    // Loading the space's state once here is what makes the synchronous reads
    // see what the last run wrote (ADR 0011 §3); a state with nothing to load
    // skips the wait.
    if (!hostState.isLoaded) await hostState.ready();
    final cookies = dispatcher?.cookies ?? hostState.cookiesFor(sourceRef);
    final encodedInput = jsonEncode(input);
    if (utf8.encode(source).length +
            utf8.encode(encodedInput).length +
            utf8.encode(jsLib).length >
        maxScriptBytes) {
      throw const SourceScriptError('input-cap');
    }
    if (timeout <= Duration.zero) throw const SourceScriptError('timeout');
    final token = SourceCancellation();
    final unsubscribe = cancellation?.listen(token.cancel);
    final host = dispatcher?.forExecution(token);
    final pending = <BigInt, Future<void>>{};
    final executionFonts = _ExecutionFontScope(hostState.fontCache, sourceRef);
    SourceScriptError? hostFailure;
    Object? closeError;
    JsEngine? engine;
    _ScriptSession? session;
    Completer<void>? release;
    final sessionKey = (jsLib, memoryLimitBytes);
    Future<_ScriptSession>? sessionFuture;
    Future<void>? closing;
    BigInt? executionId;
    Future<void>? interrupting;
    void interruptExecution() {
      final id = executionId;
      if (id != null) {
        interrupting ??= cancelScopedExecutionGlobal(id: id).then<void>((_) {});
      }
    }

    Future<void> close() => closing ??= engine!.close().then<void>(
      (_) {},
      onError: (Object e, StackTrace s) {
        closeError = e;
      },
    );
    final unlisten = token.listen(interruptExecution);
    _active++;
    try {
      token.throwIfCancelled();
      await initialize();
      sessionFuture = jsLib.isEmpty
          ? _ScriptSession.create(jsLib, memoryLimitBytes)
          : _shared(jsLib, memoryLimitBytes);
      session = await sessionFuture;
      final previous = session.tail;
      release = Completer<void>();
      session.tail = Future.wait([previous, release.future]).then<void>((_) {});
      engine = session.engine;
      token.throwIfCancelled();
      if (engine.closed) {
        throw const SourceScriptError('cancelled', 'shared runtime closed');
      }
      // The native callback port can deliver in a different zone. Dispatch
      // in the initiating execution's zone so re-entry (such as retrying a
      // stage request) also inherits its analysis and reader variable draft.
      final executionZone = Zone.current;
      Future<void> perform(BridgeRequest request) async {
        JsResult result;
        try {
          token.throwIfCancelled();
          final value = request.value;
          if (value is! JsValue_String) {
            throw const SourceScriptError('host-input');
          }
          final encoded = value.field0;
          // The private check request is the whole message and carries its
          // marker as the final key, so the framing is an exact ASCII tail.
          // Exempting it keeps the source's own inbound cap unchanged for
          // ordinary calls, nested evaluations and source-written markers.
          final inbound = utf8.encode(encoded).length;
          final framing =
              provenance != null &&
                  encoded.endsWith('$_stageResponseEnvelopeMarker}')
              ? _stageResponseEnvelopeMarker.length
              : 0;
          if (inbound - framing > maxHostBytes) {
            throw const SourceScriptError('host-input-cap');
          }
          final decoded = jsonDecode(encoded);
          if (decoded is! Map<String, dynamic>) {
            throw const SourceScriptError('host-input');
          }
          final method = decoded['method'];
          final payload = decoded['payload'];
          final responseProvenance = decoded['stageResponseEnvelope'] == true
              ? provenance
              : null;
          final Object? answer;
          if (method == 'getInput' && payload == null) {
            answer = input;
          } else if (method == 'echo') {
            answer = hostCall == null
                ? payload
                : await hostCall!(method, payload, token);
          } else if (method == 'state') {
            answer = await _handleState(payload, sourceRef);
          } else if (method == 'headers') {
            answer = await _headers(
              input,
              request.id,
              token,
              hasLoginHeader:
                  payload is Map && payload['hasLoginHeader'] == true,
            );
          } else if (method == 'cache') {
            answer = await _handleCache(payload, sourceRef);
          } else if (method == 'variable') {
            answer = await _handleVariable(
              payload,
              input,
              sourceRef,
              chapterVariableRowKey,
            );
          } else if (method == 'cookie') {
            answer = await _handleCookie(payload, cookies);
          } else if (method == 'loginHeader') {
            answer = await _handleLoginHeader(payload, sourceRef, cookies);
          } else if (method == 'loginInfo') {
            answer = await _handleLoginInfo(payload, sourceRef);
          } else if (method == 'log') {
            answer = _handleLog(payload);
          } else if (method == 'identity') {
            answer = androidId;
          } else if (method == 'userAgent') {
            answer = sourceDefaultUserAgent;
          } else if (method == 'refuse') {
            throw _handleRefusal(payload);
          } else if (method == 'url') {
            answer = _handleUrl(payload);
          } else if (method == 'webview') {
            answer = await _handleWebView(payload, request.id, input, token);
          } else if (method == 'verification') {
            answer = await _handleVerificationHatch(
              host,
              payload,
              request.id,
              input,
              token,
              executionId,
            );
          } else if (method == 'convert') {
            answer = _handleConvert(payload);
          } else if (method == 'font') {
            answer = await _handleFont(
              host,
              payload,
              request.id,
              input,
              token,
              executionFonts,
            );
          } else if (method == 'rule') {
            answer = await _handleRule(payload, request.id, input, token);
          } else if (method == 'dom') {
            answer = await _handleDom(payload);
          } else if (method == 'request') {
            answer = await _dispatch(
              host,
              payload,
              request.id,
              input,
              token,
              chapterTitle: chapterTitle,
              provenance: responseProvenance,
            );
          } else if (method == 'connect') {
            answer = await _handleConnect(
              host,
              payload,
              request.id,
              input,
              token,
              provenance: responseProvenance,
            );
          } else if (method == 'ajax') {
            answer = await _handleAjax(
              host,
              payload,
              request.id,
              input,
              token,
              provenance: responseProvenance,
            );
          } else if (method == 'ajaxAll') {
            answer = await _handleAjaxAll(
              host,
              payload,
              request.id,
              input,
              token,
              provenance: responseProvenance,
            );
          } else if (method == 'stageResend') {
            answer = await _handleStageResend(stage, responseProvenance);
          } else if (method == 'stageInitUrl') {
            answer = await _handleStageInitUrl(stage);
          } else {
            throw const SourceScriptError('host-method', 'method refused');
          }
          token.throwIfCancelled();
          // Private envelopes do not consume a source's existing payload cap.
          Object? capAnswer = answer;
          if (responseProvenance != null) {
            if (method == 'ajaxAll') {
              capAnswer = [
                for (final packet in answer as List) (packet as Map)['payload'],
              ];
            } else if (const {
              'request',
              'connect',
              'ajax',
              'stageResend',
            }.contains(method)) {
              capAnswer = (answer as Map)['payload'];
            }
          }
          final capResponse = jsonEncode({'ok': true, 'value': capAnswer});
          if (utf8.encode(capResponse).length > maxHostBytes) {
            throw const SourceScriptError('host-output-cap');
          }
          final response = identical(capAnswer, answer)
              ? capResponse
              : jsonEncode({'ok': true, 'value': answer});
          result = JsResult.ok(JsValue.string(response));
        } catch (error) {
          if (error is JsError) {
            // Script failures remain catchable by the outer script. Policy and
            // I/O boundary failures below still terminate the execution.
            result = JsResult.err(error);
          } else {
            final failure = _classify(error);
            final previous = hostFailure;
            // Only chapter titles may recover from ordinary rule errors. A
            // later recoverable failure must not hide a fatal title failure;
            // elsewhere keep the existing precedence for named refusals.
            final keepPrevious =
                previous != null &&
                (chapterTitle
                    ? !sourceTitleFailureIsOrdinary(previous) &&
                          sourceTitleFailureIsOrdinary(failure)
                    : (previous.category == 'policy' ||
                              (previous.category == 'host-input' &&
                                  previous._mustPropagate)) &&
                          failure.category == 'host-input' &&
                          !failure._mustPropagate);
            if (!keepPrevious) hostFailure = failure;
            result = JsResult.err(
              failure.category == 'policy'
                  ? JsError.bridge(failure.message)
                  : JsError.bridge(failure.category),
            );
          }
        }
        // Cancellation can win between encoding and native completion.
        try {
          if (!token.isCancelled) {
            await completeBridgeRequestGlobal(id: request.id, result: result);
          }
        } catch (error) {
          if (!token.isCancelled) hostFailure ??= _classify(error);
        }
      }

      // The deadline clock is Rust's (ADR 0009): the budget goes in with the
      // scope, Rust compares it inside the interrupt closure and on the parked
      // host wait, and it ends the execution whether or not this isolate gets
      // back to its event loop. `cancellation` still stops an execution early.
      executionId = await engine.createScopedExecution(
        deadlineMs: BigInt.from(timeout.inMilliseconds),
      );
      if (token.isCancelled) interruptExecution();
      session.starts[executionId] = (request) {
        // Never throw through FRB's non-fallible callback ABI.
        if (token.isCancelled) return;
        final work = executionZone.run(() => perform(request));
        pending[request.id] = work;
        unawaited(
          work.then<void>((_) {
            pending.remove(request.id);
            session?.requestOwners.remove(request.id);
          }),
        );
      };
      session.cancels[executionId] = (id) async {
        token.cancel();
        await pending[id];
      };
      token.throwIfCancelled();
      final wrapped = _wrap(
        source,
        input,
        checkResponse: checkResponse,
        elementsResult: elementsResult,
        initialResponseHandle: initialHandle,
      );
      final result = (await engine.evalScoped(
        id: executionId,
        source: wrapped,
      )).value;
      token.throwIfCancelled();
      if (hostFailure != null) throw hostFailure!;
      final capResult = provenance != null && result is Map
          ? result['payload']
          : result;
      if (utf8.encode(jsonEncode(capResult)).length > maxOutputBytes) {
        throw const SourceScriptError('output-cap');
      }
      return provenance == null ? result : provenance.selected(result);
    } catch (error) {
      // The Rust clock reports its own deadline as `JsError_Timeout`; this is
      // the category the pipeline saw when a Dart `Timer` held the clock.
      if (error is JsError_Timeout) throw const SourceScriptError('timeout');
      if (token.isCancelled) throw const SourceScriptError('cancelled');
      // Every script evaluation this runtime runs reports the engine's own
      // message, the rule path included: logging in used to be the only path
      // that kept it, so a rule script that failed reached the interface as the
      // bare `js` and the decoder's `FormatException` named nothing.
      throw hostFailure ?? _classifyScript(error);
    } finally {
      unsubscribe?.call();
      unlisten();
      final keepSession = jsLib.isNotEmpty && engine != null && !engine.closed;
      try {
        if (!keepSession) {
          if (identical(_sessions[sessionKey], sessionFuture)) {
            _sessions.remove(sessionKey);
          }
          if (engine != null) await close();
        }
        token.cancel();
        await interrupting;
        await Future.wait(pending.values.toList());
        if (executionId != null) {
          await discardScopedExecutionGlobal(id: executionId);
        }
        if (closeError != null) {
          throw const SourceScriptError('cleanup', 'engine cleanup failed');
        }
      } finally {
        if (executionId != null) {
          session?.starts.remove(executionId);
          session?.cancels.remove(executionId);
        }
        executionFonts.releaseAll();
        provenance?.clear();
        release?.complete();
        _active--;
      }
    }
  }

  /// Frozen `java.put`/`java.get`: the baseline's persistent per-source
  /// variables, `v_<sourceKey>_<key>` (`BaseSource.kt:220-233`), which
  /// `source.put`/`source.get` share. They are not one analysis's rule state
  /// any more (ADR 0011 §3): a source reads them again in the next analysis and
  /// after a restart, and no other source reads them at all.
  Future<Object?> _handleState(Object? payload, String sourceRef) async {
    if (payload is! Map) {
      throw const SourceScriptError('host-input', 'invalid state call');
    }
    final key = payload['key'];
    if (key is! String) {
      throw const SourceScriptError('host-input', 'invalid state key');
    }
    final variable = sourceRuleVariableKey(sourceRef, key);
    switch (payload['op']) {
      case 'get':
        final value = await hostState.entry(sourceRef, variable);
        return value is String ? value : '';
      case 'put':
        final value = '${payload['value']}';
        await hostState.putEntry(sourceRef, variable, value);
        return value;
      default:
        throw const SourceScriptError('host-method', 'state op refused');
    }
  }

  /// Frozen `JsExtensions.webView`, `webViewGetSource` and
  /// `webViewGetOverrideUrl` (`JsExtensions.kt:161-213`): a rendered document, a
  /// matched resource URL or a matched navigation URL.
  ///
  /// Each returns the frozen `StrResponse.body`, which is what the helpers hand
  /// back. They run outside the source rate limiter, as the frozen direct
  /// helpers do (`AnalyzeUrl` is what wraps its own operation in `withLimit`),
  /// and each is its own operation with its own WebView.
  Future<Object?> _handleWebView(
    Object? payload,
    BigInt requestId,
    Map<String, Object?> outerInput,
    SourceCancellation token,
  ) async {
    if (payload is! Map) {
      throw const SourceScriptError('host-input', 'invalid webView call');
    }
    final factory = webViewFactory ?? _defaultWebViewFactory();
    if (factory == null) {
      throw const SourceScriptError(
        'host-method',
        'webView is unavailable without a source session',
      );
    }
    String? text(Object? value) => value == null ? null : '$value';
    final operation = '${payload['op']}';
    final rawHeaders = await _headers(
      outerInput,
      requestId,
      token,
      // The frozen `java.webView*` helpers all pass
      // `getSource()?.getHeaderMap(true)` (`JsExtensions.kt:170,186,202`).
      hasLoginHeader: true,
    );
    final headers = <String, String>{
      for (final entry in rawHeaders.entries)
        if (entry.value != null) entry.key: entry.value!,
    };
    final adapter = factory.create();
    final unsubscribe = token.listen(adapter.destroy);
    try {
      final response = await adapter.load(
        SourceWebViewRequest(
          url: text(payload['url']),
          html: text(payload['html']),
          headers: headers,
          javaScript: text(payload['js']),
          sourceRegex: operation == 'source' ? text(payload['regex']) : null,
          overrideUrlRegex: operation == 'override'
              ? text(payload['regex'])
              : null,
        ),
      );
      return response.body;
    } on SourceWebViewCancelled {
      throw const SourceRequestCancelled();
    } finally {
      unsubscribe();
      adapter.destroy();
    }
  }

  /// The factory the direct helpers derive from the session's own source scope:
  /// its key, its jar's page-cookie sink and its TLS policy (ADR 0011 §4/§5).
  BookSourceWebViewAdapterFactory? _defaultWebViewFactory() {
    final host = dispatcher;
    if (host == null) return null;
    return BookSourceWebViewAdapterFactory(
      sourceRef: host.sourceRef,
      hostState: hostState,
      linuxWebViewLease: host.linuxWebViewLease,
      onPageCookies: (pageUrl, cookies) => host.cookies.set(pageUrl, cookies),
    );
  }

  /// Frozen `JsExtensions.startBrowser`/`startBrowserAwait`/
  /// `getVerificationCode`/`openUrl` (`JsExtensions.kt:222-252,974-988`),
  /// behind the confirmation, the wait and the answer ADR 0011 §4 requires.
  ///
  /// The member shapes are the frozen ones: `startBrowser`/`openUrl` return
  /// nothing and do not wait, `startBrowserAwait` answers
  /// `StrResponse(url, body)` and `getVerificationCode` the user's text. The
  /// frozen wait parks the source's thread with no timeout and no cancel path
  /// (`SourceVerificationHelp.kt:29-58`); this one ends at [hatchWaitCap] or
  /// with the analysis. The interaction does not consume the execution's own
  /// deadline: its clock is parked for as long as the user works.
  Future<Object?> _handleVerificationHatch(
    SourceHostDispatcher? host,
    Object? payload,
    BigInt requestId,
    Map<String, Object?> outerInput,
    SourceCancellation token,
    BigInt? executionId,
  ) async {
    if (payload is! Map) {
      throw const SourceScriptError('host-input', 'invalid verification call');
    }
    final kind = switch ('${payload['op']}') {
      'startBrowser' => SourceHatchKind.page,
      'startBrowserAwait' => SourceHatchKind.waitingPage,
      'getVerificationCode' => SourceHatchKind.waitingImage,
      'openUrl' => SourceHatchKind.openUrl,
      _ => throw const SourceScriptError(
        'host-method',
        'verification op refused',
      ),
    };
    final member = switch (kind) {
      SourceHatchKind.page => 'java.startBrowser',
      SourceHatchKind.waitingPage => 'java.startBrowserAwait',
      SourceHatchKind.waitingImage => 'java.getVerificationCode',
      SourceHatchKind.openUrl => 'java.openUrl',
    };
    final rawAddress = payload['url'];
    if (rawAddress is! String ||
        rawAddress.isEmpty ||
        !_hatchAddressMayBecomeHttp(rawAddress)) {
      // A named non-http(s) scheme (`file:`, `javascript:`) is refused before
      // anything is expanded: the in-app page and the image request can only use
      // http(s). A template or an `@js:` expression has no scheme yet and is
      // checked again after the shaping below.
      throw _refuseHatchAddress(member, rawAddress);
    }
    // The address the frozen loads and names is the shaped one: the text before
    // its `,{…}` tail, with the tail's own headers (`AnalyzeUrl.headerMap`), not
    // the script's raw argument.
    final shaped = await _shapeAnalyzeUrlRequest(
      rawAddress,
      requestId,
      outerInput,
      token,
      member: member,
    );
    final address = shaped.url;
    if (!_isHatchAddress(address)) {
      throw _refuseHatchAddress(member, rawAddress);
    }
    final surface = hatchSurface ?? SourceHatchSurface.installed;
    if (surface == null) {
      // A process with no window (a gate, a tool, a unit test) has no
      // confirmation to ask, and asking is the whole policy: the member refuses
      // by name, into the source log, instead of showing nothing silently. It is
      // implemented, so the reason names the policy and not a deferral.
      throw _refuseMember(
        member,
        '$member 需要用户确认后才能显示页面或图片；此进程没有确认界面（ADR 0011 §4）',
      );
    }
    final hostRef = host?.sourceRef ?? '';
    final sourceRef = hostRef.isNotEmpty
        ? hostRef
        : '${outerInput['sourceKey'] ?? ''}';
    final source = outerInput['source'];
    final sourceName = source is Map ? '${source['bookSourceName'] ?? ''}' : '';
    final request = SourceHatchRequest(
      member: member,
      kind: kind,
      sourceRef: sourceRef,
      sourceName: sourceName,
      url: address,
      title: '${payload['title'] ?? ''}',
      // The shaped request's header map: the source's own map with the login
      // header and the tail's headers, which is what the frozen page load and
      // the frozen image request carry.
      headers: shaped.headers,
      refetchAfterSuccess: kind == SourceHatchKind.waitingPage
          ? payload['refetchAfterSuccess'] == true
          : false,
      fetchImage: kind == SourceHatchKind.waitingImage
          ? () => _fetchHatchImage(address, shaped.headers, host, token)
          : null,
      // The frozen `WebViewActivity.onPageFinished` writes what the visible page
      // received back into the source's cookie store, which is what makes the
      // session the user established reach the refetch and every later request.
      onPageCookies: (pageUrl, cookies) =>
          hostState.cookiesFor(sourceRef).set(pageUrl, cookies),
      hostState: hostState,
      linuxWebViewLease: host?.linuxWebViewLease,
    );
    // The `openUrl` mime type only drives the frozen system-browser Intent
    // (`OpenUrlConfirmActivity`); this product has no external-opening path, so
    // it is recorded and the page is the in-app one.
    final mimeType = kind == SourceHatchKind.openUrl
        ? payload['mimeType']
        : null;
    _record(
      SourceHostMessage(
        'verification',
        '${request.member} ${request.url}'
            '${mimeType is String && mimeType.isNotEmpty ? ' mimeType=$mimeType（本产品无外部打开路径，在应用内页面显示）' : ''}',
      ),
    );
    final answer = await _runHatch(surface, request, token, executionId);
    token.throwIfCancelled();
    switch (answer.outcome) {
      case SourceHatchOutcome.refused:
      case SourceHatchOutcome.ended:
        final reason = switch (answer.outcome) {
          SourceHatchOutcome.refused => '用户拒绝显示页面或图片（未打开，ADR 0011 §4）',
          _ =>
            '等待用户操作超过 ${_hatchCapText(hatchWaitCap)}'
                '（ADR 0011 §4 的绝对上限）',
        };
        _record(SourceHostMessage('verification', '$member：$reason'));
        if (!request.waits) return null;
        throw SourceScriptError('verification', '$member：$reason');
      case SourceHatchOutcome.presented:
        _record(SourceHostMessage('verification', '$member：已按用户确认在应用内显示页面'));
        return null;
      case SourceHatchOutcome.closed:
        // The frozen dialog close sets an empty result, which the frozen
        // `getVerificationResult` then reports as 验证结果为空.
        _record(SourceHostMessage('verification', '$member：用户关闭了页面或对话框，未给出结果'));
        if (!request.waits) return null;
        throw const SourceScriptError('verification', '验证结果为空');
      case SourceHatchOutcome.answered:
        final body = request.refetchAfterSuccess
            ? await _refetchHatch(host, shaped, token)
            : answer.text;
        if (body.trim().isEmpty) {
          _record(SourceHostMessage('verification', '$member：验证结果为空'));
          throw const SourceScriptError('verification', '验证结果为空');
        }
        _record(
          SourceHostMessage(
            'verification',
            '$member：用户已给出结果（${body.length} 字符）',
          ),
        );
        return body;
    }
  }

  /// Whether one expanded hatch address is one the in-app page or the image
  /// request can use. Anything else — a `file:` or `javascript:` address
  /// included — fails by name instead of loading.
  static bool _isHatchAddress(String address) {
    final parsed = Uri.tryParse(address);
    return parsed != null &&
        (parsed.scheme == 'http' || parsed.scheme == 'https') &&
        parsed.host.isNotEmpty;
  }

  /// Whether the script's raw address can still become an http(s) one once the
  /// engine has expanded its templates. A named non-http(s) scheme cannot, and
  /// is refused before anything is expanded or requested.
  static bool _hatchAddressMayBecomeHttp(String address) {
    final scheme = Uri.tryParse(address)?.scheme ?? '';
    return scheme.isEmpty || scheme == 'http' || scheme == 'https';
  }

  /// The named failure of a hatch address this product cannot show. The address
  /// is the script's own input, so the failure is the input's (`host-input`),
  /// recorded in the source log like every other hatch outcome.
  SourceScriptError _refuseHatchAddress(String member, Object? address) {
    final message =
        '$member 需要一个绝对的 http(s) 地址：${address is String ? address : ''}';
    _record(SourceHostMessage('verification', message));
    return SourceScriptError._('host-input', message, true);
  }

  /// One named refusal of a member that exists but cannot be served here: the
  /// message is written into the source's log and the execution fails with a
  /// `policy` error naming the member and the policy. The deferred members keep
  /// their own "is deferred" wording ([_handleRefusal]); this one is for a member
  /// this slice implements.
  SourceScriptError _refuseMember(String member, String message) {
    _record(SourceHostMessage('refused', message));
    return SourceScriptError('policy', message);
  }

  /// The cap as a source log reads it, whole minutes for the product and
  /// milliseconds for a caller that shortened it to observe the cap itself.
  static String _hatchCapText(Duration cap) =>
      cap.inMinutes >= 1 && cap.inSeconds % 60 == 0
      ? '${cap.inMinutes} 分钟'
      : '${cap.inMilliseconds} 毫秒';

  /// One hatch interaction under the cap, with the execution's deadline parked
  /// while the user works (ADR 0011 §4): the interaction must not consume the
  /// analysis's own budget.
  Future<SourceHatchAnswer> _runHatch(
    SourceHatchSurface surface,
    SourceHatchRequest request,
    SourceCancellation token,
    BigInt? executionId,
  ) async {
    if (executionId == null) {
      return runSourceHatchInteraction(
        surface: surface,
        request: request,
        cap: hatchWaitCap,
        cancellation: token,
      );
    }
    // The park's answer is the Rust registry's: `false` means this execution is
    // already gone (its deadline or a cancellation removed it), so a
    // confirmation, a page or an image shown now would be something whose answer
    // nobody receives.
    final parked = await pauseDeadline(executionId);
    if (!parked) {
      throw _refuseMember(
        request.member,
        '${request.member} 未显示：书源的这次执行已经结束（ADR 0011 §4）',
      );
    }
    try {
      return await runSourceHatchInteraction(
        surface: surface,
        request: request,
        cap: hatchWaitCap,
        cancellation: token,
      );
    } finally {
      await resumeDeadline(executionId);
    }
  }

  /// Frozen `WebViewModel.saveVerificationResult` (`WebViewModel.kt:101-125`):
  /// with `refetchAfterSuccess` the answer is a fresh non-WebView HTTP GET of
  /// the original address, carrying the source's current header map — so the
  /// session the confirmed page established is what the source's own rules then
  /// parse. The address is the one the page was shown under, already shaped the
  /// way the frozen `AnalyzeUrl` shapes it (its `,{…}` options included), so it
  /// is expanded once and this refetch never re-applies them.
  Future<String> _refetchHatch(
    SourceHostDispatcher? host,
    ({
      String url,
      String method,
      String? body,
      Map<String, String> headers,
      int retry,
    })
    shaped,
    SourceCancellation token,
  ) async {
    if (host == null) {
      throw const SourceScriptError(
        'host-method',
        'the verification refetch needs a source session',
      );
    }
    final response = await host.request(
      shaped.method,
      shaped.url,
      headers: shaped.headers,
      body: shaped.body,
      retry: shaped.retry,
    );
    return response.body;
  }

  /// The verification-code image, fetched through the source's own request path
  /// (its header rule, its login header, its cookie jar and its
  /// `concurrentRate`). The frozen dialog loads it the same way — an
  /// `AnalyzeUrl` over the image address, GET with that request's header map
  /// (`OkHttpStreamFetcher`) — so the address's own `,{…}` headers apply and a
  /// failed load is the dialog's placeholder rather than a failed hatch,
  /// because a user can still type the code.
  Future<SourceHatchImage> _fetchHatchImage(
    String url,
    Map<String, String> headers,
    SourceHostDispatcher? host,
    SourceCancellation token,
  ) async {
    if (host == null) {
      return const SourceHatchImage.failed('没有书源会话，无法获取验证码图片');
    }
    try {
      final response = await host.get(url, headers: headers, readBytes: true);
      final bytes = response.bodyBytes;
      if (bytes == null || bytes.isEmpty) {
        return const SourceHatchImage.failed('验证码图片为空');
      }
      return SourceHatchImage(bytes);
    } on Object catch (error) {
      final failure = _classify(error);
      // A cancelled analysis ends the hatch; it is not an image placeholder.
      if (failure.category == 'cancelled') rethrow;
      return SourceHatchImage.failed('$failure');
    }
  }

  /// Frozen `JsExtensions.t2s`/`s2t`, which call `ChineseUtils`. Both go through
  /// the same tables the reader converts with (ADR 0010), so a Book Source rule
  /// and the reader never disagree about a character.
  ///
  /// Synchronous on purpose: the frozen `java.t2s` returns a string a rule uses
  /// on the spot, and the bridge's conversion call is synchronous too.
  Object? _handleConvert(Object? payload) {
    if (payload is! Map) {
      throw const SourceScriptError('host-input', 'invalid convert call');
    }
    final text = payload['text'];
    if (text is! String) {
      throw const SourceScriptError('host-input', 'invalid convert text');
    }
    switch (payload['direction']) {
      case 't2s':
        return TextEngine.t2s(text);
      case 's2t':
        return TextEngine.s2t(text);
      default:
        throw const SourceScriptError(
          'host-method',
          'convert direction refused',
        );
    }
  }

  /// Frozen `JsExtensions.queryTTF`, `queryBase64TTF`, `replaceFont`, and the
  /// five `QueryTTF` outline query methods (`JsExtensions.kt:1052-1160`,
  /// `QueryTTF.java:913-1054`).
  ///
  /// URL downloads reuse `_shapeAnalyzeUrlRequest` and `SourceHostDispatcher`
  /// in pure-bytes mode (`readBytes: true, decodeBody: false`). Parsed fonts
  /// stay in `hostState.fontCache` (per source, strictly in memory) and in
  /// `executionFonts` (bounded per execution under ADR 0011 §1) so active JS
  /// handles survive mid-execution cache eviction without leaking or bypassing
  /// native memory bounds.
  Future<Object?> _handleFont(
    SourceHostDispatcher? host,
    Object? payload,
    BigInt requestId,
    Map<String, Object?> input,
    SourceCancellation token,
    _ExecutionFontScope executionFonts,
  ) async {
    if (payload is! Map) {
      throw const SourceScriptError('host-input', 'invalid font call');
    }
    final op = payload['op'];
    switch (op) {
      case 'query':
        final useCache = payload['useCache'] != false;
        final kind = payload['kind'];
        final generation = executionFonts.captureGeneration();
        if (kind == 'string') {
          final data = payload['data'];
          if (data is! String) {
            throw const SourceScriptError('host-input', 'invalid font data');
          }
          if (_isAbsHttpUrl(data)) {
            final urlKey = sourceFontSha256Hex(
              Uint8List.fromList(utf8.encode(data)),
            );
            if (useCache) {
              final hit = executionFonts.retainCachedByUrl(urlKey);
              if (hit != null) {
                return _registerFontOrFail(
                  executionFonts,
                  hit,
                  useCache: true,
                );
              }
            }
            if (host == null) {
              throw const SourceScriptError(
                'host-method',
                'java.queryTTF URL fetch requires a source session',
              );
            }
            final request = await _shapeAnalyzeUrlRequest(
              data,
              requestId,
              input,
              token,
              member: 'java.queryTTF',
            );
            final SourceHttpResponse response;
            try {
              response = await host.request(
                request.method,
                request.url,
                headers: request.headers,
                body: request.body,
                retry: request.retry,
                readBytes: true,
                decodeBody: false,
              );
            } on Object catch (error) {
              // Preserve uncatchable control-plane and security boundaries
              // (cancellation, TLS confirmation, byte caps, policy refusals),
              // while letting ordinary fetch/URL/timeout failures match
              // Legado's catchable `queryTTF` exception contract.
              if (error is SourceRequestCancelled ||
                  error is SourceTlsCertificateFailure ||
                  error is SourceIoLimitExceeded ||
                  error is SourceScriptError) {
                _record(
                  SourceHostMessage('log', '[queryTTF] 获取字体处理类出错: $error'),
                );
                rethrow;
              }
              throw _failQueryTtf('$error');
            }
            token.throwIfCancelled();
            final bytes = response.bodyBytes ?? Uint8List(0);
            return _parseAndRegisterFont(
              bytes,
              generation,
              useCache: useCache,
              urlKey: urlKey,
              token: token,
              executionFonts: executionFonts,
            );
          }
          if (data.trim().isEmpty) return null;
          final Uint8List bytes;
          try {
            bytes = _decodeAndroidBase64Default(data);
          } on FormatException catch (error) {
            throw _failQueryTtf(error.message);
          }
          return _parseAndRegisterFont(
            bytes,
            generation,
            useCache: useCache,
            urlKey: null,
            token: token,
            executionFonts: executionFonts,
          );
        }
        if (kind == 'bytes') {
          final encoded = payload['base64'];
          if (encoded is! String) {
            throw const SourceScriptError('host-input', 'invalid font bytes');
          }
          final Uint8List bytes;
          try {
            bytes = encoded.isEmpty
                ? Uint8List(0)
                : Uint8List.fromList(base64Decode(encoded));
          } on FormatException catch (error) {
            throw SourceScriptError(
              'host-input',
              'invalid font byte payload: ${error.message}',
            );
          }
          return _parseAndRegisterFont(
            bytes,
            generation,
            useCache: useCache,
            urlKey: null,
            token: token,
            executionFonts: executionFonts,
          );
        }
        throw const SourceScriptError('host-input', 'invalid font input kind');
      case 'replace':
        final text = payload['text'];
        final errorId = payload['errorHandle'];
        final correctId = payload['correctHandle'];
        if (text is! String || errorId is! String || correctId is! String) {
          throw const SourceScriptError('host-input', 'invalid replaceFont call');
        }
        final errorFont = executionFonts.resolve(errorId);
        final correctFont = executionFonts.resolve(correctId);
        return fontReplace(
          text: text,
          errorFont: errorFont.font,
          correctFont: correctFont.font,
          filter: payload['filter'] == true,
        );
      case 'getGlyfIdByUnicode':
      case 'getGlyfByUnicode':
      case 'getGlyfById':
      case 'getUnicodeByGlyf':
      case 'isBlankUnicode':
        return _handleFontQueryMethod(op as String, payload, executionFonts);
      default:
        throw const SourceScriptError('host-method', 'font op refused');
    }
  }

  Object? _handleFontQueryMethod(
    String op,
    Map payload,
    _ExecutionFontScope executionFonts,
  ) {
    final handleId = payload['handle'];
    if (handleId is! String) {
      throw const SourceScriptError('host-input', 'invalid font handle');
    }
    final handle = executionFonts.resolve(handleId);
    int requireInt(String field) {
      final value = payload[field];
      if (value is! int) {
        throw SourceScriptError('host-input', 'invalid $field');
      }
      return value;
    }

    switch (op) {
      case 'getGlyfIdByUnicode':
        return handle.font.getGlyfIdByUnicode(unicode: requireInt('unicode'));
      case 'getGlyfByUnicode':
        return handle.font.getGlyfByUnicode(unicode: requireInt('unicode'));
      case 'getGlyfById':
        try {
          return handle.font.getGlyfById(glyfId: requireInt('glyfId'));
        } on FontError catch (error) {
          throw JsError.runtime(_fontErrorMessage(error));
        }
      case 'getUnicodeByGlyf':
        final glyph = payload['glyph'];
        if (glyph != null && glyph is! String) {
          throw const SourceScriptError('host-input', 'invalid glyph');
        }
        return handle.font.getUnicodeByGlyf(glyph: glyph as String?);
      case 'isBlankUnicode':
        return handle.font.isBlankUnicode(unicode: requireInt('unicode'));
      default:
        throw const SourceScriptError('host-method', 'font op refused');
    }
  }

  JsError _failQueryTtf(String detail) {
    final message = '[queryTTF] 获取字体处理类出错: $detail';
    _record(SourceHostMessage('log', message));
    return JsError.runtime(message);
  }

  String _registerFontOrFail(
    _ExecutionFontScope executionFonts,
    SourceFontHandle owned, {
    required bool useCache,
  }) {
    final id = executionFonts.register(owned, useCache: useCache);
    if (id == null) {
      throw _failQueryTtf('execution font handle limit exceeded');
    }
    return id;
  }

  Future<String> _parseAndRegisterFont(
    Uint8List bytes,
    SourceFontGeneration generation, {
    required bool useCache,
    required String? urlKey,
    required SourceCancellation token,
    required _ExecutionFontScope executionFonts,
  }) async {
    if (useCache) {
      final hash = sourceFontSha256Hex(bytes);
      final cached = executionFonts.retainCachedByHash(hash);
      if (cached != null) {
        final owned = urlKey == null
            ? cached
            : executionFonts.publish(cached, generation: generation, urlKey: urlKey);
        return _registerFontOrFail(executionFonts, owned, useCache: true);
      }
    }
    final FontQuery parsed;
    try {
      parsed = await fontParse(bytes: bytes);
    } on FontError catch (error) {
      throw _failQueryTtf(_fontErrorMessage(error));
    }
    final handle = SourceFontHandle(parsed);
    if (token.isCancelled) {
      handle.release();
      token.throwIfCancelled();
    }
    final owned = useCache
        ? executionFonts.publish(handle, generation: generation, urlKey: urlKey)
        : handle;
    return _registerFontOrFail(executionFonts, owned, useCache: useCache);
  }

  static bool _isAbsHttpUrl(String value) {
    final lower = value.toLowerCase();
    return lower.startsWith('http://') || lower.startsWith('https://');
  }

  /// Decodes base64 under Android `Base64.DEFAULT` (`flags = 0`) semantics:
  /// standard alphabet only (`A-Z`, `a-z`, `0-9`, `+`, `/`), ASCII whitespace
  /// ignored, optional valid trailing `=` padding, and URL-safe/malformed
  /// characters rejected.
  static Uint8List _decodeAndroidBase64Default(String input) {
    final buffer = StringBuffer();
    var dataChars = 0;
    var paddingChars = 0;
    for (var i = 0; i < input.length; i++) {
      final unit = input.codeUnitAt(i);
      if (unit == 0x20 ||
          unit == 0x09 ||
          unit == 0x0a ||
          unit == 0x0d ||
          unit == 0x0c) {
        continue;
      }
      if (unit == 0x3d) {
        paddingChars++;
        if (paddingChars > 2) {
          throw const FormatException('bad base-64 padding');
        }
        buffer.writeCharCode(unit);
        continue;
      }
      if (paddingChars > 0) {
        throw const FormatException('bad base-64 trailing data after padding');
      }
      final valid =
          (unit >= 0x41 && unit <= 0x5a) || // A-Z
          (unit >= 0x61 && unit <= 0x7a) || // a-z
          (unit >= 0x30 && unit <= 0x39) || // 0-9
          unit == 0x2b || // +
          unit == 0x2f; // /
      if (!valid) {
        throw const FormatException('bad base-64 character');
      }
      dataChars++;
      buffer.writeCharCode(unit);
    }
    if (dataChars == 0) {
      if (paddingChars > 0) {
        throw const FormatException('bad base-64 padding');
      }
      return Uint8List(0);
    }
    if (paddingChars > 0) {
      final total = dataChars + paddingChars;
      final validPad =
          total % 4 == 0 &&
          ((paddingChars == 1 && dataChars % 4 == 3) ||
              (paddingChars == 2 && dataChars % 4 == 2));
      if (!validPad) {
        throw const FormatException('bad base-64 padding length');
      }
    } else {
      final rem = dataChars % 4;
      if (rem == 1) {
        throw const FormatException('bad base-64 length');
      }
      if (rem == 2) {
        buffer.write('==');
      } else if (rem == 3) {
        buffer.write('=');
      }
    }
    return Uint8List.fromList(base64Decode(buffer.toString()));
  }

  static String _fontErrorMessage(FontError error) => switch (error) {
    FontError_InvalidFormat(:final field0) => field0,
    FontError_LimitExceeded(:final field0) => field0,
    FontError_OutOfRange(:final field0) => field0,
  };

  /// Frozen `Book`/`BookChapter` own variables (#76): `book.getVariable`/
  /// `putVariable`/`variable` and the chapter pair over the row's own keyed
  /// store, which the space keeps in `books.variable`/`chapters.variable` as
  /// JSON text (`ShelfService` writes the row; [SourceHostState] reads and
  /// writes the column through the space's store).
  ///
  /// Entity variables use the snapshot's URL unless a chapter came from a
  /// saved row. In that case the existing row key is authoritative even if the
  /// saved request text resolves differently. The script still sees its own
  /// chapter URL. A chapter binding without its book has no row to address.
  Future<Object?> _handleVariable(
    Object? payload,
    Map<String, Object?> input,
    String sourceRef,
    String? chapterVariableRowKey,
  ) async {
    if (payload is! Map) {
      throw const SourceScriptError('host-input', 'invalid variable call');
    }
    final target = payload['target'];
    if (target != 'book' && target != 'chapter') {
      throw const SourceScriptError('host-input', 'invalid variable target');
    }
    final op = payload['op'];
    final key = payload['key'];
    if (op != 'raw' && key is! String) {
      throw const SourceScriptError('host-input', 'invalid variable key');
    }
    final book = input['book'];
    final chapter = input['chapter'];
    final bookUrl = book is Map && book['bookUrl'] is String
        ? book['bookUrl'] as String
        : null;
    final chapterUrl = chapter is Map && chapter['url'] is String
        ? chapter['url'] as String
        : null;
    final chapterKey = chapterUrl == null || chapterUrl.isEmpty
        ? chapterUrl
        : chapterVariableRowKey ?? chapterUrl;
    final rowKey = target == 'book' ? bookUrl : chapterKey;
    if (bookUrl == null ||
        bookUrl.isEmpty ||
        rowKey == null ||
        rowKey.isEmpty) {
      throw const SourceScriptError('host-input', 'variable row absent');
    }
    // One store answers both the read and the write: the candidate's private
    // draft when the analysis defers entity variables, the space's rows
    // otherwise. [SourceHostState] implements the same interface, so the
    // routing below is one dispatch, not two.
    final store = entityVariables ?? hostState;
    Future<String?> read() => target == 'book'
        ? store.bookVariable(sourceRef, bookUrl)
        : store.chapterVariable(sourceRef, bookUrl, rowKey);

    Future<void> write(String text) => target == 'book'
        ? store.putBookVariable(sourceRef, bookUrl, text)
        : store.putChapterVariable(sourceRef, bookUrl, rowKey, text);

    final raw = await read();
    switch (op) {
      case 'raw':
        return raw;
      case 'get':
        return variableMapOf(raw)[key] ?? '';
      case 'put':
        final map = variableMapOf(raw);
        final value = payload['value'];
        // The frozen write-back shape (`BaseBook.kt:19-31`): a null value
        // removes the key, any other value replaces it, and the column is
        // rewritten only when the map changed — so a delete of a key that was
        // not there leaves the stored text alone. `putVariable` answers true in
        // every case, as the frozen override does.
        final bool changed;
        if (value == null) {
          changed = map.remove(key) != null;
        } else {
          map[key] = '$value';
          changed = true;
        }
        if (changed) await write(variableTextOf(map));
        return true;
      default:
        throw const SourceScriptError('host-method', 'variable op refused');
    }
  }

  /// Frozen `CacheManager`: an entry belongs to the source that wrote it and
  /// outlives this process (ADR 0011 §3). `saveTime` is the entry's deadline,
  /// read by [SourceHostState.expiryOf] so the write and the read cannot
  /// disagree, and a `saveTime` of 0 means permanent. Every read goes through
  /// the same deadline check, typed getters included.
  Future<Object?> _handleCache(Object? payload, String sourceRef) async {
    if (payload is! Map) {
      throw const SourceScriptError('host-input', 'invalid cache call');
    }
    final key = payload['key'];
    if (key is! String) {
      throw const SourceScriptError('host-input', 'invalid cache key');
    }
    switch (payload['op']) {
      case 'put':
      case 'putMemory':
        final saveTime = payload['saveTime'];
        await hostState.putEntry(
          sourceRef,
          key,
          payload['value'],
          saveTime: saveTime is num ? saveTime.toInt() : 0,
        );
        return null;
      case 'get':
      case 'getFromMemory':
      case 'getInt':
      case 'getLong':
      case 'getDouble':
        return hostState.entry(sourceRef, key);
      case 'delete':
      case 'deleteMemory':
        await hostState.deleteEntry(sourceRef, key);
        return null;
      default:
        throw const SourceScriptError('host-method', 'cache op refused');
    }
  }

  /// Frozen `CookieStore`, over the jar this source speaks through: pairs keyed
  /// by registrable domain, filtered by the source's site group (ADR 0011 §3).
  Future<Object?> _handleCookie(Object? payload, SourceCookieJar jar) async {
    if (payload is! Map) {
      throw const SourceScriptError('host-input', 'invalid cookie call');
    }
    final url = payload['url'];
    if (url is! String) {
      throw const SourceScriptError('host-input', 'invalid cookie url');
    }
    switch (payload['op']) {
      case 'getCookie':
        return jar.cookiesFor(url);
      case 'getKey':
        final key = payload['key'];
        if (key is! String) {
          throw const SourceScriptError('host-input', 'invalid cookie key');
        }
        return jar.value(url, key);
      case 'setCookie':
        await jar.set(url, '${payload['cookie'] ?? ''}');
        return null;
      case 'replaceCookie':
        await jar.replace(url, '${payload['cookie'] ?? ''}');
        return null;
      case 'removeCookie':
        await jar.remove(url);
        return null;
      default:
        throw const SourceScriptError('host-method', 'cookie op refused');
    }
  }

  /// Frozen `BaseSource.putLoginHeader`/`getLoginHeader`/`getLoginHeaderMap`/
  /// `removeLoginHeader` (`BaseSource.kt:132-155`): the header text a source
  /// stored under `loginHeader_<sourceKey>`, which every source request then
  /// carries ([SourceHostDispatcher] merges it) and whose `Cookie` entry
  /// replaces the source's cookie-jar entry for its own site.
  Future<Object?> _handleLoginHeader(
    Object? payload,
    String sourceRef,
    SourceCookieJar jar,
  ) async {
    if (payload is! Map) {
      throw const SourceScriptError('host-input', 'invalid loginHeader call');
    }
    switch (payload['op']) {
      case 'get':
        return getSourceLoginHeader(hostState, sourceRef);
      case 'map':
        return getSourceLoginHeaderMap(hostState, sourceRef);
      case 'put':
        final header = payload['header'];
        if (header is! String) {
          throw const SourceScriptError('host-input', 'invalid login header');
        }
        await putSourceLoginHeader(hostState, sourceRef, header, jar);
        return null;
      case 'remove':
        await removeSourceLoginHeader(hostState, sourceRef, jar);
        return null;
      default:
        throw const SourceScriptError('host-method', 'loginHeader op refused');
    }
  }

  /// Frozen `BaseSource.getLoginInfo`/`getLoginInfoMap`/`putLoginInfo`/
  /// `removeLoginInfo` (`BaseSource.kt:160-196`): the login information the
  /// user's form collected, sealed with the installation's own id and owned by
  /// the source that wrote it (ADR 0011 §3). `put` answers the frozen Boolean:
  /// `false` when the installation id cannot carry the AES key, and then nothing
  /// is stored.
  Future<Object?> _handleLoginInfo(Object? payload, String sourceRef) async {
    if (payload is! Map) {
      throw const SourceScriptError('host-input', 'invalid loginInfo call');
    }
    switch (payload['op']) {
      case 'get':
        return getSourceLoginInfo(hostState, sourceRef, androidId);
      case 'map':
        return getSourceLoginInfoMap(hostState, sourceRef, androidId);
      case 'put':
        final info = payload['info'];
        if (info is! String) {
          throw const SourceScriptError('host-input', 'invalid login info');
        }
        return putSourceLoginInfo(hostState, sourceRef, info, androidId);
      case 'remove':
        await removeSourceLoginInfo(hostState, sourceRef);
        return null;
      default:
        throw const SourceScriptError('host-method', 'loginInfo op refused');
    }
  }

  /// Frozen `JsURL`: the frozen `java.toURL` parses with `java.net.URL`. QuickJS
  /// has no `URL` global, so the parse happens here. Query values are decoded
  /// like the frozen constructor does; keys are not, and a pair without `=`
  /// yields an empty value instead of failing.
  Object? _handleUrl(Object? payload) {
    if (payload is! Map) {
      throw const SourceScriptError('host-input', 'invalid url call');
    }
    final raw = payload['url'];
    if (raw is! String) {
      throw const SourceScriptError('host-input', 'invalid url');
    }
    final base = payload['baseUrl'];
    final Uri resolved;
    try {
      final parsed = SourceHttpUri.parse(raw);
      resolved = base is String && base.isNotEmpty
          ? SourceHttpUri.parse(base).resolve(raw)
          : parsed;
    } on FormatException {
      throw SourceScriptError('host-input', 'invalid url: $raw');
    }
    if (resolved.host.isEmpty) {
      throw SourceScriptError('host-input', 'invalid url: $raw');
    }
    final searchParams = <String, String>{};
    if (resolved.hasQuery) {
      for (final pair in resolved.query.split('&')) {
        final equals = pair.indexOf('=');
        final name = equals < 0 ? pair : pair.substring(0, equals);
        final value = equals < 0 ? '' : pair.substring(equals + 1);
        searchParams[name] = Uri.decodeComponent(value);
      }
    }
    final port = resolved.hasPort ? ':${resolved.port}' : '';
    return {
      'host': resolved.host,
      'origin': '${resolved.scheme}://${resolved.host}$port',
      'pathname': resolved.path,
      'searchParams': searchParams,
    };
  }

  /// Frozen `java.log`/`toast`/`longToast`/`logType`. This product has no source
  /// debug console, so the messages are recorded for the caller instead; the
  /// toasts are also shown through [onMessage], rate-limited.
  Object? _handleLog(Object? payload) {
    if (payload is! Map) {
      throw const SourceScriptError('host-input', 'invalid log call');
    }
    final message = payload['message'];
    final kind = '${payload['kind'] ?? 'log'}';
    _record(SourceHostMessage(kind, '$message'));
    if (kind == 'toast' || kind == 'longToast') {
      if (_noticeLimiter.allows(DateTime.now().millisecondsSinceEpoch)) {
        onMessage?.call(SourceHostMessage(kind, '$message'));
      }
    }
    return message;
  }

  /// A member this slice defers refuses by name (ADR 0011 §2/§6): the reason is
  /// written into the source's log and the execution fails with a `policy`
  /// error naming the member, instead of the `TypeError` an undefined member
  /// would produce.
  SourceScriptError _handleRefusal(Object? payload) {
    if (payload is! Map) {
      throw const SourceScriptError('host-input', 'invalid refusal call');
    }
    final member = '${payload['member'] ?? 'unknown'}'.trim();
    final policy = '${payload['policy'] ?? ''}'.trim();
    final message = policy.isEmpty
        ? '$member is deferred: this product does not implement it yet '
              '(ADR 0011)'
        : '$member is deferred: $policy';
    _record(SourceHostMessage('refused', message));
    return SourceScriptError('policy', message);
  }

  /// Appends one message, dropping the oldest entries past the bound.
  void _record(SourceHostMessage message) {
    messages.add(message);
    if (messages.length > sourceMessageLogLimit) {
      messages.removeRange(0, messages.length - sourceMessageLogLimit);
    }
  }

  static SourceScriptError _classify(Object error) {
    if (error is SourceScriptError) return error;
    if (error is SourceRequestCancelled) {
      return const SourceScriptError('cancelled');
    }
    if (error is SourceIoLimitExceeded) {
      return SourceScriptError('${error.direction}-cap');
    }
    if (error is TimeoutException) return const SourceScriptError('timeout');
    if (error is FormatException || error is ArgumentError) {
      return const SourceScriptError('host-input');
    }
    if (error is IOException) return const SourceScriptError('network');
    if (error is JsError_Cancelled) return const SourceScriptError('cancelled');
    // Native setup failures are distinct from source-rule exceptions. The
    // stack/heap variants can also come from those exceptions' name and text.
    if (error is JsError_Context ||
        error is JsError_Storage ||
        error is JsError_Engine) {
      return const SourceScriptError._('js', '', true);
    }
    if (error is JsError) return const SourceScriptError('js');
    return const SourceScriptError('host');
  }

  /// The classification a failure of a script whose own message the caller has
  /// to show gets: every evaluation this runtime runs keeps it — the
  /// `loginCheckJs` hook, the login script and the ordinary rule path, which
  /// [SourceScriptError.inRuleField] then says which rule field it happened in.
  /// The category is what [_classify] reports, with the script's own message
  /// kept so the stage, the login action or the rule field can name what the
  /// script threw. The frozen check's exception is what fails the stage
  /// (`WebBook.kt:71`) and the frozen dialog's is what it toasts, so nothing
  /// here is swallowed.
  static SourceScriptError _classifyScript(Object error) {
    final failure = _classify(error);
    if (failure.category != 'js') return failure;
    final message = error is JsError ? _jsErrorText(error) : null;
    return message == null || message.isEmpty
        ? failure
        : SourceScriptError._('js', message, failure._mustPropagate);
  }

  static String? _jsErrorText(JsError error) => switch (error) {
    JsError_Runtime(:final field0) => field0,
    JsError_Generic(:final field0) => field0,
    JsError_Type(:final field0) => field0,
    JsError_Reference(:final field0) => field0,
    JsError_Bridge(:final field0) => field0,
    JsError_MemoryLimit(:final field0) => field0,
    JsError_StackOverflow(:final field0) => field0,
    JsError_Syntax(:final message) => message,
    _ => null,
  };

  String _wrap(
    String source,
    Map<String, Object?> input, {
    bool checkResponse = false,
    bool elementsResult = false,
    int? initialResponseHandle,
  }) {
    if (checkResponse) {
      return '__liberCheckResponse(($_facade), ${jsonEncode(input)}, ${jsonEncode(source)}, '
          'false, ${domEvaluator != null}, ${initialResponseHandle ?? "null"})';
    }
    final run =
        '__liberRun(($_facade), ${jsonEncode(input)}, ${jsonEncode(source)}, '
        '$checkResponse, ${elementsResult && !checkResponse}, ${domEvaluator != null})';
    return run;
  }

  Future<String> _expandHostUrl(
    String rawUrl,
    BigInt requestId,
    Map<String, Object?> outerInput,
    SourceCancellation token, {
    bool allowUrlOptions = false,
    bool chapterTitle = false,
  }) async {
    final url = await expandSourceUrl(
      rawUrl,
      (script, result) async =>
          await _evaluateNested(script, result, requestId, outerInput, token),
    );
    // Frozen `java.get`/`head`/`post` hand the URL text to Jsoup
    // (`JsExtensions.kt:131-160`), which parses no option tail; a URL that
    // carries one keeps this product's existing refusal by name. `java.ajax`,
    // `java.ajaxAll` and `java.connect` build an `AnalyzeUrl` and parse its tail.
    if (!allowUrlOptions && (url.contains(',{') || url.contains(', {'))) {
      throw SourceScriptError._(
        'host-input',
        'nested URL options unsupported',
        chapterTitle,
      );
    }
    return url;
  }

  /// One nested script evaluation on this execution's own bridge: what a
  /// `{{…}}`/`@js:` URL segment and a URL option's `js` run as.
  Future<Object?> _evaluateNested(
    String script,
    Object? result,
    BigInt requestId,
    Map<String, Object?> outerInput,
    SourceCancellation token,
  ) async {
    token.throwIfCancelled();
    final value = await evalBridgeRequestGlobal(
      id: requestId,
      source: _wrap(script, {
        'sourceKey': outerInput['sourceKey'],
        'source': outerInput['source'],
        'headers': outerInput['headers'],
        'key': null,
        'page': null,
        'baseUrl': '',
        'result': result,
      }),
    );
    token.throwIfCancelled();
    final decoded = value.value;
    if (utf8.encode(jsonEncode(decoded)).length > maxHostBytes) {
      throw const SourceScriptError('host-output-cap');
    }
    return decoded;
  }

  /// One `Jsoup.parse`/node operation (#100) over the analysis's own HTML tree.
  /// The member routes to the pipeline's [domEvaluator] — the Rust HTML adapter
  /// the rest of that analysis reads with — so the façade never starts a second
  /// parser; a runtime that owns no such tree refuses by name.
  Future<Object?> _handleDom(Object? payload) async {
    if (payload is! Map) {
      throw const SourceScriptError('host-input', 'invalid dom call');
    }
    final op = switch ('${payload['op']}') {
      'count' => SourceDomOp.count,
      'extract' => SourceDomOp.extract,
      'attribute' => SourceDomOp.attribute,
      _ => throw const SourceScriptError('host-method', 'dom op refused'),
    };
    final html = payload['html'];
    if (html is! String) {
      throw const SourceScriptError('host-input', 'invalid dom html');
    }
    final rule = payload['rule'];
    final extract = payload['extract'];
    final evaluator = domEvaluator;
    if (evaluator == null) {
      throw _refuseMember(
        'Jsoup',
        'Jsoup.parse/select/selectFirst/attr/text 需要一个 HTML 分析树：'
            '这次求值没有 HTML 规则字段的读取路径（ADR 0012）',
      );
    }
    return evaluator(
      SourceDomRead(
        op: op,
        html: html,
        selection: sourceDomSelectionOf({
          if (payload.containsKey('selection'))
            '__selection': payload['selection']
          else
            '__rule': rule,
        }),
        extract: extract is String ? extract : 'text',
      ),
    );
  }

  /// Frozen `AnalyzeRule.getString`/`getStringList`/`getElement`/
  /// `getElements` (`AnalyzeRule.kt:166,246,259,328,363`): one rule read
  /// against the analysis's content object by the pipeline that owns that
  /// analysis ([ruleEvaluator]) — the member is that pipeline's own rule path,
  /// not a second engine, so the source's variables, book/chapter snapshots and
  /// host surface are the ones the rule field already runs in.
  ///
  /// The content is the object the source passed, or the `src` binding of the
  /// rule field the script runs in: the frozen `AnalyzeRule.evalJS` binds its
  /// own `content` as `src` (`AnalyzeRule.kt:759`), and the pipelines bind the
  /// content a field is being read against. With neither, the frozen's
  /// `content == null` branch answers its empty result and reads nothing
  /// (`AnalyzeRule.kt:196-200,267-289,335-338,370-373`).
  Future<Object?> _handleRule(
    Object? payload,
    BigInt requestId,
    Map<String, Object?> input,
    SourceCancellation token,
  ) async {
    if (payload is! Map) {
      throw const SourceScriptError('host-input', 'invalid rule call');
    }
    final member = payload['member'] is String
        ? payload['member'] as String
        : 'java.getString';
    final form = switch ('${payload['form']}') {
      'string' => SourceRuleForm.string,
      'stringList' => SourceRuleForm.stringList,
      'element' => SourceRuleForm.element,
      'elements' => SourceRuleForm.elements,
      _ => throw const SourceScriptError('host-method', 'rule form refused'),
    };
    final rule = payload['rule'];
    if (rule is! String || rule.isEmpty) {
      throw const SourceScriptError('host-input', 'invalid rule');
    }
    final content = payload['content'] ?? input['src'];
    if (content == null) {
      return switch (form) {
        SourceRuleForm.string => '',
        SourceRuleForm.stringList => null,
        SourceRuleForm.element => null,
        SourceRuleForm.elements => const <Object?>[],
      };
    }
    final evaluator = ruleEvaluator;
    if (evaluator == null) {
      throw _refuseMember(
        member,
        '$member 需要一个规则求值器：这次求值没有书源规则字段的读取路径（ADR 0012）',
      );
    }
    try {
      return await evaluator(
        SourceRuleRead(
          member: member,
          form: form,
          rule: rule,
          content: content,
          analysisContent: input['src'],
          evaluateScript: (script, result) => _evaluateRuleScript(
            script,
            result,
            requestId,
            input,
            token,
            elementsResult: form == SourceRuleForm.elements,
          ),
        ),
      );
    } on SourceScriptError {
      rethrow;
    } on Object catch (error) {
      // The reader's own refusal belongs to the source, which reads it through
      // the bridge: the classification is kept and its message carried, so a
      // rule the adapter cannot run names itself instead of arriving as a bare
      // category.
      final failure = _classifyScript(error);
      throw SourceScriptError._(
        failure.category,
        failure.message.isEmpty ? '$member: $error' : failure.message,
        failure._mustPropagate,
      );
    }
  }

  /// One `@js:`/`<js>` segment of a rule a member asked for, on the running
  /// execution's own bridge (like a URL segment's `{{…}}`): the frozen
  /// `AnalyzeRule.evalJS` runs it in the analysis's scope, with the value the
  /// previous segment produced as `result` and the analysis's content still
  /// bound as `src`.
  Future<Object?> _evaluateRuleScript(
    String script,
    Object? result,
    BigInt requestId,
    Map<String, Object?> outerInput,
    SourceCancellation token, {
    bool elementsResult = false,
  }) async {
    token.throwIfCancelled();
    final value = await evalBridgeRequestGlobal(
      id: requestId,
      source: _wrap(script, {
        ...outerInput,
        'result': result,
      }, elementsResult: elementsResult),
    );
    token.throwIfCancelled();
    final decoded = value.value;
    if (utf8.encode(jsonEncode(decoded)).length > maxHostBytes) {
      throw const SourceScriptError('host-output-cap');
    }
    return decoded;
  }

  /// BaseSource.kt:103-130: evaluate the header afresh, tolerate malformed
  /// JSON, and add User-Agent only if no case-insensitive slot exists.
  ///
  /// `hasLoginHeader` is the frozen `getHeaderMap` argument: with it, the stored
  /// login header is merged last — after the source's own rule and the default
  /// user agent — which is what the frozen `AnalyzeUrl` asks for and what
  /// `source.getHeaderMap(true)` reads.
  Future<Map<String, String?>> _headers(
    Map<String, Object?> input,
    BigInt requestId,
    SourceCancellation token, {
    bool hasLoginHeader = false,
  }) async {
    final source = input['source'];
    final raw = source is Map ? source['header'] : null;
    Object? value = raw;
    if (raw is String) {
      String? script;
      if (raw.toLowerCase().startsWith('@js:')) {
        script = raw.substring(4);
      } else if (raw.toLowerCase().startsWith('<js>')) {
        final end = raw.lastIndexOf('<');
        if (end > 4) script = raw.substring(4, end);
      }
      if (script != null) {
        token.throwIfCancelled();
        try {
          value = (await evalBridgeRequestGlobal(
            id: requestId,
            source: _wrap(script, {
              'sourceKey': input['sourceKey'],
              'source': source,
              'headers': const <String, String>{},
            }),
          )).value;
        } on JsError {
          token.throwIfCancelled();
          value = null;
        }
      }
    }
    final headers = <String, String?>{};
    try {
      final parsed = value is String ? jsonDecode(value) : null;
      if (parsed is Map &&
          parsed.values.every(
            (v) => v == null || v is String || v is num || v is bool,
          )) {
        for (final entry in parsed.entries) {
          headers['${entry.key}'] = entry.value == null
              ? null
              : '${entry.value}';
        }
      }
    } on FormatException {
      // The frozen Gson failure leaves the default header map intact.
    }
    if (!headers.keys.any((key) => key.toLowerCase() == 'user-agent')) {
      headers['User-Agent'] = sourceDefaultUserAgent;
    }
    if (hasLoginHeader) {
      final sourceRef = input['sourceKey'] is String
          ? input['sourceKey'] as String
          : '';
      final login = await getSourceLoginHeaderMap(hostState, sourceRef);
      if (login != null) headers.addAll(login);
    }
    token.throwIfCancelled();
    return headers;
  }

  Future<Object?> _dispatch(
    SourceHostDispatcher? host,
    Object? payload,
    BigInt requestId,
    Map<String, Object?> outerInput,
    SourceCancellation token, {
    required bool chapterTitle,
    _StageResponseProvenance? provenance,
  }) async {
    if (host == null || payload is! Map) {
      throw const SourceScriptError('host-method', 'request unavailable');
    }
    final method = payload['method'];
    final rawUrl = payload['url'];
    if (method is! String || rawUrl is! String) {
      throw const SourceScriptError('host-input', 'invalid request');
    }
    final url = await _expandHostUrl(
      rawUrl,
      requestId,
      outerInput,
      token,
      chapterTitle: chapterTitle,
    );
    final rawHeaders = payload['headers'] ?? const <String, String>{};
    if (rawHeaders is! Map ||
        rawHeaders.entries.any((e) => e.key is! String || e.value is! String)) {
      throw const SourceScriptError('host-input', 'invalid headers');
    }
    final headers = Map<String, String>.from(rawHeaders);
    final body = payload['body'];
    if (body != null && body is! String) {
      throw const SourceScriptError('host-input');
    }
    final response = switch (method) {
      'GET' => await host.get(url, headers: headers),
      'HEAD' => await host.head(url, headers: headers),
      'POST' => await host.post(url, body as String? ?? '', headers: headers),
      _ => throw const SourceScriptError('host-method', 'HTTP method refused'),
    };
    return _responseJson(response, provenance: provenance);
  }

  Future<Object?> _handleConnect(
    SourceHostDispatcher? host,
    Object? payload,
    BigInt requestId,
    Map<String, Object?> input,
    SourceCancellation token, {
    _StageResponseProvenance? provenance,
  }) async {
    if (host == null || payload is! Map || payload['url'] is! String) {
      throw const SourceScriptError('host-input', 'invalid connect call');
    }
    final rawHeaders = payload['headers'];
    if (rawHeaders != null &&
        (rawHeaders is! Map ||
            rawHeaders.entries.any(
              (e) => e.key is! String || e.value is! String,
            ))) {
      throw const SourceScriptError('host-input', 'invalid headers');
    }
    // Frozen `AnalyzeUrl` chooses the explicit map or evaluates source headers
    // in its constructor, before `initUrl()` expands URL scripts.
    final declared = rawHeaders == null
        ? await _headers(input, requestId, token, hasLoginHeader: true)
        : Map<String, String>.from(rawHeaders as Map);
    final request = await _shapeAnalyzeUrlRequest(
      payload['url'] as String,
      requestId,
      input,
      token,
      explicitHeaders: {
        for (final entry in declared.entries)
          if (entry.value != null) entry.key: entry.value!,
      },
      member: 'java.connect',
    );
    final response = await host.request(
      request.method,
      request.url,
      headers: request.headers,
      body: request.body,
      retry: request.retry,
    );
    return _responseJson(response, provenance: provenance);
  }

  /// Frozen `JsExtensions.ajax` (`help/JsExtensions.kt:91-105`): one
  /// `AnalyzeUrl` built from the URL — its `,{…}` option tail included — whose
  /// `getStrResponse().body` is the answer. The frozen failure fallback (a
  /// stack trace as the body, `:104-106`) is a recorded divergence: a failure
  /// here fails the execution with its own error.
  Future<Object?> _handleAjax(
    SourceHostDispatcher? host,
    Object? payload,
    BigInt requestId,
    Map<String, Object?> input,
    SourceCancellation token, {
    _StageResponseProvenance? provenance,
  }) async {
    if (host == null || payload is! String) {
      throw const SourceScriptError('host-input', 'invalid ajax url');
    }
    final request = await _shapeAnalyzeUrlRequest(
      payload,
      requestId,
      input,
      token,
      member: 'java.ajax',
    );
    final response = await host.request(
      request.method,
      request.url,
      headers: request.headers,
      body: request.body,
      retry: request.retry,
    );
    return _responseJson(response, provenance: provenance);
  }

  /// Frozen `JsExtensions.ajaxAll` (`help/JsExtensions.kt:111-125`): one
  /// `AnalyzeUrl` per URL, so each entry keeps its own options, sent as one
  /// ordered batch.
  Future<Object?> _handleAjaxAll(
    SourceHostDispatcher? host,
    Object? payload,
    BigInt requestId,
    Map<String, Object?> input,
    SourceCancellation token, {
    _StageResponseProvenance? provenance,
  }) async {
    if (host == null || payload is! Map || payload['urls'] is! List) {
      throw const SourceScriptError('host-input', 'invalid ajaxAll call');
    }
    final rawUrls = payload['urls'] as List;
    if (rawUrls.any((url) => url is! String)) {
      throw const SourceScriptError('host-input', 'invalid ajaxAll url');
    }
    final requests = <SourceBatchRequest>[];
    for (final url in rawUrls.cast<String>()) {
      final shaped = await _shapeAnalyzeUrlRequest(
        url,
        requestId,
        input,
        token,
        member: 'java.ajaxAll',
      );
      requests.add((
        method: shaped.method,
        url: shaped.url,
        headers: shaped.headers,
        body: shaped.body,
        retry: shaped.retry,
      ));
    }
    final responses = await host.ajaxAll(requests);
    return [
      for (final response in responses)
        _responseJson(response, provenance: provenance),
    ];
  }

  /// The shaped request one `java.ajax`/`java.ajaxAll`/`java.connect` URL
  /// becomes: expanded text, then its `,{…}` option tail read through
  /// the same [SourceUrlOptions] model the stages use,
  /// and the same request shaping ([sourceRequestShape]) — `method`, `body`,
  /// `charset`, `headers` and `retry` apply (`AnalyzeUrl.kt:208-334`).
  Future<
    ({
      String url,
      String method,
      String? body,
      Map<String, String> headers,
      int retry,
    })
  >
  _shapeAnalyzeUrlRequest(
    String rawUrl,
    BigInt requestId,
    Map<String, Object?> input,
    SourceCancellation token, {
    Map<String, String>? explicitHeaders,
    required String member,
  }) async {
    final expanded = await _expandHostUrl(
      rawUrl,
      requestId,
      input,
      token,
      allowUrlOptions: true,
    );
    final ({String path, String tail, SourceUrlOptions options}) split;
    try {
      split = splitSourceUrlOptions(expanded);
    } on UnsupportedError catch (error) {
      throw _refuseUrlOption(member, '${error.message}');
    } on FormatException catch (error) {
      throw _refuseUrlOption(member, error.message);
    }
    final options = split.options;
    if (options.webView) {
      throw _refuseUrlOption(
        member,
        'webView: true 需要阶段请求的 WebView 路径（ADR 0011 §4）',
      );
    }
    final script = options.js;
    final target = script == null
        ? split.path
        : '${await _evaluateNested(script, split.path, requestId, input, token)}';
    final declared =
        explicitHeaders ??
        await _headers(
          input,
          requestId,
          token,
          // An `AnalyzeUrl` starts with the source header map unless `connect`
          // supplied an explicit header map (`AnalyzeUrl.kt:123-130`).
          hasLoginHeader: true,
        );
    final headers = <String, String>{
      for (final entry in declared.entries)
        if (entry.value != null) entry.key: entry.value!,
      ...options.headers,
    };
    final (method: method, body: body, headers: extra) =
        await sourceRequestShape(options, headers);
    return (
      url: options.isPost
          ? target
          : await encodeSourceQuery(target, charset: options.charset),
      method: method,
      body: body,
      headers: mergeSourceRequestHeaders(headers, extra),
      retry: options.retry,
    );
  }

  /// A URL option this host-request path cannot apply refuses
  /// by name, into the source log, like every other unsupported member.
  SourceScriptError _refuseUrlOption(String member, String policy) =>
      _refuseMember(
        member,
        // The member exists; what cannot be served is this URL's option, so the
        // message does not report the member as unimplemented.
        '$member(url, {…}) 的 URL 选项无法应用：$policy',
      );

  /// Frozen `AnalyzeUrl.getStrResponse`/`getResponse` (`AnalyzeUrl.kt:465-526`):
  /// the stage's own request repeated, answered as the response object the
  /// check script reads.
  Future<Object?> _handleStageResend(
    SourceStageRequest? stage,
    _StageResponseProvenance? provenance,
  ) async {
    if (stage == null) throw _refuseStageRequest('java.getStrResponse');
    final response = await stage.resend();
    return provenance?.encode(response) ?? response.toJson();
  }

  /// Frozen `AnalyzeUrl.initUrl` (`AnalyzeUrl.kt:139`): the stage's address
  /// analysis re-run, so the requests the check makes after it use the result.
  Future<Object?> _handleStageInitUrl(SourceStageRequest? stage) async {
    if (stage == null) throw _refuseStageRequest('java.initUrl');
    await stage.reanalyze();
    return null;
  }

  /// The stage request surface belongs to the `loginCheckJs` hook; a rule script
  /// that asks for it refuses by name instead of failing as a `TypeError`.
  SourceScriptError _refuseStageRequest(String member) => _handleRefusal({
    'member': member,
    'policy': '只有书源 loginCheckJs 钩子持有阶段请求（#59）',
  });

  static Map<String, Object?> _responseJson(
    SourceHttpResponse response, {
    _StageResponseProvenance? provenance,
  }) => provenance != null
      ? provenance.encode(
          SourceStageResponse(
            body: response.body,
            url: response.url,
            statusCode: response.statusCode,
            headers: response.headers,
            httpResponse: (
              statusCode: response.statusCode,
              bodyByteLength: response.bodyByteLength,
              url: response.url,
            ),
            wasRedirected: response.wasRedirected,
          ),
        )
      : {
          'statusCode': response.statusCode,
          'headers': response.headers,
          'body': response.body,
          'url': response.url.toString(),
        };

  /// The JavaScript surface one source sees: the frozen runtime's bindings
  /// (`AnalyzeUrl.buildScriptBindings` plus `JsExtensions`), with the host
  /// half bridged into Dart.
  static const _facade = r'''
(input, checkResponse, collectionToken, htmlDom, responseTrust, fontRegistry, callActive, bindCall) => {
  const bridge = responseTrust ? null : fjs.bridge_call;
  const call = responseTrust ? responseTrust.call : (method, payload) =>
    JSON.parse(bridge(JSON.stringify({method: method, payload: payload}))).value;
  if (bindCall) bindCall(call);
  const fontCall = callActive || call;
  // The frozen `StrResponse.headers()` is an OkHttp `Headers`: `headers().get(name)
  // is case-insensitive and answers the first value, and a script that indexes
  // the object directly (`headers()["x-path"]`) sees the same values.
  function responseHeaders(values) {
    const source = values && typeof values === 'object' ? values : {};
    const get = name => {
      const wanted = String(name).toLowerCase();
      for (const key in source) {
        if (key.toLowerCase() !== wanted) continue;
        const value = source[key];
        if (Array.isArray(value)) return value.length ? String(value[0]) : null;
        return value === null || value === undefined ? null : String(value);
      }
      return null;
    };
    return Object.freeze({...source, get: get});
  }
  // A response as a source reads it, tagged (`__response`) so the
  // `loginCheckJs` boundary can tell it from any other value the script
  // returned, the way the frozen `as StrResponse` cast does.
  function response(value, initial) {
    const packet = responseTrust ? responseTrust.read(value, initial === true) : {payload:value, handle:null};
    const result = packet.payload;
    const wrapper = (responseTrust ? responseTrust.freeze : Object.freeze)({
      body: () => result.body,
      code: () => result.statusCode,
      url: () => result.url,
      headers: () => responseHeaders(result.headers),
      raw: () => Object.freeze({request: () => Object.freeze({url: () => result.url})}),
      __response: () => result
    });
    if (responseTrust) responseTrust.register(wrapper, result, packet.handle);
    return wrapper;
  }
  // The frozen check script's `java` is the stage's own `AnalyzeUrl`
  // (`AnalyzeUrl.kt:139,465-526`): these two members repeat the stage request
  // and re-run its address analysis, and they belong to the `loginCheckJs`
  // hook, which is the one evaluation the pipeline hands that request to.
  const refuseStage = member => call('refuse', {
    member: member,
    policy: 'the stage request surface belongs to a loginCheckJs hook (#59)'
  });
  const stageResponse = member => checkResponse
    ? response(call('stageResend', null))
    : refuseStage(member);
  function connectHeaders(headers) {
    if (typeof headers === 'string') {
      try {
        const parsed = JSON.parse(headers);
        if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) return parsed;
      } catch (_) {}
      return null;
    }
    return headers == null ? null : headers;
  }
  function request(method, url, body, headers) {
    const result = call('request', {
      method, url:String(url), body, headers:headers || input.headers || {}
    });
    return response(result);
  }

  const utf8Encode = text => {
    const out = [];
    for (const ch of text) {
      const code = ch.codePointAt(0);
      if (code < 0x80) out.push(code);
      else if (code < 0x800) out.push(0xc0 | (code >> 6), 0x80 | (code & 63));
      else if (code < 0x10000) out.push(0xe0 | (code >> 12), 0x80 | ((code >> 6) & 63), 0x80 | (code & 63));
      else out.push(0xf0 | (code >> 18), 0x80 | ((code >> 12) & 63), 0x80 | ((code >> 6) & 63), 0x80 | (code & 63));
    }
    return out;
  };
  const utf8Decode = bytes => {
    let out = '';
    let index = 0;
    while (index < bytes.length) {
      const first = bytes[index] & 0xff;
      let code = first;
      let extra = 0;
      if (first >= 0xf0) { code = first & 7; extra = 3; }
      else if (first >= 0xe0) { code = first & 15; extra = 2; }
      else if (first >= 0xc0) { code = first & 31; extra = 1; }
      let valid = true;
      if (index + extra >= bytes.length) valid = false;
      else {
        for (let k = 1; k <= extra; k++) {
          const next = bytes[index + k] & 0xff;
          if ((next & 0xc0) !== 0x80) { valid = false; break; }
          code = (code << 6) | (next & 63);
        }
      }
      if (!valid) { out += '\ufffd'; index += 1; continue; }
      out += String.fromCodePoint(code);
      index += extra + 1;
    }
    return out;
  };
  const base64Encode = (bytes, flags) => {
    const standard = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
    const urlSafe = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
    const alphabet = (flags & 8) ? urlSafe : standard;
    let out = '';
    for (let index = 0; index < bytes.length; index += 3) {
      const a = bytes[index] & 0xff;
      const b = index + 1 < bytes.length ? bytes[index + 1] & 0xff : null;
      const c = index + 2 < bytes.length ? bytes[index + 2] & 0xff : null;
      out += alphabet[a >> 2];
      out += alphabet[((a & 3) << 4) | (b === null ? 0 : b >> 4)];
      out += b === null ? '=' : alphabet[((b & 15) << 2) | (c === null ? 0 : c >> 6)];
      out += c === null ? '=' : alphabet[c & 63];
    }
    if (flags & 1) out = out.replace(/=+$/, '');
    if (!(flags & 2)) {
      const breakLine = (flags & 4) ? '\r\n' : '\n';
      let wrapped = '';
      for (let index = 0; index < out.length; index += 76) {
        wrapped += (index === 0 ? '' : breakLine) + out.substring(index, index + 76);
      }
      out = wrapped;
    }
    return out;
  };
  const base64Decode = (text, flags) => {
    const standard = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
    const cleaned = String(text).replace(/\s+/g, '');
    const out = [];
    let buffer = 0;
    let bits = 0;
    for (const ch of cleaned) {
      if (ch === '=') break;
      let value = standard.indexOf(ch);
      if (value < 0 && ch === '-') value = 62;
      if (value < 0 && ch === '_') value = 63;
      if (value < 0) throw new Error('invalid base64');
      buffer = (buffer << 6) | value;
      bits += 6;
      if (bits >= 8) {
        bits -= 8;
        out.push((buffer >> bits) & 0xff);
      }
    }
    return out;
  };
  const hexDecode = hex => {
    const text = String(hex).replace(/\s+/g, '');
    if (text.length % 2 !== 0) throw new Error('invalid hex');
    const out = [];
    for (let index = 0; index < text.length; index += 2) {
      const byte = parseInt(text.substring(index, index + 2), 16);
      if (Number.isNaN(byte)) throw new Error('invalid hex');
      out.push(byte);
    }
    return out;
  };

  const sourceFields = input.source || {};
  const unavailable = member => call('refuse', {
    member,
    policy: 'a book/chapter snapshot exposes only the fields its stage produced (#43)'
  });
  // Frozen `Book`/`BookChapter` own variables (`Book.kt:115,137`,
  // `BookChapter.kt:58,72`): the row's own keyed store. `getVariable(key)` is
  // the map's value or the empty string, `putVariable(key, value)` always
  // answers the frozen `true` (`BaseBook.kt:19-31`), and a null value deletes
  // the key. The raw `variable` column text is the `variable` property, read
  // from the host on each access so it reflects what was just written. The
  // frozen property also has a setter; assigning it refuses by name, because
  // the frozen's map is parsed lazily and would not see the new text (#76).
  const variableMembers = name => ({
    getVariable: key => call('variable', {target:name, op:'get', key:String(key)}),
    putVariable: (key, value) => call('variable', {
      target:name, op:'put', key:String(key),
      value: value === null || value === undefined ? null : String(value)
    })
  });
  const snapshot = (name, value) => {
    if (value === null || value === undefined) return null;
    const fields = {...value};
    const target = {...fields, ...variableMembers(name)};
    Object.defineProperty(target, 'variable', {
      enumerable: true,
      get: () => call('variable', {target:name, op:'raw'})
    });
    return new Proxy(Object.freeze(target), {
      get: (frozen, key) => {
        if (typeof key === 'symbol') return undefined;
        if (key === 'toJSON') return () => ({...fields});
        if (Object.prototype.hasOwnProperty.call(frozen, key)) return frozen[key];
        return unavailable(name + '.' + String(key));
      },
      set: (_, key) => unavailable(name + '.' + String(key)),
      defineProperty: (_, key) => unavailable(name + '.' + String(key)),
      deleteProperty: (_, key) => unavailable(name + '.' + String(key))
    });
  };
  const book = snapshot('book', input.book);
  const chapter = snapshot('chapter', input.chapter);
  // The frozen `BaseSource.getHeaderMap`/`getLoginHeaderMap`/`getLoginInfoMap`
  // (`BaseSource.kt:103-196`) answer Java `Map` objects. A source script reads
  // them with the Java `Map.get(key)` — a `loginUrl` script's
  // `source.getLoginInfoMap().get('user')` is the frozen idiom — and the
  // frozen header-map scripts iterate `map.keySet().iterator()` with
  // `hasNext()`/`next()`. This bridge answers plain JSON objects, so the three
  // returns carry those local lookups: bracket access, `JSON.stringify` output
  // and a data key literally named `get` keep the plain object's behaviour,
  // `.get(name)` answers the frozen map's own value or null, and
  // `keySet().iterator()` visits keys in JavaScript enumeration order. A map
  // whose own data has a `get` or `keySet` key keeps that data — the Java
  // method cannot be reached on such a map here, a recorded tradeoff for those
  // names only (#137).
  const javaMap = value => {
    if (value === null || typeof value !== 'object' || Array.isArray(value)) {
      return value;
    }
    const keySet = () => ({
      iterator: () => {
        const keys = Object.keys(value);
        let index = 0;
        return {
          hasNext: () => index < keys.length,
          next: () => {
            if (index >= keys.length) throw new Error('keySet iterator exhausted');
            return keys[index++];
          }
        };
      }
    });
    return new Proxy(value, {
      get: (target, key) => {
        if (typeof key === 'symbol' ||
            Object.prototype.hasOwnProperty.call(target, key)) {
          return target[key];
        }
        if (key === 'get') {
          return name => Object.prototype.hasOwnProperty.call(target, name)
            ? target[name] : null;
        }
        if (key === 'keySet') return keySet;
        return target[key];
      }
    });
  };
  const source = Object.freeze({
    ...sourceFields,
    getKey: () => input.sourceKey,
    getName: () => sourceFields.bookSourceName || '',
    getTag: () => sourceFields.bookSourceName || '',
    getHeaderMap: (...args) => {
      if (args.length > 1) throw new Error('source.getHeaderMap expects zero or one argument');
      if (args[0]) return javaMap(call('headers', {hasLoginHeader: true}));
      return javaMap(call('headers', null));
    },
    // Frozen `BaseSource.getLoginHeader`/`putLoginHeader`/`removeLoginHeader`
    // (`BaseSource.kt:132-155`) and `getLoginInfo`/`putLoginInfo`/
    // `removeLoginInfo` (`:160-196`): the login state the source's own scripts
    // read and write, which is what a `loginUrl` script stores a session with.
    getLoginHeader: () => call('loginHeader', {op:'get'}),
    getLoginHeaderMap: () => javaMap(call('loginHeader', {op:'map'})),
    putLoginHeader: header => { call('loginHeader', {op:'put', header:String(header)}); },
    removeLoginHeader: () => { call('loginHeader', {op:'remove'}); },
    getLoginInfo: () => call('loginInfo', {op:'get'}),
    getLoginInfoMap: () => javaMap(call('loginInfo', {op:'map'})),
    putLoginInfo: info => call('loginInfo', {op:'put', info:String(info)}),
    removeLoginInfo: () => { call('loginInfo', {op:'remove'}); },
    getVariable: () => call('cache', {op:'get', key:'sourceVariable_' + input.sourceKey}) || '',
    // Frozen `BaseSource.setVariable` (`BaseSource.kt:200-212`): the same
    // `sourceVariable_<key>` entry `getVariable` reads, and a null deletes it.
    setVariable: value => {
      if (value === null || value === undefined) {
        call('cache', {op:'delete', key:'sourceVariable_' + input.sourceKey});
        return;
      }
      call('cache', {op:'put', key:'sourceVariable_' + input.sourceKey, value:String(value)});
    },
    put: (key, value) => call('cache', {op:'put', key:'v_' + input.sourceKey + '_' + key, value:String(value)}),
    get: key => call('cache', {op:'get', key:'v_' + input.sourceKey + '_' + key}) || ''
  });

  const pad = (value, size) => String(value).padStart(size, '0');
  const numeric = value => {
    if (value === null || value === undefined) return null;
    const parsed = Number(value);
    return Number.isNaN(parsed) ? null : parsed;
  };
  const formatPattern = (format, values) => {
    let out = format;
    for (const key of ['yyyy', 'MM', 'dd', 'HH', 'mm', 'ss']) {
      out = out.split(key).join(values[key]);
    }
    return out;
  };
  const formatTime = (date, format, offsetHours) => {
    if (!offsetHours) {
      return formatPattern(format, {
        yyyy: String(date.getFullYear()), MM: pad(date.getMonth() + 1, 2),
        dd: pad(date.getDate(), 2), HH: pad(date.getHours(), 2),
        mm: pad(date.getMinutes(), 2), ss: pad(date.getSeconds(), 2)
      });
    }
    const shifted = new Date(date.getTime() + offsetHours * 3600000);
    return formatPattern(format, {
      yyyy: String(shifted.getUTCFullYear()), MM: pad(shifted.getUTCMonth() + 1, 2),
      dd: pad(shifted.getUTCDate(), 2), HH: pad(shifted.getUTCHours(), 2),
      mm: pad(shifted.getUTCMinutes(), 2), ss: pad(shifted.getUTCSeconds(), 2)
    });
  };
  const uuid = () => {
    const hex = '0123456789abcdef';
    let out = '';
    for (let index = 0; index < 32; index++) {
      out += hex[Math.floor(Math.random() * 16)];
      if (index === 7 || index === 11 || index === 15 || index === 19) out += '-';
    }
    return out;
  };
  const toUrl = (url, baseUrl) => {
    const parsed = call('url', {url: url, baseUrl: baseUrl});
    if (parsed === null || parsed === undefined) throw new Error('invalid url: ' + url);
    return Object.freeze({
      host: parsed.host,
      origin: parsed.origin,
      pathname: parsed.pathname,
      searchParams: parsed.searchParams
    });
  };
  // StringUtils.kt:133-218: retain Int overflow and the trailing shorthand.
  const toNumChapter = text => {
    const match = /(第)(.+?)(章)/.exec(text);
    if (!match) return text;
    const digits = Array.from(match[2], ch => {
      const code = ch.charCodeAt(0);
      return code === 12288 ? ' ' : code >= 65281 && code <= 65374
        ? String.fromCharCode(code - 65248) : ch;
    }).join('').replace(/[ \t\n\x0b\f\r]+/g, '');
    let value = Number(digits);
    if (!/^[+-]?[0-9]+$/.test(digits) || value < -2147483648 || value > 2147483647) {
      const numbers = {零:0, 〇:0, 一:1, 二:2, 两:2, 三:3, 四:4, 五:5,
        六:6, 七:7, 八:8, 九:9, 壹:1, 贰:2, 叁:3, 肆:4, 伍:5,
        陆:6, 柒:7, 捌:8, 玖:9, 十:10, 拾:10, 百:100, 佰:100,
        千:1000, 仟:1000, 万:10000, 亿:100000000};
      let result = 0, tmp = 0, billion = 0;
      value = 0;
      for (let i = 0; i < digits.length; i++) {
        const n = numbers[digits[i]];
        if (n === undefined) { value = -1; break; }
        if (n === 100000000) {
          result = Math.imul((result + tmp) | 0, n);
          billion = (Math.imul(billion, n) + result) | 0;
          result = 0; tmp = 0;
        } else if (n === 10000) {
          result = Math.imul((result + tmp) | 0, n); tmp = 0;
        } else if (n >= 10) {
          if (tmp === 0) tmp = 1;
          result = (result + Math.imul(n, tmp)) | 0; tmp = 0;
        } else {
          tmp = i >= 2 && i === digits.length - 1 && numbers[digits[i - 1]] > 10
            ? Math.trunc(Math.imul(n, numbers[digits[i - 1]]) / 10)
            : (Math.imul(tmp, 10) + n) | 0;
        }
        value = (result + tmp + billion) | 0;
      }
    }
    return match[1] + String(value) + match[3];
  };
  const encodeUriJava = text => {
    let out = '';
    for (const byte of utf8Encode(text)) {
      const ch = String.fromCharCode(byte);
      if ((byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90) ||
          (byte >= 97 && byte <= 122) ||
          ch === '.' || ch === '-' || ch === '*' || ch === '_') {
        out += ch;
      } else if (ch === ' ') {
        out += '+';
      } else {
        out += '%' + byte.toString(16).toUpperCase().padStart(2, '0');
      }
    }
    return out;
  };
  const htmlFormat = html => {
    const stripped = html
      .replace(/(&nbsp;)+/g, ' ')
      .replace(/(&ensp;|&emsp;)/g, ' ')
      .replace(/(&thinsp;|&zwnj;|&zwj;|\u2009|\u200C|\u200D)/g, '')
      .replace(/<\/?(?:div|p|br|hr|h\d|article|dd|dl)[^>]*>/g, '\n')
      .replace(/<!--[^>]*-->/g, '')
      .replace(/<\/?(?!img)[a-zA-Z]+(?=[ >])[^<>]*>/g, '');
    const formatted = stripped
      .replace(/\s*\n+\s*/g, '\n\u3000\u3000')
      .replace(/^[\n\s]+/, '\u3000\u3000')
      .replace(/[\n\s]+$/, '');
    return formatted.replace(
      /<img[^>]*\ssrc\s*=\s*"([^"{>]*\{(?:[^{}]|\{[^}>]+\})+\})"[^>]*>|<img[^>]*\sdata-[^=>]*=\s*"([^">]*)"[^>]*>|<img[^>]*\ssrc\s*=\s*"([^">]*)"[^>]*>/gi,
      (match, templated, dataAttr, plain) => {
        const raw = templated || dataAttr || plain || '';
        const split = /\s*,\s*(?=\{)/.exec(raw);
        const src = split ? raw.substring(0, split.index) : raw;
        const option = split ? ',' + raw.substring(split.index + split[0].length) : '';
        return '<img src="' + src + option + '">';
      });
  };

  const refuseFile = member => () => call('refuse', {
    member: member,
    policy: 'the file and archive family (ADR 0011 §2)'
  });
  const executionFontWrappers = new Map();
  const makeFont = handleId => {
    const existing = executionFontWrappers.get(handleId);
    if (existing) return existing;
    const wrapper = Object.freeze({
      getGlyfIdByUnicode: unicode => fontCall('font', {
        op: 'getGlyfIdByUnicode', handle: handleId, unicode: Number(unicode) | 0
      }),
      getGlyfByUnicode: unicode => fontCall('font', {
        op: 'getGlyfByUnicode', handle: handleId, unicode: Number(unicode) | 0
      }),
      getGlyfById: glyfId => fontCall('font', {
        op: 'getGlyfById', handle: handleId, glyfId: Number(glyfId) | 0
      }),
      getUnicodeByGlyf: glyph => fontCall('font', {
        op: 'getUnicodeByGlyf', handle: handleId,
        glyph: glyph === null || glyph === undefined ? null : String(glyph)
      }),
      isBlankUnicode: unicode => fontCall('font', {
        op: 'isBlankUnicode', handle: handleId, unicode: Number(unicode) | 0
      })
    });
    if (fontRegistry) fontRegistry.register(wrapper, handleId);
    executionFontWrappers.set(handleId, wrapper);
    return wrapper;
  };
  const isByteArrayLike = value =>
    Array.isArray(value) || value instanceof Int8Array || value instanceof Uint8Array;
  const encodeFontBytes = value => {
    const length = value.length;
    const bytes = new Array(length);
    if (Array.isArray(value)) {
      for (let i = 0; i < length; i++) {
        if (!(i in value)) throw new TypeError('java.queryTTF byte array must be dense');
        const item = value[i];
        if (typeof item !== 'number' || !Number.isInteger(item) || item < -128 || item > 255) {
          throw new TypeError('java.queryTTF byte array elements must be integers in -128..255');
        }
        bytes[i] = item & 0xff;
      }
    } else {
      for (let i = 0; i < length; i++) {
        bytes[i] = value[i] & 0xff;
      }
    }
    return base64Encode(bytes, 2);
  };
  const queryTtf = function(data, useCache) {
    const cacheEnabled = arguments.length < 2 || useCache === undefined ? true : Boolean(useCache);
    if (data === null || data === undefined) return null;
    let payload;
    if (typeof data === 'string') {
      payload = {op: 'query', kind: 'string', data: data, useCache: cacheEnabled};
    } else if (isByteArrayLike(data)) {
      payload = {op: 'query', kind: 'bytes', base64: encodeFontBytes(data), useCache: cacheEnabled};
    } else {
      return null;
    }
    const handleId = call('font', payload);
    if (handleId === null || handleId === undefined) return null;
    return makeFont(handleId);
  };
  const refuseImportScript = () => call('refuse', {
    member: 'java.importScript',
    policy: 'the local-path half comes with the file family (ADR 0011 §2) and the remote half with #13'
  });
  // A source's `title` argument is a value binding, not an optional one: the frozen
  // member declares a String, so an absent one is the empty title.
  const optionalText = value => (value === null || value === undefined) ? null : String(value);
  // The frozen rule members' rule text: `TextUtils.isEmpty` reads a null or
  // empty rule, and Rhino coerces any other argument to the declared String.
  const ruleText = rule => (rule === null || rule === undefined) ? '' : String(rule);
  // Frozen `AnalyzeRule.getString`'s `isUrl` branch answers an absolute address
  // resolved against the analysis's own redirect/base URL
  // (`AnalyzeRule.kt:303-311`), which this product's members do not carry, so
  // that form refuses by name. `AnalyzeRule.getMessageUrl`'s deduplicating list
  // form (`:236-246`) is the same refusal for `getStringList`.
  const refuseRuleUrl = member => call('refuse', {
    member: member,
    policy: 'the isUrl form: an absolute address needs the analysis\'s own redirect/base URL (#90)'
  });

  const java = Object.freeze({
    connect: (...args) => {
      if (args.length < 1 || args.length > 2) throw new Error('java.connect expects one or two arguments');
      return response(call('connect', {url:String(args[0]), headers:connectHeaders(args[1])}));
    },
    ajax: url => {
      const value = call('ajax', Array.isArray(url) ? String(url.length ? url[0] : null) : String(url));
      return (responseTrust ? responseTrust.read(value, false).payload : value).body;
    },
    ajaxAll: (...args) => {
      if (args.length !== 1 || !Array.isArray(args[0])) throw new Error('java.ajaxAll expects one URL array');
      if (args[0].length === 0) return [];
      const values = call('ajaxAll', {urls:args[0].map(String)});
      return responseTrust ? responseTrust.map(values, response) : values.map(response);
    },
    // Frozen `AnalyzeUrl.getResponse`/`getStrResponse` (`AnalyzeUrl.kt:478-526`):
    // the stage's current request repeated. The `jsStr`/`sourceRegex` arguments
    // only drive the frozen WebView path, and have no used-source call site, so
    // that form refuses by name.
    getResponse: () => stageResponse('java.getResponse'),
    getStrResponse: (jsStr, sourceRegex, useWebView) => {
      if (jsStr !== undefined && jsStr !== null) return refuseStage('java.getStrResponse(jsStr, …)');
      if (sourceRegex !== undefined && sourceRegex !== null) return refuseStage('java.getStrResponse(jsStr, …)');
      if (useWebView !== undefined && useWebView !== true) return refuseStage('java.getStrResponse(jsStr, …)');
      return stageResponse('java.getStrResponse');
    },
    initUrl: () => {
      if (!checkResponse) return refuseStage('java.initUrl');
      call('stageInitUrl', null);
    },
    // Frozen `AnalyzeRule.getString`/`getStringList`/`getElement`/
    // `getElements` (`AnalyzeRule.kt:159,166,246,252,259,328,363`): each member
    // reads one rule with the analysis's own evaluator, against the content
    // object the source passes or the `src` binding of the rule field this
    // script runs in. A null or empty rule is the frozen `TextUtils.isEmpty`
    // answer and never reaches a content object; the Boolean second argument of
    // `getString` is the frozen `(ruleStr, unescape)` overload, which Rhino
    // picks by type, with `unescape = true` as the frozen default.
    getString: (rule, contentOrUnescape, isUrl) => {
      const text = ruleText(rule);
      if (text === '') return '';
      const unescapeOnly = typeof contentOrUnescape === 'boolean' && isUrl === undefined;
      if (unescapeOnly && contentOrUnescape === false) {
        return call('refuse', {
          member: 'java.getString',
          policy: 'the unescape=false form: the rule read owns the entity pass (AnalyzeRule.kt:296-302)'
        });
      }
      if (isUrl === true) return refuseRuleUrl('java.getString');
      return call('rule', {
        member:'java.getString', form:'string', rule:text,
        content: unescapeOnly ? undefined : contentOrUnescape
      });
    },
    getStringList: (rule, content, isUrl) => {
      const text = ruleText(rule);
      if (text === '') return null;
      if (isUrl === true) return refuseRuleUrl('java.getStringList');
      return call('rule', {
        member:'java.getStringList', form:'stringList', rule:text, content: content
      });
    },
    // The frozen declares one argument for these two (no content overload), so a
    // second argument is refused here instead of being read as the analysis's
    // content.
    getElement: function(rule) {
      if (arguments.length > 1) throw new Error('java.getElement expects one argument');
      const text = ruleText(rule);
      if (text === '') return null;
      return call('rule', {member:'java.getElement', form:'element', rule:text});
    },
    getElements: function(rule) {
      if (arguments.length > 1) throw new Error('java.getElements expects one argument');
      const text = ruleText(rule);
      if (text === '') return [];
      return asDom(call('rule', {member:'java.getElements', form:'elements', rule:text}));
    },
    get: (...args) => {
      if (args.length === 1) {
        const key = String(args[0]);
        if (key === 'bookName' && input.book != null) return book.name;
        if (key === 'title' && input.chapter != null) return chapter.title;
        return call('state', {op:'get', key:key});
      }
      if (args.length === 2) return request('GET', args[0], null, args[1]);
      throw new Error('java.get expects one or two arguments');
    },
    head: (url, headers) => request('HEAD', url, null, headers),
    post: (url, body, headers) => request('POST', url, body, headers),
    put: (key, value) => call('state', {op:'put', key:String(key), value:String(value)}),
    toast: message => { call('log', {kind:'toast', message:String(message)}); },
    longToast: message => { call('log', {kind:'longToast', message:String(message)}); },
    log: message => call('log', {kind:'log', message: message === undefined ? 'undefined' : String(message)}),
    logType: value => call('log', {kind:'logType', message: value === null ? 'null' : typeof value}),
    strToBytes: (text, charset) => {
      if (charset && String(charset).toUpperCase() !== 'UTF-8') throw new Error('unsupported charset: ' + charset);
      return utf8Encode(String(text)).map(byte => (byte > 127 ? byte - 256 : byte));
    },
    bytesToStr: (bytes, charset) => {
      if (charset && String(charset).toUpperCase() !== 'UTF-8') throw new Error('unsupported charset: ' + charset);
      const unsigned = [];
      for (const byte of bytes) unsigned.push(byte & 0xff);
      return utf8Decode(unsigned);
    },
    base64Encode: (text, flags) => base64Encode(utf8Encode(String(text)), flags === undefined ? 2 : flags),
    base64Decode: (text, arg) => typeof arg === 'string'
      ? utf8Decode(base64Decode(String(text), 0))
      : utf8Decode(base64Decode(String(text), arg === undefined ? 0 : arg)),
    base64DecodeToByteArray: (text, flags) =>
      (text === null || text === undefined || String(text) === '')
        ? null
        : base64Decode(String(text), flags === undefined ? 0 : flags).map(byte => (byte > 127 ? byte - 256 : byte)),
    hexEncodeToString: text => utf8Encode(String(text)).map(byte => byte.toString(16).padStart(2, '0')).join(''),
    hexDecodeToString: hex => utf8Decode(hexDecode(String(hex))),
    hexDecodeToByteArray: hex => hexDecode(String(hex)).map(byte => (byte > 127 ? byte - 256 : byte)),
    encodeURI: (text, enc) => {
      if (enc && String(enc).toUpperCase() !== 'UTF-8') return '';
      return encodeUriJava(String(text));
    },
    t2s: text => call('convert', {direction:'t2s', text:String(text)}),
    s2t: text => call('convert', {direction:'s2t', text:String(text)}),
    htmlFormat: html => htmlFormat(String(html)),
    timeFormat: time => formatTime(new Date(Number(time)), 'yyyy-MM-dd HH:mm:ss', 0),
    timeFormatUTC: (time, format, sh) => formatTime(new Date(Number(time)), String(format), Number(sh) || 0),
    randomUUID: () => uuid(),
    toNumChapter: text => (text === null || text === undefined) ? null : toNumChapter(String(text)),
    toURL: (url, baseUrl) => toUrl(String(url), (baseUrl === undefined || baseUrl === null) ? null : String(baseUrl)),
    androidId: () => call('identity', null),
    getWebViewUA: () => call('userAgent', null),
    webView: (html, url, js) => call('webview', {
      op:'render', html:optionalText(html), url:optionalText(url), js:optionalText(js)
    }),
    webViewGetSource: (html, url, js, sourceRegex) => call('webview', {
      op:'source', html:optionalText(html), url:optionalText(url), js:optionalText(js),
      regex:optionalText(sourceRegex)
    }),
    webViewGetOverrideUrl: (html, url, js, overrideUrlRegex) => call('webview', {
      op:'override', html:optionalText(html), url:optionalText(url), js:optionalText(js),
      regex:optionalText(overrideUrlRegex)
    }),
    // The user-confirmed browser and captcha hatches (ADR 0011 §4). Every one of
    // them asks the user first, naming this source and the URL or image the
    // script wants shown; the host only shows anything after that answer. The
    // waiting forms return the frozen member's shape — `startBrowserAwait` a
    // `StrResponse(url, body)`, `getVerificationCode` the user's text — and a
    // refusal, a closed page, the host's absolute cap or the analysis's
    // cancellation fails the script instead of handing it a silent empty
    // answer.
    startBrowser: (url, title) => {
      call('verification', {
        op:'startBrowser', url:String(url), title:optionalText(title) || ''
      });
    },
    startBrowserAwait: function(url, title, refetchAfterSuccess) {
      const body = call('verification', {
        op:'startBrowserAwait', url:String(url), title:optionalText(title) || '',
        // The frozen two-argument overload refetches; the three-argument form
        // coerces its own value, as Rhino coerces it to a Boolean.
        refetchAfterSuccess: arguments.length < 3 ? true : !!refetchAfterSuccess
      });
      return response({body: body, url: String(url), statusCode: 200, headers: {}});
    },
    getVerificationCode: imageUrl => call('verification', {
      op:'getVerificationCode', url:String(imageUrl)
    }),
    openUrl: (url, mimeType) => {
      call('verification', {op:'openUrl', url:String(url), mimeType:optionalText(mimeType)});
    },
    getFile: refuseFile('java.getFile'),
    readFile: refuseFile('java.readFile'),
    readTxtFile: refuseFile('java.readTxtFile'),
    deleteFile: refuseFile('java.deleteFile'),
    unzipFile: refuseFile('java.unzipFile'),
    un7zFile: refuseFile('java.un7zFile'),
    unrarFile: refuseFile('java.unrarFile'),
    unArchiveFile: refuseFile('java.unArchiveFile'),
    getTxtInFolder: refuseFile('java.getTxtInFolder'),
    getZipStringContent: refuseFile('java.getZipStringContent'),
    getRarStringContent: refuseFile('java.getRarStringContent'),
    get7zStringContent: refuseFile('java.get7zStringContent'),
    getZipByteArrayContent: refuseFile('java.getZipByteArrayContent'),
    getRarByteArrayContent: refuseFile('java.getRarByteArrayContent'),
    get7zByteArrayContent: refuseFile('java.get7zByteArrayContent'),
    downloadFile: refuseFile('java.downloadFile'),
    cacheFile: refuseFile('java.cacheFile'),
    importScript: refuseImportScript,
    queryTTF: queryTtf,
    queryBase64TTF: data => {
      call('log', {
        kind: 'log',
        message: 'queryBase64TTF(String)方法已过时,并将在未来删除；请无脑使用queryTTF(Any)替代，新方法支持传入 url、本地文件、base64、ByteArray 自动判断&自动缓存，特殊情况需禁用缓存请传入第二可选参数false:Boolean'
      });
      return queryTtf(data === null || data === undefined ? null : String(data), true);
    },
    replaceFont: function(text, errorFont, correctFont, filter) {
      const inputText = text === null || text === undefined ? '' : String(text);
      const errorHandle = (errorFont === null || errorFont === undefined)
        ? null
        : (fontRegistry ? fontRegistry.lookup(errorFont) : undefined);
      if (errorHandle === undefined) {
        throw new TypeError('java.replaceFont expects a QueryTTF handle for errorQueryTTF');
      }
      const correctHandle = (correctFont === null || correctFont === undefined)
        ? null
        : (fontRegistry ? fontRegistry.lookup(correctFont) : undefined);
      if (correctHandle === undefined) {
        throw new TypeError('java.replaceFont expects a QueryTTF handle for correctQueryTTF');
      }
      if (errorHandle === null || correctHandle === null) {
        return inputText;
      }
      const dropMissing = arguments.length < 4 || filter === undefined ? false : Boolean(filter);
      return call('font', {
        op: 'replace',
        text: inputText,
        errorHandle: errorHandle,
        correctHandle: correctHandle,
        filter: dropMissing
      });
    }
  });

  const cookie = Object.freeze({
    setCookie: (url, value) => { call('cookie', {op:'setCookie', url:String(url), cookie:String(value)}); },
    replaceCookie: (url, value) => { call('cookie', {op:'replaceCookie', url:String(url), cookie:String(value)}); },
    getCookie: url => call('cookie', {op:'getCookie', url:String(url)}),
    getKey: (url, key) => call('cookie', {op:'getKey', url:String(url), key:String(key)}),
    removeCookie: url => { call('cookie', {op:'removeCookie', url:String(url)}); }
  });

  const cache = Object.freeze({
    put: (key, value, saveTime) => {
      call('cache', {op:'put', key:String(key), value:value, saveTime: saveTime === undefined ? 0 : saveTime});
    },
    putMemory: (key, value) => { call('cache', {op:'putMemory', key:String(key), value:value}); },
    get: key => call('cache', {op:'get', key:String(key)}),
    getFromMemory: key => call('cache', {op:'getFromMemory', key:String(key)}),
    getInt: key => numeric(call('cache', {op:'getInt', key:String(key)})),
    getLong: key => numeric(call('cache', {op:'getLong', key:String(key)})),
    getDouble: key => numeric(call('cache', {op:'getDouble', key:String(key)})),
    delete: key => { call('cache', {op:'delete', key:String(key)}); },
    deleteMemory: key => { call('cache', {op:'deleteMemory', key:String(key)}); },
    getFile: refuseFile('cache.getFile'),
    putFile: refuseFile('cache.putFile')
  });

  // The minimal node façade (#100): the frozen scripts of the two #11 script
  // element classes call `Jsoup.parse(html[, baseUri])` and then `select`,
  // `selectFirst`, `attr` or `text` on what it answers. Every operation runs
  // over this product's own parsed tree through the `dom` bridge member (the
  // Rust adapter, ADR 0008) — never a second parser. The semantics are the
  // jsoup calls the frozen scripts make: `Jsoup.parse(String, String baseUri)`
  // (`AnalyzeByJSoup.kt:37`), `Element.select`/`Elements.select` (`:101,131`),
  // `Element.selectFirst`, `Element.attr` and `Element.text` (jsoup 1.16.2).
  // `baseUri` is accepted and ignored: the two methods that use it in jsoup,
  // `absUrl`/`baseUri`, are outside this surface and refuse by name. Any other
  // member refuses by name, listing the name.
  const domPolicy =
    'the minimal node façade (#100): Jsoup.parse/select/selectFirst/attr/text';
  const domRefuse = member => () => call('refuse', {member: member, policy: domPolicy});
  const domInvalid = message => call('refuse', {member:'Jsoup.parentIndex', policy:message});
  function domSelection(value) {
    if (!Object.prototype.hasOwnProperty.call(value, '__selection')) {
      if (value.__rule === null || value.__rule === undefined) return [];
      if (typeof value.__rule !== 'string') return domInvalid('invalid HTML selection rule');
      return [{rule:value.__rule}];
    }
    if (!Array.isArray(value.__selection)) return domInvalid('invalid HTML selection path');
    return value.__selection.map((step, position) => {
      if (!step || typeof step !== 'object' || typeof step.rule !== 'string')
        return domInvalid('invalid HTML selection step');
      const index = step.parentIndex;
      if (index !== null && index !== undefined &&
          (!Number.isInteger(index) || index < 0 || index > 2147483647 || position === 0))
        return domInvalid('invalid HTML parentIndex');
      const cssSelect = Object.prototype.hasOwnProperty.call(step, 'cssSelect') ? step.cssSelect : false;
      if (typeof cssSelect !== 'boolean') return domInvalid('invalid HTML cssSelect');
      return {rule:step.rule, cssSelect:cssSelect,
        ...(index === null || index === undefined ? {} : {parentIndex:index})};
    });
  }
  const domRule = (selection, css) => [...selection, {rule:String(css), cssSelect:true}];
  const domFocus = (selection, index) => [...selection, {rule:':root', parentIndex:index}];
  const domCount = (html, selection) => Number(call('dom', {op:'count', html:html, selection:selection, extract:null})) || 0;
  const domValues = (html, selection, extract) =>
    call('dom', {op:'extract', html:html, selection:selection, extract:String(extract)});
  const domAttribute = (html, selection, name) =>
    domFirst(call('dom', {op:'attribute', html:html, selection:selection, extract:String(name)}));
  const domFirst = values => (values && values.length) ? String(values[0]) : '';
  // Inspect only exposed descriptor fields of a known producer-owned node.
  // Changed/accessor slots retain the existing ordinary Array conversion.
  function domUnchanged(node, expected, html, selection) {
    if (node !== expected || Object.keys(node).length !== 2) return false;
    const source = Object.getOwnPropertyDescriptor(node, '__dom');
    const path = Object.getOwnPropertyDescriptor(node, '__selection');
    if (!source || source.value !== html || !path || !Array.isArray(path.value) || path.value.length !== selection.length) return false;
    for (let index = 0; index < selection.length; index++) {
      const slot = Object.getOwnPropertyDescriptor(path.value, String(index));
      if (!slot || !slot.value || typeof slot.value !== 'object') return false;
      const rule = Object.getOwnPropertyDescriptor(slot.value, 'rule');
      const parent = Object.getOwnPropertyDescriptor(slot.value, 'parentIndex');
      const css = Object.getOwnPropertyDescriptor(slot.value, 'cssSelect');
      const original = selection[index];
      if (!rule || rule.value !== original.rule ||
          (parent && !Object.prototype.hasOwnProperty.call(parent, 'value')) ||
          (css && !Object.prototype.hasOwnProperty.call(css, 'value')) ||
          (parent ? parent.value : undefined) !== original.parentIndex ||
          (css ? css.value : false) !== (original.cssSelect === true)) return false;
    }
    return true;
  }
  function domSelect(html, selection) {
    const count = domCount(html, selection);
    const elements = [];
    for (let index = 0; index < count; index++) elements.push(domNode(html, domFocus(selection, index)));
    const snapshots = elements.map(node => ({node:node, selection:node.__selection.map(step => ({...step}))}));
    Object.defineProperty(elements, collectionToken, {value: candidate => {
      if (candidate !== elements) return null;
      if (elements.length !== snapshots.length) return null;
      for (let index = 0; index < snapshots.length; index++) {
        const slot = Object.getOwnPropertyDescriptor(elements, String(index));
        const snapshot = snapshots[index];
        if (!slot || !domUnchanged(slot.value, snapshot.node, html, snapshot.selection)) return null;
      }
      return {__dom:html, __selection:selection, __elements:true};
    }});
    const define = (name, fn) => Object.defineProperty(elements, name, {value: fn, enumerable: false});
    define('select', css => domSelect(html, domRule(selection, css)));
    define('selectFirst', css => domFirstNode(html, domRule(selection, css)));
    define('attr', name => domAttribute(html, selection, name));
    define('text', () => domValues(html, selection, 'text').join(' '));
    define('toString', () => domValues(html, selection, 'all').join('\n'));
    return elements;
  }
  function domFirstNode(html, selection) {
    return domCount(html, selection) > 0 ? domNode(html, domFocus(selection, 0)) : null;
  }
  function domNode(html, selection) {
    const methods = Object.create(null);
    const define = (name, fn) => Object.defineProperty(methods, name, {value: fn, enumerable: false});
    define('select', css => domSelect(html, domRule(selection, css)));
    define('selectFirst', css => domFirstNode(html, domRule(selection, css)));
    define('attr', name => domAttribute(html, selection, name));
    define('text', () => domValues(html, selection, 'text').join(' '));
    define('toString', () => selection.length === 0 ? String(html) : domFirst(domValues(html, selection, 'all')));
    const proto = new Proxy(methods, {
      get: (target, name) => {
        if (typeof name === 'symbol') return undefined;
        if (name === 'toJSON' || name === 'then' || name === 'length' || name === 'inspect') return undefined;
        if (name in target) return target[name];
        if (name in Object.prototype) return Object.prototype[name];
        return domRefuse('Jsoup.' + String(name));
      }
    });
    const node = Object.create(proto);
    node.__dom = html;
    node.__selection = selection;
    return node;
  }
  const asDom = value => Array.isArray(value) ? value.map(asDom) :
    (value !== null && typeof value === 'object' && typeof value.__dom === 'string')
    ? (htmlDom && value.__elements === true
        ? domSelect(value.__dom, domSelection(value))
        : domNode(value.__dom, domSelection(value))) : value;
  const Jsoup = Object.freeze({
    parse: (html, baseUri) => domNode(String(html), [])
  });

  return {key:null, page:null, book:book, chapter:chapter, result:null, speakText:null, speakSpeed:null,
    ...input, __LIBER_INPUT__: input, book, chapter, source, java, cookie, cache,
    Jsoup: Jsoup,
    // The frozen Rhino scope reaches jsoup through the `org.jsoup` package too
    // (`AnalyzeByJSoup.kt`'s own import; a source script writes
    // `org.jsoup.Jsoup.parse`), so the same object answers both spellings.
    org: Object.freeze({jsoup: Object.freeze({Jsoup: Jsoup})}),
    // The `loginCheckJs` hook sees the stage's response as `result` through the
    // response accessors; every other evaluation keeps the raw value the rule
    // field produced, with a node descriptor resolved to the façade's node.
    src: asDom(input.src),
    result: checkResponse ? (input.result === null || input.result === undefined ? null : response(input.result, true)) : asDom(input.result)};
}
''';
}

// This transport closure is created before the shared library can run. It is
// outside create/library/__read's ancestors, like the collection token, but its
// wrapper identity map belongs to one check rather than the cached session.
const _stageResponseCheckBootstrap = r"""
(function(execute) {
  const own = Object.getOwnPropertyDescriptor;
  const names = Object.getOwnPropertyNames;
  const create = Object.create;
  const define = Object.defineProperty;
  const freeze = Object.freeze;
  const isArray = Array.isArray;
  const map = Array.prototype.map;
  const prototype = Object.getPrototypeOf;
  const objectPrototype = Object.prototype;
  const arrayPrototype = Array.prototype;
  const parse = JSON.parse;
  const stringify = JSON.stringify;
  const bridge = fjs.bridge_call;
  const apply = Reflect.apply;
  const WeakMapType = WeakMap;
  const weakGet = WeakMap.prototype.get;
  const weakSet = WeakMap.prototype.set;
  const data = (object, name) => {
    if (object === null || typeof object !== 'object') return null;
    const descriptor = own(object, name);
    return descriptor && own(descriptor, 'value') ? descriptor : null;
  };
  const sameDescriptor = (a, b) => a && b && a.value === b.value &&
    a.writable === b.writable && a.enumerable === b.enumerable && a.configurable === b.configurable;
  const plain = value => prototype(value) === objectPrototype && prototype(objectPrototype) === null && !own(objectPrototype, 'toJSON');
  // Host records are built without a prototype and finished with own data
  // descriptors: nothing a source leaves on Object.prototype can run while the
  // private request or the returned envelope is being constructed.
  const field = value => {
    const descriptor = create(null);
    descriptor.value = value;
    descriptor.enumerable = true;
    descriptor.writable = false;
    descriptor.configurable = false;
    return descriptor;
  };
  const requestRecord = (method, payload) => {
    const record = create(null);
    record.method = method;
    record.payload = payload;
    record.stageResponseEnvelope = true;
    return record;
  };
  // The four source fields are handed to Dart as a fresh record built from the
  // authenticated snapshot, so later mutation of the source's own object cannot
  // change what the selected response reports.
  const materialize = saved => {
    const copy = create(null);
    copy.body = saved.body.value;
    copy.url = saved.url.value;
    copy.statusCode = saved.status.value;
    const headers = create(null);
    const keys = names(saved.savedHeaders);
    for (let i = 0; i < keys.length; i++) {
      const entry = saved.savedHeaders[keys[i]];
      const values = [];
      for (let j = 0; j < entry.length.value; j++) values.push(entry.entries[j].value);
      headers[keys[i]] = values;
    }
    copy.headers = headers;
    return copy;
  };
  const headerSnapshot = headers => {
    if (headers === null || typeof headers !== 'object' || isArray(headers) || !plain(headers)) return null;
    const result = create(null);
    const keys = names(headers);
    for (let i = 0; i < keys.length; i++) {
      const name = keys[i];
      const field = data(headers, name);
      if (!field || !isArray(field.value) || prototype(field.value) !== arrayPrototype ||
          prototype(arrayPrototype) !== objectPrototype || own(arrayPrototype, 'toJSON')) return null;
      const values = field.value;
      const length = data(values, 'length');
      const entries = create(null);
      if (!length || names(values).length !== length.value + 1) return null;
      for (let j = 0; j < length.value; j++) {
        const item = data(values, j);
        if (!item || typeof item.value !== 'string') return null;
        entries[j] = item;
      }
      result[name] = {field:field, length:length, entries:entries};
    }
    return result;
  };
  const snapshot = payload => {
    if (payload === null || typeof payload !== 'object' || !plain(payload) || names(payload).length !== 4) return null;
    const body = data(payload, 'body');
    const url = data(payload, 'url');
    const status = data(payload, 'statusCode');
    const headers = data(payload, 'headers');
    if (!body || typeof body.value !== 'string' || !url || typeof url.value !== 'string' ||
        !status || typeof status.value !== 'number' || !headers) return null;
    const savedHeaders = headerSnapshot(headers.value);
    return savedHeaders === null ? null : {body:body, url:url, status:status, headers:headers, savedHeaders:savedHeaders};
  };
  const unchanged = (payload, saved) => {
    if (!saved || !plain(payload) || !sameDescriptor(data(payload, 'body'), saved.body) ||
        !sameDescriptor(data(payload, 'url'), saved.url) ||
        !sameDescriptor(data(payload, 'statusCode'), saved.status) ||
        !sameDescriptor(data(payload, 'headers'), saved.headers) || names(payload).length !== 4) return false;
    const current = headerSnapshot(saved.headers.value);
    const expected = saved.savedHeaders;
    if (!current || names(current).length !== names(expected).length) return false;
    const keys = names(expected);
    for (let i = 0; i < keys.length; i++) {
      const old = expected[keys[i]];
      const now = current[keys[i]];
      if (!now || !sameDescriptor(old.field, now.field) || !sameDescriptor(old.length, now.length)) return false;
      for (let j = 0; j < old.length.value; j++) {
        if (!sameDescriptor(old.entries[j], now.entries[j])) return false;
      }
    }
    return true;
  };
  define(globalThis, '__liberCheckResponse', {
    enumerable:true, configurable:false, writable:false,
    value:function(factory, input, code, elementsResult, htmlDom, initialHandle) {
      let known = new WeakMapType();
      try {
      const initial = data(input, 'result');
      const initialPayload = initial ? initial.value : null;
      const initialSnapshot = snapshot(initialPayload);
      const trust = {
        freeze:freeze,
        map:(values, convert) => apply(map, values, [convert]),
        call:(method, payload) => parse(bridge(stringify(requestRecord(method, payload)))).value,
        read:(value, first) => {
          if (first) return {payload:value, handle:value === initialPayload && unchanged(value, initialSnapshot) ? initialHandle : null};
          const payload = data(value, 'payload');
          const handle = data(value, 'handle');
          return {payload:payload ? payload.value : value, handle:handle ? handle.value : null};
        },
        register:(wrapper, payload, handle) => {
          if (known === null) return;
          apply(weakSet, known, [wrapper, {payload:payload, handle:handle,
            descriptor:own(wrapper, '__response'), snapshot:snapshot(payload)}]);
        }
      };
      const facade = (candidate, check, collectionToken, dom, _unusedTrust, fontRegistry, callActive, bindCall) =>
        factory(candidate, check, collectionToken, dom, trust, fontRegistry, callActive, bindCall);
      const value = execute(facade, input, code, true, elementsResult, htmlDom);
      // Keep the old acceptance and its two __response accesses/call in order.
      // Authentication below reads descriptors only, never another getter/call.
      let payload;
      if (value !== null && typeof value === 'object' && typeof value.__response === 'function') payload = value.__response();
      else throw new Error('loginCheckJs must return a response object (result, java.getStrResponse() or java.getResponse()); got ' + (value === null ? 'null' : typeof value));
      const registered = apply(weakGet, known, [value]);
      const authenticated = registered && payload === registered.payload &&
        sameDescriptor(own(value, '__response'), registered.descriptor) &&
        unchanged(payload, registered.snapshot) ? registered.snapshot : null;
      const proven = authenticated === null ? snapshot(payload) : authenticated;
      const envelope = create(null);
      define(envelope, 'payload', field(proven === null ? payload : materialize(proven)));
      define(envelope, 'handle', field(authenticated === null ? null : registered.handle));
      return envelope;
      } finally {
        known = null;
      }
    }
  });
})(globalThis.__liberRun);
""";

// The private check-request marker is ASCII, so its length is its byte length.
const _stageResponseEnvelopeMarker = ',"stageResponseEnvelope":true';

class _ScriptSession {
  _ScriptSession(this.engine);
  final JsEngine engine;
  Future<void> tail = Future<void>.value();
  final starts = <BigInt, void Function(BridgeRequest)>{};
  final cancels = <BigInt, Future<void> Function(BigInt)>{};
  final requestOwners = <BigInt, BigInt>{};

  static Future<_ScriptSession> create(String library, int memoryLimit) async {
    final engine = await JsEngine.create(
      builtins: JsBuiltinOptions.none(),
      runtimeOptions: JsEngineRuntimeOptions(
        memoryLimit: BigInt.from(memoryLimit),
      ),
    );
    final session = _ScriptSession(engine);
    try {
      await engine.initBroker(
        start: (request) {
          final active = session.starts[request.executionId];
          if (active != null) {
            session.requestOwners[request.id] = request.executionId!;
            active(request);
          } else {
            unawaited(
              completeBridgeRequestGlobal(
                id: request.id,
                result: const JsResult.err(
                  JsError.bridge('No active execution'),
                ),
              ).catchError((Object _) {}),
            );
          }
        },
        cancel: (id) async {
          await session.cancels[session.requestOwners[id]]?.call(id);
        },
      );
      await engine.eval(
        options: JsEvalOptions(strict: false),
        source: JsCode.code(
          'globalThis.__liberRun = (function(){ let run; const create = function(){\n$library\n'
          'const __read = __liberLookupName => eval(__liberLookupName);\n'
          'return function(__scope, __code){\n'
          'const __bindings = new Proxy(__scope, {\n'
          'has: (target, name) => { if (typeof name !== "string" || name === "eval" || name === "__code") return false; '
          'if (Reflect.has(target,name)) return true; try { __read(name); return true; } catch(e) { if (e instanceof ReferenceError) return false; throw e; } },\n'
          'get: (target,name) => typeof name === "symbol" ? undefined : Reflect.has(target,name) ? target[name] : __read(name),\n'
          'set: (target,name,value) => Reflect.set(target,name,value)\n'
          '}); with(__bindings){ return eval(__code); } };\n}; '
          // Keep the transport token and font handle registry outside create/library/__read's ancestors.
          'return (function(){ const collectionToken = Symbol(); '
          'const weakGet = WeakMap.prototype.get; const weakSet = WeakMap.prototype.set; '
          'const apply = Reflect.apply; const fontHandles = new WeakMap(); '
          'const fontRegistry = Object.freeze({ '
          'register: (wrapper, id) => { apply(weakSet, fontHandles, [wrapper, id]); return wrapper; }, '
          'lookup: wrapper => (wrapper !== null && typeof wrapper === "object") ? apply(weakGet, fontHandles, [wrapper]) : undefined '
          '}); '
          'let activeCall = null; '
          'const callActive = (method, payload) => { '
          'if (!activeCall) throw new Error("No active execution"); '
          'return activeCall(method, payload); '
          '}; '
          'return function(factory,input,code,checkResponse,elementsResult,htmlDom){ '
          'if (!run) run=create(); const prevCall = activeCall; '
          'try { '
          'const scope=factory(input,checkResponse,collectionToken,htmlDom,undefined,fontRegistry,callActive,fn => { activeCall = fn; }); '
          'const value=run.call(scope,scope,code); '
          'const known=elementsResult && htmlDom && !checkResponse && Array.isArray(value) '
          '? Object.getOwnPropertyDescriptor(value,collectionToken) : null; '
          'return known && typeof known.value === "function" ? (known.value(value) || value) : value; '
          '} finally { activeCall = prevCall; } }; })(); })(); '
          '$_stageResponseCheckBootstrap',
        ),
      );
      return session;
    } catch (_) {
      await engine.close();
      rethrow;
    }
  }
}

/// Bounded per-execution owner of active `QueryTTF` handles (ADR 0011 §1).
///
/// Tracks cached and uncached handles explicitly for the duration of one
/// evaluation, enforces handle-count and native-byte budgets so untrusted loops
/// cannot accumulate unbounded Rust allocations, and releases every retained
/// handle once the execution settles.
class _ExecutionFontScope {
  _ExecutionFontScope(this._cache, this._sourceRef);

  static const int maxHandles = 16;
  static const int maxBytes = 32 * 1024 * 1024;

  final SourceFontCache _cache;
  final String _sourceRef;
  final Map<String, SourceFontHandle> _handles = {};
  final Set<String> _uncachedIds = {};
  int _totalBytes = 0;
  int _nextUncachedId = 0;

  SourceFontGeneration captureGeneration() => _cache.generation(_sourceRef);

  SourceFontHandle? retainCachedByUrl(String urlKey) {
    final hash = _cache.contentHashForUrl(_sourceRef, urlKey);
    return hash == null ? null : _cache.retainByHash(_sourceRef, hash);
  }

  SourceFontHandle? retainCachedByHash(String hash) =>
      _cache.retainByHash(_sourceRef, hash);

  SourceFontHandle publish(
    SourceFontHandle parsed, {
    required SourceFontGeneration generation,
    String? urlKey,
  }) => _cache.put(_sourceRef, parsed, generation: generation, urlKey: urlKey);

  /// Registers [owned] in this execution or releases it and returns null when
  /// adding it would exceed the per-execution handle or byte cap.
  String? register(SourceFontHandle owned, {required bool useCache}) {
    if (useCache) {
      final id = owned.contentHash;
      if (_handles.containsKey(id)) {
        owned.release();
        return id;
      }
      if (!_fitsBudget(owned)) {
        owned.release();
        return null;
      }
      _handles[id] = owned;
      _totalBytes += owned.estimatedBytes;
      return id;
    }
    if (!_fitsBudget(owned)) {
      owned.release();
      return null;
    }
    final id = 'u${++_nextUncachedId}:${owned.contentHash}';
    _handles[id] = owned;
    _uncachedIds.add(id);
    _totalBytes += owned.estimatedBytes;
    return id;
  }

  SourceFontHandle resolve(String handleId) {
    final existing = _handles[handleId];
    if (existing != null) return existing;
    if (!_uncachedIds.contains(handleId)) {
      final cached = _cache.retainByHash(_sourceRef, handleId);
      if (cached != null) {
        if (!_fitsBudget(cached)) {
          cached.release();
          throw const JsError.runtime('execution font handle limit exceeded');
        }
        _handles[handleId] = cached;
        _totalBytes += cached.estimatedBytes;
        return cached;
      }
    }
    throw const JsError.type('QueryTTF handle is unavailable for this source');
  }

  void releaseAll() {
    for (final handle in _handles.values) {
      handle.release();
    }
    _handles.clear();
    _uncachedIds.clear();
    _totalBytes = 0;
  }

  bool _fitsBudget(SourceFontHandle handle) =>
      _handles.length < maxHandles &&
      _totalBytes + handle.estimatedBytes <= maxBytes;
}
