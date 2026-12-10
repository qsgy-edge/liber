//! jsoup HTML serialization (`Element.outerHtml`) with jsoup's default output
//! settings: pretty printing on, indent amount 1, `base` escape mode.
//!
//! The frozen `html`/`all` extractions return `Elements.outerHtml()`, so the
//! whitespace this module emits is part of the compared output.

use crate::dom::{Dom, NodeId, NodeKind, format_as_block, is_block, is_empty_tag, is_whitespace};

pub fn outer_html(dom: &Dom, id: NodeId) -> String {
    outer_html_with(dom, id, false)
}

pub(crate) fn limited_html(dom: &Dom, id: NodeId, inner: bool, bytes: usize) -> Option<String> {
    let mut accum = HtmlBuffer::new(bytes);
    if inner {
        for &child in dom.children(id) {
            outer_html_into(dom, child, 0, false, &mut accum);
        }
    } else {
        outer_html_into(dom, id, 0, false, &mut accum);
    }
    if accum.overflow {
        return None;
    }
    let html = accum.text;
    Some(if inner { html.trim_matches(|c| c <= ' ').to_owned() } else { html })
}

struct HtmlBuffer {
    text: String,
    max_bytes: usize,
    overflow: bool,
}

impl HtmlBuffer {
    fn new(max_bytes: usize) -> Self {
        Self { text: String::new(), max_bytes, overflow: false }
    }

    fn push_str(&mut self, text: &str) {
        if self.overflow || text.len() > self.max_bytes - self.text.len() {
            self.overflow = true;
        } else {
            self.text.push_str(text);
        }
    }

    fn push(&mut self, ch: char) {
        self.push_str(ch.encode_utf8(&mut [0; 4]));
    }

    fn is_empty(&self) -> bool {
        self.text.is_empty()
    }
}

/// `skip_scripts` reproduces the frozen `html` extraction, which drops every
/// descendant `script` and `style` element before serializing.
pub fn outer_html_with(dom: &Dom, id: NodeId, skip_scripts: bool) -> String {
    let mut accum = HtmlBuffer::new(usize::MAX);
    outer_html_into(dom, id, 0, skip_scripts, &mut accum);
    accum.text
}

/// jsoup `Elements.outerHtml`: elements joined with a newline.
pub fn elements_outer_html(dom: &Dom, ids: &[NodeId], skip_scripts: bool) -> String {
    // Ordinary @html still filters selected script/style roots to empty output,
    // retaining their existing separator slots.
    let retain_filtered_slots = skip_scripts && !ids.iter().any(|&id| dom.is_pseudo_text(id));
    let mut html = String::new();
    for (index, &id) in ids.iter().enumerate() {
        if !html.is_empty() || (retain_filtered_slots && index != 0) {
            html.push('\n');
        }
        html.push_str(&outer_html_with(dom, id, skip_scripts));
    }
    html
}

fn outer_html_into(dom: &Dom, id: NodeId, depth: usize, skip_scripts: bool, accum: &mut HtmlBuffer) {
    if accum.overflow {
        return;
    }
    if skip_scripts {
        if let Some(name) = dom.element_name(id) {
            if name == "script" || name == "style" {
                return;
            }
        }
    }
    match dom.kind(id) {
        NodeKind::Document => {
            for child in dom.children(id).to_vec() {
                outer_html_into(dom, child, depth, skip_scripts, accum);
            }
        }
        NodeKind::Doctype { name } => {
            if node_sibling_index(dom, id) > 0 {
                accum.push('\n');
            }
            accum.push_str("<!doctype ");
            accum.push_str(&name.to_ascii_lowercase());
            accum.push('>');
        }
        NodeKind::Comment { text } => {
            if comment_indents(dom, id) {
                indent(accum, depth);
            }
            accum.push_str("<!--");
            accum.push_str(text);
            accum.push_str("-->");
        }
        NodeKind::Text { text } => text_html(dom, id, text, depth, accum),
        NodeKind::Data { text } => accum.push_str(text),
        NodeKind::PseudoTextElement => {
            for &child in dom.children(id) {
                outer_html_into(dom, child, depth + 1, skip_scripts, accum);
            }
        }
        NodeKind::Element { name, .. } => element_html(dom, id, name, depth, skip_scripts, accum),
    }
}

fn element_html(dom: &Dom, id: NodeId, name: &str, depth: usize, skip_scripts: bool, accum: &mut HtmlBuffer) {
    if should_indent(dom, id) && !accum.is_empty() {
        indent(accum, depth);
    }
    accum.push('<');
    accum.push_str(name);
    attributes_html(dom, id, accum);
    let children = dom.children(id).to_vec();
    if children.is_empty() && is_empty_tag(name) {
        accum.push('>');
        return;
    }
    accum.push('>');
    for child in children.iter() {
        outer_html_into(dom, *child, depth + 1, skip_scripts, accum);
    }
    if !children.is_empty()
        && format_as_block(name)
        && !dom.preserve_whitespace(dom.parent(id))
    {
        indent(accum, depth);
    }
    accum.push_str("</");
    accum.push_str(name);
    accum.push('>');
}

fn text_html(dom: &Dom, id: NodeId, text: &str, depth: usize, accum: &mut HtmlBuffer) {
    let parent = dom.parent(id);
    let normalise_white = !dom.preserve_whitespace(parent);
    let trim_like_block = parent
        .map(|parent_id| {
            let parent_name = dom.element_name(parent_id).unwrap_or("");
            is_block(parent_name) || format_as_block(parent_name)
        })
        .unwrap_or(false);
    let sibling_index = node_sibling_index(dom, id);
    let mut trim_leading = false;
    let mut trim_trailing = false;
    if normalise_white {
        trim_leading = (trim_like_block && sibling_index == 0)
            || dom.parent(id).map(|parent_id| matches!(dom.kind(parent_id), NodeKind::Document)).unwrap_or(false);
        trim_trailing = trim_like_block && dom.next_sibling(id).is_none();
        let next = dom.next_sibling(id);
        let previous = dom.previous_sibling(id);
        let is_blank = text.chars().all(is_whitespace);
        let could_skip = next
            .map(|next_id| {
                (dom.is_element(next_id) && should_indent(dom, next_id))
                    || (matches!(dom.kind(next_id), NodeKind::Text { .. }) && dom.text_is_blank(next_id))
            })
            .unwrap_or(false)
            || previous
                .map(|previous_id| {
                    dom.element_name(previous_id)
                        .map(|name| is_block(name) || name == "br")
                        .unwrap_or(false)
                })
                .unwrap_or(false);
        if could_skip && is_blank {
            return;
        }
        let parent_format_as_block = parent
            .map(|parent_id| format_as_block(dom.element_name(parent_id).unwrap_or("")))
            .unwrap_or(false);
        let previous_is_br = previous.map(|previous_id| dom.is_tag(previous_id, "br")).unwrap_or(false);
        if (sibling_index == 0 && parent.is_some() && parent_format_as_block && !is_blank)
            || (sibling_index > 0 && previous_is_br)
        {
            if accum.is_empty() && parent.is_some_and(|parent| dom.is_pseudo_text(parent)) {
                accum.push('\n');
                indent_padding(accum, depth);
            } else {
                indent(accum, depth);
            }
        }
    }
    escape_into(accum, text, false, normalise_white, trim_leading, trim_trailing);
}

fn attributes_html(dom: &Dom, id: NodeId, accum: &mut HtmlBuffer) {
    for (key, value) in dom.attributes(id) {
        accum.push(' ');
        accum.push_str(key);
        let collapse = (value.is_empty() || value.eq_ignore_ascii_case(key))
            && is_boolean_attribute(key);
        if !collapse {
            accum.push_str("=\"");
            escape_into(accum, value, true, false, false, false);
            accum.push('"');
        }
    }
}

/// jsoup `Element.shouldIndent` (`outline` is off in this product).
fn should_indent(dom: &Dom, id: NodeId) -> bool {
    let Some(name) = dom.element_name(id) else { return false };
    let parent = dom.parent(id);
    // Jsoup 1.16.2 Element.isFormatAsBlock uses tag.isBlock for the head;
    // tag.formatAsBlock remains the independent closing-tag condition.
    let format_as_block_here = is_block(name)
        || parent
            .map(|parent_id| format_as_block(dom.element_name(parent_id).unwrap_or("")))
            .unwrap_or(false);
    if !format_as_block_here {
        return false;
    }
    let inlineable = !is_block(name)
        && parent
            .map(|parent_id| {
                dom.element_name(parent_id).map(is_block).unwrap_or(false)
            })
            .unwrap_or(true)
        && !is_effectively_first(dom, id)
        && name != "br";
    !inlineable && !dom.preserve_whitespace(parent)
}

fn comment_indents(dom: &Dom, id: NodeId) -> bool {
    let effectively_first = is_effectively_first(dom, id);
    let parent_block = dom
        .parent(id)
        .map(|parent_id| format_as_block(dom.element_name(parent_id).unwrap_or("")))
        .unwrap_or(false);
    effectively_first && parent_block
}

/// jsoup `Node.isEffectivelyFirst`.
fn is_effectively_first(dom: &Dom, id: NodeId) -> bool {
    match node_sibling_index(dom, id) {
        0 => true,
        1 => dom
            .previous_sibling(id)
            .map(|previous| matches!(dom.kind(previous), NodeKind::Text { .. }) && dom.text_is_blank(previous))
            .unwrap_or(false),
        _ => false,
    }
}

fn node_sibling_index(dom: &Dom, id: NodeId) -> usize {
    let Some(parent) = dom.parent(id) else { return 0 };
    dom.children(parent).iter().position(|child| *child == id).unwrap_or(0)
}

fn indent(accum: &mut HtmlBuffer, depth: usize) {
    if !accum.is_empty() {
        accum.push('\n');
    }
    indent_padding(accum, depth);
}

fn indent_padding(accum: &mut HtmlBuffer, depth: usize) {
    for _ in 0..depth.min(30) {
        if accum.overflow {
            break;
        }
        accum.push(' ');
    }
}

/// jsoup `Entities.escape` in the default `base` escape mode over UTF-8.
pub fn escape(
    accum: &mut String,
    value: &str,
    in_attribute: bool,
    normalise_white: bool,
    strip_leading: bool,
    trim_trailing: bool,
) {
    let mut buffer = HtmlBuffer::new(usize::MAX);
    buffer.text = std::mem::take(accum);
    escape_into(&mut buffer, value, in_attribute, normalise_white, strip_leading, trim_trailing);
    *accum = buffer.text;
}

fn escape_into(
    accum: &mut HtmlBuffer,
    value: &str,
    in_attribute: bool,
    normalise_white: bool,
    strip_leading: bool,
    trim_trailing: bool,
) {
    let mut last_was_white = false;
    let mut reached_non_white = false;
    let mut skipped = false;
    for c in value.chars() {
        if accum.overflow {
            return;
        }
        if normalise_white {
            if is_whitespace(c) {
                if (strip_leading && !reached_non_white) || last_was_white {
                    continue;
                }
                if trim_trailing {
                    skipped = true;
                    continue;
                }
                accum.push(' ');
                last_was_white = true;
                continue;
            }
            last_was_white = false;
            reached_non_white = true;
            if skipped {
                accum.push(' ');
                skipped = false;
            }
        }
        match c {
            '&' => accum.push_str("&amp;"),
            '\u{a0}' => accum.push_str("&nbsp;"),
            '<' if !in_attribute => accum.push_str("&lt;"),
            '>' if !in_attribute => accum.push_str("&gt;"),
            '"' if in_attribute => accum.push_str("&quot;"),
            _ => {
                if (c as u32) < 0x20 && !matches!(c, '\t' | '\n' | '\r') {
                    accum.push_str(&format!("&#{};", c as u32));
                } else {
                    accum.push(c);
                }
            }
        }
    }
}

/// jsoup `Attribute.booleanAttributes`.
const BOOLEAN_ATTRIBUTES: &[&str] = &[
    "allowfullscreen", "async", "autofocus", "checked", "compact", "declare", "default",
    "defaultchecked", "defaultmuted", "defaultselected", "defer", "disabled", "enabled",
    "formnovalidate", "hidden", "indeterminate", "inert", "ismap", "itemscope", "loop", "multiple",
    "muted", "nohref", "noresize", "noshade", "novalidate", "nowrap", "open", "pauseonexit",
    "readonly", "required", "reversed", "scoped", "seamless", "selected", "sortable", "truespeed",
    "typemustmatch", "visible",
];

fn is_boolean_attribute(key: &str) -> bool {
    let lower = key.to_ascii_lowercase();
    BOOLEAN_ATTRIBUTES.binary_search(&lower.as_str()).is_ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::dom::Dom;

    fn html_of(source: &str, selector: &str) -> String {
        let mut dom = Dom::parse(source);
        let ids = crate::selector::select(&mut dom, 0, selector).expect("selector parses");
        elements_outer_html(&dom, &ids, false)
    }

    // Generated from the executed fixed-JAR raw node/collection observations.
    include!("../tests/data/rule_field_serialization.rs");

    #[test]
    fn rule_field_raw_serialization_matches_frozen_jsoup() {
        for (name, source, selector, expected) in SERIALIZATION_ROWS {
            assert_eq!(html_of(source, selector), *expected, "{name}");
        }
    }

    /// Traced from jsoup 1.16.2: `Element.outerHtmlHead`/`Tail` plus
    /// `TextNode.outerHtmlHead` with the default output settings, where the
    /// first text of a format-as-block parent is indented and a text after a
    /// `br` is indented again.
    #[test]
    fn pretty_print_matches_jsoup_for_block_content() {
        let source = "<div class=\"chapter_content\">第一段<br>第二段<span>嵌套广告</span><br>第三段</div>";
        assert_eq!(
            html_of(source, ".chapter_content"),
            "<div class=\"chapter_content\">
 第一段
 <br>
 第二段<span>嵌套广告</span>
 <br>
 第三段
</div>"
        );
    }

    #[test]
    fn pretty_print_matches_jsoup_for_inline_first_child() {
        let source = "<div id=\"pages\"><a class=\"gr\" href=\"/toc/2\">下一页</a></div>";
        assert_eq!(
            html_of(source, "#pages"),
            "<div id=\"pages\">
 <a class=\"gr\" href=\"/toc/2\">下一页</a>
</div>"
        );
    }

    #[test]
    fn html_extraction_drops_script_and_style() {
        let source = "<div class=\"con\"><script>var a=1;</script><p>正文</p><style>.a{}</style></div>";
        let mut dom = Dom::parse(source);
        let ids = crate::selector::select(&mut dom, 0, ".con").expect("selector parses");
        assert_eq!(
            elements_outer_html(&dom, &ids, true),
            "<div class=\"con\">
 <p>正文</p>
</div>"
        );
    }
}
