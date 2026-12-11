# Plan: lookout.nvim — PR overlay and review tab

**Spec:** .claude/specs/2026-12-11-lookout-nvim/spec.md
**Created:** 2026-12-11

## Summary

lookout is a Neovim plugin in Lua. It has a passive, line-level overlay of the open GitHub PRs that touch the code being browsed. It also has a fugitive-style review tab for open, merged and closed PRs, single commits, "since last look" and branches without a PR, with GitHub threads, durable drafts and exactly-once submission. The architecture is relay.nvim's functional core and imperative shell, cut by bounded context (approach A, picked at the gate). A pure `core/` holds every rule. Four orchestrators (overlay, review, comments, history) each take a narrow Ports table and share one per-repository `Session` that owns the PR index, single-flight refresh and caches. Async flows are coroutines over callback ports. State is stored one JSON file per review, merged item by item under a brief lock.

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
- **Communication.** Orchestrators share the Session by reference and subscribe to its `refreshed` event. They never call each other, except through two published functions: `review.open_at(request, path, line)`, used by the peek `o` key and by history, and `comments.attach(review_handle)`.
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
- **Items.** Every item carries `{id, rev, prev_rev, at, deleted, value}`: a draft, a viewed mark, a local note, a refused reply, the reviewed head, or the submission record. `rev` is a fresh random id per edit, generated by the shell.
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
- **Lost-edit notice.** On every load, `store_merge.lost(my_saved_revs, theirs)` names the items another session replaced over this session's last write. The orchestrator shows one message each (NFR-023).
- **Schema version.** `schema = 1`. A file with a newer schema opens read-only, and saving it returns `local_failed`.
- **Commit to PR cache.** `commit-prs/<repo-key>.json` (FR-104) uses the same primitives. Its merge is a union, because the values are immutable.
- **Last-look point.** A git ref, `refs/lookout/last-look/<branch>`, moved with a compare-and-swap `update-ref`.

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

### AD-7: Closed error set: the spec's 12 kinds plus `local_failed` (spec deviation)

**Choice:**
- **The set.** `lookout.Error` in `lua/lookout/types/errors.lua` is closed, with one `describe` line per kind. It holds FR-071's 12 kinds:
  - `not_git_repo`, `no_github_remote`, `gh_missing`, `gh_unauthenticated`
  - `rate_limited{reset_at}`, `fetch_failed{from, op, detail}`, `pr_not_found{number}`, `object_missing{sha, pr?}`
  - `submit_rejected{per_thread, reason?}`, `submit_unknown{pr}`, `worktree_failed{detail}`, `reply_refused{action, reason}`
- **The added kind.** `local_failed{op, detail}` covers a local write or git command that fails outside the classified cases: a store write, a last-look `update-ref`, a lock wait over 2 s, or an unexpected non-zero exit of a local git read.
- **What `fetch_failed` covers.** Any network read of GitHub or of the remote, timeouts included.
- **Arguments.** An invalid `:Review` argument is not an error kind. `core/target.parse` returns the `invalid` variant, and its one message lists the accepted forms (FR-022).
- **Notification policy.** `is_quiet(e)` marks the kinds that switch the overlay off silently (FR-073).

**Why:** FR-071 leaves no kind for a failed local write. Without one, such a failure would have to masquerade as `fetch_failed`, or escape as an untyped Lua error, and both break "every failure reaches the user as one line from a closed set".

**Rejected:**
- Mapping local write failures onto `fetch_failed`: misleading.
- Throwing at the shell boundary: escapes the closed set.

This deviates from FR-071 and SC-008: there are 13 kinds, not 12. It is flagged for the plan review, and amending the spec to add `local_failed` is recommended.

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
- **Untrusted content in buffers.**
  - Buffers that hold untrusted content (object buffers, PR description, threads, peek, composer quotes) get `modeline=false`.
  - Control characters other than `\t` are stripped by `core/text.lua`.
  - JSON is decoded with `luanil` and parsed into typed values (`core/gh_parse.lua`). Records that fail to parse are dropped and logged, never trusted partially.
- **Text sent to relay.** GitHub-authored text is attributed and placed in a fence longer than any backtick run it contains. PR titles are made single-line.
- **Browser links.** `gx` URLs are built from parsed parts.
- **Logging.** The log records op names, durations, exit codes and error kinds, never tokens or review bodies.

**Why:** The user chose strict rules plus a security-expert pass. These are that pass's findings at design time: argument injection, path traversal, deserialization, modelines in untrusted files, prompt injection by forwarded text, and submit idempotency.

**Rejected:** Standard care with argv only. Git has options that run programs (`--upload-pack`, `-c core.sshCommand`), and branch names and paths come from other people.

### AD-9: How Loom verifies a Lua project

**Choice:**
- **Bootstrap.** A test harness is committed and `.loom/verification-manifest.json` installed before Task population (see Prerequisites). The harness covers:
  - `tests/run.lua` with file arguments and JUnit output
  - `scripts/loom-test.ts`, run by `bun`, which maps `{files}` to `nvim --headless -l tests/run.lua`
  - the temp-repo and fake-`gh` support
- **Contracts.** Each contract's types file is a Lua `---@meta` declarations-only file in `lua/lookout/types/`. No Export bindings and no Runtime seams are declared, because Loom writes skeletons and checks seams only for TypeScript and Java.
- **Owned invariants.** Loom's owner verification reads only TypeScript and Java, so a Lua owner blocks every Wave Gate as `unsupported-language`, even with a mutation exemption. Rules that several entry points apply are therefore owned in this plan's "Owned rules" table. Each is bound to a project-suite matrix spec that runs the owner and every sibling. Only unowned prohibitions are declared in `## Invariants`, tiered advisory.
- **Lint and mutation.** Loom's linter and mutation checks do not read `.lua`. The suite's `tests/core/purity_spec.lua` checks core purity instead.

**Why:** This gives every Task engine-run red-then-green proof, and gives contracts a real freeze, without declaring models the engine would refuse.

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
- **Pickers.** `shell/picker.lua` uses telescope with previews when it loads. The previews show a PR's hunks in this file, or a PR's summary. Otherwise it falls back to `vim.ui.select`, and choosing an entry shows the hunks in the peek float.
- **Object buffers with fugitive.** When fugitive is loaded, object buffers are named `fugitive://<common-dir>//<sha>/<path>` and fugitive's own reader loads them, so `:Gdiffsplit` and `:GBrowse` work (FR-154).
- **Object buffers without fugitive.** They are named `lookout://<repo-key>/<sha>/<path>` and filled from `git show`.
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
- **Background refresh.** A failed refresh keeps the last good index. The Session goes `stale`, and the next trigger (focus, TTL, `:Review refresh`) tries again.
- **Rate limits.** `rate_limited{reset_at}` suppresses every automatic refresh until `reset_at`. Manual refresh reports the reset time.
- **Notices.** `core/notice.lua` decides whether to show a background failure: once per error kind per session (FR-072).
- **User actions** fail with one message.
- **The only built-in re-attempts** are the two the spec requires:
  - one refetch on `object_missing` (FR-074)
  - reconciliation before reposting an unknown submission (FR-057)

**Why:** Predictable and quiet, and it never retries a mutation blind.

**Rejected:**
- Exponential backoff: adds timers and state for a background feature that already re-triggers on focus.
- Retrying every read once: doubles worst-case latency and hides flakiness.

### AD-14: Which repository, which refs, which checkouts

**Choice:**
- **Choosing the repository.** `core/repo.lua` parses the remotes into GitHub repositories. It uses the remote that `origin`'s fork parent points to, when one exists (fork parent from `gh repo view --json parent` on origin). Otherwise it uses `origin`. A per-repository setting overrides the choice (`repos = { [toplevel-or-owner/name] = "remote-name" | "owner/name" }`) (FR-076).
- **Fetching.** Fetches go to the chosen remote, or to `https://<host>/<owner>/<name>.git` when the override names a repository with no local remote.
- **Refs lookout writes:**
  - `refs/lookout/pr/<n>` (PR head)
  - `refs/lookout/base/<n>` (the PR's base OID, for reviews)
  - `refs/lookout/last-look/<branch>`
- **Fetch and prune on refresh.** A refresh fetches only heads whose OID changed since the last fetch (FR-103). It deletes the pr and base refs of PRs that are no longer open, unless an open review tab pins them. Every deletion is a compare-and-swap `update-ref -d <ref> <old>`.
- **Private checkouts.** They live in `<common>/lookout/worktrees/<repo-key>-<n>`, detached. `orchestrator/checkouts.lua` handles the "PR closed" case on refresh:
  - clean: removed
  - dirty: kept, and listed by the health check (FR-106)
- **Overlay base.** The overlay maps against `merge-base(HEAD, refs/lookout/pr/<n>)`.
- **Review range.** A PR review uses `merge-base(base OID, head OID)..head OID`, which matches GitHub's Files tab, for open, merged and closed PRs alike.

**Why:** The overlay is correct on any branch, reviews match what GitHub shows, and nothing outside `refs/lookout/` is touched (FR-070).

**Rejected:**
- Always `origin`: wrong for fork workflows, and the clarification chose upstream.
- Fetching base branches by name: a GitHub-controlled string would reach argv.

---

## File Structure

### Contract types (declarations only, `---@meta`; written by the contract Tasks)

```
lua/lookout/types/errors.lua       — lookout.Result, the closed lookout.Error set (13 kinds)
lua/lookout/types/mapping.lua      — LineRange, PrHunk, FileDiff, Drift, Translation, Mapping, Anchor, Relocation
lua/lookout/types/overlay.lua      — PrSummary, PrFile, PrIndex, IndexState, Overlay, OverlayMark, OverlayLabel, BufferSnapshot, Peek, Session + Overlay ports
lua/lookout/types/target.lua       — GitHubRepo, RepoFacts, TargetRequest, ReviewTarget, PrDetail, PickOrder
lua/lookout/types/review.lua       — Review, FileEntry, ViewedMark, ViewedStatus, PanelModel, PanelLine, InlineRender, ReviewPorts
lua/lookout/types/comments.lua     — Draft, DraftKind, Note, Thread, ThreadComment, RefusedReply, ComposerModel, CommentsPorts
lua/lookout/types/submit.lua       — SubmitState, SubmitEvent, SubmissionRecord, SubmitPlan, ReviewEvent, MatchDecision
lua/lookout/types/store.lua        — Item, ReviewDoc, ReviewKey, MergeOutcome, Conflict, StorePort
lua/lookout/types/history.lua      — BlameAnswer, MergedPrGroup, RecentMerge, LastLook, HistoryPorts
```

### Acceptance tests (written and frozen by the contract Tasks)

```
tests/acceptance/mapping_spec.lua             — CT-1
tests/acceptance/overlay_spec.lua             — CT-2
tests/acceptance/support/overlay_world.lua    — CT-2 fake ports world (Session + Overlay)
tests/acceptance/overlay_view_spec.lua        — CT-3
tests/acceptance/target_spec.lua              — CT-4
tests/acceptance/review_panel_spec.lua        — CT-5 (pure panel + inline)
tests/acceptance/review_tab_spec.lua          — CT-5 (tab end to end)
tests/acceptance/comments_spec.lua            — CT-6
tests/acceptance/support/comments_world.lua   — CT-6 fake ports world
tests/acceptance/submit_spec.lua              — CT-7
tests/acceptance/support/submit_world.lua     — CT-7 fake ports world (counting fake gh mutation)
tests/acceptance/store_spec.lua               — CT-8
tests/acceptance/history_spec.lua             — CT-9
tests/acceptance/safety_spec.lua              — CT-10
tests/acceptance/setup_health_spec.lua        — CT-11
tests/acceptance/integrations_spec.lua        — CT-12
tests/fixtures/graphql/                       — recorded gh responses the acceptance specs use (one dir per contract)
```

### Foundation

```
lua/lookout/core/result.lua          — ok / err / describe (one line per kind) / is_quiet
lua/lookout/core/config.lua          — defaults + parse(user opts) → Result<Config> (keys remappable or false; timeouts; repos override)
lua/lookout/core/text.lua            — strip control chars, single-line, fence_for(text) (longer than any backtick run)
lua/lookout/core/path.lua            — RepoPath / Sha / RefName / PrNumber parsers (parse, don't validate)
lua/lookout/core/repo.lua            — parse remotes → GitHubRepo[]; choose repository (FR-076); repo_key / target_key
lua/lookout/core/gitcmd.lua          — closed set of git operations → argv (write confinement to refs/lookout/*, lookout worktrees)
lua/lookout/core/gh_query.lua        — GraphQL documents + argv builders for gh (reads: index, PR detail, threads, my reviews, commit→PRs, viewer)
lua/lookout/core/log.lua             — pure ring buffer of operations
lua/lookout/core/notice.lua          — once-per-kind-per-session decision; staleness minutes
lua/lookout/core/submit_machine.lua  — LC-1 typed reducer
lua/lookout/async.lua                — run / await / all / Generations
lua/lookout/shell/process.lua        — vim.system wrapper: argv, absolute exe, env, timeout, output cap, exactly-once, log
.github/workflows/test.yml           — CI matrix (Linux 0.10.4/stable/nightly, macOS stable), two seeds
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
tests/core/purity_spec.lua           — scans lua/lookout/core/*.lua for banned vim.api/fn/system/uv/loop/schedule/cmd/notify/ui/bo/wo/opt, os.time/date, io., math.random
tests/async_spec.lua
tests/shell/process_spec.lua
```

### Pure domain core

```
lua/lookout/core/hunks.lua           — unified diff (-U0/-U3, renames, binary, no-EOL, CRLF) → FileDiff[]
lua/lookout/core/drift.lua           — compute / translate_range / translate_line / compose / identity
lua/lookout/core/mapping.lua         — map_hunk(PrHunk, Drift, buf_len) → Mapping
lua/lookout/core/anchor.lua          — capture(...) → Anchor; relocate(Anchor, Drift) → Relocation
lua/lookout/core/overlay.lua         — build(per-PR mappings, viewer, buf_len, opts) → Overlay; status(...) → string
lua/lookout/core/gh_parse.lua        — gh JSON → PrIndex (cap + most recent), PrDetail, Thread[], ReviewSummary[], PrRef[], errors (rate limit, auth)
lua/lookout/core/target.lua          — parse(:Review args) → TargetRequest; choose_default; classify(PrDetail) → kind; pick_order
lua/lookout/core/generated.lua       — check-attr output + lockfile defaults → is_generated
lua/lookout/core/store_merge.lua     — merge(base, mine, theirs) → MergeOutcome; lost(my_revs, theirs); gc tombstones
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
lua/lookout/shell/store.lua          — StorePort: lock, read, merge, tmp+fsync+rename; claim_submission; commit-prs cache
lua/lookout/shell/buffers.lua        — BufferSnapshot capture; debounce (150 ms); repo-relative path resolution
lua/lookout/orchestrator/session.lua — per-repo Session: facts, IndexState, single-flight refresh, TTL, rate gate, fetch/prune refs, hunk cache, refreshed event
tests/shell/git_spec.lua             — temp repos with bare origin carrying refs/pull/N/head
tests/shell/gh_spec.lua              — fake gh executable answering from fixtures
tests/shell/store_spec.lua           — concurrent saves, interrupted writes, newer schema read-only
tests/shell/buffers_spec.lua
tests/orchestrator/session_spec.lua  — fakes: single-flight, TTL, staleness, rate gate, changed-head fetch, prune, object_missing refetch once
```

### Overlay (P1)

```
lua/lookout/orchestrator/overlay.lua — map buffers (Exact/Nearby/Insert), redraw on enter/refresh/edit, exclude current PR, peek and picker models
lua/lookout/shell/overlay_view.lua   — extmarks (signs, virt text on first region line), ]p/[p, virtual-text toggle
lua/lookout/shell/peek.lua           — peek float (title, Tab/S-Tab cycle, o, a, y, q/Esc), also used by blame → PR
lua/lookout/shell/picker.lua         — picker port: telescope when present, vim.ui.select otherwise
lua/lookout/shell/picker_telescope.lua — telescope pickers with hunk/summary previews
lua/lookout/shell/log_view.lua       — :Lookout log scratch buffer
lua/lookout/health.lua               — :checkhealth lookout (gh, auth, repository in use, nvim/git versions, relay/fugitive state, hidden PR count, last failure per kind)
lua/lookout/init.lua                 — setup(opts), public API (overlay_status, review_status), :Review refresh, :Lookout log, autocmds, overlay keymaps, real ports
tests/orchestrator/overlay_spec.lua
tests/shell/overlay_view_spec.lua
tests/shell/peek_spec.lua
tests/shell/picker_spec.lua
tests/health_spec.lua
tests/init_spec.lua
tests/bench/run.lua                  — p95 benchmark (SC-009): 2,000-line file, 5 touching PRs, 200 open PRs, fake gh
```

### Review tab, read-only (P1)

```
lua/lookout/core/inline.lua          — base/head lines → virtual deleted lines, DiffAdd lines, word spans, folds (>3 context)
lua/lookout/core/review.lua          — Review state: viewed (by blob), viewed status, next unviewed, narrow/widen, layout, folds, reviewed head
lua/lookout/core/panel.lua           — Review → PanelModel (lines, spans, folds, an action per line)
lua/lookout/orchestrator/review.lua  — open (dispatch, resolve target, fetch base/head by OID), files, viewed, narrow, gF, worktree, close, status
lua/lookout/orchestrator/checkouts.lua — private worktree create/remove; on refresh: remove clean checkouts of closed PRs, keep dirty
lua/lookout/shell/tab.lua            — tab create/close, tab label, layout (panel ≈40 cols + right pane), panel buffer (filetype=lookout)
lua/lookout/shell/file_pane.lua      — right pane: inline render (extmarks, virt_lines), split mode (native diff), cursor/fold carry
lua/lookout/shell/object_buf.lua     — read-only git-object buffers (lookout:// or fugitive:// names), modeline off
lua/lookout/health.lua               — modify: list private checkouts kept because dirty (FR-106)
lua/lookout/init.lua                 — modify: :Review dispatch (number, #n, URL, sha, pick, worktree, close), review keymaps
tests/core/inline_spec.lua           — goldens
tests/core/review_spec.lua
tests/core/panel_spec.lua            — goldens (lines + spans)
tests/orchestrator/review_spec.lua
tests/orchestrator/checkouts_spec.lua
tests/shell/tab_spec.lua
tests/shell/file_pane_spec.lua
tests/shell/object_buf_spec.lua
```

### GitHub threads, drafts, submission (P2)

```
lua/lookout/core/drafts.lua          — create / resume (same range) / save / discard; relocate_all(drafts, drift-by-path) → Anchored/Drifted/Outdated; outdated → file-level
lua/lookout/core/threads.lua         — thread → markdown lines; sign state (open/resolved/pending); line → threads index
lua/lookout/core/submit.lua          — allowed_events; placeable lines from -U3 hunks; plan (inline vs body with path:line + quoted code); fingerprint; match(record, reviews); decide(record?, plan)
lua/lookout/core/gh_mutation.lua     — GraphQL mutations + argv: addPullRequestReview, reply, resolve/unresolve
lua/lookout/orchestrator/comments.lua — drafts + composer, threads (peek, open, reply, resolve), refused replies, submit via LC-1, notes copy
lua/lookout/shell/thread_view.lua    — thread buffer (markdown, reply area, <C-s>, <C-r>), K peek with LSP-hover fallback
lua/lookout/shell/composer.lua       — composer float (title path:range (side), ≤5 code lines, <C-s>/:w save, q keep, :q! discard)
lua/lookout/shell/submit_view.lua    — submit float: drafts, body-bound drafts shown before confirm, allowed events only
lua/lookout/core/panel.lua           — modify: threads, pending, outdated sections; ↷ marks
lua/lookout/shell/file_pane.lua      — modify: thread/draft signs, ]t/[t
lua/lookout/init.lua                 — modify: c/S/C/s/K keymaps, comments wiring
tests/core/drafts_spec.lua
tests/core/threads_spec.lua
tests/core/submit_spec.lua           — goldens (split) + properties (no draft lost)
tests/core/gh_mutation_spec.lua
tests/orchestrator/comments_spec.lua — counting fake gh: rejected, timed-out, lost-connection, restart, concurrent sessions
tests/shell/thread_view_spec.lua
tests/shell/composer_spec.lua
tests/shell/submit_view_spec.lua
```

### Merged code and history (P2)

```
lua/lookout/core/history.lua         — blame porcelain → sha; fugitive blame line → sha; choose PR from commit→pulls; group range by merged PR; rebase detection; recent merges list
lua/lookout/core/notes.lua           — local notes → markdown (path:line + quoted code); keys per target (FR-107)
lua/lookout/orchestrator/history.lua — blame → PR (cached forever), since-last-look (first-use start pick, done), interdiff, commit review requests
lua/lookout/orchestrator/review.lua  — modify: MergedPR / ClosedPR / Commit / SinceLastLook / Branch (working tree, unsaved edits, relocation) targets; interdiff view; ↻ line
lua/lookout/core/panel.lua           — modify: merged/closed headers, commit message header, since-last-look PR sections, rebased interdiff header
lua/lookout/shell/peek.lua           — modify: blame answer rendering (PR or commit), o opens review
lua/lookout/init.lua                 — modify: :Review since/done, D, i, <leader>rb, y (notes)
tests/core/history_spec.lua
tests/core/notes_spec.lua
tests/orchestrator/history_spec.lua
```

### Integrations, docs, CI (P3)

```
lua/lookout/core/relay_item.lua      — review context + selection → relay.Item[]; attribution; fenced hunks
lua/lookout/shell/relay.lua          — optional: buffer-local shadows of relay's own keys in review buffers and peek floats
lua/lookout/shell/fugitive.lua       — optional: fugitive buffer names, fugitiveblame <leader>rb hook
lua/lookout/health.lua               — modify: relay/fugitive integration status details
lua/lookout/init.lua                 — modify: integration wiring
.github/workflows/test.yml           — modify: pinned fugitive + relay checkouts in tests/deps for integration specs; benchmark job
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
---| { kind: "local_failed", op: string, detail: string }   -- AD-7 deviation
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
---@class lookout.GhPort    viewer, auth_status, fork_parent, open_prs, pr, threads, my_reviews, commit_prs, reply, set_resolved, submit_review
-- every orchestrator declares the subset it uses as its own port class in its types file
```

**Depends on:** Result, async

### Store

**Responsibility:** Durable review state, shared by every worktree, merged item by item, with all-or-nothing writes (AD-4).
**Files:** `lua/lookout/types/store.lua`, `lua/lookout/core/store_merge.lua`, `lua/lookout/shell/store.lua`
**Interface:**

```lua
---@class lookout.Item { id: string, rev: string, prev_rev: string?, at: integer, deleted: boolean, value: any }
---@class lookout.ReviewDoc { schema: 1, key: string, drafts: table<string, lookout.Item>, viewed: table<string, lookout.Item>,
---  notes: table<string, lookout.Item>, refused: table<string, lookout.Item>, reviewed_head: lookout.Item?, submission: lookout.Item? }
---@alias lookout.ReviewKey string  -- "pr-142" | "commit-<sha>" | "branch-<safe>-<hash8>" | "since-<safe>-<hash8>-<from sha>"
store_merge.merge(base: ReviewDoc, mine: ReviewDoc, theirs: ReviewDoc) -> { doc: ReviewDoc, conflicts: { id: string, section: string }[] }
store_merge.lost(my_saved: table<string,string>, theirs: ReviewDoc) -> { id: string, section: string }[]
---@class lookout.StorePort
---@field load fun(key: ReviewKey, cb)            -> { doc, readonly: boolean, lost: {id,section}[] }
---@field save fun(key: ReviewKey, base: ReviewDoc, mine: ReviewDoc, cb) -> { doc, conflicts }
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

**Responsibility:** Repository facts, the PR index lifecycle, single-flight refresh, the TTL and rate gate, fetch and prune of `refs/lookout/pr|base`, the hunk cache, and the `refreshed` event (AD-1, AD-13, AD-14).
**Files:** `lua/lookout/orchestrator/session.lua`, `lua/lookout/core/repo.lua`, `lua/lookout/core/notice.lua`, `lua/lookout/core/gh_parse.lua`
**Interface:**

```lua
---@alias lookout.IndexState
---| { kind: "empty" }
---| { kind: "fresh", index: lookout.PrIndex, at: integer }
---| { kind: "stale", index: lookout.PrIndex, at: integer, error: lookout.Error }
---| { kind: "off", reason: lookout.Error }                 -- gh_missing / no_github_remote / not_git_repo
---@class lookout.SessionPorts { git: GitPort, gh: GhPort, now: fun(): integer, notify: fun(msg: string, level: integer), log: LogPort, config: Config }
Session.for_dir(cwd, ports, cb) -> Session                -- one per git common dir (registry in init.lua)
session:facts() -> RepoFacts ; session:index_state() -> IndexState
session:refresh(reason: "focus"|"enter"|"manual", cb?)    -- single-flight (joins), TTL for "enter", rate gate
session:hunks(pr: integer, path: string, cb) -> { merge_base: Sha, diff: FileDiff, base_lines: string[] }   -- cached by (HEAD, pr head, path)
session:pin(pr) / unpin(pr)                               -- open reviews keep their refs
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
target.classify(pr: PrDetail) -> "open_pr"|"merged_pr"|"closed_pr" ; target.pick_order(prs, viewer) -> PrSummary[]
```

**Depends on:** Result

### Review orchestrator, panel and panes

**Responsibility:** The review tab: open and dispatch, files and viewed state, the inline and split diff, narrowing, interdiff, `gF`, the private worktree, close and status (US4, US5, US10 to US13).
**Files:** `lua/lookout/types/review.lua`, `lua/lookout/core/review.lua`, `lua/lookout/core/panel.lua`, `lua/lookout/core/inline.lua`, `lua/lookout/core/generated.lua`, `lua/lookout/orchestrator/review.lua`, `lua/lookout/orchestrator/checkouts.lua`, `lua/lookout/shell/tab.lua`, `lua/lookout/shell/file_pane.lua`, `lua/lookout/shell/object_buf.lua`
**Interface:**

```lua
---@class lookout.FileEntry { path: string, old_path: string?, status: "A"|"M"|"D"|"R"|"C", additions: integer, deletions: integer, blob: string?, generated: boolean, threads: integer }
---@alias lookout.ViewedStatus "viewed" | "changed" | "unviewed"
---@class lookout.Review { target: ReviewTarget, files: FileEntry[], viewed: table<string, { blob: string }>, narrowed: Sha?, interdiff: { from: Sha, to: Sha, rebased: boolean }?, layout: "inline"|"split", folds: table<string, boolean>, reviewed_head: Sha? }
review_core.toggle_viewed(r, path) -> Review ; review_core.status_of(r, entry) -> ViewedStatus ; review_core.next_unviewed(r, from) -> string?
review_core.narrow(r, sha) / widen(r) ; review_core.summary(r, drafts: integer) -> string   -- "#142 · 3/7 · 1 draft"
---@class lookout.PanelLine { text: string, spans: { col: integer, end_col: integer, hl: string }[], action: PanelAction?, fold: string? }
---@alias lookout.PanelAction { kind: "file", path } | { kind: "thread", id } | { kind: "draft", id } | { kind: "commit", sha } | { kind: "toggle", section } | { kind: "interdiff" } | { kind: "description" } | { kind: "generated" }
panel.render(r: Review, ctx: { drafts, threads, outdated, notes, header }) -> PanelLine[]
---@class lookout.InlineRender { virt_lines: { above: integer, lines: string[] }[], added: integer[], words: { line: integer, col: integer, end_col: integer }[], folds: LineRange[] }
inline.render(base: string[], head: string[]) -> InlineRender
---@class lookout.ReviewPorts { git: GitPort, gh: GhPort, store: StorePort, view: ReviewViewPort, picker: PickerPort, notify, now, config }
Review.new(session, ports) ; :open(req: TargetRequest, at: { path: string?, line: integer? }?) ; :close(tab)
:open_file(tab, path, line?) ; :toggle_viewed(tab, path) ; :next_unviewed(tab) ; :narrow(tab, sha) ; :widen(tab)
:toggle_layout(tab) ; :goto_worktree(tab) ; :worktree(tab) ; :interdiff(tab) ; :status(tab) -> string ; :handle(tab) -> ReviewHandle
```

**Depends on:** Session, Review targets, Line mapping core, Store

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
---@class lookout.CommentsPorts { gh: GhPort, git: GitPort, store: StorePort, view: { composer, thread, submit, signs }, notify, now, config, rev_id: fun(): string }
Comments.attach(review_handle) ; :compose(tab, { path, range?, side, kind }) ; :save(draft) ; :discard(id) ; :threads_at(tab, path, line)
:open_thread(tab, id) ; :reply(tab, id, text) ; :toggle_resolved(tab, id) ; :submit(tab) ; :confirm(tab, event, body) ; :copy_notes(tab)
```

**Depends on:** Review orchestrator (handle), Store, Line mapping core, Process/git/gh adapters

### History orchestrator

**Responsibility:** Blame to PR (cached forever), catch-up since the last look (first-use start choice, done), the interdiff source, and commit and merged-PR requests (US9 to US12).
**Files:** `lua/lookout/types/history.lua`, `lua/lookout/core/history.lua`, `lua/lookout/orchestrator/history.lua`
**Interface:**

```lua
---@alias lookout.BlameAnswer { kind: "pr", pr: PrRef, commit: Sha } | { kind: "commit", commit: Sha, summary: string }
---@class lookout.MergedPrGroup { pr: PrRef?, commit: Sha, files: FileEntry[] }
history_core.parse_blame(porcelain: string) -> Sha? ; history_core.parse_fugitive_blame_line(line: string) -> string?
history_core.choose_pr(prs: PrRef[], default_branch: string) -> PrRef? ; history_core.group(commits, prs_by_commit) -> MergedPrGroup[]
history_core.rebased(is_ancestor: boolean) -> boolean ; history_core.recent_merges(log) -> RecentMerge[]
---@class lookout.HistoryPorts { git: GitPort, gh: GhPort, store: StorePort, picker: PickerPort, notify, now }
History.new(session, ports) ; :blame(bufnr_snapshot, line, cb) -> BlameAnswer ; :since(branch, from?, cb) -> ReviewTarget
:done(target, cb) ; :interdiff(pr, reviewed_head, cb) -> { from, to, rebased, files }
```

**Depends on:** Session, Store, Review targets

### Setup, health, log, integrations

**Responsibility:** The public face, the configuration, the health report, the log view, and the optional relay and fugitive bridges.
**Files:** `lua/lookout/init.lua`, `lua/lookout/core/config.lua`, `lua/lookout/health.lua`, `lua/lookout/core/log.lua`, `lua/lookout/shell/log_view.lua`, `lua/lookout/core/relay_item.lua`, `lua/lookout/shell/relay.lua`, `lua/lookout/shell/fugitive.lua`
**Interface:**

```lua
require("lookout").setup(opts)            -- idempotent; parses config (invalid → one message, defaults kept)
require("lookout").overlay_status() -> string ; require("lookout").review_status() -> string
:Review [args] ; :Lookout log
-- config: { keys = { next_pr = "]p", ..., all remappable or false }, include_drafts = true, max_prs = 200, ttl_s = 120, debounce_ms = 150,
--   timeouts = { gh_ms = 30000, fetch_ms = 120000, git_ms = 10000, submit_ms = 60000 }, repos = { [key] = "remote" | "owner/name" },
--   virt_text = true, generated = { lockfiles = { ... } } }
relay_item.items(ctx: RelayContext, selection: { path, range, lines, on_disk: boolean }) -> relay.Item[]
relay_item.quote_github(author: string, text: string) -> string   -- "Written by @<author> on GitHub, not by me:" + fenced text
```

**Depends on:** every orchestrator and adapter

---

## Data Flow

```
Overlay:  FocusGained/BufEnter/:Review refresh → Session.refresh (single-flight)
          → gh.open_prs (GraphQL, paginated) → gh_parse → PrIndex (cap, most recent)            [statusline count available]
          → git.fetch changed heads → refs/lookout/pr/N ; prune closed (unpinned) ; checkouts cleanup
          → refreshed event → Overlay: per visible buffer
             BufferSnapshot (lines incl. unsaved) → for each touching PR (not current branch's):
             session:hunks (merge-base, diff -U0, base lines; cached) → drift(base_lines, buffer lines)
             → mapping.map_hunk → overlay_core.build → view.draw (if generation still current)

Review:   :Review args → target.parse → resolve (facts, gh.pr, fetch base/head OIDs) → ReviewTarget
          → git.diff_files + check_attr → FileEntry[] ; store.load → viewed/drafts/notes ; gh.threads
          → review_core state → panel.render → tab view ; open file → base/head lines → inline.render → file_pane

Comments: c/S/C → anchor.capture → composer → store.save (merge) ; head change → drifts by path → drafts.relocate_all
          s → submit.plan → submit view → confirm → store.claim_submission → LC-1 record/send → gh.submit_review
             → succeed: store.save(clear drafts + record) | reject: clear record, keep drafts | lose: keep record (unknown)
             next submit with a record → retry → gh.my_reviews → submit.match → match (clear) | no_match (post once)

History:  <leader>rb → git.blame_line → store.commit_prs_get | gh.commit_prs → choose_pr → peek
          :Review (default branch) → read last-look ref | pick recent merge → range log → group by PR → SinceLastLook target
          :Review done / D → git.update_ref(last-look, head, old)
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

Loom cannot verify a Lua owner (AD-9), so these rules are not declared as Loom invariants. Each has exactly one implementation, the owner. Every other entry point calls the owner. The named matrix spec, part of the normal suite, drives the rule through the owner and through every sibling, and fails if a sibling diverges. A Task that changes a sibling depends on the Task that builds the owner, and updates the matrix spec in the same Task.

| Rule | Owner | Siblings | Matrix spec |
|---|---|---|---|
| Git writes stay inside `refs/lookout/*` and `<common>/lookout/worktrees/`; no command touches the user's branches, index, stash or working tree (FR-070, NFR-011) | `lua/lookout/core/gitcmd.lua` | `lua/lookout/orchestrator/session.lua` (fetch, prune), `lua/lookout/orchestrator/checkouts.lua` (worktree add/remove), `lua/lookout/orchestrator/history.lua` (last-look update) | `tests/matrix/git_write_confinement_spec.lua` |
| Every line translation through local or head changes uses drift (FR-053, SC-001) | `lua/lookout/core/drift.lua` | `lua/lookout/core/mapping.lua` (overlay), `lua/lookout/core/anchor.lua` (drafts, notes), `lua/lookout/core/drafts.lua` (relocate_all), `lua/lookout/orchestrator/review.lua` (gF, branch-review viewed marks) | `tests/matrix/drift_translation_spec.lua` |
| Approve and Request changes are impossible on one's own, merged or closed PRs (FR-055, NFR-013) | `lua/lookout/core/submit.lua` (`allowed_events`) | `lua/lookout/shell/submit_view.lua` (offered options), `lua/lookout/orchestrator/comments.lua` (refuses a disallowed event at confirm) | `tests/matrix/submit_events_spec.lua` |
| Persisted writes go through lock, merge, tmp and rename (FR-101, NFR-020, NFR-023) | `lua/lookout/shell/store.lua` | `lua/lookout/orchestrator/review.lua` (viewed, reviewed head), `lua/lookout/orchestrator/comments.lua` (drafts, refused replies, submission), `lua/lookout/orchestrator/history.lua` (notes, commit-prs cache) | `tests/matrix/store_writes_spec.lua` |
| Work for a left buffer or a closed review is discarded, never drawn (NFR-006, AS-020) | `lua/lookout/async.lua` (`Generations`) | `lua/lookout/orchestrator/overlay.lua`, `lua/lookout/orchestrator/review.lua` (inline re-render on edits) | `tests/matrix/stale_work_spec.lua` |

---

## Contracts

All acceptance specs are Lua specs run by `tests/run.lua`. Every testcase name starts with the Requirement id it decides and a colon (`it("AS-001: …")`). Production modules are `require`d inside each `it` body, never at file top level, so a module that does not exist yet fails the testcase instead of breaking collection (a RED freeze refuses collection errors). Each contract's `---@meta` types file holds the ADTs its slice shares across modules, declared once (frozen ADTs). Implementation files reference these annotation names and never redeclare them. No Export bindings and no Runtime seams are declared (AD-9).

Acceptance lines may anchor only FR and AS ids. The NFR and SC criteria each contract also decides are named in its testcases' descriptions next to the FR or AS anchor, never as an anchor. Their coverage is:

| Contract | Also decides |
|---|---|
| CT-1 | SC-001 (the four mapping and relocation laws) |
| CT-2 | NFR-003, NFR-004, NFR-006, SC-006, SC-007 |
| CT-7 | NFR-013, NFR-021, SC-003, SC-005 |
| CT-8 | NFR-020, NFR-023, SC-004 |
| CT-10 | NFR-001, NFR-010, NFR-011, NFR-022, SC-002, SC-008 |
| CT-12 | NFR-012 |
| benchmark (`tests/bench/run.lua`, measured) | NFR-002, NFR-005, SC-009 |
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
- `tests/acceptance/overlay_spec.lua` — AS-001, AS-002, AS-003, AS-004, AS-005, AS-006, AS-007, AS-008, AS-009, AS-010, AS-015, AS-016, AS-018, AS-019, AS-020, FR-001, FR-003, FR-004, FR-005, FR-006, FR-007, FR-008, FR-009, FR-010, FR-012, FR-072, FR-074, FR-103
**Entry point:** `lua/lookout/orchestrator/overlay.lua`
**Statement:** The tests drive the Session and the Overlay orchestrator through `tests/acceptance/support/overlay_world.lua`, a fake GitPort, GhPort and view port. What the view port receives must match the spec:
- marks per line, with kind and style
- one label per PR region, with `+N`
- the current branch's PR excluded
- drafts dimmer, or absent when excluded
- renamed files mapped
- labels toggleable without touching signs
- the status string `⎇ N PRs`, with `· stale Nm` after a failure

Also decided here:
- N ≥ 2 refresh triggers start exactly one refresh.
- An entry-triggered refresh is skipped inside the TTL.
- A failed refresh keeps the last good marks and notifies once per kind.
- `object_missing` refetches once and then reports once, without affecting other PRs.
- Work for a left buffer is never drawn.
- Only PR heads whose OID changed are fetched, and refs of PRs no longer open are pruned.
- Above `max_prs`, the most recently updated PRs are kept, without a notification.

### CT-3: Overlay navigation, peek and picker

**Types file:** none
**No types reason:** The slice consumes CT-2's Overlay, PrSummary and Peek types.
**Acceptance tests:**
- `tests/acceptance/overlay_view_spec.lua` — AS-011, AS-012, AS-013, AS-014, FR-011
**Entry point:** `lua/lookout/shell/overlay_view.lua`
**Statement:** With real buffers and extmarks:
- `]p` and `[p` visit the PR-touched regions in file order and in reverse.
- The peek float has the title `#<n> <title> · <author> · <age>` and shows the PR's hunk diffed against the current lines.
- `<Tab>`/`<S-Tab>` cycle the PRs on a line. `y` copies the PR URL, `o` requests a review at that file and line, and `q`/`<Esc>` close the float.
- The picker lists the touching PRs with title, author, updated time and +/− counts, with a hunk preview, through the native backend when telescope is absent.

### CT-4: Review targets and repository choice

**Types file:** `lua/lookout/types/target.lua`
**Acceptance tests:**
- `tests/acceptance/target_spec.lua` — AS-023, FR-020, FR-021, FR-022, FR-023, FR-024, FR-076
**Entry point:** `lua/lookout/core/target.lua`
**Statement:** `parse` behaves as follows:
- It accepts exactly: a number, `#number`, a PR URL of the session's repository, a commit SHA, `since [<rev>]`, `pick`, `worktree`, `refresh`, `close` and `done`.
- Anything else becomes `invalid`, with one usage line that lists every form.

The rest of the behavior decided here:
- **Default target.** `choose_default` picks: the branch's open PR, then the catch-up on the default branch, then the branch review.
- **PR state.** `classify` maps a PR's GitHub state to open_pr, merged_pr or closed_pr.
- **Pick order.** `pick_order` puts review-requested PRs first, then the viewer's own, then the rest.
- **Repository choice.** It chooses the fork parent's remote when one exists, otherwise `origin`, and a per-repository override wins.

### CT-5: Review tab

**Types file:** `lua/lookout/types/review.lua`
**Acceptance tests:**
- `tests/acceptance/review_panel_spec.lua` — AS-024, AS-025, FR-031, FR-032, FR-033
- `tests/acceptance/review_tab_spec.lua` — AS-021, AS-022, AS-026, AS-027, AS-028, AS-029, AS-030, AS-031, AS-032, AS-033, AS-034, AS-035, AS-036, AS-037, FR-030, FR-034, FR-035, FR-036, FR-037, FR-038, FR-039, FR-040
**Statement:** The review tab renders and behaves as the spec says, decided in two layers.
- **Pure panel and inline rendering (golden tests):**
  - The header and every section are present. Optional lines appear only when they apply. Every line has an action. Generated files collapse into one line.
  - Deleted lines are virtual and do not shift line numbers. Added lines and changed words are highlighted. Unchanged runs longer than 3 lines of context fold.
- **End to end in a temp repo with the fake gh:**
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
**Statement:** The tests drive the Comments orchestrator through `tests/acceptance/support/comments_world.lua`, plus real buffers for signs, `K` and the composer.
- **Threads:**
  - Signs tell open, resolved and pending apart, and `]t`/`[t` move between them.
  - `K` peeks the thread on the line, or falls back to LSP hover.
  - The thread view posts a reply at once, and `<C-r>` toggles resolved.
  - A refused reply or resolve shows GitHub's reason once. The reply text is kept and persisted, and the thread shows GitHub's actual resolved state.
- **Drafts:**
  - `c`, `S` and `C` open the composer, titled `path:range (side)` with up to 5 code lines. `S` is prefilled with the selected lines.
  - Save keeps the draft, `:q!` discards it, and commenting on the same range resumes it.
  - On a head change, moved drafts follow their lines with `↷`, and drafts whose lines are gone become outdated with their original code quoted.

### CT-7: Submission exactly once

**Types file:** `lua/lookout/types/submit.lua`
**Acceptance tests:**
- `tests/acceptance/submit_spec.lua` — AS-047, AS-048, AS-049, AS-050, AS-051, AS-052, FR-054, FR-055, FR-056, FR-057, FR-102
**Entry point:** `lua/lookout/orchestrator/comments.lua`
**Statement:** A counting fake `submit_review` in `tests/acceptance/support/submit_world.lua` decides:
- **The submit view:**
  - It lists the drafts and offers Comment, Approve and Request changes.
  - On an own, merged or closed PR it offers Comment only, and no submission path can send another event.
  - Before confirmation it shows which drafts cannot go inline. They then appear in the body as `path:line` with quoted code.
- **Outcomes:**
  - A rejection posts nothing, keeps every draft and shows per-thread reasons.
  - A timeout, lost connection or restart leaves a record. The next submit reconciles first and posts zero or one time.
  - Success clears the drafts and the record, and the panel shows 0 pending.
- **Totals.** Across every sequence of rejected, timed-out, lost and retried submissions: 0 duplicates, 0 lost drafts.

### CT-8: Persistent review state

**Types file:** `lua/lookout/types/store.lua`
**Acceptance tests:**
- `tests/acceptance/store_spec.lua` — AS-044, FR-100, FR-101
**Entry point:** `lua/lookout/shell/store.lua`
**Statement:** The tests cover persistence, interruption and concurrency:
- **Persistence.** Drafts, viewed marks, notes, refused replies, submission records and reviewed heads survive a restart and are visible from a second worktree of the same repository.
- **Interrupted writes.** A write killed at any step (lock, tmp written, before rename) leaves the old or the new document readable, never a mix.
- **Concurrency.** Two sessions saving different items of one review at once keep both. When both edit the same draft, the later save wins and the other session gets exactly one message. Neither session waits longer than the lock window.
- **Schema.** A newer schema opens read-only.

### CT-9: Merged code, catch-up, interdiff and branch review

**Types file:** `lua/lookout/types/history.lua`
**Acceptance tests:**
- `tests/acceptance/history_spec.lua` — AS-053, AS-054, AS-055, AS-056, AS-057, AS-058, AS-059, AS-060, AS-061, AS-062, AS-063, AS-064, AS-065, AS-066, AS-067, AS-068, AS-069, FR-058, FR-060, FR-061, FR-062, FR-063, FR-064, FR-104, FR-107
**Statement:** In a temp repo with the fake gh:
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
- **Interdiff:**
  - It shows `↻ N commits since your last look`.
  - `i` shows only the changes between the last-reviewed head and the current head, limited to the PR's files.
  - A rebase is named in the header.
- **Branch review:**
  - It covers merge-base..working state, unsaved edits included.
  - Its viewed marks and notes relocate under FR-053's rules.

### CT-10: Safety, errors and timeouts

**Types file:** `lua/lookout/types/errors.lua`
**Acceptance tests:**
- `tests/acceptance/safety_spec.lua` — FR-070, FR-071, FR-150
**Statement:** lookout never touches user git state, every failure is one line from the closed set, and no call blocks or hangs.
- **Repository state is untouched.** Comparing branches, tags, the index, the stash and the working tree before and after shows no change across a scenario set covering refresh, review open, worktree, catch-up done and submit. lookout writes only `refs/lookout/*`, its state directory and its private worktrees.
- **Error kinds.** Every error kind (13; see AD-7) has exactly one human line. Each kind is triggered by a fake or a temp repo, and its line asserted.
- **Non-blocking.** Every git and gh call returns control before the process exits.
- **Timeouts.** A fake process that outlives its timeout fails with its kind: gh 30 s, fetch 120 s and git 10 s, all configurable and scaled down in tests. A submission past 60 s becomes `submit_unknown`.
- **Credentials.** No argv, log entry or state file holds a credential, and lookout never prompts for one.

### CT-11: Setup, health and quiet degradation

**Types file:** none
**No types reason:** The slice consumes CT-2's IndexState and CT-10's error set; setup and health share no new ADT.
**Acceptance tests:**
- `tests/acceptance/setup_health_spec.lua` — AS-017, AS-077, AS-078, FR-073, FR-075, FR-106, FR-155
**Entry point:** `lua/lookout/health.lua`
**Statement:** Missing prerequisites switch the overlay off quietly and the health check explains every gap.
- **Quiet off-switch.** Without `gh`, or without a GitHub remote, the overlay is off for that repository with no notification.
- **The health report names:**
  - the `gh` installation and its auth
  - the repository in use
  - the Neovim and git versions
  - the relay and fugitive state
  - `showing 200 of 340 open PRs` when the limit hides some
  - every private checkout kept because it is dirty
- **Keys.** Every key can be remapped or disabled with `false`.
- **Private checkouts of closed PRs.** A clean one is removed on the next refresh; a dirty one is kept.

### CT-12: relay and fugitive integrations

**Types file:** none
**No types reason:** Items are relay's published relay.Item shape; the review context comes from CT-5's Review and CT-4's ReviewTarget.
**Acceptance tests:**
- `tests/acceptance/integrations_spec.lua` — AS-070, AS-071, AS-072, AS-073, AS-074, AS-075, AS-076, FR-151, FR-152, FR-153, FR-154
**Statement:** relay is loaded from a pinned checkout in `tests/deps`, with its transport replaced by a capturing fake.
- **Real files.** relay's own keys in a checked-out review file send a ref plus a context line: PR number, title, author, base, head, and the `git diff` command.
- **Object buffers.** They send a text item with origin `#<n>:<path>:<range> (head <sha>)` and a fenced diff hunk.
- **Threads.** A thread arrives with every comment introduced by `Written by @<author> on GitHub, not by me:`.
- **No new keys, no agent-written comments.** lookout adds no key of its own and never drafts or posts agent text.
- **Without relay,** everything else works with no relay error.
- **With fugitive loaded:**
  - Object buffers work with `:Gdiffsplit` and `:GBrowse` (their names resolve through fugitive).
  - `<leader>rb` in a `fugitiveblame` buffer answers as in CT-9.
- **Without fugitive,** every feature works.

---

## Implementation Phases

Contract Tasks (CT-1 to CT-12) and the LC-1 machine Task go in the earliest Wave, as decompose schedules them. Every Task completing a covered Requirement depends on its contract Task.

### Phase 1: Foundation (no dependencies)

- Build `core/result.lua` against the CT-10 error set, with `describe` and `is_quiet`.
- Build `async.lua`: run, await (exactly-once guard), all, Generations.
- Build the parsers in `core/path.lua` (`RepoPath`, `Sha`, `RefName`, `PrNumber`) and `core/text.lua`.
- Build `core/config.lua`: defaults, parsing, every key remappable or `false`, timeouts, the repos override.
- Build `core/repo.lua`: remote parsing, repository choice, repo and target keys.
- Build `core/gitcmd.lua`: the closed op set and the write-confinement constructor invariant. Start `tests/matrix/git_write_confinement_spec.lua` with the owner row.
- Build `core/gh_query.lua`: read queries and argv, with variables only.
- Build `core/log.lua`, `core/notice.lua` and `tests/core/purity_spec.lua`.
- Build `shell/process.lua`: absolute executables, env hardening, timeout, output cap, exactly-once answer, log append.
- Build the LC-1 machine in `core/submit_machine.lua`, with property tests proving that no undeclared transition is accepted.
- Add `.github/workflows/test.yml`, mirroring relay's matrix with two seeds.
- **Files:** `lua/lookout/core/result.lua`, `lua/lookout/async.lua`, `lua/lookout/core/path.lua`, `lua/lookout/core/text.lua`, `lua/lookout/core/config.lua`, `lua/lookout/core/repo.lua`, `lua/lookout/core/gitcmd.lua`, `lua/lookout/core/gh_query.lua`, `lua/lookout/core/log.lua`, `lua/lookout/core/notice.lua`, `lua/lookout/core/submit_machine.lua`, `lua/lookout/shell/process.lua`, `.github/workflows/test.yml`, `tests/core/result_spec.lua`, `tests/async_spec.lua`, `tests/core/path_spec.lua`, `tests/core/text_spec.lua`, `tests/core/config_spec.lua`, `tests/core/repo_spec.lua`, `tests/core/gitcmd_spec.lua`, `tests/core/gh_query_spec.lua`, `tests/core/log_spec.lua`, `tests/core/notice_spec.lua`, `tests/core/submit_machine_spec.lua`, `tests/core/purity_spec.lua`, `tests/shell/process_spec.lua`, `tests/matrix/git_write_confinement_spec.lua`

### Phase 2: Pure domain core (depends on Phase 1)

- Build `core/hunks.lua`, with goldens for renames, binary files, no newline at EOF and CRLF.
- Build `core/drift.lua`: compute, translate, compose, identity, and the 0.10 fallback.
- Build `core/mapping.lua` and `core/anchor.lua` on drift. Create `tests/matrix/drift_translation_spec.lua` with the owner, mapping and anchor rows.
- Build `core/overlay.lua`: marks, one label per region, `+N`, status.
- Build `core/gh_parse.lua`: index (cap plus most recent), PR detail, threads, reviews, commit→pulls, rate limit and auth errors, from recorded fixtures.
- Build `core/target.lua`: parse, choose_default, classify, pick_order.
- Build `core/generated.lua`.
- Build `core/store_merge.lua`: merge, lost, tombstone GC, with properties.
- **Files:** `lua/lookout/core/hunks.lua`, `lua/lookout/core/drift.lua`, `lua/lookout/core/mapping.lua`, `lua/lookout/core/anchor.lua`, `lua/lookout/core/overlay.lua`, `lua/lookout/core/gh_parse.lua`, `lua/lookout/core/target.lua`, `lua/lookout/core/generated.lua`, `lua/lookout/core/store_merge.lua`, `tests/core/hunks_spec.lua`, `tests/core/drift_spec.lua`, `tests/core/mapping_spec.lua`, `tests/core/anchor_spec.lua`, `tests/core/overlay_spec.lua`, `tests/core/gh_parse_spec.lua`, `tests/core/target_spec.lua`, `tests/core/generated_spec.lua`, `tests/core/store_merge_spec.lua`, `tests/fixtures/gh/`, `tests/matrix/drift_translation_spec.lua`

### Phase 3: Adapters and Session (depends on Phases 1 and 2)

- Build `shell/git.lua`, which implements GitPort over gitcmd and process, with `object_missing` classification. Test it in temp repos with a bare origin carrying `refs/pull/N/head`.
- Build `shell/gh.lua`, which implements GhPort over gh_query and gh_parse, classifying `gh_missing`, `gh_unauthenticated`, `rate_limited` and `fetch_failed`. Test it against the fake gh.
- Build `shell/store.lua`: lock, read, merge, tmp+fsync+rename, `claim_submission`, the commit-prs cache, schema handling. Create `tests/matrix/store_writes_spec.lua` with the owner row.
- Build `shell/buffers.lua`: snapshot and debounce.
- Build `orchestrator/session.lua`, the per-repo Session:
  - repository facts and choice
  - single-flight refresh, the TTL and the rate gate
  - changed-head fetch and pruning of unpinned refs
  - the hunk cache and the `refreshed` event
  - one refetch on `object_missing`
  - one notice per kind
  - Add the Session row to `tests/matrix/git_write_confinement_spec.lua`.
- **Files:** `lua/lookout/shell/git.lua`, `lua/lookout/shell/gh.lua`, `lua/lookout/shell/store.lua`, `lua/lookout/shell/buffers.lua`, `lua/lookout/orchestrator/session.lua`, `tests/shell/git_spec.lua`, `tests/shell/gh_spec.lua`, `tests/shell/store_spec.lua`, `tests/shell/buffers_spec.lua`, `tests/orchestrator/session_spec.lua`, `tests/matrix/store_writes_spec.lua`, `tests/matrix/git_write_confinement_spec.lua`

### Phase 4: Overlay end to end (P1) (depends on Phase 3)

- Build `orchestrator/overlay.lua`:
  - buffer enter, change and leave, with Generations per bufnr
  - excluding the current branch's PR
  - draft filtering
  - renamed paths
  - peek and picker models
  - status
  - Create `tests/matrix/stale_work_spec.lua` with the owner and overlay rows.
- Build `shell/overlay_view.lua` (signs, virt text, `]p`/`[p`, toggle) and `shell/peek.lua` (float, keys).
- Build `shell/picker.lua` and `shell/picker_telescope.lua`.
- Build `shell/log_view.lua`.
- Build `health.lua` with the P1 checks.
- Build `init.lua`:
  - setup, the Session registry by common dir
  - autocmds (FocusGained, BufEnter, TextChanged/TextChangedI debounced, BufLeave)
  - overlay keymaps
  - `:Review refresh`, `:Lookout log`
  - `overlay_status`
- Build the benchmark harness `tests/bench/run.lua`.
- **Files:** `lua/lookout/orchestrator/overlay.lua`, `lua/lookout/shell/overlay_view.lua`, `lua/lookout/shell/peek.lua`, `lua/lookout/shell/picker.lua`, `lua/lookout/shell/picker_telescope.lua`, `lua/lookout/shell/log_view.lua`, `lua/lookout/health.lua`, `lua/lookout/init.lua`, `tests/orchestrator/overlay_spec.lua`, `tests/shell/overlay_view_spec.lua`, `tests/shell/peek_spec.lua`, `tests/shell/picker_spec.lua`, `tests/health_spec.lua`, `tests/init_spec.lua`, `tests/bench/run.lua`, `tests/matrix/stale_work_spec.lua`

### Phase 5: Review tab, read-only (P1) (depends on Phase 4)

- Build `core/inline.lua`, `core/review.lua` and `core/panel.lua` (goldens).
- Build `orchestrator/review.lua`:
  - `:Review` dispatch: default, number, `#n`, URL, sha, pick, close
  - target resolution, with base and head fetched by OID and pinned
  - files with generated flags
  - viewed state by blob, and the reviewed head
  - narrow and widen
  - layout toggle
  - `gF` through drift
  - checked out vs snapshot, divergence counts
  - status
  - Add the review rows to the drift, store-writes and stale-work matrix specs.
- Build `orchestrator/checkouts.lua`:
  - `:Review worktree` (create, reopen as checked out, failure leaves the snapshot usable)
  - removing clean checkouts of closed PRs on refresh, keeping dirty ones
  - Add its row to the git-write-confinement matrix spec.
- Build `shell/tab.lua`, `shell/file_pane.lua` (inline extmarks and virt_lines; split with cursor and fold carry) and `shell/object_buf.lua` (`lookout://` names, modeline off).
- Wire `:Review` and the review keymaps in `init.lua`. Add the kept dirty checkouts to `health.lua`.
- **Files:** `lua/lookout/core/inline.lua`, `lua/lookout/core/review.lua`, `lua/lookout/core/panel.lua`, `lua/lookout/orchestrator/review.lua`, `lua/lookout/orchestrator/checkouts.lua`, `lua/lookout/shell/tab.lua`, `lua/lookout/shell/file_pane.lua`, `lua/lookout/shell/object_buf.lua`, `lua/lookout/init.lua`, `lua/lookout/health.lua`, `tests/core/inline_spec.lua`, `tests/core/review_spec.lua`, `tests/core/panel_spec.lua`, `tests/orchestrator/review_spec.lua`, `tests/orchestrator/checkouts_spec.lua`, `tests/shell/tab_spec.lua`, `tests/shell/file_pane_spec.lua`, `tests/shell/object_buf_spec.lua`, `tests/matrix/drift_translation_spec.lua`, `tests/matrix/store_writes_spec.lua`, `tests/matrix/stale_work_spec.lua`, `tests/matrix/git_write_confinement_spec.lua`

### Phase 6: GitHub threads, drafts and submission (P2) (depends on Phase 5)

- Build `core/drafts.lua` (with its row in the drift matrix spec), `core/threads.lua` and `core/gh_mutation.lua`.
- Build `core/submit.lua`:
  - `allowed_events`
  - placeable lines from `-U3` hunks
  - the plan, with body-bound drafts quoted
  - fingerprint, match, decide
  - Create `tests/matrix/submit_events_spec.lua` with the owner row.
- Build `orchestrator/comments.lua`:
  - composer flow and drafts with anchors
  - relocation on head change
  - threads: read, reply, resolve, refused replies persisted
  - submit through LC-1 with `claim_submission` and reconciliation
  - local notes
  - Add its rows to the submit-events and store-writes matrix specs.
- Build `shell/thread_view.lua` (`K` with LSP-hover fallback), `shell/composer.lua` and `shell/submit_view.lua` (its row in the submit-events matrix spec).
- Extend `core/panel.lua` (Threads, Pending and Outdated sections, `↷`) and `shell/file_pane.lua` (signs, `]t`/`[t`).
- Wire `c`, `S`, `C`, `s` and `K` in `init.lua`.
- **Files:** `lua/lookout/core/drafts.lua`, `lua/lookout/core/threads.lua`, `lua/lookout/core/submit.lua`, `lua/lookout/core/gh_mutation.lua`, `lua/lookout/orchestrator/comments.lua`, `lua/lookout/shell/thread_view.lua`, `lua/lookout/shell/composer.lua`, `lua/lookout/shell/submit_view.lua`, `lua/lookout/core/panel.lua`, `lua/lookout/shell/file_pane.lua`, `lua/lookout/init.lua`, `tests/core/drafts_spec.lua`, `tests/core/threads_spec.lua`, `tests/core/submit_spec.lua`, `tests/core/gh_mutation_spec.lua`, `tests/orchestrator/comments_spec.lua`, `tests/shell/thread_view_spec.lua`, `tests/shell/composer_spec.lua`, `tests/shell/submit_view_spec.lua`, `tests/matrix/submit_events_spec.lua`, `tests/matrix/drift_translation_spec.lua`, `tests/matrix/store_writes_spec.lua`

### Phase 7: Merged code and history (P2) (depends on Phase 6)

- Build `core/history.lua` and `core/notes.lua`.
- Build `orchestrator/history.lua`:
  - blame→PR, cached forever
  - since-last-look: first-use pick of recent merges, done with a compare-and-swap `update-ref`
  - the interdiff source, with rebase detection
  - Add its rows to the git-write-confinement and store-writes matrix specs.
- Extend `orchestrator/review.lua` with the MergedPR, ClosedPR, Commit, SinceLastLook and Branch targets:
  - Branch covers the working state, unsaved buffers included, with viewed and note relocation on edits.
  - Add the interdiff view, the `↻` line and notes keyed by target.
- Extend `core/panel.lua` (merged and closed headers, commit header, catch-up sections, rebased header) and `shell/peek.lua` (the blame answer).
- Wire `:Review since/done`, `D`, `i`, `<leader>rb` and `y` in `init.lua`.
- **Files:** `lua/lookout/core/history.lua`, `lua/lookout/core/notes.lua`, `lua/lookout/orchestrator/history.lua`, `lua/lookout/orchestrator/review.lua`, `lua/lookout/core/panel.lua`, `lua/lookout/shell/peek.lua`, `lua/lookout/init.lua`, `tests/core/history_spec.lua`, `tests/core/notes_spec.lua`, `tests/orchestrator/history_spec.lua`, `tests/orchestrator/review_spec.lua`, `tests/core/panel_spec.lua`, `tests/matrix/git_write_confinement_spec.lua`, `tests/matrix/store_writes_spec.lua`

### Phase 8: Integrations, documentation and CI (P3) (depends on Phase 7)

- Build `core/relay_item.lua`: ref plus context, object text with the fenced diff, attributed thread quotes.
- Build `shell/relay.lua`: buffer-local shadows of relay's own keys, per AD-10.
- Build `shell/fugitive.lua`: object-buffer names, the `fugitiveblame` `<leader>rb` hook.
- Add integration details to `health.lua` and integration wiring to `init.lua`.
- Extend `.github/workflows/test.yml` with pinned fugitive and relay checkouts in `tests/deps`, plus a benchmark job.
- Write `README.md` and `doc/lookout.txt`, including the AD-10 limits and the statusline and tabline snippets.
- **Files:** `lua/lookout/core/relay_item.lua`, `lua/lookout/shell/relay.lua`, `lua/lookout/shell/fugitive.lua`, `lua/lookout/health.lua`, `lua/lookout/init.lua`, `.github/workflows/test.yml`, `README.md`, `doc/lookout.txt`, `tests/core/relay_item_spec.lua`, `tests/shell/relay_spec.lua`, `tests/shell/fugitive_spec.lua`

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
| gitcmd, gh_query, gh_mutation | argv goldens per op; `--` placement; refusal outside refs/lookout and worktrees | — | no generated argv element from parsed input starts with `-` |
| process | — | fake executables: timeout per kind, output cap, env set, absolute path, single answer, non-blocking | — |
| hunks, drift, mapping, anchor | goldens (renames, binary, no-EOL, CRLF); clamp cases | — | SC-001 laws: identity → exact, bounds and order, untouched → exact, composition of relocation |
| overlay core, notice, log | label per region, `+N`, styles, status strings, staleness minutes; once per kind; ring eviction | — | marks never outside the buffer; one label per PR region |
| gh_parse, target, generated | recorded fixtures: index pages, cap, PR states, threads, reviews, rate limit, auth errors; every `:Review` form and `invalid`; default target; pick order; lockfile defaults | — | parse never throws on fuzzed JSON shapes |
| store_merge, store | merge cases; lost detection; tombstone GC | temp dirs: concurrent sessions (two coroutines plus a second Neovim process), kill between steps, newer schema read-only, lock staleness | disjoint edits commute; no item lost; same item: later save wins |
| Session | fakes: single-flight joins, TTL, rate gate, stale keeps index, changed-head fetch only, prune unpinned, object_missing refetch once, off for gh_missing/no remote | temp repo with a bare origin and refs/pull/N/head, fake gh | — |
| Overlay orchestrator and views | fakes: exclusion, drafts, renames, generation discard | real buffers: extmarks, `]p`/`[p`, peek keys, picker native and telescope (pinned in tests/deps) | — |
| Review core, panel, inline | viewed status by blob, next unviewed, narrow; panel and inline goldens | — | inline never changes the head line count; every panel line has an action |
| Review orchestrator, checkouts, tab, panes | fakes: dispatch, targets, divergence, gF through drift | temp repo: tab isolation, snapshot read-only, checked-out editable, worktree create/fail/cleanup, split toggle | — |
| Drafts, threads, submit, LC-1, comments | relocation outcomes; plan split; allowed events; match | counting fake gh: rejected, timeout, lost, restart, concurrent sessions | machine: no undeclared transition accepted; submit: no draft lost and none posted twice over random sequences |
| History, notes | blame parsing, fugitive line parsing, PR choice, grouping, rebase | temp repo: last-look ref CAS, recent merges, branch review with unsaved edits | — |
| relay_item, relay, fugitive | item goldens, attribution | pinned relay with a capturing transport; pinned fugitive buffers | quoted text never breaks out of its fence |
| Owned rules | — | `tests/matrix/*_spec.lua` drive owner and siblings | — |
| Performance | — | `tests/bench/run.lua`: SC-009 p95 targets, run in a CI job (measured, not a contract) | — |

---

## Security & NFR Notes

- **Security:** AD-8 applies throughout. Trust boundaries:
  - **GitHub data.** PR metadata, paths, bodies and threads are parsed into typed values at `core/gh_parse.lua`, the anti-corruption layer.
  - **`:Review` arguments.** Parsed at `core/target.lua`.
  - **Process execution.** Only `shell/process.lua` runs processes, and only `core/gitcmd.lua` and `core/gh_query.lua`/`gh_mutation.lua` build argv.
  - **The filesystem.** Only `shell/store.lua` writes it, and only `orchestrator/checkouts.lua` creates or removes worktrees.
  - **Text to agents.** It leaves only through `core/relay_item.lua`.
  - **Credentials.** No credentials are handled; `gh` owns auth (FR-150, NFR-010).
  - **Modelines.** Untrusted content is shown with `modeline=false`. Real files in private worktrees follow the user's own modeline setting, like any checkout, and `doc/lookout.txt` notes this.
- **Performance** (NFR-002, NFR-005, SC-009; p95, network excluded):
  - **Caching.** Hunks are cached per `(HEAD, pr head, path)` and base lines per blob.
  - **Remap on edit.** Only drift is recomputed: one histogram diff per merge-base group, about 1 ms per 2,000 lines.
  - **Parallelism.** Hunk loads for the touching PRs run in parallel through `async.all`.
  - **Refresh.** It parses 200 PRs from at most 2 pages, and file lists are capped per PR by GraphQL `first: 100`. A PR with more files is marked `files_truncated` and its overlay uses `git diff --name-only` after fetch.
  - **Review tab.** The panel renders before any file diff is computed.
  - **Benchmark.** `tests/bench/run.lua` measures the targets.
- **Reliability:** AD-4 (atomic, merged writes), AD-5 and LC-1 (exactly-once submission), AD-13 (no blind retries), NFR-022 timeouts in `shell/process.lua`.
- **Neovim 0.10:**
  - `vim.text.diff` falls back to `vim.diff`.
  - `vim.system`, `vim.uv` and `vim.ui.open` all exist in 0.10.
  - CI covers 0.10.4.
- **git version.** `git check-attr --source` needs git 2.40 or later. The health check reports the git version, and below 2.40 generated-file detection falls back to lockfile defaults with one health warning.

---

## Prerequisites (operator, before Task population; not decomposed)

Per AD-9, the orchestrator commits this harness and installs the manifest after the plan is approved and before Task population. These files are not part of any Task.

```
tests/run.lua                 — relay's runner plus: positional file arguments (default: every tests/**/*_spec.lua except tests/deps),
                                `--filter <text>`, `--junit <path>` writing one <testsuite> per spec file
                                (name and file = repo-relative spec path) and one <testcase classname=<spec path> file=<spec path>
                                name=<the it() name>> per case, <failure> with the message on failure, and a "(load)" testcase
                                with <error> when a spec file fails to load; seeds from LOOKOUT_SEED (default 20261211); exit 1 on any failure
scripts/loom-test.ts          — bun script: `bun scripts/loom-test.ts --junit <path> [files...]` → spawns
                                `nvim --headless -l tests/run.lua --junit <abs path> <files...>` from the repo root, inherits stdio,
                                exits with nvim's code; resolves files relative to the repo root
tests/support/repo.lua        — temp repository builder: working repo + bare "origin" with refs/pull/N/head, helpers to commit,
                                branch, push PR heads; state_snapshot(repo) (refs outside refs/lookout, index checksum, stash list,
                                `git status --porcelain=v2`) and assert_unchanged(before, after) for SC-002
tests/support/bin/gh          — fake gh: executable `#!/usr/bin/env -S nvim -l` script; reads the scenario JSON named by
                                LOOKOUT_FAKE_GH (responses keyed by GraphQL operationName or REST path, each a queue of
                                {stdout | stdout_file, stderr, exit, delay_ms}); appends every call (argv + stdin) as JSON lines
                                to LOOKOUT_FAKE_GH_LOG
tests/support/gh.lua          — helpers: write a scenario, point config at tests/support/bin/gh, read the call log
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
      "timeoutMs": 900000,
      "report": { "kind": "required-file", "path": ".loom/completion-reports/suite.junit.xml" }
    }
  ],
  "acceptanceRunner": {
    "executable": "bun",
    "args": ["scripts/loom-test.ts", "--junit", ".loom/completion-reports/acceptance.junit.xml", "{files}"],
    "cwd": ".",
    "timeoutMs": 60000,
    "report": { "kind": "required-file", "path": ".loom/completion-reports/acceptance.junit.xml" }
  },
  "affectedRunner": {
    "executable": "bun",
    "args": ["scripts/loom-test.ts", "--junit", ".loom/completion-reports/affected.junit.xml", "{files}"],
    "cwd": ".",
    "timeoutMs": 200000,
    "report": { "kind": "required-file", "path": ".loom/completion-reports/affected.junit.xml" }
  },
  "testFileSuffixes": ["_spec.lua"],
  "distillPass": "on",
  "taskMutationCheck": "off"
}
```

`taskMutationCheck` is off because Loom mutates only TypeScript, JavaScript and Java, so every lookout Task would print `not owed`. The affected runner runs exactly the files it is handed, like mocha: the Task's own spec files.

---

## Verification

1. Run the harness smoke test: `bun scripts/loom-test.ts --junit /tmp/x.xml tests/core/result_spec.lua` exits 0 and writes JUnit with per-file testcases.
2. Run the full suite: `nvim -l tests/run.lua` reports `N passed, 0 failed`. Run it again with `LOOKOUT_SEED=<other>`.
3. Run the benchmark: `nvim -l tests/bench/run.lua` meets SC-009 (50/300 ms buffer entry, 30 ms remap, 500 ms panel, 1 s first diff, 2 s index refresh).
4. Check CI: the 4-configuration matrix passes (SC-010).
5. Manual checks, where only a person can judge (SC-011):
   - the overlay colors for open, draft and mine
   - draft dimming
   - the visual look of the inline diff
   - in a real GitHub repository: the overlay, `:Review`, a draft, and a submit on a test PR
6. Dotfiles wiring is outside this repository, so it is an operator step. Add `roles/home-manager/core-apps/neovim/lua/plugins/lookout.lua` to `~/.dotfiles` (`"peterstorm/lookout.nvim"`, `dev = true`, `main = "lookout"`, `event = "VeryLazy"`, `opts = {}`), as is done for relay.
