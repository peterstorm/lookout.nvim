# ADR-0025: Target resolution and the reviewed head live outside review.lua

## Status
Accepted (2026-12-14). Text corrected 2026-12-24: the runtime makes the stale check (ADR-0028), and note relocation moved to `core/placement.lua` (ADR-0031).

## Context
The review tab (CT-5) is lookout's largest feature. A first design gave `orchestrator/review.lua` six concerns: resolving what to review (open, merged and closed PRs, a commit, a catch-up, a branch review, the `:Review` default), reading and moving the last-reviewed head (ADR-0020), a branch review's live diff and note relocation (FR-064), the interdiff (FR-063), the tab with its views and layout, and every key's rule. That came to 10 ports, about 25 methods and 8 matrix rows.

Three problems follow. Every fake world for a review test had to provide all 10 ports, even to test one PR resolution. The key rules (when `<Space>` records the head, when narrowing is legal, which files an interdiff covers, where `gF` lands) could only be tested by driving the tab against fakes. And Phase 5 (PR targets, the reviewed head) and Phase 7 (commits, catch-ups, branches, interdiff) would both edit the same file, so their Waves would run one after the other.

## Options Considered

1. **One `review.lua` owning all six concerns**
   - Pros: One file to read. No seams between resolution, the tab and the keys.
   - Cons: Large fakes for every test. Key rules testable only through the shell. Phases 5 and 7 serialize on one file.

2. **One orchestrator per target kind**
   - Pros: Each kind's resolution and quirks stay together.
   - Cons: The tab, panel, file pane and keys are shared by all kinds, so each orchestrator would copy them or reach into a shared base. The default target crosses kinds (it picks a PR, a catch-up or a branch), so it fits none of them.

3. **Split only the tests**
   - Pros: No change to the code's shape.
   - Cons: The fakes stay as large and the Waves still serialize. It hides the problem instead of fixing it.

4. **Key handlers decide in the shell**
   - Pros: Each handler reads like what it does.
   - Cons: The rules stay entangled with buffer and window calls and are testable only with fakes. Each later phase adds shell code rather than a pure case.

5. **Collaborators behind narrow interfaces, a pure `decide`, and Review as the effect executor (chosen)**
   - Pros: Each collaborator hides real work behind one or two methods and is tested on small fakes, without a tab. Key rules are a pure function. Phases 5 and 7 edit different files.
   - Cons: More modules and a wider `ReviewDeps`. The effect set is one more closed type to keep in step with `decide`.

## Decision
**Target resolution, the reviewed head, branch-review relocation and the interdiff are Review's collaborators. Review keeps the tab and runs the effects a pure `review_core.decide` returns.**

- **Targets** (`lua/lookout/orchestrator/targets.lua`, `Targets.new(objects, TargetsPorts)`): `targets:resolve(request, cb)` is total over `lookout.TargetRequest` (`default | pr | commit | since`, `types/target.lua`); a request outside it is a caller defect and raises. Commands that open nothing (`pick`, `worktree`, `refresh`, `close`, `done`, `invalid`) are `ReviewCommand` variants handled by `wiring/review.lua`, so they never reach `resolve`.
  - A PR runs `gh.pr`, then `core/target.of_detail`, pins the PR before `objects:fetch_pr` (and unpins when the fetch fails). A merged or closed PR also calls `objects:drop_reviewed`.
  - A commit resolves a short `RevArg` through `git.resolve_rev` before any use (ADR-0008), then reads the commit through `objects:reads`.
  - `since` hands the branch and resolved start to the injected `catch_up` (History's).
  - `default` reads `git.facts` and calls `core/target.choose_default` over `session.default_branch()` and `session.open_prs()`, which yields a PR, a catch-up, a branch review (merge base with the local default branch, files from the working-tree root) or an unborn-branch error.
  - Ports: `gh` (`pr`, `viewer`), `git: LocalGitPort`, `session`, `catch_up`, `config`, plus the ObjectStore.
- **Reviewed** (`lua/lookout/orchestrator/reviewed.lua`, ports `git: LocalGitPort`, `repo`, `background`): `read(pr, head)` answers a `ReviewedRef` (`none | at_head | behind{baseline}`), with the baseline's commit count and rebase flag read through `objects:reads(need.pr_oids(...))`. `record(pr, head, old)` is the compare-and-swap on `refs/lookout/reviewed/<repo-key>/<n>`. A lost CAS answers `{ moved = false, now }`; other failures go to `background`. Whether a tab records, once per head, is pure: `review_core.should_record` and `cas_old`.
- **BranchReview** (`lua/lookout/orchestrator/branch_review.lua`): `on_change(target, edit, doc, cb)` answers the diff from the merge base, the file at its path there, to the buffer's lines and the note relocations as `put_note` `DocChange`s, through drift (ADR-0006). Review also calls its pure `diff` when a branch review opens. The relocations come from `worktree_relocations` in `core/placement.lua` (ADR-0031).
- **Interdiff** (`lua/lookout/orchestrator/interdiff.lua`): `compute(pr, baseline, head, paths, cb)` diffs the reviewed head against the loaded head on the PR's files and passes on the baseline's `rebased` flag.
- **Review** (`lua/lookout/orchestrator/review.lua`) keeps the tab, panel, file pane, object buffers, the file list, layout, the private-worktree reopen and the effect executor. `Review.new(ReviewDeps, ReviewPorts)`. `ReviewPorts` has nine fields and no `gh` or `store`. `ReviewDeps` holds `session`, `objects`, `targets`, `reviewed`, `states` (a factory for the tab's ReviewState, ADR-0024), `placements` (a factory for its Placements, ADR-0029), `checkouts`, and optional `branch` and `interdiff`.
- **Keys** (ADR-0017): `review_core.decide(r, doc, action, ctx) -> { review, effects }` in `lua/lookout/core/review.lua` is pure. `lookout.ReviewEffect` (`types/review.lua`) is closed: `apply`, `record_reviewed`, `render`, `open_file`, `load_files`, `interdiff`, `follow_view`, `goto_worktree`, `open_url`, `panel_item`, `refresh`, `close`. `Review:dispatch` runs them in order inside one view flow, which ends at an await once the tab is closed (ADR-0028). An `apply`, `load_files` or `interdiff` that fails or is superseded ends the run, since the later effects count on it. Any other effect that fails reports its error, and the rest still run.
- **Invariant.** None of the four collaborators draws or holds a tab token. Each answers Review, whose view flows end at a stale await (`tests/matrix/stale_work_spec.lua`). `wiring/review.lua` is the only place that builds them.

## Consequences

**Positive:**
- Each collaborator has its own spec with small fakes: `tests/orchestrator/{targets,reviewed,branch_review,interdiff}_spec.lua`. Key rules are tested as values in `tests/core/review_spec.lua`, including the property that the reviewed head is tracked exactly when the target is an open PR.
- Matrix rows land on the module that owns the behaviour. `reviewed.lua` has its own rows in the git-write, background-notice and object-refetch matrices, and `branch_review` its own in the drift matrix, so none of them goes through a tab.
- Phase 7 added `branch_review.lua`, `interdiff.lua`, the remaining `RESOLVE` cases in `targets.lua` and `decide` cases, rather than new branches in Review's shell code.
- Missing objects are handled in one place: all four reads go through the ObjectStore (ADR-0022), so FR-074's single refetch covers each without its own code.

**Negative:**
- Review itself is still large (about 1900 lines, ADR-0001). The split narrowed its dependencies and moved the rules out, but the views, layout and effect running remain in one file.
- Not every key rule is in `decide`:
  - `gx` (and `<CR>` on the target's line) builds its URL in `Review:dispatch`, because `DecideCtx` carries no repository. `decide` never emits `open_url` today.
  - Repeated `<CR>` on the file already shown walks that file's changes through `to_next_change` in the shell.
  - Both rules are tested only through `tests/orchestrator/review_dispatch_spec.lua`.
- `review.lua` requires `orchestrator/branch_review` directly for its pure functions. That is one of only two orchestrator-to-orchestrator requires.
- **Departures from the plan:**
  - `TargetsPorts` has five fields. The plan named `gh`, `git` and `catch_up`. The build added `session` (`TargetsSessionPort`: `default_branch`, `open_prs`) for the default target, and `config`.
  - The interdiff method is `compute(pr, baseline, head, paths)`, not `diff(baseline.reviewed, head)`. It takes the PR for the refetch need and the paths explicitly.
  - BranchReview relocates notes only. Viewed marks get no change: a mark names a blob, so `review_core.status_of` already reports `changed` after an edit and `viewed` when the content returns.
  - `ReviewDeps.states` is a factory `(key, token) -> ReviewState` rather than one instance, and `branch` and `interdiff` are optional. `keys.register("interdiff", ...)` happens only when `interdiff` is provided.
