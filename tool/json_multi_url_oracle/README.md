# #14 — JSON multi-URL pagination oracle

The fixture drives the real selected Legado `WebBook` TOC/content entry points and Liber's `JsonSourcePipeline`. It seeds just the book and chapter needed by each stage. Both replays bind `127.0.0.1:18779` on their own hosts; no `adb reverse` or external requests. The target is the exact selected `a7d37f17` debug APK; do not replace it to run this fixture.

## Capture on Android 36

From the repository root in PowerShell, use an authorized device with the target APK already present and a matching debug signer. Verify the selected target using `adb -s $serial shell pm list packages -f com.legado.app.debug` followed by `adb -s $serial shell sha256sum <base.apk-path>`. Require the SHA-256 in `fixtures-selected.json`. Verify the `io.liber.oracle.nested` package is absent before installing the disposable collector; never reinstall or clear the target.

```powershell
$serial = '3d7ec5ed'
$sdk = "$env:LOCALAPPDATA/Android/Sdk"
$jdk = "$env:USERPROFILE/.cache/wayfinder/temurin-17/jdk-17.0.20+8"
$build = Join-Path $env:TEMP ("liber-json-oracle-" + [guid]::NewGuid())
$raw = "$env:LOCALAPPDATA/liber-evidence/issue74-json-multi-url"
$oracle = 'tool/json_multi_url_oracle'
$evidence = "$oracle/evidence/android-36-a7d37f17"
pwsh -NoProfile -File tool/nested_oracle/build.ps1 -OutputDirectory $build -JavaHome $jdk
& "$jdk/bin/java.exe" -jar "$sdk/build-tools/35.0.1/lib/apksigner.jar" verify --print-certs "$build/nested-oracle.apk"
adb -s $serial install -t "$build/nested-oracle.apk"
python "$oracle/capture.py" $serial "$build/nested-oracle.apk" $raw $evidence
```

`capture.py` invokes `adb shell am instrument -w -r io.liber.oracle.nested/io.liber.oracle.nested.SelectedJsonMultiUrlOracle` in three separate processes. The negative adds `-e negative drop=toc-empty-list/root`; the request is observed but gets the replay's unmatched 404 instead of the fixture response. It must report exactly one unmatched ID, a failed stage and `promotable=false`. The script preserves the exact decoded stream, full instrumentation stdout, and case diagnostics separately. It requires a verified startup, closed replay and DB, and no owned scratch/pref residue before promotion. Use `--promote-only` to verify and regenerate the public files from the three raw JSONs and the same harness APK without contacting the device.

Positive canonicalization removes only run identity and wall-clock fields, and sorts arrivals within each declared cohort tail. Raw arrivals remain in both external captures. The measured reverse response-flush order, peak, request membership/counts, source-controlled headers, output chapter order and complete body are retained. The manifest binds both raw positive hashes, the negative witness, the device fingerprint, target and collector APKs, fixture bytes and the producing code. No private APK is needed for offline comparison or repository tests.

## Record and compare a destination

Run on the actual destination using its FJS library (`fjs.dll` on Windows,
`libfjs.so` on Linux and Android). The runner records the runtime platform and
library SHA-256. Optional `--platform=` asserts the real platform; it cannot
relabel a report. For example, on Windows:

```powershell
dart run "$oracle/runner.dart" --platform=windows build/windows/x64/runner/Debug/fjs.dll "$oracle/fixtures-selected.json" "$raw/windows.json"
dart run "$oracle/compare.dart" "$oracle/fixtures-selected.json" "$evidence/golden.json" "$evidence/manifest.json" "$raw/windows.json" "$raw/windows-compare.json"
```

The comparator checks the reference manifest's producer-source hashes relative
to its current directory (the repository root for the checked-in manifest). If
comparing against an archived manifest whose pinned sources are from an earlier
commit, run `compare.dart` from a snapshot of those exact producer sources.

Exit `0` means no unexplained differences, `1` means a genuine difference (see both traces in the report), and `2` means invalid evidence or invocation. The only named dispositions are `page-list-scheduling` (declared cohorts only, never their membership or stage outputs) and `sequential-cycle-refusal` (same observed TOC request trace, explicit cycle error instead of partial output). Runtime HTTP headers are retained; the strict header comparison is for the fixture's source-controlled header. A CLI stage run is a stage differential, not a UI or cross-platform acceptance row.
