# Plan: lookout.nvim — PR overlay and review tab

**Spec:** .claude/specs/2026-12-11-lookout-nvim/spec.md
**Created:** 2026-12-11

## Summary

lookout is a Neovim plugin in Lua. It has a passive, line-level overlay of the open GitHub PRs that touch the code being browsed. It also has a fugitive-style review tab for open, merged and closed PRs, single commits, "since last look" and branches without a PR, with GitHub threads, durable drafts and exactly-once submission. The architecture is relay.nvim's functional core and imperative shell, cut by bounded context (approach A, picked at the gate). A pure `core/` holds every rule. Four orchestrators (overlay, review, comments, history) each take a narrow Ports table and share one per-repository `Session` that owns the PR index, single-flight refresh and caches. Async flows are coroutines over callback ports. State is stored one JSON file per review, merged item by item under a brief lock. Two lifecycles execute as typed reducers: review submission (LC-1) and the PR index's freshness (LC-2). Every acceptance contract that covers an editor-facing route runs through the production path: `setup`, Neovim's autocmd, key and command dispatchers, the event loop, and real git and `gh` processes (a stand-in `gh` on `PATH`). The latency budgets are acceptance contracts that the phase building the measured code turns green.

Revision 2 (plan alignment, round 1) closed eight gaps: the `:Review pick` header, the full review key set, the 13th error kind (spec amended by the user), the PR-index lifecycle, the git-write and untrusted-text owned rules, latency judged in the building phase, and acceptance through the production seams. The user's interview answers and the gate pick are unchanged.

Revision 3 (plan alignment, round 2) closed five gaps:
- **SEAM-1.** CT-2 adds the `nvim_feedkeys` seam, and AS-009 presses the toggle key, the default and a remap.
- **SEAM-2.** CT-9 adds the `nvim_exec_autocmds` seam. The unsaved-edit cases of the branch review edit the buffer and dispatch TextChanged and BufEnter. Edits reach a branch review only through `Review:buf_changed`, which the debounced callback calls.
- **OWN-1.** `orchestrator/session.lua` and `orchestrator/checkouts.lua` are named exemptions from the stale-work rule, with the reason: they draw nothing and hold no view port. The catch-all now checks that reason.
- **JUDGE-1.** A new contract, CT-15, judges the Session's share of the refresh and hunk budgets in Phase 3. It also decides FR-074 and FR-103, which Phase 3 now completes. CT-13 still judges the end-to-end figures in Phase 4.
- **NFR-023.** The lost-edit check has named triggers: every load, every save, and a re-read of every open review on FocusGained and `R`. CT-8 tests each of them.

Revision 4 (plan alignment, round 3) closed four gaps and the same classes of gap the sweep found:
- **FR-031 check status.** `PrDetail.checks` (a closed `ChecksState`) comes from the PR-detail query's `statusCheckRollup` on the head commit, is parsed in `core/gh_parse.lua`, and is rendered on the panel's byline by `core/panel.lua` from the new `PanelHeader` (AD-19). CT-5's panel goldens cover each state.
- **FR-063 recording trigger.** AD-20 names the event that records the last-reviewed head, the targets it applies to, and the per-tab interdiff baseline captured at open and at every reload, so recording never erases the baseline.
- **SEAM-1 telescope.** CT-3 and CT-4 gain telescope-loaded acceptance cases through `setup`, `nvim_feedkeys` and `nvim_cmd`, with telescope and plenary located in `tests/deps/` from a pinned lock file (AD-21). CT-3's native-backend claim now matches AD-11: no in-picker preview, the peek float after choosing.
- **OWN-1 object refetch.** FR-074 is a seventh owned rule. Its owner is `Session.read_objects`, reached only through `session:objects(need)`. Every other orchestrator's ports carry a `LocalGitPort` without object reads, so a direct read does not type and the matrix spec's catch-all scan fails it.
- **Sweep.** `PrDetail` and `PrSummary` fields are declared (the merged-by, closed-by, peek age and picker counts had no source). The reviewed head has one record, its ref, instead of a ref and a store item. The relocation trigger for drafts is named (open and `R`). The interdiff moves into Review, and the `y` key moves to Comments, so no orchestrator calls another outside AD-1's published functions. A refused reply has a defined end. Notification lines join the safe-display rule. The store-writes row lists the branch-review note writes. The peek float's `a` key is gone, because AD-10 and FR-151 let lookout add no key for relay. The misplaced stale-work exemption paragraph no longer splits the matrix table.

Nothing else changed.

Interview answers that shaped this plan:
- conform to relay, extending where needed
- correctness and no lost work is the primary axis
- coroutine async wrapper
- optional telescope with a native fallback
- one file per review with a brief lock
- strict security, plus a security-expert pass (applied: see Security & NFR Notes)
- ring-buffer log with `:Lookout log`
- no automatic retry
- test harness bootstrapped before Task population
- the submission lifecycle, plus contracts
- all four out-of-scope concerns left out: persisted hunk cache, cross-repo scheduling, a forge abstraction, syntax-aware mapping

---

## Architectural Decisions

### AD-1: Context-sliced orchestrators over a per-repository Session

**Choice:**
- **Orchestrators.** Four, in `lua/lookout/orchestrator/`: `overlay.lua`, `review.lua`, `comments.lua` and `history.lua`. Each is built from its own narrow Ports table (5 to 9 fields).
- **Session.** One `Session` per git common directory (`orchestrator/session.lua`) owns:
  - the repository facts
  - the PR index and its freshness state
  - single-flight refresh, the TTL and the rate-limit gate
  - the in-memory hunk cache
- **Communication.** Orchestrators share the Session by reference and subscribe to its `refreshed` event. They never call each other, except through three published functions:
  - `review.open_at(request, path, line)`, used by the peek `o` key and by history
  - `comments.attach(review_handle)`
  - `history.catch_up(request, cb) -> ReviewTarget`, which Review calls to resolve `:Review since [<rev>]` and the default target on the default branch (Phase 7)

  The interdiff is Review's own view (it reads the PR's objects through the Session), and copying notes is Comments' own action, so neither needs a fourth crossing.
- **Object reads.** Every read of a git commit, tree or blob goes through `session:objects(need)`, which wraps each read in `Session.read_objects` (FR-074's one refetch). The other orchestrators' ports carry a `LocalGitPort` that has no object reads (owned rule, see "Owned rules").
- **Wiring.** `init.lua` builds the real ports and wires everything.

**Why:**
- Correctness is the primary axis. Small orchestrators with small fakes make every policy testable on its own, including single-flight, staleness, generation discard and the submit state machine.
- The slices line up with the contracts.
- Parallel Waves rarely edit the same file.

**Rejected:**
- A single `app.lua`, as the design doc and relay have it. It would grow to an estimated 2000+ lines over a Ports table of about 30 effects (the rules flag 5+ deps), every fake world would need every port, and Waves would serialize on one file.
- A reactive repo store with subscribed views. It needs subscription and diff plumbing, couples every feature to one state type, and is close to the Elm style the interview declined.

### AD-2: Coroutine async over callback ports, with generation tokens

**Choice:**
- **Ports stay callback-style.** Each port function answers its callback exactly once with a `lookout.Result`.
- **`lua/lookout/async.lua`** provides:
  - `run(fn)`: starts a coroutine.
  - `await(start)`: yields until `start(cb)` answers. A second answer raises, which catches exactly-once bugs.
  - `all(starts)`: parallel awaits that keep result order.
  - `Generations`: `bump(key) -> token`, `current(key, token) -> boolean`.
- **Discarding stale work.** After every await, an orchestrator checks its token. Work for a buffer that was left or re-edited, or for a closed review, is dropped before anything is drawn (NFR-006).
- **Fast-event context.** Callbacks that arrive in fast-event context are resumed through `vim.schedule` inside `shell/process.lua`, never in the core.

**Why:** Refresh, opening a review and submit each chain 3 to 6 async steps. Read top to bottom, they keep the correctness-critical ordering visible, for example writing the submission record before the mutation. Plain-callback fakes stay as simple as relay's.

**Rejected:**
- Plain nested callbacks: they nest 4 to 6 deep, and ordering bugs hide.
- Effects as data (Elm): the most ceremony, and declined at the interview.

### AD-3: Conform to relay.nvim conventions, extended

**Choice:**
- **Layout.** relay's layout and idioms, with an `orchestrator/` directory per the architecture rule's naming:
  - `core/` pure, `shell/` I/O
  - a `Result` with a closed error set and `describe`
  - `---@class` / `---@alias` LuaLS annotations
  - one `M` table per module
- **Test runner.** relay's dependency-free `tests/run.lua`, extended three ways:
  - file arguments
  - `--junit <path>`
  - a `--filter` flag that replaces relay's positional filter
- **Test helpers.** `describe/it/eq/truthy/await/property/fixture` globals, with the seed taken from `LOOKOUT_SEED`.
- **CI.** The same GitHub Actions matrix: Linux on Neovim 0.10.4, stable and nightly; macOS stable.
- **Optional plugins** are detected, never required.

**Why:** The user owns both plugins. Shared idioms make them one codebase to read, and relay's runner already proves the hermetic `nvim -l` model.

**Rejected:**
- Byte-compatible copies of relay's files: lookout needs JUnit output and file arguments for Loom.
- A fresh structure (busted or plenary): a new dependency and a second style for no gain.

### AD-4: One JSON file per review, a brief lock, item-level revision merge

**Choice:**
- **Location.** State lives under `<git-common-dir>/lookout/`, so every worktree shares it (FR-100). Review state is in `reviews/<repo-key>/<target-key>.json`.
- **Items.** Every item carries `{id, rev, prev_rev, at, deleted, value}`: a draft, a viewed mark, a local note, a refused reply, or the submission record. The last-reviewed head is not a store item: its one record is the ref `refs/lookout/reviewed/<n>` (AD-14, AD-20), so two records can never disagree.
- **Refused replies end.** A refused reply item is deleted when a retry of it posts, or when the user discards it with `:q!` in the thread view's reply area, as a draft is discarded. `rev` is a fresh random id per edit, generated by the shell.
- **Save sequence:**
  1. Take `<file>.lock` with `O_CREAT|O_EXCL`. A lock older than 10 s by mtime is broken. Waiting retries every 20 ms for up to 2 s.
  2. Re-read the file.
  3. Run `core/store_merge.merge(base, mine, theirs)`, which is pure.
  4. Write `<file>.<pid>.<rand>.tmp`, fsync it, rename it over the file, then fsync the directory (best effort).
  5. Release the lock.
- **Merge rule, per item id:**
  - Only theirs changed: take theirs.
  - Only mine changed: take mine.
  - Both changed: mine wins, because this save is the later one. The item records `prev_rev` = the rev it replaced.
  - Deletions are tombstones that merge like edits. Tombstones older than 30 days are dropped on save.
- **Lost-edit notice (NFR-023).** `store_merge.lost(my_saved_revs, theirs)` names the items another session replaced over this session's last write. `shell/store.lua` keeps `my_saved_revs` per review key: the rev of every item this session last wrote. It also keeps the set of replacements it has already reported. It runs `lost` at three triggers:
  1. **Every `load`:** opening a review, and the first load after a restart.
  2. **Every `save`:** on the file it re-reads under the lock, before merging. A session that keeps working learns of a replacement at its next save of any item in that review.
  3. **A re-read of every open review's state on `FocusGained` and on `R`:** `Review:reload_state(tab)` runs `store.load`. Returning to the other Neovim window or terminal is the moment a user switches sessions, so a session that saved, was overwritten and did nothing since still gets the message.

  Each replaced item is reported once per session, through the store's `on_lost` callback. `init.lua` binds that callback to one `vim.notify` line per item, built by `store_merge.describe_lost`. Once reported, the item's rev in `my_saved_revs` becomes the winner's rev, so no trigger reports it again. The reload also replaces the review's in-memory drafts and viewed marks with the merged document, so the screen shows the winning text.
- **Schema version.** `schema = 1`. A file with a newer schema opens read-only, and saving it returns `local_failed`.
- **Commit to PR cache.** `commit-prs/<repo-key>.json` (FR-104) uses the same primitives. Its merge is a union, because the values are immutable.
- **Last-look point.** A git ref, `refs/lookout/last-look/<branch>`, moved with a compare-and-swap `update-ref`.
- **Last-reviewed head.** A git ref, `refs/lookout/reviewed/<n>`, moved with a compare-and-swap `update-ref` at the event AD-20 names. Refs live in the common directory, so every worktree shares them (FR-100), and the ref keeps the commit reachable for the interdiff.

**Why:**
- The lock is held for milliseconds, so neither session is blocked.
- Read-merge-write under the lock removes the check-then-write race.
- Revision ids decide "same item edited by both sessions" exactly, and `rename` gives NFR-020's old-or-new guarantee.

**Rejected:**
- A file per item: each review means a directory listing, and per-item files multiply the fsyncs.
- One file per repository: every save in every review contends on one file.
- Last-writer-wins without merge: violates NFR-023.

### AD-5: Exactly-once submission, a claim before the effect, reconciliation by query

**Choice:**
- **Planning.** `core/submit.lua` plans a submission from the drafts:
  - which drafts go inline and which go into the body (FR-056)
  - the allowed events (FR-055, NFR-013)
  - a canonical fingerprint string: login, PR, commit, event, body, and the inline threads sorted by draft id
- **Claim.** `shell/store.claim_submission(key, record)` writes the record under the review-file lock, and only when no record exists. An existing record is returned instead, which is the reconcile path. The record is written before `addPullRequestReview` is sent.
- **Lifecycle.** The `LC-1` typed reducer drives every state change.
- **Reconciliation.** It queries the recorded login's reviews on the PR (`my_reviews`). A review matches when all of these hold:
  - its author is `record.login`
  - its commit is `record.commit`
  - its state equals the event
  - its body equals the record body byte for byte
  - its inline comment count equals the record's
  - it was submitted at or after `record.started_at` minus 5 min
- **Outcome of a match:** the drafts the record lists are cleared together with the record, in one write, without posting. No match clears the record, and the current submission proceeds once.
- **Success:** drafts and the record are cleared in one atomic write.
- **Rejection:** all or nothing on GitHub. The record is cleared, the drafts stay, and the per-thread reasons are shown.
- **Unknown outcome** (60 s timeout, lost connection, or a session restart that finds a record): the record is kept, and the state is `unknown`.

**Why:**
- This follows "Effects are retry-safe":
  - the claim is taken atomically before the effect
  - the command is fingerprinted
  - an unknown outcome stays pending
  - reconciliation asks the downstream for the earlier result, because GitHub takes no idempotency key
- Scoping the match to the recorded login keeps a changed `gh` account from matching someone else's review.

**Rejected:**
- An invisible HTML-comment marker in the review body. It would match exactly, but it alters the user's text, which shows in raw and edit views and in API consumers.
- Clearing the record on a timeout: this would let a blind retry post twice.

### AD-6: Drift is the single line-translation primitive

**Choice:** `core/drift.lua` computes a line-index diff, histogram algorithm, through `vim.text.diff`, falling back to `vim.diff` on 0.10 with the same result shape. The diff is between an old line list and a new one. Every line translation in lookout goes through `drift.translate_range`:
- overlay mapping (`core/mapping.lua`)
- draft, note and viewed relocation (`core/anchor.lua`, `core/drafts.lua`)
- `gF` from a PR line to the working tree (`orchestrator/review.lua`)
- branch-review relocation on edits

`translate_range` returns `same | moved | changed | gone`. Each consumer maps that to its own outcome: Exact/Nearby/Insert for the overlay; Anchored/Drifted/Outdated for anchors. An anchor whose range has any changed line is Outdated: a draft is never placed on different code (FR-053).

**Why:**
- One arithmetic means one set of property laws (SC-001) covers the overlay and comments alike.
- A diff function of two line lists is pure and available under `nvim -l`, so it stays in the core.

**Rejected:**
- Separate mapping code for the overlay and for anchors: two implementations would drift apart.
- Extmark-tracked anchors: these break across sessions and head changes, and cannot be tested without editor state.

### AD-7: Closed error set of 13 kinds, `local_failed` included (spec amended)

**Choice:**
- **The set.** `lookout.Error` in `lua/lookout/types/errors.lua` is closed, with one `describe` line per kind. It holds FR-071's 13 kinds:
  - `not_git_repo`, `no_github_remote`, `gh_missing`, `gh_unauthenticated`
  - `rate_limited{reset_at}`, `fetch_failed{from, op, detail}`, `pr_not_found{number}`, `object_missing{sha, pr?}`
  - `submit_rejected{per_thread, reason?}`, `submit_unknown{pr}`, `worktree_failed{detail}`, `reply_refused{action, reason}`
  - `local_failed{op, detail}`
- **What `local_failed` covers.** A local write or git command that fails outside the classified cases: a store write, a move of a `refs/lookout/` reference (last-look, reviewed head), a lock wait over 2 s, or an unexpected non-zero exit of a local git read.
- **What `fetch_failed` covers.** Any network read of GitHub or of the remote, timeouts included.
- **Arguments.** An invalid `:Review` argument is not an error kind. `core/target.parse` returns the `invalid` variant, and its one message lists the accepted forms (FR-022).
- **Notification policy.** `is_quiet(e)` marks the kinds that switch the overlay off silently (FR-073).

**Why:** FR-071 as first written had no kind for a failed local write. Without one, such a failure would have to masquerade as `fetch_failed`, or escape as an untyped Lua error, and both break "every failure reaches the user as one line from a closed set". At the plan-alignment checkpoint the user chose to amend the spec: FR-071 and SC-008 now name 13 kinds, `local operation failed` among them. The plan and the spec agree; there is no deviation.

**Rejected:**
- Mapping local write failures onto `fetch_failed`: misleading.
- Throwing at the shell boundary: escapes the closed set.

### AD-8: Strict trust boundaries (security-expert pass applied)

**Choice:**
- **Process execution.**
  - Every process goes through `shell/process.lua`: argv only, never a shell.
  - Executables are absolute paths resolved once with `exepath`.
  - Each call has a per-kind timeout (NFR-022), a 64 MiB output cap that kills the process, and environment hardening: `GIT_TERMINAL_PROMPT=0`, `GIT_OPTIONAL_LOCKS=0` (git never refreshes the user's index), `GH_PROMPT_DISABLED=1`, `GH_PAGER=cat`, `NO_COLOR=1`.
- **Git and gh arguments.**
  - `core/gitcmd.lua` and `core/gh_query.lua` build every argv from typed values only. Those types are PR number (integer), `Sha` (40 or 64 hex), `RepoPath` and `RefName` under `refs/lookout/`.
  - `--` comes before every path.
  - Base and head are fetched by OID into `refs/lookout/…`, so no GitHub branch name ever reaches argv.
  - GraphQL variables pass as `-F`/`-f` fields, never spliced into a query.
  - `:Review <url>` is parsed down to host, owner, repo and number, and must match the session's repository.
- **Paths and parsing.**
  - `RepoPath` rejects an absolute path, a `..` segment, NUL or control characters, and a leading `-` in a path segment.
  - `gF` and worktree paths are containment-checked against the toplevel.
  - Store path components come from a parsed `[A-Za-z0-9._-]` charset. Branch-derived keys add the first 8 hex characters of the branch's sha256, so sanitizing cannot collide.
  - Private worktrees are removed only through `git worktree remove`, only under `lookout/worktrees/`, and only when they are clean.
- **Untrusted content on screen.**
  - Every buffer and float lookout creates for display, and every extmark virtual text it draws, goes through one module, `shell/safe_buf.lua` (owned rule, see "Owned rules"). It creates scratch buffers with `modeline=false`, `swapfile=false`, `buftype=nofile` (or `acwrite` for the composer and thread reply area), marks them `b:lookout_safe = true`, and writes lines and virtual-text chunks only after `core/text.sanitize`.
  - `core/text.sanitize` strips control characters other than `\t`, which also defuses terminal escapes and carriage returns in PR titles, bodies, thread comments and file content.
  - Notification lines carry GitHub text too: `reply_refused.reason`, `submit_rejected.per_thread[].reason` and `fetch_failed.detail`. `result.describe` and `store_merge.describe_lost` single-line and sanitize every field they interpolate. The only reference to `vim.notify` is the late binding in `init.lua`, which sanitizes each message once more before it calls `vim.notify`. This is a sibling of the safe-display rule.
  - JSON is decoded with `luanil` and parsed into typed values (`core/gh_parse.lua`). Records that fail to parse are dropped and logged, never trusted partially.
- **Text sent to relay.** GitHub-authored text is attributed and placed in a fence longer than any backtick run it contains. PR titles are made single-line. `core/relay_item.lua` is the only builder (one site, so no owned rule).
- **Browser links.** `gx` and the peek's `y` build URLs only in `core/urls.lua`, from a parsed `GitHubRepo` (host, owner, name), an integer PR number, a `Sha`, a `RepoPath` and an integer line. A thread URL from GitHub is accepted only when it parses as `https://<session host>/<owner>/<name>/pull/<n>#…`.
- **Logging.** The log records op names, durations, exit codes and error kinds, never tokens or review bodies.

**Why:** The user chose strict rules plus a security-expert pass. These are that pass's findings at design time: argument injection, path traversal, deserialization, modelines in untrusted files, prompt injection by forwarded text, and submit idempotency.

**Rejected:** Standard care with argv only. Git has options that run programs (`--upload-pack`, `-c core.sshCommand`), and branch names and paths come from other people.

### AD-9: How Loom verifies a Lua project

**Choice:**
- **Bootstrap.** A test harness is committed and `.loom/verification-manifest.json` installed before Task population (see Prerequisites). The harness covers:
  - `tests/run.lua` with file arguments and JUnit output
  - `scripts/loom-test.ts`, run by `bun`, which maps `{files}` to `nvim --headless -l tests/run.lua`
  - the temp-repo and fake-`gh` support
- **Contracts.** Each contract's types file is a Lua `---@meta` declarations-only file in `lua/lookout/types/`. No Export bindings are declared, because Loom writes skeletons only for TypeScript and Java.
- **Runtime seams.** Declared on every contract that covers an editor-facing route (AD-15). Loom's seam check is textual and language-neutral: each acceptance file must name each seam as a whole identifier in code, with quoted strings ignored. Loom reads a support module with an acceptance file only when it is imported by a relative path, and Lua's `require` is not one, so every acceptance file names its seams in its own code: it calls `setup`, dispatches through `nvim_exec_autocmds`, `nvim_feedkeys` or `nvim_cmd`, and runs the loop with `vim.wait`. The support worlds only build repositories and fixtures.
- **Owned invariants.** Loom's owner verification reads only TypeScript and Java. A Lua owner, matrix test or sibling makes sibling coverage and mutation block every Wave Gate as `unsupported-language`. A mutation exemption does not help, because the coverage half still cannot read Lua (Loom's `docs/verification.md`, owner verification). Declaring these rules as `## Invariants` entries with a Lua `**Owner module:**` would therefore stop every Wave. Declaring them with `**Owner module:** none` would be false, because each rule has exactly one implementing module. So the rules that several entry points apply stay in this plan's "Owned rules" table, which has the same fields an owned invariant has: owner, every sibling entry point, and a matrix spec. The matrix specs are part of the project suite, which the engine runs at every Task and Wave Gate. A Task that changes a sibling depends on the Task that builds the owner and updates the matrix spec in the same change. The cost: the engine does not check that the matrix spec reaches every sibling. Each matrix spec does it instead, with a catch-all assertion that fails when a site outside the table applies the rule (see each row). Only unowned prohibitions are declared in `## Invariants`, tiered advisory.
- **Lint and mutation.** Loom's linter and mutation checks do not read `.lua`. The suite's `tests/core/purity_spec.lua` checks core purity instead.

**Why:** This gives every Task engine-run red-then-green proof, gives contracts a real freeze through the production path, and declares no model the engine would refuse.

**Rejected:**
- Building the harness in Wave 1: Wave-1 Tasks would owe red-then-green before any runner exists.
- No manifest: no engine-observed test evidence at all.

### AD-10: relay bridge without changing relay

**Choice:** `shell/relay.lua` loads only when `require("relay")` succeeds. It finds relay's own key bindings among the global mappings whose `desc` starts with `relay: `. It then shadows those same left-hand sides buffer-locally in review buffers and peek floats. lookout adds no new keys (FR-151). The shadows act per mode:
- **draft:** `relay.send(items, {delivery = "draft"})`
- **ask:** a question chosen from `require("relay").defaults.questions` or typed freely, then `relay.send(items, {delivery = "submit", question = q})`
- **basket add:** `relay.add(snapshot)`, with a synthesized `relay.Snapshot` whose single text item carries the origin, the context line and the fenced hunk

`core/relay_item.lua` builds the items purely:
- a `ref` plus a leading context `text` for real files
- a `text` item with origin `#<n>:<path>:<range> (head <sha>)` and a fenced `diff` for object buffers
- attributed quotes for threads

**Why:** relay's public surface is `send(items, opts)` plus snapshot-based `draft/ask/add`, and FR-151 forbids changing relay.

**Rejected:** Adding a provider hook to relay (OOS-005).

**Accepted limits, documented in `doc/lookout.txt`:**
- The ask question list is relay's defaults, not the user's overridden `questions`, because relay does not expose its live config.
- A basket item from a real file is text, not a ref.

### AD-11: Optional UI integrations by capability detection

**Choice:**
- **Pickers.** `shell/picker.lua` checks `pcall(require, "telescope")` at each pick, so a lazily loaded telescope is found.
  - **Telescope loaded:** a telescope picker with previews. The previews show a PR's hunks in this file (`<leader>rP`) or a PR's summary (`:Review pick`). The prompt title is the pick header when there is one (`showing 200 of 340 open PRs`), else `lookout`. Choosing an entry with `<CR>` does what choosing does in the native backend.
  - **Telescope absent:** `vim.ui.select`, with the header as its `prompt`. It has no in-picker preview. Choosing an entry from `<leader>rP` opens the peek float on that PR's hunks in this file. Choosing one from `:Review pick` opens its review.
  - **Previews hold no async work.** The orchestrator computes each entry's preview lines before it calls the picker (`Overlay:touching` returns the hunk lines it already mapped), so a preview cannot draw stale work.
- **Object buffers with fugitive.** When fugitive is loaded, object buffers are named `fugitive://<common-dir>//<sha>/<path>` and fugitive's own reader loads them, so `:Gdiffsplit` and `:GBrowse` work (FR-154). Review names such a buffer only after its own read of the same blob through `session:objects` has answered, so fugitive never meets a missing object that FR-074's refetch did not get a chance to restore.
- **Object buffers without fugitive.** They are named `lookout://<repo-key>/<sha>/<path>` and filled with the lines Review read through `session:objects(need).show`. `shell/object_buf.lua` never runs git itself.
- **Blame in fugitive.** `<leader>rb` in a `fugitiveblame` buffer reads the commit from the line, with a pure parser in `core/history.lua`.

**Why:** These are the user's installed plugins. relay set this precedent, and the spec makes both optional (OOS-009).

**Rejected:** Shipping lookout's own float picker. It is more UI code to own, and the user already has telescope.

### AD-12: Diagnostics through an in-memory ring log

**Choice:**
- `core/log.lua` is a pure ring buffer of the last 200 entries, each `{at, op, argv_summary, ms, outcome, error_kind?}`.
- `shell/process.lua` appends every process run.
- `:Lookout log` shows the log in a scratch buffer (`shell/log_view.lua`).
- `:checkhealth lookout` shows the last failure of each kind.
- Nothing is written to disk.

**Why:** It explains a silent overlay without a log file to manage, and holds no secrets (AD-8).

**Rejected:**
- A debug log file: needs levels and rotation, and holds data at rest.
- Spec-only notifications: a failed background refresh would be undiagnosable beyond its kind.

### AD-13: No automatic retry; a rate-limit gate; one notice per kind

**Choice:**
- **Background refresh.** A failed refresh keeps the last good index. The index lifecycle (LC-2) goes `stale` (or `failing` when there was no good index yet), and the next trigger (focus, TTL since the last attempt, `:Review refresh`) tries again.
- **Rate limits.** `rate_limited{reset_at}` suppresses every automatic refresh until `reset_at`, decided by LC-2's `may_refresh`. Manual refresh reports the reset time.
- **Notices.** `core/notice.lua` decides whether to show a background failure: once per error kind per session (FR-072).
- **User actions** fail with one message.
- **The only built-in re-attempts** are the two the spec requires:
  - one refetch on `object_missing` (FR-074), in `Session.read_objects` only (owned rule)
  - reconciliation before reposting an unknown submission (FR-057)

**Why:** Predictable and quiet, and it never retries a mutation blind.

**Rejected:**
- Exponential backoff: adds timers and state for a background feature that already re-triggers on focus.
- Retrying every read once: doubles worst-case latency and hides flakiness.

### AD-14: Which repository, which refs, which checkouts

**Choice:**
- **Choosing the repository.** `core/repo.lua` parses the remotes into GitHub repositories. It uses the remote that `origin`'s fork parent points to, when one exists (fork parent from `gh repo view --json parent` on origin). Otherwise it uses `origin`. A per-repository setting overrides the choice (`repos = { [toplevel-or-owner/name] = "remote-name" | "owner/name" }`) (FR-076).
- **Fetching.** Fetches go to the chosen remote, or to `https://<host>/<owner>/<name>.git` when the override names a repository with no local remote.
- **Refs lookout writes, and who writes them:**
  - `refs/lookout/pr/<n>` (PR head): `orchestrator/session.lua` on refresh; `orchestrator/review.lua` through `session:fetch_pr` when it opens a review of a PR that is not in the index (merged, closed, or beyond the PR limit).
  - `refs/lookout/base/<n>` (the PR's base OID, for reviews): `orchestrator/review.lua` through `session:fetch_pr`.
  - `refs/lookout/reviewed/<n>` (the head the user last reviewed): `orchestrator/review.lua`, with a compare-and-swap `update-ref` at the recording event of AD-20, and nowhere else. It is the only record of the last-reviewed head. It keeps the old head reachable after a force-push, so the interdiff (FR-063) still has its commit. It is never pruned (FR-106 keeps review state indefinitely).
  - `refs/lookout/commit/<oid>` (a commit fetched by OID that no PR ref holds): `orchestrator/session.lua`, only when `read_objects` refetches an OID named in `need.oids` (FR-074). Pruned on refresh unless an open review tab pins it.
  - `refs/lookout/last-look/<branch>`: `orchestrator/history.lua`.
  - Private worktrees under `<common>/lookout/worktrees/`: `orchestrator/checkouts.lua`.
- **One fetch path.** Every fetch goes through the Session: `session:fetch_pr(n, { head: Sha, base: Sha? })` builds `gitcmd.fetch` refspecs `<oid>:refs/lookout/pr|base/<n>` and records those OIDs as the PR's current ones, and `read_objects`' refetch adds `<oid>:refs/lookout/commit/<oid>` for `need.oids`. Review does not build fetches of its own. Fetching a commit by OID needs the remote to serve it, as GitHub does for reachable commits; the test origin sets `uploadpack.allowAnySHA1InWant`.
- **Fetch and prune on refresh.** A refresh fetches only heads whose OID changed since the last fetch (FR-103). It deletes the pr and base refs of PRs that are no longer open, and the commit refs, unless an open review tab pins them (`session:pin(need)` on open, `session:unpin(need)` on close). Every deletion is a compare-and-swap `update-ref -d <ref> <old>`.
- **Private checkouts.** They live in `<common>/lookout/worktrees/<repo-key>-<n>`, detached. `orchestrator/checkouts.lua` handles the "PR closed" case on refresh:
  - clean: removed
  - dirty: kept, and listed by the health check (FR-106)
- **Overlay base.** The overlay maps against `merge-base(HEAD, refs/lookout/pr/<n>)`.
- **Review range.** A PR review uses `merge-base(base OID, head OID)..head OID`, which matches GitHub's Files tab, for open, merged and closed PRs alike.

**Why:** The overlay is correct on any branch, reviews match what GitHub shows, and nothing outside `refs/lookout/` is touched (FR-070).

**Rejected:**
- Always `origin`: wrong for fork workflows, and the clarification chose upstream.
- Fetching base branches by name: a GitHub-controlled string would reach argv.

### AD-15: Acceptance contracts run through the production path

**Choice:**
- **Real setup.** Every contract that covers an editor-facing route (CT-2 to CT-14) has acceptance specs that call `require("lookout").setup(opts)` inside each `it`. `setup` accepts no port overrides: it always builds the real ports (`shell/git.lua` and `shell/gh.lua` over `shell/process.lua`, `shell/store.lua`, `shell/buffers.lua`), registers the autocmds, keymaps and commands, and wires the orchestrators.
- **Real triggers, through Neovim's dispatchers:**
  - autocmds with `vim.api.nvim_exec_autocmds` (FocusGained, BufEnter, BufLeave, TextChanged, TextChangedI). An edit is `nvim_buf_set_lines` followed by dispatching `TextChanged`, which is what Neovim fires after a change in its main loop. The callbacks lookout registered then run, including the 150 ms debounce in `shell/buffers.lua`.
  - keys with `vim.api.nvim_feedkeys(keys, "mx", false)`, so lookout's mappings, and any remap in `opts.keys`, apply.
  - commands with `vim.api.nvim_cmd({ cmd = "Review", args = { … } }, {})`, and `checkhealth` the same way.
- **The real loop.** `vim.wait(ms, predicate)` runs Neovim's event loop: it delivers `vim.system` exits, the `vim.schedule` resumptions in `shell/process.lua` and the debounce timer.
- **Real processes.** git runs against a temp repository with a bare "origin" that carries `refs/pull/N/head`. The `gh` that `setup` resolves with `exepath` is the stand-in `tests/support/bin/gh`, because the world puts `tests/support/bin` first on `PATH`. So `shell/gh.lua`'s argv and GraphQL encoding, the per-kind timeouts and the output cap are all exercised. A `git` shim on the same `PATH` adds a delay to named subcommands only when a test sets `LOOKOUT_SLOW_GIT`, so in-flight work can be observed (AS-020). Both stand-ins are prerequisites.
- **Observation at the UI boundary:**
  - extmarks and buffer lines in lookout's namespaces and buffers
  - three User autocmds lookout publishes for statuslines and tablines: `LookoutRefreshed`, `LookoutOverlayChanged` (data: bufnr), `LookoutReviewChanged` (data: tab, what = `panel` | `file` | `state`)
  - stand-ins the world installs for `vim.notify`, `vim.ui.select`, `vim.ui.open`, `vim.lsp.buf.hover` and `os.time`. `init.lua` binds each late (`function(...) return vim.notify(...) end`), so a stand-in replaces the OS or UI boundary, never a lookout port.
  - the stand-in gh's call log (argv, stdin, GraphQL operation name and variables per call)
- **Restart.** `tests/support/world.lua`'s `restart()` unloads every `lookout.*` module and clears lookout's augroup and commands. The spec then calls `setup` again. The only state that crosses a restart is what is on disk, as in production.
- **The one contract below `setup`.** CT-15 decides the Session's behavior and its share of the budgets in Phase 3, before `init.lua` exists (AD-16). It still uses no fakes. It builds the Session with `ports.session_ports(config)` from `lua/lookout/shell/ports.lua`, the same constructor `setup` calls in Phase 4. So it runs the real `shell/git.lua` and `shell/gh.lua` over `shell/process.lua`, real processes, the stand-in gh and the event loop. Only the editor triggers are missing, and CT-2 and CT-13 decide those.
- **Where fakes remain.** Policies that need many combinations (single-flight joins, generation discard, every LC-1 and LC-2 path, merge laws) are covered by fake-port and property specs in `tests/orchestrator/` and `tests/core/`. Those are ordinary unit tests. Contracts decide the observable behavior through production.

**Why:** The autocmd wiring, the debounce, the `vim.schedule` resumption, the argv and GraphQL encoding and the process timeout are where an editor plugin's integration bugs live. A fake-port acceptance world passes with all of them broken. Loom's seam check makes the path checkable: each acceptance file must name `setup` and the dispatchers it goes through (AD-9).

**Rejected:**
- Fake-port worlds as acceptance (the round-1 plan): they bypass `init.lua`, the debounce, process resumption and `shell/gh.lua`.
- A child Neovim per test, driven over RPC (`--embed`): the most faithful UI, but an order of magnitude slower and a second harness to own. `nvim -l` already runs the real event loop.

### AD-16: Latency budgets are acceptance contracts of the phase that builds the code

**Choice:**
- **Three contracts.** NFR-002, NFR-005 and SC-009 are decided by CT-15, CT-13 and CT-14:
  - **CT-15 (Phase 3): the Session's share.** The code behind the index refresh and the hunk loads is built in Phase 3: `orchestrator/session.lua`, `shell/gh.lua`, `shell/git.lua`, `shell/process.lua` and `core/gh_parse.lua`. CT-15 measures those calls directly, through the real ports, against a fixed share of each end-to-end budget. Phase 3 turns it green. The shares:

    | End-to-end budget (CT-13) | Session's share (CT-15) | Measured from, to | What the rest of the budget pays for (Phase 4) |
    |---|---|---|---|
    | Index refresh, 2 s | 1.8 s | the `session:refresh("manual")` call, to its callback | `:Review` dispatch, LC-2 transition, the `refreshed` fan-out, `LookoutRefreshed` |
    | Buffer entry on a hunk-cache miss, 300 ms | 250 ms | the `session:hunks` calls for the 5 touching PRs (through `async.all`), to the last answer | snapshot, 5 drifts of about 1 ms each, mapping, `overlay_core.build`, extmarks |
    | Buffer entry, cached, 50 ms | 5 ms | the same calls on a cache hit, to the last answer | the same drawing work |

  - **CT-13 (Phase 4): the end-to-end figures.** It covers buffer entry (cached and on a hunk-cache miss), the edit remap and the index refresh, from the editor dispatch to the User event. Phase 4 builds the overlay, the views and `init.lua`, and turns CT-13 green.
  - **CT-14 (Phase 5).** It covers the review panel and the first file diff. Phase 5 builds that code and turns CT-14 green.
- **The benchmark world.** `tests/support/bench.lua` (a prerequisite) builds the benchmark repository once per run with `git fast-import`: a 2,000-line file, 5 PR heads touching it, and 200 open PRs served by the stand-in gh in two index pages, each answering with no delay (network excluded).
- **Measurement:**
  - per budget, 3 warm-up runs, then 20 timed runs
  - p95 by nearest rank, the 19th of the 20 sorted samples
  - each CT-13 and CT-14 sample runs from `vim.uv.hrtime()` taken just before the dispatch call (`nvim_exec_autocmds` or `nvim_cmd`) to `vim.uv.hrtime()` taken in the callback of the User autocmd lookout fires after drawing
  - each CT-15 sample runs from `vim.uv.hrtime()` taken just before the Session call to `vim.uv.hrtime()` taken in its callback
- **No scaling.** The budgets are not scaled on any platform. CI runs the same specs on all four configurations.

**Why:** A budget can be repaired only while the phase that builds the measured code is open. A standalone benchmark judged in Phase 8 would find a Phase 4 or Phase 5 breach after those Waves had closed. In the same way, judging the refresh and the hunk loads only end to end in Phase 4 would find a slow GraphQL parse, fetch or diff after Phase 3's Waves had closed. The share split makes each phase answer for the code it builds: Phase 3 for the Session and adapters, Phase 4 for what it adds on top.

**Rejected:**
- Holding Phase 3 open until CT-13 is green: CT-13 needs `init.lua`, which Phase 4 builds, so Phase 3 could never close.
- A standalone `tests/bench/run.lua` and a CI benchmark job (the round-1 plan): judged in Phase 8, and "measured, not a contract".
- A per-platform scale factor: it would weaken NFR-002 and NFR-005 on supported platforms.

**Accepted risk:** Shared CI runners are noisy. A p95 over 20 samples absorbs one slow outlier, and a persistent breach on a supported platform is a real finding.

### AD-17: One review-tab key registry

**Choice:**
- **The table.** `core/review_keys.lua` declares every review-tab action once. Each action has:
  - an id and a default lhs
  - a description
  - the buffers it applies to: panel, file pane, object buffer, thread view
  - the target kinds it applies to

  It covers FR-037 (`]c` `[c` `]f` `[f` `]u` `]t` `[t` `K` `gF` `t` `gx` `g?` `s` `R` `i` `D` `=`) and the other review keys (`<Space>` `<CR>` `<BS>` `q` `c` `S` `C` `y`).
- **Pure helpers.** `resolve(config.keys)` applies the user's remaps and `false` (FR-075). `help_lines(resolved, registered)` lists the active keys.
- **Dispatch.** `shell/review_keys.lua` binds buffer-local maps on every buffer the tab owns, dispatching to handlers that orchestrators register with `register(action_id, handler)`:
  - Review registers its handlers in Phase 5, and `i` (its interdiff view) in Phase 7.
  - Comments registers `]t` `[t` `K` `s` `c` `S` `C` in Phase 6, and `y` (copy local notes) in Phase 7.
  - History registers `D` (mark caught up) in Phase 7.
  - A key with no registered handler is neither mapped nor listed by `g?`.
- **Behavior of the new keys:**
  - **`]c`/`[c`:** in inline mode, jumps among `InlineRender.hunks`. In split mode it falls through to Neovim's own `]c`/`[c` in diff mode.
  - **`]f`/`[f`, `]u`:** use `review_core.adjacent_file` and `review_core.next_unviewed`.
  - **`=`:** on a file line in the panel, toggles that file's diff expanded under the line (fugitive's `=`), through `review_core.toggle_expanded`. Expanded lines carry a `hunk` action that `<CR>` opens at its line. The diff text is sanitized like any untrusted text.
  - **`gx`:** opens the URL from `core/urls.lua` for what is under the cursor: the PR, a commit, a thread, or the blob at the head and line. For a branch target it opens the compare view.
  - **`g?`:** opens `shell/help_view.lua`.
  - **`R`:** runs `session:refresh("manual")`, then reloads the review: PR detail, threads, head change, relocation.

**Why:** FR-037 is one requirement whose keys land in three phases. A single declared table keeps remapping, help and dispatch consistent. Later phases add handlers without editing the table.

**Rejected:**
- Key maps spread through `init.lua` (the round-1 plan): there is no source for `g?`, and remapping is checked per site.
- Each orchestrator binding its own keys: it duplicates the logic of which buffers the tab owns.

### AD-18: The PR index's freshness is a typed reducer (LC-2)

**Choice:**
- **The machine.** `core/index_machine.lua` is a pure `transition(state, event)` over the closed `IndexState` and `IndexEvent` unions declared in `types/overlay.lua`.
- **`may_refresh(state, reason, now, ttl_s)`** decides whether to refresh:
  - `off` refreshes only on a manual trigger
  - an active rate gate refuses until `reset_at`
  - an `enter` trigger is refused inside the TTL since the last attempt
- **`age_minutes(state, now)`** feeds the statusline's staleness.
- **Session.** It imports the machine and branches only on the state it returns. Single-flight (one in-flight refresh that later triggers join) stays a Session concern, orthogonal to freshness.

**Why:** Freshness drives three spec behaviors: staleness shown and last data kept (FR-072, SC-007), quiet off (FR-073), and the rate gate with the TTL (FR-008, NFR-004). As a machine, every path is property-tested and no caller re-derives a state.

**Rejected:** Freshness flags on the Session table. They are a descriptive model the code is compared against, and the policy says a lifecycle either executes or does not exist.

### AD-19: The panel header has one typed source, check status included

**Choice:**
- **Where check status comes from.** The PR-detail query in `core/gh_query.lua` asks for the head commit's rollup: `commits(last: 1) { nodes { commit { oid statusCheckRollup { state } } } }`. GitHub's rollup already folds check runs and commit statuses into one state.
- **Its parse.** `core/gh_parse.lua` maps the rollup to the closed `lookout.ChecksState`:
  - `SUCCESS` → `passing`
  - `FAILURE`, `ERROR` → `failing`
  - `PENDING`, `EXPECTED` → `pending`
  - a null rollup (no checks configured) → `none`
  - any other value → `none`, logged as an unknown rollup state
  The rollup is used only when the commit's `oid` equals the PR's `headRefOid`; otherwise the state is `pending`.
- **Its line.** `review_core.header(review, ctx) -> PanelHeader` builds the header from the target, and `panel.render` draws it. For PR targets, line 2 reads `<author> → <base> · <checks> · <checkout>`:
  - checks: `✓ checks` (passing, `LookoutChecksPass`), `✗ checks` (failing, `LookoutChecksFail`), `● checks` (pending, `LookoutChecksPending`), and nothing for `none`
  - checkout: `snapshot`, `checked out`, or `checked out · private` for a lookout worktree
  - merged and closed PRs replace the checkout part with `merged by <who> · <age>` or `closed without merging by <who> · <age>`, and keep the checks part
- **Non-PR targets** have no checks part. A commit shows its short SHA, subject and author. A branch shows `<branch> → <merge-base short sha>`. A catch-up shows `<branch> · <from short>..<to short>`.
- **When it updates.** PR detail is queried on open and on `R`. Check status is not polled.

**Why:** FR-031 and AS-024 name check status, and the design doc draws it (`alice → main · ✓ checks · checked out`). Without a declared field, parse and line, three Tasks would each have to invent part of it. One header ADT gives the panel goldens a single place to cover every state.

**Rejected:**
- `gh pr checks`: a second process per open and a text format to parse.
- Listing each check run in the panel: the spec asks for one status, and a long list would push the file list down.
- Polling checks while the tab is open: background traffic that NFR-004's spirit (refresh at most once per interval) argues against. `R` refreshes it.

### AD-20: The last-reviewed head is recorded on review work (user's choice)

**Choice:**
- **Scope.** Only open-PR reviews record a last-reviewed head, snapshot and checked out alike (FR-063 covers open PRs). Merged, closed, commit, branch and catch-up reviews never record one and show no `↻` line.
- **The record.** The ref `refs/lookout/reviewed/<n>` is the only record (AD-4, AD-14).
- **The baseline.** When a tab loads a head, at open and at every reload that brings a new head (`R`, `reload_state`), Review reads the ref. When it exists and differs from the loaded head, Review sets `Review.baseline`:
  - `reviewed` is the ref's commit
  - `commits` is `rev_list_count(reviewed, head)`
  - `rebased` is `not is_ancestor(reviewed, head)`
  
  Both reads go through `session:objects({ pr = n, oids = { reviewed } })`. The baseline drives the `↻ N commits since your last look [i]` line and the `i` interdiff. It stays fixed for that head while the tab is open, so recording never erases it.
- **The recording event (the user's choice at plan alignment, round 3).** The ref moves to the tab's loaded head the first time the user does review work at that head. Review work is one of:
  - marking a file viewed (`<Space>`)
  - saving a draft (composer `<C-s>` or `:w`)
  - posting a thread reply (`<C-s>` in the thread view)
  - a submission confirmed posted (LC-1 `posted`, by success or by reconciliation)
  
  Opening or reading a review records nothing.
- **How it is written.**
  - `Review:note_review_work(tab)` performs the write: a compare-and-swap `update-ref refs/lookout/reviewed/<n> <head> <old>`, where `<old>` is the value read at load, or the zero OID when the ref did not exist.
  - It writes at most once per head per tab. Later work at the same head writes nothing.
  - A failed compare-and-swap means another session moved the ref first. Review re-reads the ref and does not overwrite a head that is not the tab's. That is not an error.
  - Any other failure is `local_failed`, noticed once.
- **Who calls it.** Review calls it from its `<Space>` handler. Comments calls it through the review handle it was given by `comments.attach` (`ReviewHandle.note_review_work()`), after a draft save, a posted reply and a posted submission. So no orchestrator calls another outside AD-1's published functions.
- **Phases.** Phase 5 builds the baseline, the write and the `<Space>` trigger. Phase 6 wires the draft, reply and submit triggers. Phase 7 builds the `↻` line and the `i` view on the baseline.

**Why:** The user chose this at plan alignment. It records the moment the reviewer actually reviewed something at a head, so it works for reviewers who read and mark files without submitting. Keeping the baseline in the tab means the record and the interdiff cannot fight: the next open compares against the head of the previous session's work.

**Rejected:**
- Recording on submit only, GitHub's "since your last review": a PR that was read and marked viewed but never submitted on gets no interdiff.
- Recording on tab close: it is lost when Neovim quits with the tab open.
- An explicit `D` in PR reviews: it overloads "mark caught up", and nothing would record it for a user who forgets.
- Recording on open: it would erase the baseline the next open needs.

### AD-21: Optional plugins in tests come from a pinned lock, fetched once

**Choice:**
- **The lock.** `tests/deps.lock` names each test dependency with its repository URL and a pinned commit: `plenary.nvim` and `telescope.nvim` (CT-3, CT-4), `vim-fugitive` and `relay.nvim` (CT-12). The operator pins the commit current at install time.
- **The fetch.** `scripts/fetch-test-deps.sh` clones each into `tests/deps/<name>` at its pinned commit, and does nothing for a dependency already at its pin. It is the only step that touches the network. The operator runs it once before Task population (a prerequisite), and CI runs it before the suite. `tests/deps/` stays gitignored, and the runner never collects specs from it.
- **The loading.** `tests/support/world.lua`'s `use_deps(names)` prepends those checkouts to `runtimepath`. `reset()` removes them and unloads their Lua modules (`telescope.*`, `plenary.*`, `relay.*`, `fugitive`), so the next testcase runs without them unless it asks.
- **A missing dependency fails.** `use_deps` raises `tests/deps/<name> is missing: run scripts/fetch-test-deps.sh`, so the testcase fails. It does not skip: a skipped telescope case would leave the telescope path unaccepted while the suite is green.

**Why:** In production the user has telescope, so the telescope path is the one that delivers FR-011's preview, and it must be accepted through `setup` like the native path. Tests stay offline and reproducible, and one lock serves every optional plugin.

**Rejected:**
- Committing the dependencies into the repository: about 2 MB of other people's code to keep updated by hand.
- Cloning inside the spec: a network download per run.
- Skipping when the dependency is absent: a green suite that has not decided the telescope path.

### AD-22: Every git object read goes through the Session

**Choice:**
- **Two port classes.** `lookout.GitPort` (the full adapter, `shell/git.lua`) reaches only the Session (`shell/ports.lua`). The other orchestrators' ports carry `lookout.LocalGitPort`: `facts`, `read_ref`, `update_ref`, `worktree_add`, `worktree_remove`, `worktree_list`, `is_clean` and `hash_object`. It has no method that reads a commit, tree or blob.
- **Object reads.** `session:objects(need: ObjectNeed) -> ObjectReads` returns `show`, `diff`, `diff_files`, `log`, `merge_base`, `rev_list_count`, `is_ancestor`, `check_attr` and `blame_line`, each run through `session:read_objects(need, read, cb)`. `ObjectNeed` is `{ pr: integer?, oids: Sha[]? }` and names what a refetch restores: the PR's current head and base OIDs, and any further OIDs (a commit under review, an anchor's commit, a reviewed head, a catch-up start).
- **The rule (FR-074).** `read_objects` runs the read. On `object_missing`, it refetches once in one `git fetch`: the PR's recorded `<head>:refs/lookout/pr/<n>` and `<base>:refs/lookout/base/<n>`, and `<oid>:refs/lookout/commit/<oid>` for each of `need.oids`. Then it re-runs the read once. A second `object_missing`, or a failed refetch, answers `object_missing{sha, pr?}`. The refetch failure goes to the log, and the notice goes out once per kind through `core/notice`.
- **Worktree creation.** `Review:worktree` runs `Checkouts:create` as the read inside `read_objects({ pr = n }, …)`, so a head that vanished before `git worktree add` is refetched once too.

**Why:** The rule had one home in name only. Hunk loads and Review's base and head reads went through it, but object buffers, the interdiff, the catch-up log, blame, the outdated-draft relocation and submit's placeable-line diff each read objects with nothing in their path to refetch. Moving every object read behind one Session method makes a bypass a type error in the ports and a failure in the matrix spec's scan, not a convention.

**Rejected:**
- Listing each site as a sibling that calls `read_objects` around its own GitPort calls: every orchestrator would still hold object reads, so a new read could skip the wrapper, and only a scan of call shapes would notice.
- Refetching in `shell/git.lua`: the adapter does not know which PR or OIDs a read needs, and it would make the shell decide policy.

---

## File Structure

### Contract types (declarations only, `---@meta`; written by the contract Tasks)

```
lua/lookout/types/errors.lua       — lookout.Result, the closed lookout.Error set (13 kinds)
lua/lookout/types/mapping.lua      — LineRange, PrHunk, FileDiff, Drift, Translation, Mapping, Anchor, Relocation
lua/lookout/types/overlay.lua      — PrSummary, PrFile, PrIndex, IndexState, IndexEvent (LC-2), Overlay, OverlayMark, OverlayLabel, BufferSnapshot, Peek, PickerEntry, GitPort, LocalGitPort, ObjectNeed, ObjectReads, Session + Overlay ports
lua/lookout/types/target.lua       — GitHubRepo, RepoFacts, TargetRequest, ReviewTarget, PrDetail, ChecksState, PickOrder, PickList
lua/lookout/types/review.lua       — Review, FileEntry, ViewedMark, ViewedStatus, PanelHeader, PanelModel, PanelLine, PanelAction, InlineRender, ReviewActionId, ReviewKeySpec, ReviewPorts
lua/lookout/types/comments.lua     — Draft, DraftKind, Note, Thread, ThreadComment, RefusedReply, ComposerModel, CommentsPorts
lua/lookout/types/submit.lua       — SubmitState, SubmitEvent, SubmissionRecord, SubmitPlan, ReviewEvent, MatchDecision
lua/lookout/types/store.lua        — Item, ReviewDoc, ReviewKey, MergeOutcome, Conflict, StorePort
lua/lookout/types/history.lua      — BlameAnswer, MergedPrGroup, RecentMerge, LastLook, HistoryPorts
```

### Acceptance tests (written and frozen by the contract Tasks)

```
tests/acceptance/mapping_spec.lua             — CT-1
tests/acceptance/overlay_spec.lua             — CT-2 (through setup, autocmds, the debounce and real processes)
tests/acceptance/support/overlay_world.lua    — CT-2/CT-3 world: temp repo + bare origin with PR heads, stand-in gh scenarios (no fake ports)
tests/acceptance/overlay_view_spec.lua        — CT-3
tests/acceptance/target_spec.lua              — CT-4 (through :Review)
tests/acceptance/review_panel_spec.lua        — CT-5 (panel buffer and inline pane against goldens, through :Review)
tests/acceptance/review_tab_spec.lua          — CT-5 (tab behavior)
tests/acceptance/review_keys_spec.lua         — CT-5 (every FR-037 key, remaps, g? help)
tests/acceptance/support/review_world.lua     — CT-5/CT-9/CT-14 world: PR repos, threads fixtures, checked-out and snapshot layouts
tests/acceptance/comments_spec.lua            — CT-6
tests/acceptance/support/comments_world.lua   — CT-6/CT-7 world: thread fixtures, reply/resolve/submit scenarios, seeded review state on disk
tests/acceptance/submit_spec.lua              — CT-7 (the stand-in gh's call log counts addPullRequestReview)
tests/acceptance/store_spec.lua               — CT-8
tests/acceptance/support/peer.lua             — CT-8 second Neovim process: `nvim --headless -l` that runs setup and saves drafts on command
tests/acceptance/history_spec.lua             — CT-9
tests/acceptance/safety_spec.lua              — CT-10
tests/acceptance/setup_health_spec.lua        — CT-11
tests/acceptance/integrations_spec.lua        — CT-12
tests/acceptance/overlay_latency_spec.lua     — CT-13
tests/acceptance/review_latency_spec.lua      — CT-14
tests/acceptance/session_spec.lua             — CT-15 (the Session through ports.session_ports: real processes, the stand-in gh, the bench world; no setup)
tests/fixtures/graphql/                       — recorded gh responses the acceptance specs use (one dir per contract)
```

The support worlds name no runtime seam and inject no port: they build repositories, fixtures, stand-in gh scenarios and on-disk state. Each acceptance file calls `setup`, the dispatchers and `vim.wait` itself (AD-9, AD-15).

### Foundation

```
lua/lookout/core/result.lua          — ok / err / describe (one line per kind) / is_quiet
lua/lookout/core/config.lua          — defaults + parse(user opts) → Result<Config> (keys remappable or false; timeouts; repos override)
lua/lookout/core/text.lua            — strip control chars, single-line, fence_for(text) (longer than any backtick run)
lua/lookout/core/path.lua            — RepoPath / Sha / RefName / PrNumber parsers (parse, don't validate)
lua/lookout/core/repo.lua            — parse remotes → GitHubRepo[]; choose repository (FR-076); repo_key / target_key
lua/lookout/core/gitcmd.lua          — closed set of git operations → argv (write confinement to refs/lookout/*, lookout worktrees)
lua/lookout/core/gh_query.lua        — GraphQL documents + argv builders for gh (reads: index, PR detail incl. statusCheckRollup / mergedBy / ClosedEvent actor, threads, my reviews, commit→PRs, viewer)
lua/lookout/core/log.lua             — pure ring buffer of operations
lua/lookout/core/notice.lua          — once-per-kind-per-session decision
lua/lookout/core/submit_machine.lua  — LC-1 typed reducer
lua/lookout/core/index_machine.lua   — LC-2 typed reducer: transition, may_refresh (TTL, rate gate, off), age_minutes
lua/lookout/core/urls.lua            — GitHub URLs from parsed parts: pr, commit, blob at line, compare, thread (host-checked)
lua/lookout/async.lua                — run / await / all / Generations
lua/lookout/shell/process.lua        — vim.system wrapper: argv, absolute exe, env, timeout, output cap, exactly-once, log
lua/lookout/shell/safe_buf.lua       — owner of the safe-display rule: scratch buffers/floats (modeline off, nofile, b:lookout_safe), sanitized set_lines and virt-text chunks
.github/workflows/test.yml           — CI matrix (Linux 0.10.4/stable/nightly, macOS stable), two seeds; runs scripts/fetch-test-deps.sh (AD-21), then the whole suite, latency contracts included
tests/core/result_spec.lua
tests/core/config_spec.lua
tests/core/text_spec.lua
tests/core/path_spec.lua
tests/core/repo_spec.lua
tests/core/gitcmd_spec.lua
tests/core/gh_query_spec.lua
tests/core/log_spec.lua
tests/core/notice_spec.lua
tests/core/submit_machine_spec.lua
tests/core/index_machine_spec.lua    — properties: no undeclared transition accepted; may_refresh laws (rate gate, TTL, off)
tests/core/urls_spec.lua             — goldens per URL kind; GHE host; foreign-host thread URL refused
tests/core/purity_spec.lua           — scans lua/lookout/core/*.lua for banned vim.api/fn/system/uv/loop/schedule/cmd/notify/ui/bo/wo/opt, os.time/date, io., math.random
tests/async_spec.lua
tests/shell/process_spec.lua
tests/shell/safe_buf_spec.lua
tests/matrix/safe_display_spec.lua   — owner row (safe_buf) + the static catch-all scan; sibling rows are added by the phases that build them
```

### Pure domain core

```
lua/lookout/core/hunks.lua           — unified diff (-U0/-U3, renames, binary, no-EOL, CRLF) → FileDiff[]
lua/lookout/core/drift.lua           — compute / translate_range / translate_line / compose / identity
lua/lookout/core/mapping.lua         — map_hunk(PrHunk, Drift, buf_len) → Mapping
lua/lookout/core/anchor.lua          — capture(...) → Anchor; relocate(Anchor, Drift) → Relocation
lua/lookout/core/overlay.lua         — build(per-PR mappings, viewer, buf_len, opts) → Overlay; status(...) → string
lua/lookout/core/gh_parse.lua        — gh JSON → PrIndex (cap + most recent), PrDetail (ChecksState from the rollup, AD-19), Thread[], ReviewSummary[], PrRef[], errors (rate limit, auth)
lua/lookout/core/target.lua          — parse(:Review args) → TargetRequest; choose_default; classify(PrDetail) → kind; pick_list (order + hidden-count header)
lua/lookout/core/generated.lua       — check-attr output + lockfile defaults → is_generated
lua/lookout/core/store_merge.lua     — merge(base, mine, theirs) → MergeOutcome; lost(my_revs, theirs); describe_lost; gc tombstones
tests/core/hunks_spec.lua            — goldens: renames, binary, no-newline-at-EOF, CRLF
tests/core/drift_spec.lua            — properties (identity, order, bounds, composition)
tests/core/mapping_spec.lua
tests/core/anchor_spec.lua
tests/core/overlay_spec.lua
tests/core/gh_parse_spec.lua         — recorded GraphQL fixtures
tests/core/target_spec.lua
tests/core/generated_spec.lua
tests/core/store_merge_spec.lua      — properties: commutativity of disjoint edits, no item lost, same-item later wins
tests/fixtures/gh/                   — recorded gh JSON (index pages, PR detail, threads, reviews, errors)
```

### Shell adapters and Session

```
lua/lookout/shell/git.lua            — GitPort: runs gitcmd ops through process; parses with hunks/path; object_missing classification
lua/lookout/shell/gh.lua             — GhPort: gh api graphql/REST through process; gh_missing / unauthenticated / rate_limited / fetch_failed classification
lua/lookout/shell/store.lua          — StorePort: lock, read, merge, tmp+fsync+rename; claim_submission; commit-prs cache; my_saved_revs, and lost on every load and save, reported once per item through on_lost
lua/lookout/shell/ports.lua          — session_ports(config): the real SessionPorts (shell/git and shell/gh over shell/process, late-bound notify, os.time, log); local_git(git): the LocalGitPort view handed to the other orchestrators (AD-22); the one constructor that CT-15 and setup both use
lua/lookout/shell/buffers.lua        — BufferSnapshot capture; debounce (150 ms); repo-relative path resolution
lua/lookout/orchestrator/session.lua — per-repo Session: facts, IndexState via LC-2, single-flight refresh, fetch_pr (the one fetch path), read_objects (FR-074: one refetch; owner of the object-refetch rule), objects(need) (every object read, AD-22), pin/unpin, prune refs, hunk cache, refreshed event
tests/shell/git_spec.lua             — temp repos with bare origin carrying refs/pull/N/head
tests/shell/gh_spec.lua              — fake gh executable answering from fixtures
tests/shell/store_spec.lua           — concurrent saves, interrupted writes, newer schema read-only; each lost item reported once across load, save and re-read
tests/shell/ports_spec.lua           — session_ports builds the real adapters; notify and os.time are bound late
tests/shell/buffers_spec.lua
tests/orchestrator/session_spec.lua  — fakes: single-flight, LC-2 driven by refresh outcomes (TTL, staleness, rate gate, off), changed-head fetch, fetch_pr, prune (pr, base and commit refs; pinned kept), object_missing refetch once for pr and oids needs, a failed refetch answers object_missing
tests/matrix/object_refetch_spec.lua — owner row (read_objects), the hunks row and both catch-alls; sibling rows are added by the phases that build them
```

### Overlay (P1)

```
lua/lookout/orchestrator/overlay.lua — map buffers (Exact/Nearby/Insert), redraw on enter/refresh/edit, exclude current PR, peek and picker models
lua/lookout/shell/overlay_view.lua   — extmarks (signs, virt text on first region line via safe_buf chunks), ]p/[p, virtual-text toggle
lua/lookout/shell/peek.lua           — peek float through safe_buf (title, Tab/S-Tab cycle, o, y, q/Esc; no relay key of its own, AD-10), also used by blame → PR
lua/lookout/shell/picker.lua         — picker port: telescope when pcall(require, "telescope") succeeds at the pick, vim.ui.select otherwise; entries single-lined; header as prompt / prompt title; choosing opens the peek (<leader>rP) or the review (:Review pick)
lua/lookout/shell/picker_telescope.lua — telescope pickers with hunk/summary previews from precomputed entry lines (preview buffers through safe_buf); prompt_title = header or "lookout"
lua/lookout/shell/log_view.lua       — :Lookout log scratch buffer through safe_buf
lua/lookout/health.lua               — :checkhealth lookout (gh, auth, repository in use, nvim/git versions, relay/fugitive detected, hidden PR count, last failure per kind)
lua/lookout/init.lua                 — setup(opts) (no port overrides), public API (overlay_status, review_status), :Review refresh, :Lookout log, autocmds, overlay keymaps, real ports, User events
tests/orchestrator/overlay_spec.lua  — fake ports: exclusion, drafts, renames, generation discard
tests/shell/overlay_view_spec.lua
tests/shell/peek_spec.lua
tests/shell/picker_spec.lua
tests/health_spec.lua
tests/init_spec.lua
```

### Review tab, read-only (P1)

```
lua/lookout/core/inline.lua          — base/head lines → virtual deleted lines, DiffAdd lines, word spans, folds (>3 context), hunk starts
lua/lookout/core/review.lua          — Review state: viewed (by blob), viewed status, next unviewed, adjacent file, narrow/widen, layout, folds, expanded files, interdiff baseline, header(review, ctx) → PanelHeader (AD-19)
lua/lookout/core/panel.lua           — Review → PanelModel (header lines incl. checks, lines, spans, folds, an action per line, expanded diffs)
lua/lookout/core/review_keys.lua     — the review-tab action table (AD-17): ids, default lhs, buffers, target kinds; resolve(config.keys); help_lines
lua/lookout/orchestrator/review.lua  — open (dispatch, resolve target, fetch base/head through session:fetch_pr, pin), every object read through session:objects, files, viewed, reviewed-head ref (AD-20), narrow, gF, worktree, close (unpin), status, pick, refresh, key handlers
lua/lookout/orchestrator/checkouts.lua — private worktree create/remove; on refresh: remove clean checkouts of closed PRs, keep dirty
lua/lookout/shell/tab.lua            — tab create/close, tab label, layout (panel ≈40 cols + right pane), panel buffer through safe_buf (filetype=lookout)
lua/lookout/shell/file_pane.lua      — right pane: inline render (extmarks, virt_lines through safe_buf chunks), split mode (native diff), cursor/fold carry, ]c/[c
lua/lookout/shell/object_buf.lua     — read-only git-object buffers (lookout:// filled with lines Review read; fugitive:// named after that read) through safe_buf; runs no git
lua/lookout/shell/review_keys.lua    — buffer-local maps on every tab buffer; handler registry; dispatch
lua/lookout/shell/help_view.lua      — g? float through safe_buf: active keys with their current lhs
lua/lookout/health.lua               — modify: list private checkouts kept because dirty (FR-106)
lua/lookout/init.lua                 — modify: :Review dispatch (number, #n, URL, sha, pick, worktree, close), review key wiring
tests/core/inline_spec.lua           — goldens
tests/core/review_spec.lua
tests/core/panel_spec.lua            — goldens (lines + spans); the header for every ChecksState, checkout state and target kind
tests/core/review_keys_spec.lua      — resolve with remaps and false; help lines; no two actions share an lhs in one buffer kind
tests/orchestrator/review_spec.lua
tests/orchestrator/checkouts_spec.lua
tests/shell/tab_spec.lua
tests/shell/file_pane_spec.lua
tests/shell/object_buf_spec.lua
tests/shell/review_keys_spec.lua
tests/shell/help_view_spec.lua
```

### GitHub threads, drafts, submission (P2)

```
lua/lookout/core/drafts.lua          — create / resume (same range) / save / discard; relocate_all(drafts, drift-by-path) → Anchored/Drifted/Outdated; outdated → file-level
lua/lookout/core/threads.lua         — thread → markdown lines; sign state (open/resolved/pending); line → threads index
lua/lookout/core/submit.lua          — allowed_events; placeable lines from -U3 hunks; plan (inline vs body with path:line + quoted code); fingerprint; match(record, reviews); decide(record?, plan)
lua/lookout/core/gh_mutation.lua     — GraphQL mutations + argv: addPullRequestReview, reply, resolve/unresolve
lua/lookout/orchestrator/comments.lua — drafts + composer, threads (peek, open, reply, resolve), refused replies, submit via LC-1, notes copy
lua/lookout/shell/thread_view.lua    — thread buffer through safe_buf (markdown, reply area, <C-s>, <C-r>), K peek with LSP-hover fallback
lua/lookout/shell/composer.lua       — composer float through safe_buf (title path:range (side), ≤5 code lines, <C-s>/:w save, q keep, :q! discard)
lua/lookout/shell/submit_view.lua    — submit float through safe_buf: drafts, body-bound drafts shown before confirm, allowed events only
lua/lookout/core/panel.lua           — modify: threads, pending, outdated sections; ↷ marks
lua/lookout/shell/file_pane.lua      — modify: thread/draft signs, ]t/[t targets
lua/lookout/init.lua                 — modify: comments wiring (handlers for ]t [t K s c S C registered with shell/review_keys)
tests/core/drafts_spec.lua
tests/core/threads_spec.lua
tests/core/submit_spec.lua           — goldens (split) + properties (no draft lost)
tests/core/gh_mutation_spec.lua
tests/orchestrator/comments_spec.lua — counting fake GhPort: rejected, timed-out, lost-connection, restart, concurrent sessions, random sequences
tests/shell/thread_view_spec.lua
tests/shell/composer_spec.lua
tests/shell/submit_view_spec.lua
```

### Merged code and history (P2)

```
lua/lookout/core/history.lua         — blame porcelain → sha; fugitive blame line → sha; choose PR from commit→pulls; group range by merged PR; rebase detection; recent merges list
lua/lookout/core/notes.lua           — local notes → markdown (path:line + quoted code); keys per target (FR-107)
lua/lookout/orchestrator/history.lua — blame → PR (cached forever), catch_up (published: since-last-look target, first-use start pick), done (D, :Review done)
lua/lookout/orchestrator/review.lua  — modify: MergedPR / ClosedPR / Commit / SinceLastLook (through history.catch_up) / Branch (working tree, unsaved edits, relocation) targets; interdiff view and its i handler; ↻ line
lua/lookout/orchestrator/comments.lua — modify: copy_notes through core/notes.lua; the y handler registered with shell/review_keys
lua/lookout/core/panel.lua           — modify: merged/closed headers, commit message header, since-last-look PR sections, rebased interdiff header
lua/lookout/shell/peek.lua           — modify: blame answer rendering (PR or commit), o opens review
lua/lookout/init.lua                 — modify: :Review since/done, <leader>rb; wiring for the D (history), i (review) and y (comments) handlers
tests/core/history_spec.lua
tests/core/notes_spec.lua
tests/orchestrator/history_spec.lua
tests/orchestrator/review_spec.lua   — modify: interdiff, ↻ count, rebase header, the reviewed-head recording event (AD-20)
tests/orchestrator/comments_spec.lua — modify: copy_notes
```

### Integrations, docs, CI (P3)

```
lua/lookout/core/relay_item.lua      — review context + selection → relay.Item[]; attribution; fenced hunks
lua/lookout/shell/relay.lua          — optional: buffer-local shadows of relay's own keys in review buffers and peek floats
lua/lookout/shell/fugitive.lua       — optional: fugitive buffer names, fugitiveblame <leader>rb hook
lua/lookout/health.lua               — modify: relay/fugitive integration status details
lua/lookout/init.lua                 — modify: integration wiring
README.md                            — install, commands, keys, statusline, configuration
doc/lookout.txt                      — vim help
tests/core/relay_item_spec.lua
tests/shell/relay_spec.lua
tests/shell/fugitive_spec.lua
```

### Owned-rule matrix specs (project suite; see "Owned rules")

```
tests/matrix/git_write_confinement_spec.lua
tests/matrix/drift_translation_spec.lua
tests/matrix/submit_events_spec.lua
tests/matrix/store_writes_spec.lua
tests/matrix/stale_work_spec.lua
tests/matrix/safe_display_spec.lua
tests/matrix/object_refetch_spec.lua
```

---

## Component Design

### Result and errors

**Responsibility:** The closed failure vocabulary, with one human line per kind.
**Files:** `lua/lookout/types/errors.lua`, `lua/lookout/core/result.lua`
**Interface:**

```lua
---@alias lookout.Result { ok: true, value: any } | { ok: false, error: lookout.Error }
---@alias lookout.Error
---| { kind: "not_git_repo", cwd: string }
---| { kind: "no_github_remote", remotes: string[] }
---| { kind: "gh_missing" }
---| { kind: "gh_unauthenticated", host: string }
---| { kind: "rate_limited", reset_at: integer }            -- epoch seconds
---| { kind: "fetch_failed", from: "github"|"remote", op: string, detail: string }
---| { kind: "pr_not_found", number: integer }
---| { kind: "object_missing", sha: string, pr: integer? }
---| { kind: "submit_rejected", per_thread: { draft_id: string, reason: string }[], reason: string? }
---| { kind: "submit_unknown", pr: integer }
---| { kind: "worktree_failed", detail: string }
---| { kind: "reply_refused", action: "reply"|"resolve"|"unresolve", reason: string }
---| { kind: "local_failed", op: string, detail: string }   -- the 13th kind (FR-071 as amended)
result.ok(v) result.err(e) result.describe(e) -> string result.is_quiet(e) -> boolean
```

**Depends on:** none

### async

**Responsibility:** Sequential async flows over callback ports, plus discarding stale work.
**Files:** `lua/lookout/async.lua`
**Interface:**

```lua
async.run(fn: fun(), on_error: fun(msg: string)?)            -- starts a coroutine; a Lua error goes to on_error (logged + one notify)
async.await(start: fun(cb: fun(r: lookout.Result))) -> lookout.Result   -- raises on a second answer
async.all(starts: fun(cb)[]) -> lookout.Result[]               -- parallel, results in input order
Generations.new() -> gens ; gens:bump(key) -> integer ; gens:current(key, token) -> boolean ; gens:drop(key)
```

**Depends on:** none

### Process, git and gh adapters

**Responsibility:** All process execution, under AD-8's rules, and the translation from git and gh outputs into domain values (anti-corruption layer).
**Files:** `lua/lookout/shell/process.lua`, `lua/lookout/core/gitcmd.lua`, `lua/lookout/core/gh_query.lua`, `lua/lookout/core/gh_mutation.lua`, `lua/lookout/shell/git.lua`, `lua/lookout/shell/gh.lua`, `lua/lookout/core/gh_parse.lua`, `lua/lookout/core/hunks.lua`, `lua/lookout/core/path.lua`
**Interface:**

```lua
-- core/gitcmd.lua: closed set; every op returns { argv: string[], kind: "local"|"fetch" , writes: string[] }
gitcmd.facts(), gitcmd.fetch(remote: Remote, specs: { oid: Sha, ref: RefName }[]), gitcmd.delete_ref(ref: RefName, old: Sha),
gitcmd.update_ref(ref, new, old?), gitcmd.merge_base(a, b), gitcmd.diff(base, head?, paths: RepoPath[], context: 0|3),
gitcmd.diff_files(base, head?), gitcmd.show(rev, path), gitcmd.rev_list_count(a, b), gitcmd.is_ancestor(a, b), gitcmd.log(range, opts),
gitcmd.blame_line(rev?, path, line, with_contents: boolean), gitcmd.check_attr(source: Sha, paths), gitcmd.worktree_add(dir, oid),
gitcmd.worktree_remove(dir), gitcmd.worktree_list(), gitcmd.status_porcelain(dir), gitcmd.hash_object_stdin()
-- refuses (error()) any RefName outside refs/lookout/ and any worktree dir outside <common>/lookout/worktrees/ — constructor invariant;
-- the parsers make it unreachable from user or GitHub input.

-- shell/process.lua
process.run(spec: { exe: "git"|"gh", argv: string[], cwd: string, stdin: string?, timeout_ms: integer, op: string }, cb: fun(r: lookout.Result<{ stdout: string, stderr: string, code: integer }>))

-- ports (each method answers cb exactly once with a Result)
---@class lookout.GitPort   facts, fetch, delete_ref, update_ref, read_ref, merge_base, diff, diff_files, show, rev_list_count,
---                         is_ancestor, log, blame_line, check_attr, worktree_add, worktree_remove, worktree_list, is_clean, hash_object
---@class lookout.LocalGitPort facts, read_ref, update_ref, worktree_add, worktree_remove, worktree_list, is_clean, hash_object
---                         -- no commit, tree or blob read; ports.local_git(git) builds it; every orchestrator but the Session gets this (AD-22)
---@class lookout.GhPort    viewer, auth_status, fork_parent, open_prs, pr, threads, my_reviews, commit_prs, reply, set_resolved, submit_review
-- every orchestrator declares the subset it uses as its own port class in its types file

-- PR data (types/overlay.lua, types/target.lua), parsed by core/gh_parse.lua from the queries core/gh_query.lua builds
---@class lookout.PrFile { path: string, previous_path: string?, additions: integer, deletions: integer }
---@class lookout.PrSummary { number: integer, title: string, author: string, is_draft: boolean, head_ref: string, head_oid: Sha,
---  base_ref: string, updated_at: integer, review_requested: boolean, viewer_is_author: boolean, files: PrFile[], files_truncated: boolean }
---@alias lookout.ChecksState "passing" | "failing" | "pending" | "none"          -- AD-19
---@class lookout.PrDetail { number: integer, title: string, body: string, author: string, url: string, state: "OPEN"|"MERGED"|"CLOSED",
---  is_draft: boolean, base_ref: string, base_oid: Sha, head_ref: string, head_oid: Sha, viewer_is_author: boolean, checks: ChecksState,
---  merged_by: string?, merged_at: integer?, closed_by: string?, closed_at: integer?, updated_at: integer }
-- peek title age and the picker's "updated" column both read updated_at; the picker's +/− counts are the PrFile's for this file;
-- the panel's commit list is the local log merge_base..head through session:objects, not a GitHub field
```

**Depends on:** Result, async

### Store

**Responsibility:** Durable review state, shared by every worktree, merged item by item, with all-or-nothing writes (AD-4).
**Files:** `lua/lookout/types/store.lua`, `lua/lookout/core/store_merge.lua`, `lua/lookout/shell/store.lua`
**Interface:**

```lua
---@class lookout.Item { id: string, rev: string, prev_rev: string?, at: integer, deleted: boolean, value: any }
---@class lookout.ReviewDoc { schema: 1, key: string, drafts: table<string, lookout.Item>, viewed: table<string, lookout.Item>,
---  notes: table<string, lookout.Item>, refused: table<string, lookout.Item>, submission: lookout.Item? }   -- the last-reviewed head is the ref refs/lookout/reviewed/<n> (AD-4, AD-20)
---@alias lookout.ReviewKey string  -- "pr-142" | "commit-<sha>" | "branch-<safe>-<hash8>" | "since-<safe>-<hash8>-<from sha>"
store_merge.merge(base: ReviewDoc, mine: ReviewDoc, theirs: ReviewDoc) -> { doc: ReviewDoc, conflicts: { id: string, section: string }[] }
store_merge.lost(my_saved: table<string,string>, theirs: ReviewDoc) -> { id: string, section: string }[]
store_merge.describe_lost(entry: { id, section }, theirs: ReviewDoc) -> string   -- "lookout: your draft at path:line was replaced by a later save in another session"
store.new(opts: { root: string, rev_id: fun(): string, now: fun(): integer, on_lost: fun(lines: string[]) }) -> StorePort
---@class lookout.StorePort
-- load and save both run store_merge.lost against this session's my_saved_revs (AD-4 triggers 1 and 2); a reload on
-- FocusGained or R is a load (trigger 3). New replacements go to on_lost once, and are then recorded as reported.
---@field load fun(key: ReviewKey, cb)            -> { doc, readonly: boolean, lost: {id,section}[] }
---@field save fun(key: ReviewKey, base: ReviewDoc, mine: ReviewDoc, cb) -> { doc, conflicts, lost: {id,section}[] }
---@field claim_submission fun(key, record: SubmissionRecord, cb) -> { claimed: true } | { claimed: false, existing: SubmissionRecord }
---@field commit_prs_get fun(sha: string, cb) ; commit_prs_put fun(sha: string, prs: PrRef[], cb)
```

**Depends on:** Result, async, process (for the lock and fs work through `vim.uv`)

### Line mapping core

**Responsibility:** The pure arithmetic of PR hunks, drift, mapping and anchor relocation (AD-6).
**Files:** `lua/lookout/types/mapping.lua`, `lua/lookout/core/hunks.lua`, `lua/lookout/core/drift.lua`, `lua/lookout/core/mapping.lua`, `lua/lookout/core/anchor.lua`
**Interface:**

```lua
---@class lookout.LineRange { first: integer, last: integer }    -- 1-based, first <= last
---@class lookout.PrHunk { old_start: integer, old_count: integer, new_start: integer, new_count: integer, new_lines: string[], old_lines: string[] }
---@class lookout.FileDiff { path: string, old_path: string?, status: "A"|"M"|"D"|"R"|"C", binary: boolean, hunks: lookout.PrHunk[] }
---@alias lookout.Translation { kind: "same", range: LineRange } | { kind: "moved", range: LineRange } | { kind: "changed", range: LineRange } | { kind: "gone", near: integer }
---@alias lookout.Mapping { kind: "exact", range: LineRange } | { kind: "nearby", range: LineRange } | { kind: "insert", after: integer }
---@class lookout.Anchor { path: string, side: "LEFT"|"RIGHT", commit: string, range: LineRange?, snapshot: string[] }  -- range nil = file-level
---@alias lookout.Relocation { kind: "anchored", range: LineRange? } | { kind: "drifted", range: LineRange } | { kind: "outdated" }
hunks.parse(diff_text: string) -> lookout.FileDiff[]
drift.compute(old: string[], new: string[]) -> Drift ; drift.identity(n) ; drift.compose(a, b) -> Drift
drift.translate_range(d, r) -> Translation ; drift.translate_line(d, n) -> { kind: "same"|"moved"|"changed"|"gone", line: integer }
mapping.map_hunk(h: PrHunk, d: Drift, buf_len: integer) -> Mapping   -- same/moved → exact; changed/gone → nearby (clamped to ≥1 line in buffer); old_count 0 → insert
anchor.relocate(a: Anchor, d: Drift) -> Relocation                    -- same → anchored, moved → drifted, any changed/gone line → outdated
```

**Depends on:** none (pure; `vim.text.diff` with a `vim.diff` fallback)

### Session (per repository)

**Responsibility:** Repository facts, the PR index lifecycle (driven by LC-2), single-flight refresh, the one fetch path and the pruning of `refs/lookout/pr|base`, the hunk cache, and the `refreshed` event (AD-1, AD-13, AD-14, AD-18).
**Files:** `lua/lookout/orchestrator/session.lua`, `lua/lookout/shell/ports.lua`, `lua/lookout/core/index_machine.lua`, `lua/lookout/core/repo.lua`, `lua/lookout/core/notice.lua`, `lua/lookout/core/gh_parse.lua`
**Interface:**

```lua
---@class lookout.PrIndex { prs: PrSummary[], total_open: integer, shown: integer }   -- shown = min(total_open, max_prs), most recently updated kept
---@alias lookout.IndexState
---| { kind: "empty" }
---| { kind: "fresh", index: lookout.PrIndex, at: integer, tried_at: integer }
---| { kind: "stale", index: lookout.PrIndex, at: integer, tried_at: integer, error: lookout.Error }
---| { kind: "failing", tried_at: integer, error: lookout.Error }          -- no good index yet
---| { kind: "off", reason: lookout.Error }                                -- gh_missing / no_github_remote / not_git_repo
---@alias lookout.IndexEvent
---| { kind: "succeed", index: lookout.PrIndex, at: integer }
---| { kind: "fail", error: lookout.Error, at: integer }                   -- any non-quiet error, rate_limited included
---| { kind: "switch_off", reason: lookout.Error }                         -- result.is_quiet(reason)
---| { kind: "reset" }                                                     -- manual refresh while off
index_machine.transition(s: IndexState, e: IndexEvent) -> { ok: true, state: IndexState } | { ok: false, illegal: { from: string, event: string } }
index_machine.may_refresh(s: IndexState, reason: "focus"|"enter"|"manual", now: integer, ttl_s: integer) -> boolean
index_machine.age_minutes(s: IndexState, now: integer) -> integer?          -- stale only
---@class lookout.SessionPorts { git: GitPort, gh: GhPort, now: fun(): integer, notify: fun(msg: string, level: integer), log: LogPort, config: Config }
ports.session_ports(config: Config) -> SessionPorts      -- shell/ports.lua: the real adapters; setup (Phase 4) and CT-15 (Phase 3) both build the Session with it
Session.for_dir(cwd, ports, cb) -> Session                -- one per git common dir (registry in init.lua)
session:facts() -> RepoFacts ; session:index_state() -> IndexState
session:refresh(reason: "focus"|"enter"|"manual", cb?)    -- single-flight (joins); asks index_machine.may_refresh; feeds the outcome to transition
session:fetch_pr(pr: integer, oids: { head: Sha, base: Sha? }, cb)   -- the one fetch path: <oid>:refs/lookout/pr|base/<n>; records the OIDs as the PR's current ones
---@class lookout.ObjectNeed { pr: integer?, oids: Sha[]? }   -- what a refetch restores; at least one field set
session:read_objects(need: ObjectNeed, read: fun(cb), cb)  -- FR-074, owner of the rule (AD-22): runs read; on object_missing, one git fetch of the PR's
                                                          -- recorded head/base and of need.oids (<oid>:refs/lookout/commit/<oid>), then one re-run;
                                                          -- a second object_missing or a failed refetch answers object_missing{sha, pr?}, noticed once per kind
---@class lookout.ObjectReads { show, diff, diff_files, log, merge_base, rev_list_count, is_ancestor, check_attr, blame_line }  -- GitPort's signatures
session:objects(need: ObjectNeed) -> ObjectReads          -- each method runs through read_objects(need, …); the only object reads outside the Session
session:hunks(pr: integer, path: string, cb) -> { merge_base: Sha, diff: FileDiff, base_lines: string[] }   -- cached by (HEAD, pr head, path); reads through read_objects
session:pin(need: ObjectNeed) / unpin(need)               -- open reviews keep their pr, base and commit refs; Review pins on open and unpins on close
session:on_refreshed(fn) -> unsubscribe
```

**Depends on:** Process/git/gh adapters, Result, async, Line mapping core (hunks)

### Overlay orchestrator and views

**Responsibility:** Per-buffer PR marks, labels, status, navigation, peek and picker (US1 to US3).
**Files:** `lua/lookout/types/overlay.lua`, `lua/lookout/core/overlay.lua`, `lua/lookout/orchestrator/overlay.lua`, `lua/lookout/shell/overlay_view.lua`, `lua/lookout/shell/peek.lua`, `lua/lookout/shell/picker.lua`, `lua/lookout/shell/picker_telescope.lua`, `lua/lookout/shell/buffers.lua`
**Interface:**

```lua
---@class lookout.BufferSnapshot { bufnr: integer, path: string?, lines: string[], changedtick: integer }
---@class lookout.OverlayMark { line: integer, kind: "exact"|"nearby"|"insert", pr: integer, style: "open"|"draft"|"mine" }
---@class lookout.Overlay { marks: OverlayMark[], labels: { line: integer, text: string, pr: integer }[], regions: { first: integer, last: integer, prs: integer[] }[] }
overlay_core.build(per_pr: { pr: PrSummary, mappings: Mapping[] }[], viewer: string, buf_len: integer) -> Overlay   -- one label per PR region, "+N"
overlay_core.status(state: IndexState, touching: integer, now: integer) -> string   -- "⎇ 3 PRs" | "⎇ 3 PRs · stale 9m" | ""
---@class lookout.OverlayPorts { view: { draw: fun(bufnr, ov: Overlay, opts: { virt_text: boolean }), clear: fun(bufnr) }, snapshot: fun(bufnr): BufferSnapshot?, config: Config }
Overlay.new(session, ports) ; :buf_enter(bufnr) ; :buf_changed(bufnr) ; :buf_leave(bufnr) ; :toggle_virt_text()
:status(bufnr) -> string ; :prs_at(bufnr, line) -> PrSummary[] ; :peek(bufnr, line, i) -> Peek ; :touching(bufnr) -> PickerEntry[]
---@class lookout.PickerEntry { pr: PrSummary, text: string, preview: string[] }   -- text: "#n title · author · updated · +a −d"; preview: the PR's mapped
                                                                                    -- hunks in this file, computed before the picker opens (AD-11)
-- after every draw or clear, init.lua fires `User LookoutOverlayChanged` (data: { bufnr }); after every refresh outcome, `User LookoutRefreshed`
```

**Depends on:** Session, Line mapping core, async (Generations per bufnr)

### Review targets

**Responsibility:** Parse `:Review` arguments, choose the default target, classify a PR's state, and order the pick list (FR-020 to FR-024, FR-076).
**Files:** `lua/lookout/types/target.lua`, `lua/lookout/core/target.lua`, `lua/lookout/core/repo.lua`
**Interface:**

```lua
---@alias lookout.TargetRequest
---| { kind: "default" } | { kind: "pr", number: integer } | { kind: "commit", rev: string } | { kind: "since", rev: string? }
---| { kind: "pick" } | { kind: "worktree" } | { kind: "refresh" } | { kind: "close" } | { kind: "done" } | { kind: "invalid", text: string, usage: string }
---@alias lookout.ReviewTarget
---| { kind: "open_pr", pr: PrDetail, base: Sha, head: Sha, mode: { kind: "snapshot" } | { kind: "checked_out", root: string, private: boolean, local_only: integer, pr_only: integer } }
---| { kind: "merged_pr", pr: PrDetail, base: Sha, head: Sha } | { kind: "closed_pr", pr: PrDetail, base: Sha, head: Sha }
---| { kind: "commit", sha: Sha, parent: Sha?, message: string }
---| { kind: "since_last_look", branch: string, from: Sha, to: Sha, groups: MergedPrGroup[] }
---| { kind: "branch", branch: string, merge_base: Sha, root: string }          -- head = working tree incl. unsaved buffers
target.parse(args: string, repo: GitHubRepo) -> TargetRequest   -- "#N"/≤6-digit → pr; URL (same repo) → pr; ≥7 hex → commit
target.choose_default(facts: RepoFacts, current_pr: PrSummary?) -> "open_pr"|"since_last_look"|"branch"
target.classify(pr: PrDetail) -> "open_pr"|"merged_pr"|"closed_pr"
---@class lookout.PickList { header: string?, prs: PrSummary[] }
target.pick_list(index: PrIndex, viewer: string) -> PickList
-- order: review requested from viewer, then authored by viewer, then the rest (each by updated desc);
-- header = "showing <shown> of <total_open> open PRs" exactly when total_open > shown, else nil (FR-010)
target.hidden_line(index: PrIndex) -> string?    -- the same sentence; health.lua uses it, so the header has one source
```

`orchestrator/review.lua` serves `:Review pick` by passing `pick_list(...)` to the picker port. The header becomes `vim.ui.select`'s `prompt` or the telescope prompt title.

**Depends on:** Result

### Review orchestrator, panel and panes

**Responsibility:** The review tab: open and dispatch, files and viewed state, the inline and split diff, narrowing, interdiff, `gF`, the private worktree, close and status, the pick list, refresh, and the review-tab key handlers it owns (US4, US5, US10 to US13, FR-037).
**Files:** `lua/lookout/types/review.lua`, `lua/lookout/core/review.lua`, `lua/lookout/core/panel.lua`, `lua/lookout/core/inline.lua`, `lua/lookout/core/generated.lua`, `lua/lookout/orchestrator/review.lua`, `lua/lookout/orchestrator/checkouts.lua`, `lua/lookout/shell/tab.lua`, `lua/lookout/shell/file_pane.lua`, `lua/lookout/shell/object_buf.lua`
**Interface:**

```lua
---@class lookout.FileEntry { path: string, old_path: string?, status: "A"|"M"|"D"|"R"|"C", additions: integer, deletions: integer, blob: string?, generated: boolean, threads: integer }
---@alias lookout.ViewedStatus "viewed" | "changed" | "unviewed"
---@class lookout.Review { target: ReviewTarget, files: FileEntry[], viewed: table<string, { blob: string }>, narrowed: Sha?, interdiff: { from: Sha, to: Sha, rebased: boolean }?, layout: "inline"|"split", folds: table<string, boolean>, expanded: table<string, true>, baseline: { reviewed: Sha, commits: integer, rebased: boolean }? }
-- baseline: the last-reviewed head read from refs/lookout/reviewed/<n> when the tab loaded this head (AD-20); drives the ↻ line and i
review_core.toggle_viewed(r, path) -> Review ; review_core.status_of(r, entry) -> ViewedStatus ; review_core.next_unviewed(r, from) -> string?
review_core.adjacent_file(r, from: string?, dir: 1|-1) -> string?             -- ]f / [f, panel order, generated files last
review_core.toggle_expanded(r, path) -> Review                               -- = in the panel
review_core.narrow(r, sha) / widen(r) ; review_core.summary(r, drafts: integer) -> string   -- "#142 · 3/7 · 1 draft"
---@class lookout.PanelLine { text: string, spans: { col: integer, end_col: integer, hl: string }[], action: PanelAction?, fold: string? }
---@alias lookout.PanelAction
---| { kind: "file", path: string } | { kind: "hunk", path: string, line: integer }   -- hunk: a line of an expanded diff; <CR> opens path at line
---| { kind: "thread", id: string } | { kind: "draft", id: string } | { kind: "commit", sha: string } | { kind: "toggle", section: string }
---| { kind: "interdiff" } | { kind: "description" } | { kind: "generated" }
---@class lookout.PanelHeader { identity: string, byline: { author: string?, base: string?, checks: ChecksState?,
---  checkout: "snapshot"|"checked_out"|"private"|nil, merged: { by: string, at: integer }?, closed: { by: string, at: integer }? },
---  divergence: { local_only: integer, pr_only: integer }?, since_last_look: { commits: integer }? }   -- AD-19; optional lines only when they apply
review_core.header(r: Review, ctx: { now: integer }) -> PanelHeader
panel.render(r: Review, ctx: { header: PanelHeader, drafts, threads, outdated, notes, expanded_diffs: table<string, FileDiff>, commits: { sha, subject }[], now: integer }) -> PanelLine[]
-- line 2 for a PR: "<author> → <base> · ✓ checks · checked out" (✗ failing, ● pending, no checks part for none)
---@class lookout.InlineRender { virt_lines: { above: integer, lines: string[] }[], added: integer[], words: { line: integer, col: integer, end_col: integer }[], folds: LineRange[], hunks: integer[] }
inline.render(base: string[], head: string[]) -> InlineRender                -- hunks: first head line of each change, ascending (]c / [c)
---@class lookout.ReviewPorts { git: LocalGitPort, gh: GhPort, store: StorePort, view: ReviewViewPort, picker: PickerPort, keys: ReviewKeysPort, open_url: fun(url: string), notify, now, config }
Review.new(session, ports) ; :open(req: TargetRequest, at: { path: string?, line: integer? }?) ; :close(tab) ; :pick()
:open_file(tab, path, line?) ; :toggle_viewed(tab, path) ; :next_unviewed(tab) ; :adjacent_file(tab, dir) ; :narrow(tab, sha) ; :widen(tab)
:toggle_layout(tab) ; :toggle_expanded(tab, path) ; :goto_worktree(tab) ; :worktree(tab) ; :interdiff(tab) ; :refresh(tab) ; :browse(tab, at)
:status(tab) -> string ; :handle(tab) -> ReviewHandle
:note_review_work(tab)   -- AD-20: open PRs only; CAS update-ref refs/lookout/reviewed/<n> to the tab's head, once per head per tab
---@class lookout.ReviewHandle { tab: integer, target: ReviewTarget, note_review_work: fun() }   -- what comments.attach receives (AD-1)
:buf_changed(bufnr)      -- the debounced TextChanged/TextChangedI callback in init.lua calls it after Overlay:buf_changed; branch reviews whose
                         -- working file is bufnr re-snapshot it, recompute that file's diff and relocate viewed marks and notes through drift (FR-064)
:reload_state(tab)       -- init.lua calls it for every open review tab on FocusGained, and R calls it: store.load (runs lost, AD-4 trigger 3),
                         -- then the merged drafts, viewed marks and notes replace the in-memory ones and the panel re-renders
-- after every panel render, file render and state change, init.lua fires `User LookoutReviewChanged` (data: { tab, what })
-- every object read goes through session:objects(need) (AD-22): need = { pr = n } for PR targets, { oids = { sha } } for a commit review,
-- { oids = { merge_base } } for a branch review; the file list, per-file base and head content, check_attr, divergence counts, the commit list,
-- narrow-to-commit, gF's head lines and object-buffer lines all read through it
---@class lookout.CheckoutsPorts { git: LocalGitPort, notify, config }  -- no view port: checkouts draws nothing (stale-work exemption)
Checkouts.new(session, ports) ; :create(pr: integer, head: Sha, cb) -> { root: string } ; :cleanup_closed(open: table<integer, true>, cb) ; :kept_dirty() -> string[]
-- Review:worktree(tab) awaits session:read_objects({ pr = n }, :create), then checks the tab's Generations token before it reopens the review checked out
```

**Depends on:** Session, Review targets, Line mapping core, Store, Review keys and help, Safe display

### Review keys and help

**Responsibility:** The one declaration of review-tab actions and keys, their binding on every tab buffer, handler registration and `g?` help (FR-037, FR-075, AD-17).
**Files:** `lua/lookout/core/review_keys.lua`, `lua/lookout/shell/review_keys.lua`, `lua/lookout/shell/help_view.lua`, `lua/lookout/core/urls.lua`
**Interface:**

```lua
---@alias lookout.ReviewActionId
---| "next_hunk" | "prev_hunk" | "next_file" | "prev_file" | "next_unviewed" | "next_thread" | "prev_thread" | "thread_peek"
---| "goto_worktree" | "toggle_layout" | "browse" | "help" | "submit" | "refresh" | "interdiff" | "caught_up" | "expand_diff"
---| "toggle_viewed" | "open" | "widen" | "close" | "comment" | "suggest" | "file_comment" | "copy_notes"
---@class lookout.ReviewKeySpec { id: ReviewActionId, lhs: string, desc: string, buffers: ("panel"|"file"|"object"|"thread")[], targets: string[]? }  -- targets nil = all
review_keys.SPECS -> ReviewKeySpec[]                                            -- defaults: ]c [c ]f [f ]u ]t [t K gF t gx g? s R i D = <Space> <CR> <BS> q c S C y
review_keys.resolve(specs, user_keys: table<ReviewActionId, string|false>) -> { lhs: string, spec: ReviewKeySpec }[]   -- false drops the key
review_keys.help_lines(resolved, registered: table<ReviewActionId, true>, target_kind: string) -> string[]
---@class lookout.ReviewKeysPort { register: fun(id: ReviewActionId, handler: fun(ctx: { tab: integer, buf_kind: string, line: integer, action: PanelAction? })), attach: fun(tab: integer, bufnr: integer, buf_kind: string), help: fun(tab: integer) }
urls.pr(repo, n) ; urls.commit(repo, sha) ; urls.blob(repo, sha, path, line?) ; urls.compare(repo, base, branch) ; urls.thread(repo, raw: string) -> string?
```

`shell/review_keys.lua` maps only the actions that have a registered handler and that apply to the buffer kind and target kind. Split-mode `]c`/`[c` is not mapped, so Neovim's diff-mode motions apply.

**Depends on:** Config, Safe display

### Safe display

**Responsibility:** The single way lookout puts text on screen in buffers it creates: scratch buffers and floats with modelines off, and sanitized lines and virtual-text chunks (AD-8). It owns the safe-display rule (see "Owned rules").
**Files:** `lua/lookout/shell/safe_buf.lua`, `lua/lookout/core/text.lua`
**Interface:**

```lua
text.sanitize(s: string) -> string                       -- strips control chars except \t (ESC, CR, NUL, DEL, C1 included)
text.single_line(s: string) -> string ; text.fence_for(s: string) -> string
safe_buf.create(opts: { name: string?, filetype: string?, kind: "scratch"|"acwrite", float: table? }) -> { bufnr: integer, win: integer? }
-- sets modeline=false, swapfile=false, buftype=nofile|acwrite, bufhidden=wipe, b:lookout_safe=true
safe_buf.load_named(name: string) -> integer   -- fugitive:// object buffers: loads with the global 'modeline' off for the load, then sets the buffer's modeline=false and b:lookout_safe
safe_buf.set_lines(bufnr, first: integer, last: integer, lines: string[])   -- sanitizes every line
safe_buf.chunks(parts: { text: string, hl: string }[]) -> { [1]: string, [2]: string }[]   -- sanitized virt_text chunks
safe_buf.virt_lines(lines: { text: string, hl: string }[][]) -> { [1]: string, [2]: string }[][]   -- sanitized virt_lines
```

Fugitive's reader fills `fugitive://` buffers itself, and Neovim applies modelines while a buffer loads. So `load_named` turns the global option off around the load instead of setting the buffer option afterwards, which would come too late.

**Depends on:** none (core/text is pure)

### Comments orchestrator

**Responsibility:** Drafts and the composer, thread read, reply and resolve, refused replies, local notes, and submission driven by LC-1 (US6 to US8, FR-058, FR-107).
**Files:** `lua/lookout/types/comments.lua`, `lua/lookout/types/submit.lua`, `lua/lookout/core/drafts.lua`, `lua/lookout/core/threads.lua`, `lua/lookout/core/submit.lua`, `lua/lookout/core/submit_machine.lua`, `lua/lookout/core/notes.lua`, `lua/lookout/orchestrator/comments.lua`, `lua/lookout/shell/thread_view.lua`, `lua/lookout/shell/composer.lua`, `lua/lookout/shell/submit_view.lua`
**Interface:**

```lua
---@class lookout.Draft { id: string, kind: "line"|"range"|"suggestion"|"file", anchor: Anchor, body: string, relocation: Relocation, local_note: boolean }
---@alias lookout.SubmitState "idle"|"recorded"|"sent"|"posted"|"rejected"|"unknown"|"reconciling"
---@alias lookout.SubmitEvent "record"|"send"|"succeed"|"reject"|"lose"|"reload"|"retry"|"match"|"no_match"|"reconcile_failed"|"clear"
submit_machine.transition(s: SubmitState, e: SubmitEvent) -> { ok: true, state: SubmitState } | { ok: false, illegal: { from: SubmitState, event: SubmitEvent } }
---@class lookout.SubmissionRecord { id: string, state: "recorded"|"sent"|"unknown", login: string, pr: integer, commit: Sha, event: ReviewEvent, body: string, inline_count: integer, draft_ids: string[], fingerprint: string, started_at: integer }
submit.allowed_events(pr: PrDetail, viewer: string, target_kind: string) -> ReviewEvent[]      -- COMMENT only for own/merged/closed
submit.plan(drafts: Draft[], placeable: table<string, { LEFT: table<integer,true>, RIGHT: table<integer,true> }>, event, body) -> SubmitPlan   -- { inline, to_body, body_final, fingerprint }
submit.match(record, reviews: ReviewSummary[]) -> ReviewSummary?
drafts.relocate_all(drafts: Draft[], drifts: table<string, Drift>) -> Draft[] ; drafts.resume(drafts, path, range, side) -> Draft?
notes.markdown(notes: Draft[], quote: fun(path, range): string[]) -> string
---@class lookout.CommentsPorts { gh: GhPort, git: LocalGitPort, store: StorePort, view: { composer, thread, submit, signs }, notify, now, config, rev_id: fun(): string }
Comments.attach(review_handle) ; :compose(tab, { path, range?, side, kind }) ; :save(draft) ; :discard(id) ; :threads_at(tab, path, line)
:open_thread(tab, id) ; :reply(tab, id, text) ; :toggle_resolved(tab, id) ; :submit(tab) ; :confirm(tab, event, body) ; :copy_notes(tab)
-- object reads through session:objects({ pr = n, oids = <the anchors' commits> }): the old file at an anchor's commit for relocation,
-- the -U3 merge_base..head diff for placeable lines; body-bound quotes come from the draft's stored snapshot (FR-105), not a read
-- relocation runs whenever the tab loads a head that differs from a draft's anchor commit: at open and on R (AS-045 "when the review refreshes")
```

**Depends on:** Review orchestrator (handle), Store, Line mapping core, Process/git/gh adapters

### History orchestrator

**Responsibility:** Blame to PR (cached forever), and catch-up since the last look: its target (published to Review as `history.catch_up`), the first-use start choice and done (US9, US11). The interdiff is Review's (AD-20), and commit and merged-PR reviews are Review targets.
**Files:** `lua/lookout/types/history.lua`, `lua/lookout/core/history.lua`, `lua/lookout/orchestrator/history.lua`
**Interface:**

```lua
---@alias lookout.BlameAnswer { kind: "pr", pr: PrRef, commit: Sha } | { kind: "commit", commit: Sha, summary: string }
---@class lookout.MergedPrGroup { pr: PrRef?, commit: Sha, files: FileEntry[] }
history_core.parse_blame(porcelain: string) -> Sha? ; history_core.parse_fugitive_blame_line(line: string) -> string?
history_core.choose_pr(prs: PrRef[], default_branch: string) -> PrRef? ; history_core.group(commits, prs_by_commit) -> MergedPrGroup[]
history_core.rebased(is_ancestor: boolean) -> boolean ; history_core.recent_merges(log) -> RecentMerge[]
---@class lookout.HistoryPorts { git: LocalGitPort, gh: GhPort, store: StorePort, picker: PickerPort, notify, now }
History.new(session, ports) ; :blame(bufnr_snapshot, line, cb) -> BlameAnswer
History.catch_up(request: { branch: string, from: string? }, cb) -> ReviewTarget   -- published (AD-1): reads the last-look ref, or asks for a start point
:done(target, cb)                                         -- D and :Review done: compare-and-swap update of refs/lookout/last-look/<branch>
-- object reads through session:objects: blame_line with { oids = { HEAD } }; the catch-up range log with { oids = { from } }
```

**Depends on:** Session, Store, Review targets

### Setup, health, log, integrations

**Responsibility:** The public face, the configuration, the health report, the log view, and the optional relay and fugitive bridges.
**Files:** `lua/lookout/init.lua`, `lua/lookout/core/config.lua`, `lua/lookout/health.lua`, `lua/lookout/core/log.lua`, `lua/lookout/shell/log_view.lua`, `lua/lookout/core/relay_item.lua`, `lua/lookout/shell/relay.lua`, `lua/lookout/shell/fugitive.lua`
**Interface:**

```lua
require("lookout").setup(opts)            -- idempotent; parses config (invalid → one message, defaults kept); builds the real ports, no overrides accepted
-- User autocmds for statuslines and tablines: LookoutRefreshed, LookoutOverlayChanged { bufnr }, LookoutReviewChanged { tab, what }
require("lookout").overlay_status() -> string ; require("lookout").review_status() -> string
:Review [args] ; :Lookout log
-- config: { keys = { next_pr = "]p", prev_pr = "[p", peek = "<leader>rp", picker = "<leader>rP", toggle_virt_text = "<leader>rv",
--   blame_pr = "<leader>rb", <every ReviewActionId of AD-17>; each remappable or false }, include_drafts = true, max_prs = 200, ttl_s = 120, debounce_ms = 150,
--   timeouts = { gh_ms = 30000, fetch_ms = 120000, git_ms = 10000, submit_ms = 60000 }, repos = { [key] = "remote" | "owner/name" },
--   virt_text = true, generated = { lockfiles = { ... } } }
relay_item.items(ctx: RelayContext, selection: { path, range, lines, on_disk: boolean }) -> relay.Item[]
relay_item.quote_github(author: string, text: string) -> string   -- "Written by @<author> on GitHub, not by me:" + fenced text
```

**Depends on:** every orchestrator and adapter

---

## Data Flow

```
Overlay:  FocusGained/BufEnter autocmd or :Review refresh (init.lua) → Session.refresh (single-flight)
          → index_machine.may_refresh (TTL, rate gate, off) → gh.open_prs (GraphQL, paginated) → gh_parse → PrIndex (cap, most recent, total)
          → index_machine.transition(succeed | fail | switch_off) → IndexState                  [statusline count available]
          → git.fetch changed heads → refs/lookout/pr/N ; prune closed (unpinned) ; checkouts cleanup
          → refreshed event → User LookoutRefreshed → Overlay: per visible buffer
             BufferSnapshot (lines incl. unsaved) → for each touching PR (not current branch's):
             session:hunks (merge-base, diff -U0, base lines; cached) → drift(base_lines, buffer lines)
             → mapping.map_hunk → overlay_core.build → view.draw (if generation still current) → User LookoutOverlayChanged
          TextChanged/TextChangedI autocmd → shell/buffers debounce (150 ms) → Overlay:buf_changed (drift only)
             → Review:buf_changed (branch reviews of that file: re-diff against the merge base, relocate viewed marks and notes)
          every process exit → vim.schedule resumption in shell/process.lua → coroutine continues

Review:   :Review args (init.lua) → target.parse → resolve (facts, gh.pr incl. checks, session:fetch_pr base/head OIDs, pin) → ReviewTarget
          → session:objects(need).diff_files + check_attr + log → FileEntry[], commits ; store.load → viewed/drafts/notes ; gh.threads
          → read_ref(refs/lookout/reviewed/<n>) → baseline (AD-20) ; review_core.header → PanelHeader
          → review_core state → panel.render → tab view (User LookoutReviewChanged panel)
          → open file → session:objects(need).show base/head lines → inline.render → file_pane (User LookoutReviewChanged file)
          recording event (AD-20) → git.update_ref(refs/lookout/reviewed/<n>, head, old)
          :Review pick → target.pick_list(index, viewer) → picker (prompt / telescope prompt title = "showing N of M open PRs" when M > N)
          <leader>rP → Overlay:touching(bufnr) (entries with precomputed previews) → picker → choose → peek float
          review-tab key → shell/review_keys (resolved from core/review_keys + config) → registered handler
          FocusGained autocmd or R → Review:reload_state(tab) per open tab → store.load (lost → on_lost → one notify per replaced item)
             → merged drafts, viewed marks and notes replace the in-memory ones → panel re-render

Comments: c/S/C → anchor.capture → composer → store.save (lost check on the re-read, then merge)
          open or R loads a head ≠ a draft's anchor commit → session:objects reads → drifts by path → drafts.relocate_all
          s → submit.plan → submit view → confirm → store.claim_submission → LC-1 record/send → gh.submit_review
             → succeed: store.save(clear drafts + record) | reject: clear record, keep drafts | lose: keep record (unknown)
             next submit with a record → retry → gh.my_reviews → submit.match → match (clear) | no_match (post once)

History:  <leader>rb → session:objects({ oids = { HEAD } }).blame_line → store.commit_prs_get | gh.commit_prs → choose_pr → peek
          :Review (default branch) or since → Review → history.catch_up → read last-look ref | pick recent merge
             → session:objects({ oids = { from } }).log → group by PR → SinceLastLook target
          :Review done / D → git.update_ref(last-look, head, old)

Objects:  any object read → session:objects(need) → read_objects → read ; object_missing → one git fetch (pr head/base, need.oids)
          → one re-run → answer | object_missing{sha, pr?} (notice once per kind)
```

All transforms between the I/O steps are pure core functions. Every I/O step returns a `Result` through `async.await`. After each await, the orchestrator re-checks its generation token for the buffer or review.

---

## Lifecycles

### LC-1: Review submission

**Machine file:** `lua/lookout/core/submit_machine.lua`
**Kind:** typed-reducer
**States:** idle, recorded, sent, posted, rejected, unknown, reconciling

| Event | From | To |
|---|---|---|
| record | idle | recorded |
| send | recorded | sent |
| succeed | sent | posted |
| reject | sent | rejected |
| lose | sent | unknown |
| reload | recorded, sent | unknown |
| retry | unknown | reconciling |
| match | reconciling | posted |
| no_match | reconciling | idle |
| reconcile_failed | reconciling | unknown |
| clear | posted, rejected | idle |

How the states are used:
- **`reload`** is the transition a new session applies to any persisted record, since it cannot know whether the mutation left.
- **Persisted states.** Only `recorded`, `sent` and `unknown` are ever persisted, in `SubmissionRecord.state`.
- **`posted`** clears the drafts the record lists and the record itself, in one store write.
- **`rejected`** clears only the record.
- **The machine's types.** `SubmitState` and `SubmitEvent` are declared in `lua/lookout/types/submit.lua` (CT-7). The machine is the only module that decides a transition. `orchestrator/comments.lua` imports it and branches only on the state it returns.

### LC-2: PR index freshness

**Machine file:** `lua/lookout/core/index_machine.lua`
**Kind:** typed-reducer
**States:** empty, fresh, stale, failing, off

| Event | From | To |
|---|---|---|
| succeed | empty, fresh, stale, failing | fresh |
| fail | fresh, stale | stale |
| fail | empty, failing | failing |
| switch_off | empty, fresh, stale, failing | off |
| reset | off | empty |

How the states are used:
- **`succeed`** carries the new index and its time. `fresh` records `at` and `tried_at`.
- **`fail`** carries any error that `result.is_quiet` does not mark, `rate_limited` included. `stale` keeps the last good index and its `at`, so the statusline shows `· stale Nm` from `age_minutes` (FR-012, SC-007). `failing` has no index, so the overlay draws nothing and the status string is empty.
- **`switch_off`** carries `gh_missing`, `no_github_remote` or `not_git_repo`. `off` draws nothing and notifies nothing (FR-073).
- **`reset`** is applied only by a manual `:Review refresh` in `off`, so a user who installs `gh` can turn the overlay back on without restarting.
- **`may_refresh(state, reason, now, ttl_s)`**, also in the machine file, decides the triggers:
  - `off`: true only for `manual`
  - a `stale` or `failing` state whose error is `rate_limited` with `now < reset_at`: false for `focus` and `enter`
  - `enter`: false while `now - tried_at < ttl_s` (NFR-004)
  - otherwise true
- **Who imports it.** `orchestrator/session.lua` applies transitions and asks `may_refresh`. Single-flight joining is the Session's own concern. `core/overlay.lua`'s `status` reads the state through `age_minutes`. `IndexState` and `IndexEvent` are declared in `lua/lookout/types/overlay.lua` (CT-2).

---

## Invariants

### INV-1: The functional core performs no I/O

**Tier:** advisory
**Owner module:** none
**Unowned reason:** A prohibition over every file in lua/lookout/core/; there is no implementation to home. Loom's linter does not read Lua, so the project suite's tests/core/purity_spec.lua scans for it instead, outside Loom's enforcement.
**Statement:** No file under lua/lookout/core/ references vim.api, vim.fn, vim.system, vim.uv, vim.loop, vim.schedule, vim.defer_fn, vim.cmd, vim.notify, vim.ui, vim.keymap, vim.bo, vim.wo, vim.b, vim.w, vim.g, vim.o, vim.opt, io., os.time, os.date, os.getenv or math.random. Pure helpers (vim.text.diff / vim.diff, vim.json, vim.tbl_*, vim.list_*, vim.split, vim.startswith, vim.deep_equal, vim.inspect) are allowed. Time, ids and randomness arrive as parameters.

### INV-2: No comment is written on behalf of an agent

**Tier:** advisory
**Owner module:** none
**Unowned reason:** A prohibition (FR-153, OOS-001); no module implements it, every comment path must simply not take agent output.
**Statement:** Draft bodies, thread replies and review bodies come only from text the person typed in a lookout composer, thread reply area or submit body. Nothing received from relay or any agent reaches orchestrator/comments.lua or core/gh_mutation.lua.

---

## Owned rules (project-suite matrix specs)

These rules are applied at two or more entry points. Each has exactly one implementation, the owner, and every other entry point calls the owner.

**Deliberate deviation from the executable-models policy.** Read strictly, the policy declares every rule like these as an owned `## Invariants` entry, with `**Owner module:**`, `**Sibling entry points:**` and `**Matrix test:**`. This plan does not, and the reason is a limit of Loom's engine, not of the design (AD-9):
- **An owned entry would stop every Wave.** Loom's owner verification reads only TypeScript and Java. A Lua owner, matrix test or sibling makes sibling coverage and mutation block every Wave Gate as `unsupported-language`. A mutation exemption does not lift the block, because the coverage half still cannot read Lua.
- **An unowned entry would be false.** `**Owner module:** none` would misstate the design, since each rule has one implementing module.
- **What stands in for the engine.** The table below carries every field an owned invariant carries, and the matrix specs run in the project suite at every Task and Wave Gate. The engine cannot check that a matrix spec reaches every sibling, so each spec checks that itself with its catch-all row.
- **What changes this.** When Loom's owner verification reads Lua, each row becomes an `## Invariants` entry with these same fields.

This table carries the fields an owned invariant carries: owner, every sibling entry point, and a matrix spec. The matrix specs are ordinary project-suite specs, run at every Task and Wave Gate:
- **Rows.** Each matrix spec drives the rule through the owner and through every sibling, one row each, and fails if a sibling diverges.
- **Catch-all.** Because the engine does not check that a matrix spec reaches every site, each spec also has a catch-all row that fails when a site outside this table applies the rule on its own.
- **Ordering.** A Task that adds or changes a sibling depends on the Task that builds the owner, and adds or updates the sibling's row in the same Task.
- **Timing.** Each matrix spec lands with its owner, no later than the first Wave that changes a sibling.

| Rule | Owner | Siblings | Matrix spec |
|---|---|---|---|
| Git writes stay inside `refs/lookout/*` and `<common>/lookout/worktrees/`; no command touches the user's branches, tags, index, stash or working tree (FR-070, NFR-011) | `lua/lookout/core/gitcmd.lua` (the closed op set; constructors refuse any other ref or directory) | `lua/lookout/shell/git.lua` (runs only gitcmd-built specs; no raw-argv entry), `lua/lookout/orchestrator/session.lua` (refresh fetch, `fetch_pr`, `read_objects`' refetch into `refs/lookout/pr|base/<n>` and `refs/lookout/commit/<oid>`, prune), `lua/lookout/orchestrator/review.lua` (base and head fetched through `session:fetch_pr` when a review opens, the `refs/lookout/reviewed/<n>` update at AD-20's event), `lua/lookout/orchestrator/checkouts.lua` (worktree add and remove), `lua/lookout/orchestrator/history.lua` (last-look update) | `tests/matrix/git_write_confinement_spec.lua` |
| Every line translation through local or head changes uses drift (FR-053, SC-001) | `lua/lookout/core/drift.lua` (also the only caller of `vim.text.diff`/`vim.diff`, word spans included) | `lua/lookout/core/mapping.lua` (overlay), `lua/lookout/core/anchor.lua` (drafts, notes), `lua/lookout/core/drafts.lua` (relocate_all), `lua/lookout/core/inline.lua` (line pairing and word spans through drift), `lua/lookout/orchestrator/review.lua` (gF, branch-review viewed marks) | `tests/matrix/drift_translation_spec.lua` |
| Approve and Request changes are impossible on one's own, merged or closed PRs (FR-055, NFR-013) | `lua/lookout/core/submit.lua` (`allowed_events`) | `lua/lookout/shell/submit_view.lua` (offered options), `lua/lookout/orchestrator/comments.lua` (refuses a disallowed event at confirm), `lua/lookout/core/gh_mutation.lua` (the mutation builder refuses an event outside the plan's `allowed` list) | `tests/matrix/submit_events_spec.lua` |
| Persisted writes go through lock, merge, tmp and rename (FR-101, NFR-020, NFR-023) | `lua/lookout/shell/store.lua` | `lua/lookout/orchestrator/review.lua` (viewed marks; the branch review's relocated viewed marks and notes on `buf_changed`), `lua/lookout/orchestrator/comments.lua` (drafts, local notes, refused replies, submission), `lua/lookout/orchestrator/history.lua` (commit-prs cache) | `tests/matrix/store_writes_spec.lua` |
| Work for a left buffer or a closed review is discarded, never drawn (NFR-006, AS-020) | `lua/lookout/async.lua` (`Generations`) | `lua/lookout/orchestrator/overlay.lua` (per bufnr), `lua/lookout/orchestrator/review.lua` (per tab: open after close, inline re-render on edits, branch-review `buf_changed`, `reload_state`, the reopen after `Checkouts:create`, the interdiff view), `lua/lookout/orchestrator/comments.lua` (per tab: threads load after close), `lua/lookout/orchestrator/history.lua` (blame answer after the peek's buffer is left). **Named exemptions, not siblings:** `lua/lookout/orchestrator/session.lua` and `lua/lookout/orchestrator/checkouts.lua` | `tests/matrix/stale_work_spec.lua` |
| Text lookout puts on screen in buffers it creates is sanitized and shown with modelines off (AD-8) | `lua/lookout/shell/safe_buf.lua` (create, load_named for fugitive names, set_lines, chunks, virt_lines; sanitizing by `core/text.lua`) | `lua/lookout/shell/overlay_view.lua` (labels), `lua/lookout/shell/peek.lua`, `lua/lookout/shell/picker.lua` (entries single-lined and sanitized), `lua/lookout/shell/picker_telescope.lua` (previews), `lua/lookout/shell/log_view.lua`, `lua/lookout/shell/tab.lua` (panel: titles, description, expanded diffs), `lua/lookout/shell/file_pane.lua` (deleted-line virt_lines), `lua/lookout/shell/object_buf.lua`, `lua/lookout/shell/help_view.lua`, `lua/lookout/shell/thread_view.lua`, `lua/lookout/shell/composer.lua` (quoted code), `lua/lookout/shell/submit_view.lua`, `lua/lookout/core/result.lua` and `lua/lookout/core/store_merge.lua` (`describe` and `describe_lost` single-line and sanitize the fields they interpolate), `lua/lookout/init.lua` (the one `vim.notify` binding sanitizes every message) | `tests/matrix/safe_display_spec.lua` |
| On a missing git object, refetch once, then report `object_missing` (FR-074, AS-019, AD-22) | `lua/lookout/orchestrator/session.lua` (`read_objects`, reached through `session:objects(need)`) | `orchestrator/session.lua` (`hunks`); `orchestrator/review.lua` (PR base and head reads for open, merged and closed PRs; the file list, `check_attr`, per-file content, the commit list, narrow-to-commit, divergence counts, `gF`'s head lines, object-buffer lines and the read before a `fugitive://` name; `:Review worktree`'s `Checkouts:create`; the commit review's commit and parent; the branch review's merge-base reads; the interdiff and its rebase check); `shell/object_buf.lua` and `shell/fugitive.lua` (show only what Review read; run no git); `orchestrator/comments.lua` (the old file at an anchor's commit for relocation; submit's `-U3` placeable-line diff); `orchestrator/history.lua` (blame; the catch-up range log) | `tests/matrix/object_refetch_spec.lua` |

How each matrix spec catches a divergent or unlisted site:

| Matrix spec | Sibling rows | Catch-all row |
|---|---|---|
| `git_write_confinement_spec` | Drives each sibling's write path in a temp repository with `shell/process.run` wrapped to record argv. Asserts: every git argv is one `gitcmd.classify(argv)` recognizes; every written ref is under `refs/lookout/`; every worktree is under `<common>/lookout/worktrees/`; `state_snapshot` (refs outside `refs/lookout`, index checksum, stash, `status --porcelain=v2`) is unchanged. | Scans `lua/lookout/**/*.lua`: only `shell/git.lua` passes `exe = "git"` to `process.run`, and only `core/gitcmd.lua` holds git subcommand literals that write (`fetch`, `update-ref`, `worktree`, and the forbidden `checkout`, `switch`, `reset`, `stash`, `branch`, `tag`, `commit`, `merge`, `rebase`, `push`, `gc`). |
| `drift_translation_spec` | Same edit scripts run through mapping, anchor, drafts, inline and review's `gF`; all agree with `drift.translate_range`. | Scans `lua/lookout/**/*.lua`: `vim.text.diff` and `vim.diff` appear only in `core/drift.lua`. |
| `submit_events_spec` | Own, merged and closed PR fixtures: submit_view offers Comment only; comments refuses `APPROVE` and `REQUEST_CHANGES` at confirm; gh_mutation refuses to build them. | Scans `lua/lookout/**/*.lua` outside `lua/lookout/types/`: the event literals `APPROVE` and `REQUEST_CHANGES` appear only in `core/submit.lua` and `core/gh_mutation.lua`. |
| `store_writes_spec` | Each sibling's save path under a concurrent second writer: lock taken, merge applied, tmp and rename used. | Scans `lua/lookout/**/*.lua`: file writes (`io.open` with a write mode, `vim.uv.fs_open`/`fs_write`/`fs_rename`/`fs_unlink`, `vim.fn.writefile`, `os.rename`, `os.remove`) appear only in `shell/store.lua`. |
| `stale_work_spec` | Each sibling's flow with `LOOKOUT_SLOW_GIT` delaying the awaited step; the buffer is left or the tab closed mid-flight; nothing is drawn, and the User event does not fire for the stale work. Review's row includes `:Review worktree` with `worktree` delayed and the tab closed mid-flight: no review reopens. | Scans `lua/lookout/orchestrator/*.lua`. (1) Every file that calls `async.await`, except the two named exemptions, also creates or receives a Generations token and calls `:current(` on it. (2) The exemptions hold to their reason: neither file names `view`, `safe_buf`, `nvim_buf_`, `nvim_win_` or `nvim_exec_autocmds`, and neither requires a `lookout.shell.` module. A new orchestrator that awaits without a token fails (1). An exempt file that starts drawing fails (2). |
| `safe_display_spec` | Each sibling driven with a hostile fixture: a PR title, body, thread comment and file content holding ESC sequences, CR, NUL, DEL and C1 characters, and `vim: set …:` modelines at the top and bottom. Asserts no buffer line or virtual-text chunk in lookout's namespaces holds a control character other than `\t`, and no option a modeline names was set. The notification row raises `reply_refused` and `submit_rejected` with hostile GitHub reasons and asserts every captured `vim.notify` message is one line with no control character. | Dynamic: after all rows, every buffer created during the spec that is not a file on disk has `b:lookout_safe == true` and `modeline == false`. Static: `nvim_create_buf`, `nvim_buf_set_lines` and `nvim_buf_set_text` appear only in `shell/safe_buf.lua`; every `virt_text =` and `virt_lines =` in `lua/lookout/shell/` takes a `safe_buf.` call; `vim.notify` appears only in `init.lua`. |
| `object_refetch_spec` | Each sibling's read runs in a temp repository where the object it needs is gone locally (its lookout ref deleted and the repository pruned by the test, never by lookout). Two cases per row: the bare origin still serves the object, so the git shim's log shows exactly one refetch `git fetch` and the read answers; the origin lacks it too, so there is one refetch, then `object_missing{sha, pr?}`, and `vim.notify` gets one line the first time and none for the next row's miss (one notice per kind). The fugitive row needs fugitive from `tests/deps` and lands in Phase 8. | Static: (1) outside `orchestrator/session.lua`, `shell/git.lua` and `shell/ports.lua`, no file calls an object-reading method (`show`, `diff`, `diff_files`, `log`, `merge_base`, `rev_list_count`, `is_ancestor`, `check_attr`, `blame_line`) on a `git` value; such calls appear only on a value returned by `session:objects(`. (2) In `lua/lookout/types/`, the `git` field of `ReviewPorts`, `CommentsPorts`, `HistoryPorts`, `CheckoutsPorts` and every other orchestrator port class is `lookout.LocalGitPort`, and `LocalGitPort` declares none of those methods. (3) `shell/object_buf.lua` and `shell/fugitive.lua` neither require `lookout.shell.git` nor call `process.run`. A new orchestrator that reads objects through its own port fails (1) or (2). |

**Why the Session and checkouts are exempt from the stale-work rule.** A generation token marks work that belongs to one buffer or one tab, so that the work can be dropped when the buffer or tab goes away. Neither file does such work, and neither draws:
- **The Session.** It refreshes the repository's index, fetches, prunes, reads objects and loads hunks, and its results belong to the repository, which outlives every buffer and tab. Its consumers await it and check their own tokens afterwards: Overlay after `session:hunks`, Review after `session:fetch_pr` and every `session:objects` read.
- **Checkouts.** It adds and removes private worktrees, and its ports have no view (`CheckoutsPorts`). Its only caller with an on-screen result is `Review:worktree`, which checks the tab's token after awaiting `Checkouts:create`.

So the rule binds where drawing happens. Catch-all (2) fails the moment either exemption gains a path to the screen.

**Why the object-refetch rule's owner is the Session.** The refetch needs the PR's recorded OIDs and the one fetch path, and both live in the Session (AD-14). Owning the rule there lets the ports enforce it: an orchestrator holding only a `LocalGitPort` cannot read an object any other way (AD-22).

---

## Contracts

All acceptance specs are Lua specs run by `tests/run.lua`. Every testcase name starts with the Requirement id it decides and a colon (`it("AS-001: …")`). Production modules are `require`d inside each `it` body, never at file top level, so a module that does not exist yet fails the testcase instead of breaking collection (a RED freeze refuses collection errors). Each contract's `---@meta` types file holds the ADTs its slice shares across modules, declared once (frozen ADTs). Implementation files reference these annotation names and never redeclare them. No Export bindings are declared (AD-9).

**Runtime seams (AD-15).** CT-2 to CT-14 cover editor-facing routes, and each declares the production seams its routes pass through. Every acceptance file of such a contract names every seam of its contract in its own code. The support worlds do not count, because Lua's `require` is not a relative import:
- `setup`: `lua/lookout/init.lua`. Builds the real ports and registers the autocmds, keymaps, `:Review`, `:Lookout` and the User events. It accepts no port overrides.
- `nvim_exec_autocmds`: Neovim's autocmd dispatcher. FocusGained, BufEnter, BufLeave, TextChanged and TextChangedI reach lookout only through the callbacks `setup` registered.
- `nvim_feedkeys`: Neovim's mapping dispatcher, mode `"mx"`. Keys reach lookout only through the mappings `setup` and `shell/review_keys.lua` created, remaps included.
- `nvim_cmd`: Neovim's Ex-command dispatcher. `:Review …`, `:Lookout log` and `:checkhealth lookout` go through it.
- `wait`: `vim.wait`, Neovim's event loop. It delivers `vim.system` exits, the `vim.schedule` resumptions in `shell/process.lua`, and the timers (the debounce in `shell/buffers.lua`).

CT-15 is the one contract below `setup` (AD-15, AD-16). Its seams are:
- `session_ports`: `lua/lookout/shell/ports.lua`, the constructor of the real Session ports that `setup` also uses.
- `for_dir`: `Session.for_dir`, the Session's production constructor.
- `wait`: the event loop, as above.

GitHub is reached only through the stand-in `tests/support/bin/gh`, which `setup` (or `session_ports`) resolves from `PATH`. Its call log is the counting point for every GitHub effect. The git shim's call log (`LOOKOUT_FAKE_GIT_LOG`) is the counting point for fetches.

Acceptance lines may anchor only FR and AS ids. The NFR and SC criteria each contract also decides are named in its testcases' descriptions next to the FR or AS anchor, never as an anchor. Their coverage is:

| Contract | Also decides |
|---|---|
| CT-1 | SC-001 (the four mapping and relocation laws) |
| CT-2 | NFR-003, NFR-004, NFR-006, SC-006, SC-007 |
| CT-7 | NFR-013, NFR-021, SC-003, SC-005 |
| CT-8 | NFR-020, NFR-023, SC-004 |
| CT-10 | NFR-001, NFR-010, NFR-011, NFR-022, SC-002, SC-008 (13 kinds) |
| CT-12 | NFR-012 |
| CT-13 | NFR-002, NFR-005 (index refresh), SC-009 (buffer entry, edit remap, index refresh) |
| CT-14 | NFR-005 (panel, first file diff), SC-009 (tab panel, first file diff) |
| CT-15 | NFR-002 (the Session's share of buffer entry, cached and on a hunk-cache miss), NFR-005 (the Session's share of the index refresh) |
| CI matrix | NFR-024, SC-010 |

### CT-1: Line mapping laws

**Types file:** `lua/lookout/types/mapping.lua`
**Acceptance tests:**
- `tests/acceptance/mapping_spec.lua` — FR-002
**Supported domain:** `tests/acceptance/mapping_spec.lua`
**Entry point:** `lua/lookout/core/mapping.lua`
**Statement:** Seeded property suites (LOOKOUT_SEED) hold for generated files and PR hunks:
- With no drift, every hunk maps exact to its own range.
- Mapped ranges stay inside the buffer and keep their order.
- A hunk whose lines no drift touches maps exact.
- Relocating an anchor through drift A and then B equals relocating it through compose(A, B).

The three mapping outcomes are distinct. An edited line inside a hunk's range never yields exact. An anchor with any changed line is outdated, never re-placed.

### CT-2: Overlay

**Types file:** `lua/lookout/types/overlay.lua`
**Acceptance tests:**
- `tests/acceptance/overlay_spec.lua` — AS-001, AS-002, AS-003, AS-004, AS-005, AS-006, AS-007, AS-008, AS-009, AS-010, AS-015, AS-016, AS-018, AS-019, AS-020, FR-001, FR-003, FR-004, FR-005, FR-006, FR-007, FR-008, FR-009, FR-010, FR-012, FR-072
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports, autocmds, keymaps, commands, User events)
- `nvim_exec_autocmds` (Neovim autocmd dispatch: FocusGained, BufEnter, BufLeave, TextChanged, TextChangedI)
- `nvim_feedkeys` (Neovim mapping dispatch: the virtual-text toggle, default and remapped)
- `nvim_cmd` (Neovim Ex-command dispatch: Review refresh)
- `wait` (vim.wait: event loop delivering process exits, vim.schedule resumptions and the debounce timer)
**Statement:** The tests run in a temp repository whose bare origin carries the PR heads, with the stand-in gh answering the index from `tests/acceptance/support/overlay_world.lua` scenarios. They call `setup`, trigger through the dispatchers and observe extmarks in lookout's namespaces, `overlay_status()`, the User events, the captured `vim.notify` and the stand-in gh's call log. On screen:
- marks per line, with kind and style
- one label per PR region, with `+N`
- the current branch's PR excluded
- drafts dimmer, or absent when excluded
- renamed files mapped
- labels toggled without touching signs (AS-009, FR-005): the test presses `<leader>rv` through `nvim_feedkeys` in the overlaid buffer, and the virt-text extmarks go while the sign extmarks stay. A second press brings them back. With `keys = { toggle_virt_text = "<leader>xv" }` passed to `setup`, `<leader>xv` toggles and `<leader>rv` is not mapped. With `toggle_virt_text = false`, neither is mapped. No testcase calls a toggle function directly.
- the status string `⎇ N PRs`, with `· stale Nm` after a failure (the clock is advanced by the world's `os.time` stand-in)

Also decided here:
- **Triggers.** FocusGained, BufEnter (past the TTL) and `:Review refresh` each refresh. N ≥ 2 triggers dispatched while a refresh runs (the stand-in gh delays its answer) produce exactly one index query in the call log.
- **TTL.** An entry-triggered refresh is skipped inside the TTL.
- **Edits.** After `nvim_buf_set_lines` and a dispatched TextChanged or TextChangedI, the marks are recomputed exactly once, after 150 ms without edits (one `LookoutOverlayChanged` per pause, none before it), with no new git or gh call.
- **Failure.** A failed refresh keeps the last good marks and notifies once per kind.
- **Missing objects (AS-019).** Entered through BufEnter, a force-pushed PR whose commit is gone refetches once and then reports `object_missing` once, while the other PRs' marks are drawn. FR-074's Session-level rule is decided by CT-15.
- **Left buffers.** Work for a left buffer is never drawn: `LOOKOUT_SLOW_GIT` delays the diff and the test dispatches BufLeave and BufEnter on another buffer mid-flight.
- **Limit.** Above `max_prs`, the most recently updated PRs are kept, without a notification.

### CT-3: Overlay navigation, peek and picker

**Types file:** none
**No types reason:** The slice consumes CT-2's Overlay, PrSummary and Peek types.
**Acceptance tests:**
- `tests/acceptance/overlay_view_spec.lua` — AS-011, AS-012, AS-013, AS-014, FR-011
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports, autocmds, keymaps, commands, User events)
- `nvim_exec_autocmds` (Neovim autocmd dispatch: BufEnter draws the overlay)
- `nvim_feedkeys` (Neovim mapping dispatch: ]p, [p, the peek and picker keys, the float's keys, telescope's prompt keys)
- `wait` (vim.wait: event loop delivering process exits, vim.schedule resumptions and telescope's finder)
**Statement:** In the CT-2 world, with real buffers, extmarks and floats, every key pressed through `nvim_feedkeys`:
- `]p` and `[p` visit the PR-touched regions in file order and in reverse.
- The peek float (`<leader>rp`) has the title `#<n> <title> · <author> · <age>`, where the age is the PR's `updated_at`, and shows the PR's hunk diffed against the current lines.
- `<Tab>`/`<S-Tab>` cycle the PRs on a line. `y` copies the PR URL built by `core/urls.lua` to the `+` and `"` registers, `o` opens a review at that file and line, and `q`/`<Esc>` close the float.
- **The picker with telescope loaded (production's path, AD-11, AD-21).** The testcase calls `use_deps({ "plenary.nvim", "telescope.nvim" })` before `setup`. `<leader>rP` in a file touched by 4 PRs opens a telescope picker. Read through telescope's public `telescope.actions.state.get_current_picker` on the prompt buffer:
  - the 4 entries, each with title, author, updated time and the PR's +/− counts for this file
  - the previewer buffer for the selected entry, which holds that PR's hunks in this file, has `b:lookout_safe == true`, and changes to the next PR's hunks after `<C-n>` is fed
  - `<CR>` closes the picker and opens the peek float on the chosen PR.
  A missing `tests/deps` checkout fails the testcase (AD-21).
- **The picker without telescope (the native fallback, AD-11).** With no `use_deps`, `<leader>rP` calls the world's `vim.ui.select` stand-in with the same 4 entries and no preview, because the native backend has none. Choosing the second entry opens the peek float on that PR's hunks in this file, which is how the fallback shows the hunks.

### CT-4: Review targets and repository choice

**Types file:** `lua/lookout/types/target.lua`
**Acceptance tests:**
- `tests/acceptance/target_spec.lua` — AS-023, FR-010, FR-020, FR-021, FR-022, FR-023, FR-024, FR-076
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports, autocmds, keymaps, commands, User events)
- `nvim_cmd` (Neovim Ex-command dispatch: Review with every argument form)
- `nvim_feedkeys` (Neovim mapping dispatch: telescope's prompt keys in the telescope pick case)
- `wait` (vim.wait: event loop delivering process exits, vim.schedule resumptions and telescope's finder)
**Statement:** Every case runs `:Review <args>` through `nvim_cmd` in a temp repository with the stand-in gh, and observes the tab that opens (or does not), the captured `vim.notify`, the `vim.ui.select` stand-in, and the call log.
- **Arguments.** `:Review` accepts exactly: a number, `#number`, a PR URL of the session's repository, a commit SHA, `since [<rev>]`, `pick`, `worktree`, `refresh`, `close` and `done`. Anything else opens nothing and shows one usage line that lists every form.
- **Default target.** `:Review` with no argument opens, in order: the branch's open PR, then the catch-up on the default branch, then the branch review.
- **PR state.** A PR opens as an open-PR, merged-PR or closed-PR review according to its GitHub state.
- **Pick order.** `:Review pick` lists review-requested PRs first, then the viewer's own, then the rest.
- **Pick header.** With 340 open PRs and the default limit, the picker's prompt reads exactly `showing 200 of 340 open PRs`. With no hidden PRs there is no header. Neither case notifies. Each case runs on both backends:
  - **telescope loaded** (`use_deps({ "plenary.nvim", "telescope.nvim" })` before `setup`, AD-21): the prompt title of the picker `:Review pick` opens, read through `telescope.actions.state.get_current_picker`, is the header, or `lookout` with none. The order of the entries is the pick order. `<CR>` fed through `nvim_feedkeys` on the second entry opens that PR's review.
  - **native:** the `prompt` passed to the `vim.ui.select` stand-in is the header, or absent with none.
- **Repository choice.** lookout queries the fork parent's repository when `origin` is a fork with a local remote for the parent, otherwise `origin`, and a per-repository override wins. Each case is visible in the owner and name variables of the call log's GraphQL queries.

### CT-5: Review tab

**Types file:** `lua/lookout/types/review.lua`
**Acceptance tests:**
- `tests/acceptance/review_panel_spec.lua` — AS-024, AS-025, FR-031, FR-032, FR-033
- `tests/acceptance/review_tab_spec.lua` — AS-021, AS-022, AS-026, AS-027, AS-028, AS-029, AS-030, AS-031, AS-032, AS-033, AS-034, AS-035, AS-036, AS-037, FR-030, FR-034, FR-035, FR-036, FR-038, FR-039, FR-040
- `tests/acceptance/review_keys_spec.lua` — FR-037
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports, autocmds, keymaps, commands, User events)
- `nvim_cmd` (Neovim Ex-command dispatch: Review and its arguments)
- `nvim_feedkeys` (Neovim mapping dispatch: every review-tab key, remaps included)
- `wait` (vim.wait: event loop delivering process exits and vim.schedule resumptions)
**Statement:** The review tab renders and behaves as the spec says. Every file opens the review with `:Review` through `nvim_cmd` in a temp repository with the stand-in gh (`tests/acceptance/support/review_world.lua`) and acts through keys.
- **Panel and inline rendering (golden tests on the real buffers):**
  - The panel buffer's lines and highlight extmarks equal the goldens. The header and every section are present. Optional lines appear only when they apply. Every line has an action. Generated files collapse into one line. A section folds and unfolds with its key.
  - **Check status (AS-024, FR-031, AD-19).** The stand-in gh's PR-detail fixture is served with each `statusCheckRollup.state` in turn: `SUCCESS`, `FAILURE`, `ERROR`, `PENDING`, `EXPECTED` and null. Line 2 of the panel reads `alice → main · ✓ checks · snapshot`, `… · ✗ checks · …` (twice), `… · ● checks · …` (twice), and `alice → main · snapshot` with no checks part, each with its highlight extmark. A rollup on a commit other than `headRefOid` shows `● checks`. In a checked-out review the line ends in `checked out`, and in a lookout worktree in `checked out · private`. `R` re-queries PR detail, and a rollup that changed from `PENDING` to `SUCCESS` changes the line.
  - In the file pane, deleted lines are virtual and do not shift line numbers. Added lines and changed words are highlighted. Unchanged runs longer than 3 lines of context fold.
- **The key set (`review_keys_spec`).** Each FR-037 key, pressed through `nvim_feedkeys` in the buffer kind it applies to, has its effect:
  - `]c`/`[c` move to the next and previous change, in inline and in split mode.
  - `]f`/`[f` open the next and previous file. `]u` opens the next unviewed file.
  - `]t`/`[t` move between threads and drafts. `K` peeks the thread on the line.
  - `gF` opens the working-tree file at the matching line. `t` toggles split.
  - `gx` calls the `vim.ui.open` stand-in with the URL for what is under the cursor: PR, commit, thread or blob line.
  - `g?` opens a help float that lists every active key with its current lhs.
  - `s` opens the submit view. `R` runs one index query and one PR-detail query in the call log, then re-renders the panel.
  - `i` shows the interdiff. `D` on a catch-up moves the last-look point.
  - `=` on a file line expands that file's diff under it in the panel and collapses it again.

  With `keys = { next_hunk = "]h", help = false }`, `]h` moves to the next change, and `g?` and `]c` are not mapped.
- **End to end in a temp repo with the stand-in gh:**
  - `:Review` opens a new tab without changing other tabs or windows.
  - A snapshot review has read-only object buffers. A checked-out review has real, editable files and shows `checked out`.
  - The divergence counts appear, and comments anchor to the pushed head.
  - `t` toggles split mode and keeps the cursor line.
  - `<Space>` marks a file viewed and moves on. Viewed marks reset only for files a push changed.
  - `<CR>`/`<BS>` narrow to a commit and widen back.
  - `gF` opens the working tree at the matching line.
  - The status string reads `#142 · 3/7 · 1 draft`.
  - A missing PR opens no tab and shows one message.
  - `q` and `:Review close` close only the review tab.
  - `:Review worktree` creates a private detached checkout and reopens the review checked out. On failure, the snapshot review stays usable.

### CT-6: Threads and drafts

**Types file:** `lua/lookout/types/comments.lua`
**Acceptance tests:**
- `tests/acceptance/comments_spec.lua` — AS-038, AS-039, AS-040, AS-041, AS-042, AS-043, AS-045, AS-046, FR-050, FR-051, FR-052, FR-053, FR-105
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports, autocmds, keymaps, commands, User events)
- `nvim_cmd` (Neovim Ex-command dispatch: Review, and :w and :q! in the composer)
- `nvim_feedkeys` (Neovim mapping dispatch: c, S, C, K, ]t, [t, CR, C-s, C-r, q)
- `wait` (vim.wait: event loop delivering process exits and vim.schedule resumptions)
**Statement:** The tests open a review through `:Review`, in a temp repository whose stand-in gh serves the threads and answers reply and resolve mutations from `tests/acceptance/support/comments_world.lua` scenarios. They act through keys and observe signs, floats, the thread view, the captured `vim.notify`, the `vim.lsp.buf.hover` stand-in, the review file on disk and the call log.
- **Threads:**
  - Signs tell open, resolved and pending apart, and `]t`/`[t` move between them.
  - `K` peeks the thread on the line, or falls back to LSP hover.
  - The thread view posts a reply at once, and `<C-r>` toggles resolved.
  - A refused reply or resolve shows GitHub's reason once. The reply text is kept and persisted, and the thread shows GitHub's actual resolved state.
- **Drafts:**
  - `c`, `S` and `C` open the composer, titled `path:range (side)` with up to 5 code lines. `S` is prefilled with the selected lines.
  - Save keeps the draft, `:q!` discards it, and commenting on the same range resumes it.
  - On a head change, moved drafts follow their lines with `↷`, and drafts whose lines are gone become outdated with their original code quoted. The head change is pushed to the bare origin and answered by the stand-in gh. It is picked up at both relocation triggers: `R` in an open tab, and `:Review` after a restart.

### CT-7: Submission exactly once

**Types file:** `lua/lookout/types/submit.lua`
**Acceptance tests:**
- `tests/acceptance/submit_spec.lua` — AS-047, AS-048, AS-049, AS-050, AS-051, AS-052, FR-054, FR-055, FR-056, FR-057, FR-102
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports, autocmds, keymaps, commands, User events)
- `nvim_cmd` (Neovim Ex-command dispatch: Review)
- `nvim_feedkeys` (Neovim mapping dispatch: s and the submit view's confirm and event keys)
- `wait` (vim.wait: event loop delivering process exits, vim.schedule resumptions and the submit timeout)
**Statement:** The tests open the review through `:Review` and submit through `s` and the submit view's keys. Drafts are seeded as review state on disk by `tests/acceptance/support/comments_world.lua`. The mutation is built by the real `core/gh_mutation.lua`, sent by the real `shell/gh.lua` over `shell/process.lua`, and answered by the stand-in gh. The stand-in gh's call log counts `addPullRequestReview` calls. Its server state holds the reviews a mutation "reached GitHub" with, so a later `my_reviews` query sees them:
- a timeout is a delay past the configured `submit_ms`, scaled down in the test
- a lost connection is a non-zero exit after the review was recorded
- a restart is the world's `restart()` followed by `setup`

The tests decide:
- **The submit view:**
  - It lists the drafts and offers Comment, Approve and Request changes.
  - On an own, merged or closed PR it offers Comment only, and no submission path can send another event.
  - Before confirmation it shows which drafts cannot go inline. They then appear in the body as `path:line` with quoted code.
- **Outcomes:**
  - A rejection posts nothing, keeps every draft and shows per-thread reasons.
  - A timeout, lost connection or restart leaves a record. The next submit reconciles first and posts zero or one time.
  - Success clears the drafts and the record, and the panel shows 0 pending.
- **Totals.** Across the scenario table of rejected, timed-out, lost, restarted and retried submissions: the stand-in gh's server state holds at most one review per submission, and every draft is either in that review or still on disk. Totals are 0 duplicates and 0 lost drafts. The random-sequence version of this law runs against fake ports in `tests/orchestrator/comments_spec.lua`.
- **Encoding.** The `addPullRequestReview` call carries the body, event, commit and inline threads as GraphQL variables (`-F`/`-f`), never spliced into the query text.

### CT-8: Persistent review state

**Types file:** `lua/lookout/types/store.lua`
**Acceptance tests:**
- `tests/acceptance/store_spec.lua` — AS-044, FR-100, FR-101
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports, autocmds, keymaps, commands, User events)
- `nvim_exec_autocmds` (Neovim autocmd dispatch: FocusGained re-reads every open review's state)
- `nvim_cmd` (Neovim Ex-command dispatch: Review, and :w in the composer)
- `nvim_feedkeys` (Neovim mapping dispatch: c, Space, C-s, R)
- `wait` (vim.wait: event loop delivering process exits, vim.schedule resumptions and the peer's results)
**Statement:** Items are created through the UI (composer keys, `<Space>`, a refused reply), and a restart is the world's `restart()` followed by `setup`. The second session is a real second Neovim process, `nvim --headless -l tests/acceptance/support/peer.lua`, which runs `setup` in the same repository or in a second worktree.
- **Persistence.** Drafts, viewed marks, notes, refused replies, submission records and reviewed heads survive a restart and are visible from a second worktree of the same repository.
- **Interrupted writes.** The peer saves in a loop and is killed with SIGKILL after a seeded random delay, 30 times. After each kill, the review opens with the old or the new document, never a mix, and the next save succeeds. The disk states a crash can leave are also built directly and opened: a stale lock, an orphan `.tmp`, and a lock younger than 10 s.
- **Concurrency.** This session and the peer save different items of one review at once, and both are kept. Neither session waits longer than the lock window.
- **Same draft, later save wins, one message (NFR-023), at each AD-4 trigger.** In every case this session saves draft D, the peer then saves its own edit of D, and the expected result is the same: the peer's text wins, and the captured `vim.notify` holds exactly one lost-edit line naming D. The cases differ only in how this session learns of it:
  - **Load:** the world's `restart()`, then `setup` and `:Review` through `nvim_cmd`.
  - **Save:** this session saves a different draft E through the composer keys, with no focus event. E and the peer's D are both on disk.
  - **Re-read on focus:** this session does nothing, then FocusGained is dispatched through `nvim_exec_autocmds`. The panel and the draft sign show the peer's text.
  - **Re-read on `R`:** `R` is pressed through `nvim_feedkeys`.
  - **Once only:** after any of the cases above, a further FocusGained, `R` and save each add no second line for D.
  - **The other direction:** when this session's save is the later one, this session gets no message, and the peer gets one line through its own FocusGained.
- **Schema.** A newer schema opens read-only, and a save there reports `local_failed`.

### CT-9: Merged code, catch-up, interdiff and branch review

**Types file:** `lua/lookout/types/history.lua`
**Acceptance tests:**
- `tests/acceptance/history_spec.lua` — AS-053, AS-054, AS-055, AS-056, AS-057, AS-058, AS-059, AS-060, AS-061, AS-062, AS-063, AS-064, AS-065, AS-066, AS-067, AS-068, AS-069, FR-058, FR-060, FR-061, FR-062, FR-063, FR-064, FR-104, FR-107
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports, autocmds, keymaps, commands, User events)
- `nvim_exec_autocmds` (Neovim autocmd dispatch: TextChanged and TextChangedI after unsaved edits, BufEnter on the working file)
- `nvim_cmd` (Neovim Ex-command dispatch: Review with since, done, a SHA or a number)
- `nvim_feedkeys` (Neovim mapping dispatch: leader-rb, o, D, i, y, and the review-work keys Space, c, C-s, s)
- `wait` (vim.wait: event loop delivering process exits, vim.schedule resumptions and the debounce timer)
**Statement:** In a temp repo with the stand-in gh, every action goes through `:Review` or a key:
- **Blame to PR:**
  - `<leader>rb` shows the PR that introduced the line, or the commit for a direct push, and `o` opens the matching review.
  - The answer is cached by commit across sessions, with no second GitHub call.
- **Merged and closed PRs, and commits:**
  - Merged and closed PRs open read-only, with the `merged by …` or `closed without merging by …` header and Comment only.
  - A commit review shows its message.
- **Local notes:**
  - On targets without a PR, comments are local notes, persisted by target key.
  - `y` copies them as markdown with `path:line` and quoted code.
- **Catch-up:**
  - It covers last-look..head, grouped by merged PR.
  - First use asks for a start point from recent merges.
  - `:Review done`/`D` moves the ref.
  - `since <rev>` overrides the stored point.
- **Interdiff (AD-20):**
  - It shows `↻ N commits since your last look`.
  - `i` shows only the changes between the last-reviewed head and the current head, limited to the PR's files.
  - A rebase is named in the header.
  - **Opening records nothing.** `:Review 142`, a look around and `q` leave `refs/lookout/reviewed/142` absent. After the author pushes, `:Review 142` shows no `↻` line.
  - **Each kind of review work records the head.** There is one case per trigger: `<Space>` on a file, a draft saved through the composer keys, a reply posted with `<C-s>` in the thread view, and a submission the stand-in gh confirms. After the trigger, `refs/lookout/reviewed/142` is the head of the tab. After 3 more commits are pushed to the bare origin and the stand-in gh answers the new head, the world's `restart()`, `setup` and `:Review 142` show `↻ 3 commits since your last look [i]`, and `i` shows only those 3 commits' changes.
  - **The baseline survives recording.** In a tab opened with a `↻` line, `<Space>` moves the ref to the current head, and the `↻` line and `i` still show the same interdiff until the tab closes.
  - **Once per head.** A second `<Space>` on another file writes no second `update-ref`, as the git shim's log shows.
  - **Only open PRs.** Review work in a merged-PR, closed-PR, commit, branch or catch-up review creates no `refs/lookout/reviewed/` ref.
  - **Rebase.** When the reviewed head is not an ancestor of the new head, the interdiff header names the rebase.
- **Branch review (AS-067, AS-068, AS-069, FR-064), with unsaved edits through the production path.** Every unsaved edit is made the way Neovim delivers one: `nvim_buf_set_lines` on the working file's buffer, then TextChanged (or TextChangedI) dispatched through `nvim_exec_autocmds`, then `vim.wait` past the 150 ms debounce. No testcase calls a review, buffer or Session function directly.
  - **Edits before opening.** With uncommitted changes on disk and unsaved edits in a loaded buffer, `:Review` opens a branch review whose diff for that file equals merge-base..the buffer's current lines, not the file on disk.
  - **Edits while open.** BufEnter is dispatched on the working file, and an edit is made through TextChanged as above. The file's diff in the review updates once after the pause (one `LookoutReviewChanged` with `what = "file"`), with no new git call for other files.
  - **Relocation.** A viewed mark and a local note on lines the edit moves follow their lines (`↷`). A note whose lines the edit rewrites becomes outdated with its original code quoted (FR-053 rules). A file whose content changed since it was marked viewed shows as changed.

### CT-10: Safety, errors and timeouts

**Types file:** `lua/lookout/types/errors.lua`
**Acceptance tests:**
- `tests/acceptance/safety_spec.lua` — FR-070, FR-071, FR-150
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports, autocmds, keymaps, commands, User events)
- `nvim_exec_autocmds` (Neovim autocmd dispatch: FocusGained and BufEnter refreshes)
- `nvim_cmd` (Neovim Ex-command dispatch: Review with every scenario's arguments)
- `nvim_feedkeys` (Neovim mapping dispatch: submit, reply, resolve)
- `wait` (vim.wait: event loop delivering process exits, vim.schedule resumptions and timeouts)
**Statement:** lookout never touches user git state, every failure is one line from the closed set, and no call blocks or hangs. Every scenario runs through `setup`, the dispatchers and real processes.
- **Repository state is untouched.** Comparing branches, tags, the index, the stash and the working tree before and after shows no change across a scenario set covering refresh, review open, worktree, catch-up done, a reviewed-head update and submit. lookout writes only `refs/lookout/*`, its state directory and its private worktrees.
- **Error kinds.** FR-071's 13 kinds each have exactly one human line. Each kind is triggered through production, by the stand-in gh, a temp repository, `PATH` without gh, or a state directory made read-only (`local_failed`), and its line is asserted on the captured `vim.notify`.
- **Non-blocking.** Every dispatch returns before the process it started exits: the stand-in gh and the slow git shim are delayed, and the test asserts the return happened before the delay elapsed.
- **Timeouts.** A fake process that outlives its timeout fails with its kind: gh 30 s, fetch 120 s and git 10 s, all configurable and scaled down in tests. A submission past 60 s becomes `submit_unknown`.
- **Credentials.** No argv, log entry or state file holds a credential, and lookout never prompts for one.

### CT-11: Setup, health and quiet degradation

**Types file:** none
**No types reason:** The slice consumes CT-2's IndexState and CT-10's error set; setup and health share no new ADT.
**Acceptance tests:**
- `tests/acceptance/setup_health_spec.lua` — AS-017, AS-077, AS-078, FR-073, FR-075, FR-106, FR-155
**Entry point:** `lua/lookout/health.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports, autocmds, keymaps, commands, User events)
- `nvim_exec_autocmds` (Neovim autocmd dispatch: BufEnter and FocusGained in a repository without gh or remote)
- `nvim_cmd` (Neovim Ex-command dispatch: checkhealth lookout, Review refresh)
- `nvim_feedkeys` (Neovim mapping dispatch: remapped and disabled keys)
- `wait` (vim.wait: event loop delivering process exits and vim.schedule resumptions)
**Statement:** Missing prerequisites switch the overlay off quietly and the health check explains every gap. The report is read from the buffer `:checkhealth lookout` opens through `nvim_cmd`.
- **Quiet off-switch.** Without `gh`, or without a GitHub remote, the overlay is off for that repository with no notification.
- **The health report names:**
  - the `gh` installation and its auth
  - the repository in use
  - the Neovim and git versions
  - the relay and fugitive state
  - `showing 200 of 340 open PRs` when the limit hides some
  - every private checkout kept because it is dirty
- **Keys.** Every key, overlay and review tab alike, can be remapped or disabled with `false`: a remapped key works through `nvim_feedkeys`, and a disabled one is not mapped.
- **Private checkouts of closed PRs.** A clean one is removed on the next refresh; a dirty one is kept.

### CT-12: relay and fugitive integrations

**Types file:** none
**No types reason:** Items are relay's published relay.Item shape; the review context comes from CT-5's Review and CT-4's ReviewTarget.
**Acceptance tests:**
- `tests/acceptance/integrations_spec.lua` — AS-070, AS-071, AS-072, AS-073, AS-074, AS-075, AS-076, FR-151, FR-152, FR-153, FR-154
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports, autocmds, keymaps, commands, User events)
- `nvim_cmd` (Neovim Ex-command dispatch: Review, Gdiffsplit, GBrowse)
- `nvim_feedkeys` (Neovim mapping dispatch: relay's own keys, leader-rb in fugitiveblame)
- `wait` (vim.wait: event loop delivering process exits and vim.schedule resumptions)
**Statement:** relay is loaded from its pinned checkout in `tests/deps` (`use_deps({ "relay.nvim" })`, AD-21), with its transport replaced by a capturing fake. Reviews open through `:Review`, and relay's keys are pressed through `nvim_feedkeys`.
- **Real files.** relay's own keys in a checked-out review file send a ref plus a context line: PR number, title, author, base, head, and the `git diff` command.
- **Object buffers.** They send a text item with origin `#<n>:<path>:<range> (head <sha>)` and a fenced diff hunk.
- **Threads.** A thread arrives with every comment introduced by `Written by @<author> on GitHub, not by me:`.
- **No new keys, no agent-written comments.** lookout adds no key of its own and never drafts or posts agent text.
- **Without relay,** everything else works with no relay error.
- **With fugitive loaded** (`use_deps({ "vim-fugitive" })` before `setup`, AD-21):
  - Object buffers work with `:Gdiffsplit` and `:GBrowse` (their names resolve through fugitive). When the PR head is missing locally, opening the file refetches it once through Review's read before the `fugitive://` buffer loads, and the buffer shows the head's content.
  - `<leader>rb` in a `fugitiveblame` buffer answers as in CT-9.
- **Without fugitive,** every feature works.

### CT-13: Overlay and refresh latency budgets

**Types file:** none
**No types reason:** The slice consumes CT-2's Overlay and IndexState types; the budgets add no shared ADT.
**Acceptance tests:**
- `tests/acceptance/overlay_latency_spec.lua` — FR-001, FR-008, FR-009
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports, autocmds, keymaps, commands, User events)
- `nvim_exec_autocmds` (Neovim autocmd dispatch: BufEnter and TextChanged start each timed sample)
- `nvim_cmd` (Neovim Ex-command dispatch: Review refresh starts each timed refresh)
- `wait` (vim.wait: event loop delivering process exits, vim.schedule resumptions and the debounce timer)
**Statement:** In the benchmark world of `tests/support/bench.lua` (AD-16: a 2,000-line file, 5 touching PRs, 200 open PRs, the stand-in gh answering with no delay), each budget is the p95 of 20 timed samples after 3 warm-ups. A sample runs from just before the dispatch to the User event lookout fires after drawing:
- `FR-001: NFR-002 marks within 50 ms of BufEnter, PR data and hunks cached`
- `FR-001: NFR-002 marks within 300 ms of BufEnter on a hunk-cache miss`
- `FR-009: NFR-002 marks within 30 ms after the 150 ms edit pause ends`, measured as the time from the dispatched TextChanged to `LookoutOverlayChanged`, minus the configured 150 ms pause
- `FR-008: NFR-005 a refresh of the index for 200 open PRs finishes within 2 s`, measured from `:Review refresh` to `LookoutRefreshed`

A breach fails the testcase with the measured p95 and every sample in its message.

### CT-14: Review tab latency budgets

**Types file:** none
**No types reason:** The slice consumes CT-5's Review and PanelModel types; the budgets add no shared ADT.
**Acceptance tests:**
- `tests/acceptance/review_latency_spec.lua` — FR-030, FR-033
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports, autocmds, keymaps, commands, User events)
- `nvim_cmd` (Neovim Ex-command dispatch: Review starts each timed sample)
- `wait` (vim.wait: event loop delivering process exits and vim.schedule resumptions)
**Statement:** The tests run in the benchmark world of `tests/support/bench.lua`, on its benchmark PR, which touches 25 files including the 2,000-line file, with the stand-in gh answering with no delay. Each sample opens the review with `:Review <n>`, is timed to the `LookoutReviewChanged` events, and closes the tab before the next. The p95 of 20 samples after 3 warm-ups:
- `FR-030: NFR-005 the panel is visible within 500 ms of :Review`, to the event with `what = "panel"`
- `FR-033: NFR-005 the first file diff is shown within 1 s of :Review`, to the event with `what = "file"` for the first file

A breach fails the testcase with the measured p95 and every sample in its message.

### CT-15: Session refresh, object fetching and its budget share

**Types file:** none
**No types reason:** The slice consumes CT-2's PrIndex, IndexState and SessionPorts types and CT-10's error set; the Session adds no shared ADT.
**Acceptance tests:**
- `tests/acceptance/session_spec.lua` — FR-074, FR-103
**Entry point:** `lua/lookout/orchestrator/session.lua`
**Runtime seams:**
- `session_ports` (lua/lookout/shell/ports.lua: the real GitPort and GhPort over shell/process.lua; the constructor setup uses)
- `for_dir` (lua/lookout/orchestrator/session.lua: Session.for_dir, the Session's production constructor)
- `wait` (vim.wait: event loop delivering process exits and vim.schedule resumptions)
**Statement:** Phase 3 has built the Session and every adapter beneath it, and has not built `init.lua`. So each testcase builds the Session the way `setup` will: `Session.for_dir(root, ports.session_ports(config), cb)`. It then calls the Session's own methods and runs the loop with `vim.wait`. git is real, behind the git shim whose call log records every fetch. GitHub is the stand-in gh on `PATH`. `vim.notify` and `os.time` are the world's stand-ins, which `session_ports` binds late. There are no fake ports. The behavior cases run in a temp repository with a bare origin; the budget cases run in the benchmark world of `tests/support/bench.lua`.
- **Changed heads only (FR-103).** A second refresh after one PR's head moved fetches exactly that PR's new OID, to `refs/lookout/pr/<n>`, and no other. A refresh with no moved head fetches nothing.
- **Pruning (FR-103).** After a PR closes, the next refresh deletes its `refs/lookout/pr/<n>` and `refs/lookout/base/<n>`, each with a compare-and-swap delete. A PR pinned by `session:pin` keeps its refs until `unpin` and the next refresh.
- **One refetch (FR-074).** A read through `session:objects({ pr = n })`, or a `session:hunks` call, whose commit is missing triggers exactly one `git fetch` (in the git shim's log) of that PR's recorded head and base, and one retry, which then answers. A read through `session:objects({ oids = { sha } })` whose commit is missing fetches `<sha>:refs/lookout/commit/<sha>` once and answers.
- **Still missing (FR-074).** If the commit is still missing after the refetch, or the refetch itself fails, the call answers `object_missing{sha, pr}`. `vim.notify` gets one line the first time, and none for a second missing PR in the same session (one notice per kind). `session:hunks` for the other PRs answers normally.
- **Commit refs are pruned.** A `refs/lookout/commit/<sha>` that no `session:pin` holds is deleted by the next refresh, with a compare-and-swap delete.
- **Budget shares (AD-16).** Each is the p95 of 20 timed samples after 3 warm-ups. A sample runs from just before the Session call to its callback:
  - `FR-103: NFR-005 the Session's refresh of 200 open PRs (two index pages, parse, changed-head fetch) answers within 1.8 s`
  - `FR-074: NFR-002 session:hunks for the 5 touching PRs of the 2,000-line file, on a cache miss, answers within 250 ms`
  - `FR-074: NFR-002 the same calls on a cache hit answer within 5 ms`

The budget testcases carry the FR-074 and FR-103 anchors because those are the Requirements Phase 3 completes. The anchor makes them due in the Phase that builds the measured code. CT-13 judges the end-to-end figures through `setup` in Phase 4. A breach fails the testcase with the measured p95 and every sample in its message.

---

## Implementation Phases

Contract Tasks (CT-1 to CT-15) and the LC-1 and LC-2 machine Tasks go in the earliest Wave, as decompose schedules them. Every Task completing a covered Requirement depends on its contract Task.

Each phase ends with a **Completes** line: the FR and AS ids whose last piece that phase builds, so its Tasks claim them (`spec_anchors`). Earlier phases that build parts of them contribute (`spec_contributions`). Every FR and AS of the spec appears in exactly one Completes line. Phases 1 and 2 complete nothing; they contribute to the ids their modules serve. Phase 3 completes FR-074 and FR-103, the two Requirements the Session decides alone, so CT-15 (with the Session's budget shares) is due when Phase 3 ends.

### Phase 1: Foundation (no dependencies)

- Build `core/result.lua` against the CT-10 error set, with `describe` and `is_quiet`.
- Build `async.lua`: run, await (exactly-once guard), all, Generations.
- Build the parsers in `core/path.lua` (`RepoPath`, `Sha`, `RefName`, `PrNumber`) and `core/text.lua`.
- Build `core/config.lua`: defaults, parsing, every key remappable or `false`, timeouts, the repos override.
- Build `core/repo.lua`: remote parsing, repository choice, repo and target keys.
- Build `core/gitcmd.lua`: the closed op set and the write-confinement constructor invariant, including fetch refspecs into `refs/lookout/commit/<oid>` (AD-14). Start `tests/matrix/git_write_confinement_spec.lua` with the owner row.
- Build `core/gh_query.lua`: read queries and argv, with variables only. The PR-detail query asks for every `PrDetail` field, including the head commit's `statusCheckRollup { state }` with its `oid`, `mergedBy`/`mergedAt`, and the last `ClosedEvent`'s actor and time (AD-19).
- Build `core/log.lua`, `core/notice.lua` and `tests/core/purity_spec.lua`.
- Build `shell/process.lua`: absolute executables, env hardening, timeout, output cap, exactly-once answer, `vim.schedule` resumption, log append.
- Build the LC-1 machine in `core/submit_machine.lua`, with property tests proving that no undeclared transition is accepted.
- Build the LC-2 machine in `core/index_machine.lua` (`transition`, `may_refresh`, `age_minutes`), with property tests proving that no undeclared transition is accepted and that `may_refresh` keeps its laws: off refreshes only on manual, the rate gate holds until `reset_at`, `enter` respects the TTL since the last attempt.
- Build `core/urls.lua`: PR, commit, blob-at-line, compare and thread URLs from parsed parts, with GHE hosts. A thread URL on a foreign host is refused.
- Build `shell/safe_buf.lua` (create, load_named, set_lines, chunks, virt_lines) on `core/text.lua`. Create `tests/matrix/safe_display_spec.lua` with the owner row and both catch-all checks; the sibling rows arrive with their siblings.
- Config (`core/config.lua`) carries every key of the overlay and the review tab (the `ReviewActionId`s of AD-17), each remappable or `false`.
- Add `.github/workflows/test.yml`, mirroring relay's matrix with two seeds. It runs `scripts/fetch-test-deps.sh` (AD-21), then the whole suite, latency contracts included.
- **Files:** `lua/lookout/core/result.lua`, `lua/lookout/async.lua`, `lua/lookout/core/path.lua`, `lua/lookout/core/text.lua`, `lua/lookout/core/config.lua`, `lua/lookout/core/repo.lua`, `lua/lookout/core/gitcmd.lua`, `lua/lookout/core/gh_query.lua`, `lua/lookout/core/log.lua`, `lua/lookout/core/notice.lua`, `lua/lookout/core/submit_machine.lua`, `lua/lookout/core/index_machine.lua`, `lua/lookout/core/urls.lua`, `lua/lookout/shell/process.lua`, `lua/lookout/shell/safe_buf.lua`, `.github/workflows/test.yml`, `tests/core/result_spec.lua`, `tests/async_spec.lua`, `tests/core/path_spec.lua`, `tests/core/text_spec.lua`, `tests/core/config_spec.lua`, `tests/core/repo_spec.lua`, `tests/core/gitcmd_spec.lua`, `tests/core/gh_query_spec.lua`, `tests/core/log_spec.lua`, `tests/core/notice_spec.lua`, `tests/core/submit_machine_spec.lua`, `tests/core/index_machine_spec.lua`, `tests/core/urls_spec.lua`, `tests/core/purity_spec.lua`, `tests/shell/process_spec.lua`, `tests/shell/safe_buf_spec.lua`, `tests/matrix/git_write_confinement_spec.lua`, `tests/matrix/safe_display_spec.lua`
- **Completes:** none.

### Phase 2: Pure domain core (depends on Phase 1)

- Build `core/hunks.lua`, with goldens for renames, binary files, no newline at EOF and CRLF.
- Build `core/drift.lua`: compute, translate, compose, identity, word spans, and the 0.10 fallback. It is the only caller of `vim.text.diff`/`vim.diff`.
- Build `core/mapping.lua` and `core/anchor.lua` on drift. Create `tests/matrix/drift_translation_spec.lua` with the owner, mapping and anchor rows.
- Build `core/overlay.lua`: marks, one label per region, `+N`, status.
- Build `core/gh_parse.lua`: index (cap plus most recent, every `PrSummary` field), PR detail (every `PrDetail` field, with `ChecksState` mapped from the rollup per AD-19, one fixture per rollup state), threads, reviews, commit→pulls, rate limit and auth errors, from recorded fixtures.
- Build `core/target.lua`: parse, choose_default, classify, `pick_list` (order plus the `showing N of M open PRs` header) and `hidden_line`.
- Build `core/generated.lua`.
- Build `core/store_merge.lua`: merge, lost, tombstone GC, with properties.
- **Files:** `lua/lookout/core/hunks.lua`, `lua/lookout/core/drift.lua`, `lua/lookout/core/mapping.lua`, `lua/lookout/core/anchor.lua`, `lua/lookout/core/overlay.lua`, `lua/lookout/core/gh_parse.lua`, `lua/lookout/core/target.lua`, `lua/lookout/core/generated.lua`, `lua/lookout/core/store_merge.lua`, `tests/core/hunks_spec.lua`, `tests/core/drift_spec.lua`, `tests/core/mapping_spec.lua`, `tests/core/anchor_spec.lua`, `tests/core/overlay_spec.lua`, `tests/core/gh_parse_spec.lua`, `tests/core/target_spec.lua`, `tests/core/generated_spec.lua`, `tests/core/store_merge_spec.lua`, `tests/fixtures/gh/`, `tests/matrix/drift_translation_spec.lua`
- **Completes:** none.

### Phase 3: Adapters and Session (depends on Phases 1 and 2)

- Build `shell/git.lua`, which implements GitPort over gitcmd and process, with `object_missing` classification. Test it in temp repos with a bare origin carrying `refs/pull/N/head`.
- Build `shell/gh.lua`, which implements GhPort over gh_query and gh_parse, classifying `gh_missing`, `gh_unauthenticated`, `rate_limited` and `fetch_failed`. Test it against the fake gh.
- Build `shell/store.lua`: lock, read, merge, tmp+fsync+rename, `claim_submission`, the commit-prs cache, schema handling. Create `tests/matrix/store_writes_spec.lua` with the owner row.
  - It keeps `my_saved_revs` and the reported set per key. It runs `store_merge.lost` on every `load` and on every `save`'s re-read under the lock, and passes new replacements once to `on_lost` (AD-4 triggers 1 and 2).
- Build `shell/buffers.lua`: snapshot and debounce.
- Build `shell/ports.lua`: `session_ports(config)` builds the real GitPort and GhPort over `shell/process.lua`, a late-bound `notify` and `now`, and the log. `local_git(git)` builds the `LocalGitPort` view without object reads (AD-22). `init.lua` uses both in Phase 4, and CT-15 uses `session_ports` now.
- Build `orchestrator/session.lua`, the per-repo Session:
  - repository facts and choice
  - single-flight refresh, with LC-2 deciding freshness, the TTL and the rate gate (the Session imports `core/index_machine.lua` and branches only on the state it returns)
  - `fetch_pr`, the one fetch path; changed-head fetch and pruning of unpinned refs (FR-103)
  - `read_objects(need, read, cb)`: on `object_missing`, one `git fetch` of the PR's recorded head and base and of `need.oids` into `refs/lookout/commit/<oid>`, then one retry; a second miss or a failed refetch answers `object_missing` (FR-074, AD-22)
  - `objects(need)`: the `ObjectReads` table, each method through `read_objects`. `hunks` reads through it, and from Phase 5 so does every object read of Review, Comments and History.
  - `pin(need)`/`unpin(need)`, and pruning of unpinned pr, base and commit refs on refresh
  - the hunk cache and the `refreshed` event
  - one notice per kind
  - Add the `shell/git.lua` and Session rows to `tests/matrix/git_write_confinement_spec.lua`.
  - Create `tests/matrix/object_refetch_spec.lua` with the owner row (`read_objects` for a `pr` need and an `oids` need), the `hunks` row and the three static catch-all checks. Check (2) reads the port classes that exist; later phases add theirs.
- Performance work answers CT-15 here: at most two index pages of 100, `gh_parse` in a single pass, changed-head fetches batched into one `git fetch`, and hunk loads for a buffer's PRs through `async.all`. Phase 3 turns CT-15 green, the Session's share of NFR-002 and NFR-005 included (AD-16).
- **Files:** `lua/lookout/shell/git.lua`, `lua/lookout/shell/gh.lua`, `lua/lookout/shell/store.lua`, `lua/lookout/shell/buffers.lua`, `lua/lookout/shell/ports.lua`, `lua/lookout/orchestrator/session.lua`, `tests/shell/git_spec.lua`, `tests/shell/gh_spec.lua`, `tests/shell/store_spec.lua`, `tests/shell/buffers_spec.lua`, `tests/shell/ports_spec.lua`, `tests/orchestrator/session_spec.lua`, `tests/matrix/store_writes_spec.lua`, `tests/matrix/git_write_confinement_spec.lua`, `tests/matrix/object_refetch_spec.lua`
- **Completes:** FR-074, FR-103.

### Phase 4: Overlay end to end (P1) (depends on Phase 3)

- Build `orchestrator/overlay.lua`:
  - buffer enter, change and leave, with Generations per bufnr
  - excluding the current branch's PR
  - draft filtering
  - renamed paths
  - peek and picker models: `touching(bufnr)` returns `PickerEntry`s with their preview lines computed from the hunks already mapped (AD-11)
  - status
  - Create `tests/matrix/stale_work_spec.lua` with the owner and overlay rows and both catch-alls. Catch-all (2) checks each named exemption that exists, which is `session.lua` from here on.
- Build `shell/overlay_view.lua` (signs, virt text through `safe_buf.chunks`, `]p`/`[p`, toggle) and `shell/peek.lua` (float through `safe_buf`, keys, `y` through `core/urls.lua`).
- Build `shell/picker.lua` and `shell/picker_telescope.lua` per AD-11: telescope detected at each pick, previews from the entries' precomputed lines through `safe_buf`, the header as `prompt_title` (else `lookout`) or as `vim.ui.select`'s `prompt`, and choosing an entry opening the peek float on both backends. Entries are single-lined and sanitized. `tests/shell/picker_spec.lua` runs both backends, telescope through `use_deps` (AD-21). CT-3's telescope and native cases decide them through `setup`.
- Build `shell/log_view.lua` through `safe_buf`.
- Add the overlay_view, peek, picker, picker_telescope and log_view rows to `tests/matrix/safe_display_spec.lua`.
- Build `health.lua` with the P1 checks: gh and auth, the repository in use, Neovim and git versions, relay and fugitive detected or not, the hidden PR count through `target.hidden_line`, and the last failure of each kind.
- Build `init.lua`:
  - `setup` with the real ports (the Session's through `ports.session_ports`) and no overrides, and the Session registry by common dir
  - autocmds (FocusGained, BufEnter, TextChanged/TextChangedI debounced, BufLeave)
  - overlay keymaps
  - `:Review refresh`, `:Lookout log`
  - `overlay_status`
  - the `LookoutRefreshed` and `LookoutOverlayChanged` User events
  - late-bound `vim.notify`, `vim.ui.*` and `os.time` (AD-15)
- Performance work answers CT-13 here, within what CT-15 left of each budget (AD-16): the base-line cache, drift-only remap on edit, and drawing only changed extmarks. Phase 4 turns CT-13 green, plus the CT-1, CT-2, CT-3 and CT-11 testcases whose ids complete here.
- **Files:** `lua/lookout/orchestrator/overlay.lua`, `lua/lookout/shell/overlay_view.lua`, `lua/lookout/shell/peek.lua`, `lua/lookout/shell/picker.lua`, `lua/lookout/shell/picker_telescope.lua`, `lua/lookout/shell/log_view.lua`, `lua/lookout/health.lua`, `lua/lookout/init.lua`, `tests/orchestrator/overlay_spec.lua`, `tests/shell/overlay_view_spec.lua`, `tests/shell/peek_spec.lua`, `tests/shell/picker_spec.lua`, `tests/health_spec.lua`, `tests/init_spec.lua`, `tests/matrix/stale_work_spec.lua`, `tests/matrix/safe_display_spec.lua`
- **Completes:** FR-001, FR-002, FR-003, FR-004, FR-005, FR-006, FR-007, FR-008, FR-009, FR-011, FR-012, FR-072, FR-073, AS-001, AS-002, AS-003, AS-004, AS-005, AS-006, AS-007, AS-008, AS-009, AS-010, AS-011, AS-012, AS-014, AS-015, AS-016, AS-017, AS-018, AS-019, AS-020, AS-077, AS-078.

### Phase 5: Review tab, read-only (P1) (depends on Phase 4)

- Build `core/inline.lua` (with hunk starts, line pairing and word spans through drift), `core/review.lua` (adjacent file, expanded files, `header` → `PanelHeader`) and `core/panel.lua` (the header lines with check status, checkout state and merged or closed bylines per AD-19; expanded diffs with `hunk` actions), with goldens for every `ChecksState`.
- Build `core/review_keys.lua`, the full AD-17 action table with every FR-037 key, and `shell/review_keys.lua` (binding on every tab buffer, handler registry, dispatch) and `shell/help_view.lua` (`g?` through `safe_buf`).
- Build `orchestrator/review.lua`:
  - `:Review` dispatch: default, number, `#n`, URL, sha, pick, close
  - `:Review pick` through `target.pick_list`, with the hidden-count header as the picker prompt (FR-010)
  - target resolution, with base and head fetched through `session:fetch_pr` and pinned
  - files with generated flags
  - viewed state by blob
  - the reviewed head per AD-20, open PRs only. Read the baseline from `refs/lookout/reviewed/<n>` at open and at every reload that loads a new head. `Review:note_review_work(tab)` does the compare-and-swap `update-ref`, once per head per tab, and `ReviewHandle.note_review_work()` exposes it. The `<Space>` (mark viewed) trigger is wired here. The draft-save, reply-post and submission-posted triggers are wired in Phase 6 by Comments, through the handle.
  - narrow and widen
  - layout toggle, `=` expanded diffs, `]c`/`[c`, `]f`/`[f`, `]u`, `gx` through `core/urls.lua`, `R` refresh
  - `gF` through drift
  - checked out vs snapshot, divergence counts
  - every object read through `session:objects({ pr = n })` (FR-074, AD-22): the file list, `check_attr`, per-file base and head content, the commit list, narrow-to-commit, divergence counts, `gF`'s head lines, and the lines it hands to `shell/object_buf.lua`; `Checkouts:create` runs inside `read_objects`
  - PR detail (with check status) queried at open and on `R`; pin on open, unpin on close
  - `reload_state(tab)`: re-reads the review file through `store.load`, which runs the lost-edit check (AD-4 trigger 3), and replaces the in-memory state. `R` calls it, and `init.lua`'s FocusGained callback calls it for every open review tab.
  - `:Review worktree` checks the tab's Generations token after awaiting `Checkouts:create`, before reopening
  - status, and the `LookoutReviewChanged` User event
  - Register its key handlers with `shell/review_keys.lua`.
  - Add the review rows to the git-write-confinement, drift, store-writes, stale-work and object-refetch matrix specs. The object-refetch rows cover each read listed above for open, merged and closed PRs, and `:Review worktree`.
- Build `orchestrator/checkouts.lua` over `CheckoutsPorts` (git, notify, config; no view port):
  - `create` for `:Review worktree` (Review reopens as checked out; a failure leaves the snapshot usable)
  - removing clean checkouts of closed PRs on refresh, keeping dirty ones
  - Add its row to the git-write-confinement matrix spec. From here, the stale-work matrix spec's catch-all (2) also covers `checkouts.lua`: no view port, nothing drawn.
- Build `shell/tab.lua` (panel buffer through `safe_buf`), `shell/file_pane.lua` (inline extmarks, and virt_lines through `safe_buf.virt_lines`; split with cursor and fold carry) and `shell/object_buf.lua` (`lookout://` names through `safe_buf`, filled with the lines Review read; it runs no git). Add the tab, file_pane, object_buf and help_view rows to the safe-display matrix spec, and the object_buf row to the object-refetch matrix spec.
- Wire `:Review`, the review keys and the FocusGained call to `Review:reload_state` in `init.lua`. Add the kept dirty checkouts to `health.lua`.
- Performance work answers CT-14 here: the panel renders before any file diff is computed, and the first file's base and head load in parallel. Phase 5 turns CT-14 green, plus the CT-2, CT-3, CT-4, CT-5 and CT-11 testcases whose ids complete here.
- **Files:** `lua/lookout/core/inline.lua`, `lua/lookout/core/review.lua`, `lua/lookout/core/panel.lua`, `lua/lookout/core/review_keys.lua`, `lua/lookout/orchestrator/review.lua`, `lua/lookout/orchestrator/checkouts.lua`, `lua/lookout/shell/tab.lua`, `lua/lookout/shell/file_pane.lua`, `lua/lookout/shell/object_buf.lua`, `lua/lookout/shell/review_keys.lua`, `lua/lookout/shell/help_view.lua`, `lua/lookout/init.lua`, `lua/lookout/health.lua`, `tests/core/inline_spec.lua`, `tests/core/review_spec.lua`, `tests/core/panel_spec.lua`, `tests/core/review_keys_spec.lua`, `tests/orchestrator/review_spec.lua`, `tests/orchestrator/checkouts_spec.lua`, `tests/shell/tab_spec.lua`, `tests/shell/file_pane_spec.lua`, `tests/shell/object_buf_spec.lua`, `tests/shell/review_keys_spec.lua`, `tests/shell/help_view_spec.lua`, `tests/matrix/drift_translation_spec.lua`, `tests/matrix/store_writes_spec.lua`, `tests/matrix/stale_work_spec.lua`, `tests/matrix/git_write_confinement_spec.lua`, `tests/matrix/safe_display_spec.lua`, `tests/matrix/object_refetch_spec.lua`
- **Completes:** FR-010, FR-024, FR-030, FR-032, FR-033, FR-034, FR-035, FR-036, FR-040, FR-076, FR-106, FR-155, AS-013, AS-021, AS-022, AS-023, AS-025, AS-026, AS-027, AS-028, AS-029, AS-030, AS-032, AS-033, AS-034, AS-036, AS-037.

### Phase 6: GitHub threads, drafts and submission (P2) (depends on Phase 5)

- Build `core/drafts.lua` (with its row in the drift matrix spec), `core/threads.lua` and `core/gh_mutation.lua`. The mutation builder refuses an event outside the plan's `allowed` list; add its row to the submit-events matrix spec once `core/submit.lua` exists.
- Build `core/submit.lua`:
  - `allowed_events`
  - placeable lines from `-U3` hunks
  - the plan, with body-bound drafts quoted
  - fingerprint, match, decide
  - Create `tests/matrix/submit_events_spec.lua` with the owner row.
- Build `orchestrator/comments.lua`:
  - composer flow and drafts with anchors
  - relocation whenever the tab loads a head that differs from a draft's anchor commit: at open and on `R`. The old file at the anchor's commit is read through `session:objects({ pr = n, oids = { anchor.commit } })`.
  - threads: read, reply, resolve, refused replies persisted and ended per AD-4 (a retry posts, or `:q!` in the reply area)
  - submit through LC-1 with `claim_submission` and reconciliation; the `-U3` placeable-line diff is read through `session:objects({ pr = n })`
  - local notes
  - new GitHub comments anchored to the PR's pushed head on a diverged checkout (FR-039)
  - Call `ReviewHandle.note_review_work()` after a draft save, a posted thread reply, and a submission that reaches LC-1 `posted` (AD-20's remaining triggers).
  - Register the `]t` `[t` `K` `s` `c` `S` `C` handlers with `shell/review_keys.lua`.
  - Add its rows to the submit-events, store-writes, stale-work and object-refetch matrix specs (relocation read, placeable-line diff).
- Build `shell/thread_view.lua` (`K` with LSP-hover fallback), `shell/composer.lua` and `shell/submit_view.lua` (its row in the submit-events matrix spec), all through `safe_buf`. Add their rows to the safe-display matrix spec, and the notification row (hostile `reply_refused` and `submit_rejected` reasons).
- Extend `core/panel.lua` (Threads, Pending and Outdated sections, `↷`) and `shell/file_pane.lua` (signs, `]t`/`[t` targets).
- Wire the comments orchestrator in `init.lua`.
- **Files:** `lua/lookout/core/drafts.lua`, `lua/lookout/core/threads.lua`, `lua/lookout/core/submit.lua`, `lua/lookout/core/gh_mutation.lua`, `lua/lookout/orchestrator/comments.lua`, `lua/lookout/shell/thread_view.lua`, `lua/lookout/shell/composer.lua`, `lua/lookout/shell/submit_view.lua`, `lua/lookout/core/panel.lua`, `lua/lookout/shell/file_pane.lua`, `lua/lookout/init.lua`, `tests/core/drafts_spec.lua`, `tests/core/threads_spec.lua`, `tests/core/submit_spec.lua`, `tests/core/gh_mutation_spec.lua`, `tests/orchestrator/comments_spec.lua`, `tests/shell/thread_view_spec.lua`, `tests/shell/composer_spec.lua`, `tests/shell/submit_view_spec.lua`, `tests/matrix/submit_events_spec.lua`, `tests/matrix/drift_translation_spec.lua`, `tests/matrix/store_writes_spec.lua`, `tests/matrix/stale_work_spec.lua`, `tests/matrix/safe_display_spec.lua`, `tests/matrix/object_refetch_spec.lua`
- **Completes:** FR-031, FR-038, FR-039, FR-050, FR-051, FR-052, FR-053, FR-054, FR-056, FR-057, FR-101, FR-102, FR-105, AS-024, AS-031, AS-035, AS-038, AS-039, AS-040, AS-041, AS-042, AS-043, AS-044, AS-045, AS-046, AS-047, AS-049, AS-050, AS-051, AS-052.

### Phase 7: Merged code and history (P2) (depends on Phase 6)

- Build `core/history.lua` and `core/notes.lua`.
- Build `orchestrator/history.lua`:
  - blame→PR, cached forever; blame reads through `session:objects({ oids = { HEAD } })`
  - `catch_up` (published to Review, AD-1): the last-look ref or a first-use pick of recent merges, then the range log through `session:objects({ oids = { from } })`, grouped by merged PR
  - `done` with a compare-and-swap `update-ref` of the last-look ref
  - Register the `D` handler with `shell/review_keys.lua`.
  - Add its rows to the git-write-confinement, store-writes (commit-prs cache), stale-work and object-refetch (blame, catch-up log) matrix specs.
- Extend `orchestrator/review.lua` with the MergedPR, ClosedPR, Commit, SinceLastLook and Branch targets:
  - Commit reads its commit and parent through `session:objects({ oids = { sha } })`. SinceLastLook is resolved through `history.catch_up`.
  - Branch covers the working state, unsaved buffers included, with viewed and note relocation on edits. Its merge-base reads go through `session:objects({ oids = { merge_base } })`. Edits arrive only through `Review:buf_changed(bufnr)`. The debounced TextChanged/TextChangedI callback in `init.lua` calls it after `Overlay:buf_changed`, and it checks the tab's Generations token after each await. Add its row to the stale-work matrix spec.
  - Add the interdiff view (AD-20): `i` shows `diff(baseline.reviewed, head)` limited to the PR's files, read through `session:objects({ pr = n, oids = { baseline.reviewed } })`, with the rebase check `is_ancestor(baseline.reviewed, head)` through `core/history.rebased`. Add the `↻ N commits since your last look [i]` line and notes keyed by target. Register the `i` handler.
  - Add the object-refetch rows for the commit, branch and interdiff reads, and the interdiff row to the stale-work matrix spec.
- Extend `orchestrator/comments.lua` with `copy_notes(tab)` through `core/notes.lua`, and register the `y` handler. This completes FR-037's key set.
- Extend `core/panel.lua` (merged and closed headers, commit header, catch-up sections, rebased header) and `shell/peek.lua` (the blame answer).
- Wire `:Review since/done` and `<leader>rb` in `init.lua`, the `D`, `i` and `y` handlers, and the debounced buffer-change call to `Review:buf_changed`.
- **Files:** `lua/lookout/core/history.lua`, `lua/lookout/core/notes.lua`, `lua/lookout/orchestrator/history.lua`, `lua/lookout/orchestrator/review.lua`, `lua/lookout/orchestrator/comments.lua`, `lua/lookout/core/panel.lua`, `lua/lookout/shell/peek.lua`, `lua/lookout/init.lua`, `tests/core/history_spec.lua`, `tests/core/notes_spec.lua`, `tests/orchestrator/history_spec.lua`, `tests/orchestrator/review_spec.lua`, `tests/orchestrator/comments_spec.lua`, `tests/core/panel_spec.lua`, `tests/matrix/git_write_confinement_spec.lua`, `tests/matrix/store_writes_spec.lua`, `tests/matrix/stale_work_spec.lua`, `tests/matrix/object_refetch_spec.lua`
- **Completes:** FR-020, FR-021, FR-022, FR-023, FR-037, FR-055, FR-058, FR-060, FR-061, FR-062, FR-063, FR-064, FR-070, FR-071, FR-075, FR-100, FR-104, FR-107, FR-150, AS-048, AS-053, AS-054, AS-055, AS-056, AS-057, AS-058, AS-059, AS-060, AS-061, AS-062, AS-063, AS-064, AS-065, AS-066, AS-067, AS-068, AS-069.

### Phase 8: Integrations, documentation and CI (P3) (depends on Phase 7)

- Build `core/relay_item.lua`: ref plus context, object text with the fenced diff, attributed thread quotes.
- Build `shell/relay.lua`: buffer-local shadows of relay's own keys, per AD-10.
- Build `shell/fugitive.lua`: object-buffer names loaded through `safe_buf.load_named` only after Review's read of the blob through `session:objects` answered (AD-11, AD-22), and the `fugitiveblame` `<leader>rb` hook. The safe-display matrix spec's object_buf row gains a fugitive-loaded case, and the object-refetch matrix spec gains the fugitive row.
- Add integration details to `health.lua` and integration wiring to `init.lua`.
- Write `README.md` and `doc/lookout.txt`, including the AD-10 limits, every key with its config name, and the statusline and tabline snippets driven by the User events.
- **Files:** `lua/lookout/core/relay_item.lua`, `lua/lookout/shell/relay.lua`, `lua/lookout/shell/fugitive.lua`, `lua/lookout/health.lua`, `lua/lookout/init.lua`, `README.md`, `doc/lookout.txt`, `tests/core/relay_item_spec.lua`, `tests/shell/relay_spec.lua`, `tests/shell/fugitive_spec.lua`, `tests/matrix/safe_display_spec.lua`, `tests/matrix/object_refetch_spec.lua`
- **Completes:** FR-151, FR-152, FR-153, FR-154, AS-070, AS-071, AS-072, AS-073, AS-074, AS-075, AS-076.

---

## Testing Strategy

Policy for every component:
- **Regression:** the whole suite (`nvim -l tests/run.lua`) stays green. The engine runs it through the bootstrap runner.
- **New tests:** red-then-green through the affected runner, except documentation-only files (`README.md`, `doc/lookout.txt`).
- **Properties:** seeded through `LOOKOUT_SEED`. CI runs a second seed.

| Component | Unit Tests | Integration Tests | Property Tests |
|-----------|-----------|-------------------|----------------|
| Result, config, text, path, repo | describe per kind; config parse/defaults/`false` keys; control-char stripping, fence length; parsers reject `..`, leading `-`, NUL, non-hex; remote parsing, fork choice, keys | — | `fence_for` is longer than every backtick run; path parse is idempotent |
| async | await order, exactly-once guard, `all` ordering, Generations | — | — |
| LC-2 index machine, urls | `may_refresh` cases; `age_minutes`; URL goldens per kind, GHE host, foreign thread host refused | — | no undeclared transition accepted; `may_refresh` laws over random states and clocks |
| safe_buf | options set on create and on `load_named`; sanitizing of lines and chunks | fugitive-named buffer with a modeline loads without applying it | `sanitize` output never holds a control character other than `\t`; idempotent |
| gitcmd, gh_query, gh_mutation | argv goldens per op; `--` placement; refusal outside refs/lookout and worktrees | — | no generated argv element from parsed input starts with `-` |
| process | — | fake executables: timeout per kind, output cap, env set, absolute path, single answer, non-blocking | — |
| hunks, drift, mapping, anchor | goldens (renames, binary, no-EOL, CRLF); clamp cases | — | SC-001 laws: identity → exact, bounds and order, untouched → exact, composition of relocation |
| overlay core, notice, log | label per region, `+N`, styles, status strings, staleness minutes; once per kind; ring eviction | — | marks never outside the buffer; one label per PR region |
| gh_parse, target, generated | recorded fixtures: index pages, cap, PR states, threads, reviews, rate limit, auth errors; every `:Review` form and `invalid`; default target; pick order; lockfile defaults | — | parse never throws on fuzzed JSON shapes |
| store_merge, store | merge cases; lost detection; `describe_lost` lines; tombstone GC | temp dirs: concurrent sessions (two coroutines plus a second Neovim process), kill between steps, newer schema read-only, lock staleness; a replaced item reported once through `on_lost` whether load, save or a re-read sees it first | disjoint edits commute; no item lost; same item: later save wins |
| Session, ports | fakes: single-flight joins, TTL, rate gate, stale keeps index, changed-head fetch only, prune unpinned pr, base and commit refs, `read_objects` refetch once for `pr` and `oids` needs, a failed refetch answers `object_missing`, `objects(need)` routes every method through `read_objects`, `local_git` exposes no object read, off for gh_missing/no remote | temp repo with a bare origin and refs/pull/N/head, fake gh; `session_ports` builds the real adapters (CT-15 repeats the FR-074 and FR-103 cases through it) | — |
| Overlay orchestrator and views | fakes: exclusion, drafts, renames, generation discard | real buffers: extmarks, `]p`/`[p`, peek keys, picker native and telescope (`use_deps`, pinned in `tests/deps.lock`, AD-21); CT-3 and CT-4 repeat both backends through `setup` | — |
| Review core, panel, inline | viewed status by blob, next unviewed, adjacent file, expanded files, narrow; `header` per target kind, `ChecksState` and checkout state; panel and inline goldens | — | inline never changes the head line count; every panel line has an action; `hunks` ascending and inside the head |
| Review keys and help | resolve with remaps and `false`; help lines list only registered actions | every action bound only in its buffer kinds; unregistered actions unmapped | no two actions share an lhs in one buffer kind, for any remap table |
| Review orchestrator, checkouts, tab, panes | fakes: dispatch, targets, pick list and header, divergence, gF through drift, the reviewed-head baseline and recording event (AD-20), interdiff and rebase header, object reads only through `session:objects` | temp repo: tab isolation, snapshot read-only, checked-out editable, worktree create/fail/cleanup, split toggle | — |
| Drafts, threads, submit, LC-1, comments | relocation outcomes; plan split; allowed events; match | counting fake GhPort: rejected, timeout, lost, restart, concurrent sessions (CT-7 repeats the table through production with the stand-in gh) | machine: no undeclared transition accepted; submit: no draft lost and none posted twice over random sequences |
| History, notes | blame parsing, fugitive line parsing, PR choice, grouping, rebase; `catch_up` with and without a last-look ref; copy-notes markdown | temp repo: last-look ref CAS, recent merges, branch review with unsaved edits | — |
| relay_item, relay, fugitive | item goldens, attribution | pinned relay with a capturing transport; pinned fugitive buffers | quoted text never breaks out of its fence |
| Owned rules | — | `tests/matrix/*_spec.lua` drive the owner and every sibling, plus a catch-all row per rule | — |
| Acceptance (CT-2 to CT-14) | — | through `setup`, Neovim's dispatchers, `vim.wait` and real processes with the stand-in gh (AD-15) | — |
| Acceptance (CT-15) | — | through `ports.session_ports`, `Session.for_dir`, `vim.wait` and real processes with the stand-in gh; no `setup`, because Phase 3 precedes `init.lua` (AD-15) | — |
| Performance | — | CT-15 (Phase 3: the Session's share), CT-13 (Phase 4: overlay and refresh end to end) and CT-14 (Phase 5): SC-009 p95 budgets as acceptance contracts, in every CI configuration (AD-16) | — |

---

## Security & NFR Notes

- **Security:** AD-8 applies throughout. Trust boundaries:
  - **GitHub data.** PR metadata, paths, bodies and threads are parsed into typed values at `core/gh_parse.lua`, the anti-corruption layer.
  - **`:Review` arguments.** Parsed at `core/target.lua`.
  - **Process execution.** Only `shell/process.lua` runs processes, and only `core/gitcmd.lua` and `core/gh_query.lua`/`gh_mutation.lua` build argv.
  - **The filesystem.** Only `shell/store.lua` writes it, and only `orchestrator/checkouts.lua` creates or removes worktrees.
  - **Git objects.** Only `orchestrator/session.lua` reads them, through `read_objects` (AD-22), and its one refetch writes only `refs/lookout/pr|base/<n>` and `refs/lookout/commit/<oid>` by OID.
  - **Notifications.** GitHub-supplied reasons are single-lined and sanitized before `vim.notify` (AD-8).
  - **Text to agents.** It leaves only through `core/relay_item.lua`.
  - **Credentials.** No credentials are handled; `gh` owns auth (FR-150, NFR-010).
  - **The screen.** Only `shell/safe_buf.lua` creates lookout's display buffers and sanitizes the text in them and in virtual text (owned rule, `tests/matrix/safe_display_spec.lua`). Untrusted content is shown with `modeline=false`, and fugitive-named object buffers load with modelines off. Real files in private worktrees follow the user's own modeline setting, like any checkout, and `doc/lookout.txt` notes this.
  - **Browser.** Only `core/urls.lua` builds URLs, from parsed parts. `vim.ui.open` never receives a string from GitHub that has not been parsed.
  - **Test dependencies.** Fetched only by `scripts/fetch-test-deps.sh`, at commits pinned in `tests/deps.lock`; no spec downloads anything (AD-21).
- **Performance** (NFR-002, NFR-005, SC-009; p95, network excluded):
  - **Caching.** Hunks are cached per `(HEAD, pr head, path)` and base lines per blob.
  - **Remap on edit.** Only drift is recomputed: one histogram diff per merge-base group, about 1 ms per 2,000 lines.
  - **Parallelism.** Hunk loads for the touching PRs run in parallel through `async.all`.
  - **Refresh.** It parses 200 PRs from at most 2 pages, and file lists are capped per PR by GraphQL `first: 100`. A PR with more files is marked `files_truncated` and its overlay uses `git diff --name-only` after fetch.
  - **Review tab.** The panel renders before any file diff is computed.
  - **Judged where built (AD-16).** All three contracts run through the production seams (AD-15) in the benchmark world of `tests/support/bench.lua`:
    - CT-15 holds the Session's share (refresh 1.8 s, hunk-cache miss 250 ms, hit 5 ms) and is turned green by Phase 3.
    - CT-13 holds the overlay and refresh budgets end to end and is turned green by Phase 4.
    - CT-14 holds the panel and first-diff budgets and is turned green by Phase 5.
- **Reliability:** AD-4 (atomic, merged writes), AD-5 and LC-1 (exactly-once submission), AD-13 (no blind retries), NFR-022 timeouts in `shell/process.lua`.
- **Neovim 0.10:**
  - `vim.text.diff` falls back to `vim.diff`.
  - `vim.system`, `vim.uv` and `vim.ui.open` all exist in 0.10.
  - CI covers 0.10.4.
- **git version.** `git check-attr --source` needs git 2.40 or later. The health check reports the git version, and below 2.40 generated-file detection falls back to lockfile defaults with one health warning.

---

## Prerequisites (operator, before Task population; not decomposed)

Per AD-9, the orchestrator commits this harness and installs the manifest after the plan is approved and before Task population. These files are not part of any Task. After committing them, the operator runs `scripts/fetch-test-deps.sh` once, so the telescope, fugitive and relay acceptance cases find their checkouts (AD-21).

```
tests/run.lua                 — relay's runner plus: positional file arguments (default: every tests/**/*_spec.lua except tests/deps),
                                `--filter <text>`, `--junit <path>` writing one <testsuite> per spec file
                                (name and file = repo-relative spec path) and one <testcase classname=<spec path> file=<spec path>
                                name=<the it() name>> per case, <failure> with the message on failure, and a "(load)" testcase
                                with <error> when a spec file fails to load; seeds from LOOKOUT_SEED (default 20261211); exit 1 on any failure
scripts/loom-test.ts          — bun script: `bun scripts/loom-test.ts --junit <path> [files...]` → spawns
                                `nvim --headless -l tests/run.lua --junit <abs path> <files...>` from the repo root, inherits stdio,
                                exits with nvim's code; resolves files relative to the repo root
tests/deps.lock               — AD-21: one line per optional plugin the tests load: name, repository URL, pinned commit
                                (plenary.nvim, telescope.nvim, vim-fugitive, relay.nvim); pinned at install time
scripts/fetch-test-deps.sh    — AD-21: clones each tests/deps.lock entry into tests/deps/<name> at its pinned commit; a no-op
                                for an entry already at its pin; the only network step; run once by the operator and by CI
tests/support/repo.lua        — temp repository builder: working repo + bare "origin" (uploadpack.allowAnySHA1InWant=true, so a
                                commit can be fetched by OID as from GitHub) with refs/pull/N/head, helpers to commit,
                                branch, push PR heads; state_snapshot(repo) (refs outside refs/lookout, index checksum, stash list,
                                `git status --porcelain=v2`) and assert_unchanged(before, after) for SC-002
tests/support/bin/gh          — stand-in gh, found by lookout through PATH: executable `#!/usr/bin/env -S nvim -l` script; reads
                                the scenario JSON named by LOOKOUT_FAKE_GH (responses keyed by GraphQL operationName or REST
                                path, each a queue of {stdout | stdout_file, stderr, exit, delay_ms}); appends every call
                                (argv, stdin, operationName, the -F/-f variables) as JSON lines to LOOKOUT_FAKE_GH_LOG.
                                Server state in LOOKOUT_FAKE_GH_STATE: a response may `append` a value built from the call's
                                variables to a named list (a review that "reached GitHub"), applied before its delay and exit,
                                and a later response may answer from that list (`stdout_state`), so timed-out and lost
                                submissions are visible to a later my_reviews query. `auth status` and `repo view --json
                                parent` answer from the scenario like any other call
tests/support/bin/git         — git shim, found through PATH: when LOOKOUT_FAKE_GIT_LOG is set, appends the call's argv as a
                                JSON line to it (the counting point for fetches, CT-2 and CT-15); sleeps LOOKOUT_SLOW_GIT's
                                delay for the named subcommands (`diff:200,show:200,worktree:200`), then execs the real git
                                recorded in LOOKOUT_REAL_GIT
tests/support/gh.lua          — helpers: write a scenario, read the call log, count calls by operationName, read server state
tests/support/world.lua       — acceptance world: temp HOME and XDG dirs; PATH with tests/support/bin first; stand-ins for
                                vim.notify, vim.ui.select, vim.ui.open, vim.lsp.buf.hover and os.time (captured, restorable);
                                restart() unloads every lookout.* module and clears lookout's augroup, commands and maps;
                                reset() closes extra tabs and buffers and restores every stand-in after each test;
                                use_deps(names) prepends tests/deps/<name> to runtimepath, and raises "tests/deps/<name> is
                                missing: run scripts/fetch-test-deps.sh" when absent; reset() removes them and unloads their
                                modules (telescope.*, plenary.*, relay.*, fugitive) (AD-21)
                                It never calls setup, never dispatches and never waits: acceptance files do that themselves
tests/support/bench.lua       — benchmark world (AD-16): builds once per run, with git fast-import, a repository with a
                                2,000-line file, 5 PR heads touching it, a 25-file benchmark PR and 200 open PRs in two
                                index pages for the stand-in gh (no delays); p95(samples) by nearest rank; a sampler that
                                records vim.uv.hrtime() before a dispatch and in a User autocmd callback
.gitignore                    — add `.impeccable/`, `tests/deps/`, `.loom/completion-reports/` (hook-written and runner-written
                                files must be ignored before the first implementation attempt)
```

Install the manifest by writing it to a temp file and passing it through `bun "$LOOM_DIR/engine/src/cli.ts" helper write-verification-manifest`:

```json
{
  "schemaVersion": 2,
  "kind": "loom-verification-manifest",
  "checks": [
    {
      "id": "project:suite",
      "scope": "wave",
      "executable": "bun",
      "args": ["scripts/loom-test.ts", "--junit", ".loom/completion-reports/suite.junit.xml"],
      "cwd": ".",
      "timeoutMs": 1800000,
      "report": { "kind": "required-file", "path": ".loom/completion-reports/suite.junit.xml" }
    }
  ],
  "acceptanceRunner": {
    "executable": "bun",
    "args": ["scripts/loom-test.ts", "--junit", ".loom/completion-reports/acceptance.junit.xml", "{files}"],
    "cwd": ".",
    "timeoutMs": 600000,
    "report": { "kind": "required-file", "path": ".loom/completion-reports/acceptance.junit.xml" }
  },
  "affectedRunner": {
    "executable": "bun",
    "args": ["scripts/loom-test.ts", "--junit", ".loom/completion-reports/affected.junit.xml", "{files}"],
    "cwd": ".",
    "timeoutMs": 600000,
    "report": { "kind": "required-file", "path": ".loom/completion-reports/affected.junit.xml" }
  },
  "testFileSuffixes": ["_spec.lua"],
  "distillPass": "on",
  "taskMutationCheck": "off"
}
```

`taskMutationCheck` is off because Loom mutates only TypeScript, JavaScript and Java, so every lookout Task would print `not owed`. The affected runner runs exactly the files it is handed, like mocha: the Task's own spec files. The acceptance and affected runners get 10 minutes, and the suite 30, because the production-path acceptance specs run real processes. The two latency specs take 23 samples per budget, and the CT-8 crash loop starts 30 peer processes.

---

## Verification

1. Run the harness smoke test: `bun scripts/loom-test.ts --junit /tmp/x.xml tests/core/result_spec.lua` exits 0 and writes JUnit with per-file testcases.
2. Run the full suite: `nvim -l tests/run.lua` reports `N passed, 0 failed`. Run it again with `LOOKOUT_SEED=<other>`.
3. Run the latency contracts: `nvim -l tests/run.lua tests/acceptance/session_spec.lua tests/acceptance/overlay_latency_spec.lua tests/acceptance/review_latency_spec.lua` passes. That covers the Session's shares (1.8 s, 250 ms, 5 ms) and SC-009 end to end (50/300 ms buffer entry, 30 ms remap, 500 ms panel, 1 s first diff, 2 s index refresh).
4. Check CI: the 4-configuration matrix passes (SC-010).
5. Manual checks, where only a person can judge (SC-011):
   - the overlay colors for open, draft and mine
   - draft dimming
   - the visual look of the inline diff
   - in a real GitHub repository: the overlay, `:Review`, a draft, and a submit on a test PR
6. Dotfiles wiring is outside this repository, so it is an operator step. Add `roles/home-manager/core-apps/neovim/lua/plugins/lookout.lua` to `~/.dotfiles` (`"peterstorm/lookout.nvim"`, `dev = true`, `main = "lookout"`, `event = "VeryLazy"`, `opts = {}`), as is done for relay.
