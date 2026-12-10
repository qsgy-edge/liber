//! Legado's rule layer over the jsoup-compatible DOM.
//!
//! Ported from the frozen `AnalyzeByJSoup.kt` (rule modes, `@` chains, `&&`/`||`/
//! `%%` merges, the `ElementsSingle` index syntax, and `getResultLast`'s
//! extraction switch) and `AnalyzeRule.kt`'s `SourceRule` (`##` replacement and
//! the mode prefixes). Rule families that belong to other tickets - rule-level
//! JavaScript and templates, JSON, regex captures - fail loudly instead
//! of returning approximated values.

use crate::dom::{Dom, NodeId, NodeKind, Scope, normalise_whitespace};
use crate::entity::unescape_html;
use crate::selector::{self, Evaluator};
use crate::serialize;
use fancy_regex::Regex;

#[derive(Debug, Clone, PartialEq)]
pub enum RuleErrorKind {
    /// A rule family this adapter deliberately does not implement.
    Unsupported,
    /// A rule that cannot be parsed at all.
    Parse,
    /// A rule that parsed but cannot be evaluated against this document.
    Runtime,
}

#[derive(Debug, Clone)]
pub struct RuleError {
    pub kind: RuleErrorKind,
    pub message: String,
}

impl RuleError {
    pub fn unsupported(message: impl Into<String>) -> RuleError {
        RuleError { kind: RuleErrorKind::Unsupported, message: message.into() }
    }
    pub fn parse(message: impl Into<String>) -> RuleError {
        RuleError { kind: RuleErrorKind::Parse, message: message.into() }
    }
    pub fn runtime(message: impl Into<String>) -> RuleError {
        RuleError { kind: RuleErrorKind::Runtime, message: message.into() }
    }
}

impl From<selector::SelectError> for RuleError {
    fn from(error: selector::SelectError) -> RuleError {
        RuleError::unsupported(format!("不支持的 CSS 选择器：{}", error.message))
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Mode {
    Default,
    Css,
    XPath,
}

#[derive(Debug, Clone)]
pub struct Replace {
    pub regex: String,
    pub replacement: String,
    pub replace_first: bool,
}

/// Frozen `AnalyzeRule.SourceRule` reduced to the HTML path: mode detection,
/// `@@` escaping, and the `##` replacement fields.
#[derive(Debug, Clone)]
pub struct SourceRule {
    pub mode: Mode,
    pub rule: String,
    pub replace: Option<Replace>,
    empty_input: bool,
}

impl SourceRule {
    pub fn parse(raw: &str) -> Result<SourceRule, RuleError> {
        let trimmed = raw.trim();
        let lower = trimmed.to_lowercase();
        let mode;
        let body;
        if let Some(rest) = lower.strip_prefix("@css:").map(|_| &trimmed[5..]) {
            mode = Mode::Css;
            body = rest.trim().to_string();
        } else if let Some(rest) = trimmed.strip_prefix("@@") {
            mode = Mode::Default;
            body = rest.to_string();
        } else if lower.starts_with("@xpath:") {
            mode = Mode::XPath;
            body = trimmed[7..].trim().to_string();
        } else if trimmed.starts_with('/') {
            mode = Mode::XPath;
            body = trimmed.to_string();
        } else if lower.starts_with("@json:") || trimmed.starts_with("$.") || trimmed.starts_with("$[") {
            return Err(RuleError::unsupported("暂不支持 JSON 规则解析"));
        } else if lower.starts_with("@js:") || lower.starts_with("<js>") {
            return Err(RuleError::unsupported("暂不支持该元素规则"));
        } else {
            mode = Mode::Default;
            body = trimmed.to_string();
        }
        reject_unsupported_rule_body(&body, mode)?;
        let (rule, replace) = split_replace(&body);
        let rule = if mode == Mode::XPath {
            let trimmed = rule.trim();
            if trimmed.is_empty() && replace.is_none() {
                return Err(RuleError::parse("XPath 规则缺少表达式"));
            }
            trimmed.to_owned()
        } else {
            rule
        };
        Ok(SourceRule { mode, rule, replace, empty_input: raw.is_empty() })
    }
}

fn reject_unsupported_rule_body(body: &str, mode: Mode) -> Result<(), RuleError> {
    let lower = body.to_lowercase();
    let markers = ["@js:", "<js>", "{{", "@get:", "@xpath:", "@json:"];
    let rejected = if mode == Mode::XPath {
        let mut quote = None;
        lower.char_indices().any(|(index, ch)| {
            if let Some(active) = quote {
                if active == ch { quote = None; }
                false
            } else if matches!(ch, '\'' | '"') {
                quote = Some(ch);
                false
            } else {
                markers.iter().any(|marker| lower[index..].starts_with(marker))
            }
        })
    } else {
        markers.iter().any(|marker| lower.contains(marker))
    };
    if rejected { return Err(RuleError::unsupported("暂不支持该元素规则")); }
    // `$1` in the rule part is the frozen regex-capture family (#3); in a `##`
    // replacement it is a capture group of the replacement regex, which works.
    if has_regex_capture(body.split("##").next().unwrap_or("")) {
        return Err(RuleError::unsupported("暂不支持该替换形式"));
    }
    Ok(())
}

/// `$1`-style captures in rule text belong to the rule-JavaScript ticket.
fn has_regex_capture(body: &str) -> bool {
    let chars: Vec<char> = body.chars().collect();
    index_of_capture(&chars).is_some()
}

fn index_of_capture(chars: &[char]) -> Option<usize> {
    for (index, c) in chars.iter().enumerate() {
        if *c == '$' && chars.get(index + 1).map(|next| next.is_ascii_digit()).unwrap_or(false) {
            return Some(index);
        }
    }
    None
}

/// Splits `##` fields the way `SourceRule.makeUpRule` does
/// (`AnalyzeRule.kt:686-695`: `rule.split("##")`, then `size > 1` sets the
/// regex, `size > 2` the replacement and `size > 3` `replaceFirst`). Kotlin's
/// `split` takes its default `limit` of zero, which means no limit, so the
/// trailing empty field is *kept*: `a##b##` is three fields (`a`, `b`, ``) and
/// `a##b##c##` is four, which is the frozen `replaceFirst`. A Java reading of
/// the same rule drops the trailing field and turns that `replaceFirst` into a
/// replace-all (#51).
fn split_replace(body: &str) -> (String, Option<Replace>) {
    let parts: Vec<&str> = body.split("##").collect();
    let rule = parts[0].trim().to_string();
    if parts.len() < 2 {
        return (rule, None);
    }
    let replace = Replace {
        regex: parts[1].to_string(),
        replacement: if parts.len() > 2 { parts[2].to_string() } else { String::new() },
        replace_first: parts.len() > 3,
    };
    (rule, Some(replace))
}

/// Java `Matcher.replaceAll` reads `$1` as the first capture group, while the
/// Rust regex engines read `$1是` as a group *named* `1是` and expand it to
/// nothing. Rewriting the references into the explicit `${1}` form keeps a
/// replacement like `##(作者)：##$1是##` behaving as the frozen reader does.
fn java_replacement(replacement: &str) -> String {
    let chars: Vec<char> = replacement.chars().collect();
    let mut out = String::new();
    let mut index = 0;
    while index < chars.len() {
        let c = chars[index];
        if c == '\\' && chars.get(index + 1) == Some(&'$') {
            out.push_str("$$");
            index += 2;
            continue;
        }
        if c == '$' {
            let mut look = index + 1;
            let mut digits = String::new();
            while look < chars.len() && chars[look].is_ascii_digit() {
                digits.push(chars[look]);
                look += 1;
            }
            if !digits.is_empty() {
                out.push_str("${");
                out.push_str(&digits);
                out.push('}');
                index = look;
                continue;
            }
            if chars.get(look) == Some(&'{') {
                out.push('$');
                index += 1;
                continue;
            }
            out.push_str("$$");
            index += 1;
            continue;
        }
        out.push(c);
        index += 1;
    }
    out
}

/// Frozen `AnalyzeRule.replaceRegex`.
pub fn apply_replace(value: &str, replace: &Replace) -> String {
    if replace.regex.is_empty() {
        return value.to_owned();
    }
    let compiled = Regex::new(&replace.regex).ok();
    // Java throws on a reference to a group that does not exist and the frozen
    // `runCatching` swallows it, falling back to a literal replacement (or to
    // the raw replacement string in the `replaceFirst` branch).
    let usable = compiled
        .as_ref()
        .map(|regex| references_exist(&replace.replacement, regex.captures_len()))
        .unwrap_or(false);
    let replacement = java_replacement(&replace.replacement);
    if replace.replace_first {
        if !usable {
            return replace.replacement.clone();
        }
        let regex = compiled.expect("usable implies a compiled pattern");
        return match regex.find(value) {
            Ok(Some(found)) => {
                let text = found.as_str().to_string();
                regex.replace_all(&text, replacement.as_str()).into_owned()
            }
            _ => String::new(),
        };
    }
    match usable.then_some(compiled).flatten() {
        Some(regex) => regex.replace_all(value, replacement.as_str()).into_owned(),
        None => value.replace(&replace.regex, &replace.replacement),
    }
}

/// True when every `$n`/`${n}` reference in a Java replacement names a group the
/// pattern has. Java's `Matcher` throws for one that does not.
fn references_exist(replacement: &str, groups: usize) -> bool {
    let chars: Vec<char> = replacement.chars().collect();
    let mut index = 0;
    while index < chars.len() {
        if chars[index] == '\\' {
            index += 2;
            continue;
        }
        if chars[index] == '$' {
            let mut look = index + 1;
            let mut digits = String::new();
            let explicit = chars.get(look) == Some(&'{');
            if explicit {
                look += 1;
            }
            while look < chars.len() && chars[look].is_ascii_digit() {
                digits.push(chars[look]);
                look += 1;
            }
            if !digits.is_empty() {
                if let Ok(group) = digits.parse::<usize>() {
                    if group >= groups {
                        return false;
                    }
                }
            }
            index = look.max(index + 1);
            continue;
        }
        index += 1;
    }
    true
}

/// Frozen `RuleAnalyzer.trim`: drop leading `@`s and whitespace.
fn trim_leading(rule: &str) -> String {
    rule.trim_start_matches(|c: char| c == '@' || c < '!').to_string()
}

/// Splits a rule on the given separators at bracket depth zero, which is what
/// the frozen `RuleAnalyzer.splitRule` computes: a separator inside `[...]` or
/// `(...)` - including quoted values - belongs to the selector.
fn split_rule(rule: &str, separators: &[&str]) -> Vec<String> {
    let mut parts = Vec::new();
    let mut start = 0;
    for (index, separator) in top_level_separators(rule, separators) {
        if index >= start {
            parts.push(rule[start..index].trim().to_owned());
            start = index + separator.len();
        }
    }
    parts.push(rule[start..].trim().to_owned());
    parts
}

fn top_level_separators<'a>(
    rule: &'a str,
    separators: &'a [&'a str],
) -> impl Iterator<Item = (usize, &'a str)> + 'a {
    let mut depth = 0i32;
    let mut quote = None;
    rule.char_indices().filter_map(move |(index, ch)| {
        if let Some(active) = quote {
            if ch == active { quote = None; }
            return None;
        }
        match ch {
            '\'' | '"' if depth > 0 => quote = Some(ch),
            '[' | '(' | '{' => depth += 1,
            ']' | ')' | '}' => depth -= 1,
            _ if depth == 0 => {
                return separators.iter()
                    .find(|&&separator| rule[index..].starts_with(separator))
                    .map(|&separator| (index, separator));
            }
            _ => {}
        }
        None
    })
}

/// Frozen `RuleAnalyzer.splitRule("&&", "||", "%%")`: the found separator is
/// the first one to appear, and only that separator splits the rest of the rule.
fn split_merge(rule: &str) -> (Vec<String>, Option<String>) {
    split_merge_using(rule, &["&&", "||", "%%"])
}

fn split_merge_using(rule: &str, separators: &[&str]) -> (Vec<String>, Option<String>) {
    let operator = top_level_separators(rule, separators).next().map(|(_, separator)| separator);
    match operator {
        Some(separator) => {
            let parts = split_rule(rule, &[separator]);
            (parts, Some(separator.to_string()))
        }
        None => (vec![rule.trim().to_string()], None),
    }
}

fn xpath_string(dom: &Dom, context: NodeId, rule: &str, budget: &mut crate::xpath::Budget) -> Result<(String, usize), RuleError> {
    let (parts, merge) = split_merge_using(rule, &["&&", "||"]);
    if merge.is_none() {
        let values = crate::xpath::select(dom, context, rule, budget)?.strings(dom, budget)?;
        return Ok((values.join("\n"), values.len()));
    }
    let mut values = Vec::new();
    let mut count = 0;
    for part in parts {
        let (value, matched) = xpath_string(dom, context, &part, budget)?;
        if !value.is_empty() {
            values.push(value);
            count += matched;
            if merge.as_deref() == Some("||") {
                break;
            }
        }
    }
    Ok((values.join("\n"), count))
}

fn xpath_merge<T>(
    rule: &str,
    leaf: &mut impl FnMut(&str) -> Result<Vec<T>, RuleError>,
) -> Result<Vec<T>, RuleError> {
    let (parts, merge) = split_merge(rule);
    if merge.is_none() {
        return leaf(rule);
    }
    let mut results = Vec::new();
    for part in parts {
        let found = xpath_merge(&part, leaf)?;
        if !found.is_empty() {
            results.push(found);
            if merge.as_deref() == Some("||") {
                break;
            }
        }
    }
    Ok(merge_values(results, merge.as_deref()))
}

fn merge_values<T>(results: Vec<Vec<T>>, merge: Option<&str>) -> Vec<T> {
    if merge != Some("%%") {
        return results.into_iter().flatten().collect();
    }
    let rounds = results.first().map_or(0, Vec::len);
    let mut active: Vec<_> = results.into_iter().filter(|result| !result.is_empty())
        .map(Vec::into_iter).collect();
    let mut out = Vec::new();
    for _ in 0..rounds {
        active.retain_mut(|branch| {
            out.extend(branch.next());
            branch.len() > 0
        });
    }
    out
}

#[derive(Debug, Clone, PartialEq)]
enum IndexItem {
    Single(i64),
    Range { start: Option<i64>, end: Option<i64>, step: i64 },
}

#[derive(Debug, Clone)]
struct IndexSpec {
    split: char,
    before_rule: String,
    index_default: Vec<i64>,
    indexes: Vec<IndexItem>,
}

/// Port of the frozen `ElementsSingle.findIndexSet`.
#[allow(unused_assignments)]
fn find_indexes(rule: &str) -> Result<IndexSpec, RuleError> {
    let rus: Vec<char> = rule.trim().chars().collect();
    // The frozen `ElementsSingle.split` defaults to the selecting '.', and only
    // a rule with no index at all falls through to the no-filter ' ' case.
    let mut split = '.';
    let mut before_rule = String::new();
    let mut index_default: Vec<i64> = Vec::new();
    let mut indexes: Vec<IndexItem> = Vec::new();
    let mut len: i64 = rus.len() as i64;
    let head = rus.last() == Some(&']');

    if head {
        len -= 1;
        let mut digits = String::new();
        let mut minus = false;
        let mut cur_list: Vec<Option<i64>> = Vec::new();
        while {
            len -= 1;
            len >= 0
        } {
            let rl = rus[len as usize];
            if rl == ' ' {
                continue;
            }
            if rl.is_ascii_digit() {
                digits.insert(0, rl);
                continue;
            }
            if rl == '-' {
                minus = true;
                continue;
            }
            let cur_int = if digits.is_empty() {
                None
            } else {
                let value = digits.parse::<i64>().map_err(|_| RuleError::parse("索引格式错误"))?;
                Some(if minus { -value } else { value })
            };
            if rl == ':' {
                cur_list.push(cur_int);
            } else {
                match cur_int {
                    None => {
                        // Not an index list: the bracket belongs to a CSS selector.
                        return Ok(IndexSpec { split: ' ', before_rule: rus.iter().collect(), index_default, indexes });
                    }
                    Some(value) => {
                        if cur_list.is_empty() {
                            indexes.push(IndexItem::Single(value));
                        } else {
                            let step = if cur_list.len() == 2 { cur_list[0].unwrap_or(1) } else { 1 };
                            indexes.push(IndexItem::Range {
                                start: Some(value),
                                end: cur_list[cur_list.len() - 1],
                                step,
                            });
                            cur_list.clear();
                        }
                    }
                }
                let mut marker = rl;
                if marker == '!' {
                    split = '!';
                    loop {
                        len -= 1;
                        marker = if len >= 0 { rus[len as usize] } else { '\0' };
                        if !(len > 0 && marker == ' ') {
                            break;
                        }
                    }
                }
                if marker == '[' {
                    before_rule = rus[..len.max(0) as usize].iter().collect();
                    return Ok(IndexSpec { split, before_rule, index_default, indexes });
                }
                if marker != ',' {
                    break;
                }
            }
            digits = String::new();
            minus = false;
        }
    } else {
        let mut digits = String::new();
        let mut minus = false;
        while {
            len -= 1;
            len >= 0
        } {
            let rl = rus[len as usize];
            if rl == ' ' {
                continue;
            }
            if rl.is_ascii_digit() {
                digits.insert(0, rl);
                continue;
            }
            if rl == '-' {
                minus = true;
                continue;
            }
            if rl == '!' || rl == '.' || rl == ':' {
                if digits.is_empty() {
                    break;
                }
                let value = digits.parse::<i64>().map_err(|_| RuleError::parse("索引格式错误"))?;
                index_default.push(if minus { -value } else { value });
                if rl != ':' {
                    split = rl;
                    before_rule = rus[..len.max(0) as usize].iter().collect();
                    return Ok(IndexSpec { split, before_rule, index_default, indexes });
                }
            } else {
                break;
            }
            digits = String::new();
            minus = false;
        }
    }

    Ok(IndexSpec { split: ' ', before_rule: rus.iter().collect(), index_default, indexes })
}

/// Port of `ElementsSingle.getElementsSingle`.
pub fn elements_single(dom: &mut Dom, context: NodeId, rule: &str) -> Result<Vec<NodeId>, RuleError> {
    elements_single_scoped(dom, Scope::from_id(context), rule)
}

fn elements_single_scoped(dom: &mut Dom, context: Scope, rule: &str) -> Result<Vec<NodeId>, RuleError> {
    let spec = find_indexes(rule)?;
    let mut elements: Vec<NodeId> = if spec.before_rule.is_empty() {
        dom.element_children(context.id())
    } else {
        let rules: Vec<&str> = spec.before_rule.split('.').collect();
        match rules[0] {
            "children" => dom.element_children(context.id()),
            "class" => selector::collect_scoped(dom, context, &Evaluator::Class(argument(rules.get(1)))),
            "tag" => selector::collect_scoped(dom, context, &Evaluator::Tag(normalize(argument(rules.get(1))))),
            "id" => selector::collect_scoped(dom, context, &Evaluator::Id(argument(rules.get(1)))),
            "text" => selector::collect_scoped(dom, context, &Evaluator::ContainsOwnText(argument(rules.get(1)))),
            _ => selector::select_scoped(dom, context, &spec.before_rule)?,
        }
    };

    if spec.split == ' ' {
        return Ok(elements);
    }

    let len = elements.len() as i64;
    let mut selected: Vec<i64> = Vec::new();
    let last = if !spec.index_default.is_empty() {
        spec.index_default.len() as i64 - 1
    } else {
        spec.indexes.len() as i64 - 1
    };
    if spec.indexes.is_empty() {
        let mut index = last;
        while index >= 0 {
            let value = spec.index_default[index as usize];
            if value >= 0 && value < len {
                if !selected.contains(&value) {
                    selected.push(value);
                }
            } else if value < 0 && len >= -value {
                let resolved = value + len;
                if !selected.contains(&resolved) {
                    selected.push(resolved);
                }
            }
            index -= 1;
        }
    } else {
        let mut index = last;
        while index >= 0 {
            match &spec.indexes[index as usize] {
                IndexItem::Single(value) => {
                    if *value >= 0 && *value < len {
                        if !selected.contains(value) {
                            selected.push(*value);
                        }
                    } else if *value < 0 && len >= -*value {
                        let resolved = value + len;
                        if !selected.contains(&resolved) {
                            selected.push(resolved);
                        }
                    }
                }
                IndexItem::Range { start, end, step } => {
                    let mut start = start.unwrap_or(0);
                    if start < 0 {
                        start += len;
                    }
                    let mut end = end.unwrap_or(len - 1);
                    if end < 0 {
                        end += len;
                    }
                    if (start < 0 && end < 0) || (start >= len && end >= len) {
                        index -= 1;
                        continue;
                    }
                    start = start.clamp(0, len - 1);
                    end = end.clamp(0, len - 1);
                    if start == end || *step >= len {
                        if !selected.contains(&start) {
                            selected.push(start);
                        }
                        index -= 1;
                        continue;
                    }
                    let step = if *step > 0 {
                        *step
                    } else if -*step < len {
                        *step + len
                    } else {
                        1
                    };
                    if end > start {
                        let step = step.max(1);
                        let mut value = start;
                        while value <= end {
                            if !selected.contains(&value) {
                                selected.push(value);
                            }
                            value += step;
                        }
                    } else {
                        let step = -step.max(1);
                        let mut value = start;
                        while value >= end {
                            if !selected.contains(&value) {
                                selected.push(value);
                            }
                            value += step;
                        }
                    }
                }
            }
            index -= 1;
        }
    }

    if spec.split == '!' {
        elements = elements
            .into_iter()
            .enumerate()
            .filter(|(index, _)| !selected.contains(&(*index as i64)))
            .map(|(_, element)| element)
            .collect();
    } else if spec.split == '.' {
        elements = selected.iter().map(|index| elements[*index as usize]).collect();
    }
    Ok(elements)
}

fn argument(value: Option<&&str>) -> String {
    value.map(|value| value.to_string()).unwrap_or_default()
}

fn normalize(value: String) -> String {
    value.trim().to_lowercase()
}

/// Frozen `AnalyzeByJSoup.getElements`.
pub fn elements(dom: &mut Dom, context: NodeId, rule: &str) -> Result<Vec<NodeId>, RuleError> {
    elements_parsed(dom, Scope::from_id(context), &SourceRule::parse(rule)?)
}

pub(crate) fn elements_parsed(dom: &mut Dom, context: Scope, source: &SourceRule) -> Result<Vec<NodeId>, RuleError> {
    if source.empty_input {
        return Ok(Vec::new());
    }
    if source.mode == Mode::XPath {
        if source.rule.is_empty() {
            return Err(RuleError::parse("XPath 规则缺少表达式"));
        }
        let mut budget = crate::xpath::Budget::default();
        return xpath_merge(&source.rule, &mut |part| {
            match crate::xpath::select(dom, context.id(), part, &mut budget)? {
                crate::xpath::Matches::Elements(found) => Ok(found),
                crate::xpath::Matches::Values(_) => Err(RuleError::unsupported("XPath 列表规则必须返回 HTML 元素")),
            }
        });
    }
    let (parts, merge) = split_merge(&source.rule);
    let mut results: Vec<Vec<NodeId>> = Vec::new();
    if source.mode == Mode::Css {
        for part in &parts {
            let found = selector::select_scoped(dom, context, part)?;
            let non_empty = !found.is_empty();
            results.push(found);
            if non_empty && merge.as_deref() == Some("||") {
                break;
            }
        }
    } else {
        for part in &parts {
            let trimmed = trim_leading(part);
            let chain = split_rule(&trimmed, &["@"]);
            let found = if chain.len() > 1 {
                let mut current = vec![context];
                for step in &chain {
                    if current.is_empty() {
                        break;
                    }
                    let step = SourceRule::parse(step)?;
                    let mut next = Vec::new();
                    for element in current {
                        next.extend(elements_parsed(dom, element, &step)?.into_iter().map(Scope::Element));
                    }
                    current = next;
                }
                current.into_iter().map(Scope::id).collect()
            } else {
                elements_single_scoped(dom, context, &trimmed)?
            };
            let non_empty = !found.is_empty();
            results.push(found);
            if non_empty && merge.as_deref() == Some("||") {
                break;
            }
        }
    }
    Ok(merge_values(results, merge.as_deref()))
}

/// Frozen `AnalyzeByJSoup.getResultLast`.
fn result_last(dom: &Dom, elements: &[NodeId], last_rule: &str) -> Result<Vec<String>, RuleError> {
    let mut out: Vec<String> = Vec::new();
    match last_rule {
        "text" => {
            for element in elements {
                let text = dom.text(*element);
                if !text.is_empty() {
                    out.push(text);
                }
            }
        }
        "textNodes" => {
            for element in elements {
                let mut nodes: Vec<String> = Vec::new();
                for child in dom.children(*element) {
                    if let NodeKind::Text { text } = dom.kind(*child) {
                        let normalized = dom.is_pseudo_text(*element).then(|| normalise_whitespace(text));
                        let trimmed = normalized.as_deref().unwrap_or(text).trim_matches(|c: char| c <= ' ');
                        if !trimmed.is_empty() {
                            nodes.push(trimmed.to_string());
                        }
                    }
                }
                if !nodes.is_empty() {
                    out.push(nodes.join("\n"));
                }
            }
        }
        "ownText" => {
            for element in elements {
                let text = dom.own_text(*element);
                if !text.is_empty() {
                    out.push(text);
                }
            }
        }
        "html" => {
            let html = serialize::elements_outer_html(dom, elements, true);
            if !html.is_empty() {
                out.push(html);
            }
        }
        // Frozen `all` serializes without the `html` branch's script/style
        // removal (that branch mutates the tree, which this adapter does not).
        "all" => out.push(serialize::elements_outer_html(dom, elements, false)),
        attribute => {
            for element in elements {
                let Some(value) = dom.attr(*element, attribute) else { continue };
                if value.trim().is_empty() || out.iter().any(|existing| existing == value) {
                    continue;
                }
                out.push(value.to_string());
            }
        }
    }
    Ok(out)
}

/// Frozen `AnalyzeByJSoup.getResultList`.
fn result_list(dom: &mut Dom, context: Scope, rule: &str) -> Result<Vec<String>, RuleError> {
    if rule.is_empty() {
        return Ok(Vec::new());
    }
    let mut elements = vec![context];
    let trimmed = trim_leading(rule);
    let chain = split_rule(&trimmed, &["@"]);
    let last = chain.len() - 1;
    for step in &chain[..last] {
        let mut next = Vec::new();
        for element in &elements {
            next.extend(elements_single_scoped(dom, *element, step)?.into_iter().map(Scope::Element));
        }
        elements = next;
    }
    if elements.is_empty() {
        return Ok(Vec::new());
    }
    let elements: Vec<_> = elements.into_iter().map(Scope::id).collect();
    result_last(dom, &elements, &chain[last])
}

/// Frozen `AnalyzeByJSoup.getStringList`.
pub fn string_list(dom: &mut Dom, context: NodeId, rule: &str) -> Result<Vec<String>, RuleError> {
    string_list_parsed(dom, Scope::from_id(context), &SourceRule::parse(rule)?)
}

fn string_list_parsed(dom: &mut Dom, context: Scope, source: &SourceRule) -> Result<Vec<String>, RuleError> {
    if source.empty_input {
        return Ok(Vec::new());
    }
    if source.rule.is_empty() {
        return Ok(vec![dom.data(context.id())]);
    }
    if source.mode == Mode::XPath {
        let mut budget = crate::xpath::Budget::default();
        return xpath_merge(&source.rule, &mut |part| {
            crate::xpath::select(dom, context.id(), part, &mut budget)?.strings(dom, &mut budget)
        });
    }
    let (parts, merge) = split_merge(&source.rule);
    let mut results: Vec<Vec<String>> = Vec::new();
    for part in &parts {
        let values = if source.mode == Mode::Css {
            let Some(last_index) = part.rfind('@') else {
                return Err(RuleError::unsupported("CSS 规则缺少提取方式"));
            };
            let elements = selector::select_scoped(dom, context, &part[..last_index])?;
            result_last(dom, &elements, &part[last_index + 1..])?
        } else {
            result_list(dom, context, part)?
        };
        if !values.is_empty() {
            results.push(values);
            if merge.as_deref() == Some("||") {
                break;
            }
        }
    }
    Ok(merge_values(results, merge.as_deref()))
}

/// The frozen wrapper receives the original response string, not a reprinted document.
fn current_html(dom: &Dom, context: Scope, html: Option<&str>) -> String {
    if matches!(context, Scope::Input) {
        if let Some(html) = html {
            return html.to_owned();
        }
    }
    serialize::outer_html(dom, context.id())
}

/// Joined scalar extraction and replacement, before the caller's entity pass.
fn string_joined(
    dom: &mut Dom,
    context: Scope,
    source: &SourceRule,
    html: Option<&str>,
) -> Result<(String, usize), RuleError> {
    if source.mode == Mode::XPath {
        if source.rule.is_empty() {
            let replace = source.replace.as_ref().expect("replacement fields required");
            if replace.regex.is_empty() {
                return Err(RuleError::parse("XPath 规则缺少表达式"));
            }
            let current = current_html(dom, context, html);
            return Ok((apply_replace(&current, replace), 1));
        }
        let mut budget = crate::xpath::Budget::default();
        let (value, count) = xpath_string(dom, context.id(), &source.rule, &mut budget)?;
        // XPath joins an empty match list to "", so replacement still runs.
        let value = match &source.replace {
            Some(replace) => apply_replace(&value, replace),
            None => value,
        };
        return Ok((value, count));
    }
    let values = string_list_parsed(dom, context, source)?;
    let count = values.len();
    // The default getString sees null when jsoup matched nothing, so ## has no value to replace.
    if count == 0 {
        return Ok((String::new(), 0));
    }
    let joined = match values.len() {
        0 => String::new(),
        1 => values[0].clone(),
        _ => values.join("\n"),
    };
    let replaced = match &source.replace {
        Some(replace) => apply_replace(&joined, replace),
        None => joined,
    };
    Ok((replaced, count))
}

/// Frozen `AnalyzeRule.getString`, with the `##` replacement applied to
/// the joined extraction. The count distinguishes a missing pagination list
/// from a value-rule fallback without changing the bridge job shape.
pub fn string_with_count(dom: &mut Dom, context: NodeId, rule: &str) -> Result<(String, usize), RuleError> {
    string_with_html(dom, Scope::from_id(context), &SourceRule::parse(rule)?, None, true)
}

pub(crate) fn string_with_html(
    dom: &mut Dom,
    context: Scope,
    source: &SourceRule,
    html: Option<&str>,
    unescape: bool,
) -> Result<(String, usize), RuleError> {
    let (joined, count) = string_joined(dom, context, source, html)?;
    Ok((if unescape { unescape_html(&joined) } else { joined }, count))
}

/// Frozen `AnalyzeRule.getString(rule, unescape = false)`: the same joined
/// extraction and `##` replacement as [`string_with_count`], with no entity
/// unescape. The frozen content stage reads `ruleContent.content` this way
/// (`BookContent.kt:177`) and runs `unescapeHtml4` after the formatter.
pub fn string_raw_with_count(
    dom: &mut Dom,
    context: NodeId,
    rule: &str,
) -> Result<(String, usize), RuleError> {
    string_with_html(dom, Scope::from_id(context), &SourceRule::parse(rule)?, None, false)
}

/// Frozen `AnalyzeRule.getStringList` (`AnalyzeRule.kt:159-235`): the per-item
/// list read. It builds on the same extraction as [`string_with_count`]
/// (`AnalyzeByJSoup.getStringList`) but takes the two steps that read takes
/// differently: the `##` field runs on *each* value instead of on the joined
/// value (`:209-219`), and no entity unescape happens - the unescape is
/// `AnalyzeRule.getString`'s own last step (`:309-313`) and the list read never
/// reaches it.
///
/// A page's next-page rule is read this way (`BookChapterList.kt:194`,
/// `BookContent.kt:187`), so its `##` runs per declared item and its values
/// reach the caller as the extraction left them.
pub fn string_list_with_count(
    dom: &mut Dom,
    context: NodeId,
    rule: &str,
) -> Result<(Vec<String>, usize), RuleError> {
    string_list_with_html(dom, Scope::from_id(context), &SourceRule::parse(rule)?, None)
}

pub(crate) fn string_list_with_html(
    dom: &mut Dom,
    context: Scope,
    source: &SourceRule,
    html: Option<&str>,
) -> Result<(Vec<String>, usize), RuleError> {
    if source.mode == Mode::XPath && source.rule.is_empty() {
        let current = current_html(dom, context, html);
        let replaced = apply_replace(&current, source.replace.as_ref().expect("replacement required"));
        let values: Vec<_> = replaced.split('\n').map(str::to_owned).collect();
        let count = values.len();
        return Ok((values, count));
    }
    let values = string_list_parsed(dom, context, source)?;
    let values = match &source.replace {
        Some(replace) => values
            .into_iter()
            .map(|value| apply_replace(&value, replace))
            .collect(),
        None => values,
    };
    let count = values.len();
    Ok((values, count))
}

pub fn string(dom: &mut Dom, context: NodeId, rule: &str) -> Result<String, RuleError> {
    string_with_count(dom, context, rule).map(|(value, _)| value)
}

#[cfg(test)]
mod tests {
    use super::*;

    const DOC: &str = r#"
        <div class="info"><span>A</span><span>B</span><span>C</span><span>D</span></div>
        <ul class="chapters"><li><a href="/ad">忽略</a></li><li><a href="/1">第一章</a></li></ul>
        <div class="chapter_content">第一段<br>第二段<span>嵌套广告</span><br>第三段</div>
        <a href="/2">下一页</a>
        <div id="meta" data-id="42">作者：忘语</div>
    "#;

    fn text(rule: &str) -> String {
        let mut dom = Dom::parse(DOC);
        string(&mut dom, 0, rule).expect("rule evaluates")
    }

    fn list(rule: &str) -> Vec<String> {
        let mut dom = Dom::parse(DOC);
        string_list(&mut dom, 0, rule).expect("rule evaluates")
    }

    #[test]
    fn legacy_ordered_indices_and_chains() {
        assert_eq!(text(".info span.1:3:0@text"), "B\nD\nA");
        assert_eq!(list(".chapters li!0@a@href"), vec!["/1"]);
        assert_eq!(list(".chapters li[0]@a@href"), vec!["/ad"]);
        assert_eq!(list(".chapters li[1,0]@a@href"), vec!["/1", "/ad"]);
        // A `[i, a:b:c]` list: negative start, step past the end of the list.
        assert_eq!(list(".chapters li[-1:0]@a@href"), vec!["/1", "/ad"]);
        // A range whose step is not smaller than the list collapses to its start.
        assert_eq!(list(".chapters li[0:2:2]@a@href"), vec!["/ad"]);
        assert_eq!(list(".info span[0:3:2]@text"), vec!["A", "C"]);
        // A negative step is shifted by the list length, as the frozen scanner does.
        assert_eq!(list(".info span[3:0:-2]@text"), vec!["D", "B"]);
        // `@@` escapes the mode detection, so the rule stays a selector.
        assert_eq!(text("@@#meta@text"), "作者：忘语");
        assert_eq!(text(".info span.-1@text"), "D");
        assert_eq!(text(".info span@textNodes"), "A\nB\nC\nD");
        assert_eq!(list("text.下一页@href"), vec!["/2"]);
        assert_eq!(text(".chapter_content@textNodes"), "第一段\n第二段\n第三段");
    }

    #[test]
    fn entities_are_unescaped_like_the_frozen_get_string() {
        let mut dom = Dom::parse("<div id=\"e\">A&amp;amp;B</div>");
        assert_eq!(string(&mut dom, 0, "#e@text").unwrap(), "A&B");
    }

    #[test]
    fn the_raw_read_answers_analyze_string_unescape_false() {
        // jsoup's `text()` normalizes `&nbsp;` to a plain space before either
        // read, so `&amp;` is the entity that distinguishes the two.
        let mut dom = Dom::parse("<div id=\"e\">A&amp;amp;B&nbsp;C</div>");
        // The default read spends the one unescape; the raw read keeps the
        // entity text, the shape `ruleContent.content` is read with.
        assert_eq!(string_with_count(&mut dom, 0, "#e@text").unwrap(), ("A&B C".to_string(), 1));
        assert_eq!(string_raw_with_count(&mut dom, 0, "#e@text").unwrap(), ("A&amp;B C".to_string(), 1));
        // The `##` replacement still runs on the joined value before either
        // answer; only the trailing entity pass differs.
        let (raw, count) = string_raw_with_count(&mut dom, 0, "#e@text##B##&amp;").unwrap();
        assert_eq!(raw, "A&amp;&amp; C");
        assert_eq!(count, 1);
        assert_eq!(string_with_count(&mut dom, 0, "#e@text##B##&amp;").unwrap(), ("A&& C".to_string(), 1));
        // Nothing matched: both reads answer the empty value and a zero count.
        assert_eq!(string_raw_with_count(&mut dom, 0, "#missing@text").unwrap(), (String::new(), 0));
    }

    #[test]
    fn all_keeps_script_and_style_nodes() {
        let mut dom = Dom::parse("<div id=\"c\"><script>var a=1;</script>正文</div>");
        let all = string(&mut dom, 0, "#c@all").unwrap();
        assert!(all.contains("<script>var a=1;</script>"), "{all}");
        let html = string(&mut dom, 0, "#c@html").unwrap();
        assert!(!html.contains("<script>"), "{html}");
    }

    #[test]
    fn extraction_operations() {
        assert_eq!(text(".chapter_content@text"), "第一段 第二段嵌套广告 第三段");
        assert_eq!(text(".chapter_content@ownText"), "第一段 第二段 第三段");
        assert_eq!(list(".chapters li@a@html"), vec!["<a href=\"/ad\">忽略</a>
<a href=\"/1\">第一章</a>"]);
        assert_eq!(list("#meta@data-id"), vec!["42"]);
        assert_eq!(list(".chapters a@href"), vec!["/ad", "/1"]);
        assert_eq!(text("#meta@text##^作者：##"), "忘语");
    }

    #[test]
    fn unmatched_replacement_keeps_default_value_and_list_empty() {
        let mut dom = Dom::parse("<div class='body'>first</div>");
        let rule = "a.next@href##$##,{\"webView\":true}";
        assert!(string_list(&mut dom, 0, rule).unwrap().is_empty());
        assert_eq!(string_with_count(&mut dom, 0, rule).unwrap(), (String::new(), 0));
    }

    #[test]
    fn split_replace_keeps_the_trailing_empty_field() {
        let (rule, replace) = split_replace("#meta@text");
        assert_eq!(rule, "#meta@text");
        assert!(replace.is_none());
        // The empty field a trailing `##` leaves is a real third field.
        let (rule, replace) = split_replace("#meta@text##忘语##");
        assert_eq!(rule, "#meta@text");
        let replace = replace.expect("a trailing ## is a replacement");
        assert_eq!(
            (replace.regex.as_str(), replace.replacement.as_str(), replace.replace_first),
            ("忘语", "", false)
        );
        // Three delimiters are four fields, so the width that sets `replaceFirst`
        // is reached by `##` alone, not only by `###`.
        let (_, replace) = split_replace("#meta@text##忘语##忘语先生##");
        let replace = replace.expect("three delimiters are four fields");
        assert_eq!(
            (replace.regex.as_str(), replace.replacement.as_str(), replace.replace_first),
            ("忘语", "忘语先生", true)
        );
        let (_, replace) = split_replace("#meta@text##忘语##忘语先生###");
        let replace = replace.expect("### is four fields");
        assert_eq!(
            (replace.regex.as_str(), replace.replacement.as_str(), replace.replace_first),
            ("忘语", "忘语先生", true)
        );
    }

    #[test]
    fn analyze_string_list_replaces_each_item_and_keeps_entities() {
        let mut dom = Dom::parse(
            "<div id=\"e\">A&amp;amp;B</div><ul class=\"pages\">\
             <li><a href=\"/p/1\">1</a></li><li><a href=\"/p/2\">2</a></li></ul>",
        );
        // The `##` field runs on each value, so an anchored pattern rewrites
        // every item; the single-value read runs the same field on the join,
        // where the same anchor reaches only the first line.
        let (values, count) =
            string_list_with_count(&mut dom, 0, ".pages li@a@href##^/p/##/page/").unwrap();
        assert_eq!(values, vec!["/page/1", "/page/2"]);
        assert_eq!(count, 2);
        assert_eq!(string(&mut dom, 0, ".pages li@a@href##^/p/##/page/").unwrap(), "/page/1\n/p/2");
        // The list read answers the extraction as it is; only the single-value
        // read unescapes entities, and it does so last.
        assert_eq!(string_list_with_count(&mut dom, 0, "#e@text").unwrap().0, vec!["A&amp;B"]);
        assert_eq!(string(&mut dom, 0, "#e@text").unwrap(), "A&B");
        // A single match is the same value either read: no join happens.
        assert_eq!(
            string_list_with_count(&mut dom, 0, ".pages li.0@a@href##^/p/##/page/").unwrap(),
            (vec!["/page/1".to_string()], 1)
        );
    }

    #[test]
    fn a_list_item_keeps_its_own_newline() {
        let mut dom = Dom::parse(
            "<ul class=\"pages\"><li><a href=\"/p/1\">1</a></li>\
             <li><a href=\"/p/2\n/p/3\">2</a></li></ul>",
        );
        // Two matches, and the second value carries a newline of its own: the
        // list read keeps it as one value, where a joined value split back
        // apart would answer three.
        assert_eq!(
            string_list_with_count(&mut dom, 0, ".pages li@a@href").unwrap(),
            (vec!["/p/1".to_string(), "/p/2\n/p/3".to_string()], 2)
        );
    }

    #[test]
    fn replacements_follow_the_frozen_field_rules() {
        // A trailing `##` leaves four fields, which is the frozen `replaceFirst`;
        // that branch answers with the replaced *match*, not the whole value.
        assert_eq!(text("#meta@text##忘语##忘语先生##"), "忘语先生");
        // `###` reaches the same branch.
        assert_eq!(text("#meta@text##忘语##忘语先生###"), "忘语先生");
        // Java capture references survive a Chinese suffix.
        assert_eq!(text("#meta@text##(作者)：##$1是###"), "作者是");
        assert_eq!(text("#meta@text##(作者)：##$1是##"), "作者是");
        // An unknown group reference is Java's exception path: the frozen
        // `runCatching` answers with the raw replacement.
        assert_eq!(text("#meta@text##忘语##$9##"), "$9");
        assert_eq!(text("#meta@text##忘语##$9###"), "$9");
        // Two fields replace every match of the pattern.
        assert_eq!(text("#meta@text##^作者：##"), "忘语");
    }

    #[test]
    fn merge_operators() {
        assert_eq!(list(".info span@text||#meta@data-id"), vec!["A", "B", "C", "D"]);
        assert_eq!(list("#nothing@text||#meta@data-id"), vec!["42"]);
        assert_eq!(list(".info span@text&&#meta@data-id"), vec!["A", "B", "C", "D", "42"]);
        assert_eq!(
            list(".info span.0:1@text%%#meta@data-id"),
            vec!["A", "42", "B"]
        );
    }

    #[test]
    fn legacy_sub_syntax() {
        assert_eq!(list("class.info@text"), vec!["ABCD"]);
        assert_eq!(text("tag.span@text"), "A
B
C
D
嵌套广告");
        assert_eq!(text("id.meta@text"), "作者：忘语");
        // `children` on the document context is the `<html>` element, as frozen, and
        // the whole-document text shows jsoup's block spacing.
        assert_eq!(text("children.0@text"), "ABCD 忽略 第一章 第一段 第二段嵌套广告 第三段 下一页 作者：忘语");
    }

    #[test]
    fn css_mode_rules() {
        assert_eq!(text("@CSS:.info span@text"), "A
B
C
D");
        assert_eq!(list("@CSS:div#meta@data-id"), vec!["42"]);
        assert_eq!(list("@CSS:ul.chapters li:first-child a@href"), vec!["/ad"]);
        assert_eq!(text("@CSS:.chapters li:nth-child(2) a@text"), "第一章");
    }

    #[test]
    fn unsupported_rule_families_fail_loudly() {
        let mut dom = Dom::parse(DOC);
        for rule in [
            "div@js:result",
            "div@XPath://a",
            "@Json:$.a",
            "div@href$1",
            "div{{page}}",
        ] {
            let error = string(&mut dom, 0, rule).expect_err(rule);
            assert_eq!(error.kind, RuleErrorKind::Unsupported, "{}", rule);
        }
    }
}
