# HTML rule oracle corpus

`fixtures.json` (`HTML-ADAPTER-02`) is the current destination corpus, with rows for
ordered and bracket indices, `&&`/`||`/`%%` merges, the legacy
`class.`/`tag.`/`text.` sub-syntax, every
extraction operation, the Jsoup CSS extensions, and (ticket #11) the rule-field
forms `@js:`, `<js>` and `{{...}}`. Ticket #65 adds six no-match `##` cases:
ordinary and URL-mode scalar extraction, plus URL-mode list extraction, for
both HTML and JSON. The XPath cases cover both rule prefixes, child/descendant
selection, elements, attributes, positions, text/HTML extraction, count, and
scalar/list merge and replacement. They include scalar URL and scripted reads,
with the same joined XPath result and entity-decode order as the pipeline. Their
expectations follow the historical
`14dd2494` Legado wrapper and the published JsoupXpath 2.5.3 over jsoup 1.16.2;
they are source-derived with Windows JVM spot checks. XPath device comparison
is `not-run` (see [ADR 0008](../../docs/adr/0008-write-the-html-adapter-in-rust.md#xpath-engine-22)).

The #45 `:matchText` rows cover scalar and list extraction, pseudo text and blank
node serialization, attribute inheritance, selector evaluation order, and rule
composition. Expectations follow historical Legado `14dd2494` and jsoup
1.16.2 and were checked on the Windows JVM. Each gate row is a separate analysis;
the crate and Dart adapter tests cover mutation and node identity across jobs
within one batch. The Windows destination gate passes; the frozen-device row
is `not-run`. The 45-case snapshot and selected corpora keep their original scope.

A case may carry `"path": "rule"`: its frozen entry point is
`AnalyzeRule.getString` over a rule that carries a script, so the destination
side runs the product's rule-field path (`lib/source/rule_field.dart` in front of
the Rust adapter) instead of the bare adapter, which deliberately refuses those.
Ticket #51 recorded the four original `rule` cases (#11) on device. The XPath
`rule` case is destination-only like the other #22 rows. `baseUrl` is the value the device entry
passes to `setContent(html, baseUrl)` - the `{{baseUrl}}` row and the always-null
`{{title}}` row are only meaningful with it. The six #65 rows select the frozen
`getString` or `getStringList` overload with their optional `method` field;
`getStringUrl`/`getStringListUrl` pass `isUrl=true`. `path: json` runs the
product's JSON rule reader. The list rows compare typed JSON arrays, not their
string rendering.

## Destination side

```
dart run tool/html_adapter_gate.dart <fjs library> - <observations.json> [tool/html_oracle/fixtures.json | tool/html_oracle/list-fixtures.json]
```

The fourth positional argument selects the corpus. Without it, `-` runs the
current `fixtures.json`; supplying the legacy golden selects the 45-case
snapshot archived beside it. The current corpus is destination-only and cannot
be paired with a golden. A corpus is refused before any rule runs when it
has no cases. The legacy corpus is recognized by its pinned raw bytes
(`e4853a8d5653db658608d5cbc4db6907015e894731fa90ac911f7283cbb20342`), so a
byte-identical copy is still the legacy corpus while a downgraded copy is
unknown and refused. CI runs this gate on Windows, Linux and macOS; Android and
iOS cross-build the native library. Each case runs through the Rust HTML
adapter, the product rule field, or the JSON reader as its `path` declares, and
fails on a typed value difference. The original 39 expectations were read from
the pinned frozen sources; #65's six were filled only after the installed APK
returned them. All 45 rows then matched the frozen report on Windows. The three
JSON cases confirm only the named `@Json:$.missing##$##Fallback` no-match shape,
not the JSONPath grammar.

## Frozen side (executed)

`tool/html_oracle/evidence/android-17-os4.0.0.31/` holds the executed frozen row:
`golden.json` (45 observations), its byte-identical `fixtures.json` snapshot,
the `gate-report.json` comparison, the
`manifest.json` with the corpus, APK, harness-source and report hashes, and the
`run.log`. Ticket #65 refreshed it in place as a superset of #51: its 39 shared
ids keep their values and six no-match rows are added. The entry is
`tool/nested_oracle/HtmlOracle.java` (`io.liber.oracle.nested.HtmlOracle`), which
loads `io.legado.app.model.analyzeRule.AnalyzeRule` from the installed,
hash-pinned `io.legado.app.debug` (installed bytes `cc99040c…`), calls
`setContent(document, baseUrl)` and the method selected per case. The collector
emits `{"baselineCommit", "entryPoint", "fingerprint", "corpus",
"observations": [{"id", "value"|"error"}]}`. Its nested `corpus` block records
the asset name, measured byte length and raw SHA-256, plus any declared
fixture/version/schema fields. The committed 45-case golden retains its original
envelope and raw bytes; the gate admits it through the byte-pinned legacy corpus.
An empty corpus fails the capture instead of reporting zero observations. The
original #51 run remains in Git history. Re-run the comparison on Windows:

```
dart run tool/html_adapter_gate.dart <fjs library> tool/html_oracle/evidence/android-17-os4.0.0.31/golden.json <out.json>
```

The comparison passes for all 45 rows. With an unmatched HTML selector,
`getString` returns `""` but `getString(..., isUrl=true)` applies the `##`
replacement to its empty URL value; `getStringList(..., isUrl=true)` returns
`[]`. JSON's missing-path rule returns `Fallback` in either scalar mode and `[]`
in list mode. The product preserves this distinction without a bridge API
change. The frozen `SourceRule.makeUpRule` splits
a rule on the literal `##` with Kotlin's `split("##")` (`AnalyzeRule.kt:686`),
whose default `limit` of zero keeps the trailing empty field, so `a##b##` is a
four-field frozen `replaceFirst` and `AnalyzeRule.replaceRegex`
(`AnalyzeRule.kt:426-437`) answers with the replaced match only. The adapter
split the same rule the Java way in both `packages/fjs/liber_html/src/rule.rs`
and `lib/source/rule_field.dart`; ticket #51 removed both trailing-empty trims
and corrected the corpus expectation for `replacement-trailing-field`, which had
been read from the Java-style split. The named device-confirmed rows are
recorded in `docs/compatibility/book-source-capability-matrix.md`.

## HTML-LIST-01 preparation (not executed on a handset)

`list-fixtures.json` is the independent nonempty-list family added for #138. It
is `HTML-LIST-01`, corpus version 1, schema 1, at the same pinned baseline and
entry point. The 45-case golden, its archived corpus bytes, gate report and
manifest retain their original identity.

The family has 11 cases over three documents:

| id | entry | source-derived expectation |
|---|---|---|
| `html-list-ordered-hrefs` | HTML `getStringList`, `#list li@a@href` | `["/1", "/2", "/3"]` |
| `html-scalar-twin-ordered-hrefs` | HTML `getString`, same rule | `"/1\n/2\n/3"` (the same matches joined) |
| `html-list-declared-order` | HTML `getStringList`, `#list li[2,0,1]@a@href` | `["/3", "/1", "/2"]` |
| `html-list-per-item-replacement` | HTML `getStringList`, `##^/##/page/` | `["/page/1", "/page/2", "/page/3"]` |
| `html-scalar-joined-replacement-twin` | HTML `getString`, same rule | `"/page/1\n/2\n/3"` (`##` runs on the join) |
| `html-list-empty` | HTML `getStringList`, no match | `[]` |
| `html-list-url-empty` | HTML `getStringListUrl`, no match with `##` | `[]` |
| `html-list-entity-no-unescape` | HTML `getStringList`, `#code@text` | `["A&amp;B"]` |
| `html-scalar-entity-twin` | HTML `getString`, same rule | `"A&B"` (the scalar read unescapes last) |
| `json-list-string-names` | JSON `getStringList`, `@Json:$.names[*]` | `["甲", "乙"]` |
| `json-scalar-string-twin` | JSON `getString`, same rule | `"甲\n乙"` |

The expectations are **source-derived, not a device golden**. They were read
from the frozen list entry points (`AnalyzeRule.getStringList`, its URL branch,
`AnalyzeByJSoup.getStringList`, `AnalyzeByJSonPath.getStringList` and
`AnalyzeRule.getString` at the pinned commit) together with the existing product
path: `HtmlRuleBatch.documentTextList` for the per-match HTML list (its `##` runs
per item and it does not entity-unescape), `HtmlRuleBatch.documentText` for the
scalar join, and `JsonSourceRules.list` rendered by `JsonSourceRules.contentText`
for the string-valued JSON sibling. No new evaluator, bridge API or container
form is introduced.

The nonempty `getStringListUrl` form is a named product refusal (`#90`): the
product's URL mode does not carry the analysis' redirect/base URL. Only the
supported empty URL-list result is in the corpus; the gate refuses a nonempty
URL-list row instead of rendering it as a default list.

### Selected corpus in the harness

`tool/nested_oracle/build.ps1` accepts an optional local `-HtmlCorpusPath`. It
changes only the packaged `assets/html-fixtures.json`; every other asset and
harness source is unchanged, so the default build still carries the archived
45-case fixture bytes. The collector reads the packaged asset bytes
and writes the measured binding in its report:

```json
"corpus": {
  "asset": "html-fixtures.json",
  "bytes": 3604,
  "sha256": "<SHA-256 of the bytes that were parsed>",
  "fixtureId": "HTML-LIST-01",
  "corpusVersion": 1,
  "schemaVersion": 1
}
```

The hash is computed from the actual asset bytes, never copied from a hash
claimed inside the corpus. `baselineCommit`, `entryPoint` and the device
`fingerprint` stay in the report. A real handset capture of this family is
**not-run** here; building and inspecting the signed APK is preparation, not a
golden.

### Admission contract

For `HTML-LIST-01` the gate requires the collector's actual nested record: the
`corpus` block with `asset: "html-fixtures.json"`, integer `bytes` equal to the
selected corpus bytes, `sha256` equal to the measured raw hash, string
`fixtureId`, typed integer `corpusVersion`/`schemaVersion`, and a nonempty-string
top-level `fingerprint`. Missing fields or mismatched and fractional values in
this binding are refused. Additional top-level fields do not replace the required
nested metadata. Each case must refer to a string-valued document; an empty
string is valid. The legacy corpus is identified by the raw corpus hash above;
its committed golden uses its original top-level baseline/entry-point fields.

Every frozen row must have exactly one outcome, `value` or `error`. A value is
validated against its declared method: scalar methods accept a string or an
explicit null, list methods accept a string list or an explicit null, and
`error` must be a nonempty string. Rows must name exactly the declared unique
ids in any order. Comparison carries the outcome kind as well as the payload, so
a value and an error with the same text cannot compare equal; null is a value,
not an absence, and missing fields are never backfilled.

### Measured boundary and remaining proof

This preparation measures the extraction/list boundary: ordered HTML matches,
the scalar join, per-item versus joined `##`, the empty default/URL list, the
HTML list's no-unescape behavior and the string-valued JSON list. It does not
run the reader or pipeline: actual TOC/next-page page walking, search →
information → TOC → shelf → reader, final title/content/selection/paragraph
processing, imageStyle layout, the real installed-APK golden, handset and
reader acceptance, and any platform claim remain outstanding for the controller
and #138/#133. The `HTML-LIST-01` destination-only run leaves
`frozenGolden: "not-run"`; it is not a compatibility result. The unchanged
45-case legacy comparison remains the executed frozen row it always was.

## Selected reference preparation (`a7d37f1`; native rows not run here)

`fixtures-selected.json` and `list-fixtures-selected.json` preserve the respective
45 and 11 original cases, documents and base URL. Their distinct selected ids and
raw byte hashes bind the selected reference APK and source; their `expected`
fields remain **historical annotations**, not measured selected values. The
selected product-only gate runs every case and returns `status: not-run` and
exit code 2. It retains historical expectation mismatches as diagnostics. The
old corpus and list modes retain their original status and defaults.

The single `SelectedHtmlOracle` is compiled with the existing scratch context,
startup guard, host initialization and guarded Application **by path**; none of
those shared sources is changed. It uses the selected DEX's explicit four-argument
constructor and named three-argument methods. It measures the installed target and
harness, packaged corpus and provenance, routes startup/storage through the owned
scratch, invokes each row synchronously, proves the selected DEFAULT Job quiescent
per row, closes the scratch database, removes only registered preferences and the
owned scratch, and emits a single instrumentation payload. Failed lifetimes retain
their owned residue; neither a prefix nor a failed lifetime is a golden.

Build each mode to a **fresh short external directory** with the approved SDK, JDK,
reference checkout and existing debug key:

```powershell
pwsh -NoProfile -File tool/html_oracle/build.ps1 -OutputDirectory <fresh-dir> `
  -JavaHome <approved-jdk-17> -FrozenSource <selected-source> `
  -CorpusPath tool/html_oracle/fixtures-selected.json
# Repeat with list-fixtures-selected.json and a different fresh directory.
python tool/html_oracle/capture.py --preflight-only --apk <fresh-dir>/html-oracle.apk `
  --corpus tool/html_oracle/fixtures-selected.json --frozen-source <selected-source> `
  --java-home <approved-jdk-17> --output <fresh-preflight-dir>
```

Preflight is off-device: it checks the clean pinned reference and source hashes,
exact corpus bytes, packaged provenance and primary DEX, the actual entry
class definition, actual binary manifest and the single approved signer. It
records the inspection command/log receipts under its output directory. An APK
is prepared instrumentation, not a native result. The accepted FJS DLL is used
only by the product gate, not packaged in the instrumentation APK.

The controller alone may run `capture.py` without `--preflight-only`, against the
approved serial and a fresh output directory, following the existing device and
post-state authorization. The collector checks the approved OS4.0.6.0 fingerprint,
API and current WebView provider, exact installed reference APK, fresh harness inventory,
pre/post/final original-file hash inventories, the installed harness bytes, one
instrumentation result, terminal/closure/cleanup, stopped process, removed scratch
and removed harness. It retains raw receipts and failed evidence and never retries
an install. Failure or timeout alongside a success line is still failure. The
capture writes `observation.json` only as the raw payload, not a fabricated golden.
Each private file inventory retains walk/hash diagnostics and ends with the exact
`__LIBER_HTML_PRIVATE_INVENTORY_COMPLETE__` line only after the entire walk and all
file hashes succeed. Missing, truncated or misplaced completion is not preservation
evidence; a successful empty walk contains that completion line by itself.
Prior OS4.0.5.0 evidence retains its original identity and is not rebound.

To compare a controller-produced **successful** bundle, pass that bundle's
`observation.json` as the golden and the matching selected corpus as argument four.
The existing gate invokes the collector's `--verify-bundle` path off-device to
revalidate the actual signed installed APK and its assets/provenance and the full
ordered raw bundle, then strictly compares each typed outcome. Live capture and
`--preflight-only` require every signed producer hash to match the current worktree.
Off-device `--verify-bundle` allows a historical producer source set: every
normalized and raw hash must match a single reachable Git revision and its exact
LF or CRLF bytes. It still validates the original signed bundle and does not
modify it. The verification and comparison receipts record `captureCommit` (the
matched source revision, which need not be unique) and `comparatorSha256` for
the comparator in use. The gate uses the pinned Windows source/JDK/SDK paths and
installed Python; legacy invocations do not require them.
