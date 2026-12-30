# Plan: lookout.nvim — PR overlay and review tab

**Spec:** .claude/specs/2026-12-11-lookout-nvim/spec.md
**Created:** 2026-12-11

## Summary

lookout is a Neovim plugin in Lua: a passive, line-level overlay of the open GitHub PRs that touch the code being browsed, and a fugitive-style review tab for open, merged and closed PRs, single commits, "since last look" and branches without a PR, with GitHub threads, durable drafts and exactly-once submission.

The architecture is relay.nvim's functional core and imperative shell, cut by bounded context (approach A, picked at the gate):
- a pure `core/` holds every rule;
- four orchestrators (overlay, review, comments, history), each over a narrow Ports table, share one per-repository `Session` (PR index, single-flight refresh) and its `ObjectStore` (every git object read and fetch); per-context wiring modules connect them;
- each review tab keeps its review document in one `ReviewState`;
- async flows are coroutines over callback ports;
- state is one JSON file per review, merged item by item under a kernel lock;
- two lifecycles execute as typed reducers: submission (LC-1) and PR-index freshness (LC-2);
- every editor-facing acceptance contract runs through the production path (`setup`, Neovim's dispatchers, the event loop, real git, a stand-in `gh` on `PATH`), and each latency, timeout and non-blocking requirement is judged by a contract the building phase turns green (AD-16).

Interview answers: conform to relay, extending where needed; correctness and no lost work first; coroutine async; optional telescope with a native fallback; one file per review with a brief lock; strict security plus a security-expert pass (AD-8); ring-buffer log with `:Lookout log`; no automatic retry; harness bootstrapped before Task population; the submission lifecycle plus contracts; out of scope: persisted hunk cache, cross-repo scheduling, a forge abstraction, syntax-aware mapping. Later user decisions: 13 error kinds (spec amended, AD-7); the reviewed head recorded on review work (AD-20); `<leader>r` keys in editable files (AD-17).

---

## Architectural Decisions

### AD-1: Context-sliced orchestrators over a per-repository Session

**Choice:**
- **Orchestrators** `orchestrator/overlay.lua`, `review.lua`, `comments.lua`, `history.lua`, each over its own Ports table (6 to 8 fields: OverlayPorts 6, CommentsPorts 8, HistoryPorts 8, ReviewPorts 8, as declared in `lua/lookout/types/`).
- **Session** (`orchestrator/session.lua`), one per git common directory: repository facts, the PR index and LC-2, single-flight refresh, TTL and rate gate, the `refreshed` event. It builds the **ObjectStore** (`orchestrator/object_store.lua`, AD-23, `session:objects()`): every object read and fetch, recorded PR OIDs, pinning, ref pruning. **HunkCache** (`orchestrator/hunk_cache.lua`, one per Session) gives Overlay PR hunks per (HEAD, PR head, path) through `objects:reads`.
- **Review's collaborators** draw nothing and only Review calls them: `targets.lua`, `reviewed.lua`, `review_state.lua`, `checkouts.lua` (private worktrees), `branch_review.lua`, `interdiff.lua` (AD-20, AD-24, AD-25).
- **Communication.** Orchestrators share the Session and ObjectStore by reference and subscribe to `refreshed`; none `require`s another, and three published functions reach their callers injected (an acyclic module graph): `review:open(request, at?)` (peek's `o`); `review:on_open(fn)`, through which `comments.attach(handle)` gets each tab's `ReviewHandle` (Phase 6; no subscriber before); `history.catch_up(request, cb) -> ReviewTarget` (`TargetsPorts.catch_up`, Phase 7). Copying notes is Comments' own action.
- **Object reads** go only through `objects:reads(need)` (AD-22); every other module's ports carry a `LocalGitPort`.
- **Wiring.** `init.lua`'s `setup` parses config, builds the real ports and the per-repository registry, and calls each wiring module's `attach(deps)` (`lua/lookout/wiring/{overlay,review,comments,history,integrations}.lua`, one line each, added by the phase building it); a wiring module owns its context's commands, keymaps, autocmd handlers and User events. Handler order on shared autocmds is the pure `core/event_order.lua`, declared whole in Phase 4 (debounced `TextChanged`/`TextChangedI`: overlay, then review; `FocusGained`: session refresh, then review reload); init.lua runs each slot's handlers in order, skipping empty slots.

**Why:** Small orchestrators with small fakes test each policy (single-flight, staleness, generation discard, the submit machine) alone; slices match contracts; parallel Waves rarely share a file.

**Rejected:**
- One `app.lua` (design doc, relay): ~2000+ lines over ~30 ports, every fake world needs every port, Waves serialize on one file; all wiring in `init.lua` brings the same back.
- A reactive repo store with subscribed views: subscription plumbing, one state type coupling every feature, near the Elm style the interview declined.

### AD-2: Coroutine async over callback ports, with generation tokens

**Choice:**
- Ports stay callback-style; each answers its callback exactly once with a `lookout.Result`.
- `lua/lookout/async.lua`: `run(fn)`; `await(start)` (a second answer raises); `all(starts)` (order kept); `Generations` (`bump(key) -> lookout.Token`, a `fun(): boolean` true while that generation is current).
- After every await an orchestrator calls its token; work for a left or re-edited buffer or a closed review is dropped before drawing (NFR-006). A tab's token reaches its collaborators as a `lookout.Token` (`ReviewState`, `ReviewHandle.current`).
- Fast-event callbacks resume through `vim.schedule` inside `shell/process.lua`, never in the core.

**Why:** Refresh, open and submit chain 3 to 6 async steps; top-to-bottom code keeps critical ordering visible (record before mutation), and fakes stay as simple as relay's.

**Rejected:** Nested callbacks (4 to 6 deep; ordering bugs hide). Effects as data (most ceremony; declined at interview).

### AD-3: Conform to relay.nvim conventions, extended

**Choice:**
- relay's layout and idioms: `core/` pure, `shell/` I/O, plus `orchestrator/`; a `Result` with a closed error set and `describe`; `---@class`/`---@alias` LuaLS annotations; one `M` table per module.
- relay's dependency-free `tests/run.lua`, extended with file arguments, `--junit <path>` and `--filter`; helpers `describe/it/eq/truthy/await/property/fixture`, seed from `LOOKOUT_SEED`.
- relay's CI matrix: Linux on Neovim 0.10.4, stable, nightly; macOS stable.
- Optional plugins are detected, never required.

**Why:** The user owns both plugins; one idiom set; relay's runner proves the hermetic `nvim -l` model.

**Rejected:** Byte-compatible copies of relay's files (Loom needs JUnit and file arguments). busted or plenary (new dependency, second style).

### AD-4: One JSON file per review, a brief lock, item-level revision merge

**Choice:**
- **Location.** `<git-common-dir>/lookout/reviews/<repo-key>/<target-key>.json`, shared by every worktree (FR-100). `schema = 1`; a newer schema loads as `readonly{reason = "newer_schema"}` (AD-27) and saving answers `local_failed`.
- **Items.** Each section (`drafts`, `viewed`, `notes`, `refused`, `submissions`) is a table keyed by item id. An item is live `{rev, prev_rev, at, deleted = false, value}` or a tombstone `{rev, prev_rev, at, deleted = true}`, values typed per section (`Draft`, `Viewed`, `Note`, `RefusedReply`, `SubmissionRecord`). The key derives from the value (`review_doc.key_of`: `value.id`, or `value.path` for a viewed mark); `store_parse` drops a live item whose key disagrees. `rev` is a fresh random id per edit, made by the shell. The last-reviewed head is no item but the ref `refs/lookout/reviewed/<n>` (AD-20).
- **Parsed on every read** by `core/store_parse.lua` (AD-26). **One writer per tab:** only `orchestrator/review_state.lua` calls `load`, `save`, `claim_submission`, `settle_submission` for review documents; changes are `DocChange`s applied by pure `core/review_doc.apply` (AD-24).
- **The lock.** `<file>.lock` held with kernel `flock(fd, LOCK_EX | LOCK_NB)` through LuaJIT `ffi` on the `vim.uv.fs_open` descriptor, retried every 20 ms for up to 2 s, then `local_failed{op = "lock"}`. The kernel releases it when the descriptor closes or the process dies (SIGKILL included): no stale lock exists or is broken, and the lock file is never deleted (two waiters could lock two files). Without `ffi`, writes answer `local_failed{op = "lock", detail = "this Neovim has no LuaJIT ffi"}` and the health check says so; there is no non-atomic fallback.
- **Save:** lock; re-read and parse; pure `core/store_merge.merge(base, mine, theirs)`; write `<file>.<pid>.<rand>.tmp`, fsync, rename, fsync the directory (best effort); close the descriptor.
- **Merge, per item id:** only theirs changed → theirs; only mine → mine; both → mine (the later save), recording `prev_rev`. Tombstones merge like edits; those older than 30 days are dropped on save.
- **Lost-edit notice (NFR-023).** `store_merge.lost(my_saved_revs, theirs)` names items another session replaced over this session's last write. `shell/store.lua` keeps `my_saved_revs` and the reported set per review key and runs `lost` on (1) every `load`, (2) every `save`'s re-read under the lock, (3) a re-read of every open review on `FocusGained` and `R` (`ReviewState:reload`). Each replaced item is reported once per session through `on_lost` (`notify.line`, lines from `describe_lost`); its saved rev becomes the winner's, and the reload fans the winning document out.
- **Commit-to-PR cache** `commit-prs/<repo-key>.json` (FR-104): same primitives, union merge (values are immutable).
- **Refs** `refs/lookout/last-look/<branch>` and `refs/lookout/reviewed/<n>` move by compare-and-swap `update-ref`; they live in the common directory, shared by worktrees.

**Why:** The lock is held for milliseconds; read-merge-write under it removes the check-then-write race; revision ids decide "edited by both" exactly; `rename` gives NFR-020's old-or-new guarantee.

**Rejected:** A file per item (listings, more fsyncs); one file per repository (all saves contend). Last-writer-wins (violates NFR-023). An `O_CREAT|O_EXCL` lock file broken when old: two waiters can both judge it stale and both hold it, and any filesystem-only break (rename aside, re-check) keeps that window.

### AD-5: Exactly-once submission: a compare-and-swap claim before the effect, reconciliation by query

**Choice:**
- **Plan.** `core/submit.lua` splits drafts into inline and body (FR-056), owns the permitted events (FR-055, NFR-013: `allowed_events(target, viewer)` alone constructs a `PermittedEvent`, which the submit view offers, Comments passes on, `plan` and `gh_mutation` require) and a canonical fingerprint (login, PR, commit, event, body, inline threads sorted by draft id).
- **Record.** A `SubmissionRecord` (fresh id, login, PR, commit, event, body, inline count, `draft_revs` = each sent draft's id → the rev the plan read, fingerprint, `started_at`, `settle_until`) is written once, by a claim, and removed only by a settle or a replacing claim. `settle_until = started_at + ceil(submit_ms / 1000) + 30` (`submit.settle_until`) is computed by the claiming session from its own timeout and stored, so the window travels with the record whatever a later session's config says. A record holds no state: live means "sent or about to be, outcome not settled".
- **Claims and settles run under the review-file lock on the freshly parsed file**, in one tmp+rename write (AD-4), reached only through `ReviewState`. `new{record}` wins only when no record is live; `replace{expected_id, record}` only when the live record's id is `expected_id`, which it tombstones while adding the new one; either only when every draft in `record.draft_revs` is live at that rev, so a stale tab cannot re-send drafts another session posted or edited. Answer: `claimed{doc} | record_exists{existing, doc} | record_changed{existing?, doc} | drafts_changed{doc}`; ReviewState adopts `doc`. Claims serialize on the lock, so at most one record is live (`store_parse` refuses two, AD-26). `settle_submission(posted{record_id})` tombstones that record and each draft of its `draft_revs` still live at the sent rev (pure `review_doc.settle`), so a draft edited during the send, here or in another session, stays pending with its new text; `rejected{record_id}` tombstones only the record. Settling a record no longer live changes nothing; no settle removes a later record.
- **`s` (LC-1).** A tab's state is `submit_machine.hydrate(record?)`: `idle` without a live record, else `unknown`, after any number of restarts. `idle` → submit view → confirm → `new` claim → `record` → `send`. `unknown` → `retry` → `reconciling`: one `my_reviews` query of the recorded login always comes first (AS-051). A match (author `record.login`, commit `record.commit`, state = event, body byte-equal, same inline count, submitted at or after `started_at` − 5 min) → `match` → settle posted, nothing posted. No match → `unmatched{record, queried_at}` (`queried_at` read just before the query): before `record.settle_until` → `unknown` with `wait_until`, nothing posted, `submit_unknown{pr, retry_after = settle_until}` shown; at or after → `replacing` → a `replace{expected_id = record.id}` claim of a re-planned record (its drafts still live, at their current revs; the `PermittedEvent` of `allowed_events(tab target)` equal to the record's event, else settle rejected with `submit_rejected{reason = "event not allowed"}`); won → `replaced` → `send`: it posts once. Only `unmatched` enters `replacing`, so a premature replace cannot be expressed. `s` in `recorded`, `sent`, `reconciling` or `replacing` is an illegal step and does nothing.
- **Failure exits.** `recorded` does no I/O (`send` follows `record` at once). `sent`: success → `succeed`; GitHub's rejection → `reject`; anything else (submit timeout, lost connection, a failed start) → `lose`. `reconciling`: a failed query → `reconcile_failed`. `replacing`: a lost claim → `claim_lost{existing?}` → `hydrate(existing)`; a failed one (lock wait, `local_failed`, `readonly`) → `reconcile_failed`. A lost `new` claim → `claim_lost`; a failed one leaves `idle`; either ends the press with nothing sent. Landing in `unknown` shows `submit_unknown{pr, retry_after}`; in `idle`, the current drafts re-render (the submit view too).
- **Outcomes.** Success → settle posted. Rejection (all or nothing on GitHub) → settle rejected; drafts kept, per-thread reasons shown. Unknown → record kept. A settle that fails to save, or an answer arriving after the tab closed (stale token), leaves the record live: the next hydrate gives `unknown` and the next `s` matches.

**Exactly-once argument.** Every `addPullRequestReview` follows a won claim of its own record: `send` leaves only `recorded`, entered only by `record` (a won `new`) and `replaced` (a won `replace`), and each entry sends once. Another session reaches a record only through a `replace`, which tombstones it, so each record is sent once by one session. A second send of the same drafts needs a second won claim: a `new` needs no live record and the drafts at their planned revs, which fails while the first record is live and after its posted settle (those revs are tombstoned); a `replace` needs the record still live, a query started at or after `record.settle_until`, and no match. **Assumption:** by `settle_until` the earlier request has ended at GitHub, posted or not: the sender's client kills it at its `submit_ms` (rounded up), GitHub ends API requests within 10 s, and the 30 s margin also covers the claim-to-send gap; so a no-match from a query started then means it was not posted. Before the window a query can only settle (a match) or wait. Two sessions replacing one record: one wins; the other loses (`record_changed`) whether the winner is still sending or has settled, so its stale answer posts nothing.

**Why:** "Effects are retry-safe": claim before the effect, fingerprinted command, unknown stays pending, reconcile by asking downstream (GitHub takes no idempotency key). The window in reducer and record makes a premature replace unrepresentable; settling on the fresh file removes only drafts it sent; matching the recorded login keeps a changed `gh` account from matching another's review.

**Rejected:**
- A hidden HTML-comment marker in the body (alters the user's text). Clearing the record on timeout (a blind retry posts twice). Clearing and claiming anew in two writes (two reconcilers can both post).
- The window as a check callers make (a path skipping it would type); waiting without querying (AS-051 checks first); the window recomputed from the retrying session's config (a smaller `submit_ms` ends it early).
- Settles as merged `DocChange`s ("mine wins" would tombstone a draft edited elsewhere during the send). A persisted submit state per step (extra writes; all hydrate to `unknown`).

### AD-6: Drift is the single line-translation primitive

**Choice:** `core/drift.lua` computes a line-index diff of two line lists (histogram, `vim.text.diff`, or `vim.diff` on 0.10, same shape). Every line translation uses `drift.translate_range`: overlay mapping (`core/mapping.lua`), draft, note and viewed relocation (`core/anchor.lua`, `core/drafts.lua`, `core/notes.lua`), `gF`, branch-review relocation. It returns `same | moved | changed | gone`; consumers map it to Exact/Nearby/Insert (overlay) or Anchored/Drifted/Outdated (anchors). An anchor with any changed line is Outdated: a draft is never placed on different code (FR-053).

**Why:** One arithmetic, one set of property laws (SC-001) for overlay and comments; a diff of two line lists is pure and available under `nvim -l`.

**Rejected:** Separate overlay and anchor mapping (they drift apart). Extmark-tracked anchors (break across sessions and head changes; need editor state to test).

### AD-7: Closed error set of 13 kinds, `local_failed` included (spec amended)

**Choice:**
- `lookout.Error` (`types/errors.lua`) is closed, one `describe` line per kind, FR-071's 13 kinds: `not_git_repo`, `no_github_remote`, `gh_missing`, `gh_unauthenticated`, `rate_limited{reset_at}`, `fetch_failed{from, op, detail}`, `pr_not_found{number}`, `object_missing{sha, pr?}`, `submit_rejected{per_thread, reason?}`, `submit_unknown{pr, retry_after?}`, `worktree_failed{detail}`, `reply_refused{action, reason}`, `local_failed{op, detail}`.
- **Quiet and loud (AD-27).** `Error = QuietError | LoudError`. Quiet (switch the overlay off, notify nothing, FR-073): `not_git_repo`, `no_github_remote`, `gh_missing`; loud: the other ten. `result.split(e)` is the only place that tells them apart; `IndexState`/`IndexEvent` carry the narrow type, so a quiet `fail` or a loud `switch_off` is illegal in LC-2.
- **`local_failed`** covers local failures outside the classified cases: store writes, `refs/lookout/` moves, a lock wait over 2 s, a local git command's unexpected exit or timeout, a `core/gitcmd.lua` refusal (a `Result`, never raised).
- **`fetch_failed`** covers any network read of GitHub or the remote, timeouts included.
- An invalid `:Review` argument is not an error kind: `core/target.parse` returns `invalid`, whose one message lists the accepted forms (FR-022).

**Why:** Without a local kind, a failed local write would masquerade as `fetch_failed` or escape as an untyped Lua error. At plan alignment the user amended FR-071 and SC-008 to 13 kinds; plan and spec agree.

**Rejected:** Mapping local failures onto `fetch_failed` (misleading). Throwing at the shell boundary (escapes the closed set).

### AD-8: Strict trust boundaries (security-expert pass applied)

**Choice:**
- **Processes.** Only `shell/process.lua` runs processes: argv, never a shell; executables resolved once to absolute paths (`exepath`); a per-kind timeout (NFR-022); a 64 MiB output cap that kills; env `GIT_TERMINAL_PROMPT=0`, `GIT_OPTIONAL_LOCKS=0`, `GH_PROMPT_DISABLED=1`, `GH_PAGER=cat`, `NO_COLOR=1`.
- **Arguments.** `core/gitcmd.lua`, `core/gh_query.lua` and `gh_mutation.lua` build argv only from typed values (integer PR number, `Sha` of 40 or 64 hex, `RepoPath`, `RefName` under `refs/lookout/`); `--` before every path; base and head are fetched by OID into `refs/lookout/…`, so no GitHub branch name reaches argv. Every GraphQL call is `gh api graphql --input -` with one JSON body `{query, variables}` (`vim.json.encode`) on `process.run`'s stdin: no value goes through `-F` (which coerces `true`, `123`, `null` and reads `@file`) or `-f`, and nothing is spliced into the query. `:Review <url>` is parsed to host, owner, repo, number and must match the session's repository. A typed revision is a parsed `RevArg` (`full{sha}` for 40 or 64 hex; else `short{rev}`: other hex, or a ref name of `[A-Za-z0-9._/-]` not starting with `-`); a `short` one is resolved by `gitcmd.rev_parse` (`rev-parse --verify --quiet --end-of-options <rev>^{commit}`) to a `Sha` before any other use; unresolvable → `local_failed{op = "resolve_rev"}` naming it.
- **Paths.** `RepoPath` rejects absolute paths, `..`, NUL, control characters and a segment starting with `-`; `gF` and worktree paths are containment-checked. Store path components come only from `repo.key_string(ReviewKey)` over `[A-Za-z0-9._-]`; branch-derived keys add 8 hex of the branch's SHA-256 from the pure `core/sha256.lua` (LuaJIT `bit`; INV-1 rules out `vim.fn.sha256`). Private worktrees are removed only via `git worktree remove`, only under `lookout/worktrees/`, only when clean.
- **Screen** (owned rule). Every display buffer, float and virtual text goes through `shell/safe_buf.lua`: scratch buffers with `modeline=false`, `swapfile=false`, `buftype=nofile` (`acwrite` for composer and reply area), `b:lookout_safe = true`, text through `core/text.sanitize` (strips control characters but `\t`).
- **Notifications** (owned rule). `shell/notify.lua` is the only reference to `vim.notify` (looked up at call time); `line(msg, level)` runs `text.single_line(text.sanitize(msg))`. Every notifying module gets `notify.line` as its `lookout.NotifyFn` port (`shell/ports.lua` binds it into `SessionPorts`, `init.lua` everywhere else, `on_lost` included); `result.describe` and `store_merge.describe_lost` also clean each interpolated field.
- **Data parsing.** JSON decoded with `luanil` and parsed into typed values (`core/gh_parse.lua`, `core/store_parse.lua`, AD-26); records that fail are dropped and logged, never partly trusted.
- **Text to relay** is attributed and fenced longer than any backtick run inside, titles single-lined; `core/relay_item.lua` is the only builder. **Browser links** come only from `core/urls.lua`, from parsed parts; a GitHub thread URL is accepted only as `https://<session host>/<owner>/<name>/pull/<n>#…`. **Logging** records op names, durations, timeouts, exit codes and error kinds, never tokens or bodies.

**Why:** The user chose strict rules plus a security-expert pass; these are its design-time findings: argument injection, path traversal, deserialization, modelines in untrusted files, prompt injection by forwarded text, submit idempotency.

**Rejected:** Standard care with argv only: git has options that run programs (`--upload-pack`, `-c core.sshCommand`), and branch names and paths come from other people.

### AD-9: How Loom verifies a Lua project

**Choice:**
- **Bootstrap.** The harness (`tests/run.lua` with file arguments and JUnit, `scripts/loom-test.ts`, temp-repo, stand-in `gh` and git-shim support) and `.loom/verification-manifest.json` are installed before Task population (Prerequisites).
- **Runner budget.** The acceptance and affected runners run in sequence inside the 300 s SubagentStop hook (30 s reserved); the affected runner starts only if the time left holds its whole timeout. The manifest declares `acceptanceRunner.timeoutMs = 160000` and `affectedRunner.timeoutMs = 100000` (160 + 100 ≤ 270); the test design keeps a Task's acceptance run under 150 s and its affected run under 90 s (Testing Strategy, "Time budget"). `scripts/loom-test.ts` runs only the `_spec.lua` files it is handed; handed nothing runnable, it writes an empty report and never falls back to the whole suite.
- **Contracts.** Types files are Lua `---@meta` declarations in `lua/lookout/types/`. No Export bindings (Loom writes skeletons only for TypeScript and Java).
- **Runtime seams** are declared on every editor-facing contract (AD-15). Loom's seam check is textual and follows only relative imports, which Lua's `require` is not, so each acceptance file names its seams in its own code; support worlds only build repositories and fixtures.
- **Owned rules.** Loom's owner verification reads only TypeScript and Java: a Lua owner, sibling or matrix test blocks every Wave Gate as `unsupported-language`, a mutation exemption does not lift the coverage half, and `**Owner module:** none` would be false. So multi-entry rules live in the "Owned rules" table with an owned invariant's fields (owner, every sibling, matrix spec), run as project-suite specs at every Task and Wave Gate, a catch-all row standing in for the engine's sibling check; only unowned prohibitions are `## Invariants` entries (advisory). When Loom reads Lua, each row becomes an `INV-N`.
- **Lint and mutation** do not read `.lua`; `tests/core/purity_spec.lua` checks core purity, and `taskMutationCheck` is off.

**Why:** Engine-run red-then-green proof for every Task, a real freeze through the production path, and no declared model the engine would refuse.

**Rejected:** Building the harness in Wave 1 (Wave-1 Tasks would owe red-then-green before a runner exists). No manifest (no engine-observed test evidence).

### AD-10: relay bridge without changing relay

**Superseded 2026-12-30** by `docs/adr/0036-relay-asks-lookout-what-a-review-file-sends.md`: relay asks lookout for the item, no key is shadowed, and the two accepted limits are gone.

**Choice:** `shell/relay.lua` loads only when `require("relay")` succeeds. It finds relay's own bindings (global mappings whose `desc` starts with `relay: `) and shadows those same lhs buffer-locally in review buffers and peek floats; lookout adds no key (FR-151). Per mode: draft → `relay.send(items, {delivery = "draft"})`; ask → a question from `require("relay").defaults.questions` or typed, then `relay.send(items, {delivery = "submit", question = q})`; basket add → `relay.add(snapshot)` with a synthesized `relay.Snapshot` holding one text item (origin, context line, fenced hunk).

`core/relay_item.lua` builds items purely: a `ref` plus a context `text` for real files; for object buffers a `text` with origin `#<n>:<path>:<range> (head <sha>)` (PR) or `<short sha>:<path>:<range>` (commit) and a fenced `diff`; attributed quotes for threads.

**Context line per target kind.** `relay_item.context(target, path) -> RelayContext` (total over `ReviewTarget`, declared in `types/relay.lua`, CT-12) and `context_line(ctx, path)`. Each line names a PR where one exists (title and author; a catch-up lists every merged PR, or `direct pushes, no PR` when none changed the file), a base, a head and the `git diff` that shows the change (`git diff <base>...<head> -- <path>` for a PR, `<from>..<to>` for a catch-up, `<merge-base>` against the working tree with unsaved edits for a branch, `git show <sha> -- <path>` for a commit); titles single-lined. CT-12 fixes the PR, catch-up and branch strings; a commit's is `Commit <short> "<subject>" by <author> · base <parent short> · head <short> · see: git show <short> -- <path>`.

**Why:** relay's public surface is `send(items, opts)` plus snapshot-based `draft/ask/add`, and FR-151 forbids changing relay. AS-070 includes catch-up and branch reviews; a total context type sends no empty or invented PR fields.

**Rejected:** A provider hook in relay (OOS-005).

**Accepted limits** (documented in `doc/lookout.txt`): the ask list is relay's defaults, not the user's overrides (relay exposes no live config); a basket item from a real file is text, not a ref.

### AD-11: Optional UI integrations by capability detection

**Choice:**
- **Pickers.** `shell/picker.lua` checks `pcall(require, "telescope")` at each pick (lazy loading works).
  - **Telescope:** previews show a PR's hunks in this file (`<leader>rP`) or its summary (`:Review pick`); prompt title = the pick header if any (`showing 200 of 340 open PRs`), else `lookout`; `<CR>` chooses.
  - **Native:** `vim.ui.select` with the header as `prompt`, plus a `lookout preview` float (`safe_buf`, right half) opened just before, holding every entry's preview under its list number (`1. #142 refactor auth`); it closes in `on_choice` (chosen or cancelled) and on a new pick. Works with any `vim.ui.select` UI. Choosing from `<leader>rP` opens the peek float; from `:Review pick`, the review.
  - Previews hold no async work: the orchestrator computes them first (`Overlay:touching` returns already-mapped hunk lines).
- **Object buffers with fugitive** are named `fugitive://<common-dir>//<sha>/<path>` and read by fugitive (FR-154: `:Gdiffsplit`, `:GBrowse`), only after Review's own read of the blob through `session:objects` answered (so FR-074's refetch ran first). Without fugitive: `lookout://<repo-key>/<sha>/<path>`, filled with lines Review read; `shell/object_buf.lua` runs no git.
- **Blame in fugitive.** `<leader>rb` in a `fugitiveblame` buffer reads the commit with a pure parser in `core/history.lua`.

**Why:** The user's plugins, relay's precedent, both optional (OOS-009). FR-011/AS-014 ask for a preview without requiring telescope; a float beside `vim.ui.select` gives it without owning a picker.

**Rejected:** lookout's own float picker (more UI to own). A native backend without preview (the spec has no carve-out). A preview following the selection (`vim.ui.select` reports no cursor movement).

### AD-12: Diagnostics through an in-memory ring log

**Choice:** `core/log.lua` is a pure ring of the last 200 entries `{at, op, argv_summary, ms, timeout_ms, outcome, error_kind?}`. `shell/process.lua` appends every run with the timeout it armed. `:Lookout log` shows it (`shell/log_view.lua`); `:checkhealth lookout` shows the last failure per kind. Nothing is written to disk.

**Why:** Explains a silent overlay without a log file; holds no secrets (AD-8); the recorded `timeout_ms` lets CT-16 check the defaults without waiting them out.

**Rejected:** A debug log file (levels, rotation, data at rest). Notifications only (a background failure undiagnosable beyond its kind).

### AD-13: No automatic retry; a rate-limit gate; one notice per kind

**Choice:**
- A failed background refresh keeps the last good index; LC-2 goes `stale` (or `failing` with no good index); the next trigger (focus, TTL since the last attempt, `:Review refresh`) tries again.
- `rate_limited{reset_at}` closes a gate until `reset_at` (LC-2 `decide`). While closed no trigger calls gh: `focus` and `enter` skip silently; a manual one (`:Review refresh`, `R`) answers `rate_limited{reset_at}`, shown on every press (a user action, not a background notice); `R` still reloads the tab's local state. The first trigger after `reset_at` refreshes.
- **One notice per kind (owned rule).** `shell/notify.background(e)` shows a background failure once per kind per Neovim session (FR-072, AS-016), deciding with pure `core/notice.lua` over one process-wide seen set; the Session, ObjectStore, Reviewed and Checkouts receive it as their `lookout.BackgroundFn` port, so one kind raised by two of them notifies once. User actions fail with one `notify.line` message each.
- The only re-attempts are the two the spec requires: one refetch on `object_missing` (FR-074, `ObjectStore:read_objects`) and reconciliation before reposting an unknown submission (FR-057).

**Why:** Predictable and quiet; never retries a mutation blind.

**Rejected:** Exponential backoff (timers and state for a feature that re-triggers on focus). Retrying every read once (doubles worst-case latency, hides flakiness).

### AD-14: Which repository, which refs, which checkouts

**Choice:**
- **Repository.** `core/repo.lua` parses the remotes and uses the remote of `origin`'s fork parent when one exists locally (`gh repo view --json parent`), else `origin`; a per-repository setting overrides it (`repos = { [toplevel-or-owner/name] = "remote-name" | "owner/name" }`, FR-076). Fetches go to that remote, or to `https://<host>/<owner>/<name>.git` when the override names a repository with no local remote.
- **Refs and their writers:**

  | Ref | Writer |
  |---|---|
  | `refs/lookout/pr/<n>` (head) | ObjectStore: `sync_heads` on refresh; `fetch_pr` when `targets.lua` resolves a PR not in the index |
  | `refs/lookout/base/<n>` | ObjectStore: `fetch_pr` |
  | `refs/lookout/reviewed/<n>` | `reviewed.lua` (CAS, AD-20); keeps the old head reachable for the interdiff; ObjectStore deletes it once the PR is known closed |
  | `refs/lookout/commit/<oid>` | ObjectStore, only on `read_objects`' refetch of a need's OID (FR-074); pruned on refresh unless pinned |
  | `refs/lookout/last-look/<branch>` | `history.lua`, CAS |
  | worktrees `<common>/lookout/worktrees/<repo-key>-<n>` (detached) | `checkouts.lua` |

- **One fetch path** (AD-23): `fetch_pr(n, {head, base?})` (refspecs `<oid>:refs/lookout/pr|base/<n>`, records the OIDs), `sync_heads` (the refresh's changed heads), the refetch (`<oid>:refs/lookout/commit/<oid>`). Fetching by OID needs the remote to serve it, as GitHub does for reachable commits; the test origin sets `uploadpack.allowAnySHA1InWant`.
- **Refresh** fetches only heads whose OID changed (FR-103); `objects:prune(index)` then lists `refs/lookout/` (`gitcmd.list_refs`) and CAS-deletes (`update-ref -d <ref> <old>`) unpinned pr, base and commit refs of PRs not in the index, and `reviewed/<n>` of PRs the index proves closed (a PR missing from the index proves closed only while `total_open == shown`; while `max_prs` hides open PRs, nothing is deleted); `targets:resolve` of a merged or closed PR drops its `reviewed/<n>` too (`drop_reviewed`); only open PRs read them (AD-20), and with an always-capped index a closed PR never resolved again keeps its ref (documented). Open review tabs pin (`pin` on open, `unpin` on close).
- **Checkouts** (FR-106). On `refreshed`, `checkouts.lua` removes clean checkouts of closed PRs and keeps dirty ones, listed by the health check. It skips one while a review tab of that PR is open (`objects:pinned(n)`): the tab's buffers live there and may hold unsaved edits. `Review:close` calls `checkouts:release(n)` after `unpin`, which removes it then if the last index shows the PR closed and it is clean.
- **Ranges.** Overlay: `merge-base(HEAD, refs/lookout/pr/<n>)`. PR review (open, merged, closed): `merge-base(base, head)..head`, as GitHub's Files tab.

**Why:** Correct on any branch, reviews match GitHub, nothing outside `refs/lookout/` is touched (FR-070).

**Rejected:** Always `origin` (wrong for forks; the clarification chose upstream). Fetching base branches by name (a GitHub string would reach argv).

### AD-15: Acceptance contracts run through the production path

**Choice:**
- **Real setup.** Every editor-facing contract's specs call `require("lookout").setup(opts)` inside each `it`; `setup` accepts no port overrides (real adapters over `shell/process.lua`, store, buffers, autocmds, keymaps, commands, orchestrators).
- **Real triggers:** autocmds via `vim.api.nvim_exec_autocmds` (an edit is `nvim_buf_set_lines` then a dispatched `TextChanged`, which runs lookout's callback and the 150 ms debounce); keys via `vim.api.nvim_feedkeys(keys, "mx", false)` (mappings and remaps apply); commands via `vim.api.nvim_cmd`. **The real loop:** `vim.wait(ms, predicate)` delivers `vim.system` exits, `vim.schedule` resumptions and timers.
- **Real processes.** git runs against a temp repository with a bare origin carrying `refs/pull/N/head`. The `gh` that `setup` resolves is `tests/support/bin/gh`, first on `PATH`, so argv, the GraphQL stdin body, timeouts and the output cap are exercised. A git shim on `PATH` logs calls and delays named subcommands when `LOOKOUT_SLOW_GIT` is set (AS-020).
- **Observation at the UI boundary:** extmarks and lines in lookout's namespaces and buffers; three User autocmds (`LookoutRefreshed`, `LookoutOverlayChanged {bufnr}`, `LookoutReviewChanged {tab, what = panel|file|state}`); stand-ins for `vim.notify`, `vim.ui.select`, `vim.ui.open`, `vim.lsp.buf.hover`, `os.time`, looked up at call time (by `shell/notify.lua` and `init.lua`), so a stand-in replaces the OS or UI boundary, never a lookout port; the stand-in gh's call log.
- **Restart.** `world.restart()` unloads every `lookout.*` module and clears lookout's augroup and commands; the spec calls `setup` again; only disk state crosses.
- **Below `setup`.** CT-15 and CT-16 judge Phase 3's Session, ObjectStore and adapters before `init.lua` exists (AD-16), with no fakes: the Session is built with `ports.session_ports(config)` (the constructor `setup` calls) and `Session.for_dir`, over real processes, the stand-in gh and the event loop.
- **Fakes remain** only in unit specs (`tests/orchestrator/`, `tests/core/`) for policies needing many combinations (single-flight joins, generation discard, every LC path, merge laws).

**Why:** Wiring, debounce, resumption, argv, GraphQL encoding and timeouts hold an editor plugin's integration bugs; a fake-port world passes with all of them broken.

**Rejected:** Fake-port acceptance worlds (bypass `init.lua`, debounce, resumption, `shell/gh.lua`). A child Neovim per test over RPC (10× slower, a second harness; `nvim -l` already runs the real loop).

### AD-16: Latency, timeout and non-blocking requirements are acceptance contracts of the phase that builds the code

**Choice:**
- **Latency (NFR-002, NFR-005, SC-009)** is decided by three contracts with a fixed budget split:

  | End-to-end budget | Phase 3 share (CT-15) | CT-15 measures | The rest pays for |
  |---|---|---|---|
  | Index refresh 2 s (CT-13) | 1.8 s | `session:refresh("manual")` → its callback | dispatch, LC-2, fan-out, `LookoutRefreshed` (Phase 4) |
  | Buffer entry, hunk-cache miss 300 ms (CT-13) | 250 ms | `hunk_cache:hunks` for the 5 touching PRs via `async.all` → last answer | snapshot, 5 drifts (~1 ms each), mapping, `overlay_core.build`, extmarks (Phase 4) |
  | Buffer entry, cached 50 ms (CT-13) | 5 ms | the same calls on a cache hit | the same drawing (Phase 4) |
  | Review panel 500 ms (CT-14) | 350 ms | `gh.pr` (parsed), `objects:fetch_pr` with refs at their OIDs, then `diff_files`, `check_attr`, `log` in parallel → last answer | dispatch, target, `ReviewState` load, reviewed-ref read, `review_core`, `panel.render`, the tab, `LookoutReviewChanged` (Phase 5) |
  | First file diff 1 s (CT-14) | 200 ms | the first file's base and head `show` (2,000 lines) in parallel → last answer | everything before the panel, `inline.render`, file-pane extmarks (Phase 5) |

  CT-15 (Phase 3) measures the shares through the real ports; CT-13 (Phase 4) the overlay and refresh figures end to end; CT-14 (Phase 5) the panel and first diff.
- **Timeouts and non-blocking (NFR-001, NFR-022)** follow the same rule: CT-16 (Phase 3) decides the per-kind timeouts as the adapters arm them and that adapter and Session calls return before their processes exit; CT-2 (Phase 4) the overlay's dispatches, CT-5 (Phase 5) `:Review`, CT-6 (Phase 6) reply, resolve and composer save, CT-7 (Phase 6) submit with its timeout; CT-10 (Phase 7) both end to end across every feature.
- **Benchmark world.** `tests/support/bench.lua` (a prerequisite), built once per run with `git fast-import`: a 2,000-line file, 5 PR heads touching it, a 25-file PR, 200 open PRs in two index pages, an undelayed stand-in gh.
- **Measurement.** Per budget, 3 warm-ups then 20 timed samples; p95 by nearest rank (the 19th sorted sample). CT-13/CT-14 samples run from `vim.uv.hrtime()` just before the dispatch call to the same clock in the User autocmd fired after drawing; CT-15 samples from before the Session call to its callback. Each sample's wait is capped at twice its budget, and a testcase stops at its second over-budget sample (the p95 is already breached), so a failing budget cannot blow the runner budget. A breach fails with the p95 and every sample. Budgets are not scaled on any platform; CI runs the same specs in all four configurations.

**Why:** A budget or timeout can be repaired only while the phase building the measured code is open; the split makes each phase answer for its code.

**Rejected:** Holding Phase 3 open until CT-13 is green (needs `init.lua`, built in Phase 4). A standalone benchmark judged in Phase 8 ("measured, not a contract"). A per-platform scale factor (weakens NFR-002/005).

**Accepted risk:** Shared CI runners are noisy; a p95 over 20 samples absorbs one outlier; a persistent breach is a real finding.

### AD-17: One review-tab key registry

**Choice:**
- `core/review_keys.lua` declares every review-tab action once: id, default lhs, description, buffer kinds, target kinds. It covers FR-037 (`]c` `[c` `]f` `[f` `]u` `]t` `[t` `K` `gF` `t` `gx` `g?` `s` `R` `i` `D` `=`) and the other review keys (`<Space>` `<CR>` `<BS>` `q` `c` `S` `C` `y`).
- **Buffer kinds** (`ReviewBufKind`): `panel`; `object` (read-only object buffers); `worktree` (the real, editable files of checked-out, branch and catch-up reviews); `thread`. Panel only: `<CR>` `<BS>` `=` `<Space>` `i` `s` `R` `g?` `q` `D` `y`; tab-wide (panel, object, worktree): `]c` `[c` `]f` `[f` `]u` `]t` `[t` `K` `gF` `gx` `t` `c` `S` `C`.
- **Editable files (user's choice at plan review #2).** In `worktree` buffers `c`, `S`, `C`, `t` would shadow Vim's change, substitute-line, change-to-end and till, so there they bind as `<leader>rc`, `<leader>rS`, `<leader>rC`, `<leader>rt`; `panel` and `object` buffers keep the bare keys. Each is remappable or `false` on its own (`keys.worktree`).
- **Keys of lookout's floats and views** are config too, one table per view under `keys.views`: `peek` (`next = "<Tab>"`, `prev = "<S-Tab>"`, `yank = "y"`, `open = "o"`, `close = "q"`, `close_alt = "<Esc>"`), `thread` (`send = "<C-s>"`, `toggle_resolved = "<C-r>"`, `close = "q"`), `composer` (`save = "<C-s>"`), `submit` (`next_event = "<Tab>"`, `confirm = "<C-s>"`, `cancel = "q"`), `help` and `log` (`close = "q"`). Pure `config.view_keys(cfg, view)` drops `false` entries; each view binds only what it returns.
- Pure `resolve(config.keys)` applies remaps and `false` (FR-075, every key); `help_lines(resolved, registered)` lists active keys.
- `shell/review_keys.lua` binds buffer-local maps on every tab buffer and dispatches to handlers registered with `register(action_id, handler)`: Review's `:dispatch` (Phase 5; `i` in Phase 7), Comments (`]t` `[t` `K` `s` `c` `S` `C` in Phase 6; `y` in Phase 7), History (`D`, Phase 7). An action without a handler is neither mapped nor listed by `g?`.
- Behavior: `]c`/`[c` jump among `InlineRender.hunks` inline, Neovim's diff motions in split mode; `]f`/`[f`/`]u` follow `adjacent_file`/`next_unviewed`; `=` toggles a file's diff under its panel line (`hunk` actions); `gx` opens the `core/urls.lua` URL under the cursor (PR, commit, thread, blob at line; compare view for a branch); `g?` opens `shell/help_view.lua`; `R` runs `session:refresh("manual")`, then reloads PR detail, threads, head, relocation and the `ReviewState` (gated: `rate_limited`, no GitHub queries, local state still reloaded).

**Why:** FR-037's keys land in three phases; one table keeps remapping, help and dispatch consistent, and later phases add handlers without editing it.

**Rejected:** Key maps spread through `init.lua` (no source for `g?`, remapping checked per site). Each orchestrator binding its own keys (duplicates which buffers the tab owns).

### AD-18: The PR index's freshness is a typed reducer (LC-2)

**Choice:** `core/index_machine.lua` is a pure `transition(state, event)` over closed `IndexState`/`IndexEvent` unions (`types/overlay.lua`), plus `decide(state, reason, now, ttl_s) -> RefreshDecision` (`go{reset} | skip | gated{reset_at}`, rules in LC-2) and `age_minutes(state, now)` for the statusline. The Session branches only on the returned state and decision: a gated manual refresh answers `rate_limited{reset_at}`, a gated automatic one answers nothing. Single-flight stays a Session concern.

**Why:** Freshness drives staleness with last data kept (FR-072, SC-007), quiet off (FR-073), and the rate gate with the TTL (FR-008, NFR-004); as a machine every path is property-tested and no caller re-derives state.

**Rejected:** Freshness flags on the Session (a descriptive model). A boolean `may_refresh` (cannot say why, so the Session would re-derive the gate's reset time).

### AD-19: The panel header has one typed source, check status included

**Choice:**
- The PR-detail query asks for `commits(last: 1) { nodes { commit { oid statusCheckRollup { state } } } }`; GitHub's rollup folds check runs and statuses into one state.
- `core/gh_parse.lua` maps it to the closed `ChecksState`: `SUCCESS` → `passing`; `FAILURE`, `ERROR` → `failing`; `PENDING`, `EXPECTED` → `pending`; null → `none`; anything else → `none`, logged. A rollup on a commit other than `headRefOid` is `pending`.
- `review_core.header(review, ctx) -> PanelHeader`, drawn by `panel.render`; its `byline` is a union per target kind (AD-27). For PRs, line 2 reads `<author> → <base> · <checks> · <checkout>`: checks `✓ checks` (`LookoutChecksPass`), `✗ checks` (`LookoutChecksFail`), `● checks` (`LookoutChecksPending`), nothing for `none`; checkout (open PRs only) `snapshot`, `checked out` or `checked out · private`, divergence counts only when checked out. Merged and closed PRs keep the checks part and show `merged by <who> · <age>` / `closed without merging by <who> · <age>` in place of the checkout part (`<who>` = `unknown` for a null actor). Only an open PR carries `↻ N commits since your last look [i]` (AD-20). Commit: short SHA, subject, author; branch: `<branch> → <merge-base short>`; catch-up: `<branch> · <from>..<to>`; no checks part.
- PR detail is queried on open and `R`; checks are not polled.

**Why:** FR-031/AS-024 name check status and the design doc draws it; one header ADT gives the panel goldens one place to cover every state.

**Rejected:** `gh pr checks` (a second process and a text format). Listing each check run (the spec asks for one status). Polling while the tab is open (background traffic against NFR-004's spirit; `R` refreshes).

### AD-20: The last-reviewed head is recorded on review work (user's choice)

**Choice:**
- **Scope.** Only open-PR reviews (snapshot or checked out) record a last-reviewed head (FR-063); other targets never do and show no `↻` line. The ref `refs/lookout/reviewed/<n>` is the only record.
- **Baseline.** Whenever a tab loads a head (open, and reloads bringing a new head), Review calls `reviewed:read(pr, head)`, which answers a `ReviewedRef`: `none`, `at_head`, or `behind{baseline = { reviewed, commits = rev_list_count(reviewed, head), rebased = not is_ancestor(reviewed, head) }}`, both reads through `objects:reads(need.pr_oids(pr, { reviewed }))`. It lives in `Review.reviewed` (`tracked`, AD-27); the CAS old value, the `↻` line, the header's count and rebase flag and the interdiff all derive from it, fixed for that head while the tab is open, so recording never erases it.
- **Recording event (the user's choice at plan alignment).** The ref moves to the tab's loaded head the first time the user does review work at that head: marking a file viewed (`<Space>`, `decide`'s `record_reviewed` effect), saving a draft (composer `<C-s>` or `:w`), posting a thread reply, or a submission confirmed posted (LC-1 `posted`, by success or reconciliation), the last three through `ReviewHandle.note_review_work()`. Opening or reading records nothing.
- **Write.** `Review:note_review_work(tab)` asks pure `review_core.should_record(review)` and, once per head per tab, calls `reviewed:record(pr, head, review_core.cas_old(review))`: CAS `update-ref refs/lookout/reviewed/<n> <head> <old>` (zero OID for `none`). A lost CAS (another session moved it) answers `{ moved = false, now }` and is not an error; any other failure is `local_failed`, through `background`.
- **Phases.** 5: `reviewed.lua`, baseline, write, `<Space>`. 6: draft, reply and submit triggers. 7: the `↻` line and `i`.

**Why:** Records when the reviewer reviewed something at a head, so it works for reviewers who mark files without submitting; the per-tab baseline keeps record and interdiff from fighting.

**Rejected:** On submit only (a PR read and marked viewed gets no interdiff). On tab close (lost when Neovim quits). An explicit `D` (overloads "mark caught up"; forgotten). On open (erases the next open's baseline).

### AD-21: Optional plugins in tests come from a pinned lock, fetched once

**Choice:** `tests/deps.lock` pins `plenary.nvim`, `telescope.nvim` (CT-3, CT-4), `vim-fugitive` and `relay.nvim` (CT-12) by URL and commit. `scripts/fetch-test-deps.sh` clones each into `tests/deps/<name>` at its pin (no-op when present), the only network step, run by the operator before Task population and by CI before the suite; `tests/deps/` is gitignored and never collected. `world.use_deps(names)` prepends checkouts to `runtimepath`; `reset()` removes them and unloads their modules. A missing checkout raises `tests/deps/<name> is missing: run scripts/fetch-test-deps.sh`, failing the testcase (never skipping).

**Why:** The user has telescope, so the telescope path delivers FR-011's preview in production and must be accepted through `setup`; tests stay offline and reproducible.

**Rejected:** Committing the dependencies (~2 MB of others' code). Cloning inside specs (network per run). Skipping when absent (a green suite that never decided the telescope path).

### AD-22: Every git object read goes through the ObjectStore

**Choice:**
- **Two port classes.** `lookout.GitPort` (the full adapter, `shell/git.lua`) reaches only the ObjectStore, through `shell/ports.lua`. The Session receives the full GitPort in `SessionPorts.git`, hands it to the ObjectStore and itself keeps only its `facts` reader; `SessionPorts` and the ObjectStore's ports are the only fields typed GitPort. Every other module's ports carry `lookout.LocalGitPort` (`facts`, `read_ref`, `resolve_rev`, `update_ref`, `worktree_add`, `worktree_remove`, `worktree_list`, `is_clean`, `hash_object`): no commit, tree or blob content and no fetch.
- **Reads.** `objects:reads(need) -> ObjectReads` (`show`, `diff`, `diff_files`, `log`, `merge_base`, `rev_list_count`, `is_ancestor`, `check_attr`, `blame_line`), each through `objects:read_objects(need, read, cb)`. `ObjectNeed` is never empty (AD-27), built only by `core/object_need.lua`.
- **The rule (FR-074).** On `object_missing`, `read_objects` refetches once in one `git fetch` (the PR's recorded `<head>:refs/lookout/pr/<n>` and `<base>:refs/lookout/base/<n>`, plus `<oid>:refs/lookout/commit/<oid>` per need OID) and re-runs the read once. A second miss or a failed refetch answers `object_missing{sha, pr?}`, logged and passed to `background`. A timeout or other failure of the read itself is not a miss and starts no refetch. Concurrent misses share one refetch (AD-23).
- **Worktree creation.** `Review:worktree` runs `Checkouts:create` as the read inside `objects:read_objects(need.pr(n), …)`.

**Why:** Object buffers, the interdiff, the catch-up log, blame, draft relocation and submit's placeable-line diff each read objects; one method behind the ports makes a bypass a type error and a matrix-spec failure, not a convention.

**Rejected:** Each site wrapping its own GitPort calls (a new read could skip the wrapper). Refetching in `shell/git.lua` (the adapter does not know which PR or OIDs a read needs; policy in the shell).

### AD-23: The ObjectStore owns object access, and fetches are serialized and joined

**Choice:**
- **Split.** The ObjectStore (`objects`) holds the `GitPort` (its only holder), the recorded PR head and base OIDs, `fetch_pr`, `sync_heads` and the refetch, `read_objects`/`reads(need)`, `pin`/`unpin`/`pinned`, `prune(index)`, `drop_reviewed`. The Session holds `LocalGitPort` and `GhPort`, repository facts, the PR index and LC-2, single-flight refresh, TTL, rate gate and the `refreshed` event. `Session.for_dir` builds the ObjectStore from `SessionPorts.git`; the wiring modules hand it to HunkCache, Review and its collaborators, Comments and History.
- **One fetch queue per repository.** Every `git fetch` runs through the private `fetch(specs, priority, cb)`: a request whose canonical refspec set (sorted `<oid>:<ref>`) equals one in flight or queued joins it; others wait; one `git fetch` at a time. Queued `user` fetches (`fetch_pr`, the refetch) run before queued `background` ones (`sync_heads`, in batches of at most 50 refspecs), so a user fetch waits for at most the one batch in flight. **Accepted limit:** that wait is bounded by `fetch_ms` (120 s) only when the remote hangs; it is outside CT-14's budget, which measures refs already at their OIDs.
- **Single-flight refetch.** Parallel reads missing the same PR and OIDs build the same set and join one fetch; each re-runs its own read once; if the fetch failed, every joiner answers `object_missing` (one notice).

**Why:** Concurrent fetches into the same `refs/lookout/*` refs can fail on ref-lock contention, and the losing read would report `object_missing` although the object was restored. Split, the refetch policy and queue test against a fake `GitPort` alone, and the Session no longer holds two lifecycles with separate callers.

**Rejected:** Single-flight on the refetch only (refresh fetch and `fetch_pr` could still race it). Letting git's ref locking fail and retrying (AD-13 allows no extra retries).

### AD-24: One ReviewState per tab owns the review document

**Choice:**
- `orchestrator/review_state.lua` holds one tab's typed `Loaded` document (drafts, viewed marks, notes, refused replies, submission records) and thread list. Review creates it on open and puts it in the `ReviewHandle` passed to `on_open` subscribers (`comments.attach`).
- It alone calls `store.load`, `save`, `claim_submission` and `settle_submission` with a review key; neither Review nor Comments has a `StorePort`. Changes go only through `state:apply(changes: DocChange[], cb)`, a closed union (`put_`/`delete_` `draft`, `viewed`, `note`, `refused`) applied by pure `core/review_doc.apply`; claims and settles through `state:claim_submission`/`settle_submission`, evaluated by the store on the fresh file (AD-5). On a `readonly` document each answers `local_failed` by matching the variant.
- The document is the only copy of viewed marks (`review_core.status_of(r, doc, entry)`; `<Space>` yields a `DocChange`). Comments alone calls `state:set_threads` (open and `R`).
- One merge base per tab: the document last loaded, saved or answered by a claim or settle; store operations queue, one at a time per tab.
- Fan-out: `state:subscribe(fn(doc, why))`, `why` ∈ `loaded | saved | reloaded | threads`; Review re-renders and relocates viewed marks and notes, Comments re-places drafts and signs. `state:reload` is the only reload path. The tab's `lookout.Token` is called after every store await, before any fan-out.
- **Refused replies end** when a retry posts or the user discards with `:q!` in the reply area.

**Why:** Review and Comments each loaded, changed and rendered parts of one document; a reload could leave one stale, and two holders saved with different bases. One writer removes both.

**Rejected:** Review pushing the document to Comments through a fourth published function (two holders remain). Separate files per orchestrator (a submission must clear drafts and record in one atomic write).

### AD-25: Target resolution and the reviewed head live outside `review.lua`

**Choice:**
- `orchestrator/targets.lua`: `targets:resolve(request: TargetRequest, cb) -> ReviewTarget`, total (commands are `ReviewCommand` variants handled by `wiring/review.lua`). PRs: PR detail, `of_detail`, `fetch_pr`, pin (merged/closed: `drop_reviewed`); commits: `RevArg` resolved (AD-8), commit and parent; catch-ups via `catch_up`; branches: merge base and working-tree root. Ports: `gh` (`pr`, `viewer`), `git: LocalGitPort`, `catch_up`, plus the ObjectStore. Phase 5 builds the PR kinds, Phase 7 the rest.
- `orchestrator/reviewed.lua`: `read` and `record` (AD-20); whether this tab already recorded is pure `review_core.should_record`.
- `orchestrator/branch_review.lua` (Phase 7): a branch review's file diff against the buffer's lines and the viewed-mark and note relocation as `DocChange`s, on each debounced edit (FR-064). `orchestrator/interdiff.lua` (Phase 7): `diff(baseline.reviewed, head)` on the PR's files with the rebase flag (FR-063). Both answer Review, which applies, renders and checks its token.
- Review keeps the tab, its views (panel, file pane, object buffers), files, layout, the worktree reopen and the effect executor. What a key does is pure: `review_core.decide(r, doc, action, ctx) -> { review, effects: ReviewEffect[] }` (when to record, narrow/widen legality, the interdiff's files, layout, navigation, `gF`'s target, URLs); `Review:dispatch` runs the effects in order, calling the tab token after each await, so later phases add `decide` cases, not shell code. Effect ports: eight fields (`ReviewPorts`, no `gh`, no `store`); collaborators in `ReviewDeps` (`session`, `objects`, `targets`, `reviewed`, `states`, `checkouts`, `branch`, `interdiff`).

**Why:** `review.lua` had 10 ports, ~25 methods, six concerns and 8 matrix rows and would serialize Waves. Each collaborator hides real complexity behind a one- or two-method interface, testable on fakes without the tab; `decide` makes the key rules pure; Phases 5 and 7 edit different files.

**Rejected:** One orchestrator per target kind (tab, panel and keys are shared, so each would duplicate them). Splitting only the tests (fake size and Wave serialization stay). Key handlers deciding in the shell (rules testable only with fakes).

### AD-26: Stored files are parsed at the trust boundary

**Choice:**
- Pure `core/store_parse.lua`: `parse_review_doc(decoded) -> Result<ParsedDoc>` (`current{doc, dropped} | newer{schema, doc, dropped}`, the latter read with schema-1 rules for display only) and `parse_commit_prs(decoded) -> Result<{ entries, dropped }>`. Every item is parsed into its section's typed value (`Draft`/`Note` per kind with `Sha`, `RepoPath`, `LineRange` from `core/path.lua`; `Viewed`; `RefusedReply`; `SubmissionRecord`); live items carry a value, tombstones none; a live item's key must equal `review_doc.key_of`.
- A bad item is dropped and logged as `{section, id, reason}`; the rest is used. The next save re-reads the file, so an item another session still writes survives in its copy. A submission record is never dropped alone: a malformed record or two live ones make the file unparseable, so no claim passes over a record it could not read.
- A file that is not JSON, has no `schema`, or is unparseable as above gives `local_failed{op = "store.load", detail = "<path> is not a lookout review file"}`: `store.load` answers `readonly{reason = "unparseable"}` with an empty document, notifying once; a save, claim or settle there answers that error, so lookout never overwrites a file it could not read.
- `shell/store.lua` parses on every read (`load`, the re-read in `save`, claims, settles, the commit-prs cache). `core/gitcmd.lua` refuses with a `Result` (AD-7).

**Why:** A peer session, a corrupt write or a newer minor format can put anything in a shared file; unparsed, an `Anchor.commit` string would reach `objects:reads` and `gitcmd`, and a malformed draft would fail deep inside relocation.

**Rejected:** Checking only `schema` (every later use must trust or re-check). Rejecting the whole file for one bad item (one corrupt draft hides all others).

### AD-27: Illegal states are unrepresentable in the cross-module ADTs

**Choice:** Each type crossing a module boundary is a union whose variants carry exactly their own fields, declared once in its contract's types file (interfaces in Component Design):
- `Error = QuietError | LoudError` (`types/errors.lua`, AD-7); `IndexState.off`/`switch_off` carry `QuietError`, `fail`/`stale`/`failing` `LoudError`.
- PR targets (`types/target.lua`): `PrDetail{core: PrCore, state: PrState}`, `PrState = open | merged{merged_by, merged_at} | closed{closed_by, closed_at}`, `Actor = user{login} | unknown` (GitHub can return a null merger). `ReviewTarget`'s PR variants carry the state-free `PrCore` plus their own state fields (`open_pr{pr, mode}`, `merged_pr{pr, merged_by, merged_at}`, `closed_pr{pr, closed_by, closed_at}`); base and head are `pr.base_oid`/`pr.head_oid`, never copied. `target.of_detail` is their only constructor, so a merged PR cannot sit in an `open_pr`.
- `Byline` (`types/review.lua`, AD-19): one variant per target kind, a pure projection of the target and `Review.reviewed`; only `open_pr` carries checkout, divergence and the reviewed line.
- Items (`types/store.lua`, AD-4): `{deleted = false, value: T} | {deleted = true}`, one alias per section; the section key is the id. `Loaded = writable{doc} | readonly{doc, reason = newer_schema | unparseable}`, so every apply, save, claim and settle matches the variant. `ReviewKey = pr{n} | commit{sha} | branch{name, hash8} | since{branch, hash8, from}`, built by `repo.review_key`, rendered only by `repo.key_string`.
- `Draft = FileDraft | LineDraft` (`types/comments.lua`; `LineDraft` is `line | range | suggestion`, suggestions RIGHT with replacement lines); `PlacedDraft = file{draft: FileDraft} | lines{draft: LineDraft, relocation}`, so a line draft never meets drawing or planning unplaced. Local notes are a separate `Note = FileNote | LinesNote` (anchored to a commit or the working tree; `PlacedNote` likewise). Relocation is never stored; `drafts.place`/`notes.place` compute it from drift.
- `ObjectNeed` (`types/overlay.lua`, AD-22): never empty.
- Submission (`types/submit.lua`, AD-5): `SubmissionClaim = new{record} | replace{expected_id, record}`; `ClaimOutcome = claimed | record_exists | record_changed | drafts_changed`, each with the fresh `doc`; `SubmissionSettle = posted{record_id} | rejected{record_id}`; the record carries its own `settle_until` and LC-1's `unmatched` carries the record and the query time, so the window is the reducer's. `PermittedEvent{event, permitted = true}` is built only by `submit.allowed_events`.
- `ReviewCommand` (`types/target.lua`): `open{request: TargetRequest} | pick | worktree | refresh | close | done | invalid{text, usage}`; `TargetRequest = default | pr{number} | commit{rev: RevArg} | since{rev: RevArg?}`, so `targets:resolve` is total.
- `Review` (`types/review.lua`): `reviewed = tracked{ref: none | at_head | behind{baseline}, recorded} | untracked`, `tracked` iff the target is `open_pr` (`review_core.new`, property-tested); `view = full | narrowed{sha} | interdiff`, `interdiff` entered only by `decide` while `ref` is `behind`, its from, to and rebase flag derived from that one `Baseline`. Viewed marks live only in the `ReviewDoc` (AD-24). `ReviewEffect` is closed. Blobs are `Sha`; every GitHub author is an `Actor`.

**Why:** As unions, property tests and goldens cover each variant and a bad combination does not type.

**Rejected:** Optional fields checked at use (every consumer re-checks; one that forgets renders or sends a wrong state).

---

## File Structure

### Contract types (declarations only, `---@meta`; written by the contract Tasks)

```
lua/lookout/types/errors.lua       — lookout.Result, the closed lookout.Error set (13 kinds) = QuietError | LoudError, NotifyFn, BackgroundFn, Token
lua/lookout/types/mapping.lua      — LineRange, PrHunk, FileDiff, Drift, Translation, Mapping, LinesAnchor, Relocation
lua/lookout/types/overlay.lua      — PrSummary, PrFile, PrIndex, IndexState, IndexEvent (LC-2), RefreshDecision, Overlay, OverlayMark, OverlayLabel, BufferSnapshot, Peek, PickerEntry, GitPort, LocalGitPort, ObjectNeed, ObjectReads, ObjectStore, HunkCache, SessionPorts + Overlay ports
lua/lookout/types/target.lua       — GitHubRepo, RepoFacts, RevArg, ReviewCommand, TargetRequest, ReviewTarget, PrCore, PrDetail, PrState, PrMode, Actor, ChecksState, PickOrder, PickList, TargetsPorts
lua/lookout/types/review.lua       — Review, ReviewView, ReviewedHead, ReviewedRef, Baseline, ReviewEffect, FileEntry, ViewedMark, ViewedStatus, PanelHeader, Byline, PanelModel, PanelLine, PanelAction, InlineRender, ReviewActionId, ReviewBufKind, ReviewKeySpec, ReviewPorts, ReviewDeps, ReviewHandle, BranchReview, Interdiff
lua/lookout/types/comments.lua     — Draft = FileDraft | LineDraft, Note = FileNote | LinesNote, NoteRev, PlacedDraft, PlacedNote, Thread, ThreadComment, RefusedReply, ComposerModel, CommentsPorts
lua/lookout/types/submit.lua       — SubmitState, SubmitEvent, SubmitStep, SubmissionRecord, SubmissionClaim, ClaimOutcome, SubmissionSettle, SubmitPlan, ReviewEvent, PermittedEvent
lua/lookout/types/store.lua        — DraftItem, ViewedItem, NoteItem, RefusedItem, SubmissionItem (Live | Tombstone), Viewed, ReviewDoc, ParsedDoc, Loaded, ReviewKey, DocChange, Dropped, MergeOutcome, Conflict, StorePort, ReviewState
lua/lookout/types/history.lua      — BlameAnswer, PrRef, MergedPrGroup, RecentMerge, LastLook, HistoryPorts
lua/lookout/types/relay.lua        — RelayContext (per target kind), RelaySelection (CT-12)
```

### Acceptance tests (written and frozen by the contract Tasks)

```
tests/acceptance/mapping_spec.lua             — CT-1
tests/acceptance/overlay_spec.lua             — CT-2
tests/acceptance/support/overlay_world.lua    — CT-2/CT-3 world: template repo + bare origin with PR heads, stand-in gh scenarios
tests/acceptance/overlay_view_spec.lua        — CT-3
tests/acceptance/target_spec.lua              — CT-4
tests/acceptance/review_panel_spec.lua        — CT-5 (panel and inline pane against goldens)
tests/acceptance/review_tab_spec.lua          — CT-5 (tab behavior)
tests/acceptance/review_keys_spec.lua         — CT-5 (every FR-037 key, remaps, g? help)
tests/acceptance/support/review_world.lua     — CT-5/CT-9/CT-14 world: PR repos, thread fixtures, checked-out and snapshot layouts
tests/acceptance/comments_spec.lua            — CT-6
tests/acceptance/support/comments_world.lua   — CT-6/CT-7 world: thread fixtures, reply/resolve/submit scenarios, seeded review state
tests/acceptance/submit_spec.lua              — CT-7
tests/acceptance/store_spec.lua               — CT-8
tests/acceptance/support/peer.lua             — CT-6/CT-7/CT-8 second Neovim (`nvim --headless -l`): saves or submits through setup on command; saves through shell/store in the crash loop; holds a review file's flock until released
tests/acceptance/history_spec.lua             — CT-9
tests/acceptance/safety_spec.lua              — CT-10
tests/acceptance/setup_health_spec.lua        — CT-11
tests/acceptance/integrations_spec.lua        — CT-12
tests/acceptance/overlay_latency_spec.lua     — CT-13
tests/acceptance/review_latency_spec.lua      — CT-14
tests/acceptance/session_spec.lua             — CT-15 (Session through ports.session_ports; no setup)
tests/acceptance/adapters_spec.lua            — CT-16 (per-kind timeouts and non-blocking calls through ports.session_ports; no setup)
tests/fixtures/graphql/                       — recorded gh responses for the acceptance specs (one dir per contract)
```

Support worlds name no runtime seam and inject no port; each acceptance file calls `setup` (or `session_ports`), the dispatchers and `vim.wait` itself (AD-9, AD-15).

### Foundation

```
lua/lookout/core/result.lua          — ok / err / describe (one line per kind, fields cleaned) / split (quiet | loud)
lua/lookout/core/time.lua            — parse_utc / format_utc (the calendar gh_parse and result share)
lua/lookout/core/object_need.lua     — the only ObjectNeed constructors: pr(n); oids, pr_oids → Result (empty → local_failed)
lua/lookout/core/config.lua          — defaults + parse(opts) → Result<Config> (keys remappable or false, view keys per float; per-kind timeouts; repos override); view_keys
lua/lookout/core/text.lua            — sanitize, single_line, fence_for
lua/lookout/core/path.lua            — RepoPath / Sha / RefName / PrNumber parsers
lua/lookout/core/repo.lua            — remotes → GitHubRepo[]; repository choice (FR-076); review_key / key_string
lua/lookout/core/sha256.lua          — pure SHA-256 over LuaJIT bit, for branch-derived keys (AD-8)
lua/lookout/core/gitcmd.lua          — closed git op set → Result<argv spec>; write confinement; refusal is local_failed
lua/lookout/core/gh_query.lua        — GraphQL documents, argv and JSON stdin bodies for gh reads (index, PR detail with rollup/mergedBy/ClosedEvent, threads, my reviews, commit→PRs, viewer)
lua/lookout/core/log.lua             — pure ring buffer (AD-12)
lua/lookout/core/notice.lua          — once-per-kind decision over a seen set (used only by shell/notify.background)
lua/lookout/core/submit_machine.lua  — LC-1: transition, hydrate
lua/lookout/core/index_machine.lua   — LC-2: transition, decide, age_minutes
lua/lookout/core/urls.lua            — GitHub URLs from parsed parts (pr, commit, blob at line, compare, thread; host-checked)
lua/lookout/async.lua                — run / await / all / Generations
lua/lookout/shell/process.lua        — vim.system wrapper: argv, absolute exe, env, per-kind timeout, output cap, exactly-once, vim.schedule resumption, log
lua/lookout/shell/safe_buf.lua       — owner of the safe-display rule
lua/lookout/shell/notify.lua         — line and background: owner of the notification-text and once-per-kind rules; the only reference to vim.notify
.github/workflows/test.yml           — CI matrix (Linux 0.10.4/stable/nightly, macOS stable), two seeds, LOOKOUT_WAIT_MS=5000; fetch-test-deps, then the whole suite
tests/core/result_spec.lua           — describe per kind; split: 3 quiet, 10 loud
tests/core/object_need_spec.lua      — empty oids refused; properties: no constructor yields an empty need
tests/core/config_spec.lua
tests/core/text_spec.lua
tests/core/path_spec.lua
tests/core/repo_spec.lua
tests/core/sha256_spec.lua           — NIST vectors
tests/core/gitcmd_spec.lua
tests/core/gh_query_spec.lua
tests/core/log_spec.lua
tests/core/notice_spec.lua
tests/core/submit_machine_spec.lua   — LC-1 properties (see Testing Strategy)
tests/core/index_machine_spec.lua    — LC-2 properties (see Testing Strategy)
tests/core/urls_spec.lua
tests/core/purity_spec.lua           — INV-1 scan of lua/lookout/core/*.lua
tests/async_spec.lua
tests/shell/process_spec.lua         — fake executables: per-kind timeout, output cap, env, absolute path, single answer, non-blocking
tests/shell/safe_buf_spec.lua
tests/shell/notify_spec.lua
tests/matrix/safe_display_spec.lua   — owner row + catch-alls; sibling rows added by the phases that build them
tests/matrix/notify_text_spec.lua    — owner row, result.describe row, catch-alls; sibling rows added later
tests/matrix/background_notice_spec.lua — owner row and catch-alls; sibling rows added later
```

### Pure domain core

```
lua/lookout/core/hunks.lua           — unified diff (-U0/-U3, renames, binary, no-EOL, CRLF) → FileDiff[]
lua/lookout/core/drift.lua           — compute / translate_range / translate_line / compose / identity / word spans
lua/lookout/core/mapping.lua         — map_hunk(PrHunk, Drift, buf_len) → Mapping
lua/lookout/core/anchor.lua          — capture → LinesAnchor; relocate(LinesAnchor, Drift) → Relocation
lua/lookout/core/overlay.lua         — build(per-PR mappings, viewer, buf_len) → Overlay; status
lua/lookout/core/gh_parse.lua        — gh JSON → PrIndex, PrDetail (PrState, Actor, ChecksState), Thread[], ReviewSummary[], PrRef[], rate-limit and auth errors
lua/lookout/core/target.lua          — parse, choose_default, of_detail, pick_list, hidden_line
lua/lookout/core/generated.lua       — check-attr output + lockfile defaults → is_generated
lua/lookout/core/store_merge.lua     — merge, lost, describe_lost, tombstone GC
lua/lookout/core/store_parse.lua     — AD-26 trust boundary for stored files
lua/lookout/core/review_doc.lua      — empty(key); apply(doc, DocChange[], stamp); settle(doc, SubmissionSettle, stamp)
tests/core/hunks_spec.lua
tests/core/drift_spec.lua
tests/core/mapping_spec.lua
tests/core/anchor_spec.lua
tests/core/overlay_spec.lua
tests/core/gh_parse_spec.lua
tests/core/target_spec.lua
tests/core/generated_spec.lua
tests/core/store_merge_spec.lua
tests/core/store_parse_spec.lua
tests/core/review_doc_spec.lua
tests/fixtures/gh/                   — recorded gh JSON (index pages, PR detail with a null merger, threads, reviews, errors)
```

### Shell adapters and Session

```
lua/lookout/shell/git.lua            — GitPort over gitcmd + process; object_missing classification; local timeouts → local_failed
lua/lookout/shell/gh.lua             — GhPort over gh_query/gh_parse + process; gh_missing / unauthenticated / rate_limited / fetch_failed
lua/lookout/shell/store.lua          — StorePort: flock lock, parse, merge, tmp+fsync+rename, claim_submission, commit-prs cache, lost-edit tracking
lua/lookout/shell/ports.lua          — session_ports(config) (real SessionPorts; per-kind timeouts from config); local_git(git) (AD-22)
lua/lookout/shell/buffers.lua        — BufferSnapshot; 150 ms debounce; repo-relative paths
lua/lookout/orchestrator/object_store.lua — per-repo ObjectStore (AD-23); owner of the object-refetch rule
lua/lookout/orchestrator/session.lua — per-repo Session (AD-1, AD-18)
lua/lookout/orchestrator/hunk_cache.lua — PR hunks per (HEAD, PR head, path) via objects:reads
tests/shell/git_spec.lua
tests/shell/gh_spec.lua
tests/shell/store_spec.lua
tests/shell/ports_spec.lua
tests/shell/buffers_spec.lua
tests/orchestrator/object_store_spec.lua
tests/orchestrator/session_spec.lua
tests/orchestrator/hunk_cache_spec.lua
tests/matrix/object_refetch_spec.lua — owner, parallel-miss and hunks rows + catch-alls; sibling rows added later
```

### Overlay (P1)

```
lua/lookout/orchestrator/overlay.lua — map buffers, redraw on enter/refresh/edit, exclude current PR, peek and picker models
lua/lookout/shell/overlay_view.lua   — extmarks (signs, virt text via safe_buf chunks), ]p/[p, virtual-text toggle
lua/lookout/shell/peek.lua           — peek float via safe_buf (Tab/S-Tab, o, y, q/Esc); also blame → PR
lua/lookout/shell/picker.lua         — picker port: telescope or vim.ui.select + preview float (AD-11)
lua/lookout/shell/picker_telescope.lua — telescope pickers with precomputed previews via safe_buf
lua/lookout/shell/log_view.lua       — :Lookout log via safe_buf
lua/lookout/health.lua               — :checkhealth lookout
lua/lookout/init.lua                 — setup (no port overrides), config, registry, public API, autocmd slots, wiring attach calls
lua/lookout/core/event_order.lua     — handler order per shared autocmd (AD-1)
lua/lookout/wiring/overlay.lua       — overlay keymaps, autocmd handlers, :Review refresh, :Lookout log, User events
tests/orchestrator/overlay_spec.lua
tests/shell/overlay_view_spec.lua
tests/shell/peek_spec.lua
tests/shell/picker_spec.lua
tests/health_spec.lua
tests/init_spec.lua
tests/core/event_order_spec.lua
```

### Review tab, read-only (P1)

```
lua/lookout/core/inline.lua          — base/head → virtual deleted lines, added lines, word spans, folds, hunk starts
lua/lookout/core/review.lua          — Review state functions, decide → ReviewEffect[], should_record, header → PanelHeader
lua/lookout/core/panel.lua           — Review → PanelLine[]
lua/lookout/core/review_keys.lua     — AD-17 action table; resolve; help_lines
lua/lookout/orchestrator/targets.lua — resolve(TargetRequest) → ReviewTarget (AD-25)
lua/lookout/orchestrator/reviewed.lua — the last-reviewed head (AD-20)
lua/lookout/orchestrator/review_state.lua — one tab's ReviewDoc and threads (AD-24)
lua/lookout/orchestrator/review.lua  — the tab and its handlers
lua/lookout/orchestrator/checkouts.lua — private worktrees
lua/lookout/shell/tab.lua            — tab create/close, label, layout, panel buffer via safe_buf
lua/lookout/shell/file_pane.lua      — inline render, split mode, cursor/fold carry
lua/lookout/shell/object_buf.lua     — read-only object buffers via safe_buf; runs no git
lua/lookout/shell/review_keys.lua    — buffer-local maps, handler registry, dispatch
lua/lookout/shell/help_view.lua      — g? float via safe_buf
lua/lookout/health.lua               — modify: kept dirty checkouts (FR-106)
lua/lookout/wiring/review.lua        — :Review dispatch (ReviewCommand), review keys, FocusGained reload
lua/lookout/init.lua                 — modify: attach wiring/review
tests/core/inline_spec.lua
tests/core/review_spec.lua
tests/core/panel_spec.lua
tests/core/review_keys_spec.lua
tests/orchestrator/targets_spec.lua
tests/orchestrator/reviewed_spec.lua
tests/orchestrator/review_state_spec.lua
tests/orchestrator/review_spec.lua           — Review:open (split in PR #1's round-2 remediation; the next three hold the rest)
tests/orchestrator/review_dispatch_spec.lua  — Review:dispatch: the tab's keys, gx, repeated <CR>, the views they change, R
tests/orchestrator/review_pick_spec.lua      — note_review_work, status, reload_state, pick
tests/orchestrator/review_worktree_spec.lua  — worktree, buf_changed, branch review over the working tree
tests/orchestrator/support/review_world.lua  — the shared world the four Review specs drive
tests/orchestrator/checkouts_spec.lua
tests/shell/tab_spec.lua
tests/shell/file_pane_spec.lua
tests/shell/object_buf_spec.lua
tests/shell/review_keys_spec.lua
tests/shell/help_view_spec.lua
```

### GitHub threads, drafts, submission (P2)

```
lua/lookout/core/drafts.lua          — create per kind / resume / discard; place, place_all (computed, never stored)
lua/lookout/core/threads.lua         — thread → markdown; sign state; line → threads index
lua/lookout/core/submit.lua          — allowed_events (only PermittedEvent constructor), EVENTS, placeable lines, plan, fingerprint, match, settle_until (AD-5)
lua/lookout/core/gh_mutation.lua     — GraphQL mutations as argv + JSON stdin body: addPullRequestReview (PermittedEvent only), reply, resolve/unresolve
lua/lookout/orchestrator/comments.lua — drafts, composer, threads, refused replies, submit via LC-1, notes copy
lua/lookout/shell/thread_view.lua    — thread buffer via safe_buf (reply area, <C-s>, <C-r>); K with LSP-hover fallback
lua/lookout/shell/composer.lua       — composer float via safe_buf
lua/lookout/shell/submit_view.lua    — submit float via safe_buf
lua/lookout/core/panel.lua           — modify: threads, pending, outdated sections; ↷
lua/lookout/shell/file_pane.lua      — modify: thread/draft signs, ]t/[t targets
lua/lookout/wiring/comments.lua      — Comments built, subscribed to review:on_open; its key handlers
lua/lookout/init.lua                 — modify: attach wiring/comments
tests/core/drafts_spec.lua
tests/core/threads_spec.lua
tests/core/submit_spec.lua
tests/core/gh_mutation_spec.lua
tests/orchestrator/comments_spec.lua
tests/shell/thread_view_spec.lua
tests/shell/composer_spec.lua
tests/shell/submit_view_spec.lua
```

### Merged code and history (P2)

```
lua/lookout/core/history.lua         — blame parsers, PR choice, grouping by merged PR, rebase, recent merges
lua/lookout/core/notes.lua           — notes → markdown; place (computed); keys per target (FR-107)
lua/lookout/orchestrator/history.lua — blame → PR (cached), catch_up (published), done
lua/lookout/orchestrator/targets.lua — modify: commit, since-last-look, branch kinds
lua/lookout/orchestrator/branch_review.lua — branch-review diff and relocation (AD-25)
lua/lookout/orchestrator/interdiff.lua — the interdiff (AD-25)
lua/lookout/core/review.lua          — modify: decide's i case, merged/closed actions
lua/lookout/orchestrator/review.lua  — modify: merged/closed views, branch and interdiff calls, the interdiff effect, ↻ line
lua/lookout/orchestrator/comments.lua — modify: copy_notes and y
lua/lookout/core/panel.lua           — modify: merged/closed, commit, catch-up and rebased headers
lua/lookout/shell/peek.lua           — modify: blame answer, o opens review
lua/lookout/wiring/history.lua       — :Review since/done, <leader>rb, D
lua/lookout/wiring/review.lua        — modify: i, y, the buf_changed slot
lua/lookout/init.lua                 — modify: attach wiring/history
tests/core/history_spec.lua
tests/core/notes_spec.lua
tests/orchestrator/history_spec.lua
tests/orchestrator/targets_spec.lua  — modify: commit, since, branch kinds
tests/orchestrator/branch_review_spec.lua
tests/orchestrator/interdiff_spec.lua
tests/core/review_spec.lua           — modify: decide's i case
tests/orchestrator/review_spec.lua   — modify: ↻ (since the split, the rebase header is in review_dispatch_spec.lua and the recording event in review_pick_spec.lua)
tests/orchestrator/comments_spec.lua — modify: copy_notes
```

### Integrations, docs, CI (P3)

```
lua/lookout/core/relay_item.lua      — context, context_line, items, quote_github (AD-10)
lua/lookout/shell/relay.lua          — optional: shadows of relay's own keys
lua/lookout/shell/fugitive.lua       — optional: fugitive buffer names, fugitiveblame <leader>rb hook
lua/lookout/health.lua               — modify: integration details
lua/lookout/wiring/integrations.lua  — relay and fugitive hooks
lua/lookout/init.lua                 — modify: attach wiring/integrations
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
tests/matrix/notify_text_spec.lua
tests/matrix/object_refetch_spec.lua
tests/matrix/background_notice_spec.lua
```

---

## Component Design

Interfaces below are authoritative for the types the contracts freeze. Behavior and rationale live in the AD blocks they cite.

### Result and errors

**Responsibility:** The closed failure vocabulary, one human line per kind (AD-7).
**Files:** `lua/lookout/types/errors.lua`, `lua/lookout/core/result.lua`
**Interface:**

```lua
---@alias lookout.Result { ok: true, value: any } | { ok: false, error: lookout.Error }
---@alias lookout.QuietError                                  -- switch the overlay off, notify nothing (FR-073)
---| { kind: "not_git_repo", cwd: string }
---| { kind: "no_github_remote", remotes: string[] }
---| { kind: "gh_missing" }
---@alias lookout.LoudError
---| { kind: "gh_unauthenticated", host: string }
---| { kind: "rate_limited", reset_at: integer }            -- epoch seconds
---| { kind: "fetch_failed", from: "github"|"remote", op: string, detail: string }
---| { kind: "pr_not_found", number: integer }
---| { kind: "object_missing", sha: string, pr: integer? }
---| { kind: "submit_rejected", per_thread: { draft_id: string, reason: string }[], reason: string? }
---| { kind: "submit_unknown", pr: integer, retry_after: integer? }   -- AD-5's settle window
---| { kind: "worktree_failed", detail: string }
---| { kind: "reply_refused", action: "reply"|"resolve"|"unresolve", reason: string }
---| { kind: "local_failed", op: string, detail: string }
---@alias lookout.Error lookout.QuietError | lookout.LoudError   -- 3 + 10 = 13 kinds
---@alias lookout.NotifyFn fun(msg: string, level: integer)   -- always shell/notify.line (AD-8)
---@alias lookout.BackgroundFn fun(e: lookout.LoudError)        -- always shell/notify.background (AD-13)
---@alias lookout.Token fun(): boolean                          -- true while its buffer's or tab's generation is current (AD-2)
result.ok(v) result.err(e) result.describe(e) -> string   -- one line; interpolated fields single-lined and sanitized
result.split(e: Error) -> { kind: "quiet", error: QuietError } | { kind: "loud", error: LoudError }
```

**Depends on:** core/text

### Notifications

**Responsibility:** The single way a line reaches `vim.notify` (AD-8); owner of the notification-text and once-per-kind rules (AD-13).
**Files:** `lua/lookout/shell/notify.lua`
**Interface:**

```lua
notify.line(msg: string, level: integer)   -- vim.notify(text.single_line(text.sanitize(msg)), level); vim.notify looked up at call time
notify.background(e: LoudError)            -- line(result.describe(e)) only if core/notice has not seen e.kind this Neovim session
```

**Depends on:** core/text, core/notice, core/result

### async

**Responsibility:** Sequential async flows over callback ports, and discarding stale work (AD-2).
**Files:** `lua/lookout/async.lua`
**Interface:**

```lua
async.run(fn: fun(), on_error: fun(msg: string)?)            -- a Lua error goes to on_error (logged + one notify)
async.await(start: fun(cb: fun(r: lookout.Result))) -> lookout.Result   -- raises on a second answer
async.all(starts: fun(cb)[]) -> lookout.Result[]               -- parallel, input order
Generations.new() -> gens ; gens:bump(key) -> lookout.Token ; gens:drop(key)   -- bumping a key makes every earlier token of it answer false
```

**Depends on:** none

### Process, git and gh adapters

**Responsibility:** All process execution under AD-8, and git and gh output translated into domain values (anti-corruption layer). Each call is armed with its kind's timeout (NFR-022: gh 30 s, `git fetch` 120 s, local git 10 s, submit 60 s) and returns before the process exits (NFR-001).
**Files:** `lua/lookout/shell/process.lua`, `lua/lookout/core/gitcmd.lua`, `lua/lookout/core/gh_query.lua`, `lua/lookout/core/gh_mutation.lua`, `lua/lookout/shell/git.lua`, `lua/lookout/shell/gh.lua`, `lua/lookout/core/gh_parse.lua`, `lua/lookout/core/hunks.lua`, `lua/lookout/core/path.lua`
**Interface:**

```lua
-- core/gitcmd.lua: closed set; every op returns Result<{ argv: string[], kind: "local"|"fetch", writes: string[] }>
gitcmd.facts(), gitcmd.fetch(remote, specs: { oid: Sha, ref: RefName }[]), gitcmd.delete_ref(ref, old), gitcmd.update_ref(ref, new, old?),
gitcmd.merge_base(a, b), gitcmd.diff(base, head?, paths: RepoPath[], context: 0|3), gitcmd.diff_files(base, head?), gitcmd.show(rev, path),
gitcmd.rev_list_count(a, b), gitcmd.is_ancestor(a, b), gitcmd.log(range, opts), gitcmd.blame_line(rev?, path, line, with_contents),
gitcmd.check_attr(source: Sha, paths), gitcmd.worktree_add(dir, oid), gitcmd.worktree_remove(dir), gitcmd.worktree_list(),
gitcmd.status_porcelain(dir), gitcmd.hash_object_stdin(), gitcmd.rev_parse(rev: RevArg), gitcmd.list_refs(prefix), gitcmd.classify(argv) -> op?
-- any RefName outside refs/lookout/ or worktree dir outside <common>/lookout/worktrees/ → err(local_failed{op = "gitcmd.<op>"}), never error()

-- shell/process.lua
process.run(spec: { exe: "git"|"gh", argv: string[], cwd: string, stdin: string?, timeout_ms: integer, op: string },
            cb: fun(r: lookout.Result<{ stdout: string, stderr: string, code: integer, timed_out: boolean }>))
-- returns at once; past timeout_ms the process is killed and cb answers once with timed_out = true; every run is logged with op, ms, timeout_ms (AD-12)
-- git.lua arms kind "fetch" with fetch_ms (timeout → fetch_failed{from = "remote"}), "local" with git_ms (→ local_failed); gh.lua arms reads, reply, resolve
-- with gh_ms (→ fetch_failed{from = "github"}), submit_review with submit_ms (→ LC-1 lose). GraphQL: argv { "api", "graphql", "--input", "-" } (+ --hostname),
-- stdin = vim.json.encode({ query, variables }); never -F/-f (AD-8)

---@class lookout.GitPort   facts, fetch, delete_ref, update_ref, read_ref, resolve_rev, list_refs, merge_base, diff, diff_files, show, rev_list_count,
---                         is_ancestor, log, blame_line, check_attr, worktree_add, worktree_remove, worktree_list, is_clean, hash_object
---@class lookout.LocalGitPort facts, read_ref, resolve_rev, update_ref, worktree_add, worktree_remove, worktree_list, is_clean, hash_object  -- AD-22
---@class lookout.GhPort    viewer, auth_status, fork_parent, open_prs, pr, threads, my_reviews, commit_prs, reply, set_resolved, submit_review
-- each method answers cb exactly once; every orchestrator declares the subset it uses as its own port class

---@class lookout.PrFile { path: string, previous_path: string?, additions: integer, deletions: integer }
---@class lookout.PrSummary { number: integer, title: string, author: Actor, is_draft: boolean, head_ref: string, head_oid: Sha,
---  base_ref: string, updated_at: integer, review_requested: boolean, viewer_is_author: boolean, files: PrFile[], files_truncated: boolean }
---@alias lookout.ChecksState "passing" | "failing" | "pending" | "none"          -- AD-19
---@alias lookout.Actor { kind: "user", login: string } | { kind: "unknown" }
---@alias lookout.PrState
---| { kind: "open" }
---| { kind: "merged", merged_by: lookout.Actor, merged_at: integer }
---| { kind: "closed", closed_by: lookout.Actor, closed_at: integer }
---@class lookout.PrCore { number: integer, title: string, body: string, author: Actor, url: string, is_draft: boolean, base_ref: string,
---  base_oid: Sha, head_ref: string, head_oid: Sha, viewer_is_author: boolean, checks: ChecksState, updated_at: integer }
---@class lookout.PrDetail { core: PrCore, state: PrState }   -- gh_parse's answer; target.of_detail splits it (AD-27)
-- peek age and the picker's "updated" read updated_at; picker +/− are the PrFile's; the panel's commit list is the local log
```

**Depends on:** Result, async, Config

### Store

**Responsibility:** Durable review state shared by worktrees, parsed at the boundary, merged per item, written all-or-nothing under a kernel lock (AD-4, AD-26).
**Files:** `lua/lookout/types/store.lua`, `lua/lookout/core/store_merge.lua`, `lua/lookout/core/store_parse.lua`, `lua/lookout/core/review_doc.lua`, `lua/lookout/shell/store.lua`
**Interface:**

```lua
---@alias lookout.DraftItem { rev: string, prev_rev: string?, at: integer, deleted: false, value: lookout.Draft } | { rev: string, prev_rev: string?, at: integer, deleted: true }
---@alias lookout.ViewedItem      -- the same two shapes, value: lookout.Viewed
---@alias lookout.NoteItem        -- the same two shapes, value: lookout.Note
---@alias lookout.RefusedItem     -- the same two shapes, value: lookout.RefusedReply
---@alias lookout.SubmissionItem  -- the same two shapes, value: lookout.SubmissionRecord
---@class lookout.Viewed { path: RepoPath, blob: Sha }
---@class lookout.ReviewDoc { schema: 1, key: ReviewKey, drafts: table<string, DraftItem>, viewed: table<RepoPath, ViewedItem>,
---  notes: table<string, NoteItem>, refused: table<string, RefusedItem>, submissions: table<string, SubmissionItem> }   -- key = key_of(value); ≤ 1 live submission
---@alias lookout.ReviewKey { kind: "pr", n: integer } | { kind: "commit", sha: Sha } | { kind: "branch", name: string, hash8: string } | { kind: "since", branch: string, hash8: string, from: Sha }
---@alias lookout.DocChange
---| { kind: "put_draft", draft: Draft } | { kind: "delete_draft", id: string }
---| { kind: "put_viewed", viewed: Viewed } | { kind: "delete_viewed", path: RepoPath }
---| { kind: "put_note", note: Note } | { kind: "delete_note", id: string }
---| { kind: "put_refused", refused: RefusedReply } | { kind: "delete_refused", id: string }
---@alias lookout.SubmissionSettle { kind: "posted", record_id: string } | { kind: "rejected", record_id: string }   -- AD-5
---@class lookout.Dropped { section: string, id: string?, reason: string }
---@alias lookout.ParsedDoc { kind: "current", doc: ReviewDoc, dropped: Dropped[] } | { kind: "newer", schema: integer, doc: ReviewDoc, dropped: Dropped[] }
---@alias lookout.Loaded { kind: "writable", doc: ReviewDoc } | { kind: "readonly", doc: ReviewDoc, reason: "newer_schema"|"unparseable" }
store_parse.parse_review_doc(decoded: any) -> Result<ParsedDoc>
store_parse.parse_commit_prs(decoded: any) -> Result<{ entries: table<Sha, PrRef[]>, dropped: Dropped[] }>
review_doc.empty(key: ReviewKey) -> ReviewDoc ; review_doc.key_of(section, value) -> string
review_doc.apply(doc: ReviewDoc, changes: DocChange[], stamp: { now: integer, rev_ids: string[] }) -> ReviewDoc
review_doc.settle(doc, s: SubmissionSettle, stamp) -> ReviewDoc   -- posted: the record + each of its draft_revs still at the sent rev; rejected: the record; not live: unchanged
store_merge.merge(base, mine, theirs: ReviewDoc) -> { doc: ReviewDoc, conflicts: { id: string, section: string }[] }
store_merge.lost(my_saved: table<string,string>, theirs: ReviewDoc) -> { id: string, section: string }[]
store_merge.describe_lost(entry, theirs: ReviewDoc) -> string   -- "lookout: your draft at path:line was replaced by a later save in another session"
store.new(opts: { root: string, rev_id: fun(): string, now: fun(): integer, on_lost: fun(lines: string[]), log: LogPort }) -> StorePort
---@class lookout.StorePort
---@field load fun(key: ReviewKey, cb)            -> { loaded: Loaded, lost: {id,section}[] }
---@field save fun(key: ReviewKey, base: ReviewDoc, mine: ReviewDoc, cb) -> { doc, conflicts, lost: {id,section}[] }
---@field claim_submission fun(key, claim: SubmissionClaim, cb) -> ClaimOutcome   -- under the lock on the fresh file, one write (AD-5)
---@field settle_submission fun(key, s: SubmissionSettle, cb) -> { doc }         -- the same; review_doc.settle on the fresh file
---@field commit_prs_get fun(sha: Sha, cb) ; commit_prs_put fun(sha: Sha, prs: PrRef[], cb)
-- callers: orchestrator/review_state.lua (load, save, claim_submission, settle_submission) and orchestrator/history.lua (commit_prs_*) only
```

**Depends on:** Result, async, `vim.uv` fs and LuaJIT `ffi` (flock), path parsers

### Line mapping core

**Responsibility:** The pure arithmetic of PR hunks, drift, mapping and relocation (AD-6).
**Files:** `lua/lookout/types/mapping.lua`, `lua/lookout/core/hunks.lua`, `lua/lookout/core/drift.lua`, `lua/lookout/core/mapping.lua`, `lua/lookout/core/anchor.lua`
**Interface:**

```lua
---@class lookout.LineRange { first: integer, last: integer }    -- 1-based, first <= last
---@class lookout.PrHunk { old_start: integer, old_count: integer, new_start: integer, new_count: integer, new_lines: string[], old_lines: string[] }
---@class lookout.FileDiff { path: string, old_path: string?, status: "A"|"M"|"D"|"R"|"C", binary: boolean, hunks: lookout.PrHunk[] }
---@alias lookout.Translation { kind: "same", range: LineRange } | { kind: "moved", range: LineRange } | { kind: "changed", range: LineRange } | { kind: "gone", near: integer }
---@alias lookout.Mapping { kind: "exact", range: LineRange } | { kind: "nearby", range: LineRange } | { kind: "insert", after: integer }
---@class lookout.LinesAnchor { range: LineRange, snapshot: string[] }
---@alias lookout.Relocation { kind: "anchored", range: LineRange } | { kind: "drifted", range: LineRange } | { kind: "outdated" }   -- never stored
hunks.parse(diff_text: string) -> lookout.FileDiff[]
drift.compute(old: string[], new: string[]) -> Drift ; drift.identity(n) ; drift.compose(a, b) -> Drift
drift.translate_range(d, r) -> Translation ; drift.translate_line(d, n) -> { kind: "same"|"moved"|"changed"|"gone", line: integer }
mapping.map_hunk(h: PrHunk, d: Drift, buf_len: integer) -> Mapping   -- same/moved → exact; changed/gone → nearby (clamped); old_count 0 → insert
anchor.relocate(a: LinesAnchor, d: Drift) -> Relocation               -- same → anchored, moved → drifted, any changed/gone → outdated
```

**Depends on:** none (pure; `vim.text.diff` with a `vim.diff` fallback)

### Session (per repository)

**Responsibility:** Repository facts, the PR index lifecycle (LC-2), single-flight refresh, the `refreshed` event; builds the ObjectStore and drives its changed-head fetch and pruning (AD-1, AD-13, AD-18, AD-23). HunkCache serves the overlay's hunks.
**Files:** `lua/lookout/orchestrator/session.lua`, `lua/lookout/orchestrator/hunk_cache.lua`, `lua/lookout/shell/ports.lua`, `lua/lookout/core/index_machine.lua`, `lua/lookout/core/repo.lua`, `lua/lookout/core/gh_parse.lua`
**Interface:**

```lua
---@class lookout.PrIndex { prs: PrSummary[], total_open: integer, shown: integer }   -- shown = min(total_open, max_prs), most recent kept
---@alias lookout.IndexState
---| { kind: "empty" }
---| { kind: "fresh", index: lookout.PrIndex, at: integer, tried_at: integer }
---| { kind: "stale", index: lookout.PrIndex, at: integer, tried_at: integer, error: lookout.LoudError }
---| { kind: "failing", tried_at: integer, error: lookout.LoudError }
---| { kind: "off", reason: lookout.QuietError }
---@alias lookout.IndexEvent
---| { kind: "succeed", index: lookout.PrIndex, at: integer }
---| { kind: "fail", error: lookout.LoudError, at: integer }
---| { kind: "switch_off", reason: lookout.QuietError }
---| { kind: "reset" }
---@alias lookout.RefreshDecision { kind: "go", reset: boolean } | { kind: "skip" } | { kind: "gated", reset_at: integer }
index_machine.transition(s: IndexState, e: IndexEvent) -> { ok: true, state: IndexState } | { ok: false, illegal: { from: string, event: string } }
index_machine.decide(s: IndexState, reason: "focus"|"enter"|"manual", now: integer, ttl_s: integer) -> RefreshDecision
index_machine.age_minutes(s: IndexState, now: integer) -> integer?
---@class lookout.SessionPorts { git: GitPort, gh: GhPort, now: fun(): integer, notify: NotifyFn, background: BackgroundFn, log: LogPort, config: Config }
ports.session_ports(config: Config) -> SessionPorts      -- real adapters armed with config.timeouts; notify.line, notify.background; now = os.time at call time
ports.local_git(git: GitPort) -> LocalGitPort
Session.for_dir(cwd, ports: SessionPorts, cb) -> Session  -- one per git common dir; builds ObjectStore.new(facts, { git = ports.git, background, log }), keeps only ports.git.facts
session:facts() -> RepoFacts ; session:index_state() -> IndexState ; session:objects() -> ObjectStore ; session:choice() -> SessionChoice (pending | chosen{facts} | failed{error}), total
session:refresh(reason: "focus"|"enter"|"manual", cb?)    -- returns at once; single-flight (joins); decide; on go: gh.open_prs → transition →
                                                          -- objects:sync_heads(changed) → objects:prune(index) → refreshed;
                                                          -- gated manual → cb(rate_limited{reset_at}), no gh call
session:on_refreshed(fn) -> unsubscribe
HunkCache.new(session) ; hunk_cache:hunks(pr, path, cb) -> { merge_base: Sha, diff: FileDiff, base_lines: string[] }   -- cached by (HEAD, pr head, path)
```

**Depends on:** adapters, ObjectStore, Result, async, Line mapping core

### ObjectStore (per repository)

**Responsibility:** Every object read and fetch of the repository: recorded PR OIDs, the serialized, joined fetch queue, FR-074's refetch (owner of the object-refetch rule), pinning, ref pruning (AD-14, AD-22, AD-23).
**Files:** `lua/lookout/orchestrator/object_store.lua`, `lua/lookout/core/object_need.lua`
**Interface:**

```lua
---@alias lookout.ObjectNeed
---| { kind: "pr", pr: integer }
---| { kind: "oids", oids: Sha[] }                 -- non-empty
---| { kind: "pr_oids", pr: integer, oids: Sha[] } -- non-empty
need.pr(n) -> ObjectNeed ; need.oids(shas) -> Result<ObjectNeed> ; need.pr_oids(n, shas) -> Result<ObjectNeed>   -- empty → local_failed{op = "object_need"}
---@class lookout.ObjectReads { show, diff, diff_files, log, merge_base, rev_list_count, is_ancestor, check_attr, blame_line }  -- GitPort's signatures
ObjectStore.new(facts: RepoFacts, ports: { git: GitPort, background: BackgroundFn, log: LogPort }) -> ObjectStore
objects:fetch_pr(pr, oids: { head: Sha, base: Sha? }, cb)   -- fetches refs not at their OIDs; records the OIDs
objects:sync_heads(changed: { pr: integer, head: Sha }[], cb)  -- background fetches of at most 50 refspecs each (FR-103, AD-23)
objects:read_objects(need, read: fun(cb), cb)   -- FR-074 (AD-22): one refetch through the queue on object_missing, one re-run;
                                                -- a timeout or other read failure is answered as is, with no refetch
objects:reads(need) -> ObjectReads              -- every method through read_objects; the only object reads in lookout
objects:pin(need) / unpin(need) ; objects:pinned(n) -> boolean ; objects:prune(index: PrIndex, cb) ; objects:drop_reviewed(n, cb)   -- CAS deletes (AD-14)
-- private fetch(specs, priority: "user"|"background", cb): joins an identical set in flight or queued, else waits; one git fetch at a time; user first (AD-23)
```

**Depends on:** git adapter, Result, async, Notifications (`background` port), core/object_need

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
Overlay.new(session, hunks: HunkCache, ports) ; :buf_enter(bufnr) ; :buf_changed(bufnr) ; :buf_leave(bufnr) ; :toggle_virt_text()   -- each returns at once
:status(bufnr) -> string ; :prs_at(bufnr, line) -> PrSummary[] ; :peek(bufnr, line, i) -> Peek ; :touching(bufnr) -> PickerEntry[]
---@class lookout.PickerEntry { pr: PrSummary, text: string, preview: string[] }   -- "#n title · author · updated · +a −d"; preview precomputed (AD-11)
---@class lookout.PickerPort { pick: fun(entries: PickerEntry[], opts: { header: string? }, on_choice: fun(entry: PickerEntry?)) }
-- wiring/overlay.lua fires User LookoutOverlayChanged { bufnr } after every draw or clear, and LookoutRefreshed after every refresh outcome
```

**Depends on:** Session, HunkCache, Line mapping core, async (Generations per bufnr)

### Review targets

**Responsibility:** Parse `:Review` arguments, choose the default target, build PR targets from their state, order the pick list (FR-020 to FR-024, FR-076), resolve requests (AD-25).
**Files:** `lua/lookout/types/target.lua`, `lua/lookout/core/target.lua`, `lua/lookout/core/repo.lua`, `lua/lookout/orchestrator/targets.lua`
**Interface:**

```lua
---@alias lookout.RevArg { kind: "full", sha: Sha } | { kind: "short", rev: string }   -- AD-8
---@alias lookout.TargetRequest { kind: "default" } | { kind: "pr", number: integer } | { kind: "commit", rev: RevArg } | { kind: "since", rev: RevArg? }
---@alias lookout.ReviewCommand { kind: "open", request: TargetRequest } | { kind: "pick" } | { kind: "worktree" } | { kind: "refresh" }
---| { kind: "close" } | { kind: "done" } | { kind: "invalid", text: string, usage: string }
---@alias lookout.PrMode { kind: "snapshot" } | { kind: "checked_out", root: string, private: boolean, local_only: integer, pr_only: integer }
---@alias lookout.ReviewTarget
---| { kind: "open_pr", pr: PrCore, mode: PrMode }                    -- base, head = pr.base_oid, pr.head_oid (AD-27)
---| { kind: "merged_pr", pr: PrCore, merged_by: Actor, merged_at: integer }
---| { kind: "closed_pr", pr: PrCore, closed_by: Actor, closed_at: integer }
---| { kind: "commit", sha: Sha, parent: Sha?, subject: string, message: string, author: string }
---| { kind: "since_last_look", branch: string, from: Sha, to: Sha, groups: MergedPrGroup[] }
---| { kind: "branch", branch: string, base_branch: string, merge_base: Sha, root: string }   -- head = working tree incl. unsaved buffers
target.parse(args: string, repo: GitHubRepo) -> ReviewCommand   -- "#N"/≤6 digits → pr; same-repo URL → pr; ≥7 hex → commit
target.choose_default(facts: RepoFacts, current_pr: PrSummary?) -> "open_pr"|"since_last_look"|"branch"
target.of_detail(d: PrDetail, mode: PrMode?) -> ReviewTarget   -- only constructor of the PR variants; d.state becomes the variant
---@class lookout.PickList { header: string?, prs: PrSummary[] }
target.pick_list(index: PrIndex, viewer: string) -> PickList   -- review requested, then own, then rest (each updated desc);
                                                                -- header "showing <shown> of <total_open> open PRs" iff total_open > shown (FR-010)
target.hidden_line(index: PrIndex) -> string?    -- the same sentence, for health.lua
---@class lookout.TargetsPorts { gh: { pr: fun(n, cb), viewer: fun(cb) }, git: LocalGitPort, catch_up: fun(request, cb), config: Config }
Targets.new(objects: ObjectStore, ports: TargetsPorts)
targets:resolve(request: TargetRequest, cb) -> ReviewTarget   -- total; PR: gh.pr → of_detail → objects:fetch_pr → objects:pin; missing → pr_not_found;
                                                              -- commit (git.resolve_rev for short), since (catch_up), branch from Phase 7; draws nothing
```

**Depends on:** Result, ObjectStore; History only through the injected `catch_up` function (Phase 7)

### Review orchestrator, panel and panes

**Responsibility:** The review tab: open, dispatch, files and viewed state, inline and split diff, narrowing, interdiff, `gF`, private worktree, close, status, pick, refresh, key handlers (US4, US5, US10 to US13, FR-037); targets, reviewed head and document live in its collaborators (AD-24, AD-25).
**Files:** `lua/lookout/types/review.lua`, `lua/lookout/core/review.lua`, `lua/lookout/core/panel.lua`, `lua/lookout/core/inline.lua`, `lua/lookout/core/generated.lua`, `lua/lookout/orchestrator/review.lua`, `lua/lookout/orchestrator/reviewed.lua`, `lua/lookout/orchestrator/review_state.lua`, `lua/lookout/orchestrator/checkouts.lua`, `lua/lookout/shell/tab.lua`, `lua/lookout/shell/file_pane.lua`, `lua/lookout/shell/object_buf.lua`
**Interface:**

```lua
---@class lookout.FileEntry { path: string, old_path: string?, status: "A"|"M"|"D"|"R"|"C", additions: integer, deletions: integer, blob: Sha?, generated: boolean, threads: integer }
---@alias lookout.ViewedStatus "viewed" | "changed" | "unviewed"
---@class lookout.Baseline { reviewed: Sha, commits: integer, rebased: boolean }
---@alias lookout.ReviewedRef { kind: "none" } | { kind: "at_head" } | { kind: "behind", baseline: Baseline }   -- reviewed:read's answer (AD-20)
---@alias lookout.ReviewedHead { kind: "tracked", ref: ReviewedRef, recorded: boolean } | { kind: "untracked" }   -- tracked iff open_pr
---@alias lookout.ReviewView { kind: "full" } | { kind: "narrowed", sha: Sha } | { kind: "interdiff" }   -- interdiff only while ref is behind; from/to/rebased from its Baseline
---@class lookout.Review { target: ReviewTarget, files: FileEntry[], view: ReviewView, layout: "inline"|"split", folds: table<string, boolean>, expanded: table<string, true>, reviewed: ReviewedHead }
-- no viewed field: viewed marks are read from the tab's ReviewDoc (AD-24)
review_core.new(target, files) -> Review   -- the only constructor ; with_ref(r, ref) -> Review   -- a newly loaded head: recorded = false
review_core.should_record(r) -> boolean   -- tracked, not recorded, ref ~= at_head ; cas_old(r) -> Sha?   -- none → nil, behind → baseline.reviewed
review_core.status_of(r, doc, entry) -> ViewedStatus ; next_unviewed(r, doc, from) -> string? ; adjacent_file(r, from, dir: 1|-1) -> string?
review_core.summary(r, doc) -> string   -- "#142 · 3/7 · 1 draft"
---@alias lookout.ReviewEffect
---| { kind: "apply", changes: DocChange[] } | { kind: "record_reviewed" } | { kind: "render", what: "panel"|"file" } | { kind: "open_file", path: RepoPath, line: integer? }
---| { kind: "interdiff", paths: RepoPath[] } | { kind: "goto_worktree", path: RepoPath, line: integer } | { kind: "open_url", url: string } | { kind: "refresh" } | { kind: "close" }
review_core.decide(r, doc, action: ReviewActionId, ctx: { line: integer, panel: PanelAction?, now: integer }) -> { review: Review, effects: ReviewEffect[] }
-- every Review action but ]c/[c (file_pane): <Space> → apply put/delete_viewed, record_reviewed if should_record, render, open next unviewed;
-- <CR>/<BS>; t; =; ]f [f ]u; gF; gx; i only while behind; R; q. Total over (view, ref, target kind) × action.
---@class lookout.PanelLine { text: string, spans: { col: integer, end_col: integer, hl: string }[], action: PanelAction?, fold: string? }
---@alias lookout.PanelAction
---| { kind: "file", path: string } | { kind: "hunk", path: string, line: integer }
---| { kind: "thread", id: string } | { kind: "draft", id: string } | { kind: "commit", sha: string } | { kind: "toggle", section: string }
---| { kind: "interdiff" } | { kind: "description" } | { kind: "generated" }
---@alias lookout.Checkout { kind: "snapshot" } | { kind: "checked_out", private: boolean, local_only: integer, pr_only: integer }
---@alias lookout.Byline                                        -- AD-19, AD-27
---| { kind: "open_pr", author: Actor, base: string, checks: ChecksState, checkout: Checkout, reviewed: { commits: integer, rebased: boolean }? }
---| { kind: "merged_pr", author: Actor, base: string, checks: ChecksState, merged_by: Actor, merged_at: integer }
---| { kind: "closed_pr", author: Actor, base: string, checks: ChecksState, closed_by: Actor, closed_at: integer }
---| { kind: "commit", short_sha: string, subject: string, author: string }
---| { kind: "branch", branch: string, merge_base_short: string }
---| { kind: "since_last_look", branch: string, from_short: string, to_short: string }
---@class lookout.PanelHeader { identity: string, byline: lookout.Byline }
review_core.header(r: Review, ctx: { now: integer }) -> PanelHeader   -- total over ReviewTarget
panel.render(r: Review, ctx: { header: PanelHeader, drafts, threads, outdated, notes, expanded_diffs: table<string, FileDiff>, commits: { sha, subject }[], now: integer }) -> PanelLine[]
---@class lookout.InlineRender { virt_lines: { above: integer, lines: string[] }[], added: integer[], words: { line: integer, col: integer, end_col: integer }[], folds: LineRange[], hunks: integer[] }
inline.render(base: string[], head: string[]) -> InlineRender   -- hunks ascending (]c / [c)
---@class lookout.ReviewPorts { git: LocalGitPort, view: ReviewViewPort, picker: PickerPort, keys: ReviewKeysPort, open_url: fun(url: string), notify: NotifyFn, now: fun(): integer, config: Config }
---@class lookout.ReviewDeps { session: Session, objects: ObjectStore, targets: Targets, reviewed: Reviewed, states: fun(key: ReviewKey, token: lookout.Token): ReviewState, checkouts: Checkouts, branch: BranchReview?, interdiff: Interdiff? }   -- the last two from Phase 7
Review.new(deps, ports) ; :open(req, at?) ; :close(tab) ; :pick() ; :worktree(tab) ; :status(tab) -> string ; :handle(tab) -> ReviewHandle
:dispatch(tab, action, ctx)   -- the handler of every Review action: review_core.decide, then its effects in order, the tab token called after each await
:note_review_work(tab)   -- AD-20
:on_open(fn: fun(h: ReviewHandle)) -> unsubscribe   -- published (AD-1); none before Phase 6: no threads or drafts, comment keys unregistered
---@class lookout.ReviewHandle { tab: integer, target: ReviewTarget, state: ReviewState, current: lookout.Token, note_review_work: fun() }   -- current: the tab's token
:buf_changed(bufnr)      -- event_order slot after Overlay:buf_changed; branch reviews of that file: branch:on_change → state:apply → render (FR-064)
:reload_state(tab)       -- FocusGained (every open tab) and R: state:reload() (AD-4 trigger 3)
-- open (returns at once): targets:resolve → states(key, token):load → on_open → reviewed:read → objects:reads → panel, token checked after each await;
-- needs: need.pr(n) for PRs, need.oids({ sha }) for a commit, need.oids({ merge_base }) for a branch (Targets
-- resolved that merge base itself through objects:reads(need.oids({ head, base_branch_tip })).merge_base). close: unpin, state:close(), checkouts:release(n).
-- wiring/review.lua fires User LookoutReviewChanged { tab, what } after every panel render, file render and state change
BranchReview.new(objects) ; branch:on_change(target, snapshot: BufferSnapshot, doc, cb) -> { diff: FileDiff, changes: DocChange[] }
Interdiff.new(objects) ; interdiff:compute(pr, baseline: Baseline, head: Sha, paths: RepoPath[], cb) -> { diffs: FileDiff[], rebased: boolean }

Reviewed.new(objects, ports: { git: LocalGitPort, background: BackgroundFn })     -- draws nothing
reviewed:read(pr, head, cb) -> ReviewedRef
reviewed:record(pr, head, old: Sha?, cb) -> { moved: true } | { moved: false, now: Sha? }

ReviewState.new(key, ports: { store: StorePort, rev_id: fun(): string, now: fun(): integer }, token: lookout.Token)
state:load(cb) -> Loaded ; state:reload(cb) ; state:loaded() -> Loaded
state:apply(changes: DocChange[], cb) -> ReviewDoc   -- review_doc.apply, then store.save(key, base, mine); readonly → local_failed
state:claim_submission(claim: SubmissionClaim, cb) -> ClaimOutcome ; state:settle_submission(s: SubmissionSettle, cb) -> ReviewDoc
state:threads() ; state:set_threads(threads)   -- store ops queued per tab (AD-24)
state:subscribe(fn: fun(doc, why: "loaded"|"saved"|"reloaded"|"threads")) -> unsubscribe ; state:close()

---@class lookout.CheckoutsPorts { git: LocalGitPort, notify: NotifyFn, background: BackgroundFn, config: Config }   -- no view port
Checkouts.new(session, ports) ; :create(pr, head, cb) -> { root } ; :kept_dirty() -> string[]
:cleanup_closed(open, cb)   -- on refreshed: clean checkouts of closed PRs, skipping objects:pinned(n) (an open tab's buffers live there) ; :release(n, cb)   -- Review:close
```

**Depends on:** Session, ObjectStore, Review targets, Line mapping core, Store, Review keys and help, Safe display

### Review keys and help

**Responsibility:** One declaration of review-tab actions and keys, binding on every tab buffer, handler registration, `g?` help (FR-037, FR-075, AD-17).
**Files:** `lua/lookout/core/review_keys.lua`, `lua/lookout/shell/review_keys.lua`, `lua/lookout/shell/help_view.lua`, `lua/lookout/core/urls.lua`
**Interface:**

```lua
---@alias lookout.ReviewActionId
---| "next_hunk" | "prev_hunk" | "next_file" | "prev_file" | "next_unviewed" | "next_thread" | "prev_thread" | "thread_peek"
---| "goto_worktree" | "toggle_layout" | "browse" | "help" | "submit" | "refresh" | "interdiff" | "caught_up" | "expand_diff"
---| "toggle_viewed" | "open" | "widen" | "close" | "comment" | "suggest" | "file_comment" | "copy_notes"
---@class lookout.ReviewKeySpec { id: ReviewActionId, lhs: string, desc: string, buffers: ReviewBufKind[], worktree_lhs: string?, targets: string[]? }   -- ReviewBufKind = "panel"|"object"|"worktree"|"thread"; worktree_lhs for comment, suggest, file_comment, toggle_layout (AD-17)
review_keys.SPECS -> ReviewKeySpec[]   -- defaults: ]c [c ]f [f ]u ]t [t K gF t gx g? s R i D = <Space> <CR> <BS> q c S C y
review_keys.resolve(specs, user_keys: table<ReviewActionId, string|false> & { worktree: table<ReviewActionId, string|false>? }) -> { lhs: string, buf_kind: ReviewBufKind, spec: ReviewKeySpec }[]
review_keys.help_lines(resolved, registered: table<ReviewActionId, true>, target_kind: string) -> string[]
---@class lookout.ReviewKeysPort { register: fun(id, handler: fun(ctx: { tab, buf_kind, line, action: PanelAction? })), attach: fun(tab, bufnr, buf_kind), help: fun(tab) }
urls.pr(repo, n) ; urls.commit(repo, sha) ; urls.blob(repo, sha, path, line?) ; urls.compare(repo, base, branch) ; urls.thread(repo, raw) -> string?
```

**Depends on:** Config, Safe display

### Safe display

**Responsibility:** The single way lookout puts text in buffers it creates (AD-8); owner of the safe-display rule.
**Files:** `lua/lookout/shell/safe_buf.lua`, `lua/lookout/core/text.lua`
**Interface:**

```lua
text.sanitize(s) -> string   -- strips control chars except \t (ESC, CR, NUL, DEL, C1)
text.single_line(s) -> string ; text.fence_for(s) -> string
safe_buf.create(opts: { name: string?, filetype: string?, kind: "scratch"|"acwrite", float: table? }) -> { bufnr, win? }
-- modeline=false, swapfile=false, buftype=nofile|acwrite, bufhidden=wipe, b:lookout_safe=true
safe_buf.load_named(name) -> integer   -- fugitive:// buffers: global 'modeline' off during the load (Neovim applies modelines while loading)
safe_buf.set_lines(bufnr, first, last, lines) ; safe_buf.chunks(parts) ; safe_buf.virt_lines(lines)   -- all sanitized
```

**Depends on:** none

### Comments orchestrator

**Responsibility:** Drafts, composer, threads (read, reply, resolve), refused replies, local notes, submission via LC-1 (US6 to US8, FR-058, FR-107).
**Files:** `lua/lookout/types/comments.lua`, `lua/lookout/types/submit.lua`, `lua/lookout/core/drafts.lua`, `lua/lookout/core/threads.lua`, `lua/lookout/core/submit.lua`, `lua/lookout/core/submit_machine.lua`, `lua/lookout/core/notes.lua`, `lua/lookout/orchestrator/comments.lua`, `lua/lookout/shell/thread_view.lua`, `lua/lookout/shell/composer.lua`, `lua/lookout/shell/submit_view.lua`
**Interface:**

```lua
---@alias lookout.Side "LEFT" | "RIGHT"
---@alias lookout.FileDraft { kind: "file", id: string, path: RepoPath, side: Side, commit: Sha, body: string }
---@alias lookout.LineDraft
---| { kind: "line", id: string, path: RepoPath, side: Side, commit: Sha, line: integer, snapshot: string[], body: string }
---| { kind: "range", id: string, path: RepoPath, side: Side, commit: Sha, range: LineRange, snapshot: string[], body: string }
---| { kind: "suggestion", id: string, path: RepoPath, commit: Sha, range: LineRange, snapshot: string[], replacement: string[], body: string }   -- RIGHT
---@alias lookout.Draft lookout.FileDraft | lookout.LineDraft
---@alias lookout.NoteRev { kind: "commit", sha: Sha } | { kind: "worktree" }
---@alias lookout.FileNote { kind: "file", id: string, path: RepoPath, rev: NoteRev, body: string }
---@alias lookout.LinesNote { kind: "lines", id: string, path: RepoPath, rev: NoteRev, range: LineRange, snapshot: string[], body: string }
---@alias lookout.Note lookout.FileNote | lookout.LinesNote
---@alias lookout.PlacedDraft { kind: "file", draft: FileDraft } | { kind: "lines", draft: LineDraft, relocation: Relocation }   -- in memory only
---@alias lookout.PlacedNote { kind: "file", note: FileNote } | { kind: "lines", note: LinesNote, relocation: Relocation }
---@class lookout.RefusedReply { id: string, thread_id: string, action: "reply"|"resolve"|"unresolve", text: string, reason: string }
---@alias lookout.SubmitState "idle"|"recorded"|"sent"|"posted"|"rejected"|"unknown"|"reconciling"|"replacing"
---@alias lookout.SubmitEvent
---| { kind: "record"|"send"|"succeed"|"reject"|"lose"|"reload"|"retry"|"match"|"replaced"|"reconcile_failed"|"clear" }
---| { kind: "unmatched", record: SubmissionRecord, queried_at: integer }   -- replacing iff queried_at ≥ record.settle_until
---| { kind: "claim_lost", existing: SubmissionRecord? }
---@alias lookout.SubmitStep { ok: true, state: SubmitState, wait_until: integer? } | { ok: false, illegal: { from: string, event: string } }
submit_machine.transition(s, e) -> SubmitStep ; submit_machine.hydrate(record: SubmissionRecord?) -> SubmitState
---@alias lookout.ReviewEvent "COMMENT" | "APPROVE" | "REQUEST_CHANGES"
---@class lookout.PermittedEvent { event: ReviewEvent, permitted: true }   -- built only by submit.allowed_events (owned rule)
---@class lookout.SubmissionRecord { id: string, login: string, pr: integer, commit: Sha, event: ReviewEvent, body: string, inline_count: integer, draft_revs: table<string, string>, fingerprint: string, started_at: integer, settle_until: integer }   -- no state (AD-5)
submit.settle_until(started_at, submit_ms) -> integer   -- started_at + ceil(submit_ms / 1000) + 30, stored at claim (AD-5)
submit.allowed_events(target: ReviewTarget, viewer: string) -> PermittedEvent[]   -- COMMENT only for own, merged_pr, closed_pr
submit.plan(drafts, placeable: table<string, { LEFT: table<integer,true>, RIGHT: table<integer,true> }>, choice: PermittedEvent, body) -> SubmitPlan   -- { inline, to_body, body_final, fingerprint, event: PermittedEvent }
submit.match(record, reviews: ReviewSummary[]) -> ReviewSummary?
gh_mutation.submit_review(plan: SubmitPlan, ids) -> { argv, stdin }   -- event = plan.event.event; refuses a non-PermittedEvent
drafts.place(d, drift?) -> PlacedDraft ; drafts.place_all(drafts, drifts) -> PlacedDraft[] ; drafts.resume(drafts, path, range, side) -> Draft?
notes.place(n, drift?) -> PlacedNote ; notes.markdown(notes, quote: fun(path, range): string[]) -> string
---@class lookout.CommentsPorts { gh: CommentsGhPort, view: CommentsViews, hover: fun(), new_id: fun(): string, notify: NotifyFn, log: LogPort, now: fun(): integer, config: Config }   -- log: the Session's log, where an unknown submission outcome's cause is written
-- no StorePort, no GitPort: the document through handle.state (AD-24), objects through the ObjectStore; handle.current() after every await
Comments.new(objects, ports) ; Comments.attach(review_handle) ; :compose(tab, { path, range?, side, kind }) ; :save(draft) ; :discard(id)
:threads_at(tab, path, line) ; :open_thread(tab, id) ; :reply(tab, id, text) ; :toggle_resolved(tab, id) ; :submit(tab) ; :confirm(tab, choice: PermittedEvent, body) ; :copy_notes(tab)
-- on every fan-out the submit state is hydrate(live submission record) unless this tab is in recorded, sent, reconciling or replacing
---@alias lookout.SubmissionClaim { kind: "new", record: SubmissionRecord } | { kind: "replace", expected_id: string, record: SubmissionRecord }
---@alias lookout.ClaimOutcome { kind: "claimed", doc: ReviewDoc } | { kind: "record_exists", existing: SubmissionRecord, doc: ReviewDoc }
---| { kind: "record_changed", existing: SubmissionRecord?, doc: ReviewDoc } | { kind: "drafts_changed", doc: ReviewDoc }
-- reads: a draft's commit file via objects:reads(need.pr_oids(n, <drafts' commits>)) (need.pr(n) with none); the -U3 diff for placeable lines;
-- body-bound quotes from the stored snapshot (FR-105). Placement runs when the tab loads a head ≠ a draft's commit (open, R).
```

**Depends on:** Review handle, Store (via ReviewState), Line mapping core, adapters

### History orchestrator

**Responsibility:** Blame to PR (cached forever); catch-up since the last look: its target (`history.catch_up`), first-use start choice, done (US9, US11).
**Files:** `lua/lookout/types/history.lua`, `lua/lookout/core/history.lua`, `lua/lookout/orchestrator/history.lua`
**Interface:**

```lua
---@class lookout.PrRef { number: integer, title: string, author: Actor, base_ref: string, merged_at: integer? }
---@alias lookout.BlameAnswer { kind: "pr", pr: PrRef, commit: Sha } | { kind: "commit", commit: Sha, summary: string }
---@class lookout.MergedPrGroup { pr: PrRef?, commit: Sha, files: FileEntry[] }   -- pr nil: a direct push
history_core.parse_blame(porcelain) -> Sha? ; history_core.parse_fugitive_blame_line(line) -> string?
history_core.choose_pr(prs, default_branch) -> PrRef? ; history_core.group(commits, prs_by_commit) -> MergedPrGroup[]
history_core.rebased(is_ancestor: boolean) -> boolean ; history_core.recent_merges(log) -> RecentMerge[]
---@class lookout.HistoryPorts { git: LocalGitPort, gh: GhPort, store: StorePort, picker: PickerPort, notify: NotifyFn, now: fun(): integer }   -- store: commit-prs cache only
History.new(objects, ports) ; :blame(bufnr_snapshot, line, cb) -> BlameAnswer   -- git.resolve_rev(HEAD) → blame_line via objects:reads(need.oids({ head }))
History.catch_up(request: { branch, from? }, cb) -> ReviewTarget   -- published; last-look ref or a start pick; range log via objects:reads(need.oids({ from }))
:done(target, cb)   -- D and :Review done: CAS update of refs/lookout/last-look/<branch>
```

**Depends on:** Session, ObjectStore, Store; only the types of `types/target.lua` (no module cycle with Targets)

### Setup, health, log, integrations

**Responsibility:** The public face, configuration, health report, log view, and the optional relay and fugitive bridges.
**Files:** `lua/lookout/init.lua`, `lua/lookout/core/config.lua`, `lua/lookout/health.lua`, `lua/lookout/core/log.lua`, `lua/lookout/shell/log_view.lua`, `lua/lookout/types/relay.lua`, `lua/lookout/core/relay_item.lua`, `lua/lookout/shell/relay.lua`, `lua/lookout/shell/fugitive.lua`
**Interface:**

```lua
require("lookout").setup(opts)            -- idempotent; invalid config → one message, defaults kept; real ports, no overrides
require("lookout").overlay_status() -> string ; require("lookout").review_status() -> string
:Review [args] ; :Lookout log             -- every autocmd, key and command callback returns before the work it starts completes (NFR-001)
-- config: { keys = { next_pr = "]p", prev_pr = "[p", peek = "<leader>rp", picker = "<leader>rP", toggle_virt_text = "<leader>rv",
--   blame_pr = "<leader>rb", <every ReviewActionId>, worktree = { comment = "<leader>rc", suggest = "<leader>rS", file_comment = "<leader>rC", toggle_layout = "<leader>rt" },
--   views = { peek, thread, composer, submit, help, log } (AD-17); each remappable or false }, include_drafts = true, max_prs = 200, ttl_s = 120, debounce_ms = 150,
--   timeouts = { gh_ms = 30000, fetch_ms = 120000, git_ms = 10000, submit_ms = 60000 }, repos = { [key] = "remote" | "owner/name" },
--   virt_text = true, generated = { lockfiles = { ... } } }
---@alias lookout.RelayContext                                   -- types/relay.lua (CT-12); total over ReviewTarget (AD-10)
---| { kind: "pr", number: integer, title: string, author: Actor, base: Sha, head: Sha }
---| { kind: "catch_up", branch: string, from: Sha, to: Sha, prs: { number: integer, title: string, author: Actor }[] }   -- empty = direct pushes only
---| { kind: "branch", branch: string, base_branch: string, merge_base: Sha }
---| { kind: "commit", sha: Sha, parent: Sha?, subject: string, author: string }
---@class lookout.RelaySelection { path: RepoPath, range: LineRange, lines: string[], on_disk: boolean }
relay_item.context(target, path) -> RelayContext ; relay_item.context_line(ctx, path) -> string
relay_item.items(ctx, selection) -> relay.Item[] ; relay_item.quote_github(author, text) -> string   -- "Written by @<author> on GitHub, not by me:" + fence
```

**Depends on:** every orchestrator and adapter

---

## Data Flow

```
Overlay:  FocusGained/BufEnter or :Review refresh → session:refresh (returns at once; single-flight) → decide → skip | gated | go
          → gh.open_prs → gh_parse → PrIndex → transition → objects:sync_heads ; objects:prune → refreshed (LookoutRefreshed, Checkouts:cleanup_closed)
          → per visible buffer and touching PR (not the branch's own): hunk_cache:hunks → drift → map_hunk → overlay_core.build → draw if token → LookoutOverlayChanged
          TextChanged/I → debounce 150 ms → Overlay:buf_changed (drift only) → Review:buf_changed (branch reviews) → state:apply
Review:   :Review args → target.parse → targets:resolve (gh.pr → of_detail → fetch_pr → pin) → states(key, token):load → on_open
          → objects:reads (diff_files, check_attr, log) → reviewed:read → header → panel.render → tab (LookoutReviewChanged panel)
          → open file → objects:reads show → inline.render → file_pane (LookoutReviewChanged file)
          key → decide → effects (apply, record_reviewed → reviewed:record, render, …) ; FocusGained/R → state:reload → fan-out
Comments: c/S/C → composer → state:apply({ put_draft }) ; head ≠ draft commit → objects:reads → drafts.place_all (in memory)
          s, idle: allowed_events → plan → submit view → confirm → claim new → record → send → gh.submit_review
                 → succeed: settle posted | reject: settle rejected | lose: record kept (unknown)
          s, unknown: retry → reconciling → gh.my_reviews → match: settle posted | unmatched{record, queried_at}
                 → before settle_until: unknown, nothing sent | after: replacing → claim replace → replaced → send ; lost claim → hydrate(existing)
History:  <leader>rb → objects:reads blame_line → commit_prs cache | gh.commit_prs → choose_pr → peek
          :Review since / default → targets:resolve → history.catch_up → last-look ref | recent-merge pick → log → groups ; done / D → CAS last-look
Objects:  objects:reads(need) → read_objects → read ; object_missing → fetch queue (join or wait) → one git fetch → one re-run → answer | object_missing (background)
Notices:  notify.line → single_line(sanitize) → vim.notify ; notify.background → core/notice (once per kind) → line
```

Transforms between I/O steps are pure core functions; every I/O step returns a `Result` through `async.await` (process exits resume through `vim.schedule` in `shell/process.lua`), after which the orchestrator calls its token.

---

## Lifecycles

### LC-1: Review submission

**Machine file:** `lua/lookout/core/submit_machine.lua`
**Kind:** typed-reducer
**States:** idle, recorded, sent, posted, rejected, unknown, reconciling, replacing

| Event | From | To |
|---|---|---|
| record | idle | recorded |
| send | recorded | sent |
| succeed | sent | posted |
| reject | sent | rejected |
| lose | sent | unknown |
| reload | recorded, sent, unknown | unknown |
| retry | unknown | reconciling |
| match | reconciling | posted |
| unmatched | reconciling | replacing, unknown |
| replaced | replacing | recorded |
| claim_lost | idle, replacing | unknown, idle |
| reconcile_failed | reconciling, replacing | unknown |
| clear | posted, rejected | idle |

- Semantics are AD-5's. `record` follows only a won `new` claim, `replaced` only a won `replace` claim, so `send` is reached only through a claim.
- `retry` always enters `reconciling` (the query first, AS-051). `unmatched{record, queried_at}` enters `replacing` only when `queried_at ≥ record.settle_until` (stored at claim time), else `unknown` with `wait_until = settle_until`; nothing else enters `replacing`.
- Failure exits: `sent` → `lose`; `reconciling` → `reconcile_failed`; `replacing` → `claim_lost` or `reconcile_failed`; `recorded` does no I/O. `claim_lost{existing?}` goes to `hydrate(existing)`.
- `hydrate(record?)`, in the machine file: `idle` with no live record, else `transition(recorded, reload)` = `unknown`; Comments takes its start state only from it. `posted` and `rejected` are followed by `settle_submission`; records hold no state.
- Property tests: no undeclared transition accepted; `hydrate`, repeated as restarts do, lands where `retry` is legal; `unmatched` never yields `replacing` before `record.settle_until`, for random records and clocks; from `sent`, `reconciling` and `replacing` every failure event is legal and leaves no state awaiting I/O. `SubmitState`/`SubmitEvent` are declared in `types/submit.lua` (CT-7); `orchestrator/comments.lua` branches only on the returned step.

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

- `succeed` carries the index and time; `fresh` records `at` and `tried_at`.
- `fail` carries a `LoudError` (`rate_limited` included). `stale` keeps the last good index and `at` (statusline `· stale Nm` via `age_minutes`, FR-012, SC-007); `failing` has no index: nothing drawn, empty status.
- `switch_off` carries a `QuietError`; `off` draws and notifies nothing (FR-073); a quiet `fail` or loud `switch_off` is illegal.
- `reset` comes only from a manual `:Review refresh` in `off` (installing `gh` turns the overlay back on without a restart).
- `decide(state, reason, now, ttl_s)`, in the machine file: `off` → `go{reset = true}` for `manual`, else `skip`; a `stale` or `failing` state with `rate_limited` and `now < reset_at` → `gated{reset_at}` for every reason (AD-13); `enter` → `skip` while `now - tried_at < ttl_s` (NFR-004); otherwise `go{reset = false}`.
- `orchestrator/session.lua` applies transitions and asks `decide`; `core/overlay.lua`'s `status` reads `age_minutes`. Types in `types/overlay.lua` (CT-2).

---

## Invariants

### INV-1: The functional core performs no I/O

**Tier:** advisory
**Owner module:** none
**Unowned reason:** A prohibition over every file in lua/lookout/core/, with no implementation to home. Loom's linter does not read Lua, so the project suite's tests/core/purity_spec.lua scans for it instead.
**Statement:** No file under lua/lookout/core/ references vim.api, vim.fn, vim.system, vim.uv, vim.loop, vim.schedule, vim.defer_fn, vim.cmd, vim.notify, vim.ui, vim.keymap, vim.bo, vim.wo, vim.b, vim.w, vim.g, vim.o, vim.opt, io., os.time, os.date, os.getenv or math.random. Pure helpers (vim.text.diff / vim.diff, vim.json, vim.tbl_*, vim.list_*, vim.split, vim.startswith, vim.deep_equal, vim.inspect) are allowed. Time, ids and randomness arrive as parameters.

### INV-2: No comment is written on behalf of an agent

**Tier:** advisory
**Owner module:** none
**Unowned reason:** A prohibition (FR-153, OOS-001); no module implements it, every comment path must simply not take agent output.
**Statement:** Draft bodies, thread replies and review bodies come only from text the person typed in a lookout composer, thread reply area or submit body. Nothing received from relay or any agent reaches orchestrator/comments.lua or core/gh_mutation.lua.

---

## Owned rules (project-suite matrix specs)

Each rule is applied at two or more entry points through one implementation, the owner. The table stands in for owned `## Invariants` entries, which Loom cannot yet verify for Lua (AD-9, a recorded deviation); each row maps onto a future `INV-N`. Each matrix spec drives the rule through the owner and every sibling, one row each, plus a catch-all row failing when a site outside the table applies the rule itself. A Task that adds or changes a sibling depends on the owner's Task and updates the sibling's row; each matrix spec lands with its owner, no later than the first Wave changing a sibling.

| Rule | Owner | Siblings | Matrix spec |
|---|---|---|---|
| Git writes stay inside `refs/lookout/*` and `<common>/lookout/worktrees/`; no command touches the user's branches, tags, index, stash or working tree (FR-070, NFR-011) | `lua/lookout/core/gitcmd.lua` | `shell/git.lua` (runs only gitcmd specs), `orchestrator/object_store.lua` (`fetch_pr`, `sync_heads`, refetch, `prune`, `drop_reviewed`), `orchestrator/reviewed.lua`, `orchestrator/checkouts.lua`, `orchestrator/history.lua` (last-look) | `tests/matrix/git_write_confinement_spec.lua` |
| Every line translation through local or head changes uses drift (FR-053, SC-001) | `lua/lookout/core/drift.lua` (the only caller of `vim.text.diff`/`vim.diff`) | `core/mapping.lua`, `core/anchor.lua`, `core/drafts.lua`, `core/notes.lua`, `core/inline.lua` (pairing, word spans), `orchestrator/review.lua` (gF), `orchestrator/branch_review.lua` (viewed marks, notes) | `tests/matrix/drift_translation_spec.lua` |
| Approve and Request changes are impossible on one's own, merged or closed PRs (FR-055, NFR-013) | `lua/lookout/core/submit.lua` (`allowed_events`, the only constructor of `PermittedEvent`) | `shell/submit_view.lua` (offers only its values), `orchestrator/comments.lua` (passes the chosen one on; the replace looks the record's event up in it), `core/gh_mutation.lua` (takes only the plan's `PermittedEvent`) | `tests/matrix/submit_events_spec.lua` |
| Persisted writes go through lock, merge, tmp and rename (FR-101, NFR-020, NFR-023) | `lua/lookout/shell/store.lua` | `orchestrator/review_state.lua` (every review-document write: viewed marks incl. branch-review relocation, drafts, notes, refused replies, both claims, both settles), `orchestrator/history.lua` (commit-prs cache) | `tests/matrix/store_writes_spec.lua` |
| Work for a left buffer or a closed review is discarded, never drawn (NFR-006, AS-020) | `lua/lookout/async.lua` (`Generations`, `lookout.Token`) | `orchestrator/overlay.lua` (per bufnr), `orchestrator/review.lua` (per tab: after `targets:resolve`, `reviewed:read`, edits, `branch:on_change`, the reload fan-out, the reopen after `Checkouts:create`, every awaited effect, `interdiff:compute`), `orchestrator/review_state.lua` (no fan-out after a late store answer), `orchestrator/comments.lua` (every gh answer after close, via `handle.current`), `orchestrator/history.lua` (blame after the buffer is left). **Named exemptions:** `session.lua`, `object_store.lua`, `hunk_cache.lua`, `checkouts.lua`, `targets.lua`, `reviewed.lua`, `branch_review.lua`, `interdiff.lua` | `tests/matrix/stale_work_spec.lua` |
| Text lookout puts on screen in buffers it creates is sanitized and shown with modelines off (AD-8) | `lua/lookout/shell/safe_buf.lua` | `shell/overlay_view.lua`, `shell/peek.lua`, `shell/picker.lua`, `shell/picker_telescope.lua`, `shell/log_view.lua`, `shell/tab.lua`, `shell/file_pane.lua`, `shell/object_buf.lua`, `shell/help_view.lua`, `shell/thread_view.lua`, `shell/composer.lua`, `shell/submit_view.lua`, `shell/fugitive.lua` | `tests/matrix/safe_display_spec.lua` |
| Every notification is one line with no control character other than `\t` (AD-8) | `lua/lookout/shell/notify.lua` (`line`) | `core/result.lua` (`describe`), `core/store_merge.lua` (`describe_lost`), `shell/ports.lua` (binds `notify.line` into `SessionPorts`), `init.lua` (everywhere else and `on_lost`) | `tests/matrix/notify_text_spec.lua` |
| A background failure notifies once per kind per Neovim session (FR-072, AS-016, AD-13) | `lua/lookout/shell/notify.lua` (`background`, over `core/notice.lua`) | `orchestrator/session.lua` (refresh failures), `orchestrator/object_store.lua` (`object_missing`, failed refetch), `orchestrator/reviewed.lua` (a failed record), `orchestrator/checkouts.lua` (cleanup failures), `shell/ports.lua` and `init.lua` (bind it) | `tests/matrix/background_notice_spec.lua` |
| On a missing git object, refetch once, then report `object_missing` (FR-074, AS-019, AD-22) | `lua/lookout/orchestrator/object_store.lua` (`read_objects` via `objects:reads`; it alone holds the recorded OIDs and the fetch queue, AD-23) | `hunk_cache.lua` (`hunks`); `targets.lua` (commit and parent; branch merge base); `reviewed.lua` (`rev_list_count`, `is_ancestor`); `review.lua` (PR base/head reads, file list, `check_attr`, content, commit list, narrow, divergence, `gF`, object-buffer lines, the read before a `fugitive://` name, `Checkouts:create`); `interdiff.lua`; `branch_review.lua` (merge-base content); `shell/object_buf.lua` and `shell/fugitive.lua` (show only what Review read); `comments.lua` (placement read, `-U3` placeable diff); `history.lua` (blame, catch-up log) | `tests/matrix/object_refetch_spec.lua` |

| Matrix spec | Sibling rows | Catch-all row |
|---|---|---|
| `git_write_confinement_spec` | Each sibling's write path in a temp repo, `process.run` wrapped to record argv: every git argv is one `gitcmd.classify` recognizes; refs written only under `refs/lookout/`, worktrees under `<common>/lookout/worktrees/`; `state_snapshot` unchanged. | Only `shell/git.lua` passes `exe = "git"` to `process.run`; only `core/gitcmd.lua` holds write subcommand literals (`fetch`, `update-ref`, `worktree`, and the forbidden `checkout`, `switch`, `reset`, `stash`, `branch`, `tag`, `commit`, `merge`, `rebase`, `push`, `gc`). |
| `drift_translation_spec` | The same edit scripts through mapping, anchor, drafts, notes, inline and `gF` agree with `drift.translate_range`. | `vim.text.diff` and `vim.diff` appear only in `core/drift.lua`. |
| `submit_events_spec` | Own, merged and closed PR fixtures: the view offers Comment only; a confirm passes only an offered value; an `APPROVE` record reconciled with no match in a merged-PR tab settles rejected and nothing posts; gh_mutation refuses a plan whose event is not a `PermittedEvent`. | Outside `types/`, the literals `APPROVE`, `REQUEST_CHANGES` and `permitted = true` appear only in `core/submit.lua` (`store_parse` checks a record's event against `submit.EVENTS`). |
| `store_writes_spec` | Each sibling's save under a concurrent second writer: locked, re-read through `store_parse`, merged, tmp and rename. ReviewState's row drives each `DocChange` kind, a `new` and a `replace` claim (won and lost) and both settles. | (1) File writes (`io.open` write modes, `vim.uv.fs_open`/`fs_write`/`fs_rename`/`fs_unlink`, `vim.fn.writefile`, `os.rename`, `os.remove`) and `flock` only in `shell/store.lua`. (2) `:load(`, `:save(`, `:claim_submission(`, `:settle_submission(` on a store only in `review_state.lua`; `commit_prs_get/put` only in `history.lua`. (3) `lookout.StorePort` is a field type only in ReviewState's ports and `HistoryPorts`. |
| `stale_work_spec` | Each sibling's flow with `LOOKOUT_SLOW_GIT` or the stand-in gh delaying the awaited step while the buffer is left or the tab closed: nothing drawn, no User event; Review's row includes `:Review worktree`; ReviewState's delays the store answer: no subscriber called; Comments' closes the tab mid-reply and mid-submit: no float, sign or notification. | (1) Every `orchestrator/*.lua` calling `async.await`, exemptions aside, obtains a `lookout.Token` (`gens:bump(`, or a parameter or field typed `lookout.Token`) and calls it after each await. (2) No exempt file names `view`, `safe_buf`, `nvim_buf_`, `nvim_win_` or `nvim_exec_autocmds`, or requires a `lookout.shell.` module. |
| `safe_display_spec` | Each sibling with hostile fixtures (ESC sequences, CR, NUL, DEL, C1, `vim: set …:` modelines at top and bottom): no line or virt-text chunk in lookout's namespaces holds a control char but `\t`; no modeline applied. | Dynamic: every non-file buffer created has `b:lookout_safe == true` and `modeline == false`. Static: `nvim_create_buf`, `nvim_buf_set_lines`, `nvim_buf_set_text` only in `shell/safe_buf.lua`; every `virt_text =`/`virt_lines =` in `shell/` takes a `safe_buf.` call. |
| `notify_text_spec` | `notify.line` with newlines and control characters gives the stand-in one clean line; `result.describe` of all 13 kinds with hostile fields; `describe_lost` with a hostile path; `session_ports(config).notify` is `notify.line`; through `setup`, hostile `reply_refused`/`submit_rejected` reasons and a lost-edit line arrive clean. | Static: `vim.notify` only in `shell/notify.lua`; every `notify` field in `types/` is `lookout.NotifyFn`; only `shell/ports.lua` and `init.lua` require `lookout.shell.notify`. Dynamic: every captured message is one clean line. |
| `background_notice_spec` | Each sibling raises its kind twice → one line; Session's then ObjectStore's `fetch_failed` → one line in all; a user action (`:Review refresh` gated, `:Review 999`) still shows its line every time; through `setup` and `session_ports`. | Static: `lookout.core.notice` required only by `shell/notify.lua`; `notify.background` bound only by `shell/ports.lua` and `init.lua`; every `background` field in `types/` is `lookout.BackgroundFn`. |
| `object_refetch_spec` | Each sibling's read with its object gone locally (ref deleted, pruned): origin serves it → one `git fetch` in the shim log, the read answers; origin lacks it → one refetch, then `object_missing{sha, pr?}`, one notice the first time, none for the next row. Parallel-miss row: three reads via `async.all` → one `git fetch`, all answer. The fugitive row (Phase 8) needs `tests/deps`. | (1) Outside `object_store.lua`, `shell/git.lua` and `shell/ports.lua`, no file calls `fetch` or an object-reading method on a `git` value; object reads appear only on a value from `objects:reads(`. (2) In `types/`, `lookout.GitPort` is a field type only in `SessionPorts` and the ObjectStore's ports; every other `git` field is `LocalGitPort`, which declares none of those methods. (3) `object_buf.lua` and `fugitive.lua` neither require `lookout.shell.git` nor call `process.run`. (4) `"pr_oids"` and `"oids"` appear only in `core/object_need.lua` and `object_store.lua`. |

**Stale-work exemptions.** The exempt modules draw nothing, hold no view port, and hand each result to a caller that checks its own token after the await: the Session and ObjectStore serve the repository and HunkCache (Overlay checks after `hunks`, Review after `fetch_pr` and every read); Checkouts answers `Review:worktree`, and its cleanup skips checkouts open tabs use (`objects:pinned`); Targets, Reviewed, BranchReview and Interdiff answer Review. `ReviewState` is a sibling: its fan-out calls subscribers that draw. Catch-all (2) fails once an exempt file gains a path to the screen.

---

## Contracts

All acceptance specs are Lua specs run by `tests/run.lua`. Every testcase name starts with the Requirement id it decides and a colon (`it("AS-001: …")`). Production modules are `require`d inside each `it`, so a missing module fails the testcase, not collection. Each `---@meta` types file declares its slice's cross-module ADTs once; implementation files never redeclare them. No Export bindings (AD-9). Every acceptance file keeps to Testing Strategy's time budget.

**Runtime seams (AD-9, AD-15).** Every acceptance file names each seam of its contract in its own code: `setup`, `nvim_exec_autocmds`, `nvim_feedkeys` (mode `"mx"`), `nvim_cmd` and `wait` for CT-2 to CT-14; `session_ports`, `for_dir` and `wait` for CT-15 and CT-16, which run below `setup`.

GitHub is reached only through the stand-in `tests/support/bin/gh` on `PATH`; its call log counts every GitHub effect. The git shim's log (`LOOKOUT_FAKE_GIT_LOG`) counts fetches and ref updates.

Acceptance lines anchor only FR and AS ids. The NFR and SC criteria a contract also decides are named in testcase descriptions next to the anchor:

| Contract | Also decides |
|---|---|
| CT-1 | SC-001 (the four mapping and relocation laws) |
| CT-2 | NFR-001 (overlay dispatch), NFR-003, NFR-004, NFR-006, SC-006, SC-007 |
| CT-5 | NFR-001 (`:Review` dispatch) |
| CT-6 | NFR-001 (reply, resolve, composer save) |
| CT-7 | NFR-001 (submit dispatch), NFR-013, NFR-021, NFR-022 (submit timeout), SC-003, SC-005 |
| CT-8 | NFR-020, NFR-023, SC-004 |
| CT-10 | NFR-001, NFR-010, NFR-011, NFR-022 (end to end), SC-002, SC-008 (13 kinds) |
| CT-12 | NFR-012 |
| CT-13 | NFR-002, NFR-005 (index refresh), SC-009 (buffer entry, edit remap, index refresh) |
| CT-14 | NFR-005 (panel, first file diff), SC-009 (panel, first file diff) |
| CT-15 | NFR-002 and NFR-005 (Phase 3's shares), NFR-003 (one refetch for concurrent misses), SC-009 (the same shares) |
| CT-16 | NFR-001 (Session and adapter calls), NFR-022 (per-kind timeouts as the adapters arm them) |
| CI matrix | NFR-024, SC-010 |

### CT-1: Line mapping laws

**Types file:** `lua/lookout/types/mapping.lua`
**Acceptance tests:**
- `tests/acceptance/mapping_spec.lua` — FR-002
**Supported domain:** `tests/acceptance/mapping_spec.lua`
**Entry point:** `lua/lookout/core/mapping.lua`
**Statement:** Seeded property suites (LOOKOUT_SEED) hold for generated files and PR hunks: with no drift every hunk maps exact to its own range; mapped ranges stay inside the buffer and keep their order; a hunk no drift touches maps exact; relocating an anchor through drift A then B equals relocating it through compose(A, B). The three mapping outcomes are distinct, an edited line inside a hunk's range never yields exact, and an anchor with any changed line is outdated, never re-placed.

### CT-2: Overlay

**Types file:** `lua/lookout/types/overlay.lua`
**Acceptance tests:**
- `tests/acceptance/overlay_spec.lua` — AS-001, AS-002, AS-003, AS-004, AS-005, AS-006, AS-007, AS-008, AS-009, AS-010, AS-015, AS-016, AS-018, AS-019, AS-020, FR-001, FR-003, FR-004, FR-005, FR-006, FR-007, FR-008, FR-009, FR-010, FR-012, FR-072
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports and wiring)
- `nvim_exec_autocmds` (autocmds: FocusGained, BufEnter, BufLeave, TextChanged, TextChangedI)
- `nvim_feedkeys` (keys: the virtual-text toggle, default and remapped)
- `nvim_cmd` (commands: Review refresh)
- `wait` (vim.wait: the event loop and the debounce timer)
**Statement:** In a temp repository whose bare origin carries the PR heads, with the stand-in gh answering from `overlay_world.lua` scenarios, the tests call `setup`, trigger through the dispatchers and observe extmarks, `overlay_status()`, the User events, the captured `vim.notify` and the call log.
- **On screen:** marks per line with kind and style; one label per PR region with `+N`; the current branch's PR excluded; drafts dimmer, or absent when excluded; renamed files mapped; status `⎇ N PRs`, `· stale Nm` after a failure (`os.time` stand-in).
- **Toggle (AS-009, FR-005):** `<leader>rv` removes the virt-text extmarks and keeps the signs; a second press restores them. With `keys = { toggle_virt_text = "<leader>xv" }`, `<leader>xv` toggles and `<leader>rv` is unmapped; with `false`, neither is. No testcase calls a toggle function.
- **Triggers:** FocusGained, BufEnter past the TTL and `:Review refresh` each refresh; N ≥ 2 triggers during a delayed refresh make one index query; BufEnter inside the TTL is skipped.
- **Non-blocking (NFR-001):** with the stand-in gh delaying the index 1,000 ms and the git shim delaying `diff` 1,000 ms, FocusGained, BufEnter, TextChanged and `:Review refresh` each return from their dispatch call within 50 ms, and a 10 ms repeating timer keeps firing with no gap over 100 ms until the marks are drawn (`FR-008: NFR-001 …`, `FR-009: NFR-001 …`).
- **Edits:** after `nvim_buf_set_lines` and a dispatched TextChanged or TextChangedI, marks are recomputed once, after 150 ms without edits (one `LookoutOverlayChanged` per pause), with no new git or gh call.
- **Failure:** a failed refresh keeps the last good marks, notifies once per kind.
- **Rate limit (AD-13, LC-2):** after an index answer with a rate-limit error 10 minutes ahead, FocusGained and BufEnter run no query and add no notification beyond the first notice; each `:Review refresh` runs no query and adds one line naming the reset time; once `os.time` passes the reset, one `:Review refresh` runs exactly one query.
- **Missing objects (AS-019):** via BufEnter, a force-pushed PR whose commit is gone refetches once, then reports `object_missing` once, while the other PRs' marks are drawn.
- **Left buffers:** with `LOOKOUT_SLOW_GIT` delaying the diff, BufLeave and BufEnter on another buffer mid-flight: stale work is never drawn.
- **Limit:** above `max_prs`, the most recently updated PRs are kept, silently.

### CT-3: Overlay navigation, peek and picker

**Types file:** none
**No types reason:** The slice consumes CT-2's Overlay, PrSummary and Peek types.
**Acceptance tests:**
- `tests/acceptance/overlay_view_spec.lua` — AS-011, AS-012, AS-013, AS-014, FR-011
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports and wiring)
- `nvim_exec_autocmds` (autocmds: BufEnter draws the overlay)
- `nvim_feedkeys` (keys: ]p, [p, the peek and picker keys, the float's keys, telescope's prompt keys)
- `wait` (vim.wait: the event loop and telescope's finder)
**Statement:** In the CT-2 world, every key through `nvim_feedkeys`:
- `]p`/`[p` visit PR-touched regions in file order and reverse.
- The peek float (`<leader>rp`) is titled `#<n> <title> · <author> · <age>` (age from `updated_at`) and shows the PR's hunk diffed against the current lines; `<Tab>`/`<S-Tab>` cycle the PRs on a line; `y` copies the `core/urls.lua` PR URL to `+` and `"`; `o` opens a review at that file and line; `q`/`<Esc>` close.
- **Telescope loaded** (`use_deps({ "plenary.nvim", "telescope.nvim" })` before `setup`): `<leader>rP` in a file touched by 4 PRs opens a telescope picker; via `telescope.actions.state.get_current_picker` on the prompt buffer: the 4 entries with title, author, updated time and this file's +/− counts; the previewer buffer holds the selected PR's hunks in this file, has `b:lookout_safe == true`, and changes after `<C-n>`; `<CR>` closes the picker and opens the peek on the chosen PR. A missing `tests/deps` checkout fails the testcase.
- **Native:** without `use_deps`, `<leader>rP` calls the `vim.ui.select` stand-in with the same 4 entries and holds the choice open; meanwhile a `lookout preview` float with `b:lookout_safe == true` holds 4 headings `1. #<n> <title>` … in entry order, each over exactly that PR's hunks in this file. Choosing the second entry closes the float and opens the peek on that PR; a cancelled pick closes it and opens nothing.

### CT-4: Review targets and repository choice

**Types file:** `lua/lookout/types/target.lua`
**Acceptance tests:**
- `tests/acceptance/target_spec.lua` — AS-023, FR-010, FR-020, FR-021, FR-022, FR-023, FR-024, FR-076
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports and wiring)
- `nvim_cmd` (commands: Review with every argument form)
- `nvim_feedkeys` (keys: telescope's prompt keys in the telescope pick case)
- `wait` (vim.wait: the event loop and telescope's finder)
**Statement:** Each case runs `:Review <args>` through `nvim_cmd` in a temp repository with the stand-in gh and observes the tab that opens (or not), the captured `vim.notify`, the `vim.ui.select` stand-in and the call log.
- **Arguments:** exactly a number, `#number`, a PR URL of the session's repository, a commit SHA (full, or abbreviated and resolved locally; unknown → one `local_failed` line naming it), `since [<rev>]`, `pick`, `worktree`, `refresh`, `close`, `done`; anything else opens nothing and shows one usage line listing every form.
- **Default target:** in order, the branch's open PR, then the catch-up on the default branch, then the branch review.
- **PR state:** a PR opens as an open-PR, merged-PR or closed-PR review per its GitHub state.
- **Pick:** review-requested PRs first, then the viewer's own, then the rest. With 340 open PRs and the default limit the header is exactly `showing 200 of 340 open PRs`; with none hidden there is no header; neither notifies. On telescope (`use_deps`): the prompt title via `get_current_picker` is the header (or `lookout`), entries in pick order, `<CR>` on the second entry opens that review. Native: the stand-in's `prompt` is the header (or absent), and while the choice is open the `lookout preview` float lists each entry's summary under its number, closing when the choice returns.
- **Repository choice:** the fork parent's repository when `origin` is a fork with a local parent remote, else `origin`; a per-repository override wins; seen in the logged queries' owner and name variables.

### CT-5: Review tab

**Types file:** `lua/lookout/types/review.lua`
**Acceptance tests:**
- `tests/acceptance/review_panel_spec.lua` — AS-024, AS-025, FR-031, FR-032, FR-033
- `tests/acceptance/review_tab_spec.lua` — AS-021, AS-022, AS-026, AS-027, AS-028, AS-029, AS-030, AS-031, AS-032, AS-033, AS-034, AS-035, AS-036, AS-037, FR-030, FR-034, FR-035, FR-036, FR-038, FR-039, FR-040
- `tests/acceptance/review_keys_spec.lua` — FR-037
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports and wiring)
- `nvim_cmd` (commands: Review and its arguments)
- `nvim_feedkeys` (keys: every review-tab key, remaps included)
- `wait` (vim.wait: the event loop)
**Statement:** Each file opens the review with `:Review` through `nvim_cmd` in `review_world.lua` and acts through keys.
- **Panel and inline (goldens on the real buffers):** panel lines and highlight extmarks equal the goldens; header and every section present; optional lines only when they apply; every line has an action; generated files collapse into one line; sections fold. **Check status (AS-024, FR-031, AD-19):** with `statusCheckRollup.state` = `SUCCESS`, `FAILURE`, `ERROR`, `PENDING`, `EXPECTED`, null in turn, line 2 reads `alice → main · ✓ checks · snapshot`, `… ✗ checks …` (twice), `… ● checks …` (twice), `alice → main · snapshot`, each with its highlight; a rollup on another commit shows `● checks`; a checked-out review ends `checked out`, a lookout worktree `checked out · private`; `R` re-queries and a `PENDING` → `SUCCESS` change updates the line. In the file pane deleted lines are virtual (numbers unshifted), added lines and changed words highlighted, unchanged runs beyond 3 context lines folded.
- **Keys (`review_keys_spec`):** each FR-037 key in its buffer kind: `]c`/`[c` (inline and split), `]f`/`[f`, `]u`, `]t`/`[t`, `K`, `gF` (working tree at the matching line), `t` (split), `gx` (the `vim.ui.open` stand-in gets the URL under the cursor: PR, commit, thread or blob line), `g?` (every active key with its lhs), `s` (submit view), `R` (one index and one PR-detail query, then a re-render), `i` (interdiff), `D` (catch-up: moves the last-look point), `=` (toggles a file's diff in the panel). With `keys = { next_hunk = "]h", help = false }`, `]h` moves and `g?` and `]c` are unmapped. In a checked-out file `<leader>rc`, `<leader>rS`, `<leader>rC`, `<leader>rt` comment and toggle while `c`, `S`, `C`, `t` keep Vim's meaning (`cw` changes a word); in a snapshot object buffer the bare keys act.
- **Tab behavior:** `:Review` opens a new tab, other tabs and windows unchanged; `:Review <n>` returns from `nvim_cmd` within 50 ms while the stand-in gh delays PR detail 1,000 ms, and a 10 ms timer fires with no gap over 100 ms until the panel shows (`FR-030: NFR-001 …`); snapshot reviews have read-only object buffers; checked-out reviews have real editable files, `checked out` and divergence counts, comments anchored to the pushed head; `t` keeps the cursor line; `<Space>` marks viewed and moves on, and viewed marks reset only for files a push changed; `<CR>`/`<BS>` narrow to a commit and widen; the status reads `#142 · 3/7 · 1 draft`; a missing PR opens no tab and shows one message; `q` and `:Review close` close only the review tab; `:Review worktree` creates a private detached checkout and reopens checked out, and on failure the snapshot stays usable.

### CT-6: Threads and drafts

**Types file:** `lua/lookout/types/comments.lua`
**Acceptance tests:**
- `tests/acceptance/comments_spec.lua` — AS-038, AS-039, AS-040, AS-041, AS-042, AS-043, AS-045, AS-046, FR-050, FR-051, FR-052, FR-053, FR-105
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports and wiring)
- `nvim_cmd` (commands: Review, and :w and :q! in the composer)
- `nvim_feedkeys` (keys: c, S, C, K, ]t, [t, CR, C-s, C-r, q)
- `wait` (vim.wait: the event loop)
**Statement:** Reviews open through `:Review`; the stand-in gh serves threads and answers reply and resolve from `comments_world.lua`; observed: signs, floats, the thread view, the captured `vim.notify`, the `vim.lsp.buf.hover` stand-in, the review file on disk, the call log.
- **Threads:** signs tell open, resolved and pending apart; `]t`/`[t` move between them; `K` peeks or falls back to LSP hover; the thread view posts a reply at once and `<C-r>` toggles resolved; a refused reply or resolve shows GitHub's reason once, keeps and persists the text, and shows GitHub's actual resolved state.
- **Non-blocking (NFR-001):** with the stand-in gh delaying reply and resolve 1,000 ms and the peer holding the review file's lock 1,000 ms, `<C-s>` in the reply area, `<C-r>`, the composer's `<C-s>` and `:w` each return within 50 ms, and a 10 ms timer fires with no gap over 100 ms until the result shows (`FR-051: NFR-001 …`, `FR-052: NFR-001 …`).
- **Drafts:** `c`, `S`, `C` open the composer titled `path:range (side)` with up to 5 code lines (`S` prefilled with the selection); save keeps, `:q!` discards, commenting on the same range resumes. After a head change pushed to the bare origin, moved drafts follow their lines with `↷` and drafts whose lines are gone become outdated with their code quoted, at both relocation triggers: `R` in an open tab, and `:Review` after a restart.

### CT-7: Submission exactly once

**Types file:** `lua/lookout/types/submit.lua`
**Acceptance tests:**
- `tests/acceptance/submit_spec.lua` — AS-047, AS-048, AS-049, AS-050, AS-051, AS-052, FR-054, FR-055, FR-056, FR-057, FR-102
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports and wiring)
- `nvim_cmd` (commands: Review)
- `nvim_feedkeys` (keys: s and the submit view's confirm and event keys)
- `wait` (vim.wait: the event loop and the submit timeout)
**Statement:** Reviews open through `:Review` and submit through `s` and the submit view's keys; drafts are seeded on disk by `comments_world.lua`. The mutation goes `core/gh_mutation.lua` → `shell/gh.lua` → `shell/process.lua` → the stand-in gh, whose call log counts `addPullRequestReview` and whose server state keeps reviews that "reached GitHub" for later `my_reviews` queries. A timeout is a delay past `submit_ms = 500` (configured for the test); a lost connection is a non-zero exit after the review was recorded; a restart is `restart()` then `setup`.
- **Submit view:** lists the drafts, offers Comment, Approve, Request changes (on an own, merged or closed PR Comment only, and no path sends another event); before confirming it shows which drafts cannot go inline, which then go in the body as `path:line` with quoted code.
- **Outcomes:** a rejection posts nothing, keeps every draft, shows per-thread reasons. A timeout, lost connection or restart leaves a record; the next submit reconciles first and posts at most once. **Restarts (LC-1 `hydrate`):** a record seeded on disk, older than the settle window, survives two restarts (each `restart()`, `setup`, `:Review`); then `s` runs one `my_reviews` query before any `addPullRequestReview`, the server ends with at most one review, nothing raises. **Settle window (AD-5, AS-051):** a lost connection 2 s in leaves a record whose `settle_until` is `started_at + 1 + 30`; `s` at once runs one `my_reviews` query and no `addPullRequestReview`: with no match it keeps the drafts and notifies `submit_unknown` naming `settle_until`; when the stand-in's server state holds the review (the lost request reached GitHub), `s` inside the window settles it with nothing posted and 0 pending; once `os.time` passes `settle_until`, `s` queries, then posts once. A second session (`restart()`, then `setup` with `submit_ms = 100`) keeps the stored window. Success clears drafts and record; the panel shows 0 pending.
- **Two sessions (AD-5):** this session and the peer, sharing the stand-in gh's server state: (a) both confirm at once → one `addPullRequestReview`; the loser sends nothing and shows `submit_unknown` naming the retry time; (b) a record past its window, no matching review, both press `s` → one `addPullRequestReview`; (c) as (b), with this session's `my_reviews` answer delayed until the peer has replaced, posted and settled → this session posts nothing and shows 0 pending; (d) a tab opened before the peer's posted submission confirms the same drafts → nothing posted; (e) a draft edited through the composer while its submission is in flight (stand-in delaying a successful `addPullRequestReview` 1,000 ms), here or in the peer, stays pending with the new text after success while the other sent drafts clear.
- **Non-blocking (NFR-001):** with the stand-in gh delaying `my_reviews` and `addPullRequestReview` 1,000 ms, `s` and the confirm key return within 50 ms and a 10 ms timer fires with no gap over 100 ms (`FR-054: NFR-001 …`, `FR-057: NFR-001 …`).
- **Totals:** across rejected, timed-out, lost, restarted and retried submissions, at most one review per submission and every draft in it or on disk: 0 duplicates, 0 lost drafts (the two-session random-interleaving law runs in `tests/orchestrator/comments_spec.lua`).
- **Encoding (AD-8):** drafts and a review body whose text is exactly `@/etc/hostname`, `true`, `123` and `null` reach the stand-in's logged stdin JSON as those strings, byte-equal; every gh argv is `api graphql --input -` with no `-F`/`-f`; the query text holds no draft text.

### CT-8: Persistent review state

**Types file:** `lua/lookout/types/store.lua`
**Acceptance tests:**
- `tests/acceptance/store_spec.lua` — AS-044, FR-100, FR-101
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports and wiring)
- `nvim_exec_autocmds` (autocmds: FocusGained re-reads every open review's state)
- `nvim_cmd` (commands: Review, and :w in the composer)
- `nvim_feedkeys` (keys: c, Space, C-s, R)
- `wait` (vim.wait: the event loop and the peer's results)
**Statement:** Items are created through the UI; a restart is `restart()` then `setup`; the second session is a real `nvim --headless -l tests/acceptance/support/peer.lua` in the same repository or a second worktree.
- **Persistence:** drafts, viewed marks, notes, refused replies, submission records and reviewed heads survive a restart and are visible from a second worktree.
- **Interrupted writes:** the peer saves in a loop and is SIGKILLed after a seeded 20–250 ms, 30 times; after each kill the review opens with the old or new document, never a mix, and the next save succeeds at once (the kernel released the lock). A lock file with no holder (saved through at once) and an orphan `.tmp` (ignored) are also opened.
- **Live holder (AD-4):** the peer holds the lock; this session's save waits 2 s, reports `local_failed`, keeps its drafts in memory; after release the next save succeeds; the lock file still exists.
- **Corrupt file (AD-26):** a file with one non-hex-commit draft and one well-formed draft opens with the well-formed one and logs the dropped item; a non-JSON file opens read-only and a save reports `local_failed` naming the file.
- **Concurrency:** this session and the peer save different items of one review at once; both kept; neither waits past the lock window.
- **Later save wins, one message (NFR-023), per AD-4 trigger:** this session saves draft D, the peer then saves its edit of D; the peer's text wins and exactly one lost-edit line names D, learned by: **load** (`restart()`, `setup`, `:Review`); **save** (this session saves draft E via the composer, no focus event; E and the peer's D both on disk); **focus** (FocusGained dispatched; panel and sign show the peer's text); **`R`** pressed. After any of them a further FocusGained, `R` and save add no second line. When this session's save is the later one, it gets no message and the peer gets one through its own FocusGained.
- **Schema:** a newer schema opens read-only; a save reports `local_failed`.

### CT-9: Merged code, catch-up, interdiff and branch review

**Types file:** `lua/lookout/types/history.lua`
**Acceptance tests:**
- `tests/acceptance/history_spec.lua` — AS-053, AS-054, AS-055, AS-056, AS-057, AS-058, AS-059, AS-060, AS-061, AS-062, AS-063, AS-064, AS-065, AS-066, AS-067, AS-068, AS-069, FR-058, FR-060, FR-061, FR-062, FR-063, FR-064, FR-104, FR-107
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports and wiring)
- `nvim_exec_autocmds` (autocmds: TextChanged and TextChangedI after unsaved edits, BufEnter on the working file)
- `nvim_cmd` (commands: Review with since, done, a SHA or a number)
- `nvim_feedkeys` (keys: leader-rb, o, D, i, y, and the review-work keys Space, c, C-s, s)
- `wait` (vim.wait: the event loop and the debounce timer)
**Statement:** In a temp repo with the stand-in gh, every action goes through `:Review` or a key.
- **Blame to PR:** `<leader>rb` shows the PR that introduced the line, or the commit for a direct push; `o` opens its review; the answer is cached by commit across sessions (no second GitHub call).
- **Merged, closed, commits:** merged and closed PRs open read-only with the `merged by …`/`closed without merging by …` header, Comment only; a null `mergedBy` shows `merged by unknown · <age>`; a commit review shows its message.
- **Local notes:** on targets without a PR, comments are local notes persisted by target key; `y` copies them as markdown with `path:line` and quoted code.
- **Catch-up:** last-look..head grouped by merged PR; first use asks for a start point from recent merges; `:Review done`/`D` moves the ref; `since <rev>` overrides the stored point.
- **Interdiff (AD-20):** `i` shows only changes between the last-reviewed and current head, on the PR's files; a rebase (reviewed head not an ancestor) is named in the header. Opening records nothing (`:Review 142`, a look, `q` leave `refs/lookout/reviewed/142` absent; after a push no `↻`). One case per review-work trigger (`<Space>`, a composer-saved draft, a `<C-s>` reply, a confirmed submission): the ref becomes the tab's head; after 3 more commits, `restart()`, `setup`, `:Review 142` show `↻ 3 commits since your last look [i]` and `i` shows only those changes. In a tab opened with a `↻` line, `<Space>` moves the ref while the `↻` line and `i` stay until close. A second `<Space>` writes no second `update-ref` (git shim log). Review work in merged, closed, commit, branch or catch-up reviews creates no reviewed ref.
- **Branch review (AS-067 to AS-069, FR-064):** every unsaved edit is made as AD-15 makes it (no testcase calls a review, buffer or Session function). With uncommitted changes on disk and unsaved edits in a loaded buffer, `:Review` opens a branch review whose diff for that file is merge-base..the buffer's lines. With the review open, BufEnter on the working file and an edit update that file's diff once after the pause (one `LookoutReviewChanged` with `what = "file"`), with no git call for other files. A viewed mark and a note on moved lines follow them (`↷`); a note on rewritten lines becomes outdated with its code quoted; a file changed since marked viewed shows as changed.

### CT-10: Safety, errors and timeouts

**Types file:** `lua/lookout/types/errors.lua`
**Acceptance tests:**
- `tests/acceptance/safety_spec.lua` — FR-070, FR-071, FR-150
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports and wiring)
- `nvim_exec_autocmds` (autocmds: FocusGained and BufEnter refreshes)
- `nvim_cmd` (commands: Review with every scenario's arguments)
- `nvim_feedkeys` (keys: submit, reply, resolve)
- `wait` (vim.wait: the event loop and timeouts)
**Statement:** End to end across every feature, through `setup`, the dispatchers and real processes:
- **Repository state untouched (SC-002):** branches, tags, index, stash and working tree are unchanged across refresh, review open, worktree, catch-up done, a reviewed-head update and submit; lookout writes only `refs/lookout/*`, its state directory and private worktrees. The runner's after-each check (`tests/support/repo.lua`) asserts the same after every testcase.
- **Error kinds:** each of FR-071's 13 kinds is triggered through production (stand-in gh, temp repository, `PATH` without gh, a read-only state directory for `local_failed`) and its one line asserted on the captured `vim.notify`; the three quiet kinds put no line there and switch the overlay off; `rate_limited`'s line names the reset time on every `:Review refresh` while gated.
- **Non-blocking:** every dispatch (review open, reply, resolve, submit, catch-up, blame) returns before its process exits.
- **Encoding:** a reply whose text is exactly `@/etc/hostname`, `true`, `123` or `null` reaches the stand-in's stdin JSON as that string; no gh argv holds `-F` or `-f`.
- **Timeouts:** with `timeouts = { gh_ms = 300, fetch_ms = 400, git_ms = 200, submit_ms = 500 }`, a delayed stand-in or shim process fails with its kind's error line; a submission past `submit_ms` becomes `submit_unknown`.
- **Credentials:** no argv, log entry or state file holds a credential; lookout never prompts.

### CT-11: Setup, health and quiet degradation

**Types file:** none
**No types reason:** The slice consumes CT-2's IndexState and CT-10's error set; setup and health share no new ADT.
**Acceptance tests:**
- `tests/acceptance/setup_health_spec.lua` — AS-017, AS-077, AS-078, FR-073, FR-075, FR-106, FR-155
**Entry point:** `lua/lookout/health.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports and wiring)
- `nvim_exec_autocmds` (autocmds: BufEnter and FocusGained in a repository without gh or remote)
- `nvim_cmd` (commands: checkhealth lookout, Review refresh)
- `nvim_feedkeys` (keys: remapped and disabled keys)
- `wait` (vim.wait: the event loop)
**Statement:** The report is read from the buffer `:checkhealth lookout` opens through `nvim_cmd`.
- **Quiet off-switch:** without `gh` or a GitHub remote, the overlay is off for that repository, silently.
- **Health report names:** `gh` installation and auth; the repository in use; Neovim and git versions; LuaJIT `ffi` availability; relay and fugitive state; `showing 200 of 340 open PRs` when the limit hides some; every private checkout kept because dirty.
- **Keys (FR-075):** every overlay, review-tab, float and view key (`keys.views`: peek, thread, composer, submit, help, log) can be remapped (works through `nvim_feedkeys`) or disabled with `false` (unmapped).
- **Private checkouts of closed PRs:** a clean one is removed on the next refresh; a dirty one is kept; a clean one open in a review tab survives the refresh with its buffers writable and is removed when the tab closes.

### CT-12: relay and fugitive integrations

**Types file:** `lua/lookout/types/relay.lua`
**Acceptance tests:**
- `tests/acceptance/integrations_spec.lua` — AS-070, AS-071, AS-072, AS-073, AS-074, AS-075, AS-076, FR-151, FR-152, FR-153, FR-154
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports and wiring)
- `nvim_exec_autocmds` (autocmds: TextChanged after the unsaved edit in the branch-review case)
- `nvim_cmd` (commands: Review, Gdiffsplit, GBrowse)
- `nvim_feedkeys` (keys: relay's own keys, leader-rb in fugitiveblame)
- `wait` (vim.wait: the event loop)
**Statement:** relay is loaded from its pinned checkout (`use_deps({ "relay.nvim" })`) with its transport replaced by a capturing fake; reviews open through `:Review`; relay's keys are pressed through `nvim_feedkeys`.
- **Real files:** relay's keys on lines 40-62 send a ref (`src/auth.ts:40-62`) plus AD-10's context line for the target kind, compared exactly: a checked-out PR review (`PR #142 "refactor auth" by alice · base <short> · head <short> · see: git diff <base>...<head> -- src/auth.ts`); a catch-up whose range holds two merged PRs and one direct push (both PRs with title and author, base, head, `git diff <from>..<to> -- src/auth.ts`; a file changed only by direct pushes says `direct pushes, no PR`); a branch review with an unsaved edit made as AD-15 makes every edit (`Branch <branch>, no PR · base <merge-base short> (merge base with <default branch>) · head: working tree, unsaved edits included · see: git diff <merge-base> -- src/auth.ts`). A PR title with a newline and an ESC sequence arrives single-lined and sanitized.
- **Object buffers** send origin `#<n>:<path>:<range> (head <sha>)` with a fenced hunk and the PR context line; a commit review's sends `<short sha>:<path>:<range>` and the commit's line.
- **Threads** arrive with every comment introduced by `Written by @<author> on GitHub, not by me:`.
- **No new keys, no agent-written comments;** without relay everything else works with no relay error.
- **Fugitive loaded** (`use_deps({ "vim-fugitive" })`): object buffers work with `:Gdiffsplit` and `:GBrowse`; with the PR head missing locally, opening the file refetches it once through Review's read before the `fugitive://` buffer loads, which shows the head's content; `<leader>rb` in `fugitiveblame` answers as in CT-9. Without fugitive everything works.

### CT-13: Overlay and refresh latency budgets

**Types file:** none
**No types reason:** The slice consumes CT-2's Overlay and IndexState types; the budgets add no shared ADT.
**Acceptance tests:**
- `tests/acceptance/overlay_latency_spec.lua` — FR-001, FR-008, FR-009
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports and wiring)
- `nvim_exec_autocmds` (autocmds: BufEnter and TextChanged start each timed sample)
- `nvim_cmd` (commands: Review refresh starts each timed refresh)
- `wait` (vim.wait: the event loop and the debounce timer)
**Statement:** In the benchmark world (AD-16), each budget is the p95 of 20 samples after 3 warm-ups, measured from just before the dispatch to the User event fired after drawing, under AD-16's sample cap and early stop:
- `FR-001: NFR-002 marks within 50 ms of BufEnter, PR data and hunks cached`
- `FR-001: NFR-002 marks within 300 ms of BufEnter on a hunk-cache miss`
- `FR-009: NFR-002 marks within 30 ms after the 150 ms edit pause ends` (dispatched TextChanged to `LookoutOverlayChanged`, minus the configured 150 ms)
- `FR-008: NFR-005 a refresh of the index for 200 open PRs finishes within 2 s` (`:Review refresh` to `LookoutRefreshed`)

A breach fails with the p95 and every sample.

### CT-14: Review tab latency budgets

**Types file:** none
**No types reason:** The slice consumes CT-5's Review and PanelModel types; the budgets add no shared ADT.
**Acceptance tests:**
- `tests/acceptance/review_latency_spec.lua` — FR-030, FR-033
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports and wiring)
- `nvim_cmd` (commands: Review starts each timed sample)
- `wait` (vim.wait: the event loop)
**Statement:** In the benchmark world, on the 25-file benchmark PR (the 2,000-line file included), each sample opens `:Review <n>`, is timed to the `LookoutReviewChanged` events and closes the tab; p95 of 20 samples after 3 warm-ups, under AD-16's sample cap and early stop:
- `FR-030: NFR-005 the panel is visible within 500 ms of :Review` (to `what = "panel"`)
- `FR-033: NFR-005 the first file diff is shown within 1 s of :Review` (to `what = "file"` for the first file)

CT-15 already held the reads beneath these to Phase 3's shares, so a breach points at Phase 5's code. A breach fails with the p95 and every sample.

### CT-15: Session refresh, object fetching and its budget share

**Types file:** none
**No types reason:** The slice consumes CT-2's PrIndex, IndexState, RefreshDecision, SessionPorts, ObjectNeed and ObjectStore types and CT-10's error set; the Session and the ObjectStore add no further shared ADT.
**Acceptance tests:**
- `tests/acceptance/session_spec.lua` — FR-074, FR-103
**Entry point:** `lua/lookout/orchestrator/session.lua`
**Runtime seams:**
- `session_ports` (lua/lookout/shell/ports.lua: the real GitPort and GhPort over shell/process.lua; the constructor setup uses)
- `for_dir` (lua/lookout/orchestrator/session.lua: Session.for_dir, the Session's production constructor)
- `wait` (vim.wait: the event loop)
**Statement:** Phase 3 builds no `init.lua`, so each testcase builds the Session as `setup` will, `Session.for_dir(root, ports.session_ports(config), cb)`, the ObjectStore from `session:objects()`, the loop via `vim.wait`: real git behind the logging shim, the stand-in gh, the world's `vim.notify` and `os.time` stand-ins, no fake ports. Behavior cases use a temp repository with a bare origin, budget cases the benchmark world.
- **Changed heads only (FR-103):** a second refresh after one head moved fetches exactly that OID to `refs/lookout/pr/<n>`; with no moved head, nothing.
- **Pruning (FR-103):** after a PR closes, the next refresh CAS-deletes its pr, base and reviewed refs (the reviewed ref kept while `max_prs` hides open PRs); a pinned PR keeps them until `unpin` and the next refresh; an unpinned `refs/lookout/commit/<sha>` is CAS-deleted by the next refresh.
- **One refetch (FR-074):** a read via `objects:reads(need.pr(n))`, or `hunk_cache:hunks` (`HunkCache.new(session)`), whose commit is missing triggers one `git fetch` of the PR's recorded head and base and one retry, which answers; via `need.oids({ sha })`, one fetch of `<sha>:refs/lookout/commit/<sha>`.
- **Concurrent misses (FR-074, AD-23):** three reads of the same missing head via `async.all` → one `git fetch`, all three answer; a refresh's changed-head fetch running while a read misses another PR's object leaves two fetches in the log, never overlapping; a `fetch_pr` queued behind a 3-batch `sync_heads` (120 changed heads) starts right after the batch in flight.
- **Still missing (FR-074):** after a refetch that does not restore the commit, or fails, the call answers `object_missing{sha, pr}`; one notice the first time, none for a second missing PR; `hunks` for other PRs answers normally.
- **Budget shares (AD-16):** p95 of 20 samples after 3 warm-ups, under AD-16's sample cap and early stop, from just before the first call to the last callback:
  - `FR-103: NFR-005 the Session's refresh of 200 open PRs (two index pages, parse, changed-head fetch) answers within 1.8 s`
  - `FR-074: NFR-002 hunk_cache:hunks for the 5 touching PRs of the 2,000-line file, on a cache miss, answers within 250 ms`
  - `FR-074: NFR-002 the same calls on a cache hit answer within 5 ms`
  - `FR-074: NFR-005 the review panel's reads of the 25-file benchmark PR answer within 350 ms` (`gh.pr`, `objects:fetch_pr` with refs at their OIDs, then `diff_files`, `check_attr`, `log` via `objects:reads(need.pr(n))` in parallel)
  - `FR-074: NFR-005 the first file's base and head reads answer within 200 ms` (both `show` calls for the 2,000-line file in parallel)

The budget testcases carry FR-074 and FR-103, the Requirements Phase 3 completes, so they fall due in the phase that builds the measured code. A breach fails with the p95 and every sample.

### CT-16: Adapter timeouts and non-blocking calls

**Types file:** none
**No types reason:** The slice consumes CT-10's error set and CT-2's SessionPorts, ObjectNeed and ObjectStore types; timeouts are Config values and add no shared ADT.
**Acceptance tests:**
- `tests/acceptance/adapters_spec.lua` — FR-074, FR-103
**Entry point:** `lua/lookout/shell/ports.lua`
**Runtime seams:**
- `session_ports` (lua/lookout/shell/ports.lua: the real GitPort and GhPort over shell/process.lua, armed with config.timeouts; the constructor setup uses)
- `for_dir` (lua/lookout/orchestrator/session.lua: Session.for_dir, the Session's production constructor)
- `wait` (vim.wait: the event loop and timers)
**Statement:** Phase 3's adapters apply NFR-022's per-kind timeouts and never block the editor (NFR-001), judged in CT-15's world. Timeouts are configured in hundreds of milliseconds and stand-in delays are at most 1,500 ms, so no case waits out a real default.
- **Defaults as armed:** with `config.parse({})`, one manual refresh, one changed-head fetch and one object read log `timeout_ms` 30000 (gh), 120000 (`git fetch`) and 10000 (local git) in the ring log (AD-12); with `timeouts = { gh_ms = 1234, fetch_ms = 2345, git_ms = 3456 }` they log those values (`FR-103: NFR-022 …`).
- **gh past its timeout:** `gh_ms = 300`, the index answer delayed 1,500 ms: `session:refresh("manual", cb)` answers once with `fetch_failed{from = "github"}` naming the timeout within 700 ms, and LC-2 is `failing` (`FR-103: NFR-022 …`).
- **Fetch past its timeout:** `fetch_ms = 400`, the shim delaying `fetch` 1,500 ms: `objects:fetch_pr` answers once with `fetch_failed{from = "remote"}` naming the timeout within 800 ms (`FR-103: NFR-022 …`).
- **Local git past its timeout:** `git_ms = 200`, the shim delaying `show` 1,000 ms: `objects:reads(need.pr(n)).show` answers once with `local_failed` naming the timeout within 600 ms, and the shim log shows no `git fetch`: a timeout is not a missing object (`FR-074: NFR-022 …`).
- **Non-blocking:** with the stand-in gh or the shim delaying 1,000 ms, `session:refresh("manual")`, `objects:fetch_pr`, `objects:reads(need).show` and `hunk_cache:hunks` each return within 50 ms; while each waits, a 10 ms repeating timer fires with no gap over 100 ms; each callback runs once, outside fast-event context (`vim.in_fast_event()` is false) (`FR-103: NFR-001 …`, `FR-074: NFR-001 …`).

---

## Implementation Phases

Contract Tasks (CT-1 to CT-16) and the LC-1 and LC-2 machine Tasks go in the earliest Wave decompose allows; every Task completing a covered Requirement depends on its contract Task.

Each phase ends with a **Completes** line: the FR and AS ids whose last piece it builds, claimed by its Tasks (`spec_anchors`); earlier phases contribute (`spec_contributions`). Every FR and AS id is in exactly one Completes line. Phases 1 and 2 complete nothing; Phase 3 completes FR-074 and FR-103, decided by the Session and ObjectStore alone, so CT-15 and CT-16 fall due there.

**Claims and the runner budget.** A Task's acceptance stop check runs every acceptance file of every contract its claims select ("Time budget"), so decompose groups each phase's anchors so one Task's claims select at most two contracts' file sets; an id anchored in two contracts (FR-001, FR-008, FR-009, FR-010, FR-030, FR-033, FR-074, FR-103) counts both.

A Task adds the owned-rule matrix rows of the siblings it builds; each phase lists its rows.

### Phase 1: Foundation (no dependencies)

- `core/result.lua` against CT-10's error set (`describe`, fields cleaned; `split`); `async.lua` (run, await with the exactly-once guard, all, Generations and tokens); `core/path.lua`, `core/text.lua`; `core/object_need.lua` (AD-22, AD-27; no empty need).
- `shell/notify.lua` (`line`; `background` over `core/notice.lua`); `notify_text_spec` (owner and `result.describe` rows, both catch-alls) and `background_notice_spec` (owner row, catch-alls).
- `core/config.lua`: defaults, parsing, every key (overlay, `ReviewActionId`, `keys.views`) remappable or `false`, `view_keys`, per-kind `timeouts`, the repos override. `core/repo.lua`: remotes, repository choice, `ReviewKey`, `key_string` over `core/sha256.lua`.
- `core/gitcmd.lua`: the closed op set, write confinement, `classify`, refusals as `local_failed`, commit refspecs; `git_write_confinement_spec` with the owner row. `core/gh_query.lua`: reads as argv plus a JSON stdin body (AD-8); PR detail asks for every `PrCore` field and the state (rollup with its `oid`, `mergedBy`/`mergedAt`, the last `ClosedEvent`'s actor and time).
- `core/log.lua` (entries carry `timeout_ms`, AD-12), `core/notice.lua`, `core/urls.lua` (GHE hosts; a foreign thread host refused), `tests/core/purity_spec.lua`.
- `shell/process.lua` per AD-8 and NFR-022 (`timed_out`, stdin, output cap, exactly-once answer, `vim.schedule` resumption, return before exit, log append); tested with fake executables.
- LC-1 (`core/submit_machine.lua`: `transition` with the window guard on `unmatched`, `hydrate`) and LC-2 (`core/index_machine.lua`: `transition`, `decide`, `age_minutes`), with Testing Strategy's properties.
- `shell/safe_buf.lua` on `core/text.lua`; `safe_display_spec` with the owner row and both catch-alls.
- `.github/workflows/test.yml`: relay's matrix, two seeds, `LOOKOUT_WAIT_MS=5000`, `scripts/fetch-test-deps.sh`, then the whole suite.
- **Files:** `lua/lookout/core/result.lua`, `lua/lookout/core/object_need.lua`, `lua/lookout/async.lua`, `lua/lookout/core/path.lua`, `lua/lookout/core/text.lua`, `lua/lookout/core/config.lua`, `lua/lookout/core/repo.lua`, `lua/lookout/core/sha256.lua`, `lua/lookout/core/gitcmd.lua`, `lua/lookout/core/gh_query.lua`, `lua/lookout/core/log.lua`, `lua/lookout/core/notice.lua`, `lua/lookout/core/submit_machine.lua`, `lua/lookout/core/index_machine.lua`, `lua/lookout/core/urls.lua`, `lua/lookout/shell/process.lua`, `lua/lookout/shell/safe_buf.lua`, `lua/lookout/shell/notify.lua`, `.github/workflows/test.yml`, `tests/core/result_spec.lua`, `tests/core/object_need_spec.lua`, `tests/async_spec.lua`, `tests/core/path_spec.lua`, `tests/core/text_spec.lua`, `tests/core/config_spec.lua`, `tests/core/repo_spec.lua`, `tests/core/sha256_spec.lua`, `tests/core/gitcmd_spec.lua`, `tests/core/gh_query_spec.lua`, `tests/core/log_spec.lua`, `tests/core/notice_spec.lua`, `tests/core/submit_machine_spec.lua`, `tests/core/index_machine_spec.lua`, `tests/core/urls_spec.lua`, `tests/core/purity_spec.lua`, `tests/shell/process_spec.lua`, `tests/shell/safe_buf_spec.lua`, `tests/shell/notify_spec.lua`, `tests/matrix/git_write_confinement_spec.lua`, `tests/matrix/safe_display_spec.lua`, `tests/matrix/notify_text_spec.lua`, `tests/matrix/background_notice_spec.lua`
- **Completes:** none.

### Phase 2: Pure domain core (depends on Phase 1)

- `core/hunks.lua` (goldens: renames, binary, no EOL newline, CRLF); `core/drift.lua` (compute, translate, compose, identity, word spans, the 0.10 fallback); `core/mapping.lua` and `core/anchor.lua` on it; `drift_translation_spec` with the owner, mapping and anchor rows.
- `core/overlay.lua`: marks, one label per region, `+N`, status.
- `core/gh_parse.lua`: index (cap, most recent, every `PrSummary` field), `PrDetail{core, state}` (`Actor`, `ChecksState` per AD-19, one fixture per rollup state), threads, reviews, `PrRef`, rate-limit and auth errors. `core/target.lua`: parse, choose_default, `of_detail` (variant-follows-state property), `pick_list`, `hidden_line`.
- `core/generated.lua`; `core/store_merge.lua` (merge, lost, GC, properties; `describe_lost` row in `notify_text_spec`); `core/store_parse.lua` (AD-26: fuzzed input never throws; key checks; two live records refused; `settle_until` after `started_at`); `core/review_doc.lua` (AD-24: `key_of`, `apply`; `settle` by record id, removing only drafts still at their sent rev).
- **Files:** `lua/lookout/core/hunks.lua`, `lua/lookout/core/drift.lua`, `lua/lookout/core/mapping.lua`, `lua/lookout/core/anchor.lua`, `lua/lookout/core/overlay.lua`, `lua/lookout/core/gh_parse.lua`, `lua/lookout/core/target.lua`, `lua/lookout/core/generated.lua`, `lua/lookout/core/store_merge.lua`, `lua/lookout/core/store_parse.lua`, `lua/lookout/core/review_doc.lua`, `tests/core/hunks_spec.lua`, `tests/core/drift_spec.lua`, `tests/core/mapping_spec.lua`, `tests/core/anchor_spec.lua`, `tests/core/overlay_spec.lua`, `tests/core/gh_parse_spec.lua`, `tests/core/target_spec.lua`, `tests/core/generated_spec.lua`, `tests/core/store_merge_spec.lua`, `tests/core/store_parse_spec.lua`, `tests/core/review_doc_spec.lua`, `tests/fixtures/gh/`, `tests/matrix/drift_translation_spec.lua`, `tests/matrix/notify_text_spec.lua`
- **Completes:** none.

### Phase 3: Adapters and Session (depends on Phases 1 and 2)

- `shell/git.lua`: GitPort over gitcmd and process; fetches armed with `fetch_ms` (timeout → `fetch_failed{from = "remote"}`), local ops with `git_ms` (→ `local_failed`); `object_missing` classification; temp repos with a bare origin carrying `refs/pull/N/head`. `shell/gh.lua`: GhPort over gh_query and gh_parse, every GraphQL call `--input -`; reads and reply/resolve armed with `gh_ms`, `submit_review` with `submit_ms`; classifies `gh_missing`, `gh_unauthenticated`, `rate_limited`, `fetch_failed`; tested against a fake gh.
- `shell/store.lua` (AD-4, AD-5, AD-26): flock via `ffi` (no stale-lock break, lock file kept, `local_failed` after 2 s or without `ffi`); parse, merge, tmp+fsync+rename; `claim_submission` and `settle_submission` on the fresh file under the lock; `Loaded`; commit-prs cache; `my_saved_revs`, `lost` on every load and save, `on_lost` once per item. `store_writes_spec` with the owner row and the catch-alls over what exists.
- `shell/buffers.lua` (snapshot, debounce); `shell/ports.lua`: `session_ports(config)` (adapters armed with `config.timeouts`, `notify.line`, `notify.background`, `now` at call time, the log) and `local_git(git)`.
- `orchestrator/object_store.lua` (AD-22, AD-23): the only `GitPort` holder; recorded OIDs; the joined, serialized fetch queue (user fetches before background batches of 50); `fetch_pr`, `sync_heads`; `read_objects` (one refetch on `object_missing` only); `reads(need)`; `pin`/`unpin`/`pinned`/`prune(index)`/`drop_reviewed`; failures to `background`.
- `orchestrator/session.lua` (AD-18): facts over `LocalGitPort`; single-flight refresh driven by LC-2 `decide` (gated manual → `rate_limited{reset_at}`, no gh call); the ObjectStore built in `for_dir`; `sync_heads` and `prune(index)` on refresh; `refreshed`. `orchestrator/hunk_cache.lua`: `hunks` via `objects:reads`, cached. Every method returns before its processes exit.
- Matrix rows: git and ObjectStore in `git_write_confinement_spec`; ports in `notify_text_spec`; Session, ObjectStore, ports in `background_notice_spec`; `object_refetch_spec` with the owner row (`pr`, `oids`, `pr_oids`), the parallel-miss and `hunks` rows and the four static catch-alls over what exists.
- Performance for CT-15: at most two index pages of 100; single-pass `gh_parse`; changed heads batched; hunk loads via `async.all`; `fetch_pr` skipping refs at their OIDs; `diff_files`, `check_attr`, `log` in parallel. Phase 3 turns CT-15 and CT-16 green.
- **Files:** `lua/lookout/shell/git.lua`, `lua/lookout/shell/gh.lua`, `lua/lookout/shell/store.lua`, `lua/lookout/shell/buffers.lua`, `lua/lookout/shell/ports.lua`, `lua/lookout/orchestrator/object_store.lua`, `lua/lookout/orchestrator/session.lua`, `lua/lookout/orchestrator/hunk_cache.lua`, `tests/shell/git_spec.lua`, `tests/shell/gh_spec.lua`, `tests/shell/store_spec.lua`, `tests/shell/buffers_spec.lua`, `tests/shell/ports_spec.lua`, `tests/orchestrator/object_store_spec.lua`, `tests/orchestrator/session_spec.lua`, `tests/orchestrator/hunk_cache_spec.lua`, `tests/matrix/store_writes_spec.lua`, `tests/matrix/git_write_confinement_spec.lua`, `tests/matrix/object_refetch_spec.lua`, `tests/matrix/notify_text_spec.lua`, `tests/matrix/background_notice_spec.lua`
- **Completes:** FR-074, FR-103.

### Phase 4: Overlay end to end (P1) (depends on Phase 3)

- `orchestrator/overlay.lua`: enter, change, leave with a token per bufnr; current-PR exclusion; draft filtering; renamed paths; status; peek and picker models (`touching` precomputes previews, AD-11). `stale_work_spec` with the owner and overlay rows and both catch-alls (exemptions so far: `session.lua`, `object_store.lua`, `hunk_cache.lua`).
- `shell/overlay_view.lua` (signs, virt text via `safe_buf.chunks`, `]p`/`[p`, toggle); `shell/peek.lua` (float via `safe_buf`, `view_keys(cfg, "peek")`, `y` via `core/urls.lua`); `shell/picker.lua` and `shell/picker_telescope.lua` per AD-11 (entries single-lined and sanitized; `picker_spec` runs both backends); `shell/log_view.lua`.
- `health.lua`: gh and auth, repository, Neovim and git versions, `ffi`, relay and fugitive, hidden PR count (`target.hidden_line`), last failure per kind.
- `init.lua` (AD-1): `setup` with the real ports, no overrides; the Session registry by common dir; autocmds (FocusGained, BufEnter, debounced TextChanged/I, BufLeave) running `event_order`'s slots, returning at once; `notify.line` (also `on_lost`), `notify.background`; late-bound `vim.ui.*`, `os.time`. `wiring/overlay.lua`: Overlay and HunkCache per Session; overlay keymaps; `:Review refresh` (shows `rate_limited`, AD-13), `:Lookout log`; `overlay_status`; `LookoutRefreshed`, `LookoutOverlayChanged`.
- Matrix rows: overlay_view, peek, picker, picker_telescope, log_view in `safe_display_spec`; `init.lua` in `notify_text_spec` and `background_notice_spec`.
- Performance for CT-13 within CT-15's shares: base-line cache, drift-only remap on edit, drawing only changed extmarks. Phase 4 turns CT-13 green, plus the CT-1, CT-2 (non-blocking dispatch included), CT-3 and CT-11 testcases whose ids complete here.
- **Files:** `lua/lookout/orchestrator/overlay.lua`, `lua/lookout/shell/overlay_view.lua`, `lua/lookout/shell/peek.lua`, `lua/lookout/shell/picker.lua`, `lua/lookout/shell/picker_telescope.lua`, `lua/lookout/shell/log_view.lua`, `lua/lookout/health.lua`, `lua/lookout/init.lua`, `lua/lookout/core/event_order.lua`, `lua/lookout/wiring/overlay.lua`, `tests/core/event_order_spec.lua`, `tests/orchestrator/overlay_spec.lua`, `tests/shell/overlay_view_spec.lua`, `tests/shell/peek_spec.lua`, `tests/shell/picker_spec.lua`, `tests/health_spec.lua`, `tests/init_spec.lua`, `tests/matrix/stale_work_spec.lua`, `tests/matrix/safe_display_spec.lua`, `tests/matrix/notify_text_spec.lua`
- **Completes:** FR-001, FR-002, FR-003, FR-004, FR-005, FR-006, FR-007, FR-008, FR-009, FR-011, FR-012, FR-072, FR-073, AS-001, AS-002, AS-003, AS-004, AS-005, AS-006, AS-007, AS-008, AS-009, AS-010, AS-011, AS-012, AS-014, AS-015, AS-016, AS-017, AS-018, AS-019, AS-020, AS-077, AS-078.

### Phase 5: Review tab, read-only (P1) (depends on Phase 4)

- `core/inline.lua` (hunk starts, pairing and word spans via drift); `core/review.lua` (`decide` for every Phase 5 action, viewed status from the doc, `with_ref`, `should_record`, `cas_old`, `header`); `core/panel.lua` (AD-19 header lines, `unknown` actors, expanded diffs with `hunk` actions); goldens for every `ChecksState` and `Byline` variant.
- `core/review_keys.lua` (the full AD-17 table), `shell/review_keys.lua`, `shell/help_view.lua`.
- `orchestrator/targets.lua` (AD-25), PR kinds: number, `#n`, same-repo URL, the default's open-PR case; `gh.pr`, `of_detail`, `fetch_pr`, `pin`, `drop_reviewed` for merged and closed; missing → `pr_not_found`. `orchestrator/reviewed.lua` (AD-20). `orchestrator/review_state.lua` (AD-24).
- `orchestrator/review.lua` over `ReviewDeps` and `ReviewPorts`: `:Review` (default, number, `#n`, URL, pick, close) via `targets:resolve`, returning at once, the tab token called after each await; `:Review pick` (FR-010); the `ReviewState` loaded before the panel and handed to `on_open` subscribers (none yet); files with generated flags; viewed marks from the document, changed only via `state:apply`; the reviewed head (read at open and each new head; `note_review_work`); `:dispatch` running `decide`'s effects; `gF` through drift; checked out vs snapshot, divergence; every object read via `objects:reads(need.pr(n))`, `Checkouts:create` inside `read_objects`, the reopen token-checked; close (`unpin`, `state:close()`, `checkouts:release`); `reload_state`; status and `LookoutReviewChanged`.
- `orchestrator/checkouts.lua` (no view port): `create`; on `refreshed`, remove clean checkouts of closed PRs, keep dirty ones, skip pinned ones; `release` (AD-14).
- `shell/tab.lua`, `shell/file_pane.lua` (inline extmarks, `safe_buf.virt_lines`; split with cursor and fold carry; `]c`/`[c`), `shell/object_buf.lua` (runs no git).
- `wiring/review.lua`: `:Review`, the review keys, `reload_state` in the FocusGained slot; its attach line in `init.lua`. `health.lua`: kept dirty checkouts.
- Matrix rows: reviewed in `git_write_confinement_spec`, `object_refetch_spec`, `background_notice_spec`; review_state in `store_writes_spec`, `stale_work_spec`; review in `drift_translation_spec`, `stale_work_spec`, `object_refetch_spec` (each read above, for open, merged and closed PRs and `:Review worktree`); checkouts in `git_write_confinement_spec`, `background_notice_spec`; tab, file_pane, object_buf, help_view in `safe_display_spec`; object_buf in `object_refetch_spec`; `stale_work_spec`'s catch-all (2) gains `checkouts.lua`, `targets.lua`, `reviewed.lua`.
- Performance for CT-14 within CT-15's shares: the panel renders before any file diff; the first file's base and head load in parallel. Phase 5 turns CT-14 green, plus the CT-2, CT-3, CT-4, CT-5 (non-blocking `:Review` included) and CT-11 testcases whose ids complete here.
- **Files:** `lua/lookout/core/inline.lua`, `lua/lookout/core/review.lua`, `lua/lookout/core/panel.lua`, `lua/lookout/core/review_keys.lua`, `lua/lookout/orchestrator/targets.lua`, `lua/lookout/orchestrator/reviewed.lua`, `lua/lookout/orchestrator/review_state.lua`, `lua/lookout/orchestrator/review.lua`, `lua/lookout/orchestrator/checkouts.lua`, `lua/lookout/shell/tab.lua`, `lua/lookout/shell/file_pane.lua`, `lua/lookout/shell/object_buf.lua`, `lua/lookout/shell/review_keys.lua`, `lua/lookout/shell/help_view.lua`, `lua/lookout/wiring/review.lua`, `lua/lookout/init.lua`, `lua/lookout/health.lua`, `tests/core/inline_spec.lua`, `tests/core/review_spec.lua`, `tests/core/panel_spec.lua`, `tests/core/review_keys_spec.lua`, `tests/orchestrator/targets_spec.lua`, `tests/orchestrator/reviewed_spec.lua`, `tests/orchestrator/review_state_spec.lua`, `tests/orchestrator/review_spec.lua` (since split into it, `review_dispatch_spec.lua`, `review_pick_spec.lua` and `review_worktree_spec.lua` over `tests/orchestrator/support/review_world.lua`), `tests/orchestrator/checkouts_spec.lua`, `tests/shell/tab_spec.lua`, `tests/shell/file_pane_spec.lua`, `tests/shell/object_buf_spec.lua`, `tests/shell/review_keys_spec.lua`, `tests/shell/help_view_spec.lua`, `tests/matrix/drift_translation_spec.lua`, `tests/matrix/store_writes_spec.lua`, `tests/matrix/stale_work_spec.lua`, `tests/matrix/git_write_confinement_spec.lua`, `tests/matrix/safe_display_spec.lua`, `tests/matrix/object_refetch_spec.lua`, `tests/matrix/background_notice_spec.lua`
- **Completes:** FR-010, FR-024, FR-030, FR-032, FR-033, FR-034, FR-035, FR-036, FR-040, FR-076, FR-106, FR-155, AS-013, AS-021, AS-022, AS-023, AS-025, AS-026, AS-027, AS-028, AS-029, AS-030, AS-032, AS-033, AS-034, AS-036, AS-037.

### Phase 6: GitHub threads, drafts and submission (P2) (depends on Phase 5)

- `core/drafts.lua` (per kind; `place`/`place_all` computed, never stored), `core/threads.lua`, `core/gh_mutation.lua` (JSON stdin bodies; only a plan's `PermittedEvent`).
- `core/submit.lua`: `allowed_events`, `EVENTS`, placeable lines from `-U3` hunks, the plan with body-bound drafts quoted, fingerprint, match, `settle_until` (property: an integer never earlier than `started_at + submit_ms / 1000 + 30`). `submit_events_spec` with the owner row.
- `orchestrator/comments.lua` over `CommentsPorts` and the ObjectStore: drafts via `handle.state:apply({ put_draft })`; placement at open and `R` for heads differing from a draft's commit; threads read, reply, resolve (`set_threads`); refused replies via `apply`, ended per AD-24; submit through LC-1 per AD-5 (`hydrate` on every fan-out, claims and settles through the state, the query first on every `retry`, `unmatched` with the query's start time, every failure exit, a `submit_ms` timeout as `lose`); `handle.current()` after every await; local notes via `apply`; new comments on the pushed head of a diverged checkout (FR-039); `note_review_work()` after a draft save, a posted reply and a posted submission; handlers `]t` `[t` `K` `s` `c` `S` `C`.
- `shell/thread_view.lua` (`K` with LSP-hover fallback), `shell/composer.lua`, `shell/submit_view.lua` (offers only `PermittedEvent`s), via `safe_buf`, keys from `view_keys`.
- Extend `core/panel.lua` (Threads, Pending, Outdated, `↷`) and `shell/file_pane.lua` (signs, `]t`/`[t` targets). `wiring/comments.lua`: Comments on `review:on_open`, its handlers; its attach line in `init.lua`.
- Matrix rows: drafts in `drift_translation_spec`; gh_mutation, comments, submit_view in `submit_events_spec`; comments in `stale_work_spec` and `object_refetch_spec` (placement read, placeable diff); draft, note, refused, claim and settle cases in ReviewState's `store_writes_spec` row; thread_view, composer, submit_view in `safe_display_spec`; hostile `reply_refused` and `submit_rejected` reasons in `notify_text_spec`'s `init.lua` row.
- Phase 6 turns CT-6 green, plus the CT-7 testcases whose ids complete here (non-blocking reply, resolve, save and submit included). CT-7's AS-048 and FR-055 cases need merged and closed reviews and go green in Phase 7.
- **Files:** `lua/lookout/core/drafts.lua`, `lua/lookout/core/threads.lua`, `lua/lookout/core/submit.lua`, `lua/lookout/core/gh_mutation.lua`, `lua/lookout/orchestrator/comments.lua`, `lua/lookout/shell/thread_view.lua`, `lua/lookout/shell/composer.lua`, `lua/lookout/shell/submit_view.lua`, `lua/lookout/core/panel.lua`, `lua/lookout/shell/file_pane.lua`, `lua/lookout/wiring/comments.lua`, `lua/lookout/init.lua`, `tests/core/drafts_spec.lua`, `tests/core/threads_spec.lua`, `tests/core/submit_spec.lua`, `tests/core/gh_mutation_spec.lua`, `tests/orchestrator/comments_spec.lua`, `tests/shell/thread_view_spec.lua`, `tests/shell/composer_spec.lua`, `tests/shell/submit_view_spec.lua`, `tests/matrix/submit_events_spec.lua`, `tests/matrix/drift_translation_spec.lua`, `tests/matrix/store_writes_spec.lua`, `tests/matrix/stale_work_spec.lua`, `tests/matrix/safe_display_spec.lua`, `tests/matrix/notify_text_spec.lua`, `tests/matrix/object_refetch_spec.lua`
- **Completes:** FR-031, FR-038, FR-039, FR-050, FR-051, FR-052, FR-053, FR-054, FR-056, FR-057, FR-101, FR-102, FR-105, AS-024, AS-031, AS-035, AS-038, AS-039, AS-040, AS-041, AS-042, AS-043, AS-044, AS-045, AS-046, AS-047, AS-049, AS-050, AS-051, AS-052.

### Phase 7: Merged code and history (P2) (depends on Phase 6)

- `core/history.lua`; `core/notes.lua` (`PlacedNote` computed, markdown); `core/review.lua`: `decide`'s `i` case (only while `behind`, over the PR's files) and the merged and closed views' actions.
- `orchestrator/history.lua`: blame→PR cached via `commit_prs_*` (blame at `resolve_rev("HEAD")` via `need.oids({ head })`); `catch_up` (published): last-look ref or a recent-merge pick, range log via `need.oids({ from })`, grouped by merged PR; `done` (CAS on the last-look ref); the `D` handler.
- Extend `orchestrator/targets.lua` (AD-25): Commit (`RevArg` per AD-8; commit and parent via `need.oids({ sha })`), SinceLastLook (`history.catch_up`), Branch (merge base read through `objects:reads(need.oids({ head, base_branch_tip })).merge_base`, the same refetch-once path; Review's later reads then hold `need.oids({ merge_base })`), the rest of the default target.
- `orchestrator/branch_review.lua` (working state incl. unsaved buffers; viewed and note relocation as `DocChange`s) and `orchestrator/interdiff.lua` (`diff(baseline.reviewed, head)` on the PR's files via `need.pr_oids(n, { baseline.reviewed })`, rebase flag from the baseline), each on fakes.
- Extend `orchestrator/review.lua`: merged and closed PRs read-only, Comment only; `buf_changed` → `branch:on_change` → `state:apply`, token-checked; the `interdiff` effect; the `↻` line; notes keyed by target. `orchestrator/comments.lua`: `copy_notes` and `y` (FR-037's last keys).
- Extend `core/panel.lua` (merged, closed, commit, catch-up, rebased headers) and `shell/peek.lua` (blame answer). `wiring/history.lua` (`:Review since/done`, `<leader>rb`, `D`), `wiring/review.lua` (`i`, `y`, `buf_changed` in its `event_order` slot); the attach line in `init.lua`.
- Matrix rows: history in `git_write_confinement_spec`, `store_writes_spec` (commit-prs), `stale_work_spec`, `object_refetch_spec` (blame, catch-up log); notes and branch_review in `drift_translation_spec`; targets' commit and branch reads, branch_review, interdiff in `object_refetch_spec`; review's `branch:on_change` and `interdiff:compute` in `stale_work_spec`, whose catch-all (2) gains `branch_review.lua`, `interdiff.lua`.
- **Files:** `lua/lookout/core/history.lua`, `lua/lookout/core/notes.lua`, `lua/lookout/core/review.lua`, `lua/lookout/orchestrator/history.lua`, `lua/lookout/orchestrator/targets.lua`, `lua/lookout/orchestrator/branch_review.lua`, `lua/lookout/orchestrator/interdiff.lua`, `lua/lookout/orchestrator/review.lua`, `lua/lookout/orchestrator/comments.lua`, `lua/lookout/core/panel.lua`, `lua/lookout/shell/peek.lua`, `lua/lookout/wiring/history.lua`, `lua/lookout/wiring/review.lua`, `lua/lookout/init.lua`, `tests/core/history_spec.lua`, `tests/core/notes_spec.lua`, `tests/core/review_spec.lua`, `tests/orchestrator/history_spec.lua`, `tests/orchestrator/targets_spec.lua`, `tests/orchestrator/branch_review_spec.lua`, `tests/orchestrator/interdiff_spec.lua`, `tests/orchestrator/review_spec.lua` (since split; see Phase 5), `tests/orchestrator/comments_spec.lua`, `tests/core/panel_spec.lua`, `tests/matrix/git_write_confinement_spec.lua`, `tests/matrix/drift_translation_spec.lua`, `tests/matrix/store_writes_spec.lua`, `tests/matrix/stale_work_spec.lua`, `tests/matrix/object_refetch_spec.lua`
- **Completes:** FR-020, FR-021, FR-022, FR-023, FR-037, FR-055, FR-058, FR-060, FR-061, FR-062, FR-063, FR-064, FR-070, FR-071, FR-075, FR-100, FR-104, FR-107, FR-150, AS-048, AS-053, AS-054, AS-055, AS-056, AS-057, AS-058, AS-059, AS-060, AS-061, AS-062, AS-063, AS-064, AS-065, AS-066, AS-067, AS-068, AS-069.

### Phase 8: Integrations, documentation and CI (P3) (depends on Phase 7)

- `core/relay_item.lua` against `types/relay.lua` (AD-10): `context` total over `ReviewTarget`, `context_line` per kind, items, attributed quotes.
- `shell/relay.lua` (AD-10) and `shell/fugitive.lua` (names loaded via `safe_buf.load_named` only after Review's read answered; the `fugitiveblame` hook). The fugitive-loaded case joins `safe_display_spec`'s object_buf row, and the fugitive row joins `object_refetch_spec`.
- Integration details in `health.lua`; `wiring/integrations.lua` and its attach line in `init.lua`.
- `README.md` and `doc/lookout.txt`: the AD-10 limits, every key with its config name, the timeouts, the NFS `flock` caveat, statusline and tabline snippets driven by the User events.
- **Files:** `lua/lookout/core/relay_item.lua`, `lua/lookout/shell/relay.lua`, `lua/lookout/shell/fugitive.lua`, `lua/lookout/health.lua`, `lua/lookout/wiring/integrations.lua`, `lua/lookout/init.lua`, `README.md`, `doc/lookout.txt`, `tests/core/relay_item_spec.lua`, `tests/shell/relay_spec.lua`, `tests/shell/fugitive_spec.lua`, `tests/matrix/safe_display_spec.lua`, `tests/matrix/object_refetch_spec.lua`
- **Completes:** FR-151, FR-152, FR-153, FR-154, AS-070, AS-071, AS-072, AS-073, AS-074, AS-075, AS-076.

---

## Testing Strategy

Policy for every component:
- **Regression:** the whole suite (`nvim -l tests/run.lua`) stays green; the engine runs it through the bootstrap runner.
- **New tests:** red-then-green through the affected runner, except documentation-only files (`README.md`, `doc/lookout.txt`).
- **Properties:** seeded through `LOOKOUT_SEED`, 100 cases per property by default (`LOOKOUT_PROPERTY_RUNS`); CI runs a second seed with 300.

### Time budget (AD-9)

A Task's stop runs its acceptance check, then its affected check, inside the SubagentStop hook's 300 s less a 30 s reserve; the affected runner (timeout 100 s) launches only if that much time is left. Every spec is designed to these figures on a developer machine:

| Run | Budget |
|---|---|
| One contract's acceptance files | ≤ 45 s green; ≤ 75 s worst case (every testcase failing or pending) |
| A Task's acceptance run (the at most two contracts its claims select) | ≤ 150 s worst case (runner timeout 160 s) |
| A Task's affected run (its changed `_spec.lua` files) | ≤ 90 s (runner timeout 100 s) |
| One unit spec (`tests/core`, `tests/shell`, `tests/orchestrator`, `tests/*_spec.lua`) | ≤ 5 s |
| One matrix spec | ≤ 20 s |
| The whole suite (Wave Gate) | ≤ 15 min (check timeout 30 min) |

How the specs hold it:
1. **Bounded waits.** Every `vim.wait` in an acceptance, shell or matrix spec uses `world.WAIT_MS` (1,500 ms; `LOOKOUT_WAIT_MS` overrides, CI sets 5,000), except the lock-wait case (3,000 ms), latency samples (twice the budget, AD-16's early stop) and CT-16's timeout cases (the configured timeout + 500 ms).
2. **Fail fast.** Modules are `require`d inside each `it`, so a missing module fails before any wait; a testcase ends at its first failed wait.
3. **Shared setup.** Each acceptance file builds its repositories once (`world.template(name, build)`) and copies one per testcase (`cp -a`, tens of ms); `bench.lua` builds once per run; fixtures load once per file.
4. **Short timeouts.** Tests configure `timeouts` in hundreds of ms (gh 300, fetch 400, git 200, submit 500) and stand-in delays of at most 1,500 ms; no real default is waited out (CT-16 reads the armed defaults from the log).
5. **Sized loops.** The CT-8 crash loop's peer saves through `shell/store.lua` directly (no `setup`): 30 kills at seeded 20 to 250 ms (about 15 s). A file over its budget splits its world-building, not its assertions.
6. **The runner.** `scripts/loom-test.ts` runs only the handed `_spec.lua` files under `tests/` (outside `tests/deps/`, `tests/support/`), drops other paths, and writes an empty report when none remain; only `--all` (the suite check) runs every spec.

A run that still exceeds its timeout fails open at the stop (the orchestrator gets a note) and the Wave Gate's suite judges the Task; the overrun is a test-design defect fixed in the Task owning the file.

| Component | Unit Tests | Integration Tests | Property Tests |
|-----------|-----------|-------------------|----------------|
| Result, object_need, config, text, path, repo, sha256 | describe per kind; `split` 3 quiet / 10 loud; empty `ObjectNeed` refused; config parse, defaults, `false` keys, `view_keys`; control-char stripping, fence length; parsers reject `..`, leading `-`, NUL, non-hex; `RevArg`; remotes, fork choice, `ReviewKey`; SHA-256 NIST vectors | — | `fence_for` longer than every backtick run; path parse idempotent; no empty `ObjectNeed`; `describe` one line for every kind, fuzzed fields |
| async, event_order | await order, exactly-once guard, `all` order, a token false after `bump`; slot order, empty slots skipped | — | — |
| LC-1, LC-2, urls | `retry` always to `reconciling`; `unmatched` before, at and after `settle_until`; each failure exit; `claim_lost` with and without a record; `decide`; `age_minutes`; URL goldens, GHE host, foreign thread host refused | — | no undeclared transition (quiet `fail`, loud `switch_off` included); repeated `hydrate` lands where `retry` is legal, `hydrate(nil)` is `idle`; no `replacing` before `settle_until`; `decide` laws over random states and clocks (`gated` while closed; TTL; off only on manual) |
| safe_buf, notify | options on create and `load_named`; sanitized lines and chunks; hostile multi-line message → one clean line; `background` once per kind | fugitive-named buffer with a modeline loads without applying it | `sanitize` leaves no control char but `\t`; idempotent |
| gitcmd, gh_query, gh_mutation | argv goldens; `--` placement; refusal outside refs/lookout and worktrees → `local_failed`; gh argv `api graphql --input -`; a non-`PermittedEvent` refused | — | no argv element from parsed input starts with `-`; any string (`@x`, `true`, `123`, `null` included) decodes from the stdin JSON byte-equal |
| process | — | fake executables: timeout kill → `timed_out`, output cap, env, absolute path, stdin, single answer, return before exit, resumption outside fast events | — |
| hunks, drift, mapping, anchor | goldens (renames, binary, no-EOL, CRLF); clamps | — | SC-001 laws: identity → exact, bounds and order, untouched → exact, relocation composes |
| overlay core, notice, log | label per region, `+N`, styles, status, staleness; once per kind; ring eviction; `timeout_ms` recorded | — | marks inside the buffer; one label per PR region |
| gh_parse, target, generated | fixtures: index pages, cap, PR states with a null merger, every rollup state, threads, reviews, rate limit, auth; every `:Review` form, `invalid`; default target; `of_detail`; pick order; lockfile defaults | — | parse never throws on fuzzed JSON; `of_detail`'s variant follows `PrState` |
| store_merge, store_parse, review_doc, store | merge; lost; `describe_lost`; GC; parse goldens per section and kind, bad items dropped; each `DocChange`; `settle` (posted: its record and the drafts still at their sent revs, never another record; rejected: the record; a settled record unchanged); `key_of` mismatch dropped; two live records refused | temp dirs: lost claims write nothing (`new` over a live record, `replace` over a changed or settled one, stale `draft_revs`); a settle after another session edited a sent draft keeps the edit; concurrent saves (coroutines, a second process); kill between steps; newer schema and unparseable file read-only; a SIGKILLed holder frees the lock at once, a live one makes a waiter answer `local_failed` after 2 s, the lock file is never deleted; a replaced item reported once across load, save and re-read | disjoint edits commute; no item lost; later save wins; `store_parse` and `apply` never throw, never yield a live item without a value or a tombstone with one; `settle` never removes a draft whose rev differs from the one sent |
| ObjectStore | fakes (`GitPort` only): `fetch_pr` records OIDs, skips refs at their OIDs; `sync_heads` batches; one refetch for `pr`, `oids`, `pr_oids`; failed refetch → `object_missing`; timeout → no refetch; `reads` via `read_objects`; identical misses → one fetch, one re-run each; different sets serialized; a queued user fetch before queued background batches (≤ 50 refspecs); prune of unpinned refs | temp repo (CT-15, CT-16 repeat these through `session_ports`) | random interleavings: never two fetches in flight; every read answers once |
| Session, ports | fakes: single-flight, TTL, rate gate (gated manual → `rate_limited`, no gh), stale keeps index, `sync_heads`, `prune`, off on quiet errors; HunkCache via `reads`, keyed by heads; `local_git` has no object read or fetch; `session_ports` binds `notify.line`, `notify.background`, arms `config.timeouts` | temp repo with bare origin, fake gh | — |
| Overlay orchestrator and views | fakes: exclusion, drafts, renames, generation discard | real buffers: extmarks, `]p`/`[p`, peek keys, native picker (preview float closed on choice and cancel), telescope (`use_deps`) | — |
| Review core, panel, inline | viewed status from the doc, next unviewed, adjacent, expanded; `decide` per action, view, `ReviewedRef` and target kind; `should_record`, `cas_old`; `header` for every `Byline`, `ChecksState`, checkout, unknown `Actor`; panel and inline goldens | — | inline keeps the head line count; every panel line has an action; `hunks` ascending; `Byline` follows the target kind; `new` gives `tracked` iff `open_pr`; `decide` total, `interdiff` only while `behind`, `record_reviewed` once per head |
| Review keys and help | resolve with remaps and `false`; help lists registered actions only | bound only in their buffer kinds; unregistered actions unmapped | no two actions share an lhs in a buffer kind, for any remap table |
| Targets, Reviewed, ReviewState | every PR state via `of_detail`, `fetch_pr` and pin, missing PR, URL repository check (other kinds Phase 7); reviewed: no ref, same head, ancestor, rebase, CAS won and lost; state: load, apply, claim, settle, reload fan-out, one base per tab, `set_threads`, nothing after `close` or a stale token | temp repo: reviewed ref CAS; two `ReviewState`s of one key in two processes merge | random `apply`/`reload` sequences: every subscriber sees the same last document |
| Review orchestrator, checkouts, tab, panes | fakes: open via `targets:resolve`; `dispatch` runs effects in order, stops on a stale token; pick header, divergence, `gF` via drift, reads only via `objects:reads`, viewed only via `state:apply`; BranchReview and Interdiff alone | temp repo: tab isolation, snapshot read-only, checked-out editable, worktree create/fail/cleanup (a pinned PR's skipped, removed on `release`), split toggle | — |
| Drafts, threads, submit, LC-1, comments | placement per `Draft` kind; plan split; allowed events; match; in-window query: match settles, no match waits; re-plan after `unmatched` past the window; an `APPROVE` record in a merged tab settles rejected; lost and failed claims end the press | two Comments over one real `shell/store` temp dir and a counting fake GhPort: rejected, timeout, lost, restart once and twice, a second session inside the window | random interleavings of two sessions' steps (claim, send, answer, query, settle, restart, draft edit; one session's replace, post and settle before the other's replace included): per submission at most one review lands, no draft or edit lost |
| History, notes | blame and fugitive-line parsing, PR choice, grouping, rebase; `catch_up` with and without a last-look ref; notes markdown | temp repo: last-look CAS, recent merges, branch review with unsaved edits | — |
| relay_item, relay, fugitive | item goldens, attribution; `context`/`context_line` per target kind | pinned relay with a capturing transport; pinned fugitive | quoted text never breaks its fence; `context` total; a context line is one line |
| Owned rules, acceptance | — | `tests/matrix/*_spec.lua` ("Owned rules"); CT-2 to CT-14 through `setup` (AD-15), CT-15 and CT-16 through `session_ports`; budgets and timeouts per AD-16 | CT-1 laws |

---

## Security & NFR Notes

- **Security.** AD-8, one owner per trust boundary: GitHub data `core/gh_parse.lua`; `:Review` arguments `core/target.lua`; processes `shell/process.lua` with argv and stdin bodies from `core/gitcmd.lua`/`gh_query.lua`/`gh_mutation.lua`; file writes `shell/store.lua`; stored files `core/store_parse.lua`; objects and fetches `orchestrator/object_store.lua`; notifications `shell/notify.lua`; screen `shell/safe_buf.lua` (real files in private worktrees follow the user's modeline setting, noted in `doc/lookout.txt`); agents `core/relay_item.lua`; browser `core/urls.lua`; test dependencies pinned (AD-21). `gh` owns auth (FR-150, NFR-010).
- **Performance** (NFR-002, NFR-005, SC-009; p95, network excluded): hunks cached per `(HEAD, pr head, path)`, base lines per blob; an edit recomputes drift only (~1 ms per 2,000 lines); parallel hunk loads; 200 PRs from at most 2 pages, file lists capped at `first: 100` (a larger PR is `files_truncated`; its overlay uses `git diff --name-only` after fetch); the panel before any file diff. Responsiveness and reliability: AD-4, AD-5, AD-13, AD-16, AD-23.
- **Platforms.** The lock needs LuaJIT `ffi` (every official Linux and macOS build; without it writes answer `local_failed`, health says why); on NFS `flock` may not hold (`doc/lookout.txt`). Neovim 0.10: `vim.text.diff` falls back to `vim.diff`; CI covers 0.10.4. `git check-attr --source` needs git 2.40; below it generated-file detection uses lockfile defaults with one health warning.

---

## Prerequisites (operator, before Task population; not decomposed)

Per AD-9 the orchestrator commits this harness and installs the manifest after the plan is approved and before Task population; then the operator runs `scripts/fetch-test-deps.sh` once (AD-21).

- `tests/run.lua`: relay's runner plus file arguments; `--all` (every `tests/**/*_spec.lua` outside `tests/deps`, `tests/support`); `--filter <text>`; `--junit <path>`: one `<testsuite>` per spec file (name and file = repo-relative path), one `<testcase classname=<path> file=<path> name=<it() name>>` per case, `<failure>` on failure, a `(load)` testcase with `<error>` for a file failing to load; seed from `LOOKOUT_SEED` (default 20261211), property runs from `LOOKOUT_PROPERTY_RUNS` (default 100); after every testcase the registered after-each checks (repo.lua's SC-002 check), a failed one failing that testcase; exit 1 on any failure; with neither files nor `--all` it runs nothing and writes an empty report.
- `scripts/loom-test.ts`: `bun scripts/loom-test.ts --junit <path> (--all | [files...])`; keeps only handed `_spec.lua` files under `tests/` (not `tests/deps/`, `tests/support/`), resolved from the repo root; none left → an empty `<testsuites/>` report, exit 0; else spawns `nvim --headless -l tests/run.lua --junit <abs path> <files...>` (or `--all`), inherits stdio, exits with nvim's code.
- `tests/deps.lock` and `scripts/fetch-test-deps.sh` (AD-21): name, URL and pinned commit for plenary.nvim, telescope.nvim, vim-fugitive, relay.nvim; the script clones each into `tests/deps/<name>` at its pin, a no-op when present; the only network step.
- `tests/support/repo.lua`: working repo + bare "origin" (`uploadpack.allowAnySHA1InWant=true`) with `refs/pull/N/head`; commit, branch and PR-head helpers; `state_snapshot(repo)` (refs outside `refs/lookout`, index checksum, stash list, `git status --porcelain=v2`) and `assert_unchanged`. Every working repo it builds (template copies included) is snapshotted and registered, its own mutating helpers re-snapshot, and its after-each check asserts each registered repo unchanged, then clears the list (SC-002).
- `tests/support/bin/gh`: stand-in gh on `PATH` (`#!/usr/bin/env -S nvim -l`) answering from the scenario JSON in `LOOKOUT_FAKE_GH` (responses keyed by GraphQL operationName or REST path, each a queue of `{stdout | stdout_file, stderr, exit, delay_ms}`); logs each call (argv, stdin, operationName, the stdin JSON's variables) as a JSON line to `LOOKOUT_FAKE_GH_LOG`; server state in `LOOKOUT_FAKE_GH_STATE`: a response may `append` a value built from the call's variables to a named list before its delay and exit, a later one answering from it (`stdout_state`), so timed-out and lost submissions reach `my_reviews`; `auth status` and `repo view --json parent` answer from the scenario.
- `tests/support/bin/git`: git shim on `PATH`; logs argv with start and end times to `LOOKOUT_FAKE_GIT_LOG` (JSON lines); sleeps `LOOKOUT_SLOW_GIT`'s delay for named subcommands (`diff:200,show:200,fetch:1500`); execs the real git in `LOOKOUT_REAL_GIT`. `tests/support/gh.lua`: write a scenario, read the call log, count by operationName, read server state.
- `tests/support/world.lua`: temp HOME and XDG dirs; `PATH` with `tests/support/bin` first; `WAIT_MS` (1500, or `LOOKOUT_WAIT_MS`); `template(name, build)` builds a repository once per run and copies it per testcase; stand-ins for `vim.notify`, `vim.ui.select`, `vim.ui.open`, `vim.lsp.buf.hover`, `os.time` (captured, restorable); `restart()` unloads `lookout.*` and clears its augroup, commands and maps; `reset()` closes extra tabs and buffers and restores stand-ins; `use_deps(names)` (AD-21); never calls `setup`, dispatches or waits.
- `tests/support/bench.lua`: the benchmark world (AD-16), built once per run with `git fast-import`; `p95(samples)` by nearest rank; a sampler with AD-16's per-sample cap and early stop, timing from before a dispatch to a User autocmd.
- `.gitignore`: add `.impeccable/`, `tests/deps/`, `.loom/completion-reports/`.

Install the manifest by writing it to a temp file and passing it through `bun "$LOOM_DIR/engine/src/cli.ts" helper write-verification-manifest`:

```json
{"schemaVersion": 2, "kind": "loom-verification-manifest",
 "checks": [{"id": "project:suite", "scope": "wave", "executable": "bun", "cwd": ".", "timeoutMs": 1800000,
   "args": ["scripts/loom-test.ts", "--junit", ".loom/completion-reports/suite.junit.xml", "--all"],
   "report": {"kind": "required-file", "path": ".loom/completion-reports/suite.junit.xml"}}],
 "acceptanceRunner": {"executable": "bun", "cwd": ".", "timeoutMs": 160000,
   "args": ["scripts/loom-test.ts", "--junit", ".loom/completion-reports/acceptance.junit.xml", "{files}"],
   "report": {"kind": "required-file", "path": ".loom/completion-reports/acceptance.junit.xml"}},
 "affectedRunner": {"executable": "bun", "cwd": ".", "timeoutMs": 100000,
   "args": ["scripts/loom-test.ts", "--junit", ".loom/completion-reports/affected.junit.xml", "{files}"],
   "report": {"kind": "required-file", "path": ".loom/completion-reports/affected.junit.xml"}},
 "testFileSuffixes": ["_spec.lua"], "distillPass": "on", "taskMutationCheck": "off"}
```

Both runner timeouts are within the engine's 240,000 ms cap, and 160 s + 100 s fits the stop hook's 270 s, so the affected runner always launches after an acceptance run that finished in time. `taskMutationCheck` is off: Loom mutates only TypeScript, JavaScript and Java.

---

## Verification

1. Harness smoke test: `bun scripts/loom-test.ts --junit /tmp/x.xml tests/core/result_spec.lua` exits 0 and writes per-file JUnit; `bun scripts/loom-test.ts --junit /tmp/y.xml lua/lookout/core/result.lua` writes an empty report and runs nothing.
2. Full suite: `nvim -l tests/run.lua --all` reports `N passed, 0 failed`; again with `LOOKOUT_SEED=<other>`. It finishes within 15 minutes.
3. Latency and responsiveness: `nvim -l tests/run.lua tests/acceptance/session_spec.lua tests/acceptance/adapters_spec.lua tests/acceptance/overlay_latency_spec.lua tests/acceptance/review_latency_spec.lua` passes (Phase 3 shares, timeouts, SC-009), each within its time budget.
4. CI: the 4-configuration matrix passes (SC-010).
5. Manual checks (SC-011): overlay colors (open, draft, mine); draft dimming; the inline diff's look; in a real GitHub repository the overlay, `:Review`, a draft and a submit on a test PR.
6. Dotfiles wiring (operator, outside this repository): `~/.dotfiles` gains `roles/home-manager/core-apps/neovim/lua/plugins/lookout.lua` (`"peterstorm/lookout.nvim"`, `dev = true`, `main = "lookout"`, `event = "VeryLazy"`, `opts = {}`), as for relay.
