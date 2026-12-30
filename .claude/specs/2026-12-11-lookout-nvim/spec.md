# Feature: lookout.nvim — PR overlay and review tab

**Spec ID:** 2026-12-11-lookout-nvim
**Created:** 2026-12-11
**Status:** Implemented (v1, PR #1)
**Owner:** Peter Storm

> **Provenance.** This spec comes from the settled design document
> `docs/plans/2026-12-11-lookout-design.md`, which stands in for the brainstorm. It takes only the WHAT
> and WHY from that document. The specify interview could not run: no question tool was available
> to the specify agent. Every priority, threshold, lifecycle rule and failure behavior that the
> design document leaves open carries a clarification marker. None of them is guessed.
> All 11 markers were resolved with the user on 2026-12-11; the decisions are recorded in
> `clarifications/log.md`.

## Summary

Developers who review code in Neovim must leave the editor to find out which open pull requests
touch the code in front of them. Reviewing a PR, a merged change, a single commit or their own
branch also means leaving, and their LSP, treesitter and keys don't come along. lookout adds two
things to Neovim. The first is a passive, line-level overlay: while you browse any branch, it
shows which open GitHub PRs change the lines you are looking at. The second is a review tab,
styled after fugitive, for open PRs, merged PRs, single commits, "what landed since I last
looked", and a branch that has no PR yet. The tab handles GitHub threads, durable drafts and a
review submission that posts exactly once. A person does the reviewing. An agent only answers
questions, through relay.nvim, when relay is installed.

---

## User Scenarios

### US1: [P1] See which open PRs touch the code I am browsing

**As a** developer browsing any branch of a GitHub repository in Neovim
**I want to** see, line by line, which open pull requests change the code I am looking at
**So that** I learn about pending and conflicting work before I edit or review that code

**Why this priority:** No surveyed plugin does this. It is first in the design's delivery order, and every other overlay feature builds on it.

**Acceptance Scenarios:**
- AS-001: Given an open PR #142 by alice titled "refactor auth" that changes lines 40-41 of a file, and no local change to those lines since the PR branched, When I open the file, Then lines 40-41 carry the "exact" gutter mark in the color for #142's state, and only line 40 carries the label `#142 alice · refactor auth`
- AS-002: Given the lines a PR changes have since been rewritten in my buffer (committed, uncommitted or unsaved), When the overlay updates, Then the PR's region gets the dimmed "nearby" mark on the replacement lines, never on stale line numbers
- AS-003: Given an open PR #160 that only adds 12 lines after my line 63, When I view the file, Then line 63 carries the "insert" mark and the label `#160 adds 12 lines`
- AS-004: Given two open PRs that both change line 41, When I view the file, Then the label on that line names one PR followed by `+1`, and the peek on that line can cycle through both
- AS-005: Given I am on the branch of open PR #142, When I view a file that #142 and #151 both change, Then only #151 appears (#142 is excluded)
- AS-006: Given I am typing in a buffer the overlay covers, When 150 ms pass after my last edit, Then the marks are recomputed against the edited, unsaved text
- AS-007: Given an open draft PR touches the file and drafts are included (the default), When I view the file, Then that PR's marks are drawn dimmer than ready PRs. With drafts excluded, its marks do not appear
- AS-008: Given an open PR that renamed the file I am viewing (my copy has the old path), When I view it, Then that PR's changes appear on my file
- AS-009: Given the overlay is showing labels, When I press the virtual-text toggle (default `<leader>rv`), Then the labels disappear and the gutter marks stay
- AS-010: Given 3 open PRs touch the current file, When my statusline reads lookout's status, Then it shows `⎇ 3 PRs`

### US2: [P1] Inspect and navigate the PRs touching a file

**As a** developer who has noticed PR marks in a file
**I want to** jump between PR-touched regions, peek at a PR's version of the code, and list every PR touching the file
**So that** I understand what each PR does to this code without leaving the file

**Why this priority:** Without inspection and navigation the overlay is a signal you can't act on. It ships with the overlay in the first delivery step.

**Acceptance Scenarios:**
- AS-011: Given a file with three PR-touched regions and the cursor above the first, When I press `]p` three times, Then the cursor visits each region in file order. `[p` visits them in reverse
- AS-012: Given the cursor on a line touched by #142, When I press `<leader>rp`, Then a float opens titled `#142 refactor auth · alice · 2d ago` that shows the PR's version of the hunk diffed against my current lines
- AS-013: Given a peek float on a line touched by two PRs, When I press `<Tab>` / `<S-Tab>`, Then the float cycles between the two PRs. `y` copies the shown PR's URL, `o` opens a full review of that PR at this file and line, and `q` or `<Esc>` closes the float
- AS-014: Given a file touched by 4 open PRs, When I press `<leader>rP`, Then a picker lists the 4 PRs with title, author, last-updated time and added/removed line counts, and previews each PR's hunks in this file

### US3: [P1] The overlay never gets in my way when things fail

**As a** developer whose network, GitHub access or repository setup is sometimes broken
**I want** the overlay to degrade quietly and tell me once what went wrong
**So that** a failing background feature never interrupts my editing

**Why this priority:** The overlay runs passively in every buffer. If it fails noisily or blocks the editor, the whole plugin is unusable.

**Acceptance Scenarios:**
- AS-015: Given the overlay showed data from a refresh 9 minutes ago, When the next refresh fails (network, rate limit, GitHub error), Then the last good marks stay on screen and the statusline reads `⎇ 3 PRs · stale 9m`
- AS-016: Given two refreshes fail for the same reason in one Neovim session, When the second one fails, Then no second notification appears (one notification per error kind per session)
- AS-017: Given the GitHub CLI is missing, or the repository has no GitHub remote, When I open files in it, Then the overlay switches off for that repository with no notification, and the health check explains why
- AS-018: Given a refresh is running, When another refresh is triggered (focus gain, buffer entry or manual), Then it joins the running refresh and no second refresh starts
- AS-019: Given a PR was force-pushed and a commit lookout needs no longer exists, When the overlay maps that PR, Then lookout re-downloads the PR once. If the commit is still missing, it reports `object_missing` once and leaves other PRs unaffected
- AS-020: Given I leave a buffer while its overlay is still being computed, When the computation finishes, Then the result is thrown away and nothing is drawn into another buffer

### US4: [P1] Review an open PR in a dedicated tab without checking it out

**As a** reviewer
**I want to** open any open PR in a new Neovim tab with a file/thread summary on the left and the diff drawn over the file on the right
**So that** I can review with my editor's highlighting and navigation, without touching my working tree or window layout

**Why this priority:** The review tab is the other half of the product. Second in delivery order, and needed by every later review feature.

**Acceptance Scenarios:**
- AS-021: Given I am on a branch with an open PR, When I run `:Review`, Then a new tab opens on that PR and my existing tabs and windows are unchanged
- AS-022: Given an open PR #142 that is not checked out, When I run `:Review 142`, `:Review #142` or `:Review <PR URL>`, Then a review of #142 opens. Its file buffers show the PR's content and are read-only
- AS-023: Given open PRs that request my review, PRs I authored, and others, When I run `:Review pick`, Then the picker lists review-requested PRs first, then mine, then the rest
- AS-024: Given a review tab is open, When I look at the left panel, Then it shows: PR number and title; author → base branch, check status and checkout state; a collapsible description; files with viewed status, change type, added/removed counts and thread counts; generated files collapsed into one line; open and resolved threads; pending drafts; outdated drafts; and a collapsible commit list. Every line has an action
- AS-025: Given a file in the right pane in inline mode, When I view a change, Then deleted lines appear above the change without shifting the file's line numbers, added lines are highlighted, changed words inside a line are highlighted, and runs of more than 3 unchanged lines of context are folded
- AS-026: Given the cursor at a line in inline mode, When I press `t`, Then the pane becomes a side-by-side diff (base left, head right) with the cursor line and folds carried over. `t` again switches back
- AS-027: Given an unviewed file under the cursor in the panel, When I press `<Space>`, Then the file is marked viewed, the panel header count goes up (`3/7 viewed`), and the cursor moves to the next unviewed file
- AS-028: Given a file I marked viewed, When the PR's head changes that file's content, Then its viewed mark becomes "changed since you viewed it". Files the push did not change keep their viewed mark
- AS-029: Given a commit in the panel's commit list, When I press `<CR>` on it, Then the review narrows to that commit's changes. `<BS>` widens it back to the whole PR
- AS-030: Given a read-only PR file at line 40, When I press `gF`, Then the same path opens in my working tree at the matching line, with LSP available
- AS-031: Given a review tab is open, When my tab line or statusline reads lookout's review status, Then it shows `#142 · 3/7 · 1 draft` (PR, viewed/total files, draft count)
- AS-032: Given a PR number that does not exist, When I run `:Review 99999`, Then no tab opens and one message says the PR was not found
- AS-033: Given a review tab, When I press `q` in the panel or run `:Review close`, Then the tab closes and the rest of my layout is unchanged

### US5: [P1] Review a PR with real files: checked out or in a private worktree

**As a** reviewer who wants LSP, go-to-definition and editing on the PR's code
**I want to** review a PR I have checked out against the real files, or get a private checkout of it in one command
**So that** I can navigate, run and fix the code under review without disturbing my own branch

**Why this priority:** Part of the read-only review delivery step. Snapshot review lacks LSP on the PR's code, so this mode is needed for serious reviews.

**Acceptance Scenarios:**
- AS-034: Given the PR branch is checked out in my working tree, When I run `:Review`, Then the right pane shows the real files, editable and savable, with LSP attached, and the panel header says `checked out`
- AS-035: Given my checked-out branch has 2 local commits the PR lacks and the PR has 1 commit I lack, When the review opens, Then the panel shows `⚠ local +2 / PR +1 (reviewing PR head)`, and new comments anchor to the PR's pushed head, not to my local lines
- AS-036: Given a snapshot review of #142, When I run `:Review worktree`, Then lookout creates a private, detached checkout of #142 that it manages and reopens the review on it as checked out. My current branch, index, stash and working tree stay unchanged
- AS-037: Given creating the private checkout fails, When I run `:Review worktree`, Then one message explains the failure and the snapshot review stays open and usable

### US6: [P2] Read, reply to and resolve GitHub review threads

**As a** reviewer or PR author
**I want to** see existing GitHub review threads where they apply, read them, reply and resolve them from Neovim
**So that** the review conversation happens next to the code

**Why this priority:** Third delivery step (GitHub). Priority confirmed in clarification: the first release is read-only.

**Acceptance Scenarios:**
- AS-038: Given a PR with open, resolved and pending (my draft) threads, When I view a file in the review tab, Then each thread line shows a gutter mark that tells open, resolved and pending apart, and `]t` / `[t` move between threads and drafts
- AS-039: Given the cursor on a line with a thread, When I press `K`, Then a float shows the thread. On a line without a thread, `K` does what my LSP hover does
- AS-040: Given a thread in the panel, When I press `<CR>`, Then a thread view opens with the conversation rendered as markdown and a reply area. `<C-s>` posts my reply to GitHub immediately and `<C-r>` toggles the thread's resolved state
- AS-041: Given GitHub refuses my reply or resolve, When I submit it, Then one message shows GitHub's reason (for example, no permission or a locked conversation). A refused reply's text stays in the reply area and is saved like a draft, so it is still there after a restart and I can retry or copy it. After a refused resolve toggle, the thread shows the resolved state GitHub actually has

### US7: [P2] Write draft comments that survive restarts and code changes

**As a** reviewer who reviews in more than one sitting
**I want** my unsent comments saved, resumed and kept attached to the right code as the PR changes
**So that** I never lose review work and never post a comment against the wrong lines

**Why this priority:** Third delivery step. Priority confirmed in clarification.

**Acceptance Scenarios:**
- AS-042: Given the cursor on a line (or a visual range), When I press `c`, Then a composer opens below the line, titled `path:range (side)` and showing up to 5 lines of the code. `S` opens the same composer prefilled as a suggestion with the selected lines, and `C` opens a file-level comment
- AS-043: Given an open composer, When I save (`<C-s>` or `:w`), Then the draft is stored. Closing with `q` keeps the draft and `:q!` discards it. A composer closed with nothing written keeps no draft. Commenting again on the same range resumes the existing draft
- AS-044: Given saved drafts, When I quit Neovim and open the same PR review later from any worktree of the repository, Then every draft is present
- AS-045: Given a draft on lines that a new push moved but did not change, When the review refreshes, Then the draft follows the lines without notice and shows a `↷` mark
- AS-046: Given a draft on lines that a new push deleted, When the review refreshes, Then the draft moves to the panel's Outdated section with its original code quoted, where I can edit it, delete it, or turn it into a file-level comment, which keeps the quoted code and, for a suggestion, the lines it proposed

### US8: [P2] Submit a review exactly once

**As a** reviewer
**I want to** send all my drafts as one GitHub review with Comment, Approve or Request changes
**So that** the author gets one coherent review, and a flaky connection never loses or duplicates it

**Why this priority:** Third delivery step. Priority confirmed in clarification.

**Acceptance Scenarios:**
- AS-047: Given 3 drafts, When I press `s` in the panel, Then a submit view lists the 3 drafts and a body editor and offers Comment, Approve and Request changes
- AS-048: Given I authored the PR, or the PR is merged or closed without merging, When the submit view opens, Then Approve and Request changes are not offered
- AS-049: Given one draft is on lines GitHub cannot place an inline comment on (outside the diff) or on a whole file, When the submit view opens, Then before I confirm it shows that this draft will go into the review body as `path:line` with the quoted code, and after submission that text is in the review body
- AS-050: Given GitHub rejects the submission, When the response arrives, Then nothing was posted (all or nothing), every draft is still stored, and the reason is shown for each rejected thread
- AS-051: Given the submission's outcome is unknown (timeout or lost connection), When I submit again, Then lookout first checks my reviews on the PR. If one matches the earlier attempt, it marks the drafts as submitted without posting. If some of my reviews cannot be read and may be that attempt, or the GitHub CLI is logged in as someone else than the attempt was written as, it posts nothing and says so. Otherwise it posts once
- AS-052: Given a successful submission, When the success response arrives, Then the submitted drafts are cleared and the panel shows 0 pending

### US9: [P2] Find which PR introduced a line

**As a** developer reading merged code
**I want to** ask "which PR brought this line in?" from the line itself
**So that** I can read the reasoning and discussion behind existing code

**Why this priority:** Fourth delivery step (merged code). Priority confirmed in clarification.

**Acceptance Scenarios:**
- AS-053: Given the cursor on a line last changed by a commit merged through PR #120, When I press `<leader>rb`, Then the peek float shows PR #120, and `o` opens a review of #120
- AS-054: Given a line last changed by a commit pushed directly with no PR, When I press `<leader>rb`, Then the float shows the commit, and `o` opens a review of that commit
- AS-055: Given I already looked up the PR for a commit, When I look up any line from that commit again, Then the answer comes back without asking GitHub again, including in later sessions

### US10: [P2] Review a merged PR or a single commit

**As a** developer catching up on or auditing past changes
**I want to** open a merged PR or a single commit in the same review tab
**So that** I review history with the same tools as open PRs

**Why this priority:** Fourth delivery step. Priority confirmed in clarification.

**Acceptance Scenarios:**
- AS-056: Given PR #120 is merged, When I run `:Review 120`, Then the review opens with the header `merged by bob · 3d ago` and no Approve or Request changes option
- AS-057: Given a commit SHA, When I run `:Review <sha>`, Then the review shows that commit's changes with its message in the header
- AS-058: Given a review of a target with no PR (a commit, a direct push, or a branch without a PR), When I comment, Then the comments are local notes, and `y` in the panel copies all of them as markdown with `path:line` and the quoted code
- AS-059: Given PR #130 was closed without being merged, When I run `:Review 130`, Then the review opens read-only like a merged-PR review, with the header `closed without merging by <who> · <when>`, its threads visible, and Comment as the only submission option (no Approve or Request changes)

### US11: [P2] Catch up on what landed since I last looked

**As a** developer returning to a branch (usually the default branch)
**I want to** review everything merged since my last catch-up, grouped by PR
**So that** I keep up with the codebase without re-reading what I have already seen

**Why this priority:** Fourth delivery step. Priority confirmed in clarification.

**Acceptance Scenarios:**
- AS-060: Given I am on the default branch and caught up before, When I run `:Review`, Then the review covers the changes from my last-look point to the current head, and the panel shows each PR merged in that range as a section with its files
- AS-061: Given I never caught up on this branch, When I run `:Review` on it, Then I first choose a start point from a list of recent merges
- AS-062: Given a catch-up review, When I run `:Review done` or press `D` in the panel, Then my last-look point for this branch moves to the reviewed head, and the next catch-up starts there
- AS-063: Given any branch, When I run `:Review since <rev>`, Then a catch-up review opens from `<rev>` to the head, whatever the stored last-look point is

### US12: [P2] See only what changed in a PR since my last review

**As a** reviewer re-reviewing a PR after the author pushed
**I want to** see just the changes since the head I last reviewed
**So that** a re-review takes minutes, not a full re-read

**Why this priority:** Fourth delivery step. Priority confirmed in clarification.

**Acceptance Scenarios:**
- AS-064: Given I reviewed #142 at an earlier head and the author has since pushed 3 commits, When I open the review, Then the panel shows `↻ 3 commits since your last look [i]`
- AS-065: Given that line, When I press `i`, Then the review shows only the changes between my last-reviewed head and the current head, limited to the PR's files
- AS-066: Given the PR was rebased since my last review (my old head is not an ancestor of the new head), When I open the interdiff, Then the header says the PR was rebased and that the interdiff includes base-branch changes

### US13: [P2] Review my own branch before it has a PR

**As a** developer preparing a branch for review
**I want to** review my branch's changes against where it left the base branch, in the same tab
**So that** I find problems before anyone else sees the PR

**Why this priority:** Fourth delivery step. Priority confirmed in clarification.

**Acceptance Scenarios:**
- AS-067: Given I am on a non-default branch with no open PR, When I run `:Review`, Then a review opens covering the changes from the branch's merge base to its head, with real files on the right
- AS-068: Given a branch review, When I comment, Then the comments are local notes that I can copy as markdown with `y` (as in AS-058)
- AS-069: Given my branch has uncommitted changes, When I open a branch review, Then the review covers the changes from the merge base to what I have now, uncommitted and unsaved edits included (as the overlay does), so the diff matches the real files on screen. Viewed marks and local notes anchor to this changing content and are relocated like drafts when it changes

### US14: [P3] Ask an agent about code under review, with PR-aware context

**As a** reviewer who uses an agent through relay.nvim
**I want** relay's keys in review buffers and peek floats to send references that say which PR, which side and which commits I am looking at
**So that** the agent answers about the right code, and it never takes GitHub comments for my words

**Why this priority:** Fifth delivery step. relay is optional, and the review is useful without an agent.

**Acceptance Scenarios:**
- AS-070: Given relay is installed and I am in a checked-out review file (or a catch-up or branch review on real files), When I send a selection of lines 40-62 with relay's keys, its commands or its basket, Then the agent receives a reference to lines 40-62 of the file I am in (named relative to the agent's directory when under it, else by its absolute path; its lines as text when it has unsaved edits) plus a context line naming the PR number, title, author, base commit and head commit, and how to see that diff
- AS-071: Given relay is installed and I am in a read-only PR file, When I send a selection, Then the agent receives text whose origin is `#142:src/auth.ts:40-62 (head <sha>)`, the hunk as a diff, and the same context line
- AS-072: Given I send a GitHub thread, When the agent receives it, Then every quoted comment is introduced as `Written by @<author> on GitHub, not by me:`
- AS-073: Given relay is not installed, When I use lookout, Then every other feature works and no error about relay appears

### US15: [P3] Work alongside fugitive

**As a** fugitive user
**I want** lookout's read-only buffers and blame lookups to work with fugitive's commands
**So that** both tools work as one in my git workflow

**Why this priority:** Fifth delivery step. A soft integration that nothing else depends on.

**Acceptance Scenarios:**
- AS-074: Given fugitive is loaded, When I open a read-only PR file in a review, Then fugitive's diff-split and browse commands work in that buffer
- AS-075: Given a fugitive blame buffer, When I press `<leader>rb` on a line, Then the PR for that line is shown as in AS-053
- AS-076: Given fugitive is not installed, When I use lookout, Then every lookout feature still works

### US16: [P1] Diagnose my setup

**As a** developer whose overlay is silent
**I want** a health check that says what lookout needs and what is missing
**So that** I can fix my setup without reading source code

**Why this priority:** Moved to P1 in clarification: P1 scenario AS-017 switches the overlay off quietly and relies on the health check to explain why, so the first release needs it. It matters most when something is already wrong.

**Acceptance Scenarios:**
- AS-077: Given the GitHub CLI is missing or not authenticated, or the repository has no GitHub remote, When I run `:checkhealth lookout`, Then the report names that problem and how to fix it
- AS-078: Given a correct setup, When I run the health check, Then it reports OK for the GitHub CLI, its authentication, the GitHub remote and the Neovim version, and reports whether the optional relay and fugitive integrations are active

---

## Functional Requirements

### Core Requirements

**Overlay**

- FR-001: System MUST show, for each open PR that changes the current file (under its current path or a previous path), a gutter mark on every line the PR changes, mapped onto the lines currently in the buffer, unsaved edits included
- FR-002: System MUST tell three mapping outcomes apart visually: exact (the PR's lines are unchanged locally), nearby (rewritten locally; dimmed, on the replacement region) and insert (a pure addition, marked on the line it follows)
- FR-003: System MUST color marks by PR state: open, draft (dimmer) and authored by me
- FR-004: System MUST show at most one label per PR region, on the first line of that region, naming the PR number and either author and title or the count of added lines. When more PRs share the line it adds `+N`
- FR-005: System MUST let the user toggle the labels without affecting the gutter marks
- FR-006: System MUST exclude from the overlay the open PR whose branch is currently checked out
- FR-007: System MUST include draft PRs by default and let the user exclude them
- FR-008: System MUST refresh PR data when Neovim regains focus, when a buffer is entered and the data is older than a configurable interval (default 120 s), and on `:Review refresh`
- FR-009: System MUST recompute a buffer's marks when the buffer is entered, after a refresh, and 150 ms after the last edit
- FR-010: System MUST consider at most a configurable number of open PRs (default 200). When a repository has more open PRs than the limit, System MUST keep the most recently updated ones. It MUST NOT notify about the hidden ones; instead the health check and the `:Review pick` header MUST show the count, in the form `showing 200 of 340 open PRs`
- FR-011: System MUST provide region navigation (`]p` / `[p`), a peek float (`<leader>rp`) that shows the PR's version diffed against the current lines and cycles the PRs on the line, and a picker of PRs touching the file (`<leader>rP`) with title, author, last-updated time, added/removed counts and a hunk preview
- FR-012: System MUST expose for the statusline the number of open PRs touching the current file and, when the last refresh failed, the age of the data shown in minutes

**Review targets and commands**

- FR-020: System MUST support exactly these review targets: an open PR (read-only snapshot or checked out), a merged PR, a PR closed without merging, a single commit, a catch-up since the last look on a branch, and a branch without a PR
- FR-021: `:Review` with no argument MUST pick the target from repository state: the open PR of the current branch if one exists; otherwise a catch-up on the default branch; otherwise a branch review
- FR-022: `:Review` MUST accept a PR number (with or without `#`), a PR URL, a commit SHA, `since [<rev>]`, `pick`, `worktree`, `refresh`, `close` and `done`, and MUST reject any other argument with one message that lists the accepted forms
- FR-023: A PR given by number or URL MUST open as an open-PR, merged-PR or closed-PR review according to its state on GitHub. A closed-PR review is read-only like a merged-PR review, its header says `closed without merging by <who> · <when>`, and its threads are shown
- FR-024: `:Review pick` MUST list open PRs with review-requested-from-me first, then PRs I authored, then the rest

**Review tab**

- FR-030: System MUST open each review in a new tab and MUST NOT change the user's other tabs or windows
- FR-031: The panel MUST show the header lines (target identity, author and base or merge info, checks status, checkout state), the divergence warning and the "commits since your last look" line only when they apply, and these sections: description, files, threads, pending drafts, outdated drafts, commits. Sections MUST be collapsible, and every line MUST have an action
- FR-032: System MUST collapse generated files into a single panel line by default. Generated files are those the repository marks as generated, plus well-known lockfiles
- FR-033: System MUST show diffs inline over the file by default, with deleted lines shown without changing the file's line numbers, word-level highlighting of changed parts, and folding of unchanged runs of more than 3 lines of context. It MUST offer a side-by-side mode that keeps the cursor line and folds when toggled
- FR-034: System MUST show read-only content for targets not checked out, and the real, editable files for targets that are checked out
- FR-035: System MUST track viewed state per file, tied to that file's content at the reviewed head. It MUST show a file whose content changed after it was viewed as "changed since you viewed it", and MUST offer "toggle viewed and go to next unviewed" and "next unviewed file"
- FR-036: System MUST let the user narrow a review to one commit and widen it back
- FR-037: System MUST provide, inside the review tab: next/previous hunk (`]c`/`[c`), file (`]f`/`[f`), unviewed file (`]u`) and thread or draft (`]t`/`[t`); thread peek with LSP-hover fallback (`K`); open the same path and line in the working tree (`gF`); inline/split toggle (`t`); open in browser (`gx`); help (`g?`); submit (`s`); refresh (`R`); interdiff (`i`); mark caught up (`D`); expand the inline diff in the panel (`=`)
- FR-038: System MUST expose for the tab line and statusline a review summary of the form `#<n> · <viewed>/<total> · <k> draft(s)`
- FR-039: For a checked-out open PR whose local branch differs from the PR's pushed head, System MUST show the counts of local-only and PR-only commits, and MUST anchor new GitHub comments to the pushed head
- FR-040: `:Review worktree` MUST turn a snapshot review into a checked-out review on a private, detached checkout that lookout manages, leaving the user's own checkout untouched

**Threads, drafts and submission**

- FR-050: System MUST show GitHub review threads on their lines, telling open, resolved and pending (draft) apart, with a peek and a full thread view. A thread or comment it could not read MUST be told where threads are shown, never left out silently
- FR-051: System MUST post thread replies immediately and MUST let the user toggle a thread's resolved state. When GitHub refuses a reply or a resolve toggle, System MUST show one message with GitHub's reason, MUST keep a refused reply's text in the reply area and persist it like a draft (it survives restarts and can be retried or copied), and MUST show the resolved state GitHub actually has after a refused toggle
- FR-052: System MUST support line, range, suggestion (prefilled with the selected lines) and file-level drafts. Saving and closing keep a draft unless it says nothing (no text and, for a suggestion, no change), an explicit discard deletes it, and commenting again on the same range resumes its draft
- FR-053: When the PR head changes, System MUST relocate every draft: one whose lines moved follows them and gets a "moved" mark; one whose lines are gone becomes outdated and is listed with its original code. An outdated draft can be edited, deleted or posted as a file-level comment. A submission MUST place a draft that followed its lines on the lines it stands on now. A draft MUST NOT be silently placed on different code
- FR-054: Submission MUST post all drafts and the body as one review with Comment, Approve or Request changes, all or nothing
- FR-055: System MUST NOT offer Approve or Request changes on a PR the user authored, on a merged PR, or on a PR closed without merging. On a closed PR, Comment is the only submission option
- FR-056: Before the user confirms, System MUST show which drafts GitHub cannot place inline. In the submitted review it MUST put each of them in the body as `path:line` with the quoted code, a comment on a whole file as `path` (GitHub takes none of those in a review, ADR-0033). No draft may be lost
- FR-057: System MUST clear drafts only after GitHub confirms success. After an unknown outcome it MUST check for the earlier review before posting again, so a review is never posted twice. Two reviews that differ only in their inline comments MUST NOT be taken for each other. While it cannot tell whether the earlier review is there, it MUST NOT post
- FR-058: On review targets with no PR, comments MUST be local notes that can be copied as markdown with `path:line` and quoted code

**Merged code**

- FR-060: System MUST find the PR that introduced the commit last changing the cursor line, show it in the peek float, fall back to the commit when there is no PR, and open a review of either
- FR-061: System MUST keep, per branch, a last-look point. A catch-up review covers the range from that point to the head and groups changes by merged PR. Marking a catch-up done moves the point to the reviewed head
- FR-062: On first catch-up for a branch, System MUST let the user choose the start point from a list of recent merges
- FR-063: For an open PR reviewed before, System MUST offer the interdiff between the last-reviewed head and the current head, limited to the PR's files, and MUST say so when a rebase means the interdiff includes base-branch changes
- FR-064: A branch review MUST cover the branch's changes from its merge base with the base branch up to the current working state, uncommitted and unsaved edits included, so the diff matches the real files on screen. Viewed marks and local notes in a branch review MUST be relocated as that content changes, with the same moved/outdated rules as drafts (FR-053)

**Safety and errors**

- FR-070: System MUST NOT check out, switch, create, move or delete the user's branches or tags, and MUST NOT stash, reset or change the index or working tree. Saving a real file the user is editing is the user's own action. The only things lookout writes are its private references, its private state and its private checkouts
- FR-071: Every failure MUST reach the user as one human-readable line drawn from a closed set of error kinds: not a git repository; no GitHub remote; GitHub CLI missing; GitHub CLI not authenticated; rate limited (with the reset time); fetch failed; PR not found; object missing; submission rejected (per thread); submission outcome unknown; private checkout failed; reply or resolve refused (with GitHub's reason); local operation failed (a write of lookout's own state, a move of its private references, a state-lock wait that runs out, or a local git command that fails outside the kinds above). That is 13 kinds
- FR-072: Background (overlay) failures MUST NOT interrupt the user: at most one notification per error kind per session, last good data kept, staleness shown in the statusline
- FR-073: When the GitHub CLI is missing or the repository has no GitHub remote, System MUST switch the overlay off for that repository without notifying
- FR-074: When a needed commit is missing (for example after a force-push), System MUST re-download once before reporting `object missing`
- FR-075: All keys MUST be individually remappable or disableable
- FR-076: System MUST pick the GitHub repository it talks to for the current checkout. If the checkout has a remote for the repository that `origin` was forked from, System MUST use that repository's PRs for the overlay and `:Review`; otherwise it MUST use `origin`. A per-repository setting MUST override this choice

### Data Requirements

- FR-100: Viewed marks, drafts, local notes, refused thread replies, submission records, last-reviewed heads and last-look points MUST persist across Neovim restarts and MUST be shared by every worktree of the same repository
- FR-101: Each persisted write MUST be all or nothing: an interrupted write leaves the previous state intact
- FR-102: Before posting a review, System MUST record what it is about to submit, so an unknown outcome can be resolved on the next attempt. The record is cleared once the outcome is known
- FR-103: Downloaded PR content for PRs that are no longer open MUST be removed on the next refresh. A refresh MUST download content only for PRs whose head changed since the previous refresh
- FR-104: Commit → PR lookups MUST be remembered permanently by commit: the PR that merged a commit never changes. A commit can enter further PRs, so a later answer is joined to the stored one
- FR-105: A draft MUST keep, with it, enough of the code it was written against to quote that code when it becomes outdated
- FR-106: Review state (drafts, viewed marks, local notes) of PRs that close or merge MUST be kept indefinitely, so merged-PR reviews keep their viewed marks and unsent drafts are never lost. On the first refresh after a PR closes or merges, System MUST remove that PR's private checkout automatically if that loses no work of the user's. A private checkout with uncommitted changes, with files git ignores, with a file that has unsaved edits in any Neovim whose swap files can be found, or with commits that no branch, tag or other reference holds, MUST be kept and MUST be listed by the health check
- FR-107: Local notes on targets with no PR MUST be copyable as markdown and MUST persist across sessions like drafts. They are found again by target: by commit SHA for a commit review; by branch for a branch review, where notes follow the code as the branch moves and notes whose lines are gone are listed as outdated (FR-053 rules); and by branch plus start point for a catch-up, until that catch-up is marked done

### Integration Requirements

- FR-150: System MUST reach GitHub and GitHub Enterprise only through the user's existing, authenticated GitHub CLI, and MUST NOT ask for or store credentials of its own
- FR-151: When relay.nvim is present, relay's own keys, commands and basket in review buffers and peek floats MUST send PR-aware references (FR-152). lookout MUST NOT add keys of its own for this
- FR-152: A PR-aware reference MUST carry the PR number, title, author, base and head commits and a way to view that diff. Read-only content MUST be sent as text with an origin `#<n>:<path>:<range> (head <sha>)` and the hunk. GitHub-authored text MUST be attributed as `Written by @<author> on GitHub, not by me:`
- FR-153: System MUST NOT write, post or draft comments on behalf of an agent
- FR-154: When fugitive is loaded, read-only git-content buffers MUST work with fugitive's diff-split and browse commands, and blame-to-PR MUST work in fugitive's blame buffers. Without fugitive every feature MUST still work
- FR-155: System MUST provide a health check that reports the GitHub CLI and its authentication, the GitHub repository in use (FR-076), the Neovim version, the state of the optional relay and fugitive integrations, how many open PRs are hidden by the limit (FR-010), and every private checkout kept because removing it would lose work (FR-106)

---

## Non-Functional Requirements

### Performance

- NFR-001: No git or GitHub operation started by lookout may block editor input. All such work MUST run in the background
- NFR-002: Overlay marks MUST appear, at p95 on the benchmark (a 2,000-line file touched by 5 PRs, in a repository with 200 open PRs, using a stand-in GitHub CLI so network time is excluded): within 50 ms of entering a buffer when PR data and its hunks are cached; within 300 ms of entering a buffer on a hunk cache miss; and within 30 ms after the 150 ms edit pause ends
- NFR-003: Concurrent refresh triggers MUST start at most one refresh at a time; later triggers join the running one
- NFR-004: Automatic refreshes on buffer entry MUST happen at most once per refresh interval (default 120 s)
- NFR-005: At p95 on the same benchmark (network time excluded), a review tab's panel MUST be visible within 500 ms of `:Review` and its first file diff within 1 s, and a refresh of the PR index for 200 open PRs MUST finish within 2 s
- NFR-006: Work for a buffer the user has left MUST be cancelled or thrown away, never drawn

### Security

- NFR-010: lookout MUST NOT store, log or prompt for GitHub credentials
- NFR-011: lookout MUST NOT change user-owned git state (FR-070). Its writes MUST stay within its private references, its private state directory and its private checkouts
- NFR-012: Text written by others on GitHub and quoted to an agent MUST always be attributed to its author (FR-152)
- NFR-013: Approve and Request changes MUST be impossible on one's own PR, on merged PRs and on PRs closed without merging, in every submission path

### Reliability

- NFR-020: A persisted-state write interrupted at any point (crash, kill, power loss) MUST leave state readable: the previous version or the new one, never a corrupt mix
- NFR-021: A review MUST never be posted twice, and drafts MUST never be lost because a submission failed or its outcome is unknown
- NFR-022: Every lookout operation MUST end in a result or one visible error. None may hang silently. A call that runs past its timeout counts as failed: GitHub API calls after 30 s, `git fetch` of PR heads after 120 s, local git commands after 10 s. A review submission still unanswered after 60 s counts as outcome unknown (FR-057). Each timeout MUST be configurable
- NFR-023: Two Neovim sessions (possibly in different worktrees) writing the same review's state at once MUST NOT lose drafts. Each save MUST re-read the stored state and merge item by item (each draft, viewed mark, note), so different items written by both sessions survive. When both sessions edited the same draft, the later save wins and the other session gets one message saying so. Neither session is blocked or made read-only
- NFR-024: Supported platforms: Neovim 0.10, stable and nightly on Linux; Neovim stable on macOS

---

## Success Criteria

Measurable outcomes that define "done":

- SC-001: 100% of generated cases pass in the seeded property suite for line mapping: with no local changes every PR hunk maps exact to its original range; mapped ranges stay inside the buffer and keep their order; a hunk whose lines no local change touches maps exact; relocating an anchor through change A then change B gives the same result as through A and B combined
- SC-002: 0 changes to the user's branches, tags, index, stash or working tree across the whole integration suite, checked by comparing repository state before and after every test
- SC-003: 0 duplicate reviews and 0 lost drafts across all submission tests, including rejected, timed-out and connection-lost submissions followed by a retry
- SC-004: 100% of saved drafts are present after a Neovim restart and from a second worktree of the same repository, including when two sessions save different drafts of the same review at the same time (NFR-023)
- SC-005: 100% of drafts that GitHub cannot place inline appear in the submitted review body with `path:line` and quoted code
- SC-006: With N ≥ 2 simultaneous refresh triggers, exactly 1 refresh runs (100% of orchestrator tests)
- SC-007: With refresh failing, 100% of the last good marks stay displayed, the statusline shows staleness in whole minutes, and at most 1 notification per error kind is shown per session
- SC-008: Each of the 13 error kinds in FR-071 has exactly one human-readable message, and each is triggered and asserted by at least one test
- SC-009: Latency targets from NFR-002 and NFR-005 are met at p95 in a benchmark repository with 200 open PRs: buffer entry 50 ms cached / 300 ms on a hunk cache miss, edit remap 30 ms, tab panel 500 ms, first file diff 1 s, index refresh 2 s (2,000-line file, 5 touching PRs, network excluded)
- SC-010: The test suite passes on every platform in NFR-024 (4 configurations)
- SC-011: All 78 acceptance scenarios in this spec have an automated test, or a documented manual check where only a person can judge the result (for example, color)

**Measurement approach:** Pure behavior (mapping, relocation, panel content, inline rendering, submission split, GitHub response parsing) is checked by seeded property tests and golden tests that need no editor state. Orchestration (single refresh, interval, caching, staleness, submission idempotency) is checked against fake effects. End-to-end behavior runs in temporary git repositories with a local stand-in "origin" that has PR heads, and a stand-in GitHub CLI that answers from recorded responses, with real buffers. The SC-002 check compares refs, index, stash and working tree before and after each test. Latency is measured on the benchmark repository once the targets are set.

---

## Out of Scope

Explicitly NOT part of this feature:

- OOS-001: Comments written, posted or drafted by an agent, and any automated agent first-pass review
- OOS-002: Any integration with Loom
- OOS-003: Forges other than GitHub (GitLab, Bitbucket, Gitea and others). GitHub Enterprise is in scope through the same CLI
- OOS-004: Creating, merging, closing or editing PRs (title, description, labels, reviewers, assignees). This is absent from the settled design
- OOS-005: (withdrawn 2026-12-30) Changes to relay.nvim. relay.nvim now asks lookout what a review file sends (ADR-0036)
- OOS-006: Switching, checking out, stashing or resetting in the user's own checkout. Real-file review of a PR not checked out happens only in lookout's private checkouts
- OOS-007: Character-level precision in the overlay. The overlay is line-level; word-level highlighting exists only in the review tab
- OOS-008: Showing the PR you are currently on in the overlay
- OOS-009: Requiring fugitive or relay. Both are optional
- OOS-010: Syncing drafts with GitHub's web "pending review". Drafts stay local until submitted
- OOS-011: Neovim versions below 0.10, and platforms outside NFR-024 (Windows is not in the supported matrix)

---

## Open Questions

Questions requiring stakeholder input before finalizing:

None. All eleven were resolved with the user on 2026-12-11 (details in `clarifications/log.md`):

1. Scenario priorities: the drafted priorities stand (US1-US5 P1, US6-US13 P2, US14-US15 P3), except that the health check (US16) moves to P1 because AS-017 relies on it
2. Latency targets: NFR-002, NFR-005, SC-009
3. Timeouts per kind, configurable: NFR-022
4. Concurrent writers merge item by item: NFR-023
5. Fork workflow uses the upstream repository, overridable: FR-076
6. Above the PR limit, the most recently updated are kept and the hidden count is shown quietly: FR-010
7. Closed, unmerged PRs open read-only like merged PRs, Comment only: AS-059, FR-023, FR-055
8. Branch review includes the working tree: AS-069, FR-064
9. Review state kept indefinitely; clean private checkouts removed automatically: FR-106
10. Local notes persist, keyed by target: FR-107
11. Refused reply or resolve shows GitHub's reason and keeps the reply durably: AS-041, FR-051

---

## Dependencies

External factors this feature depends on:

- Neovim 0.10 or later
- A git repository with a remote hosted on GitHub or GitHub Enterprise
- The GitHub CLI, installed and authenticated by the user (lookout's only route to GitHub)
- Read access to the repository's open PRs. Write access is needed to post replies, resolve threads and submit reviews, as GitHub grants it
- Optional: relay.nvim, for agent questions with PR-aware references
- Optional: vim-fugitive, for buffer interop and blame-buffer lookups
- The user's own LSP and treesitter setup, used unchanged on real files

---

## Risks

Known risks and mitigation thoughts (not solutions):

| Risk | Impact | Mitigation Direction |
|------|--------|---------------------|
| Line mapping places PR marks or drafts on the wrong lines after heavy local changes | High | Mark as "nearby" or "outdated" instead of "exact" whenever unsure; check the mapping laws with property tests |
| GitHub rate limits in large organizations or busy repositories | Med | Keep the last good data, show staleness and the reset time, refresh only when stale, download only changed PRs |
| Force-pushes remove commits that cached data refers to | Med | Re-download once, then report one clear error for that PR only |
| A dropped connection during submission causes duplicates or lost work | High | Record the attempt before submitting and check GitHub before retrying; clear drafts only on confirmed success |
| Several sessions or worktrees write the shared review state at once | Med | All-or-nothing writes plus item-by-item merge on every save (NFR-023); a same-draft conflict is reported to the losing session |
| Repositories with hundreds of open PRs make refresh slow or the overlay noisy | Med | Configurable limit (default 200), most recently updated kept, hidden count shown in the health check and `:Review pick` (FR-010) |
| Automatic removal of a private checkout loses the user's edits or commits in it | High | Only checkouts with no uncommitted changes, no ignored files and no commits held by nothing else are removed automatically; others are kept and listed by the health check (FR-106) |
| Rebased PRs make an interdiff include unrelated base changes | Low | Say so explicitly in the review header |
| GitHub cannot place some inline comments | Med | Move them into the review body with quoted code, and show this before confirmation |

---

## Appendix: Glossary

| Term | Definition |
|------|------------|
| Review target | What a review is of: an open PR (snapshot or checked out), a merged PR, a PR closed without merging, a single commit, a catch-up since the last look, or a branch without a PR. Each is a range from a base to a head commit, plus PR details when there is a PR |
| Snapshot review | A review of an open PR that is not checked out; files are shown read-only from the PR's content |
| Checked-out review | A review of an open PR whose branch is checked out (in the user's checkout or a private checkout); files are real and editable |
| Private checkout | A detached checkout of a PR that lookout creates and manages for real-file review, apart from the user's own checkout |
| PR index | The set of open PRs and the files each one changes, from the latest refresh |
| PR hunk | One contiguous change a PR makes to a file, relative to the point where the PR branched from the code being viewed |
| Merge base | The most recent commit shared by the code being viewed and a PR's head; PR hunks are measured from it |
| Drift | The line-level difference between a file at a PR's merge base and the lines currently on screen, unsaved edits included |
| Mapping | Where a PR hunk lands in the current lines after drift: exact (same lines), nearby (lines rewritten; points at the replacement) or insert (a pure addition after a line) |
| Overlay | The per-line PR marks, labels and statusline count shown while browsing any file |
| Conflict radar | The overlay on a PR's own branch, showing the other open PRs that touch the same code |
| Peek | A float showing one PR's version of the code on the cursor line, diffed against the current lines |
| Anchor | Where a comment points: path, side, commit, line range and the code it was written against |
| Drifted | An anchor whose lines moved but still exist; the comment follows them and is marked as moved |
| Outdated | An anchor whose lines no longer exist; the comment is listed separately with its original code |
| Draft | A comment not yet posted to GitHub: line, range, suggestion or file-level |
| Suggestion | A draft that proposes replacement code for the selected lines |
| Thread | A GitHub review conversation attached to lines of a PR, which can be open or resolved |
| Local note | A comment on a review target with no PR; never posted, copyable as markdown |
| Viewed | A file marked as read in a review, tied to its content at the reviewed head; reset when that content changes |
| Last look | The per-branch point a catch-up review starts from; it moves when the user marks a catch-up done |
| Interdiff | The changes in an open PR between the head the user last reviewed and the current head |
| Generated file | A file the repository marks as generated, or a well-known lockfile; collapsed in the panel by default |
| Panel | The left side of the review tab: a summary of the target where every line is actionable |
| Inline mode | The default right-pane view: the file itself with deletions, additions and word changes drawn over it |
| Split mode | The side-by-side right-pane view: base on the left, head on the right |
| Stale | The overlay state after a failed refresh: the last good data stays shown with its age in minutes |
| Submission record | What lookout notes before posting a review, so an unknown outcome can be resolved without posting twice |
| relay | relay.nvim, an optional plugin that sends editor references to an agent and shows its replies |
| fugitive | vim-fugitive, an optional git plugin whose buffers and blame view lookout works with |

---

## Change Log

| Date | Change | Author |
|------|--------|--------|
| 2026-12-11 | Initial draft from the settled design document; interview unavailable, open points marked | specify-agent |
| 2026-12-11 | Resolved all 11 clarification markers with the user (see `clarifications/log.md`); US16 moved to P1; closed-PR target and a 12th error kind added | clarify-agent |
| 2026-12-11 | FR-071 and SC-008 amended to 13 error kinds: "local operation failed" added for failed local writes, reference moves, lock waits and local git commands, which no other kind covered. Decided by the user at the plan-alignment checkpoint ("Amend spec to 13 kinds") | architecture-agent |
| 2026-12-17 | Status set from Draft to Implemented: every clarification is resolved and v1 is built on PR #1 | review-and-fix (PR #1 round 2) |
| 2026-12-30 | FR-151 no longer forbids changes to relay.nvim, and covers its commands and basket; OOS-005 withdrawn; AS-070 names files for the agent's directory. Decided by the user ("drop that rule"); ADR-0036 | user |
