# PR #5 remediation, second Fix Round (2026-12-26)

- **Branch:** `refactor/deepen-placement-async`, PR https://github.com/peterstorm/lookout.nvim/pull/5, base `feat/lookout-v1`. First round: `2026-12-26-pr-remediation.md`.
- **Reviewed commit:** `4eb01ba`, the first round's fixes.
- **Scope:** the files under `lua/` that PR #5 changes, as five slices of kind `code`. The engine refuses a review of kind `fix` on this branch, because the rest of the branch was never fully reviewed against `main` (the user's choice).
- **Review runs:** `.claude/reviews/review-and-fix-runs/pr5-fix-A` … `pr5-fix-E`. Roster per slice: code-reviewer, silent-failure-hunter, architecture-tech-lead.
- **Engine counts (inspect):** 9 surviving criticals, 0 refuted, 55 advisories. By the convergence reports 8 criticals were in the code before the first round; one, slice C's, the first round wrote.
- **Convergence:** `continue` (a critical survives); advisory default `deferred`.
- **Policy publications (round: later, after `pr5-s04-disp`):** `pr5-fix-A-disp` `a721ef26…`, `pr5-fix-B-disp` `2d548b73…`, `pr5-fix-C-disp` `931efd37…`, `pr5-fix-D-disp` `4759a5fe…`, `pr5-fix-E-disp` `6ccbbbda…`. All 55 advisories deferred.

## Surviving criticals (DECLARED: all `repaired`)

| Run · Finding | Defect | Repair group and invariant |
| --- | --- | --- |
| A `code-reviewer-1` | a thread that starts on the other diff side is dropped, or drawn over lines it does not name | `group.thread-sides`: a range's two ends count lines of one file |
| B `code-reviewer-1` | the base side of a renamed file is read at its new path | `group.base-path`: a base holds a file at the path it was renamed or copied from |
| B `silent-failure-hunter-1` | a reply that fails after its tab closed is lost in silence | `group.reply-kept`: the text of a reply that did not post is stored, whatever happened to the tab |
| B `architecture-tech-lead-1` | an Approve goes out on a PR re-read as merged or closed | `group.permitted-at-send`: the event sent is one the current target takes |
| C `code-reviewer-1` | `gF` in a real file that moved on translates the line twice | `group.goto-line`: a line is translated from the version it counts, once |
| D `code-reviewer-1` | every linked worktree uses the Session of the worktree entered first | `group.worktree-session`: a Session answers for one worktree |
| D `silent-failure-hunter-1`, `architecture-tech-lead-1` | `:Review` stays refused after a refresh chose the repository | `group.choice-one-owner`: the Session alone says where its choice stands |
| E `code-reviewer-1` | with fugitive, a deleted file cannot be shown | `group.deleted-file`: fugitive is asked only for objects that exist |

Checks: `project:repair-regression`, which each landing extends with the specs holding its cases. Historical RED: the new cases were run against `lua/` at `4eb01ba`; at least one of each group fails there, and all pass on the fixed code.

Siblings:

- `group.base-path`: the composer's read and the item drift's read, both repaired through `core/renames`.
- `group.permitted-at-send`: `replacement` in `core/submit.lua` uses the same `permitted_for`.
- `group.worktree-session`: what one Session per repository had kept safe (pins, fetches, private checkouts) is now shared by name, `lookout.RepoShare`.
- The other groups: none identified.

**A decision changed.** `group.worktree-session` amends ADR-0001. ADR-0032 records it.

One remediation takes one source run, so the fixes land as five cumulative commits, each gated and repair-checked on its own bytes, in the order A, B, E, C, D.

## CI

`tests/wiring/history_wiring_spec.lua` failed once on Neovim 0.10.4: the test broke git while a background read of the overlay was still running, so a second message came. It now waits until lookout's processes ended. The plugin was right.

## Deferred advisories

D `code-reviewer-2` names the same defect as `group.choice-one-owner`, and E `code-reviewer-2` the same as `group.deleted-file`, so those two went with the repairs. The rest is offered to the user as one issue. The full texts are in each run's `result.json`.

### `pr5-fix-A`

- `code-reviewer-2` lua/lookout/async.lua:37 Every view flow that ends stale stays in the `flows` table for the rest of the Neovim session, with its coroutine stack and everything that stack references.
- `silent-failure-hunter-1` lua/lookout/shell/gh.lua:509 A review submission that ends in submit_unknown loses its cause. The GitHub message of an undecided error, the submit timeout and an answer that does not show the posted review all collapse into one bare submit_unknown, and nothin
- `silent-failure-hunter-2` lua/lookout/core/gh_parse.lua:794 my_reviews answers ok when it drops a review record that fails to parse, so the submit reconcile cannot tell a review that was unreadable from one that was never posted.
- `silent-failure-hunter-3` lua/lookout/core/gh_parse.lua:709 A review thread with more than 100 comments is returned cut, and a thread that fails to parse is left out; the only record of either is a line in the log ring.
- `silent-failure-hunter-4` lua/lookout/orchestrator/object_store.lua:518 When the refetch fails for a reason such as a lost connection or an auth failure, the asker is answered object_missing and the actual cause goes only to the log.
- `architecture-tech-lead-1` lua/lookout/shell/gh.lua:490 port.submit_review still decides in the shell what a finished submission run means (rejected, classified failure, posted review or submit_unknown), while the same decision for replies and resolves is the pure gh_mutation.thread_ou
- `architecture-tech-lead-2` lua/lookout/shell/gh.lua:276 M.version reads and judges gh's version output inline in the shell, while the matching git rule was moved to core git_parse.version, and the two now differ: only the git reader refuses a leading-zero number.
- `architecture-tech-lead-3` lua/lookout/orchestrator/object_store.lua:243 The refs/lookout layout and the rule for which refs prune deletes are private to the shell orchestrator, with the layout also spelled separately in orchestrator/reviewed, core/gitcmd and core/path.
- `architecture-tech-lead-4` lua/lookout/orchestrator/object_store.lua:205 lost_ref_lock recognises ref-lock contention by matching English text in the Error's display detail, but shell/process pins no locale for git and that detail is an excerpt clipped to 200 characters.
- `architecture-tech-lead-5` lua/lookout/orchestrator/targets.lua:121 The pin protocol is split across two modules: Targets pins with need.pr(n), and Review must rebuild that same ObjectNeed from the answered target to release it.
- `architecture-tech-lead-6` lua/lookout/shell/process.lua:179 The spawner is a seam with a real adapter and test fakes, yet it is a private upvalue that tests replace by searching for its name with debug.setupvalue.
- `architecture-tech-lead-7` lua/lookout/shell/process.lua:394 When a stopped run is answered after the kill grace without reaching EOF, its output pipes are never closed, because the Spawned handle offers only kill.
### `pr5-fix-B`

- `code-reviewer-2` lua/lookout/core/drafts.lua:203 `to_file` on a suggestion draft drops its `replacement`, so saving the converted draft under the same id permanently loses the code the user typed in the suggestion block.
- `code-reviewer-3` lua/lookout/orchestrator/comments.lua:922 `to_file` converts any non-file draft, including a still-anchored Pending one, although the declared behaviour is `C` on an Outdated entry only (AS-046).
- `code-reviewer-4` lua/lookout/core/submit.lua:243 A LEFT draft is sent inline at its stored line numbers whenever the head is unchanged, even if the PR's merge base has changed since it was written, for example after the PR is retargeted.
- `code-reviewer-5` lua/lookout/orchestrator/comments.lua:1006 A reply that fails after its review tab has closed is neither stored nor reported, so the typed text is lost.
- `silent-failure-hunter-2` lua/lookout/orchestrator/comments.lua:1000 When reply A fails after the user has already typed a different reply B over it, posting B deletes the stored record of A, although A was never put back in the reply area.
- `silent-failure-hunter-3` lua/lookout/orchestrator/comments.lua:823 y with no local notes silently overwrites the unnamed register with an empty string and shows no message.
- `silent-failure-hunter-4` lua/lookout/orchestrator/comments.lua:922 C on a panel entry that is a local note or a file-level draft does nothing and says nothing.
- `architecture-tech-lead-2` lua/lookout/orchestrator/comments.lua:323 read_threads stores whatever answer arrives, with no latest-read guard like the one draw_signs has, so a threads read that started earlier can overwrite a newer read, a reply just appended or a resolve just applied.
- `architecture-tech-lead-3` lua/lookout/orchestrator/comments.lua:551 The Comments orchestrator holds composing, threads, note copying, signs and the whole LC-1 submission in one module of about 1100 lines, with one Tab record carrying the state of all of them.
- `architecture-tech-lead-4` lua/lookout/orchestrator/comments.lua:451 The rule for which content a comment counts its lines in (the shown buffer, a note's commit, the PR head or the merge base) is split between a condition in compose and the branches of file_lines in the shell, while core/compose ow
- `architecture-tech-lead-5` lua/lookout/orchestrator/comments.lua:788 To learn which drafts go inline, open_submit builds a full SubmitPlan with a placeholder event and an empty body, then maps the inline threads' draft ids back to drafts from the document.
- `architecture-tech-lead-6` lua/lookout/core/notes.lua:58 as_draft dresses a note up as a Draft, with side RIGHT and, for a working-tree note, an empty string as its commit Sha, so that the composer and drafts.with_text can take it.
### `pr5-fix-C`

- `code-reviewer-2` lua/lookout/orchestrator/review.lua:1688 A key pressed in the split layout's base window passes a base-side line number on as a head line.
- `code-reviewer-3` lua/lookout/orchestrator/review.lua:1410 gx in a file buffer pairs the buffer's cursor line with a commit that line number may not belong to.
- `code-reviewer-4` lua/lookout/orchestrator/review.lua:1699 Review keys pressed in a previously shown worktree buffer act on the file the pane currently shows, not on the file in that buffer.
- `code-reviewer-5` lua/lookout/orchestrator/review.lua:1767 Editing a renamed file in a branch review replaces its rename diff with a whole-file addition.
- `silent-failure-hunter-1` lua/lookout/orchestrator/review.lua:1138 When reviewed:read fails for an open PR, the tab goes on with the ref left at `none`, so it looks like a PR never reviewed, and `R` on an unchanged head and base does not read the ref again.
- `silent-failure-hunter-2` lua/lookout/orchestrator/review.lua:1242 `record` marks the head as recorded before reviewed:record answers and never clears the mark when the write fails, so later review work in the tab does not retry it.
- `architecture-tech-lead-1` lua/lookout/orchestrator/review.lua:1755 branch_changed has no latest-wins claim, unlike target, view and pane loads. Two debounced edits of one file can finish out of order, because each waits on its own git hash-object process. The older result then overwrites the newe
- `architecture-tech-lead-2` lua/lookout/orchestrator/branch_review.lua:110 BranchReview is shallow about an edited buffer's content, so that knowledge is split in two. The orchestrator computes the content with of_buffer(lines, last content), then hashes it and handles the binary case. BranchReview recom
- `architecture-tech-lead-3` lua/lookout/orchestrator/branch_review.lua:61 Whether a path is absent at the merge base has two implementations with different rules. read_base diffs the merge base against the working tree and requires status "A". base_lines in orchestrator/review.lua diffs the empty tree a
- `architecture-tech-lead-4` lua/lookout/orchestrator/review.lua:594 Several rules that decide only from data still live in the shell. These include which checkout mode an open PR gets in with_checkout (owner, head match, cross-repository with pr_only > 0), which worktree root a target's files are 
- `architecture-tech-lead-5` lua/lookout/orchestrator/review.lua:1405 gx bypasses decide: browse picks the URL for every panel line kind in the shell because DecideCtx carries no repository. This leaves the declared open_url ReviewEffect and its EFFECTS handler with no producer, since no decide acti
- `architecture-tech-lead-6` lua/lookout/shell/file_pane.lua:189 base_hunks is a pure rule in the shell that rebuilds the changes from InlineRender's virt_lines and added lists, although core/inline.render had those changes from drift.changes, including their base-side positions.
- `architecture-tech-lead-7` lua/lookout/orchestrator/review.lua:166 The Tab record keeps the view state (listing, full, full_files, span, diffs, loading, review) as independent mutable fields. load_target, enter_view, adopt and branch_changed keep them consistent by hand. For example, branch_chang
- `architecture-tech-lead-8` lua/lookout/wiring/review.lua:202 The Visual-mode twin layer duplicates shell/review_keys' claim tracking but not its ownership rule. Its map pass calls vim.keymap.set without checking whether the user now holds the lhs. A re-map therefore replaces a buffer-local 
- `architecture-tech-lead-9` lua/lookout/wiring/review.lua:266 What a tab's pane shows is recorded three times: t.shown in the orchestrator, tabs[tab].shown in this wiring module (read by `place`), and FilePane.shown[page]. Each is updated at a different point of show_file.
### `pr5-fix-D`

- `code-reviewer-2` lua/lookout/init.lua:303 After a failed first repository choice, `:Review` and `deps.chosen` keep reporting that failure even once a refresh has chosen the repository, until a refresh also reads a good PR index.
- `code-reviewer-3` lua/lookout/orchestrator/session.lua:256 A refresh whose open-PR read fails throws away the git facts it read successfully alongside it, so HEAD stays stale while GitHub is unreachable.
- `silent-failure-hunter-2` lua/lookout/wiring/overlay.lua:283 The peek and picker keys say no open PR changes the line or file even when that is unknown: the index is empty, failing or off, the hunks are still loading, or a PR's hunks could not be read and it was left out.
- `architecture-tech-lead-2` lua/lookout/orchestrator/overlay.lua:63 About two hundred lines of pure overlay rules (candidate selection, fallback to kept sources, failure notices, hunk placement, peek and picker models) are private functions of the orchestrator, although ADR-0030 puts rules that de
- `architecture-tech-lead-3` lua/lookout/wiring/overlay.lua:119 The Overlay interface is too shallow for its caller: the wiring rebuilds overlay rules by calling `prs_at` for every buffer line in `first_marks`, then rotating and renumbering peeks in `from` and `peeks_at`, despite its header sa
- `architecture-tech-lead-4` lua/lookout/init.lua:296 The composition root also owns the Session registry: `.git`, `gitdir:` and `commondir` discovery, keying, choice settlement and waiters, mixed with wiring registration and autocmds.
### `pr5-fix-E`

- `code-reviewer-2` lua/lookout/shell/fugitive.lua:80 In a branch review with fugitive active, a file deleted in the working tree is shown with its full merge-base content as the head, although Review passes empty head lines.
- `code-reviewer-3` lua/lookout/wiring/integrations.lua:322 A thread float's relay source captures the shown threads when the buffer is entered, not when the key is pressed. A thread view redrawn while the cursor stays in it still sends the old comments.
- `silent-failure-hunter-1` lua/lookout/core/store_parse.lua:450 An unreadable `refused` item is dropped without any notification, although it holds reply text the user typed. `describe_unread` names only drafts and notes, so the next write to the review file erases the reply and only `:Lookout
- `silent-failure-hunter-2` lua/lookout/wiring/integrations.lua:223 When the user interrupts the `vim.wait` for the diff read, the read is still pending, so the error says the diff gave no answer within the full git plus fetch timeout.
- `architecture-tech-lead-1` lua/lookout/orchestrator/history.lua:100 The pure rule that turns a commit's -U0 diff, raw diff and attribute marks into FileEntry values is a local function of the orchestrator, including its failure when the two diffs disagree. orchestrator/review.lua (entries_of, outs
- `architecture-tech-lead-2` lua/lookout/orchestrator/history.lua:83 is_generated re-implements the 'attribute mark decides, else lockfile name' precedence that core/generated.is_generated already owns. It passes that function an empty mark table because check_attr answers booleans while the core r
- `architecture-tech-lead-3` lua/lookout/wiring/integrations.lua:262 pane_source decides in wiring what a press in the pane sends: a real file or an object selection, which commit is named, and when a narrowed view's base drops the target's hunks. hunks_of likewise decides the root-commit case and 
- `architecture-tech-lead-4` lua/lookout/wiring/integrations.lua:244 shows_target infers which commit the pane shows by scanning every window of the tab for an object buffer of the same path, because pane.place does not say which head commit it shows.
- `architecture-tech-lead-5` lua/lookout/wiring/integrations.lua:155 shell/relay offers attach but no detach, so wiring removes the shadows itself by hard-coding shell/relay's private desc prefix and its list of modes.
- `architecture-tech-lead-6` lua/lookout/shell/relay.lua:86 basket_snapshot composes agent-bound text in the shell: it joins the context line with the selection and chooses the fence, although core/relay_item is declared the only builder of text sent to an agent.

## Validation

The whole suite on the installed Neovim and on 0.10.4, a second seed, the latency specs, the type check against the recorded baseline, `helper change-check --base HEAD --fix` per landing, CI, and a further review of the changed `lua/` files.
