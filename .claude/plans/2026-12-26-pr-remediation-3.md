# PR #5 remediation, third Fix Round (2026-12-26)

- **Branch:** `refactor/deepen-placement-async`, PR https://github.com/peterstorm/lookout.nvim/pull/5, base `feat/lookout-v1`. Earlier rounds: `2026-12-26-pr-remediation.md`, `2026-12-26-pr-remediation-2.md`.
- **Reviewed commit:** `12fc2be`, the second round's fixes.
- **Scope:** the files under `lua/` that PR #5 changes, as three slices of kind `code`.
- **Review runs:** `.claude/reviews/review-and-fix-runs/pr5-fix2-A`, `pr5-fix2-B`, `pr5-fix2-C`. Roster per slice: code-reviewer, silent-failure-hunter, architecture-tech-lead.
- **Engine counts (inspect):** 5 surviving criticals, 0 refuted, 36 advisories. All 5 criticals are attributed `earlier`: no fix of the earlier rounds wrote them.
- **Convergence:** A and C `continue` (a critical survives), B `stop-noise-floor`; advisory default `deferred`.
- **Policy publications (round: later, after `pr5-fix-E-disp`):** `pr5-fix2-A-disp` `4c0c1780…`, `pr5-fix2-B-disp` `3a68298c…`, `pr5-fix2-C-disp` `0de8135f…`. All 36 advisories deferred.
- **The user asked for this round:** fix the five, then one last review.

## Surviving criticals (DECLARED: all `repaired`)

| Run · Finding | Defect | Repair group and invariant |
| --- | --- | --- |
| A `silent-failure-hunter-1` | a manual refresh whose `git fetch` fails says so the first time only | `group.refresh-said`: a refresh's failure has one owner, the Session, which says a manual one's every time |
| A `code-reviewer-1` | the Session runs git in the first directory asked for, so one inside `.git`, or removed later, breaks it for good | `group.session-dir`: a worktree's Session runs git in the worktree's top directory |
| C `code-reviewer-1` | an interdiff's files keep the whole PR's status and old path | `group.interdiff-entry`: an entry says what happened between the two ends its view shows |
| C `architecture-tech-lead-1` | in a real file that moved on, thread and draft signs stay on the PR head's line numbers | `group.moved-signs`: a line drawn in or read from a buffer counts that buffer's lines |
| C `architecture-tech-lead-2` | `gx` in the pane pairs the buffer's line with the view's head | `group.gx-line`: a line goes with the commit it counts |

Checks: `project:repair-regression`, which each landing extends with the specs holding its cases. Historical RED: the new cases were run against `lua/` at `12fc2be`; every group has at least one that fails there, and all pass on the fixed code.

Siblings:

- `group.refresh-said`: a failed ref listing in the same flow took the same route. `prune` and `drop_reviewed` keep theirs, `background`: no user action waits on them.
- `group.interdiff-entry`: the paths the interdiff asks git for left a renamed file's old path out, so a rename since the reviewed head would have read as a new file. Both paths are asked for now.
- `group.moved-signs`: `K` looked a thread up by the buffer's line. It goes through the same map now, or it would have missed the moved signs.
- `group.gx-line`: `gF` shares its translation. The second round's plan says that no other key pressed in a pane leaves the pane's file; `gx` does, so that note was wrong.

## CI

`tests/core/store_parse_spec.lua` failed once on Neovim 0.10.4: its generator uses 2^53 as a time, and that version's `vim.json.encode` writes 14 digits. lookout's times are whole seconds, so the plugin was right. The generator now uses a 14-digit number.

## Deferred advisories

C `code-reviewer-4` names the same defect as `group.gx-line` and went with that repair. The rest is offered to the user as one issue. The full texts are in each run's `result.json`.

### `pr5-fix2-A`

- `code-reviewer-2` lua/lookout/orchestrator/checkouts.lua:182 A private checkout that is clean but has commits made in its detached HEAD is removed by `cleanup_closed` or `release`, which leaves those commits with no ref, although the module header and ADR-0014 say that such a removal loses 
- `silent-failure-hunter-2` lua/lookout/init.lua:401 review_seam.parts caches a Session's parts before it runs the on_parts subscribers. If one subscriber raises, the later ones never run for that Session, and every later call returns the cached parts without any error.
- `silent-failure-hunter-3` lua/lookout/init.lua:316 The waiting callbacks of an unanswered repository choice run in an unguarded loop. A raise in one drops every later queued command, and `entry.waiting` is already nil, so they are never retried.
- `silent-failure-hunter-4` lua/lookout/orchestrator/checkouts.lua:144 `serially` calls async.answering without a log function, so a defect in create, cleanup_closed or release is surfaced once but never written to `:Lookout log`.
- `architecture-tech-lead-1` lua/lookout/wiring/review.lua:202 The Visual-mode twins re-implement the claim and map machinery of shell/review_keys, and the copy has a different contract: a buffer-local Visual map that the user sets over a twin's lhs after lookout mapped it is overwritten by t
- `architecture-tech-lead-2` lua/lookout/orchestrator/object_store.lua:618 Ref deletes are serialized only within one prune call, although the refs and packed-refs.lock belong to the whole repository and RepoShare has no turn for them.
- `architecture-tech-lead-3` lua/lookout/wiring/review.lua:309 The rule for which PRs count as closed is split across the Checkouts interface: the wiring derives the open set and passes it to `cleanup_closed`, while `release` derives the same set inside Checkouts.
- `architecture-tech-lead-4` lua/lookout/init.lua:333 The Session has no interface for running something once its repository choice settles, so the composition root keeps its own waiter list and rebuilds the answer from `choice()`.
- `architecture-tech-lead-5` lua/lookout/init.lua:246 The composition root also holds git layout discovery and the Session registry, including the pure parsing of `.git` and `commondir` contents, reachable only through `setup`.

### `pr5-fix2-B`

- `code-reviewer-1` lua/lookout/orchestrator/comments.lua:354 read_threads applies whatever answer arrives, with no sequence check, so a threads read started before a later read, reply or resolve toggle can answer afterwards and overwrite the newer thread list with stale data. For example, a
- `code-reviewer-2` lua/lookout/orchestrator/comments.lua:712 After a draft save fails (for example on a held lock), submitting claims against the revision held only in memory, so the claim answers drafts_changed and the user is told the drafts changed in another session. This repeats on eve
- `silent-failure-hunter-1` lua/lookout/orchestrator/comments.lua:256 A failed save of a draft or note is never reported if the tab closes before the store answers: apply() awaits the save inside a view flow, which ends silently at that await, so report() never runs and the edit held only in that ta
- `silent-failure-hunter-2` lua/lookout/orchestrator/comments.lua:712 After a draft save has failed, submitting reports that the drafts changed in another session, although the real cause is that this tab's own edit was never stored.
- `silent-failure-hunter-3` lua/lookout/core/gh_parse.lua:719 When a review thread has more than the 100 comments the query reads, the unread newer comments are recorded only in the dropped list, which the shell logs, so the thread view shows the thread as if it were complete.
- `architecture-tech-lead-1` lua/lookout/orchestrator/review_state.lua:189 ReviewState hides whether the held document has edits a failed save left unstored, and a submission claims against the stored file without saving them first. A send that includes such a draft loses as drafts_changed, and Comments 
- `architecture-tech-lead-2` lua/lookout/orchestrator/comments.lua:308 The rule that a base-side read goes through git's rename detection is composed separately by each shell caller: `file_lines` here and `base_lines` in orchestrator/placements.lua both run diff_files, then renames.base_path, then sh
- `architecture-tech-lead-3` lua/lookout/core/gh_parse.lua:385 `requests_viewer` reads `viewerLatestReviewRequest`, which the LookoutOpenPrs document in core/gh_query.lua never requests, so fixtures and tests exercise an input that a production answer cannot carry.
- `architecture-tech-lead-4` lua/lookout/orchestrator/placements.lua:118 A defect raised inside an item-drift read flow is only surfaced: its key stays `reading`, so calls waiting on it, and later calls that need it, are never answered until another span is loaded.
- `architecture-tech-lead-5` lua/lookout/orchestrator/comments.lua:615 The LC-1 submission flow (running state, claim, send, settle, reconcile, replace and the submit view) shares one 1168-line module and one per-tab record with threads, the composer, signs and note copying.

### `pr5-fix2-C`

- `code-reviewer-2` lua/lookout/shell/file_pane.lua:433 In a split review, if the user closes the head window, the next file open (or `t`) raises 'Invalid window id' after it has already changed the screen.
- `code-reviewer-3` lua/lookout/orchestrator/review.lua:1704 In the split layout, keys pressed in the base window pass the base buffer's line number on as a head-version line, so gF and gx go to the wrong line.
- `code-reviewer-4` lua/lookout/orchestrator/review.lua:1424 gx in the pane puts the raw cursor line into a URL for a commit that the line was not read from.
- `code-reviewer-5` lua/lookout/orchestrator/review.lua:355 <CR> on the panel line of the shown file takes its next change from the pane's stops even when the view has changed since they were read.
- `code-reviewer-6` lua/lookout/shell/file_pane.lua:430 Switching files in one review tab clears the pane marks on a buffer that another review tab is still showing.
- `silent-failure-hunter-1` lua/lookout/orchestrator/review.lua:1140 When reviewed:read fails, load_target reports the error but leaves the reviewed ref as `none`, the same value that means this PR was never reviewed here.
- `silent-failure-hunter-2` lua/lookout/orchestrator/review.lua:1243 record marks the head as recorded before update-ref runs and ignores the answer, so a failed or lost write is never retried in that tab.
- `silent-failure-hunter-3` lua/lookout/orchestrator/review.lua:1146 When R rebuilds a review and the new span or files cannot be read, the pane, t.span, t.diffs, t.commits and t.full_files still hold the previous head's data while the header describes the new target.
- `silent-failure-hunter-4` lua/lookout/orchestrator/review.lua:1208 A `:Review worktree` result that an R asked later has already overtaken is dropped without any message.
- `silent-failure-hunter-5` lua/lookout/orchestrator/review.lua:1265 In a branch review, gF opens the working-tree path without checking that the file still exists.
- `silent-failure-hunter-6` lua/lookout/orchestrator/review.lua:744 In base_lines, when the follow-up diff that decides whether failed paths exist at the merge base also fails, its error is discarded and only the first show error is returned.
- `architecture-tech-lead-3` lua/lookout/orchestrator/review.lua:1721 The repeated-<CR> next-change path matches the shown file by path only. After a narrow or widen, it applies a stop's version line from the old span to the file read in the new view.
- `architecture-tech-lead-4` lua/lookout/types/review.lua:312 Lines of the reviewed version and lines of the pane's buffer are both plain integers. Each consumer (cursor, stops, signs, gF, gx) has to remember to convert between them across the view port.
- `architecture-tech-lead-5` lua/lookout/orchestrator/review.lua:596 with_checkout interleaves its git reads with the rule that decides whether a PR is reviewed as a snapshot, in the user's checkout or in the private one, including the fork-branch rule.
- `architecture-tech-lead-6` lua/lookout/orchestrator/review.lua:1419 browse chooses the URL for each panel action and pane line inside the orchestrator, so the choice is testable only by building a whole review tab.
- `architecture-tech-lead-7` lua/lookout/orchestrator/review.lua:203 The orchestrator's Pure section holds domain rules (file entries and counts, thread counts, next-change selection, target URL, viewer login, picker entries) that are file locals no core spec can reach.
- `architecture-tech-lead-8` lua/lookout/orchestrator/review.lua:196 The rules for which load wins are five hand-managed counters, checked at scattered await points, beside independently optional full, full_files, span and listing fields on the tab.

## Validation

The whole suite on the installed Neovim and on 0.10.4, a second seed, the latency specs, the type check against the recorded baseline, `helper change-check --base HEAD --fix` per landing, CI, and one last review of the changed `lua/` files.
