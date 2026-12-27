# PR #5 remediation (2026-12-26)

- **Branch:** `refactor/deepen-placement-async` (worktree `lookout.nvim-v1`), PR https://github.com/peterstorm/lookout.nvim/pull/5, base `feat/lookout-v1`.
- **Reviewed commit:** `e1351df`.
- **Scope:** the 54 files under `lua/` that PR #5 changes, as four slices. Tests and docs were not reviewed again (the user's choice). The engine compares with `main`, so it read v1's code in those files too.
- **Review runs:** `.claude/reviews/review-and-fix-runs/pr5-s01` … `pr5-s04`. Roster per slice: code-reviewer, silent-failure-hunter, architecture-tech-lead.
- **Engine counts (inspect):** 5 surviving criticals, 0 refuted, 62 advisories.
- **Policy publications:** `pr5-s01-disp` `a57bbd2c…`, `pr5-s02-disp` `fe0570b0…`, `pr5-s03-disp` `34a7d127…`, `pr5-s04-disp` `a07069c8…` (round: first). 48 accepted, 14 deferred; every reason is in the published record.
- **Known points:** the user also chose to fix the 49 open points the Loom run deferred (`.claude/state/deferred_advisories-issue-4-20261224T074252Z.md`), except any that needs a redesign.

## Surviving criticals (DECLARED: all `repaired`)

| Run · Finding | Defect | Repair group and invariant |
| --- | --- | --- |
| s02 `code-reviewer-1` | `drafts.resume` compares stored line numbers and ignores the commit they count | `group.resume-by-placement`: a draft or note is resumed only when it now stands on the requested lines |
| s02 `code-reviewer-2` | a second send posts the same reply again | `group.reply-once`: a thread has at most one reply in flight |
| s03 `silent-failure-hunter-1` | a failed load leaves the new view's name over the old files | `group.view-after-load`: the view changes only together with the files read for it |
| s03 `silent-failure-hunter-2` | `:Review` treats unread PRs as no PRs, silently | `group.default-target-says`: a default target chosen without the open PRs is said to be |
| s04 `code-reviewer-1` | relay names a private checkout's file by a path that means the main checkout's | `group.relay-real-path`: a reference names the file under review |

Checks: `project:repair-regression` (added to `.loom/verification-manifest.json`), which runs the specs holding each repair's regression case. Historical RED: each case is run against the unrepaired code first and must fail there.

Siblings: the note path shares `group.resume-by-placement`'s rule (`notes.resume`); the resolve toggle shares `group.reply-once`; narrow, widen and interdiff all go through `with_view`; relay's basket and its keys share `display_path`. No other sibling was identified.

One remediation takes one source run, so the fixes land as three cumulative commits, each gated and repair-checked on its own bytes: (1) packages gh, objects and store, source `pr5-s04` (and `pr5-s01`'s advisories); (2) package comments, source `pr5-s02`; (3) package review with the coordinator's docs and CI work, source `pr5-s03`.

## CI failure on Neovim 0.10.4 (found while reviewing)

Not a Finding. Two causes, both reproduced with the 0.10.4 release: `vim.uv.walk` in two matrix specs crashes on Neovim's own handles (the shipped plugin never calls it), replaced by `world.settle`; and 0.10.4's `vim.version.parse` accepts a leading zero, now refused in `core/git_parse.version`.

## Rules for every package

- Read first: `~/dev/claude-plugins/loom/rules/architecture.md`, the `deepen` and `distill` SKILL.md (all in full; the rules gate checks), `CONTEXT.md`, and the ADRs a change touches (`docs/adr/`). State a `LOOM:` line before the first edit.
- Each defect gets a test that fails on the old code. Run it red first and note the failure.
- Pure rules go in `lua/lookout/core/` with plain-table tests (ADR-0030). Core files call no `vim.api`, `vim.uv`, `vim.version`, `vim.fn` (tests/core/purity_spec.lua).
- LuaCATS types are the contract: change `lua/lookout/types/*` with the code. No undeclared type names (tests/architecture).
- Update the module's header comment and `doc/lookout.txt` when behaviour changes. ADR text is the coordinator's: report what an ADR now says wrongly instead of editing it, except where a package names the ADR.
- Work must run on Neovim 0.10.4: `/tmp/claude-1000/s/061496545416/scratchpad/nvim0104/nvim-linux-x86_64/bin/nvim`.
- Tests: `TMPDIR=<your own dir under /dev/shm> nvim -l tests/run.lua <spec files>`; run only the specs your change can affect, in parallel where independent, at most 3 processes at once. The whole suite is the coordinator's.
- Never commit to, push, stash in, or edit another worktree. Commit your own work on your own branch.
- A point that turns out to need an interface redesign or a new stored format: leave it, and report why.

### Decision shared by several packages: who shows `object_missing`

The ObjectStore's notice is once per kind per session, so a later key press could end in silence (NFR-022). From now on the ObjectStore only logs a missing object it answers to a read. Whoever asked shows it: a user action at ERROR every time (`report` in `orchestrator/comments.lua`, `orchestrator/review.lua`, `wiring/history.lua`), background work through `background`. Package **objects** makes this change everywhere, including those three `report` functions and `tests/matrix/{object_refetch,background_notice}_spec.lua`; the others leave `report` alone.

## Packages

### gh — `shell/gh.lua`, `core/gh_mutation.lua`, `core/gh_parse.lua`, `core/gh_query.lua`, their specs and fixtures

1. s01 code-reviewer-1, silent-failure-hunter-1: an error with no `type` whose message starts "Something went wrong" is undecided; other untyped errors stay refusals.
2. s01 code-reviewer-2, silent-failure-hunter-2, architecture-tech-lead-1, -2; T2:silent-failure-hunter-1; T47:silent-failure-hunter-1, comment-analyzer-1, type-design-analyzer-1, pr-test-analyzer-1: one pure function in `core/gh_mutation` decides what a thread mutation answers from its ending (answered, refused, not done, unknown). An unknown outcome always carries the may-have-posted note, whatever else the errors hold. A defect in the nested flow is told by a distinct value, not by the shape of an error.
3. s01 silent-failure-hunter-3; T2:silent-failure-hunter-2: `submit_review` answers the classified error (logged out, network) instead of a bare `submit_unknown`; the caller already treats every error but `submit_rejected` as unknown and names the cause. A timeout stays `submit_unknown`.
4. s01 architecture-tech-lead-5: one ThreadComment parser in `gh_parse`; `posted_comment` adds only "the author is a user".
5. T2:type-design-analyzer-4: `posted_review` answers nil for a non-PENDING state without a readable `submitted_at`.
6. gh output over its size limit after a mutation ran also carries the may-have-posted note.
7. For s03 code-reviewer-7: add `isCrossRepository` to both PR queries and `cross_repository: boolean` to `PrSummary` and `PrCore` (parsed strictly, fixtures updated, the header of `types/{overlay,target}.lua` that lists the JSON fields too). Package review reads it.

### objects — `orchestrator/{object_store,checkouts,session,hunk_cache,reviewed,overlay}.lua`, `async.lua`, `core/git_parse.lua`, `shell/git.lua`, `core/notice.lua`, `wiring/overlay*`, the `report` functions above, their specs

1. The `object_missing` decision above (s02 silent-failure-hunter-1, s04 silent-failure-hunter-1).
2. Reads that miss the same object share one refetch even when the first refetch ended before the second read missed: a read that started before a fetch of the same specs ended takes that fetch's answer. `tests/matrix/object_refetch_spec.lua` "row: orchestrator/reviewed.lua read" fails under load today for this reason; add a deterministic case.
3. s01 code-reviewer-3: `parse_worktrees` reads `prunable`; `create` removes the stale entry and adds the checkout again; `cleanup_closed` and `release` do not ask `is_clean` of a missing directory.
4. s01 architecture-tech-lead-4: `prune` asks the retention rule again before each delete.
5. s04 silent-failure-hunter-3: a guessed default branch is logged and noticed once through `background`.
6. s04 silent-failure-hunter-4: overlay hunks that could not be read, with nothing kept, go to `background` as well as the log.
7. T46: all of its points (code-reviewer-1 double report of a raised fetch; type-design-analyzer-1 `sync_shown` carried by the answer; type-design-analyzer-2 Session's choice as one union; pr-test-analyzer-1; comment-analyzer-1..3).
8. T27:type-design-analyzer-1, -2: `all` cannot see a trailing nil in Lua, so its header says so and the callers' port lists are checked where they are built; `dispose` is checked at the call.
9. T1:comment-analyzer-6, -7; T47:pr-test-analyzer-2, comment-analyzer-2 (`tests/orchestrator/targets_spec.lua`).

### comments — `orchestrator/comments.lua`, `core/{drafts,notes,placement}.lua`, `shell/{composer,thread_view,submit_view}*`, `types/{comments,submit}.lua`, their specs

1. **Critical `group.resume-by-placement`** (s02 code-reviewer-1, architecture-tech-lead-4): `resume` takes the tab's placed items. A line draft or note is resumed when its current placement (anchored or drifted) is exactly the requested range on the same path and side; an outdated one is never resumed by a line request. File drafts and notes as today. The resumed draft keeps its own commit and snapshot.
2. **Critical `group.reply-once`** (s02 code-reviewer-2): the tab holds the threads with a reply in flight; a further send for one posts nothing and says it is still being sent. Cleared on every ending, a defect included. The same for a resolve toggle.
3. s02 code-reviewer-3: a late answer updates the thread view only while it still shows that thread; it opens nothing, and text typed after the send is kept. Refused text is still stored.
4. s02 code-reviewer-4: a line comment on the base side of a branch review is refused with a message, as `S` is.
5. s02 code-reviewer-5: saving a note reads the live note by id and changes only its body (the captured one when it is gone).
6. s02 code-reviewer-6 and the invalid window id in `shell/composer.lua:125`: the window is checked after the await; when it is gone, say so.
7. s02 code-reviewer-7, architecture-tech-lead-1, -2: `on_file`, `resume_note`, `start_note`, `as_draft` and the note copy's rebase move to core as pure functions with their own specs.
8. s02 silent-failure-hunter-2: the tab keeps the typed review body until the review is posted; the submit view opens with it.
9. s02 silent-failure-hunter-3..5; T45: all of its points: a lost claim is told by its outcome kind first; every ending of `s` says one line; a review GitHub accepted but whose record could not be settled says that it was posted and that `s` finishes it.
10. s02 architecture-tech-lead-3: `core/placement.lua`'s header names both writers of a stored range.
11. The three `without_disk_flush` copies in `tests/acceptance/{comments,submit,safety}_spec.lua` become one support function.

### review — `orchestrator/{review,branch_review}.lua`, `core/{review,target,inline}.lua`, `shell/file_pane.lua`, `types/{review,target}.lua`, `wiring/review.lua`, their specs

1. **Critical `group.view-after-load`** (s03 silent-failure-hunter-1, code-reviewer-5, architecture-tech-lead-1): `decide` no longer changes `view` for a narrow, widen or interdiff; its effect carries the wanted view, and a core transition applies view, files and diffs together once they are read. A failed load leaves everything as it was, and the same key tries again.
2. **Critical `group.default-target-says`** (s03 silent-failure-hunter-2): with no good index, a bare `:Review` refreshes manually. If the PRs still cannot be read, it opens the branch review or catch-up (it must work offline) and says in one WARN line that the open PRs could not be read, why, and that `:Review <number>` opens one. No line when the Session has no GitHub index at all.
3. s03 code-reviewer-1: in a narrowed or interdiff view, marks and status use the file's blob at the reviewed head.
4. s03 code-reviewer-2: a binary file of a branch review is hashed from disk.
5. s03 code-reviewer-3, silent-failure-hunter-3: `adopt` loads the target again when its base changed or its files could not be read.
6. s03 code-reviewer-4: `adopt` takes the fresh description.
7. s03 code-reviewer-6: a pure `inline` function translates a render from the head's lines to the real file's through drift; marks on lines the real file changed are dropped.
8. s03 code-reviewer-7: for a `cross_repository` PR, a matching branch name counts only when the checkout holds the PR's head (`choose_default`: HEAD is its head; `with_checkout`: the PR has no commit the checkout lacks). Package gh adds the field.
9. s03 silent-failure-hunter-4: a failed `vim.ui.open` is said with the URL.
10. s03 silent-failure-hunter-5: a private checkout git does not list, or lists without a HEAD, is an error.
11. s03 silent-failure-hunter-6; T7:silent-failure-hunter-1; T44:silent-failure-hunter-1: a failed merge-base read means "absent" only when git says the path is absent there; any other failure is reported.
12. s03 architecture-tech-lead-5: one core rule turns buffer lines into file content, the empty file included.
13. T44: silent-failure-hunter-2 (a failed `<Space>` save records nothing and moves nowhere), pr-test-analyzer-1, -2, type-design-analyzer-1, -2, comment-analyzer-1..3. T7: pr-test-analyzer-5, comment-analyzer-4. T4: type-design-analyzer-1 (`side_commits` as a union), comment-analyzer-4.
14. `R` while a review is still loading: an older load that ends last changes nothing.
15. `lookout.FileStatus` is used but not declared.

### store — `core/{history,relay_item,threads}.lua`, `orchestrator/history.lua`, `wiring/{history,integrations}.lua`, `shell/{store,relay,fugitive}.lua`, `types/{relay,history,store}.lua`, their specs

1. **Critical `group.relay-real-path`** (s04 code-reviewer-1): a file reference names the file under the review's root: relative to Neovim's cwd when under it, absolute otherwise. The context line keeps the repository path. CT-12 in `types/relay.lua` and the acceptance test say so.
2. s04 code-reviewer-2: a modified buffer is sent as text.
3. s04 code-reviewer-3: only the common directory and its `worktrees/` count as this repository in `foreign_blame`.
4. s04 code-reviewer-4: a catch-up reads at most 8 commits at a time.
5. s04 code-reviewer-6, architecture-tech-lead-2: a base-side selection's origin names the commit the pane shows.
6. s04 silent-failure-hunter-2: only the zero id is "not committed yet"; a blank boundary hash or an unreadable line is a failed blame naming the line.
7. s04 silent-failure-hunter-5: a dropped draft or note is said once per file, with the file's path so it can be copied before the next write. Updates ADR-0026.
8. s04 architecture-tech-lead-3: a commit's stored PR lists are joined by PR number, the newer answer winning; one core rule, used by the adapter and the test fake.
9. T4: type-design-analyzer-2 (`thread_at` answers nil for an empty list), comment-analyzer-1..3.

### Coordinator

The CI fixes above; a type-check job in CI (spec-check AS-014); T14:code-reviewer-1 (`core.fsync = none` in the test world, recorded in the plan it belongs to); one wording for ages (`review.lua`, `overlay.lua`); `docs/plans/2026-12-11-lookout-design.md` line 87; spec AS-020 and the Span glossary; every ADR a package reports; the verification check; merging, the whole suite, the change gate, one remediation and commit per source run, and the Fix Review.

## Deferred: needs the user's decision

One deepen pass: `async.answering` that answers from the flow's return value (s01 architecture-tech-lead-3); the submission driver out of Comments (s02 -5); `place_drafts` (s02 -6); the review tab's loaded state as one union, a core file list, keys decided wholly in core, the read side and `Span` out of `review.lua`, the pin as a lease, the Visual-mode twins, the Session registry (s03 -2, -3, -4, -6, -7, -8, -9, -10); the overlay's rules in core and the relay diff cache out of wiring (s04 -1, -4). Separately, a rev history in the stored review file, so an edit another session made twice is not reported as "replaced" (s04 code-reviewer-5).

## Validation

Per package its own specs, on the installed Neovim and on 0.10.4; then the whole suite twice (default seed; second seed with 300 cases), the latency check, the type check against the recorded baseline, `helper change-check --base HEAD --fix`, and CI.

The first stage 1 gate failed 84 cases for one reason: it tests in a fresh worktree, which has no `tests/deps`. `scripts/loom-test.ts` now fetches the pinned plugins there before a run.

The gate's fix proof does not take Lua for implementation source, so it was "not owed" for the Lua changes. In its place every `group.*` case was run by hand against `lua/` at `e1351df`: at least one case of each of the five groups fails there, and all pass on the fixed code.

Added while merging: relay's origin for a view narrowed to the PR's own head names that view's base (`PaneFile.base`), and `core/time.ago` replaces three copies of the age wording.
