# PR #5 remediation, fourth Fix Round (2026-12-26)

- **Branch:** `refactor/deepen-placement-async`, PR https://github.com/peterstorm/lookout.nvim/pull/5, base `feat/lookout-v1`. Earlier rounds: `2026-12-26-pr-remediation.md`, `-2.md`, `-3.md`.
- **Reviewed commit:** `151fcfd`, the third round's fixes.
- **Scope:** the files under `lua/` that PR #5 changes, as three slices of kind `code`.
- **Review runs:** `.claude/reviews/review-and-fix-runs/pr5-last-A`, `pr5-last-B`, `pr5-last-C`. Roster per slice: code-reviewer, silent-failure-hunter, architecture-tech-lead.
- **Engine counts (inspect):** 4 surviving criticals, 0 refuted, 36 advisories. All 4 criticals are attributed `earlier`: no fix of the earlier rounds wrote them.
- **Convergence:** A and C `continue` (a critical survives), B `stop-noise-floor`; advisory default `deferred`.
- **Policy publications (round: later, after the third round's):** `pr5-last-A-disp` `8fd2b44f…`, `pr5-last-B-disp` `17a6daf0…`, `pr5-last-C-disp` `785fb9e9…`. All 36 advisories deferred.
- **The user asked for this round:** fix the four, then review the files the fixes touch.

## Surviving criticals (DECLARED: all `repaired`)

| Run · Finding | Defect | Repair group and invariant |
| --- | --- | --- |
| A `code-reviewer-1` | two worktrees' review tabs show one object buffer, and each Session's key port overwrites or removes the other's maps | `group.shared-keys`: a buffer's maps have one table of claims for all ports, and a press runs for the tab it is made in |
| A `architecture-tech-lead-1` | PR refs are named by number only, though worktrees may choose different GitHub repositories | `group.repo-refs`: a PR's refs and holds name its repository, and a Session acts only on its own repository's |
| A `code-reviewer-2` | a clean private checkout is removed though only its detached HEAD holds the user's commits | `group.checkout-commits`: removing a private checkout loses no uncommitted change and no commit |
| C `code-reviewer-1` | the pane's marks stay in the user's file once the review closes | `group.pane-leaves`: a buffer no pane shows carries nothing of the pane |

Checks: `project:repair-regression`, which each landing extends with the specs holding its cases. Historical RED: the new cases were run against `lua/` at `fd5dd4b`; every group has at least one that fails there, and all pass on the fixed code.

Siblings and side effects:

- `group.shared-keys`: the Visual-mode twins of `c` and `S` had a second table in `wiring/review.lua` with the same defect. They are the port's now (`ranged`), and a user's own Visual map over one is left alone, as in Normal mode (A `architecture-tech-lead-2`).
- `group.repo-refs`: the holds of open review tabs were by number too. Refs of earlier builds are not moved: an earlier build's last-reviewed point is lost once.
- `group.checkout-commits`: a squash-merged PR's own commits are on no branch either, so `refs/lookout/checkout/<repo>/<n>` remembers the PR head a checkout stood at. A checkout whose directory is gone is made again at the user's commits.
- `group.pane-leaves`: on nightly Neovim the pane's folds and window options also came back in the next window showing the file. The pane puts the window's own back. Switching files no longer clears the marks of another tab showing the same buffer (C `code-reviewer-6` of the third round).
- **Shared state, on purpose:** `architecture.md` flags mutable shared state. The claims table and the record of what each tab shows are module state all the same: key maps and marks belong to the buffer, which Neovim shares between Sessions, and a copy per Session is what went wrong.
- `scripts/typecheck-baseline.txt` shrinks by 37: the `GitOp` alias lists one op per line now, which LuaLS reads whole.

## A blocked run

`pr5-last-C-rem` was blocked: two new cases of `tests/shell/file_pane_spec.lua` failed in the check, which runs many specs in one process. The spec kept the module it loaded first, after another spec had made lookout load again. It asks for the module in each case now, and `pr5-last-C-rem2` installed the repair. The plugin's code did not change between the two.

## Deferred advisories

A `architecture-tech-lead-2` went with `group.shared-keys`. The rest is offered to the user as one issue. The full texts are in each run's `result.json`.

### `pr5-last-A`

- `code-reviewer-3` lua/lookout/init.lua:703 A second setup with a different config rebuilds everything while review tabs are still open. Their TabClosed handling is cleared with the augroup, and the new registry's share holds none of their pins.
- `code-reviewer-4` lua/lookout/init.lua:319 The loop that answers callers waiting on for_dir calls each one unprotected, so one handler that raises drops every later queued :Review or chosen() callback.
- `silent-failure-hunter-1` lua/lookout/orchestrator/checkouts.lua:141 Checkouts calls async.answering without a log, so a defect in create, cleanup_closed or release never reaches the Session's log (:Lookout log).
- `silent-failure-hunter-2` lua/lookout/init.lua:281 A commondir file whose first line is blank resolves to the git directory itself and is reported as `found`, so nothing is logged.
- `silent-failure-hunter-3` lua/lookout/init.lua:404 The review parts are cached before their subscribers run, so if one subscriber raises, later calls return the parts without running that subscriber or the ones after it.
- `silent-failure-hunter-4` lua/lookout/orchestrator/object_store.lua:547 When the refetch fails for a reason other than a ref lock, such as authentication or the network, the caller is answered object_missing and the fetch's cause goes only to the log.
- `architecture-tech-lead-2` lua/lookout/wiring/review.lua:167 with_twins keeps a second per-buffer claim and map registry beside shell/review_keys, and the two already disagree: the twin sets its Visual-mode map without checking for a user's own buffer-local map, which review_keys leaves alo
- `architecture-tech-lead-3` lua/lookout/init.lua:247 The composition root holds a deep module of its own: on-disk git directory discovery, the per-worktree Session registry, the RepoShare keying and the settle queue. They are testable only through setup.
- `architecture-tech-lead-4` lua/lookout/core/threads.lua:190 shown_threads recovers which threads a float shows by re-rendering candidates and matching the float's text, and its separator is defined here and again as a literal in shell/thread_view.
- `architecture-tech-lead-5` lua/lookout/orchestrator/checkouts.lua:219 The rule for which PRs are known open is split: wiring/review derives the open set and passes it to cleanup_closed, while release derives it itself from the Session, and object_store has a third copy of the set builder.

### `pr5-last-B`

- `code-reviewer-1` lua/lookout/orchestrator/comments.lua:354 `read_threads` stores whatever `gh.threads` answers with no ordering guard, so a read started before a reply or resolve toggle, or before a later reload, can answer afterwards and overwrite the newer thread state. A posted reply t
- `code-reviewer-2` lua/lookout/orchestrator/comments.lua:712 A `drafts_changed` claim is always reported as another session having changed the drafts, but this session's own unsaved edit produces it too. After a failed save, the plan and record carry the in-memory draft revision while the c
- `code-reviewer-3` lua/lookout/core/submit.lua:409 `submit.match` can take an earlier, different review for an unmatched submission. Two reviews with the same event, commit, body (for example empty) and inline count, submitted within the 5 minute skew, are indistinguishable even w
- `silent-failure-hunter-1` lua/lookout/orchestrator/comments.lua:710 A draft whose save failed makes the next submission report that another session changed the drafts, which hides the real cause. ReviewState keeps the unsaved revision in memory. The claim checks the file on disk, so it answers dra
- `silent-failure-hunter-2` lua/lookout/orchestrator/comments.lua:676 If the tab closes while addPullRequestReview is in flight, a rejection or an unknown outcome is neither said nor written to the log. The await has no late-answer handler, so the flow ends before the reject or lose branches, includ
- `silent-failure-hunter-3` lua/lookout/orchestrator/comments.lua:252 If the tab closes while a draft or note save is still waiting, a failed save is never reported. apply awaits in a view flow on the tab's token, so report(r.error) does not run, and the unsaved text goes with the tab.
- `silent-failure-hunter-4` lua/lookout/core/gh_parse.lua:719 Thread comments beyond the first 100, and threads or comments that fail to parse, are reported only in the dropped list, which goes to the log. The panel and thread view then show the result as if it were complete.
- `silent-failure-hunter-5` lua/lookout/core/gh_parse.lua:804 A review node that fails to parse is dropped from the my_reviews answer, and the answer still succeeds. Reconciliation then cannot tell an unreadable review from one that was never posted, and past the settle window it sends the r
- `architecture-tech-lead-1` lua/lookout/orchestrator/comments.lua:206 Comments is one orchestrator of about 1170 lines that owns several separable jobs: LC-1 submission, thread actions, composing drafts and notes, signs, and note copying. They share one per-tab record and one constructor closure.
- `architecture-tech-lead-2` lua/lookout/orchestrator/comments.lua:725 A submission is planned from ReviewState's held document, which can contain edits whose save failed, but the claim is checked against the stored file. With such an unsaved draft, confirm answers drafts_changed and tells the user a
- `architecture-tech-lead-3` lua/lookout/core/submit.lua:538 A replacement submission is planned under the recorded login, while the send uses whichever account gh is authenticated as at that moment. Nothing checks that the two are the same.
- `architecture-tech-lead-4` lua/lookout/core/gh_parse.lua:385 requests_viewer reads node.viewerLatestReviewRequest, but the LookoutOpenPrs query in core/gh_query.lua never asks for that field, so the branch cannot fire on an answer to that query.
- `architecture-tech-lead-5` lua/lookout/orchestrator/comments.lua:79 ReviewDoc has no read interface for live items, so tombstone filtering is written out again in comments.lua (live_values, live_value, live_record) and in several core modules.
- `architecture-tech-lead-6` lua/lookout/orchestrator/comments.lua:124 The pure thread transforms (find by id, replace one thread, append a posted reply, set resolved) live in the Comments shell instead of core/threads.

### `pr5-last-C`

- `code-reviewer-2` lua/lookout/orchestrator/review.lua:1455 In a branch review, gx in a real file builds a blob URL at HEAD using the working-tree cursor line, because the span has no head and so the line is never translated.
- `code-reviewer-3` lua/lookout/orchestrator/review.lua:1835 Editing a renamed file in a branch review replaces its rename diff with a whole-file addition, so its panel counts and expanded diff change to every line added.
- `code-reviewer-4` lua/lookout/orchestrator/review.lua:1811 Two branch_changed flows for one file have no claim ordering them, so an earlier edit whose hash-object finishes last overwrites the newer content, diff and blob.
- `silent-failure-hunter-1` lua/lookout/orchestrator/review.lua:1273 record() discards the answer of reviewed:record after it has already marked the head as recorded. A lost compare-and-swap ({moved=false}) therefore leaves the reviewed ref unmoved with no message and no retry in that tab. One path
- `silent-failure-hunter-2` lua/lookout/orchestrator/review.lua:1301 On a working-tree span (a full branch review), gF hands the path to view.goto_worktree without checking that the file still exists. The wired adapter runs tabedit, so a file deleted or moved on disk after the review loaded opens a
- `architecture-tech-lead-1` lua/lookout/orchestrator/review.lua:1804 `branch_changed` has no later-wins claim. Loads of the target, a view and a pane file each take one from `lookout.review.Claims`, but two edit flows for the same path apply in the order their reads finish. An older flow finishing 
- `architecture-tech-lead-2` lua/lookout/orchestrator/review.lua:272 Rules that decide only from data are still local functions of the orchestrator, against ADR-0030. They include `changed_since`, `entries_of`, `with_threads`, `next_stop`, `to_next_change`, `viewer_of`, `pick_entry`, `tip_of`, `tar
- `architecture-tech-lead-3` lua/lookout/orchestrator/review.lua:623 `with_checkout` interleaves its git reads with the checkout-mode rule: private versus user checkout, branch-name match, divergence counts, and the snapshot fallback for a cross-repository PR that is missing PR commits.
- `architecture-tech-lead-4` lua/lookout/orchestrator/review.lua:137 `lookout.review.Span` is a product of optional `head` and optional `root`, with the either-or rule kept only in comments. The type is declared in the orchestrator although `core/placement_span` consumes it.
- `architecture-tech-lead-5` lua/lookout/orchestrator/review.lua:167 `lookout.review.Tab` keeps the loaded target as independent optional fields (`full`, `full_files`, `span`, `diffs`, `commits`) beside a separate `listing` tag. A tab can therefore be `reading` or `unreadable` while still holding t
- `architecture-tech-lead-6` lua/lookout/orchestrator/review.lua:807 The reading of a span's files (`loaded_lines`, `base_lines`, `hash_now`, `worktree_files`, `read_files`) is a self-contained subsystem inside the 1915-line review orchestrator, sharing its closure with tab state, drawing, key effe
- `architecture-tech-lead-7` lua/lookout/shell/file_pane.lua:190 `base_hunks` is a pure line-mapping rule in a shell module. It rebuilds each change's deleted and added counts from `InlineRender.virt_lines` and `added`, although `core/inline.render` had those changes directly from `drift.change

## Validation

The whole suite on the installed Neovim and on 0.10.4, a second seed, the latency specs, the type check against the recorded baseline, `helper change-check --base HEAD --fix` per landing, CI, and a review of the `lua/` files this round touches.
