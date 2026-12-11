# Selected A3 reference collector

`io.liber.oracle.a3` packages seven FIELDS-02, two HTML, and one Reader fixture as separate, byte-pinned assets. The controller maps a corpus key to a fixed instrumentation component; `-e corpus` confirms that key, it does not select a class or asset. Each run uses a fresh target process and its own scratch and preference namespace. The APK compiles the pinned legacy producer bodies through the A3 startup adapter. Other collectors and historical fixtures remain independent.

This collector is locked to the current `3d7ec5ed` profile in `corpora.json`. It does not install, replace, or force-stop Legado. A pre-existing collector, target process or owned file is a refusal. It does not initialize WebView just to verify the provider. The image-layout collector is separate: `ContentTextView` needs a concrete detached `AppCompatActivity` implementing the frozen `ContentTextView.CallBack` ABI; this build uses only JDK 17 and the SDK Android API jar.

## Build and inspect without the device

```powershell
pwsh -File tool/a3_consolidated_oracle/build.ps1 `
  -OutputDirectory $freshDir -JavaHome $jdk17 -AndroidSdk $sdk `
  -DebugKeystore $selectedKeystore -FrozenSource $legadoCheckout

python -B tool/a3_consolidated_oracle/capture.py --preflight-only `
  --apk "$freshDir/a3-oracle.apk" --target-apk $selectedLegadoApk `
  --frozen-source $legadoCheckout --java-home $jdk17 --android-sdk $sdk `
  --output $preflightReceipt
```

Use a new directory outside the checkout. Preflight checks the exact frozen source and target APK, the collector signature, asset and DEX inventory, fixed component routing, the Firebase interception path, and the selected title reflected ABI. It does not run ADB and records device execution as `not-run`.

## Capture and offline comparison

After device authorization, replace `--preflight-only` with `--capture` and pass a fresh evidence directory as `--output`. The controller uses one installation (or `--reuse-installed` to verify and reuse an already-installed exact collector APK), reads the installed collector back, runs all ten components in order, retains exact command/stream and report bytes (using base64 readback for FIELDS private files), verifies cleanup and protected private inventory, then uninstalls only the verified collector. Each FIELDS report and owner are read after process exit; only a verified owned namespace can be removed. On failure the controller keeps the raw evidence, does not start another component, does not force-stop a package, and does not publish a batch receipt.

The frozen report for each selected comparison is `<batch>/<corpus-key>/report.json`. Pass `--batch-receipt=<batch>/batch-receipt.json` plus the explicit frozen source, JDK and SDK to the FIELDS, HTML or Reader comparator. For cross-platform offline HTML/Reader comparisons (`linux`, `android`, `macos`, `ios`) against an existing signed batch without editing the pinned `tool/html_adapter_gate.dart` or `tool/replace_rule_oracle/compare.dart`, use `tool/a3_consolidated_oracle/compare_recorded.dart` with `--family=<html|reader> --target-platform=<platform> --library=<readback-lib> --product-report=<recorded.json>`. Offline admission rechecks the signed collector and raw transcript before comparing the destination observations. The Reader batch captures the 14 successful-partition rows (including `refusal`). Without the independently validated historical timeout witness the result is `partial-missing-timeout-witness` and is not a formal #17 pass.
