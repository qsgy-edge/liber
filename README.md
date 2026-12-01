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

Early and Windows-first. What runs on `master` today:

- **Windows application** (`flutter run -d windows`) with four entries: 书源试读
  (import a Book Source JSON and read search → details → chapters → content),
  在线书架 (shelf with per-book progress and cached tables of contents),
  本地书库 (pick a folder, add TXT/Markdown books, read them), and a Legado
  backup importer with a loss report. The reader draws a chapter's images through
  the source's own session in the four `imageStyle` shapes, converts between
  Simplified and Traditional on demand (follow the system locale, or a manual or
  per-book choice, with `java.t2s`/`java.s2t` staying character-only for Book
  Sources), searches several sources at once for an exact name+author match and
  switches a book onto another source while keeping its reading position, and
  shows its own interface in four languages independently of the content's
  script. All five platforms build their app in CI; Windows and the Linux ARM64
  shell have driven evidence (#112, synthetic scratch data).
- **Source execution** for the bounded slice that the sample sources need:
  legacy and `@CSS:` selectors with `@` chains, index/exclusion/slice syntax and
  `##` replacement; a `$.`-style JSON adapter; `,{...}` request options
  (`method`, `headers`, `body`, `js`, `retry`); static, `@js:` and `<js>` header
  rules; four stages with directory and content page chaining; session cookies.
- **A synchronous JavaScript runtime** built on a vendored `fjs`/QuickJS native
  library (`packages/fjs`), with a cancellable host bridge, byte and heap caps,
  and an allowlisted host surface. See
  [`packages/fjs/LIBER.md`](packages/fjs/LIBER.md).
- **A Rust text engine** (`packages/fjs/liber_text`, same native library as the
  runtime and the HTML adapter) for local files: encoding detection (GBK, GB18030,
  Big5 — the encodings `dart:convert` cannot read), one-pass indexing into sparse
  byte ↔ code-unit anchors and chapter boundaries, bounded window reads, and the
  reader's `t2s`/`s2t` conversion, which the Book Source host surface's
  `java.t2s`/`java.s2t` share. Measured on a 500 MB TXT: 609 ms and 5.7 MB peak
  RSS, against 11.6 s for a pure-Dart pass and 2.8 s / 817 MB for the whole-file
  read it replaces. See [`tool/text_engine_prototype/`](tool/text_engine_prototype/README.md)
  and [ADR 0010](docs/adr/0010-convert-chinese-with-hanlp-tables.md).
- **Automated gates** for that slice, including frozen differentials against an
  Android-generated golden (see below).

Not covered yet, and deliberately visible rather than implied:

- Windows has the P1a/P2 and batch 13 product flows. Linux ARM64 has a launch
  smoke and shelf → reader run on synthetic scratch data (#112), not a real-library
  or WebView compatibility claim. Default startup now resolves the platform's
  application support directory, with a real-host Linux startup and reopening
  row (#120). The other P4 Tier B rows remain separately gated;
  app builds alone are not device or simulator runtime evidence.
- The frozen four-stage differential corpus, the security boundary for
  untrusted sources, and the request/JS capabilities listed in
  [`docs/compatibility/book-source-capability-matrix.md`](docs/compatibility/book-source-capability-matrix.md)
  are still open. A Book Source is only compatible when every stage it reaches
  passes the differential contract on that platform.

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
(`1.97.0` in CI) for the native library, Python 3 for the gate runner, and the
WebView2 Runtime on Windows. On Linux, the operator-run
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
`spaces/<spaceId>/data.db`) automatically. Windows keeps `%APPDATA%\Liber`.
Linux, macOS, Android and iOS use the app-specific directory returned by
Flutter's `path_provider.getApplicationSupportDirectory()` directly: Linux's
XDG data directory with the application ID, macOS's Application Support with
the bundle ID, and private application storage on Android and iOS.
`--dart-define=LIBER_WORKSPACE_ROOT=<path>` overrides this on every platform;
standalone Dart fixture tools must pass their own scratch directory on
non-Windows platforms. This installation data is separate from the folders
selected for local books.

On Linux, quit Liber and wait for its WebKit background processes to exit before
manually moving, renaming, or replacing the installation data directory or any
of its parent directories. The app's single-instance lock does not prevent these
filesystem operations. In **Migration**, you can select a Legado backup ZIP from
another folder and import it into the current space without restarting Liber.

At the first local-book import, choose a library folder on **Local library**.
Imports copy and verify TXT/Markdown files into it and keep
the external originals; files already in the library can be added directly.
Same-name different content offers update, keep both or cancel. **Change library
folder** automatically copies and verifies the managed books before switching;
old-copy deletion asks separately. If the old filesystem folder is unavailable,
selecting its new location re-associates the recorded files only when every
book's exact relative key, canonical membership and saved SHA-256 match. This
updates access paths together while keeping IDs, shelf membership, indexes and
progress. Files without a saved hash, missing files or different bytes keep the
old association; restore the original location first. Direct member admissions
also record their bytes without creating another copy.
Existing external-reference books are shown
for explicit selected-book adoption. A book a Legado backup import left without a
file — the backup carries no bytes — shows **Select this book's file** on
**Local library**: the picked TXT/Markdown file is copied into the managed library
and that same book keeps its id, groups, settings and reading progress, so
re-importing the backup finds it instead of adding a second book. A file another
book already owns is refused. See ADR 0006's #121 amendment for identity,
progress and the recorded original-association collision limitation.

`pubspec.lock` records the host each package came from. This project resolves
against the mirror `https://pub.flutter-io.cn`, and CI sets the same
`PUB_HOSTED_URL`. A `flutter pub get` in a shell without that variable rewrites
all 105 `url:` lines to another host, and the enforced get above then fails;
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
parallel (bounded by the CPU count by default; use `--workers 1` for serial
execution). It writes per-command logs and a manifest in the original row
order, with the library hash, the script hashes, and every exit code. A Dart
VM crash marker fails its row even when the process exited 0.

CI keeps the three desktop gate runs and all five app builds. The additional
Linux/macOS release build and runtime-limits harness run when `packages/fjs/`,
`tool/runtime_limits_prototype/` or `.github/workflows/ci.yml` change, on
manual runs, or when CI cannot establish the diff. A skipped harness is
recorded as `not-run` in the job summary.

To measure a set of real sources against the current implementation without
logging their headers or bodies:

```bash
dart run tool/source_triage.dart <path-to-fjs.dll> <exported-sources.json>
```

## Verification and evidence

- Goldens for the source runtime are produced by executing the frozen Legado
  baseline, never written by hand; the comparison scripts and the committed
  goldens live in `tool/`. The harnesses for those runs are in this repository;
  the WebView contract harness is in `liber-archive` because it links against
  the frozen application's classes.
- Aggregate compatibility claims must keep `not-run` rows, coverage gaps, and
  policy rejections visible. A green workflow is not a compatibility verdict.
- The delivery phases and the claim ladder live in
  [`docs/compatibility/delivery-phases.md`](docs/compatibility/delivery-phases.md):
  a phase's claim needs its own gate green and every earlier claim still holding,
  and every claim is per platform (ADR 0002/0009).
- The delivery notes in [`book_sources/README.md`](book_sources/README.md)
  record what each Windows run measured, and which rows were never executed.

### Driving the UI

The Windows app is reviewed by driving it, not by clicking on the machine's own
mouse and keyboard. Anything a widget test can express belongs in `test/`
(`flutter test test` taps the pages in-process, with no window and no input
devices); what is left over is driven on the real app. `tool/driver_main.dart`
is a debug-only entrypoint that enables the Flutter Driver extension before the
app runs, and `--dart-define=LIBER_WORKSPACE_ROOT=<path>` opens that
installation directory instead of the platform's application-data directory:

```bash
flutter run -d windows --target tool/driver_main.dart \
  --dart-define=LIBER_WORKSPACE_ROOT=C:/path/to/scratch
```

Point the scratch directory at a copy of the installation being reviewed when
the review needs real data. Nothing in a driven run reads or writes the
operator's own library, and no input reaches the operator's devices.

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

Four things the driver cannot reach, and who does them instead: a Windows
folder dialog (`选择书库目录` / `更改书库目录`) and native file dialogs
(the trial page's `选择书源 JSON` opens one, so the operator picks the file,
or the scratch store's root/file/source rows are seeded and the page is entered
with that selection), a caret position (`保存位置` writes the
cursor's offset, which the driver does not move), and any judgement about how
the screen looks.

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
