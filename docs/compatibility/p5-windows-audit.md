# P5 Book Source compatibility audit

[#74](https://github.com/qsgy-edge/liber/issues/74) remains open. The Windows
comparisons below refresh the checked-in fixtures, not the external device
bundles or the other platforms. The P5 aggregate is withheld.

- Historical reference: `14dd24945b2914ce2708b8abaa4ee67ceef892af`.
- Selected reference: Legado `3.26101819`, `a7d37f1707a70a459ad708f4fe79341d1e42d716`.
- Windows destination for the historical and host-JVM reruns: `master` based
  on `d0e9b6a3f2e83dfec191f4fed5b261c29a41ee61` with the JSON list changes.
  `flutter build windows --debug --no-pub` exited 0.
  `build/windows/x64/runner/Debug/fjs.dll` SHA-256:
  `4a22f0c4d4e0e3d5b683f593e25ea2ead3dec04c06bd88b5a92500dc66931a80`.

## Checked-in historical fixtures on Windows

Use a matching debug DLL and a fresh output directory outside the repository.
In the commands below, `<A>` is `android-17-os4.0.0.31`, `<B>` is
`android-17-os4.0.0.25`, and `<C>` is `android-17-os4.0.4.0`.
All historical inputs retain their original identities and `notCompared` rows.

| Corpus | Command | Rerun verdict |
|---|---|---|
| SLICE-01 | `dart run tool/first_slice_replay.dart <dll> --out <slice.json>`; `dart run tool/first_slice_compare.dart tool/first_slice/evidence/<A>/golden.json <slice.json> <out>` | exit 0 / 0; 8 pass / 0 fail / 9 notCompared |
| FIELDS-01 | `dart run tool/result_field_replay.dart <dll> --out <fields.json>`; `dart run tool/result_field_compare.dart tool/result_field_oracle/evidence/<A>/golden.json <fields.json> <out>` | exit 0 / 0; 8 / 0 / 6 |
| REQUEST-01 v2 | `dart run tool/nested_oracle_compare.dart --requests <dll> tool/nested_oracle/evidence/<A>/request-oracle.json <out>` | exit 0; 20 / 0 / 3 |
| HTML extraction | `dart run tool/html_adapter_gate.dart <dll> tool/html_oracle/evidence/<A>/golden.json <out> tool/html_oracle/evidence/<A>/fixtures.json` | exit 0; 45 compared, zero mismatches |
| Nested/shared JS | `dart run tool/nested_oracle_compare.dart <dll> tool/nested_oracle/evidence/<B>/golden.json <out>` | exit 0; 15 observations / 8 requests, zero mismatches |
| Execution-model STATE | `dart run tool/state_oracle_compare.dart <dll> tool/nested_oracle/evidence/<B>/state-expanded-golden.json <out>` | exit 0; 4 requests, zero differences, 1 notCompared (`firstCompletesWhileSecondHeld`) |
| JSLIB-01 v2 | `dart run tool/nested_oracle_compare.dart --jslib <dll> tool/nested_oracle/evidence/<C>/jslib-oracle.json <out>` | exit 0; 18 observations / 7 requests, zero mismatches |
| REPLACE-JS-01 | `dart run tool/replace_js_oracle/compare.dart <dll> tool/replace_js_oracle/evidence/<A>/golden.json <out>` | exit **1**; **10 / 1 / 2**. The historical `js-match-and-capture` content mismatch is the known result after #138's replacement change; not a pass against this golden. |

With `LIBER_FJS_LIBRARY` set to the DLL above, this command exited 0 (17 tests):

```text
flutter test --no-pub -r expanded test/content_re_segment_differential_test.dart test/to_num_chapter_differential_test.dart test/jsonpath_differential_test.dart
```

It covers historical reSegment
6 cases, chapter numerals 26, and JSONPath 2.9.0 74 compared / 11 named
`notCompared`, plus the selected comparisons below. The host-surface gate
(`dart run tool/host_surface_gate.dart <dll>`) passed 110/110 and
`python tool/ci_runtime.py windows x86_64-pc-windows-msvc` passed 17/17 (manifest
SHA-256 `9c9976e0fa8f0527c86b4f171520b3642c5bfabaad41f3a1d386179ba6529cb6`,
ignored `.ci-results/`). The latter's default HTML gate is product-only.

## Selected host-JVM fixtures

These reference source executions are reproducible from the checked-in inputs
and selected pins. They do not constitute Android device rows. Both selected
generators run each case twice and produced byte-identical output on an
independent invocation. The destination tests consume both reference revisions.

| Surface | Selected Windows result | Evidence |
|---|---|---|
| JSONPath | json-path 3.0.0: `getString` 74 compared / 11 existing `notCompared`; `getStringList` 18 and `getList` 18, zero differences | [JSONPath oracle](../../tool/jsonpath_oracle/README.md), `tool/jsonpath_oracle/evidence/jvm-host-selected/{golden,manifest}.json`. The 85 scalar outcomes are unchanged. Selected text lists render containers in Java/json-smart form before replacement; an explicit null path leaves `||` fallback in play. Raw lists keep JSON values and omit nulls in `%%`, while text lists keep `"null"`. |
| `java.toNumChapter` | 26 compared / 0 `notCompared`; the selected bytes produce the same golden as the historical run | [Chapter number oracle](../../tool/tonum_chapter_oracle/README.md), `tool/tonum_chapter_oracle/evidence/jvm-host-selected/{golden,manifest}.json`. The selected `AppPattern` and `StringUtils` were compiled; the oracle checks the `JsExtensions` transcription. |

## Selected device reference and destination receipts

The non-Apple [Spec A acceptance](https://github.com/qsgy-edge/liber/issues/133#issuecomment-7215371536)
is bound to `1d0ac8757bb2937bbcb05786f4320a5b1fbfa736` and its original binaries on
Windows, Linux ARM64 and Android ARM64. The Git tree contains the ordinary-source
corpora and tools. The original Spec A selected device bundles are external;
no usable copies were found in the accessible local evidence directory.
Replaying an older committed golden does not refresh a selected device row.

| v1 row | Selected evidence and current boundary |
|---|---|
| `loginUrl`, `loginCheckJs`, `loginUi` | [A2 AUTH](https://github.com/qsgy-edge/liber/issues/137#issuecomment-6573568280) compares static login, stage hooks, stored headers and seed/restart. The interactive static form is product-tested; AUTH does not compare it. Dynamic login UI is external. |
| `enabledCookieJar` | AUTH covers sources with the jar enabled and disabled, cookie use and restart. Cookie ownership and named storage differences remain in the contract. |
| TOC fields `updateTime`, `isVolume`, `isVip`, `isPay`; `bookUrlPattern` | [A3 FIELDS](https://github.com/qsgy-edge/liber/issues/138#issuecomment-7215369643), including the [four marker/URL cases](https://github.com/qsgy-edge/liber/issues/138#issuecomment-6636002394). The full A3 receipt records seven corpora, 29 cases / 90 requests / 28 strict rows per destination. |
| Source, book and chapter variables; snapshots | [A1 STATE](https://github.com/qsgy-edge/liber/issues/146#issuecomment-6556444760): 26 observations / 17 requests including restart, source isolation and TOC variable restoration. Snapshot coverage is limited to the recorded lifecycle and fields. |
| Local `jsLib` | A1 JSLIB v3: 18 observations / 7 requests; independent of the historical v2 comparison. |
| `concurrentRate`; `java.ajax`, `ajaxAll`, header-string `connect`, `source.getHeaderMap` | A2 HTTP-BOUNDARY compares the enumerated forms, including both rate forms and cancellation. Two positives each had 46 observations / 55 requests with 61 strict differences, all named, zero unattributed. This is not raw HTTP parity. |
| #14 multi-URL pagination | A2 covers the HTML TOC/body list cohorts. `JSON-MULTI-URL-01` covers JSON TOC/content against the selected Android 36 reference: Windows 5 pass / 11 named `notCompared` / 0 fail. Android and Linux ARM64 product comparisons are `not-run`. |
| #66 HTML list read | [A3 scalar/list](https://github.com/qsgy-edge/liber/issues/138#issuecomment-6636002394): 45 scalar + 11 list matches at the selected checkpoint. The list bundle includes a narrow JSON string-array case; it is separate from the committed historical HTML 45. |
| #67 `imageStyle` | A3 records four body layouts and 20 target image requests across the three non-Apple destinations. The raw capture and layout comparison bundle are not in the repository; recover the inputs or recapture. Windows `TEXT` slot fitting is a named difference. |
| #17 reader title/body user replace rules | [Selected reader receipt](https://github.com/qsgy-edge/liber/issues/138#issuecomment-6636002394): 13 pass / 0 fail / 2 named `notCompared`, using a fresh successful partition and a separate failed-timeout witness. No local raw bundle. The historical `tool/replace_rule_oracle/evidence/comparison.json` is a report, not a golden; the reference capture for that report is not checked in. |

### JSON-MULTI-URL-01

The selected `a7d37f17` reference is bound by
[`golden.json`](../../tool/json_multi_url_oracle/evidence/android-36-a7d37f17/golden.json)
and its [manifest](../../tool/json_multi_url_oracle/evidence/android-36-a7d37f17/manifest.json)
(two independent Android 36 positives and one non-promotable missing-response control).
Windows replay from `master` at `e5cb6aeb011496a3ff62cdde598a33f2561ae6b3`
with the JSON pagination fixes and the debug DLL pinned above exited 0 for both
commands. Of 16 cases, 5 passed strictly, 10 recorded `page-list-scheduling`, and
1 recorded `sequential-cycle-refusal`; no unmatched differences remained.

```text
dart run tool/json_multi_url_oracle/runner.dart <dll> tool/json_multi_url_oracle/fixtures-selected.json <windows-after-fix.json>
dart run tool/json_multi_url_oracle/compare.dart tool/json_multi_url_oracle/fixtures-selected.json tool/json_multi_url_oracle/evidence/android-36-a7d37f17/golden.json tool/json_multi_url_oracle/evidence/android-36-a7d37f17/manifest.json <windows-after-fix.json> <windows-compare-after-fix.json>
```

**Affected destination reruns (Windows, Linux ARM64, Android ARM64).**
`b934432` changed the shared request admission clock: refresh A2 timing,
long-request and cancellation observations. #22 (`42ed5d0`) and #45 (`d89f7e0`)
changed shared HTML splitting/selection and field reads: refresh affected HTML
four-stage, pagination, scalar/list, and rendered-document extraction rows.
LLRT retirement (`f72276d`) and #33 (`26480d4`, `213215f`) changed the shared
native/JS runtime and login-check wrapper: refresh scripted A1 JSLIB/STATE,
A2 AUTH/header/helper and A3 scripted rows, and the app's JS-to-confirmation-to-reading
path. Reuse unaffected observations only under their original bindings.

## Independent WebView destinations

[Spec B3](https://github.com/qsgy-edge/liber/issues/141#issuecomment-7338002542)
retains acceptance at `063c4c6dcc1047b8786142c070f3e64f928b9a8c`. The Windows
WebView2 and Android standalone receipts remain bound to their original adapter
builds and historical reference. Offline replay of WV-01–14 via
`node tool/webview_oracle/tools/compare_to_golden.js <golden> <destination>` exited
0 on all 28 inputs: each destination had 13 `match` and WV-14 `policy-rejected`.
Inputs are in `tool/webview_oracle/evidence/`: `android/` for Windows reference,
`android-os3.0.304.0/` for Android reference, and `windows-destination/` or
`android-destination/` for observed output. No new native WebView was run.

Linux ARM64 WebKitGTK has independent [B1 differential diagnostics](https://github.com/qsgy-edge/liber/issues/139#issuecomment-7313720372)
and [B3 real-host results](https://github.com/qsgy-edge/liber/issues/141#issuecomment-7324707037)
(22 WebKit, 5 restart and 4 no-WebKit passes; named differences remain). Those
standalone browser/profile receipts are distinct from the changed shared app
paths identified above. macOS and iOS product rows remain `not-run` in the
Apple supplemental milestone.

## Confirmed dispositions and exit criteria

| Row | Disposition |
|---|---|
| #30/#75 TLS per-source exception | `policy-rejected` against frozen unconditional trust (ADR 0011 §5); separate B3 evidence verifies product confirmation. |
| #36/#37 source delete/re-point cleanup and persisted growth | Product-only; outside the differential set. #29 product flows and #35 runtime gates are also not parity rows. |
| #31 named refusals, `androidId`, `getWebViewUA`, bounded logs and toasts | `policy-rejected` where the operation is refused; other outcomes are intentional policy emulation (ADR 0011 §6), covered by product tests and `host_surface_gate`. |
| #32 `startBrowser*`, `getVerificationCode`, `openUrl` | `policy-rejected` against frozen unconfirmed `SourceVerificationHelp`, for visible and non-UI paths alike (ADR 0011 §4). B3, product tests and the host gate cover product-confirmed behavior. |
| #17 `tocUiUseReplace = true` | v1-external. `listTitle` retains the frozen default (conversion without user title rules). Reader title/body replacement remains in scope above. |

#74 remains open. The JSON multi-URL reference and Windows comparison are
available; the Android and Linux ARM64 product rows, recovery or recapture of
the external Spec A/#67 bundles, and affected destination reruns remain for the
corresponding non-Apple P5 claim. Apple product rows remain `not-run`. See the
[delivery gates](delivery-phases.md) and [differential contract](book-source-differential-contract.md).
