# The HTML rule adapter is written in Rust

**Status:** accepted (2026-09-15)

**One adapter, in Rust.** The frozen selector semantics are jsoup's plus Legado's rule layer
(ADR 0005), so the product needs one explicit adapter rather than the standard-library
approximations. That adapter is a Rust crate: `packages/fjs/liber_html` holds an arena DOM
over `html5ever`, a port of jsoup 1.16.2's selector engine (`QueryParser`, `Evaluator`,
`StructuralEvaluator`, `CombiningEvaluator`, `Collector`), jsoup's text and serialization
semantics, and a port of Legado's rule layer (`AnalyzeByJSoup.kt`: `@CSS:`/legacy modes, `@`
chains, `&&`/`||`/`%%` merges, the `ElementsSingle` index syntax, `getResultLast`'s
extraction switch, and `AnalyzeRule.kt`'s `##` replacement).

**One native build.** The crate is a path dependency of `packages/fjs/libfjs`, so it rides the
build `fjs` already proves: one `cargokit` integration, one library per platform, one
`flutter_rust_bridge` 2.12.0 pair. Adding a second Rust plugin would have duplicated the
build, the platform glue and the codegen for no separation the module boundary does not
already give. `liber_html` stays independently testable (`cargo test` in the crate) because
its tests do not link the JavaScript runtime.

**Whole documents cross the boundary.** One call takes a fetched page and an ordered batch
of rules and returns their results together. Batching avoids marshalling the document for
every selector. Jobs name their context: the document or the matches of an earlier element
selection in that call. A pipeline stage may use more than one call.

**The call is synchronous.** The Dart layer this replaces parsed and selected on the UI
isolate, so nothing regressed by keeping the work there; a synchronous boundary also keeps
the pipeline free of a second asynchronous hop and lets widget tests drive it. Moving the
call to a worker thread stays open if profiling shows a page large enough to matter.

## Considered options

- **A Dart adapter over another HTML package.** Rejected by ADR 0005's probe: `:nth-child`
  off by one, `:eq`/`:contains` unsupported, attribute comparison and result order
  differences, and unusable tolerant-HTML XPath — exactly the divergences real sources
  depend on.
- **Trusting the parser to match jsoup.** Rejected: jsoup's selectors are not standard CSS
  (`:lt`/`:gt`/`:eq` index siblings, `:nth-last-child` counts without the CSS `+ 1`,
  `:contains` lower-cases both sides, attributes compare case-insensitively, `:has`
  evaluates with the subject as root), and its pretty printer is part of the `html`/`all`
  output. The port follows the Java source operation by operation.
- **A second Rust plugin package with its own `cargokit` build.** Rejected: it doubles the
  native build and the loader path for one more library, and the existing library already
  loads wherever the JavaScript runtime does.
- **A hand-written C ABI instead of `flutter_rust_bridge`.** Rejected: it is a second
  mechanism next to the one the product already ships, with its own marshalling, lifetime and
  codegen problems.
- **Approximating the rule families that belong to other tickets.** Rejected: rule
  The bare adapter refuses rule JavaScript and templates (#3), JSON rules and `$1` captures;
  those forms do not fall through to approximate HTML extraction.

## XPath engine (#22)

Port the corpus-covered JsoupXpath 2.5.3 subset directly over the arena DOM, behind the
same `html_analyze` jobs. A standard XPath engine would treat `/` as a W3C document root,
change predicate indexing and deduplicate element unions. Running the Java engine would
add a second runtime and DOM. The port uses the selected arena element as the nested
root, retains its identity and preserves JsoupXpath's distinct child/descendant behavior,
ordered results, text/attribute conversion, and the Legado wrapper's separate scalar and
list merges and replacements. The existing HTML serialization and replacement engines
are reused.

Scope: child and descendant paths, `.` and `*`, attribute steps and predicates, integer
and `last()` element predicates, integer `text()` predicates, `contains`/`starts-with`
on attributes, element `|`, `count()` on element expressions, `text()`, `allText()`,
`html()` and `outerHtml()`. Recursive name tests use the jsoup CSS interpretation,
including dotted names; child steps use literal tag names. `//text()` visits descendant
text nodes, but `//allText()`, `//html()` and `//outerHtml()` use the current selection
as in 2.5.3. Successive integer `text()` predicates retain the text nodes' original
positions and totals. A direct attribute read trims a single result with Java `trim()`;
attribute lists and equality retain their original strings. String function arguments
and text output follow the reference's Java trim and whitespace rules. The HTML list context
carries real elements only; non-element XPath results can be extracted as strings but
cannot be used as a list of HTML element contexts. Unported axes, functions and
expressions refuse by name. The port uses the shared HTML parser; the frozen XPath-only
XML and standalone table-fragment parsing branches are outside this coverage.
`AnalyzeByXPath` has no `getObject`; the frozen `AnalyzeRule` element paths call
`getElements` instead. A bare blank XPath body is a parse error. A replacement-only
string read with a nonempty pattern uses the original response or serialized nested
element. The list form splits the result on newlines and keeps the original content
when the pattern is empty. An empty regex on a nonempty expression is a no-op.
Element-list segments apply `@put:` to the analysis content before selection,
without scalar substitution. Each XPath rule context shares a
one-million-unit evaluation budget (including attribute and text scans) and an 8 MiB
accumulated extraction budget across branches. HTML serialization checks the
remaining budget as it writes.
Exhaustion returns a runtime failure without partial values. The budgets apply to XPath
selection and raw values; the shared HTML parse and existing replacement engine are unchanged.

The #22 corpus uses its historical reference, `14dd2494` / jsoup 1.16.2, and does not
extend the selected v1 reference claim. Expectations come from `AnalyzeByXPath.kt`,
`AnalyzeRule.kt`, and inspection and Windows JVM probes of the released JsoupXpath
2.5.3 dependency. The frozen APK comparison for XPath remains `not-run`.

## `:matchText` (#45)

Port jsoup 1.16.2's in-place tree rewrite. A pseudo text element replaces a direct text
node in the same sibling slot, keeps the parent's tag and attributes, and holds the
original text node as its sole child. Blank text nodes are included; comments and
script/style data nodes are not. Pseudo elements share their parent's immutable tag
and attributes and participate in selection and extraction with stable identity.
Serialization skips their tags and keeps the added text depth. A virtual match would have to reproduce the same tree relationships and
mutations in each consumer. Per-extraction copies would hide rewrites from later reads.

A selector containing `:matchText` uses jsoup's stable cost order, per-selection
structural memoization, and live child traversal with early stopping. Other selectors
retain their existing behavior, including the legacy relative-selector parser.
Ordinary `textNodes` and the ordinary `html` script/style filtering output remain
unchanged.

Inside one ordered `HtmlRuleBatch`, root CSS and root XPath represent separate cached
analyses of the input string. They share one parse until a rewrite; the untouched
tree is materialized from the input only if used. Earlier and later element selections
retain their tree of origin: CSS on an XPath-produced element mutates that same XPath
tree. XPath positions on a rewritten tree follow its live document order, not
arena IDs. A Document selected by a rule stays an element context for subsequent
jobs. No tree is shared across bridge calls. Dart pipeline reads that use separate batches
(e.g. search category and URL, body and next page, dynamic fields and JS node operations)
do not share rewrites. The TOC batch still declares item reads before its next-page read,
unlike the historical reference; #45 covers the ordered adapter, not pipeline ordering.

The corpus uses source-derived expectations from historical `14dd2494` and jsoup
1.16.2, checked on the Windows JVM. The Windows destination gate passes; frozen APK
comparison is `not-run`. This does not extend the selected reference claim.

## Consequences

`lib/source/html_source_pipeline.dart` declares batches of rules using
`HtmlRuleBatch` (`lib/source/html_rule_adapter.dart`), and the old rule layer with its
`text`/`textNodes`/`href`/`src` whitelist is gone, so `ownText`, `html`, `all` and every
attribute name are reachable. `tool/html_oracle/fixtures.json` holds the current extraction
and selector corpus, including XPath, run by `tool/html_adapter_gate.dart` in CI. The
historical golden and its byte-pinned corpus are archived together; the capability matrix
states which rows have frozen device comparisons.

Provenance: ticket #12, with jsoup 1.16.2 and the frozen commit
`14dd24945b2914ce2708b8abaa4ee67ceef892af` read as the reference.
