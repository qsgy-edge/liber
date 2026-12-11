# P5 Book Source compatibility audit

[#74](https://github.com/qsgy-edge/liber/issues/74) remains open. The records
below cover checked-in historical fixtures, host-JVM selected fixtures, and
refreshed selected-reference (`a7d37f17`) device bundles replayed across
Windows x64, Linux ARM64, and Android ARM64. The P5 aggregate remains withheld
while Reader #17 timeout and refusal remain `notCompared`, the named Windows
`TEXT` layout difference remains, and the Apple milestone remains outstanding.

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

The original non-Apple [Spec A acceptance](https://github.com/qsgy-edge/liber/issues/133#issuecomment-7215371536)
was bound to `1d0ac8757bb2937bbcb05786f4320a5b1fbfa736`; its original external
device bundles were unavailable locally, so the selected `a7d37f17` device
references for JSON multi-URL, A1, A2, and A3 (non-image) were freshly
recaptured on handset `3d7ec5ed` (`Redmi/socrates/socrates:16/BP2A.250605.031.A3/OS3.0.304.0.WMKCNXM:user/release-keys`,
`com.legado.app.debug` SHA-256 `593cc00c7d588e78cc32775d85aeb4d05957c6fd56f4ba942096753e8a5283b5`,
WebView `com.google.android.webview` `159.0.8154.33` / `815403313`, with
`FirebaseStartupIsolation` pre-binding containment and byte-identical protected
private inventories). Replaying an older committed golden does not refresh a
selected device row.

Refreshed three-platform destination binaries (rebuilt after `b934432`, #22,
#45, `f72276d`, #33, and the JSON multi-URL fixes):

- **Windows x64** (`master@5355221` / `115f55e`): `build/windows/x64/runner/Debug/fjs.dll`
  SHA-256 `4a22f0c4d4e0e3d5b683f593e25ea2ead3dec04c06bd88b5a92500dc66931a80`.
- **Linux ARM64** (`master@5355221` / `115f55e`, Ubuntu 26.04 aarch64):
  ELF64 AArch64 `libfjs.so` SHA-256
  `237efd9d30271945e4c44a7812d3757193018f30d196f837d276158b024f99d0` (also
  `host_surface_gate.dart` 110/110 and `ci_runtime.py linux aarch64-unknown-linux-gnu` exit 0).
- **Android ARM64** (`master@115f55e`, isolated companion
  `com.liber.liber.spec133replay.v115f55e`, APK SHA-256
  `3580f67f08900929846fad0dc44872c299299e00caace2f2ed090cd23cae6f4d`):
  ELF64 AArch64 `lib/arm64-v8a/libfjs.so` SHA-256
  `49c2aa842193255acae3778ff84204fd8daaadeb58d2088f712c2b4734b0ae57`
  (19/19 distinct-OS-process recordings completed).

| v1 row | Selected evidence and current three-platform status |
|---|---|
| `loginUrl`, `loginCheckJs`, `loginUi` | A2 AUTH (`AUTH-SESSION-01` `wv159` v3, two independent seed/restart pairs, collector APK `625c54dd...`): **Windows, Linux ARM64, and Android ARM64 all exit 0 across both pairs** (Windows & Linux 15/15 negative controls; Android distinct-process `owner.json` handoff verified). Compares static login, stage hooks, stored headers and seed/restart; interactive static form is product-tested, dynamic login UI is external. |
| `enabledCookieJar` | Covered by the refreshed A2 AUTH (`wv159` v3) three-platform pass above (jar enabled/disabled, cookie use and restart). Cookie ownership and named storage differences remain in the contract. |
| TOC fields `updateTime`, `isVolume`, `isVip`, `isPay`; `bookUrlPattern` | A3 FIELDS (`FIELDS-02`, 7 selected corpora: `book-url-markers`, `chapter-lifecycle`, `chapter-relative`, `chapter-identity`, `reader-followthrough`, `reader-json-replace`, `reader-title-lifecycle`; consolidated A3 collector `io.liber.oracle.a3` APK `62d75a96...`, `batch-receipt.json` `994097be...`): **Windows, Linux ARM64, and Android ARM64 all 7/7 exit 0 (`pass`, 0 differences, 0 `notCompared`)**. |
| Source, book and chapter variables; snapshots | A1 STATE (`STATE-SESSION-01` v3, 26 observations / 17 requests including restart, source isolation and TOC variable restoration): **Windows, Linux ARM64, and Android ARM64 all exit 0 (`pass`)** (Windows & Linux 9/9 negative controls; Android distinct-process `owner.json` handoff verified). Snapshot coverage is limited to the recorded lifecycle and fields. |
| Local `jsLib` | A1 JSLIB v3 (18 observations / 7 requests): **Windows, Linux ARM64, and Android ARM64 all exit 0 (`pass`, 0 mismatches)**; independent of historical v2. |
| `concurrentRate`; `java.ajax`, `ajaxAll`, header-string `connect`, `source.getHeaderMap` | A2 HTTP-BOUNDARY v4 (46 observations / 55 requests, monotonic clock aligned via `SourceRateLimiter.nowMillis()`): **Windows, Linux ARM64, and Android ARM64 all complete with 0 rate-limiter discrepancies**, strict comparator reporting `differences` with **61 named-approved / 0 unattributed per positive capture** (122 named / 0 unattributed across two positives; 62/62 controls pass on all three platforms). This is not raw HTTP parity. |
| #14 multi-URL pagination | A2 covers HTML TOC/body list cohorts. `JSON-MULTI-URL-01` covers JSON TOC/content against the checked-in Android 36 reference (`golden.json` `2813a90c...`, `manifest.json` `1f6d88df...`): **Windows, Linux ARM64, and Android ARM64 all exit 0 (`5 pass / 11 named notCompared / 0 fail`)**. |
| #66 HTML list read | A3 HTML (`HTML-SELECTED-01` 45 scalar + `HTML-LIST-SELECTED-01` 11 list, same admitted A3 `batch-receipt.json` `994097be...`): **Windows, Linux ARM64, and Android ARM64 all 2/2 exit 0 (`pass`, 0 mismatches)** (Windows via `tool/html_adapter_gate.dart`; Linux ARM64 and Android ARM64 via `tool/a3_consolidated_oracle/compare_recorded.dart` with 4/4 negative controls passing). |
| #67 `imageStyle` | BODY-IMAGE-STYLE-01: two independent native reference runs on `3d7ec5ed` produced identical rendered frames. The real `OnlineReaderPage` comparisons cover all four layouts on each platform: 60 GETs total, including 12 image GETs, and zero unattributed differences in the receipt. DEFAULT, FULL and SINGLE meet the geometry checks on all three. See the `TEXT` scope below. |
| #17 reader title/body user replace rules | A3 Reader (`REPLACE-17` v2, 14-case non-timeout partition under `batch-receipt.json` `994097be...`): **Windows, Linux ARM64, and Android ARM64 all report `partial-missing-timeout-witness` (`13 pass / 0 fail / 1 named notCompared [refusal] / 1 not-run [timeout]`)**. A separate selected timeout witness records a guarded activity launch failure, not a frozen final return or restart. The supplemental verifier reports `complete=false` with timeout and refusal `notCompared`; it does not rewrite the existing A3 reports or establish a formal #17 pass. Historical `tool/replace_rule_oracle/evidence/comparison.json` remains a report, not a golden. |

### JSON-MULTI-URL-01

The selected `a7d37f17` reference is bound by
[`golden.json`](../../tool/json_multi_url_oracle/evidence/android-36-a7d37f17/golden.json)
(SHA-256 `2813a90c98bc71724997e1124044b9352b033050f93ca8d915eecd8a789b0f3a`)
and its [manifest](../../tool/json_multi_url_oracle/evidence/android-36-a7d37f17/manifest.json)
(SHA-256 `1f6d88df2642c1f355246acfac0403ee15fa7f13456e28b88664ca18472f444f`;
two independent Android 36 positives and one non-promotable missing-response
control, refreshed with `FirebaseStartupIsolation` containment).
Replay on **Windows x64**, **Linux ARM64**, and **Android ARM64** all exited 0:
of 16 cases, 5 passed strictly, 10 recorded `page-list-scheduling`, and 1
recorded `sequential-cycle-refusal`; zero unmatched differences remained.

```text
dart run tool/json_multi_url_oracle/runner.dart --platform=<windows|linux|android> <fjs-lib> tool/json_multi_url_oracle/fixtures-selected.json <destination.json>
dart run tool/json_multi_url_oracle/compare.dart tool/json_multi_url_oracle/fixtures-selected.json tool/json_multi_url_oracle/evidence/android-36-a7d37f17/golden.json tool/json_multi_url_oracle/evidence/android-36-a7d37f17/manifest.json <destination.json> <compare.json>
```

**Affected destination reruns (Windows, Linux ARM64, Android ARM64).**
The shared-change differential reruns triggered by `b934432`, #22 (`42ed5d0`),
#45 (`d89f7e0`), LLRT retirement (`f72276d`), and #33 (`26480d4`, `213215f`)
are now complete across Windows x64, Linux ARM64, and Android ARM64 for
`JSON-MULTI-URL-01`, A1 (`JSLIB`/`STATE`), A2 (`AUTH`/`HTTP-BOUNDARY`), and
A3 (`FIELDS-02` ×7, `HTML` ×2, Reader `#17` 14-case success partition).
Real-app driven receipts at `5b757bf` cover captcha refusal and confirmation, JS
resumption, JSON TOC/content pagination (declared order, no `/chapters/9`), and
TLS refusal, confirmation and reuse through reading. Each records 15 server
events. Windows used Dart MCP and `tool/driver_main.dart` in a scratch workspace;
Linux ARM64 used `oracle`, Xvfb and Flutter Driver; Android ARM64 used the
isolated `com.liber.liber.gapadrive.v5b757bf` with SQLite WAL readback. These
product observations do not replace the formal #14 differential rows.

The #67 reference receipt binds the process owner and Firebase startup
containment, 20 GETs and 26 unchanged protected private files. `TEXT` uses the
same 20×36 logical-pixel `BoxFit.contain` slot on all three Flutter destinations.
Painted bounds are 18×36 on Windows and Linux and 17.71×36 on Android. The
comparison records Linux and Android under its shared slot-fitting check;
Windows alone retains the contract's named `TEXT` difference. These observations
do not extend the named difference to Linux or Android.

External evidence under `%LOCALAPPDATA%/liber-evidence/issue74-recapture/`
(SHA-256 prefixes):

- `gap-a/{windows,linux-arm64,android-arm64}/receipt.json`: `2e9f7f8a`, `ee6ca9ce`, `6e71ce55`.
- `gap-b/reference-android-36-a7d37f17/reference-receipt.json`: `54ce2570`;
  `gap-b/three-platform-comparison.json`: `81ac8500`.
- `gap-c/witness-android-36-3d7ec5ed/witness-manifest.json`: `b64b42d3`;
  the recovered private inventory is byte-identical to baseline (`fb123905`).
  `gap-c/destinations.json` identifies the three existing A3 destination
  recordings. `gap-c/combined-attestation.json` binds them to the witness and
  `batch3b/a3-reference-capture-run2/batch-receipt.json` (`994097be`) with verdict
  `timeout-witness-and-three-platform-policy-verified` and `complete: false`.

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

#74 remains open. The refreshed three-platform (Windows x64, Linux ARM64,
Android ARM64) comparisons for `JSON-MULTI-URL-01`, A1, A2, and A3 (7 FIELDS,
2 HTML, and Reader #17's 14-case non-timeout partition) are complete; the
Reader #17 timeout and refusal remain `notCompared`, and the Windows `TEXT`
layout difference remains named for the corresponding non-Apple P5 claim.
Apple product rows remain `not-run`. See the
[delivery gates](delivery-phases.md) and [differential contract](book-source-differential-contract.md).
