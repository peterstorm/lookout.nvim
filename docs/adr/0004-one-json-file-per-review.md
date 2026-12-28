# ADR-0004: One JSON file per review, a brief lock, item-level revision merge

## Status
Accepted (2026-12-14)

## Context
lookout keeps durable review state: drafts, viewed marks, local notes, replies GitHub refused, and submission records. It must survive a restart and be shared by every worktree of a repository (FR-100). Two Neovim sessions, often in two worktrees, can edit the same review at once. A session can also be killed in the middle of a write. NFR-020 requires that every write leaves the old document or the new one, never a mix. NFR-023 requires that an edit replaced by another session's later save is reported to its author, never dropped silently.

The plugin runs inside Neovim's event loop. It has `vim.uv` file primitives and LuaJIT `ffi`, and it has no database or daemon. A lock that waits blocks the editor, so any lock must be held briefly. A stale lock left by a killed process must not block saves or need a person to clear it. A save must also not be a check-then-write that another session can slip between. The submission protocol (ADR-0005) needs the same lock to make an atomic compare-and-swap claim on the freshly read file. The plan's seed for this decision is AD-4 in `.claude/plans/2026-12-11-lookout-nvim.md`.

## Options Considered

1. **One JSON file per review, a kernel `flock`, and a per-item revision merge under the lock** (chosen)
   - Pros: the lock is held only for milliseconds (read, merge, write). Read-merge-write under it removes the check-then-write race. Revision ids decide "edited by both" exactly. `rename` gives old-or-new. Saves to different reviews never contend.
   - Cons: needs LuaJIT `ffi` for `flock(2)`. Revision bookkeeping and tombstones in every item. Lost-edit detection needs each writer's saved revs.

2. **A file per item**
   - Pros: two sessions rarely touch the same file.
   - Cons: loading a review means listing a directory. A save needs many fsyncs. A submission must clear drafts and add a record in one atomic write, which no single rename can do across files.

3. **One file per repository**
   - Pros: one file to locate and parse.
   - Cons: every save of every review contends for one lock, and every write rewrites every review's state.

4. **Last writer wins (no merge)**
   - Pros: simplest possible save.
   - Cons: a peer's save silently discards this session's edits, which violates NFR-023.

5. **An `O_CREAT|O_EXCL` lock file, broken when old**
   - Pros: works without `ffi`.
   - Cons: two waiters can both judge the lock stale and both hold it. Every break made only through the filesystem (rename it aside, then re-check) keeps that window. A killed holder leaves a lock that every waiter must time out on.

## Decision
**Each review is one JSON file in the git common directory. It is written only under a kernel `flock` of a sibling lock file, as lock, re-read and parse, pure per-item merge, tmp, fsync, rename.**

- **Location.** `<git-common-dir>/lookout/reviews/<repo key>/<review key>.json`, shared by every worktree. `store.new` takes `common_dir`, `repo`, `writer`, `rev_id`, `now`, `on_lost` and `on_dropped` (`types/store.lua`), and derives every path component through `core/repo.lua` (`repo_key`, `key_string` over a `ReviewKey`). The file holds `schema = 1`. A newer schema loads as `readonly{reason = "newer_schema"}`; a file that is not this review's document loads as `readonly{reason = "unparseable"}` and is announced once as a `local_failed{op = "store.load"}` line through `on_lost`, the store's only notification channel (ADR-0026, ADR-0027). Every write to either answers `local_failed`, so lookout never overwrites a file it could not read.
- **Items.** The sections are `drafts`, `viewed`, `notes`, `refused` and `submissions`, each a table keyed by `review_doc.key_of(section, value)`. An item is live, `{rev, prev_rev, older_revs, at, deleted = false, value}`, or a tombstone, `{rev, prev_rev, older_revs, at, deleted = true}`. A deletion is always a tombstone, never an absent key. `rev` is a fresh id per edit, from `rev_id`. The last-reviewed head and the last-look point are not items: they are the refs `refs/lookout/reviewed/<repo-key>/<n>` and `refs/lookout/last-look/<branch>`, moved by compare-and-swap `update-ref` (`orchestrator/reviewed.lua`, `orchestrator/history.lua`).
- **One writer per tab.** Only `orchestrator/review_state.lua` calls `load`, `save`, `claim_submission` and `settle_submission`. Edits are `DocChange`s applied by the pure `core/review_doc.apply` (ADR-0024).
- **Turns.** The calls on one file take turns in one Neovim, a `load` included (`shell/store.lua`, `take_turn`), so each sees what the one before it stored and none waits on a lock this Neovim holds itself.
- **The lock** (`shell/store.lua`, `lock`). The store opens `<file>.lock` with `vim.uv.fs_open` and calls `flock(fd, LOCK_EX | LOCK_NB)` through LuaJIT `ffi`, retrying every 20 ms for up to 2 s, then answering `local_failed{op = "lock"}`. The kernel releases the lock when the descriptor closes or the process dies, so no stale lock exists. The lock file is never deleted: deleting it would let two waiters lock two different files. Without `ffi`, every write answers `local_failed{op = "lock"}` and `:checkhealth lookout` says so. There is no non-atomic fallback.
- **Save.** Under the lock the store re-reads and parses the file through `core/store_parse.lua`, runs the pure `core/store_merge.merge(base, mine, theirs, now)`, writes `<file>.<pid>.<hrtime>.tmp`, fsyncs it and renames it over the file. A failed write, fsync or rename unlinks the tmp and answers `local_failed`. The directory is then fsynced best effort: if it cannot be opened or fsynced the save still answers ok, because the rename has happened and the file holds the old or the new document whole. Claims and settles take the same path, with `review_doc.claim`/`settle` in place of merge. Everything from opening the tmp to the directory's fsync runs off the main loop, so a slow disk never holds the editor up. The lock is freed off the main loop as well, so neither does a prompt in this Neovim keep another session waiting. On `VimLeavePre` Neovim waits up to 10 s for work still under way (`store.finish`).
- **Merge, per item id.** Only theirs changed: theirs. Only mine changed: mine. Both changed: mine (the later save), reported as a conflict unless the contents are equal. An item missing from mine was not changed by mine. Tombstones merge like edits, and a save drops tombstones older than 30 days (the clock is `merge`'s `now`). Every item stored from mine records in `prev_rev` the rev it knowingly replaced, and in `older_revs` the revs that one had knowingly replaced in turn, newest first and at most 32.
- **Lost edits (NFR-023).** `store_merge.lost(saved_revs, theirs)` names each item now stored under a rev that is neither this writer's saved rev nor one whose `prev_rev` or `older_revs` names it; each entry carries the replacing item. It runs on every `load`, on every save's re-read under the lock, and on `ReviewState:reload` (FocusGained and `R`). Each item is reported once through `on_lost`, with a `describe_lost` line, and the writer adopts the winner's rev.
- **Saved revs are per checkout and on disk.** The writer id is the checkout's toplevel, so it is the same across restarts. Its saved revs live at `<git-common-dir>/lookout/saved/<repo key>/<16 hex of sha256(writer)>/<review key>.json`. A replacement made while this Neovim was closed is therefore reported by its next load; a per-process id would start every session with no saved revs and never report it. A failed saved-revs write fails the load or save that made it with `local_failed` (a save's review document is already written by then), and the next load or save retries it.
- **Two Neovims in one checkout.** They share a writer id and a saved-revs file but keep their saved revs apart in memory. While both run, each reports from its own memory. After a restart, the session loads whichever saved revs were written last, so a lost-edit line can appear twice, or not at all if the other Neovim had already adopted the winner's rev. The review file and its merge are unaffected: no edit is lost beyond the later-save-wins rule.
- **Commit-to-PR cache.** `commit-prs/<repo key>.json` (FR-104) uses the same lock, parse and rename. The PR that merged a commit into a branch never changes, but the commit can enter others later, so a put joins the commit's stored list with the new one by PR number, the newer answer winning (`core/history.join_prs`).

## Consequences

**Positive:**
- The lock is held only while one file is read, written and flushed, and never while anything waits for the user. A SIGKILLed holder frees it at once (`tests/acceptance/store_spec.lua`, "writes that are interrupted").
- Two sessions that save different items both keep their edits, and neither waits on the other. Revision ids make "replaced without being seen" exact, so the lost-edit notice fires once and only for real losses, also across restarts.
- The atomic write that ADR-0005's claims and settles need is the same primitive that saves use.
- `tests/matrix/store_writes_spec.lua` checks the whole protocol (locked, re-read through `store_parse`, tmp and rename) for every module that persists state.

**Negative:**
- Persistence depends on LuaJIT `ffi`. A Neovim without it can read state but never save it.
- When both sessions change the same item, the later save wins and the other edit is lost. It is reported, but not kept.
- Two Neovims open in the same checkout can repeat or miss a lost-edit line after a restart. This is accepted without mitigation: telling them apart would need a per-process writer id, which loses the cross-restart report for the common single-session case.
- On a filesystem or crash where the directory fsync did not persist, the rename may be undone after power loss and the previous document reappear. NFR-020's old-or-new still holds, but the last save can be lost without a notice.
- An item another session edits more than 33 times before this one looks again is reported as replaced, though it was not: `older_revs` is kept short so that the file does not grow without end. A lookout from before `older_revs` drops the field from what it writes, with the same effect.
- An edit is on screen before it is on disk. A Neovim killed in between loses it, and so does one whose disk takes longer than the 10 s its exit waits.
- Tombstones grow the file for 30 days, and every save rewrites the whole review file.
- A lock held past 2 s fails the save with `local_failed`. The edit stays in memory and is retried on the next save; it is not queued.
- "Never overwrites a file it could not read" holds per file, not per item. An item that fails to parse is dropped at load (ADR-0026), and since every save is built from the parsed document, the next write by any session erases it from the file. The session that reads the file logs every drop, and names the file once when a draft or note was dropped, so the user can copy it before the next write (ADR-0026). The session that wrote the item is not told.
