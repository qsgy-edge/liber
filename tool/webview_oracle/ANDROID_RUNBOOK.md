# Android session runbook (controller, with the handset)

**Session status: executed 2026-09-24** on the handset `5615f742` (Android 17, fingerprint
`…OS4.0.0.31.XPMCNXM…`, System WebView `155.0.8059.4`). It produced the frozen golden
`evidence/android-os4.0.0.31/` (14/14 rows) and the 14 destination rows through the product adapter
(`evidence/android-destination/`, 13 `match` + `WV-14` `policy-rejected`), each with its manifest. Keep
this file as the procedure for the next session; the WebView pin below is the value that session used.
The paragraphs below describe the session as it was run.

The Windows rows in `evidence/windows-destination/` are executed. The Android
rows are **`not-run`** and stay so until this session completes: the handset was
not attached when the lane ran (`adb devices` was empty), and no device install
or `adb` write is part of the lane.

Everything below runs from this directory
(`tool/webview_oracle/`) on the machine the handset is plugged into.

## 0. Preconditions

| Need | Value this session must confirm |
| --- | --- |
| Handset | `adb devices` shows `5615f742` |
| Device fingerprint | `adb shell getprop ro.build.fingerprint` → `Redmi/myron/myron:17/CP2A.260605.016/OS4.0.0.31.XPMCNXM:user/release-keys` |
| System WebView | `155.0.8059.4` (updated 2026-09-24; the 2026-09-22 session pinned `154.0.8037.22`, and the golden re-captured afterwards supersedes that 154-pinned one, which stays in git history) |
| Frozen oracle APKs | `C:/Users/17945/.cache/wayfinder/oracle-apks-verified/{app.apk,test.apk}`, hashes `cc99040c…` and `10d382a7…` |
| JDK | `C:/Users/17945/.cache/wayfinder/temurin-17/jdk-17.0.20+8` (the scripts export it) |
| Toolchain | `fvm flutter --version` matches the fixed build the Windows sweep recorded |

Follow [Driving the UI](../../README.md#driving-the-ui). Keep the handset
attached and unlocked; ask the operator to unlock it only if the lock screen
blocks the run. If an already-authorized install stops at a system prompt that
requires the operator, ask for that prompt only. The destination sweep uses
`--use-application-binary` and `--keep-app-running` and does not reinstall per
fixture. Leave the informational MIUI Android compatibility dialog alone unless
it blocks a required observation; the WV-09 row completes with it on screen.

The scripts set `stay_on_while_plugged_in`, re-wake the screen every 20 s and
restore the previous value when they exit. `wake_app` brings up the frozen app
after every `pm clear` and restart-phase `force-stop`. On `OS4.0.0.31`, a
backgrounded process can be frozen (`cgroup.freeze=1`); the launcher alone does
not keep the WV-09 and WV-10 timers running. The foreground app probe finished
in 33.5 s (archived row: 32.3 s). A battery whitelist, an active standby bucket
or `RUN_IN_BACKGROUND` does not replace the app window. Keep the handset
attached without intervention if fixtures are running; WV-07 and WV-08 need a
second process.

## 1. Frozen oracle for the current fingerprint (about 25–40 minutes)

```text
cd tool/webview_oracle
bash tools/run_oracle_android_os40031.sh
```

What it does: verifies the two frozen APKs and the oracle harness by SHA-256,
refuses to run when the fingerprint or the System WebView version differs from
the pins, installs both APKs, clears app data before every fixture, runs
WV-01..WV-14 with `am instrument -e class …#<method>` (three attempts per
fixture; WV-07/WV-08 add a `force-stop` restart phase), pulls each fixture's JSON
only after `OK (1 test)`, and copies the accepted rows plus `run.log` into
`evidence/android-os4.0.0.31/`.

Failures are recorded in `evidence/android-os4.0.0.31/run.log` as
`ENVIRONMENT-INTERRUPTION` and are not accepted; the script exits non-zero
instead of accepting a partial golden.

Then write the golden manifest the comparison reads:

```text
node tools/write_oracle_golden_manifest.js android-os4.0.0.31
```

It derives the fingerprint, the WebView version, the APK/harness/fixture/evidence
hashes and the verdicts from the pulled rows and the run log, and refuses when
the log's provenance disagrees with the rows it produced.

## 2. Android destination rows through the product adapter (about 20–30 minutes)

```text
bash tools/run_all_destination.sh
node tools/write_destination_manifest.js android
```

The sweep builds the harness once (`lib/main.dart` is not the test entrypoint;
`--target=integration_test/destination_test.dart` is), reuses that one APK
through `--use-application-binary`, and stops at the first row that is neither a
match nor a declared policy rejection. `run_fixture.sh` selects the golden by the
device's own fingerprint, so a mismatched golden is refused rather than loosened.
Expected shape, from the archived prototype's rows:

- WV-01..WV-13 `match`, or WV-05 `match-race-alternative` when the run lands on
  the other side of that race (the manifest declares the alternative; both sides
  are committed as diagnostics in the golden);
- WV-14 `policy-rejected`, with the named refusal check
  (`invalidTlsRefusedAfterCertificatePresented`) holding.

The manifest writer refuses to describe the sweep when the adapter sources (the
harness's and `../../lib/source/book_source_webview_adapter.dart` plus
`inappwebview_book_source_adapter.dart`) changed after the sweep completed, and
when the APK hash samples across the 14 fixtures are not all equal.

## 3. What to bring back and what stays open

Commit from the controller session: `evidence/android-os4.0.0.31/` (oracle
golden + `run.log` + `manifest.json`) and the refreshed
`evidence/android-destination/` (`WV-*.json`, `reports/`, `run.log`,
`manifest.json`). The archived `evidence/android-destination/` rows describe the
prototype adapter and are superseded by this run; `evidence/android` and
`evidence/android-17` stay as they are.

Still `not-run` afterwards: iOS, macOS and Linux destination rows, and therefore
the five-platform aggregate. Windows or Android results cannot be reused for
them.
