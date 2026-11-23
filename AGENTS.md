## Agent skills

- Issues, specs and the migration map live on GitHub; use `gh`. For ticket operations see `docs/agents/issue-tracker.md` and `docs/agents/triage-labels.md`.
- For domain terminology and ADRs see `docs/agents/domain.md`.

<!-- agents-md-author:begin wayfinder-migration -->

## Wayfinder migration

- Read the map issue labelled `wayfinder:map` before starting a slice or changing a ticket; open, unblocked, unassigned children are the frontier. Reuse approved specs and acceptance; return scope or behavior changes to the operator.
- Load only the relevant contracts in `docs/compatibility/`. The private `liber-archive` repository holds retired harnesses, WebView evidence and pre-split history.
- Bind executed evidence to its branch, commit, manifest and source hashes. Unmerged evidence stays branch-scoped; changed shared adapters invalidate their affected platform rows.
- Phase gates constrain completion claims, not independent work. Keep `not-run`, coverage gaps and policy differences explicit; a closed ticket or green build does not establish aggregate compatibility.

<!-- agents-md-author:end wayfinder-migration -->

<!-- agents-md-author:begin branch-and-worktree-lifecycle -->

## Branch and worktree lifecycle

- `master` is the only long-lived branch. `archive-master` is the local pre-split pointer and is never pushed.
- Ticket investigations use short-lived `prototype/<ticket>` or `wayfinder/<ticket>` branches, usually at `../liber-<ticket>`. The controller owns the main checkout and serial integration; concurrent writers use separate worktrees.
- Before retiring a ticket branch, record findings in its issue, ADR or contract and preserve unique commits in private `liber-archive` as `archived/<branch>`. Then remove its worktree and local branch under the global cleanup rules.

<!-- agents-md-author:end branch-and-worktree-lifecycle -->

<!-- agents-md-author:begin lane-dispatch -->

## Spec execution

- Scope runs to an approved spec or deliverable slice; record the starting SHA and acceptance. Use existing tickets and contracts rather than creating parallel plans. Decision tickets stay interactive with the operator, not autonomous implementation lanes.
- Use `router/auto` for the controller and explicitly pass `model: "router/auto"` for new children, including workflow children. `.pi/settings.json` sets project defaults. Let the router choose physical models and thinking levels; record actual runtime identity, preserve it on resume, and report routing failures instead of silently pinning a replacement. In an existing controller session, select `router/auto` with `/model`.
- Use `pi-subagents` and `subagent-delegation` for independent lanes; dependent multi-step delegation uses one async workflow. The controller checks raw diffs and integrates verified slices incrementally with `--no-ff`. Give children explicit timeouts and checkpoints; implementation lanes receive three hours. Implementers commit locally and return actual checks and residuals; publication and ticket changes belong to the controller.
- During development, run the affected module's tests and checks; reuse passing evidence while its tested code and dependencies remain unchanged. Dart/Flutter work follows `flutter-dart-mcp`'s project MCP/CLI split. Before batch publication, verify the integrated tree using `docs/compatibility/delivery-phases.md`'s matrix and claim gate.
- Co-locate product regressions in the owning `test/*_test.dart`, asserting observable behavior. Keep oracle scripts focused on capture/comparison of `golden.json`; do not add capture/comparator meta-tests or private-APK dependencies to repository tests.
- Ordinary local changes need controller diff review and relevant checks, not automatic dual reviews. Changes to core state, persistence, concurrency or protocol boundaries need one fresh independent review covering correctness and contract compliance. Honor explicitly requested reviews; otherwise limit repair/re-review to one round for real product bugs or contract violations, excluding `tool/` defensive expansion. The controller reproduces headline acceptance results.
- Before accepting a runnable product batch, drive the changed Windows flows once through Dart MCP against scratch installation data; see `README.md` → Driving the UI. Repeat affected flows only when later changes invalidate them. Do not use the operator's keyboard or mouse, or block unrelated slices on this check.
- For an authorized publication, push the verified batch once and wait for every required platform row before closing its tickets and updating the map. Independent work may continue during CI. Use neutral ticket references in commits, not automatic closing keywords; preserve missing runtime rows in the final claims.
- Keep briefs and evidence comments short and link their artifacts. Read historical receipts only when the current acceptance or a regression requires them.

<!-- agents-md-author:end lane-dispatch -->
