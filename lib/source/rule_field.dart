/// The frozen `AnalyzeRule` rule-field grammar, in one place and without an
/// engine of its own: the `@js:`/`<js>` split and `{{...}}`/`@get:`/`@put:`
/// substitution of `AnalyzeRule.splitSourceRule` (`AnalyzeRule.kt:471-520`) and
/// `SourceRule.makeUpRule` (`:638-695`), plus the `##`/`###` field split
/// (`:686-695`).
///
/// The product has two rule engines — the Rust HTML adapter and the bounded
/// JSONPath reader — and the frozen grammar above sits *in front of* both: a
/// rule field is split and substituted here, the extraction part goes to the
/// adapter's engine, and the `@js:`/`<js>` segments run on the engine's value
/// through the approved JavaScript boundary (ADR 0011). Before this file the
/// JSON adapter truncated a trailing ` @js:` (`JsonSourceRules.validate/text`)
/// and the HTML adapter refused the whole field, so a source that carried a
/// script either lost it silently or never ran at all.
///
/// What this path deliberately does not do: a second JavaScript evaluator (the
/// scripts go through [RuleFieldContext.evaluateScript], which is the runtime
/// the pipeline already owns), the request-time `{{key}}`/`{{page}}`
/// substitution (`source_url_rules.dart` owns that), and the frozen `$n`
/// capture references, which are refused by name.
library;

import 'dart:convert';

import 'java_regex.dart';

/// One `@js:`/`<js>` script segment, evaluated through the same JavaScript
/// boundary the source's other scripts use. The value the previous segment
/// produced is bound as `result`, exactly as the frozen `evalJS(rule, result)`
/// does.
typedef RuleScriptEvaluator =
    Future<Object?> Function(String script, Object? result);

/// One completed nested scalar getString against [value], including its own
/// substitution, replacement, scripts and caller tail. Both nested expressions
/// and @put values use this edge; it must not add a second tail to native HTML
/// extraction that already finished its scalar read.
typedef RuleExtraction = Future<Object?> Function(Object? value, String rule);

/// Reads one rule variable: the frozen `AnalyzeRule.get` (`AnalyzeRule.kt:697`)
/// reaching `BaseSource`'s variables.
typedef RuleVariableReader = Future<String> Function(String key);

/// Writes one rule variable: the frozen `AnalyzeRule.put` (`AnalyzeRule.kt:686`).
typedef RuleVariableWriter = Future<void> Function(String key, String value);

/// The adapter's edges of [RuleField]: how a script runs, how a nested scalar
/// read completes, and where `@get:`/`@put:` read and write.
class RuleFieldContext {
  const RuleFieldContext({
    required this.evaluateScript,
    required this.extract,
    required this.readVariable,
    required this.writeVariable,
  });

  final RuleScriptEvaluator evaluateScript;
  final RuleExtraction extract;
  final RuleVariableReader readVariable;
  final RuleVariableWriter writeVariable;
}

/// The `##`/`###` fields of one rule segment (`AnalyzeRule.kt:650-665`).
class RuleReplaceFields {
  const RuleReplaceFields(
    this.rule, {
    this.regex,
    this.replacement = '',
    this.replaceFirst = false,
  });

  /// The extraction rule, without its replacement fields.
  final String rule;

  /// The frozen `replaceRegex`, or null when the field carries no replacement.
  final String? regex;
  final String replacement;

  /// The frozen fourth field (`###`, and any rule with three `##` delimiters):
  /// the frozen `replaceFirst` branch, which answers with the replaced match
  /// rather than the whole value (`AnalyzeRule.kt:426-437`).
  final bool replaceFirst;

  bool get hasReplacement => regex != null;
}

/// Kotlin's `split("##")` takes its default `limit` of zero, which means no
/// limit, so it *keeps* the trailing empty field: a rule that ends in `##`
/// carries one more field than a Java reading of the same rule gives it, and
/// three delimiters are already four fields, which is the frozen `replaceFirst`
/// (`AnalyzeRule.kt:686-695`). A Java-style split that drops the trailing field
/// turns that `replaceFirst` into a replace-all (#51).
RuleReplaceFields splitRuleFields(String text) {
  final parts = text.split('##');
  final rule = parts.first.trim();
  if (parts.length < 2) return RuleReplaceFields(rule);
  return RuleReplaceFields(
    rule,
    regex: parts[1],
    replacement: parts.length > 2 ? parts[2] : '',
    replaceFirst: parts.length > 3,
  );
}

/// The frozen `AnalyzeRule.replaceRegex` for a rule field's `##`/`###` parts.
/// JSON calls this for ordinary values; HTML uses it only to recover the URL
/// mode's replacement when a selector found nothing.
String applyRuleReplacement(
  String value,
  RuleReplaceFields fields, {
  String label = 'JSON',
}) {
  final regex = fields.regex;
  if (regex == null || regex.isEmpty) return value;
  final translated = translateJavaPattern(regex);
  if (!translated.isRunnable) {
    throw UnsupportedError('$label 规则字段的 ## 替换不可用：${translated.refusal}');
  }
  final pattern = translated.compile();
  if (fields.replaceFirst) {
    // `##match##replace###`: the frozen reader replaces the first match inside
    // that match, so a zero-width pattern leaves the value unchanged.
    final match = pattern.firstMatch(value);
    if (match == null) return '';
    final matched = match.group(0)!;
    final inner = pattern.firstMatch(matched);
    if (inner == null) return matched;
    final expanded = expandJavaReplacement(fields.replacement, inner);
    if (expanded == null) return fields.replacement;
    return matched.replaceRange(inner.start, inner.end, expanded);
  }
  final output = StringBuffer();
  var cursor = 0;
  for (final match in pattern.allMatches(value)) {
    final expanded = expandJavaReplacement(fields.replacement, match);
    if (expanded == null) {
      return value.replaceAll(regex, fields.replacement);
    }
    output.write(value.substring(cursor, match.start));
    output.write(expanded);
    cursor = match.end;
  }
  output.write(value.substring(cursor));
  return output.toString();
}

/// One rule field split into its extraction text and its script segments,
/// before any value is substituted. Synchronous, so a pipeline can refuse a
/// broken field before it sends a request.
class RuleFieldText {
  const RuleFieldText(this.extractionRule, this.scripts);

  /// The text the adapter's extraction engine must run, or null when the field
  /// is a script only (the frozen `@js:`-only rule).
  final String? extractionRule;

  /// The `@js:`/`<js>` script bodies, in order.
  final List<String> scripts;
}

final _scriptPattern = RegExp(
  r'<js>([\s\S]*?)</js>|@js:([\s\S]*)',
  caseSensitive: false,
);
final _jsOpenPattern = RegExp(r'<js>', caseSensitive: false);
final _evalPattern = RegExp(
  r'@get:\{[^}]*\}|@get:[A-Za-z_][A-Za-z0-9_]*|\{\{[\s\S]*?\}\}',
  caseSensitive: false,
);
final _putPattern = RegExp(r'@put:(\{[^}]+?\})', caseSensitive: false);
final _capturePattern = RegExp(r'\$\d{1,2}');

/// One segment of a rule field in the frozen `splitSourceRule` order
/// (`AnalyzeRule.kt:471-520`): an extraction rule (Mode.Default), or a
/// `@js:`/`<js>` script body (Mode.Js). [parseRuleField] folds these into one
/// extraction text and a script list; this keeps the order, which the frozen
/// element-list read needs: a rule that continues after a `<js>` block runs
/// that extraction on the script's own value.
class RuleFieldSegment {
  const RuleFieldSegment.extraction(this.text) : isScript = false;
  const RuleFieldSegment.script(this.text) : isScript = true;

  final String text;
  final bool isScript;
}

/// Splits one rule field into its ordered segments, refusing the same shapes
/// [parseRuleField] refuses (an unterminated `<js>`, a `$n` capture reference).
/// Unlike [parseRuleField] it keeps more than one extraction segment, so the
/// element-list read can run them in the frozen order.
List<RuleFieldSegment> parseRuleFieldSegments(String field) {
  final segments = <RuleFieldSegment>[];
  var start = 0;
  for (final match in _scriptPattern.allMatches(field)) {
    final text = field.substring(start, match.start).trim();
    if (text.isNotEmpty) segments.add(RuleFieldSegment.extraction(text));
    segments.add(RuleFieldSegment.script(match[1] ?? match[2] ?? ''));
    start = match.end;
  }
  final tail = field.substring(start).trim();
  if (tail.isNotEmpty) segments.add(RuleFieldSegment.extraction(tail));
  for (final segment in segments) {
    if (segment.isScript) continue;
    final text = segment.text;
    if (_jsOpenPattern.hasMatch(text)) {
      throw FormatException('规则字段的 <js> 缺少 </js>：$field');
    }
    // `$1` in the rule part is the frozen regex-capture family
    // (`AnalyzeRule.kt:600-616`), which this path does not implement; the Rust
    // adapter refuses it too, and the JSON adapter refused it only as an
    // unreadable rule.
    if (_capturePattern.hasMatch(text.split('##').first)) {
      throw UnsupportedError('暂不支持规则字段的 \$n 捕获引用：$text');
    }
  }
  return segments;
}

/// Splits one rule field the way the frozen `AnalyzeRule.splitSourceRule` does.
///
/// The frozen `@js:` pattern consumes the rest of the field, so a script can
/// only be the last segment; a `<js>...</js>` block is the one form that can
/// stand in the middle, and a rule that continues after it is refused by name
/// because the frozen reader re-parses the script's value as a document and
/// neither adapter does that yet.
RuleFieldText parseRuleField(String field) {
  final segments = parseRuleFieldSegments(field);
  final extraction = <String>[
    for (final segment in segments)
      if (!segment.isScript) segment.text,
  ];
  final scripts = <String>[
    for (final segment in segments)
      if (segment.isScript) segment.text,
  ];
  if (extraction.length > 1) {
    throw UnsupportedError('暂不支持 <js> 之后的规则片段（提取引擎无法就地重解析脚本结果）：$field');
  }
  return RuleFieldText(
    extraction.isEmpty ? (scripts.isEmpty ? '' : null) : extraction.first,
    scripts,
  );
}

/// One rule field resolved for one adapter: the extraction text its engine must
/// run, and the script segments that run on the engine's value afterwards.
class RuleField {
  RuleField._(
    this._context,
    this.extractionRule,
    this._scripts,
    this._literalValueFields,
    this._parameterCount,
  );

  final RuleFieldContext _context;

  /// The text the adapter's extraction engine runs, or null when the field is a
  /// script only.
  final String? extractionRule;

  final List<String> _scripts;
  final RuleReplaceFields? _literalValueFields;
  final int _parameterCount;

  /// The frozen SourceRule changes to Mode.Regex when its first interpolation
  /// is before `##` (AnalyzeRule.kt:566-572). In a text read that mode returns
  /// the substituted rule itself (:288-303), including mixed text; element
  /// reads keep their extraction semantics (:328-389).
  bool get isLiteralValue => _literalValueFields != null;

  bool get hasValueExtraction => !isScriptOnly && !isLiteralValue;

  /// Item fields with substitution or scripts need the actual item's content;
  /// parsing this shape performs no expression evaluation.
  static bool requiresItemResolution(String field) {
    final parts = parseRuleField(field);
    final extraction = parts.extractionRule ?? '';
    return parts.scripts.isNotEmpty ||
        _evalPattern.hasMatch(extraction) ||
        _putPattern.hasMatch(extraction);
  }

  /// The `@js:`/`<js>` script bodies, in order.
  List<String> get scripts => List.unmodifiable(_scripts);

  bool get isScriptOnly => extractionRule == null;

  /// The extraction text of [field] without resolving anything, or null when it
  /// is a script only.
  static String? extractionText(String field) =>
      parseRuleField(field).extractionRule;

  /// A `##`-only replacement field that needs no extraction or script context.
  static RuleReplaceFields? staticReplacement(String field) {
    final rule = field.trim();
    if (!rule.startsWith('##') ||
        _jsOpenPattern.hasMatch(rule) ||
        _scriptPattern.hasMatch(rule) ||
        _evalPattern.hasMatch(rule) ||
        _putPattern.hasMatch(rule)) {
      return null;
    }
    final fields = splitRuleFields(rule);
    return fields.regex?.isNotEmpty == true ? fields : null;
  }

  /// Splits [field] and resolves everything that runs **before** the adapter's
  /// extraction: the `@put:{...}` values and the `@get:`/`{{...}}`
  /// substitution. The `##`/`###` fields stay in [extractionRule]. Static HTML
  /// reads keep the native scalar result; a scripted scalar uses raw matches,
  /// joined replacement, scripts and its caller tail. JSON uses the same split.
  static Future<RuleField> resolve(
    String field,
    RuleFieldContext context, {
    required Object? content,
    bool allowPut = true,
  }) async {
    final parts = parseRuleField(field);
    final extraction = parts.extractionRule == null
        ? null
        : await _substitute(parts.extractionRule!, content, context, allowPut);
    RuleReplaceFields? literalValueFields;
    final original = parts.extractionRule?.replaceAll(_putPattern, '');
    final first = original == null ? null : _evalPattern.firstMatch(original);
    if (first != null && !original!.substring(0, first.start).contains('##')) {
      // Remove only mode heads present in the source. A head produced by the
      // expression is literal text (SourceRule :532-545, then :638-695).
      final sourceText = parts.extractionRule!;
      final headLength = _originalModeHeadLength(sourceText);
      literalValueFields = splitRuleFields(extraction!.substring(headLength));
    }
    final primaryText = parts.extractionRule ?? parts.scripts.firstOrNull ?? '';
    final primary = primaryText
        .substring(_originalModeHeadLength(primaryText))
        .replaceAll(_putPattern, '');
    var parameterCount = 0;
    var cursor = 0;
    for (final token in _evalPattern.allMatches(primary)) {
      if (token.start > cursor) parameterCount++;
      parameterCount++;
      cursor = token.end;
    }
    if (cursor < primary.length) parameterCount++;
    return RuleField._(
      context,
      extraction,
      parts.scripts,
      literalValueFields,
      parameterCount,
    );
  }

  static int _originalModeHeadLength(String text) => text.startsWith('@@')
      ? 2
      : text.toLowerCase().startsWith('@json:')
      ? 6
      : text.toLowerCase().startsWith('@xpath:')
      ? 7
      : 0;

  /// A known script-produced object follows the frozen NativeObject branch
  /// (:269-280), rather than being treated as a JSONPath Java container.
  Future<Object?> applyNativeObject(
    Map value, {
    bool forStringList = false,
  }) async {
    final text =
        extractionRule ??
        (_scripts.isEmpty
            ? ''
            : await _substitute(_scripts.first, value, _context, true));
    final fields = _literalValueFields ?? splitRuleFields(text);
    final result = _parameterCount > 1 ? fields.rule : value[fields.rule];
    if (result == null) return forStringList ? null : '';
    if (forStringList && result is List) {
      return fields.regex?.isNotEmpty == true
          ? [
              for (final item in result)
                applyRuleReplacement(item == null ? 'null' : '$item', fields),
            ]
          : result;
    }
    if (forStringList &&
        fields.regex?.isNotEmpty != true &&
        result is! String) {
      return null;
    }
    final textValue = result is Map
        ? '[object Object]'
        : result is num
        ? result.toDouble().toString()
        : _format(result);
    // A NativeArray scalar's Java identity format remains an explicit mismatch;
    // do not fabricate a JVM identity suffix from a Dart array.
    return fields.regex?.isNotEmpty == true
        ? applyRuleReplacement(textValue, fields)
        : textValue;
  }

  /// Runs the script segments on the value the extraction produced, each one
  /// substituted first and bound as the next one's `result`. A scalar caller
  /// sets [forValue] to return a literal interpolation before the scripts; an
  /// element or list caller keeps the extraction value.
  Future<Object?> apply(
    Object? value, {
    bool forValue = false,
    String? contentText,
    bool forStringList = false,
  }) async {
    var result = value;
    final fields = _literalValueFields;
    if (forValue && fields != null) {
      final hasReplacement = fields.regex?.isNotEmpty == true;
      // getString skips an empty rule only for an effective replacement;
      // getStringList skips every empty rule (:201), retaining current content.
      final keepContent =
          fields.rule.isEmpty && (hasReplacement || forStringList);
      final text = keepContent ? contentText ?? _format(value) : fields.rule;
      result = hasReplacement ? applyRuleReplacement(text, fields) : text;
      if (forStringList && keepContent && !hasReplacement && value is! String) {
        // The frozen final cast cannot turn a Java map into List<String>.
        result = value;
      }
    }
    for (final script in _scripts) {
      final code = await _substitute(script, result, _context, true);
      if (forValue && !forStringList && hasValueExtraction && result == null) {
        // Frozen makeUpRule still runs, but a missing ordinary scalar result
        // skips the main JS segment; URL extraction supplies a nonnull "".
        continue;
      }
      if (code.trim().isEmpty) {
        // The frozen `evalJS("")` is `undefined`; skipping the call keeps an
        // empty trailing `@js:` from costing a bridge round trip.
        result = null;
        continue;
      }
      result = await _context.evaluateScript(code, result);
    }
    return result;
  }

  /// The frozen `SourceRule.makeUpRule`: `@put:` first, then `@get:` and
  /// `{{...}}` substituted into the rule text.
  static Future<String> _substitute(
    String text,
    Object? result,
    RuleFieldContext context,
    bool allowPut,
  ) async {
    var value = text;
    if (_putPattern.hasMatch(value)) {
      if (!allowPut) {
        throw UnsupportedError('@put: 不能嵌套在另一个 @put: 里：$text');
      }
      value = await applyPuts(value, result, context);
    }
    if (!_evalPattern.hasMatch(value)) return value;
    final matches = _evalPattern.allMatches(value).toList();
    final resolved = List<String>.filled(matches.length, '');
    // Frozen makeUpRule evaluates parameters backwards, then inserts their
    // values at the original positions (AnalyzeRule.kt:638-695).
    for (var index = matches.length - 1; index >= 0; index--) {
      final token = matches[index][0]!;
      if (token.toLowerCase().startsWith('@get:')) {
        // The frozen `evalPattern` matches `@get:{key}`; the bare `@get:key`
        // the ticket names is accepted too and reads the same variable (the
        // frozen reader leaves that spelling in the rule as literal text, so
        // this is a deliberate, recorded extension).
        // Normalize only the marker; slice the original token to keep key case.
        final key = token.toLowerCase().startsWith('@get:{')
            ? token.substring(6, token.length - 1)
            : token.substring(5);
        resolved[index] = await context.readVariable(key);
      } else {
        final expression = token.substring(2, token.length - 2);
        resolved[index] = _format(
          await _evalExpression(expression, result, context),
        );
      }
    }
    final output = StringBuffer();
    var cursor = 0;
    for (var index = 0; index < matches.length; index++) {
      final match = matches[index];
      output.write(value.substring(cursor, match.start));
      output.write(resolved[index]);
      cursor = match.end;
    }
    output.write(value.substring(cursor));
    return output.toString();
  }

  /// One `{{...}}` expression: a `$.`/`$[` expression is a nested rule against
  /// the current value (the frozen `SourceRule.isRule` branch); everything else
  /// is JavaScript, which is how `{{baseUrl}}`, `{{title}}` and
  /// `{{cookie.getKey(source.key)}}` reach the frozen bindings.
  static Future<Object?> _evalExpression(
    String expression,
    Object? result,
    RuleFieldContext context,
  ) {
    final trimmed = expression.trim();
    if (trimmed.startsWith(r'$.') || trimmed.startsWith(r'$[')) {
      return context.extract(result, trimmed);
    }
    if (trimmed.startsWith('@') || trimmed.startsWith('//')) {
      throw UnsupportedError('暂不支持 {{ }} 里的规则表达式：$expression');
    }
    return context.evaluateScript(expression, result);
  }

  /// The frozen `splitPutRule` (`AnalyzeRule.kt:404-416`) plus `putRule`
  /// (`:400-404`): each `@put:{json}` entry is a rule evaluated against the
  /// current value and stored as a rule variable.
  static Future<String> applyPuts(
    String text,
    Object? result,
    RuleFieldContext context,
  ) async {
    var value = text;
    final puts = <String, String>{};
    for (final match in _putPattern.allMatches(text)) {
      value = value.replaceAll(match[0]!, '');
      final Object? decoded;
      try {
        decoded = jsonDecode(match[1]!);
      } on FormatException catch (error) {
        throw FormatException('@put: 不是合法 JSON：${error.message}');
      }
      if (decoded is! Map) throw const FormatException('@put: 参数必须是 JSON 对象');
      for (final entry in decoded.entries) {
        if (entry.value is! String) {
          throw FormatException('@put: 的值必须是规则字符串：${entry.key}');
        }
        puts['${entry.key}'] = entry.value as String;
      }
    }
    for (final MapEntry(key: key, value: rule) in puts.entries) {
      // Preserve the existing ban on a nested put in the extraction segment,
      // without resolving/evaluating that rule twice. Script segments retain
      // their own existing substitution boundary.
      final extraction = parseRuleField(rule).extractionRule;
      if (extraction != null && _putPattern.hasMatch(extraction)) {
        throw UnsupportedError('@put: 不能嵌套在另一个 @put: 里：$extraction');
      }
      await context.writeVariable(
        key,
        _format(await context.extract(result, rule)),
      );
    }
    return value;
  }

  /// The frozen `makeUpRule` value rules: null inserts nothing, an integral
  /// double is formatted without its fraction, everything else is its string.
  static String _format(Object? value) {
    if (value == null) return '';
    if (value is double &&
        value.isFinite &&
        value == value.truncateToDouble()) {
      return value.toInt().toString();
    }
    return '$value';
  }
}
