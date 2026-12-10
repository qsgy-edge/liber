# toNumChapter oracle (host JVM)

The frozen rule-script member `java.toNumChapter` is
historical `JsExtensions.kt:905-913` and selected `JsExtensions.kt:1167-1175`: `AppPattern.titleNumPattern` = `(第)(.+?)(章)` over
the script's own string, then `StringUtils.stringToInt` on the captured numeral
(`StringUtils.kt:209-218`, which folds full-width characters, strips whitespace,
tries `Integer.parseInt` and otherwise runs `chineseNumToInt`).

`JsExtensions.kt` names Rhino, `AppConfig` and Android types, so it cannot be
compiled on a desktop JVM; `AppPattern.kt` and `StringUtils.kt` can, and are
compiled from the frozen bytes by `run_golden.sh`. The member's eight-line body
is **transcribed** into `ToNumChapterOracle.kt` and the run refuses to write a
golden unless the frozen file still contains that body
(`requireTranscription`), so the transcription cannot drift silently.

This is **not** the four-stage device oracle. The frozen side of the contract is
a golden produced by the hash-pinned frozen APK on a device. Here the frozen
bytes are executed in the host JVM instead, which is enough for a pure member
but is recorded as a host-JVM source execution, not a device golden. The Android
row stays `not-run`; `evidence/jvm-host/manifest.json` states the same.

Files:

- `fixtures.json` — the corpus. Each case names one input and the frozen branch
  it reaches; the golden holds the answer, not the note.
- `ToNumChapterOracle.kt` — the harness: calls the frozen
  `AppPattern.titleNumPattern` and `StringUtils.stringToInt` for every case,
  runs each case twice and refuses a case whose two runs differ, verifies the
  transcribed body against the frozen file, and writes `golden.json`.
- `FrozenDebugStub.kt` — the frozen `Throwable.printOnDebug` (`LogUtils.kt:139`)
  is `if (BuildConfig.DEBUG) printStackTrace()`, and `BuildConfig` is generated
  by the Android build. The stub supplies the release behaviour: no output.
  Debug logs and stack traces are not compatibility surfaces.
- `run_golden.sh` — resolves the Kotlin compiler, `kotlin-stdlib`,
  `kotlin-reflect` and Gson from the Gradle cache (no `kotlinc` is on `PATH`),
  and the SDK's stub `android.jar` for the **compile** classpath only — the
  frozen `StringUtils.kt` imports `android.text.TextUtils` and
  `android.util.Base64` for functions this corpus never calls, and the stub jar
  makes such a call fail loudly at run time instead of being satisfied by a
  hand-written shim. The script prefers `android-35`
  (`compile_sdk_version = 35` at the frozen revision) and falls back to the
  newest installed platform.
- `evidence/jvm-host/golden.json` and `manifest.json` — the result and its
  provenance (frozen revision, source sha1s, toolchain versions).

Reproduce:

```
bash tool/tonum_chapter_oracle/run_golden.sh
```

## Selected reference

The original corpus, pins and `evidence/jvm-host/` retain their historical
identity. For release `3.26101819`, `frozen-selected.sha1` and
`evidence/jvm-host-selected/` separately bind a host execution to clean commit
`a7d37f1707a70a459ad708f4fe79341d1e42d716`. The unchanged 26 inputs retain
historical notes and provenance; they are not a selected-source fixture claim.
The selected `AppPattern.kt` and `StringUtils.kt` are compiled directly, with
the Android stub on the compile classpath only. The harness verifies the
transcription inside the selected `JsExtensions.toNumChapter` member. Both
selected and historical device rows remain `not-run`; neither is an APK run.

```
bash tool/tonum_chapter_oracle/run_golden.sh --selected /tmp/tonum-1.json
bash tool/tonum_chapter_oracle/run_golden.sh --selected /tmp/tonum-2.json
cmp /tmp/tonum-1.json /tmp/tonum-2.json
cmp tool/tonum_chapter_oracle/evidence/jvm-host-selected/golden.json /tmp/tonum-1.json
```

`LIBER_LEGADO` selects the checkout. Selected mode rejects a dirty checkout or
wrong HEAD and then checks the three source hashes. Without an argument, the
script retains the historical regeneration mode. Selected mode takes a new
output path and refuses overwrites. Every case runs twice per invocation; a
separate rerun verifies byte-identical output. Manifest
file hashes use LF-normalized UTF-8 text, so Git checkout line endings do not
change their identity.

`test/to_num_chapter_differential_test.dart` compares the product's
`java.toNumChapter` member against both goldens in `flutter test test`, through
the same script-runtime entry a Book Source reaches.

## What this fixture does not cover

- The device golden: the frozen APK's own `java.toNumChapter` in a rule script
  (`not-run`, owned by #38).
- The member's host bindings around it — the `java` object's argument coercion
  and the `null`/`undefined` guard are the product's
  (`lib/source/js_source_runtime.dart`), and the corpus's `null` row pins only
  the frozen side of that pair.
- `StringUtils`'s other members, including the ones whose Android imports the
  stub jar satisfies (`compress`, `decompress`, `wordCountFormat`).
