## Agent skills

- Issues, specs and the migration map live on GitHub; use `gh`. For ticket operations see `docs/agents/issue-tracker.md` and `docs/agents/triage-labels.md`.
- For domain terminology and ADRs see `docs/agents/domain.md`.

<!-- agents-md-author:begin wayfinder-migration -->

## Wayfinder migration

- Choose new work from the `wayfinder:map` issue's open, unblocked, unassigned children whose required host, device or provider execution conditions are active; treat unmet environment prerequisites as paused. Resume approved work from its ticket, applicable decisions and latest relevant receipt. Consult the map again when the route, dependencies or platform priorities are in question.
- Load only the relevant contracts in `docs/compatibility/`. The private `liber-archive` repository holds retired harnesses, WebView evidence and pre-split history.
- Bind executed evidence to its branch, commit, manifest and source hashes. Unmerged evidence stays branch-scoped; changed shared adapters invalidate their affected platform rows.
- A missing host, native approval or runtime row blocks the claim that needs it. Deliver independent work; keep `not-run`, coverage gaps and policy differences explicit.

<!-- agents-md-author:end wayfinder-migration -->

<!-- agents-md-author:begin branch-and-worktree-lifecycle -->

## Branch and worktree lifecycle

- `master` is the only long-lived branch. `archive-master` is the local pre-split pointer and is never pushed.
- Ticket investigations use short-lived `prototype/<ticket>` or `wayfinder/<ticket>` branches, usually at `../liber-<ticket>`. The controller owns the main checkout and serial integration; concurrent writers use separate worktrees.
- Before retiring a ticket branch, record findings in its issue, ADR or contract and preserve unique commits in private `liber-archive` as `archived/<branch>`. Once preserved, remove its worktree and retire the local branch under the global cleanup rules; if deleting an isolated residual worktree directory fails, track cleanup separately without blocking dependent work.

<!-- agents-md-author:end branch-and-worktree-lifecycle -->

<!-- agents-md-author:begin lane-dispatch -->

## Spec execution

- Record the starting SHA against the approved ticket's acceptance. Resume there without a new spec, ticket or handoff. Changes to agreed scope, behavior or dependencies go to the operator.
- Use `router/auto` for the controller and explicitly for new children. Record actual routing, preserve it on resume and report routing failures.
- Handle bounded single-writer changes directly. Delegate independently verifiable work when isolation or parallelism helps (`pi-subagents`, `subagent-delegation`); use one workflow for dependent delegated steps. Set child timeouts and checkpoints (three hours for implementation). The controller reviews raw diffs, integrates verified lanes with `--no-ff`, and owns publication and ticket changes.
- During development run affected checks; reuse receipts while their tested inputs, dependencies and runtime still match. Use `flutter-dart-mcp`'s project MCP/CLI split. Apply the integrated matrix and claim gate in `docs/compatibility/delivery-phases.md` before batch publication.
- Co-locate product regressions in the owning `test/*_test.dart`, asserting observable behavior. Keep oracle scripts focused on capture/comparison of `golden.json`; do not add capture/comparator meta-tests or private-APK dependencies to repository tests.
- Ordinary local changes need controller diff review and relevant checks, not automatic dual reviews. Changes to core state, persistence, concurrency, native or protocol boundaries need one fresh independent review covering correctness and contract compliance. Honor explicitly requested reviews; otherwise limit routine repair/re-review to one round for real product bugs or contract violations, excluding `tool/` defensive expansion; substantive defects remaining after that round still block acceptance rather than passing by round limit. The controller reproduces headline acceptance results.
- Default to automated acceptance. For UI and native dialogs follow `README.md` → Driving the UI; ask the operator only for the step tools cannot complete. Before accepting a runnable product batch, drive changed Windows flows once through Dart MCP against scratch installation data. Repeat only invalidated flows; do not block unrelated slices.
- For an authorized publication, push once and wait for required platform rows before closing. Co-verified tickets share one valid integrated-SHA receipt; child tickets close on their own approved scope and acceptance once the parent Spec's closure clause keeps unexecuted platform rows on the parent matrix, and parent Specs close on all required rows for their declared platforms. Keep the result and evidence link on the owning ticket; update the map by reference when the route, decision or aggregate claim changes. Use neutral ticket references in commits.

<!-- agents-md-author:end lane-dispatch -->
