# Android ARM64 product recorder

The debug companion records Liber product behavior on Android; it does not capture Legado reference goldens or run comparators. It uses its own application ID, `com.liber.liber.spec133replay.v<7-char-base-sha>`, and app-private data. Nothing is installed or launched by the builder.

## Build and verify on Windows

```powershell
pwsh -File tool/spec133_android_replay/build.ps1 `
  -OutputDirectory $newEvidenceDirectory -JavaHome $jdk17 -AndroidSdk $androidSdk
```

Use a fresh evidence directory outside the checkout. The builder uses an isolated, short-path copy, changes only that copy's Gradle application ID, and builds a debug Android ARM64 APK. It checks the signed APK and the exact ARM64 ELF from `lib/arm64-v8a/libfjs.so`. Keep `companion-build-receipt.json`, the APK, the unpacked `.so`, `inputs.json` and `source/` together. The Dart build contains the base commit and `inputs.json` SHA-256; the input manifest binds the bytes of every replay corpus and the source files read by the runners.

## After a separately authorized installation

```powershell
python -B tool/spec133_android_replay/host.py `
  --build-receipt $buildReceipt --output $newReplayEvidenceDirectory `
  --session-prefix $uniqueSession
```

The recorder is for device `3d7ec5ed`. The host verifies the installed companion before staging inputs under `files/spec133-destination/`. It writes one `request.json` at a time and retains `started.json`, `terminal.json`, and unchanged `product.json` per run. Android loads the APK's own FJS bytes; if the library has no standalone installed file, the companion loads a private copy of the signed APK entry and removes it before reporting completion.

The 17 executions cover JSON pagination, JSLIB, STATE seed/restart, AUTH WV159 seed/restart, HTTP, seven FIELDS fixtures, two HTML fixtures, and Reader #17. Seed and restart share one family's owned session directory but run in distinct OS processes. Add `--second-auth` for a second independent WV159 pair (19 total). No product report substitutes for a frozen reference or the Reader timeout-policy witness. Stop on a refused, incomplete, or failed row; retain its evidence rather than relaunching automatically.
