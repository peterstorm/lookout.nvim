# ADR-0022: Every git object read goes through the ObjectStore

## Status
Accepted (2026-12-14)

## Context
Many parts of lookout read git objects: the overlay's PR hunks, review-tab file contents and diffs, object buffers, the interdiff, the catch-up log, blame-to-PR, a draft's drift relocation, the placeable-line diff that submit uses, a commit target's parent, and the merge base of a branch review. Any of those objects can be missing locally. A force-push, a pruned `refs/lookout/*` ref or a `git gc` can remove a commit that lookout read a minute earlier. FR-074 says the system MUST re-download once before it reports `object missing`.

The refetch needs information the git adapter does not have: which PR the read serves, that PR's recorded head and base OIDs, and which other commits the read names. A failed read must also be classified. Only `object_missing` justifies a fetch. A timeout or any other failure must not start one, because ADR-0013 forbids automatic retries. Fetches also contend for ref locks, so the refetch has to share the one fetch queue (ADR-0023).

With about a dozen read sites spread over orchestrators and shell views, a rule that every site must remember to wrap its reads will break as soon as someone adds a new read. The decision has to make a read that skips the rule hard to write and easy to detect.

## Options Considered

1. **Two port classes. Only the ObjectStore holds object reads, and every read goes through one method**
   - Pros: A module cannot read objects without an `ObjectNeed` and the ObjectStore. The refetch policy is written once and tested against a fake `GitPort`. The recorded OIDs, the queue and the miss handling stay together in one module.
   - Cons: Every reader takes the ObjectStore as a dependency and builds a need. Lua has no compiler to enforce the split, so a static spec has to do it.

2. **Each site wraps its own `GitPort` calls**
   - Pros: No new indirection, and each site knows its own PR and OIDs.
   - Cons: About a dozen copies of the rule. A new read can skip the wrapper without anyone noticing. Concurrent misses at different sites cannot share a refetch.

3. **Refetch inside `shell/git.lua`**
   - Pros: One place, and callers do not change.
   - Cons: The adapter does not know which PR or OIDs a read needs, so it could only guess. It would put policy in the imperative shell, and it would race the ObjectStore's fetch queue for ref locks.

## Decision
**Two port classes: the full `lookout.GitPort` reaches only the ObjectStore, every other module carries `lookout.LocalGitPort`, and every object read runs through `objects:read_objects`, which owns FR-074's single refetch.**

- **Ports** (`lua/lookout/types/overlay.lua`). `lookout.GitPort` is the full adapter (`lua/lookout/shell/git.lua`). `lookout.LocalGitPort` has `facts`, `read_ref`, `resolve_rev`, `update_ref`, `worktree_add`, `worktree_remove`, `worktree_list`, `worktree_state`, `on_a_ref`, `delete_ref` and `hash_object`. It has no commit, tree or blob content, no `fetch` and no ref listing. `shell/ports.lua`'s `local_git(git)` builds a value with exactly those methods. The wiring modules give it to Targets, Reviewed, Review, Checkouts and History. Comments has no git port and reads only through the ObjectStore.
- **Reads** (`lua/lookout/orchestrator/object_store.lua`). `objects:reads(need)` returns `lookout.ObjectReads`: `show`, `diff`, `diff_files`, `log`, `merge_base`, `rev_list_count`, `is_ancestor`, `check_attr` and `blame_line`. Each one wraps the matching `GitPort` method in `objects:read_objects(need, read, cb)`. A read that is not a single git call uses `read_objects` directly. For example, `Review:worktree` runs `Checkouts:create` as the read inside `read_objects(need.pr(n), …)`.
- **Needs** (`lua/lookout/core/object_need.lua`). `ObjectNeed` is `pr{pr}`, `oids{oids}` or `pr_oids{pr, oids}` (ADR-0027) and is never empty. `pr(n)` raises on a bad PR number. `oids` and `pr_oids` return `local_failed{op = "object_need"}` for an empty list or a malformed SHA. They lowercase and dedupe the OIDs and copy them into a new list.
- **The rule (FR-074).** `read_objects` runs the read. If the read answers anything other than `object_missing`, including a timeout, that answer goes back unchanged. On a miss, the ObjectStore builds the need's refetch set: the PR's recorded `<head>:refs/lookout/pr/<repo-key>/<n>` and `<base>:refs/lookout/base/<repo-key>/<n>`, and `<oid>:refs/lookout/commit/<oid>` for each OID. It fetches that set once at `user` priority through the queue (ADR-0023), so concurrent identical misses join one fetch, and a read that started before such a fetch ended takes its answer instead of fetching again. Then it re-runs the read once. A second miss, a failed refetch, or an empty set (a PR with nothing recorded) answers `object_missing{sha, pr?}`, which is only logged: whoever asked shows it (ADR-0013).
- **Enforcement.** `tests/matrix/object_refetch_spec.lua` owns the rule. Its rows cover each need kind, the parallel miss, and every reader site. Its static catch-alls require four things. (1) Outside `object_store.lua`, `shell/git.lua` and `shell/ports.lua`, no file fetches or reads objects on a `git` value. (2) In `types/`, `GitPort` is a field type only of `SessionPorts` and `ObjectStorePorts`. (3) `shell/object_buf.lua` and `shell/fugitive.lua` neither require the git adapter nor run a process. (4) The `"oids"` and `"pr_oids"` literals appear only in `object_need.lua` and `object_store.lua`.

## Consequences

**Positive:**
- A new reader can only get object content from `objects:reads(need)`, so FR-074 applies to it without extra code. A bypass fails catch-all (1) or (2) even though Lua has no type checker.
- The refetch knows exactly what to fetch, because the ObjectStore is the only holder of the recorded PR OIDs. A timeout or other failure is never fetched again, which keeps ADR-0013's no-retry policy.
- Object buffers and the fugitive bridge show only lines that Review already read, so they cannot cause a second, unguarded read.

**Negative:**
- "A bypass is a type error" holds only as far as the annotations go. CI runs no LuaLS check. The split is enforced by `local_git` returning a table without the methods, which fails at runtime, and by the static spec, whose matching is textual and could miss an aliased call.
- Every reader must build an `ObjectNeed` and take the ObjectStore as a dependency, which adds plumbing to read sites that never miss in practice, such as blame of `HEAD` or a branch tip.
- **Departures from the plan, as built:**
  - The plan first gave the Session a `LocalGitPort` (AD-22 now records the build). Instead, `SessionPorts.git` is the full `GitPort`. `Session.for_dir` builds the ObjectStore from it and keeps only its `facts` reader itself.
  - A refetch that failed only because another process held a ref lock (`cannot lock ref` or `.lock': File exists`) still re-runs the read once, because that process may have landed the object. This is narrower than the plan's statement that a failed refetch answers `object_missing`.
  - `reads(need)` raises at once on a value that is not an `ObjectNeed`.
- One known gap: a fugitive `:Git blame` line names its commit by an abbreviated SHA, which no fetch can name, so a commit lost after fugitive read it is not refetched.
