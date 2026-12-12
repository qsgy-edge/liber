# Liber

Liber is a Flutter reader for books that come from two sources: remote services
described by user-imported **Book Sources**, and local TXT or Markdown files the
user picks from their own folders. Its goal is to reproduce the *observable*
Book Source behavior of a frozen Legado baseline on Windows, Android, iOS,
macOS, and Linux — not to clone Legado's interface.

The migration route, its open decisions, and the frontier are tracked as GitHub
issues: the **map** is the issue labelled `wayfinder:map`, and its child issues
are the tickets. Terminology is defined in [`CONTEXT.md`](CONTEXT.md); the
compatibility contracts are in [`docs/compatibility/`](docs/compatibility/).

## Status

Current capabilities on `master`:

- **Flutter reader (`lib/`)**: four main flows — 书源试读 (Book Source trial reading), 在线书架 (shelf with per-book progress and cached TOCs), 本地书库 (managed TXT/Markdown library), and a Legado backup importer with loss reporting — alongside session-backed chapter images, on-demand Simplified/Traditional conversion, multi-source search and source switching, and four UI languages.
- **Source runtime (`packages/fjs`)**: synchronous QuickJS runtime (`libfjs` / `rquickjs` with a cancellable host bridge, byte/heap caps, and an allowlisted host surface; see [`packages/fjs/LIBER.md`](packages/fjs/LIBER.md)) and shared HTML, JSON, request-option, header-script, and session-cookie execution for the implemented slice.
- **Rust text engine (`packages/fjs/liber_text`)**: encoding detection (GBK, GB18030, Big5), one-pass sparse byte ↔ code-unit anchor and chapter indexing, bounded window reads, and HanLP `t2s`/`s2t` conversion ([ADR 0010](docs/adr/0010-convert-chinese-with-hanlp-tables.md), [`tool/text_engine_prototype/`](tool/text_engine_prototype/README.md)).
- **Automated gates and CI builds**: [`tool/ci_runtime.py`](tool/ci_runtime.py) runs shared runtime and frozen-golden differential checks, and CI builds apps for Windows, Linux, macOS, Android, and iOS.

Live status, gates, and remaining scope:

- Live route, active tickets, and platform delivery order live in the [`wayfinder:map` issue (`#1`)](https://github.com/qsgy-edge/liber/issues/1).
- [Delivery phases](docs/compatibility/delivery-phases.md) define the per-platform claim gates. The [capability matrix](docs/compatibility/book-source-capability-matrix.md) indexes implemented surfaces; the [P5 audit](docs/compatibility/p5-windows-audit.md) tracks comparison receipts and gaps. A Book Source is compatible on a platform only when every stage it reaches passes the differential contract there.

## Layout

| Path | Contents |
|---|---|
| `lib/` | Flutter application, domain contracts, local library, migration importer, and the source pipelines |
| `packages/fjs/` | Vendored `fjs` package, FRB glue, and the `libfjs` Rust crate with the shared runtime (ADR 0009) |
| `tool/` | Gate runners, oracle comparison scripts, frozen oracle evidence, and live-source helpers |
| `test/`, `integration_test/` | Dart and Flutter tests |
| `docs/compatibility/` | The compatibility baseline, the differential contract, the migration contract, the capability inventory, and the runtime-component survey |
| `docs/user-data-contract.md` | The settled user-data contract: storage layout, identity, groups, progress, sources, and replace rules |
| `docs/agents/`, `docs/adr/` | Agent configuration for this repo and the architecture decision records |
| `book_sources/` | Delivery notes for the Windows slice and sample source definitions |

The private `liber-archive` repository keeps the earlier history of this project,
the retired prototype harnesses (including the WebView contract lane whose
executed evidence is not published here), and the CI artifacts older notes cite.

## Build and run

Requirements: Flutter 3.44.6 (Dart SDK `^3.12.2`), a Rust toolchain
(`1.97.0` in CI) for the native library, Python 3 for the gate runner, and on
Windows both LLVM (`LIBCLANG_PATH`, `C:\Program Files\LLVM\bin` in CI) for
`libfjs` `bindgen` and the WebView2 Runtime. On Linux, the operator-run
[`tool/bootstrap_linux.sh`](tool/bootstrap_linux.sh) installs the Linux CI
build packages, including `fonts-noto-cjk`, and prepares those pinned Flutter
and Rust toolchains. The Linux theme explicitly falls back to `Noto Sans CJK SC`;
the system font must be installed (it is not bundled with the app). Review the
script before running it; it uses `sudo apt-get` and downloads the Flutter and
Rustup installers. Rustup's toolchain is pinned for this repository by
[`rust-toolchain.toml`](rust-toolchain.toml), without changing your global Rust
default. Rustup and the installed toolchain persist under the user's home
(`~/.cargo` and `~/.rustup`); the Linux packages persist on the system. The
script does not edit shell startup files and prints the `export`
command needed to add Flutter, Dart, and Rust to the current shell's `PATH`;
run the printed command in the shell where you want to use them. With the
script's default install paths, the command is:

```bash
export PATH="$HOME/.local/share/liber/flutter-3.44.6/bin:$HOME/.cargo/bin:$PATH"
```

This affects only that shell; it does not edit shell startup files. The script is
not run by CI or as part of a lane.

The Linux runner can build the hidden Book Source WebView when pkg-config
finds system `webkit2gtk-4.1` (WebKitGTK 2.40 or newer; development package
`libwebkit2gtk-4.1-dev` on Ubuntu). A build with the adapter requires the system
WebKitGTK runtime; it is not bundled. Without the development package, the app
shell still builds, rendered requests and browser verification hatches
(`startBrowser`, `startBrowserAwait`, `openUrl`) report
`SourceWebViewUnavailable` without minting a profile, and
`getVerificationCode` stays available.
Saved sources keep separate WebKit state within each space. On the qualified
native Ubuntu 26.04 ARM64 runtime (WebKitGTK `2.52.6-0ubuntu0.26.04.2` and its
verified launch helpers), Liber can reuse that state after restart if its
systemd user scope is verified. An older active scope blocks opening the same
installation. When using persistent WebKit state, quit Liber and wait for its
WebKit background processes to exit before upgrading WebKitGTK, including through
automatic updates. Unqualified runtimes use memory only and leave existing
on-disk WebKit profiles untouched, including after an upgrade.

Unsaved trials use a separate ephemeral context. Both hidden loads and visible
GTK browser verification pages reject invalid TLS certificates by default and
honor per-source, per-host exceptions confirmed through the shared Flutter
dialog (ADR 0011 §5; headless loads remain fail-closed without prompting UI).
Visible Linux verification pages (`startBrowser`, `startBrowserAwait`,
`openUrl`) open in an independent top-level GTK WebKitGTK window sharing the
source's profile rather than launching an external browser (ADR 0011 §4).
Non-UTF-8 inline HTML remains unsupported on Linux.

With system `libpcre2-8` 10.42 or newer at build time, Linux also supports one
nonblank `sourceRegex` or `overrideUrlRegex` on a direct HTTP(S) GET without
inline HTML or supplied sniffer JavaScript. Without PCRE2, sniffers fail with
`snifferUnavailable`; DOM and JavaScript rendering still work. A sniffer matches
the whole callback URL, including any query, using non-JIT PCRE2 syntax (not
Kotlin regex parity). Resource matching observes resource starts without
intercepting or refetching requests. Override matching vetoes eligible link and
script navigation actions synchronously after the initial document commits;
redirect, form, history, and reload actions are not matched. A match returns the
input URL and a synthetic 200 with the matched URL as its body, without a prior
response. A load without a match never falls back to DOM; it retains the existing
deadline, cancellation, and load failures.

The sniffer caps patterns at 4096 UTF-8 bytes and 32 nested groups, candidate
URLs at 8192 UTF-8 bytes, and each operation at 256 eligible match attempts.
Each match uses PCRE2's 10,000 match-limit units, a depth limit of 128 backtracking
frames, and a 256 KiB match-heap limit; these are not wall-clock guarantees.
An exhausted matching budget fails with `snifferLimit`; in override mode that
candidate is vetoed before the wire rather than allowed as a nonmatch. Linux
native compatibility still requires independent execution.

```bash
flutter pub get --enforce-lockfile
flutter run -d windows          # the application
flutter test test               # shared tests
dart analyze lib test integration_test tool
cargo test --locked --manifest-path packages/fjs/liber_text/Cargo.toml
```

On first launch, Liber creates its installation data (`manifest.json` and
`spaces/<spaceId>/data.db`) automatically: `%APPDATA%\Liber` on Windows, and
`path_provider.getApplicationSupportDirectory()` on Linux, macOS, Android, and
iOS. `--dart-define=LIBER_WORKSPACE_ROOT=<path>` overrides this location on every
platform (standalone Dart tools on non-Windows platforms must supply their own
scratch directory). This installation directory is separate from user-selected
local book folders: local-library imports copy and verify TXT/Markdown files into
a user-chosen managed folder while preserving originals, and folder switches,
relocations, conflict choices, and explicit external/backup book relinking keep
book IDs, shelf membership, and progress under
[`docs/user-data-contract.md`](docs/user-data-contract.md) and
[ADR 0006](docs/adr/0006-own-user-data-through-versioned-contracts.md).

If the old Android library tree is unavailable and you select a different tree,
choose the corresponding file for each managed book. Every file must be a
verified member of the new tree, match the recorded SHA-256 and be distinct and
unowned. The library only switches after all books pass; it does not copy or
remove any book files. Cancelling or failing verification keeps the previous
library associations and settings. Cancelling the reconnect does not revoke the
folder grant made in the system picker.

On Linux, quit Liber and wait for its WebKit background processes to exit before
manually moving, renaming, or replacing the installation data directory or any
of its parent directories. The app's single-instance lock does not prevent these
filesystem operations. In **Migration**, you can select a Legado backup ZIP from
another folder and import it into the current space without restarting Liber.

`pubspec.lock` records the host each package came from. This project resolves
against the mirror `https://pub.flutter-io.cn`, and CI sets the same
`PUB_HOSTED_URL`. A `flutter pub get` in a shell without that variable rewrites
every hosted `url:` line to another host, and the enforced get above then fails;
export it when it is missing.

The desktop gates run against the built native library:

```bash
flutter build windows --debug --no-pub          # writes build/windows/x64/runner/Debug/fjs.dll
python tool/ci_runtime.py windows x86_64-pc-windows-msvc
```

The Darwin platforms (macOS, iOS) build through **CocoaPods**, not Swift Package
Manager: `packages/fjs/darwin/fjs/Package.swift`'s SwiftPM target is a binary
target that expects a pre-built `Binaries/fjs.xcframework.zip` (the upstream
package downloads that from its own release), while this product builds every
native platform from its vendored source — the `Podfile`'s script phase is that
build for iOS and macOS, exactly as the Windows CMake and Android Gradle paths
are. Flutter 3.44 enables SwiftPM by default and would otherwise inject it and
fail at package resolution, so build those platforms with
`FLUTTER_SWIFT_PACKAGE_MANAGER=false` (CI sets it for the whole job; a local
shell needs `flutter config --no-enable-swift-package-manager` or the same
variable).

`tool/ci_runtime.py` is the same runner CI uses. It runs up to four rows in
parallel on Windows and Linux (bounded by the CPU count by default), and
defaults to `--workers 1` on macOS to avoid Dart's concurrent native-asset
dylib bundling race (pass `--workers` to override). It writes per-command logs
and a manifest in the original row order, with the library hash, the script
hashes, and every exit code. A Dart VM crash marker fails its row even when the
process exited 0.

CI keeps the three desktop gate runs and all five app builds. The additional
Linux/macOS release build and runtime-limits harness run when the watched
native runtime, gate runner, probe, or workflow inputs in
`.github/workflows/ci.yml` change, on manual runs, or when CI cannot establish
the diff. The three-way poll-quantum experiment runs only when its inputs
change, on manual runs, or when the diff is unavailable. The job summary
reports the harness and comparison separately.

To measure a set of real sources against the current implementation without
logging their headers or bodies:

```bash
dart run tool/source_triage.dart <path-to-fjs.dll> <exported-sources.json>
```

## Verification and evidence

- Goldens are produced by executing pinned Legado code. `tool/` contains the
  replay tools, committed historical goldens and the selected JSONPath and
  `toNumChapter` host-JVM goldens. Selected-reference device bundles for Spec A
  are external and bound to their ticket receipts. The [P5 audit](docs/compatibility/p5-windows-audit.md)
  separates those bundles from runnable local comparisons and records the
  independent WebView destination evidence.
- Aggregate compatibility claims must keep `not-run` rows, coverage gaps, and
  policy rejections visible. A green workflow is not a compatibility verdict.
- The delivery phases and the claim ladder live in
  [`docs/compatibility/delivery-phases.md`](docs/compatibility/delivery-phases.md):
  a phase's claim needs its own gate green and every earlier claim still holding,
  and every claim is per platform (ADR 0002/0009).
- The delivery notes in [`book_sources/README.md`](book_sources/README.md)
  record what each Windows run measured, and which rows were never executed.

### Development checks

During development, run the tests and checks for the affected modules, and
reuse receipts while their tested inputs, dependencies, and runtime still match.
Before accepting a runnable product batch, verify the integrated tree against
the delivery-phase matrix and drive the changed Windows flows once through Dart
MCP against scratch installation data (repeating affected flows only when later
changes invalidate them, without blocking unrelated slices). Independent work can
continue while CI runs; co-verified tickets share one valid integrated-SHA
receipt, child tickets close on their own approved scope and acceptance when the
parent Spec's closure clause retains unexecuted platform rows on the parent
matrix, and parent Specs and platform claims wait for all required platform
rows.

### Shelf and navigation

The shelf opens in cover view. Switch to a list beside **+**; the selection lasts for this launch. Both views filter the loaded books without network requests. Jackets use local artwork, not remotely fetched cover URLs.

**Find books** opens precise search. Tap the scope under the title or type `@` to filter enabled sources by name or URL. Pick a source, then use **+** to add another. Removing the last source restores the selected group (all enabled sources by default). Recent picks last for this session. **Source trial** is in source management. Use the shelf's **+** for book links, local library access or migration. On narrow screens **More** contains source management, migration and settings. On desktop use the sidebar. The controlled source and its request trace are under **Settings** (or **More**), separate from the shelf.

### Driving the UI

Automate acceptance by default on every platform. Use existing tests for
behavior they can prove and drive the real app for rows that require actual UI,
a native provider, or a restart. On an authorized scratch installation:

1. Drive Flutter controls through Dart MCP. For system dialogs and other
   controls outside Flutter, use available platform automation (for example,
   Windows accessibility controls or Android ADB/UIAutomator). Verify the target
   app or dialog and the test fixture before input. Use target-scoped input or
   an isolated session, without taking over the operator's keyboard or mouse.
2. Independently read back the result in the UI, app logs, files, or database
   as appropriate. If input may already have gone through, inspect the current
   state before retrying. Record how each row was driven and tie it to its actual
   build, platform and provider. For a real picker/grant row, use the original
   dialog and provider; a seeded selection covers only what follows selection.
3. If the available automation cannot safely reach or verify a required step,
   ask the operator for just that step and collect the evidence yourself.
   Continue independent rows. Missing hosts or authorization remain blockers
   for their own rows; this workflow does not authorize installation, restart,
   provider/settings changes or publication.

`tool/driver_main.dart` is a debug-only entrypoint that enables the Flutter
Driver extension before the app runs. `--dart-define=LIBER_WORKSPACE_ROOT=<path>`
opens that installation directory instead of the platform's application-data
directory:

```bash
flutter run -d windows --target tool/driver_main.dart \
  --dart-define=LIBER_WORKSPACE_ROOT=C:/path/to/scratch
```

Use synthetic scratch data by default, or an approved scratch copy when the
row needs real data. Leave the operator's live library untouched. To verify the
native default directory, use an isolated install without the workspace define.

The app may also be started with CLI `flutter run --machine --print-dtd`, then
connected through Dart MCP using the emitted DTD URI; #112 used that route.
Always verify process exit independently of the lifecycle tool's receipt.

With Dart MCP the sequence is `launch_app` (with `target:
tool/driver_main.dart` and the define) → `dtd connect` → `flutter_driver_command
get_health`, which must answer `method: ext.flutter.driver` with `status: ok`
before any input, then `flutter_driver_command tap` with a finder: `ByText`,
`ByValueKey`, `ByType`, or `ByType` + `Descendant` when only a label repeats.
`enter_text` needs a field that accepts input, and a page is read back through
the accessibility tree or a screenshot rather than through the driver.

For folder/file dialogs (such as `选择书库目录` or `选择书源 JSON`),
use the platform path above. The driver cannot position the caret for
`保存位置`; use a widget test when that covers the row. Inspect screenshots or
layout for visual checks the widget tree cannot establish.

Three driver mechanics cost a session before they are known. A `tap` matches
with `hitTestable()`, so a target below the fold is never tappable and the
command hangs until its timeout — `scrollIntoView` it first, and the same tap
returns at once. A wait whose target is *absent* needs a new frame
(`_waitUntilFrame` re-arms through `addPostFrameCallback`), and an idle app
produces none, so it too hangs; a dialog nobody has answered is exactly that
case, and the app's own log records
`FlutterDriverExtension: Timeout while executing …`. Waits whose target is
already present return immediately, so probe with something you know exists.
And a `PrintWindow` capture can come back stale or partially composited — two
captures taken minutes apart can carry identical bytes — so read layout from
the widget inspector (`widget_inspector` → `get_widget_tree`, which needs no
frame) or from a widget test, and treat a capture as evidence of content only.

A driven review is recorded like any other executed evidence: the exact strings
and rows the app showed, the database rows behind them, and the commands that
produced them.

## Compatibility baseline

Book Source compatibility is defined against LegadoTeam/legado formal release
`3.26101819`, pinned to commit `a7d37f1707a70a459ad708f4fe79341d1e42d716`.
Reference execution uses a same-SHA instrumentable build with its actual APK,
configuration and initialization receipts. Historical `14dd2494` goldens retain
their original identity. See
[`docs/compatibility/legado-compatibility-baseline.md`](docs/compatibility/legado-compatibility-baseline.md).

## License

Licensed under either of [Apache License, Version 2.0](LICENSE-APACHE) or
[MIT license](LICENSE-MIT) at your option; see
[`LICENSE`](LICENSE), and [`NOTICE`](NOTICE) for third-party components. The
vendored `packages/fjs` keeps its own MIT license.
