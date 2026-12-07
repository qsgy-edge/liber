//! JsoupXpath 2.5.3 location paths over the existing arena DOM.

use std::collections::{HashMap, HashSet};

use crate::dom::{Dom, NodeId, NodeKind, normalise_whitespace};
use crate::{rule::RuleError, serialize};

pub(crate) enum Matches {
    Elements(Vec<NodeId>),
    Values(Vec<String>),
}

impl Matches {
    pub(crate) fn strings(self, dom: &Dom) -> Vec<String> {
        match self {
            Self::Elements(nodes) => nodes
                .into_iter()
                .map(|node| serialize::outer_html(dom, node))
                .collect(),
            Self::Values(values) => values,
        }
    }
}

fn unsupported(expression: &str) -> RuleError {
    RuleError::unsupported(format!("不支持的 XPath 表达式：{expression}"))
}

fn malformed(expression: &str) -> RuleError {
    RuleError::parse(format!("无效的 XPath 表达式：{expression}"))
}

fn name(text: &str) -> bool {
    let mut chars = text.chars();
    matches!(chars.next(), Some(c) if c == '_' || c.is_alphabetic())
        && chars.all(|c| c.is_alphanumeric() || matches!(c, '_' | '-' | '.'))
}

/// Split separators only outside predicates, function arguments and literals.
fn split_top(expression: &str, separator: char) -> Result<Vec<&str>, RuleError> {
    let mut parts = Vec::new();
    let mut start = 0;
    let mut delimiters = Vec::new();
    let mut quote = None;
    for (index, c) in expression.char_indices() {
        if let Some(active) = quote {
            if c == active {
                quote = None;
            }
            continue;
        }
        match c {
            '\'' | '"' => quote = Some(c),
            '[' => delimiters.push(']'),
            '(' => delimiters.push(')'),
            ']' | ')' if delimiters.pop() != Some(c) => return Err(malformed(expression)),
            c if c == separator && delimiters.is_empty() => {
                parts.push(expression[start..index].trim());
                start = index + c.len_utf8();
            }
            _ => {}
        }
    }
    if quote.is_some() || !delimiters.is_empty() {
        return Err(malformed(expression));
    }
    parts.push(expression[start..].trim());
    Ok(parts)
}

/// A `JXDocument` starts at Document.children(), and `JXNode.sel` starts at the
/// selected element. Descendant selection includes those roots; a child step doesn't.
fn roots(dom: &Dom, context: NodeId) -> Vec<NodeId> {
    if matches!(dom.kind(context), NodeKind::Document) {
        dom.element_children(context)
    } else {
        vec![context]
    }
}

fn subtree(dom: &Dom, root: NodeId) -> impl Iterator<Item = NodeId> + '_ {
    let mut pending = vec![root];
    std::iter::from_fn(move || {
        let node = pending.pop()?;
        pending.extend(dom.children(node).iter().rev().copied());
        Some(node)
    })
}

#[derive(Clone, Copy)]
enum Position {
    Index(i64),
    Last,
}

enum Predicate<'a> {
    Position(Position),
    Attribute(&'a str),
    Equal(&'a str, &'a str, bool),
    Contains(&'a str, &'a str),
    StartsWith(&'a str, &'a str),
}

fn attribute(expression: &str) -> Option<&str> {
    expression
        .trim()
        .strip_prefix('@')
        .map(str::trim)
        .filter(|key| name(key))
}

fn literal(expression: &str) -> Option<&str> {
    let expression = expression.trim();
    let quote = expression.chars().next()?;
    if quote != '\'' && quote != '"' {
        return None;
    }
    let value = expression.strip_prefix(quote)?.strip_suffix(quote)?;
    (!value.contains(quote)).then_some(value)
}

fn predicate(expression: &str) -> Result<Predicate<'_>, RuleError> {
    let expression = expression.trim();
    if let Ok(index) = expression.parse::<i64>() {
        return Ok(Predicate::Position(Position::Index(index)));
    }
    if expression == "last()" {
        return Ok(Predicate::Position(Position::Last));
    }
    if let Some(key) = attribute(expression) {
        return Ok(Predicate::Attribute(key));
    }
    for function in ["contains", "starts-with"] {
        if let Some(args) = expression
            .strip_prefix(function)
            .and_then(|rest| rest.trim_start().strip_prefix('(')?.strip_suffix(')'))
        {
            if let [key, value] = split_top(args, ',')?.as_slice() {
                if let (Some(key), Some(value)) = (attribute(key), literal(value)) {
                    return Ok(if function == "contains" {
                        Predicate::Contains(key, value)
                    } else {
                        Predicate::StartsWith(key, value)
                    });
                }
            }
            return Err(unsupported(expression));
        }
    }
    if let [left, right] = split_top(expression, '=')?.as_slice() {
        let unequal = left.ends_with('!');
        let left = left.strip_suffix('!').unwrap_or(left);
        if let (Some(key), Some(value)) = (attribute(left), literal(right)) {
            return Ok(Predicate::Equal(key, value, unequal));
        }
    }
    Err(unsupported(expression))
}

fn element_step(step: &str) -> Result<(&str, Vec<Predicate<'_>>), RuleError> {
    let (tag, mut rest) = step
        .find('[')
        .map_or((step, ""), |i| (&step[..i], &step[i..]));
    let tag = tag.trim();
    // JsoupXpath's lexer reserves the lowercase `html` token for html().
    if tag == "html" {
        return Err(malformed(step));
    }
    if tag != "*" && tag != "." && !name(tag) {
        return Err(unsupported(step));
    }
    let mut predicates = Vec::new();
    while let Some(body) = rest.strip_prefix('[') {
        // split_top already validated the balanced path. Find the closing bracket
        // outside quoted attribute values; nested predicates are out of scope.
        let mut quote = None;
        let mut closing = None;
        for (index, c) in body.char_indices() {
            if let Some(active) = quote {
                if c == active {
                    quote = None;
                }
            } else if matches!(c, '\'' | '"') {
                quote = Some(c);
            } else if c == ']' {
                closing = Some(index);
                break;
            } else if c == '[' {
                return Err(unsupported(step));
            }
        }
        let end = closing.ok_or_else(|| malformed(step))?;
        predicates.push(predicate(&body[..end])?);
        rest = body[end + 1..].trim_start();
    }
    if !rest.is_empty() {
        return Err(unsupported(step));
    }
    Ok((tag, predicates))
}

fn filter_position(dom: &Dom, nodes: &mut Vec<NodeId>, position: Position) {
    let mut siblings = HashMap::new();
    let mut indexed = nodes.clone();
    indexed.sort_unstable();
    let mut ranks = HashMap::new();
    let needs_total = matches!(position, Position::Last | Position::Index(i64::MIN..=-1));
    let mut by_tag: HashMap<&str, Vec<NodeId>> = HashMap::new();
    for node in indexed {
        let tag = dom.element_name(node).expect("element step");
        let sibling_count = siblings.entry((dom.parent(node), tag)).or_insert(0_i64);
        *sibling_count += 1;
        ranks.insert(node, *sibling_count);
        if needs_total {
            by_tag.entry(tag).or_default().push(node);
        }
    }
    // The arena is in preorder. CommonUtil counts selected, same-tag elements
    // in the parent's subtree (not just siblings) for last()/negative indices.
    let ends = needs_total.then(|| {
        let mut ends: Vec<_> = (0..dom.nodes.len()).collect();
        for node in (0..ends.len()).rev() {
            if let Some(parent) = dom.parent(node) {
                ends[parent] = ends[parent].max(ends[node]);
            }
        }
        ends
    });
    nodes.retain(|&node| {
        let wanted = if let Some(ends) = &ends {
            let parent = dom.parent(node).expect("element has a parent");
            let tagged = &by_tag[dom.element_name(node).expect("element step")];
            let before = tagged.partition_point(|&id| id < parent);
            let after = tagged.partition_point(|&id| id <= ends[parent]);
            let total = (after - before) as i64;
            match position {
                Position::Last => total,
                Position::Index(index) => {
                    let index = total + index + 1;
                    if index < 0 { 1 } else { index }
                }
            }
        } else {
            match position {
                Position::Index(index) => index,
                Position::Last => unreachable!(),
            }
        };
        ranks[&node] == wanted
    });
}

fn select_path(dom: &Dom, context: NodeId, path: &str) -> Result<Matches, RuleError> {
    let mut nodes = roots(dom, context);
    let path = path.strip_prefix('/').unwrap_or(path);
    let steps = split_top(path, '/')?;
    let mut steps = steps.iter().copied().peekable();
    while let Some(mut step) = steps.next() {
        let recursive = step.is_empty();
        if recursive {
            step = steps
                .next()
                .filter(|step| !step.is_empty())
                .ok_or_else(|| malformed(path))?;
        }
        let terminal = steps.peek().is_none();
        if let Some(key) = attribute(step) {
            if !terminal {
                return Err(unsupported(path));
            }
            let values = if recursive {
                nodes
                    .into_iter()
                    .flat_map(|node| subtree(dom, node))
                    .filter_map(|node| dom.attr(node, key).map(str::to_owned))
                    .collect()
            } else {
                nodes
                    .into_iter()
                    .map(|node| dom.attr(node, key).unwrap_or("").to_owned())
                    .collect()
            };
            return Ok(Matches::Values(values));
        }
        if matches!(step, "text()" | "allText()" | "html()" | "outerHtml()") {
            if !terminal {
                return Err(unsupported(path));
            }
            let mut values = Vec::new();
            for node in nodes {
                match step {
                    "allText()" => values.push(dom.text(node)),
                    "html()" => values.push(serialize::inner_html(dom, node)),
                    "outerHtml()" => values.push(serialize::outer_html(dom, node)),
                    "text()" if recursive => {
                        for child in subtree(dom, node) {
                            if let NodeKind::Text { text } = dom.kind(child) {
                                values.push(normalise_whitespace(text).trim().to_owned());
                            }
                        }
                    }
                    "text()" if dom.is_tag(node, "script") => {
                        values.push(normalise_whitespace(&dom.data(node)).trim().to_owned());
                    }
                    "text()" => {
                        for &child in dom.children(node) {
                            if let NodeKind::Text { text } = dom.kind(child) {
                                values.push(normalise_whitespace(text).trim().to_owned());
                            }
                        }
                    }
                    _ => unreachable!(),
                }
            }
            return Ok(Matches::Values(values));
        }
        let (tag, predicates) = element_step(step)?;
        if tag != "." {
            let mut seen = HashSet::new();
            let tag_matches = |node| {
                dom.element_name(node).is_some_and(|name| {
                    tag == "*"
                        || if recursive {
                            name.eq_ignore_ascii_case(tag)
                        } else {
                            name == tag
                        }
                })
            };
            nodes = if recursive {
                nodes
                    .into_iter()
                    .flat_map(|node| subtree(dom, node))
                    .filter(|&node| tag_matches(node) && seen.insert(node))
                    .collect()
            } else {
                nodes
                    .into_iter()
                    .flat_map(|node| dom.element_children(node))
                    .filter(|&node| tag_matches(node))
                    .collect()
            };
        } else if recursive || !predicates.is_empty() {
            return Err(unsupported(step));
        }
        for predicate in predicates {
            let value = |node, key| dom.attr(node, key).unwrap_or("");
            match predicate {
                Predicate::Position(position) => filter_position(dom, &mut nodes, position),
                Predicate::Attribute(key) => {
                    nodes.retain(|&node| !value(node, key).trim().is_empty())
                }
                Predicate::Equal(key, expected, unequal) => {
                    nodes.retain(|&node| (value(node, key) == expected) != unequal);
                }
                Predicate::Contains(key, expected) => {
                    nodes.retain(|&node| value(node, key).contains(expected))
                }
                Predicate::StartsWith(key, expected) => {
                    nodes.retain(|&node| value(node, key).starts_with(expected))
                }
            }
        }
    }
    Ok(Matches::Elements(nodes))
}

pub(crate) fn select(dom: &Dom, context: NodeId, expression: &str) -> Result<Matches, RuleError> {
    let expression = expression.trim();
    let alternatives = split_top(expression, '|')?;
    if alternatives.len() == 1 {
        if let Some(path) = expression
            .strip_prefix("count(")
            .and_then(|body| body.strip_suffix(')'))
        {
            let Matches::Elements(nodes) = select_path(dom, context, path.trim())? else {
                return Err(unsupported(expression));
            };
            return Ok(Matches::Values(vec![nodes.len().to_string()]));
        }
        return select_path(dom, context, expression);
    }
    // The element union concatenates, including duplicates. JsoupXpath has
    // separate coercion rules for mixed/non-element operands.
    let mut union = Vec::new();
    for path in alternatives {
        let Matches::Elements(nodes) = select_path(dom, context, path)? else {
            return Err(unsupported(expression));
        };
        union.extend(nodes);
    }
    Ok(Matches::Elements(union))
}
