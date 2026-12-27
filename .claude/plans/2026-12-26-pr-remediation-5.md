# PR #5 remediation, fifth Fix Round (2026-12-26)

- **Branch:** `refactor/deepen-placement-async`, PR https://github.com/peterstorm/lookout.nvim/pull/5, base `feat/lookout-v1`. Earlier rounds: `2026-12-26-pr-remediation.md`, `-2.md`, `-3.md`, `-4.md`.
- **Reviewed commit:** `364c310`, the fourth round's fixes.
- **Scope of that review:** the 16 files under `lua/` that round touched, as two slices of kind `code`.
- **Review runs:** `.claude/reviews/review-and-fix-runs/pr5-fix4-A`, `pr5-fix4-C`. Roster per slice: code-reviewer, silent-failure-hunter, architecture-tech-lead.
- **Engine counts (inspect):** 2 surviving criticals, which name one defect; 0 refuted; 25 advisories.
- **Policy publications (round: later):** `pr5-fix4-A-disp`, `pr5-fix4-C-disp`: all 25 advisories deferred. The user then asked for two of them, the pane's leftover look (C `code-reviewer-1`, `code-reviewer-2`), together with the critical.
- **The user asked for this round:** fix the checkout gap and the fold leftover, then review `checkouts.lua` and `file_pane.lua`.

## What is fixed

| Run · Finding | Defect | Repair and invariant |
| --- | --- | --- |
| A `silent-failure-hunter-1`, `architecture-tech-lead-1` (critical) | `create` drops git's entry of a checkout whose directory is gone before it adds the new one; when the add fails, nothing holds the user's commits | `group.rescued-commits`: at every moment something holds the user's commits. A rescued ref does from before the entry is dropped until the new checkout stands on them |
| C `code-reviewer-1`, `code-reviewer-2` (advisory) | a file whose pane window went on to another file keeps the pane's folds and sign column, and the pane later takes them for the user's own | a buffer the pane lets go gets the look its window had, whichever window it is in by then |

Checks: `project:repair-regression` holds both specs already. Historical RED: the new cases of `tests/orchestrator/checkouts_spec.lua` (over the fakes, and over a temp repository whose checkout filter fails) and of `tests/shell/file_pane_spec.lua` were run on the reviewed code and failed there. The pane's fix answers advisories only, so it is a commit of its own, not a remediation run.

Notes:

- `git worktree add --force` over the listed entry was no way out: git drops the old entry first there too.
- A rescued ref does not count as holding a commit (`gitcmd.off_refs` excludes it). Otherwise a failed removal would make the user's commits look safe, and the next try would stand at the PR's head.
- `prune` leaves rescued refs alone. One whose PR closes before `:Review worktree` is run again stays; ADR-0014 says so.
- A CI-only failure of `tests/acceptance/overlay_spec.lua` on macOS was a race in the case itself: commit `5666d61`.

## Deferred advisories

C `code-reviewer-1` and `code-reviewer-2` are fixed here. The rest is offered to the user as one issue. The full texts are in each run's `result.json`.

- `code-reviewer-1` lua/lookout/orchestrator/checkouts.lua:294 When a gone checkout stands on the user's own commits and the following `worktree add` fails, no worktree or ref holds those commits any more.
- `code-reviewer-2` lua/lookout/orchestrator/checkouts.lua:268 Automatic removal of a closed PR's checkout silently deletes ignored files the user created in it, such as a `.env`.
- `code-reviewer-3` lua/lookout/health.lua:622 The health check garbles relay keys that use Ctrl or Alt: a map on `<C-x>a` is reported as `<lt>C-X>a`.
- `code-reviewer-4` lua/lookout/health.lua:290 The suggested `git worktree remove --force` command puts the checkout path in unquoted, so it fails when the repository path contains a space.
- `silent-failure-hunter-2` lua/lookout/health.lua:459 The health report files every non-zero exit under the single kind "failed", so a later expected exit 1 hides the real failed git or gh run.
- `architecture-tech-lead-2` lua/lookout/orchestrator/object_store.lua:197 `lost_ref_lock` makes the ObjectStore interpret git's stderr wording, although shell/git describes itself as the anti-corruption layer and avoids reading git's messages because they are localized.
- `architecture-tech-lead-3` lua/lookout/core/gitcmd.lua:80 gitcmd spells the ref layout again (`refs/lookout/`, `pr/`, `base/`, `commit/`), although core/refs is the module that names these refs.
- `architecture-tech-lead-4` lua/lookout/core/gitcmd.lua:643 The `DECODERS` table and `classify` form an inverse parser of every op inside the production module. The only callers found are in the write-confinement matrix spec.
- `architecture-tech-lead-5` lua/lookout/orchestrator/checkouts.lua:311 `cleanup_closed(open)` takes the open set from its caller but reads the PR heads, and `release` reads the open set, from `session:index_state()` when the queued operation runs.
- `code-reviewer-1` lua/lookout/shell/file_pane.lua:477 If the user moves the inline pane window to another buffer (for example LSP go-to-definition with `:edit`) and the review then closes, the reviewed worktree file keeps the pane's `foldmethod=manual`, 
- `code-reviewer-2` lua/lookout/shell/file_pane.lua:539 Showing the same file again after the pane window left it records the pane's own options as the user's (`own`), so later restores put `foldmethod=manual`, `foldlevel=0` and `signcolumn=yes` back on th
- `code-reviewer-3` lua/lookout/shell/review_keys.lua:146 A lookout key pressed on an attached real file in a tab that claims no such buffer (for example the tab `gF` opens on an in-place checked-out file) acts on the latest review tab's cursor and file, not
- `code-reviewer-4` lua/lookout/init.lua:454 `kept_of` is annotated as returning `string[]`, but the registered function returns `lookout.KeptCheckout[]`.
- `silent-failure-hunter-1` lua/lookout/init.lua:500 After a failed repository choice, `:Review <valid PR URL>` shows only the usage line, which itself lists <PR URL> as valid, and does not show why the choice failed. The URL is parsed against NO_REPO, 
- `silent-failure-hunter-2` lua/lookout/init.lua:278 `git_dirs` discards the error from `vim.uv.fs_realpath`, so a commondir (and likewise the gitdir at line 266) that exists but cannot be resolved, for example because of permissions or a symlink loop, 
- `silent-failure-hunter-3` lua/lookout/init.lua:237 `first_line` reports every failed `fd:read` as "<path> is empty" and discards the read error, so a `.git` pointer or `commondir` that opens but cannot be read (a directory, or an I/O error) is logged 
- `silent-failure-hunter-4` lua/lookout/wiring/comments.lua:93 `compose` returns without any message when `parts.pane.place(tab)` is nil. That includes the case where a file was shown but the user has since closed the pane's head window and presses c, S or C from
- `architecture-tech-lead-1` lua/lookout/shell/file_pane.lua:426 Extmarks belong to a buffer, but what they show belongs to a tab, and the pane has no owner for that conflict while two tabs show one buffer. `draw` clears all three namespaces on `s.head` and draws t
- `architecture-tech-lead-2` lua/lookout/wiring/review.lua:180 The wiring keeps a second copy of the pane's per-tab record (`tabs[tab].shown`: file and buffers), which `file_pane` already holds in `shown[page]`, and `place` rebuilds the pane's head and base windo
- `architecture-tech-lead-3` lua/lookout/shell/file_pane.lua:225 `base_hunks` is a pure rule over an InlineRender, documented as "Pure", yet it lives in the shell pane module and is exported from it only so that a spec can call it.
- `architecture-tech-lead-4` lua/lookout/wiring/comments.lua:43 Rules about what a comment key asks for sit in wiring, despite the header saying no comment rule lives there: `request` maps the key and place to a ComposeRequest, and `compose` refuses a suggestion o
- `architecture-tech-lead-5` lua/lookout/init.lua:697 A rebuild has no teardown seam for the previous wiring. `setup` with another config cancels only the debounce, and clearing the augroup drops the old TabClosed handler. Review tabs that are already op
- `architecture-tech-lead-6` lua/lookout/init.lua:243 The composition root also implements worktree discovery on disk (`first_line`, `git_dirs` and the registry's sharing rule) and the whole review seam, and both can be exercised only through `setup`.
- `architecture-tech-lead-7` lua/lookout/types/review.lua:342 `ReviewDeps.branch` and `ReviewDeps.interdiff` are typed optional, a leftover of phased delivery, although the one production composition always supplies both. The orchestrator therefore carries silen
- `architecture-tech-lead-8` lua/lookout/init.lua:454 `kept_of` is annotated as returning `string[]`, but the function it holds returns `lookout.KeptCheckout[]`, as `WiringDeps.kept_checkouts` and `State.kept_checkouts` declare.

## Validation

The whole suite on the installed Neovim, on 0.10.4 and with a second seed, the type check against the recorded baseline, `helper change-check --base HEAD --fix`, CI, and a review of the two files.
