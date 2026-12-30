# ADR-0023: The ObjectStore owns object access; fetches are serialized and joined

## Status
Accepted (2026-12-14)

## Context
lookout fetches into its private refs (ADR-0014) for three reasons. A user action fetches a PR's head and base (`fetch_pr`). A refresh fetches the heads that moved since the last good index (FR-103, which can be hundreds of refspecs). A read that answers `object_missing` refetches once before it reports the miss (FR-074, ADR-0022). All three write the same `refs/lookout/pr|base|commit/*` refs, and they can overlap: a refresh runs while a review tab loads, and `async.all` fans one tab's reads out in parallel.

Two `git fetch` processes that write the same ref contend for its lock, and one of them fails. When that happens to a refetch, the read reports `object_missing` even though the other fetch has just put the object back. Three parallel reads of one lost head would also start three identical fetches. A user fetch queued behind a large background sync would wait for all of it.

Something also has to own the state these fetches need: the PR OIDs recorded for the refetch, the pins that keep refs alive, and pruning. If any module could reach `git fetch`, every one of them would have to coordinate.

## Options Considered

1. **One ObjectStore per repository that owns every fetch and puts it through one serialized, joining, prioritized queue (chosen)**
   - Pros: concurrent fetches inside one Neovim never contend for a ref lock. Identical requests cost one fetch. A user fetch waits for at most the one batch in flight. All fetch state lives in one module.
   - Cons: fetches never run in parallel. Fetches from another Neovim are not covered.

2. **Single-flight on the refetch only**
   - Pros: smallest change, and parallel misses of one need share a fetch.
   - Cons: a refetch can still race `sync_heads` or `fetch_pr` on the same ref, and each of the other fetch kinds needs its own dedupe.

3. **Let git's ref locking fail, then retry**
   - Pros: no queue.
   - Cons: a retry loop is what ADR-0013 rules out. The failure looks like a real fetch failure, and each retry adds load against a remote that is already busy.

4. **The Session holds the GitPort and fetches**
   - Pros: one fewer module.
   - Cons: it mixes index lifecycle with object policy, and every orchestrator that reads objects would then depend on the whole Session.

## Decision
**`lua/lookout/orchestrator/object_store.lua` is the only module that uses `lookout.GitPort` beyond its `facts` reader. The Session receives the full GitPort in `SessionPorts.git` (ADR-0022) only to build the ObjectStore over it, and keeps only `facts`. Each `git fetch` the ObjectStore runs goes through one private queue per Session that joins identical sets, runs one fetch at a time and puts user fetches ahead of background ones.**

- **The split.** `object_store.new(facts, ObjectStorePorts)` (`types/overlay.lua`) holds the recorded OIDs (`lookout.RecordedPr{head, base?}` per PR, replaced whole on every record), `fetch_pr`, `sync_heads`, the FR-074 refetch inside `read_objects`, `reads(need)`, `pin` (it answers the lease that releases the pin), `pinned`, `prune` and `drop_reviewed`. `orchestrator/session.lua` holds the facts, the gh port, the index under LC-2 (ADR-0018), single-flight refresh, the TTL and rate gate and `refreshed`. It builds the store in `choose()` and exposes it as `session:objects()`. The static rows of `tests/matrix/object_refetch_spec.lua` fail any other module that fetches, reads objects or declares a `GitPort` field. `SessionPorts.git` is the one other `GitPort` field the scan allows; the scan of calls still fails `orchestrator/session.lua` if it fetches or reads an object.
- **The queue.** `fetch_queue(git, source, log)` returns the private `{ fetch(specs, priority, cb, since?), watch() }`.
  - Identity: `canonical(specs)` dedupes and sorts the refspecs by `"<oid>:<ref>"`. A request whose key matches the job in flight, or one that is queued, adds its callback to that job. A `user` request that joins a queued `background` job promotes it to `user`. `watch()`, taken before a read starts, collects the fetches that end from then on; a request that passes it as `since` takes the answer of an ended fetch of the same set.
  - Order: one `git.fetch` runs at a time, also between the Sessions of one repository's worktrees: each fetch takes its turn in the lane they share (`RepoShare.fetches`, ADR-0032), and the job is picked when the turn comes. `next_job` takes the first queued `user` job, or else the first job. When a fetch finishes, the next job starts before the joined callbacks are answered, so a request that a callback makes waits behind the jobs already queued.
- **Priorities.** `fetch_pr` and the refetch are `user` requests. `sync_heads` sends its heads in `background` batches of at most 50 refspecs (`BATCH`), one queue job per batch, so a user fetch waits for at most one batch, and one fetch of each other worktree's Session. Before queueing, `fetch_pr` (through `read_ref`) and `sync_heads` (through `list_refs`) drop refs that are already at their OID.
- **Joined refetch.** Parallel reads that miss on the same need build the same set and join one fetch. Each joiner then re-runs its own read once. If the fetch failed, every joiner answers `object_missing`, and each asker shows its own (ADR-0013).
- **The cross-process limit.** The queue is per process. When the refetch fails and `lost_ref_lock` matches git's `cannot lock ref` or `<file>.lock': File exists`, the failure counts as joinable: another process was fetching the same refs, so the read is still re-run once under FR-074's single re-run. A second miss answers `object_missing`.

## Consequences

**Positive:**
- Within one Neovim, fetches never fail on ref-lock contention, and a restored object is never reported missing. A property test in `tests/orchestrator/object_store_spec.lua` ("random interleavings") checks that at most one fetch is ever in flight and that every request is answered exactly once.
- N parallel reads of one lost head cost one fetch (`tests/matrix/object_refetch_spec.lua`, "parallel-miss"). A `fetch_pr` queued behind a 3-batch `sync_heads` starts right after the batch in flight ("the fetch queue" tests).
- A read that bypasses the refetch can only be added by giving some module a `GitPort`, and the matrix's static rows catch that. The Session is the exception: it holds the full adapter, so a Session edit could call `git.fetch` past the queue and the FR-074 refetch, and only the static scan guards that.

**Negative:**
- Fetches are strictly sequential. A slow `sync_heads` batch delays a user fetch by one batch, up to `fetch_ms` (120 s, `core/config.lua`) when the remote hangs. That wait is outside CT-14's budget, which assumes refs already at their OIDs (ADR-0016).
- Two Neovim processes can still contend for a ref lock, because the in-process queue cannot serialize them. The ref-lock rule recovers a refetch by re-running its read once. A `fetch_pr` or `sync_heads` that loses a lock is answered or noticed as `fetch_failed`. The next refresh syncs the same heads again, since a failed sync leaves the index stale.
- `lost_ref_lock` matches git's stderr text, so a change in git's wording turns that case into a plain failed refetch.
- **Departures from the plan.**
  - The plan first put a `LocalGitPort` in the Session (AD-22 now records the build). As built, `SessionPorts.git` is the full `GitPort`, which the Session passes to `object_store.new`. The Session keeps only its `facts` reader.
  - Promoting a joined background job to `user`, and starting the next job before answering, are refinements that the plan did not state.
