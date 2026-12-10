//! JsoupXpath 2.5.3 location paths over the existing arena DOM.

use std::collections::{HashMap, HashSet};

use crate::dom::{Dom, NodeId, NodeKind, is_block, java_trim, normalise_whitespace};
use crate::{rule::RuleError, selector, serialize};

pub(crate) enum Matches {
    Elements(Vec<NodeId>),
    Values(Vec<String>),
}

impl Matches {
    pub(crate) fn strings(self, dom: &Dom, budget: &mut Budget) -> Result<Vec<String>, RuleError> {
        match self {
            Self::Elements(nodes) => nodes
                .into_iter()
                .map(|node| budget.render_html(dom, node, false))
                .collect(),
            Self::Values(values) => Ok(values),
        }
    }
}

/// One rule context, shared across paths and Legado merge branches. All XPath
/// jobs run synchronously; overlapping traversals and repeated values must not
/// amplify a page without a bound.
pub(crate) struct Budget {
    visits: usize,
    bytes: usize,
}

impl Default for Budget {
    fn default() -> Self {
        Self {
            visits: 1_000_000,
            bytes: 8 * 1024 * 1024,
        }
    }
}

impl Budget {
    fn spend_visits(&mut self, visits: usize) -> Result<(), RuleError> {
        self.visits = self.visits.checked_sub(visits).ok_or_else(limit)?;
        Ok(())
    }

    fn spend_bytes(&mut self, bytes: usize) -> Result<(), RuleError> {
        // Charge the string entry even when the value is empty.
        self.bytes = self
            .bytes
            .checked_sub(bytes.saturating_add(size_of::<String>()))
            .ok_or_else(limit)?;
        Ok(())
    }

    fn copy(&mut self, value: &str) -> Result<String, RuleError> {
        self.spend_bytes(value.len())?;
        Ok(value.to_owned())
    }

    fn render_html(&mut self, dom: &Dom, node: NodeId, inner: bool) -> Result<String, RuleError> {
        for child in subtree(dom, node) {
            // The shared pretty printer checks siblings for indentation.
            let siblings = dom
                .parent(child)
                .map_or(1, |parent| dom.children(parent).len());
            self.spend_visits(siblings)?;
        }
        self.spend_bytes(0)?;
        let html = serialize::limited_html(dom, node, inner, self.bytes).ok_or_else(limit)?;
        self.bytes -= html.len();
        Ok(html)
    }

    fn render(
        &mut self,
        dom: &Dom,
        node: NodeId,
        render: impl FnOnce() -> String,
    ) -> Result<String, RuleError> {
        for child in subtree(dom, node) {
            let bytes = match dom.kind(child) {
                NodeKind::Text { text } | NodeKind::Data { text } | NodeKind::Comment { text } => {
                    text.len()
                }
                _ => 0,
            };
            self.spend_visits(bytes.saturating_add(1))?;
            if dom.element_name(child).is_some_and(is_block) {
                // Element.text() checks the next sibling of each block.
                if let Some(parent) = dom.parent(child) {
                    self.spend_visits(dom.children(parent).len())?;
                }
            }
        }
        self.spend_bytes(0)?;
        let value = render();
        self.bytes = self.bytes.checked_sub(value.len()).ok_or_else(limit)?;
        Ok(value)
    }
}

fn limit() -> RuleError {
    RuleError::runtime("XPath 规则超过求值或输出上限")
}

fn unsupported(expression: &str) -> RuleError {
    RuleError::unsupported(format!("不支持的 XPath 表达式：{expression}"))
}

fn malformed(expression: &str) -> RuleError {
    RuleError::parse(format!("无效的 XPath 表达式：{expression}"))
}

fn is_xpath_name(text: &str) -> bool {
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
                parts.push(&expression[start..index]);
                start = index + c.len_utf8();
            }
            _ => {}
        }
    }
    if quote.is_some() || !delimiters.is_empty() {
        return Err(malformed(expression));
    }
    parts.push(&expression[start..]);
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
    Equal(&'a str, &'a str),
    NotEqual(&'a str, &'a str),
    Contains(&'a str, &'a str),
    StartsWith(&'a str, &'a str),
}

fn attribute(expression: &str) -> Option<&str> {
    expression
        .trim()
        .strip_prefix('@')
        .map(str::trim)
        .filter(|key| is_xpath_name(key))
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

fn call_tail<'a>(expression: &'a str, name: &str) -> Option<&'a str> {
    expression
        .strip_prefix(name)?
        .trim_start()
        .strip_prefix('(')
}

fn empty_call_tail<'a>(expression: &'a str, name: &str) -> Option<&'a str> {
    call_tail(expression, name)?.trim_start().strip_prefix(')')
}

fn integer_index(expression: &str) -> Result<Option<i64>, RuleError> {
    let expression = expression.trim();
    if expression.is_empty() || expression.starts_with('+') {
        return Err(malformed(expression));
    }
    let (digits, negative) = match expression.strip_prefix('-') {
        Some(digits) => (digits.trim_start(), true),
        None => (expression, false),
    };
    if digits.is_empty() {
        return Err(malformed(expression));
    }
    if !digits.bytes().all(|byte| byte.is_ascii_digit()) {
        return Ok(None);
    }
    let value = if negative {
        format!("-{digits}").parse()
    } else {
        digits.parse()
    };
    value
        .map(Some)
        .map_err(|_| RuleError::runtime("XPath 位置超出整数范围"))
}

fn predicate(expression: &str) -> Result<Predicate<'_>, RuleError> {
    let expression = expression.trim();
    if let Some(index) = integer_index(expression)? {
        return Ok(Predicate::Position(Position::Index(index)));
    }
    if empty_call_tail(expression, "last").is_some_and(str::is_empty) {
        return Ok(Predicate::Position(Position::Last));
    }
    if let Some(key) = attribute(expression) {
        return Ok(Predicate::Attribute(key));
    }
    for function in ["contains", "starts-with"] {
        if let Some(args) = call_tail(expression, function).and_then(|rest| rest.strip_suffix(')'))
        {
            let args = split_top(args, ',').map_err(|_| unsupported(expression))?;
            if args.len() > 1 && args.iter().any(|arg| arg.trim().is_empty()) {
                return Err(malformed(expression));
            }
            if let [key, value] = args.as_slice() {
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
        if !unequal && left.trim_end().ends_with('!') {
            return Err(malformed(expression));
        }
        let left = left.strip_suffix('!').unwrap_or(left);
        if left.trim().is_empty() || right.trim().is_empty() {
            return Err(malformed(expression));
        }
        if let (Some(key), Some(value)) = (attribute(left), literal(right)) {
            return Ok(if unequal {
                Predicate::NotEqual(key, value)
            } else {
                Predicate::Equal(key, value)
            });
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
    if tag.is_empty() || tag == "html" {
        return Err(malformed(step));
    }
    if tag != "*" && tag != "." && !is_xpath_name(tag) {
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

fn filter_position(
    dom: &Dom,
    nodes: &mut Vec<NodeId>,
    position: Position,
    budget: &mut Budget,
) -> Result<(), RuleError> {
    let needs_total = matches!(position, Position::Last | Position::Index(i64::MIN..=-1));
    if needs_total {
        budget.spend_visits(dom.nodes.len())?;
    }
    if nodes.is_empty() {
        return Ok(());
    }
    // A pristine arena is already in preorder. After CSS inserts pseudo elements,
    // stable IDs no longer describe traversal order or subtree bounds.
    let live_order = if dom.has_pseudo_text() {
        budget.spend_visits(dom.nodes.len())?;
        Some(subtree(dom, 0).collect::<Vec<_>>())
    } else {
        None
    };
    let node_at = |index| live_order.as_ref().map_or(index, |order| order[index]);
    let live_rank = live_order.as_ref().map(|order| {
        let mut rank = vec![0; order.len()];
        for (index, &node) in order.iter().enumerate() {
            rank[node] = index;
        }
        rank
    });
    let preorder = |node| live_rank.as_ref().map_or(node, |rank| rank[node]);

    let mut siblings = HashMap::new();
    let mut indexed = nodes.clone();
    indexed.sort_unstable_by_key(|&node| preorder(node));
    let mut ranks = HashMap::new();
    let mut by_tag: HashMap<&str, Vec<NodeId>> = HashMap::new();
    for node in indexed {
        let tag = dom.element_name(node).expect("element step");
        let sibling_count = siblings.entry((dom.parent(node), tag)).or_insert(0_i64);
        *sibling_count += 1;
        ranks.insert(node, *sibling_count);
        if needs_total {
            by_tag.entry(tag).or_default().push(preorder(node));
        }
    }
    // CommonUtil counts selected, same-tag elements in the parent's subtree
    // (not just siblings) for last()/negative indices.
    let ends = if needs_total {
        let mut ends: Vec<_> = (0..dom.nodes.len()).collect();
        for index in (0..ends.len()).rev() {
            if let Some(parent) = dom.parent(node_at(index)) {
                let parent = preorder(parent);
                ends[parent] = ends[parent].max(ends[index]);
            }
        }
        Some(ends)
    } else {
        None
    };
    nodes.retain(|&node| {
        let wanted = if let Some(ends) = &ends {
            let parent = preorder(dom.parent(node).expect("element has a parent"));
            let tagged = &by_tag[dom.element_name(node).expect("element step")];
            let before = tagged.partition_point(|&rank| rank < parent);
            let after = tagged.partition_point(|&rank| rank <= ends[parent]);
            let total = (after - before) as i64;
            match position {
                Position::Last => total,
                Position::Index(index) => resolve_index(index, total),
            }
        } else {
            match position {
                Position::Index(index) => index,
                Position::Last => unreachable!(),
            }
        };
        ranks[&node] == wanted
    });
    Ok(())
}

fn java_blank(value: &str) -> bool {
    value.chars().all(|c| match c {
        '\u{0085}' | '\u{00a0}' | '\u{2007}' | '\u{202f}' => false,
        '\u{001c}'..='\u{001f}' => true,
        _ => c.is_whitespace(),
    })
}

fn resolve_index(index: i64, total: i64) -> i64 {
    if index >= 0 {
        return index;
    }
    let from_end = total + index + 1;
    if from_end < 0 { 1 } else { from_end }
}

fn matches_attribute(
    dom: &Dom,
    node: NodeId,
    predicate: &Predicate<'_>,
    budget: &mut Budget,
) -> Result<bool, RuleError> {
    let (key, expected) = match *predicate {
        Predicate::Attribute(key) => (key, ""),
        Predicate::Equal(key, expected)
        | Predicate::NotEqual(key, expected)
        | Predicate::Contains(key, expected)
        | Predicate::StartsWith(key, expected) => (key, expected),
        Predicate::Position(_) => unreachable!(),
    };
    budget.spend_visits(dom.attributes(node).len())?;
    let actual = dom.attr(node, key).unwrap_or("");
    budget.spend_visits(actual.len().saturating_add(expected.len()))?;
    Ok(match predicate {
        Predicate::Attribute(_) => !java_blank(actual),
        Predicate::Equal(..) => actual == expected,
        Predicate::NotEqual(..) => actual != expected,
        Predicate::Contains(..) => java_trim(actual).contains(java_trim(expected)),
        Predicate::StartsWith(..) => java_trim(actual).starts_with(java_trim(expected)),
        Predicate::Position(_) => unreachable!(),
    })
}

fn text_values(
    dom: &Dom,
    nodes: Vec<NodeId>,
    recursive: bool,
    predicates: &[i64],
    budget: &mut Budget,
) -> Result<Vec<String>, RuleError> {
    let mut values = Vec::new();
    for node in nodes {
        if !recursive && dom.is_tag(node, "script") {
            if predicates.iter().all(|&index| resolve_index(index, 1) == 1) {
                values.push(budget.render(dom, node, || {
                    java_trim(&normalise_whitespace(&dom.data(node))).to_owned()
                })?);
            }
            continue;
        }
        let mut texts = Vec::new();
        let mut lengths = HashMap::new();
        let iter: Box<dyn Iterator<Item = NodeId>> = if recursive {
            Box::new(subtree(dom, node))
        } else {
            Box::new(dom.children(node).iter().copied())
        };
        for child in iter {
            budget.spend_visits(1)?;
            if let NodeKind::Text { text } = dom.kind(child) {
                let parent = dom.parent(child);
                let length = lengths.entry(parent).or_insert(0_i64);
                *length += 1;
                texts.push((parent, *length, text));
            }
        }
        budget.spend_visits(texts.len().saturating_mul(predicates.len()))?;
        // Filtering pseudo text elements keeps their original index and total.
        for (parent, ordinal, text) in texts {
            if predicates
                .iter()
                .all(|&index| resolve_index(index, lengths[&parent]) == ordinal)
            {
                budget.spend_visits(text.len())?;
                let value = normalise_whitespace(text);
                values.push(budget.copy(java_trim(&value))?);
            }
        }
    }
    Ok(values)
}

fn select_path(
    dom: &Dom,
    context: NodeId,
    path: &str,
    budget: &mut Budget,
) -> Result<Matches, RuleError> {
    let mut nodes = roots(dom, context);
    let path = path.trim();
    let path = path.strip_prefix('/').unwrap_or(path);
    let steps = split_top(path, '/')?;
    let mut steps = steps.iter().map(|step| step.trim()).peekable();
    while let Some(mut step) = steps.next() {
        let recursive = step.is_empty();
        if recursive {
            step = steps
                .next()
                .filter(|step| !step.is_empty())
                .ok_or_else(|| malformed(path))?;
        }
        let terminal = steps.peek().is_none();
        budget.spend_visits(nodes.len())?;
        if step == "@" {
            return Err(malformed(step));
        }
        if let Some(key) = attribute(step) {
            if !terminal {
                return Err(unsupported(path));
            }
            let mut values = Vec::new();
            if recursive {
                for node in nodes.into_iter().flat_map(|node| subtree(dom, node)) {
                    budget.spend_visits(1)?;
                    if let Some(value) = dom.attr(node, key) {
                        values.push(budget.copy(value)?);
                    }
                }
            } else if let [node] = nodes.as_slice() {
                // XpathProcessor emits a scalar only for one direct context.
                let value = dom.attr(*node, key).unwrap_or("");
                budget.spend_visits(value.len())?;
                values.push(budget.copy(java_trim(value))?);
            } else {
                for node in nodes {
                    values.push(budget.copy(dom.attr(node, key).unwrap_or(""))?);
                }
            }
            return Ok(Matches::Values(values));
        }
        if let Some(mut tail) = empty_call_tail(step, "text") {
            if !terminal {
                return Err(unsupported(path));
            }
            let mut predicates = Vec::new();
            while let Some(body) = tail.trim_start().strip_prefix('[') {
                let (index, rest) = body.split_once(']').ok_or_else(|| malformed(step))?;
                predicates.push(integer_index(index)?.ok_or_else(|| unsupported(step))?);
                tail = rest;
            }
            if !tail.trim().is_empty() {
                return Err(unsupported(path));
            }
            return Ok(Matches::Values(text_values(
                dom,
                nodes,
                recursive,
                &predicates,
                budget,
            )?));
        }
        if let Some(terminal_name) = ["allText", "html", "outerHtml"]
            .into_iter()
            .find(|name| empty_call_tail(step, name).is_some_and(str::is_empty))
        {
            // These 2.5.3 node tests use Scope.context() even after `//`.
            if !terminal {
                return Err(unsupported(path));
            }
            let values = nodes
                .into_iter()
                .map(|node| match terminal_name {
                    "allText" => budget.render(dom, node, || {
                        if dom.is_tag(node, "script") {
                            dom.data(node)
                        } else {
                            dom.text(node)
                        }
                    }),
                    _ => budget.render_html(dom, node, terminal_name == "html"),
                })
                .collect::<Result<Vec<_>, _>>()?;
            return Ok(Matches::Values(values));
        }
        let (tag, predicates) = element_step(step)?;
        if tag == "." {
            if !predicates.is_empty() {
                return Err(unsupported(step));
            }
        } else if recursive {
            // JsoupXpath sends recursive name tests to Elements.select(tag),
            // so a dotted name is a CSS class test here, but literal for `/`.
            let evaluator = selector::parse(tag).map_err(|_| unsupported(step))?;
            let class_tests = tag.bytes().filter(|&byte| byte == b'.').count();
            let mut seen = HashSet::new();
            let mut pending: Vec<_> = nodes.into_iter().rev().collect();
            nodes = Vec::new();
            while let Some(node) = pending.pop() {
                budget.spend_visits(1)?;
                if !seen.insert(node) {
                    continue;
                }
                if class_tests != 0 {
                    let attrs = dom.attributes(node).len();
                    // One lookup here, then up to one lookup per CSS class test.
                    budget.spend_visits(attrs.saturating_mul(class_tests + 1))?;
                    budget.spend_visits(dom.class_attr(node).len().saturating_mul(class_tests))?;
                }
                if evaluator.matches(dom, node, node) {
                    nodes.push(node);
                }
                pending.extend(
                    dom.children(node)
                        .iter()
                        .rev()
                        .copied()
                        .filter(|&child| dom.is_element(child)),
                );
            }
        } else {
            let mut children = Vec::new();
            for node in nodes {
                budget.spend_visits(dom.children(node).len())?;
                children.extend(
                    dom.element_children(node)
                        .into_iter()
                        .filter(|&child| tag == "*" || dom.is_tag(child, tag)),
                );
            }
            nodes = children;
        }
        for predicate in predicates {
            budget.spend_visits(nodes.len())?;
            match predicate {
                Predicate::Position(position) => {
                    filter_position(dom, &mut nodes, position, budget)?;
                }
                predicate => {
                    let mut matched = Vec::new();
                    for node in nodes {
                        if matches_attribute(dom, node, &predicate, budget)? {
                            matched.push(node);
                        }
                    }
                    nodes = matched;
                }
            }
        }
    }
    Ok(Matches::Elements(nodes))
}

pub(crate) fn select(
    dom: &Dom,
    context: NodeId,
    expression: &str,
    budget: &mut Budget,
) -> Result<Matches, RuleError> {
    budget.spend_visits(expression.len())?;
    let expression = expression.trim();
    if expression.ends_with(['+', '='])
        || expression
            .strip_suffix('-')
            .is_some_and(|left| left.trim_end().ends_with(')'))
    {
        return Err(malformed(expression));
    }
    if let Some(path) = call_tail(expression, "count").and_then(|body| body.strip_suffix(')')) {
        if split_top(expression, '|')?.len() == 1 {
            // If removing the outer parens unbalances the argument, this is
            // a compound expression (e.g. count(...)+count(...)).
            split_top(path, '|').map_err(|_| unsupported(expression))?;
            if path.trim().is_empty() {
                return Err(unsupported(expression));
            }
            let Matches::Elements(nodes) = select_union(dom, context, path.trim(), budget)? else {
                return Err(unsupported(expression));
            };
            budget.spend_bytes(20)?;
            return Ok(Matches::Values(vec![nodes.len().to_string()]));
        }
    }
    select_union(dom, context, expression, budget)
}

fn select_union(
    dom: &Dom,
    context: NodeId,
    expression: &str,
    budget: &mut Budget,
) -> Result<Matches, RuleError> {
    let alternatives = split_top(expression, '|')?;
    if alternatives.len() == 1 {
        return select_path(dom, context, expression, budget);
    }
    // The element union concatenates, including duplicates. JsoupXpath has
    // separate coercion rules for mixed/non-element operands.
    let mut union = Vec::new();
    for path in alternatives {
        let Matches::Elements(nodes) = select_path(dom, context, path, budget)? else {
            return Err(unsupported(expression));
        };
        union.extend(nodes);
    }
    Ok(Matches::Elements(union))
}
