# ADR-0013: No automatic retry, a rate-limit gate, one notice per kind

## Status
Accepted (2026-12-14)

## Context
Most of lookout's GitHub and git traffic is background work that no keypress asked for. FocusGained and BufEnter refresh the open-PR index, the Session syncs changed PR heads, the ObjectStore prunes refs, and Checkouts cleans up closed private worktrees. Any of these can fail: the network drops, GitHub answers 5xx, a token expires, or the GraphQL rate limit runs out. FR-072 says such failures must not interrupt the user. That means at most one notification per error kind per session, the last good data kept, and staleness shown in the statusline. NFR-022 adds that every operation ends in a result or one visible error.

Focus and buffer events can fire many times a minute, so the failure policy decides how loud and how costly lookout is when GitHub is unhealthy. A retry loop would multiply requests against an exhausted rate limit and keep the editor busy with timers. Notifying on every failure would bury the user. Mutations need even more care: a reply, a resolve or a review submission whose outcome is unknown must never be resent blind, or it may post twice (FR-057, ADR-0005).

Two re-attempts are required by the spec and cannot be avoided. FR-074 requires one re-download before `object_missing` is reported, because a force-push can leave a needed commit absent locally. FR-057 requires a check for an earlier review before an unknown submission is posted again. The decision has to bound everything else. It was seeded as AD-13 in `.claude/plans/2026-12-11-lookout-nvim.md`.

## Options Considered

1. **No automatic retry, a rate-limit gate in LC-2, one background notice per kind**
   - Pros: Behaviour is predictable: the next natural trigger is the retry. There are no timers and no retry state outside the index machine. Once the limit is spent, no further gh calls are made. Background noise is bounded by the number of error kinds. Mutations are never repeated.
   - Cons: A transient blip stays visible (stale index, one notice) until the next focus, BufEnter past the TTL, or manual refresh. A later, different failure of an already-noticed kind is not shown.

2. **Exponential backoff on failed background work**
   - Pros: Recovers from a transient failure without user action.
   - Cons: Adds timers and per-operation backoff state to a feature that already re-triggers on focus. It still needs a rate-limit rule, and it competes with the user's own manual refreshes.

3. **Retry every read once**
   - Pros: Hides most single-request blips.
   - Cons: Doubles worst-case latency against the NFR budgets (ADR-0016). It hides real flakiness. It spends rate limit twice on a failing call. It still needs a separate rule for mutations.

## Decision
**lookout never re-attempts failed work on its own. The only exceptions are FR-074's single refetch and FR-057's reconciliation. A `rate_limited{reset_at}` failure of an index refresh closes a gate until `reset_at`, and `shell/notify.background` shows a background failure once per error kind per Neovim session (`local_failed` once per op family, ADR-0007).**

- **Failed refresh keeps the last good data.** LC-2 (`lua/lookout/core/index_machine.lua`, ADR-0018) moves `fresh`/`stale` to `stale` on a loud `fail`, keeping the index and its `at`. With no good index it moves to `failing`. The statusline shows `stale Nm` via `age_minutes`. The next trigger tries again: focus, `enter` once `tried_at` is older than `ttl_s`, or `:Review refresh`/`R`.
- **The rate-limit gate lives in the machine.** When a `stale` or `failing` state holds a `rate_limited` error and `now < reset_at`, `decide` answers `gated{reset_at}` (`lookout.RefreshDecision`, `lua/lookout/types/overlay.lua`) for every reason. `orchestrator/session.lua` calls no gh while the gate is closed. An automatic trigger answers the current state silently. A manual trigger answers `rate_limited{reset_at}`, shown through `notify.line` on every press, because it is a user action and not a background notice. The first trigger after `reset_at` goes. `shell/gh.lua` completes a rate-limited answer by reading the reset time with `gh api rate_limit`, under `gh_ms`. That is a follow-up read on the failure, not a retry.
- **`R` in a review tab** (`orchestrator/review.lua`) refreshes the Session manually. When the answer is `rate_limited`, it skips re-reading the PR but still reloads the tab's local state.
- **One notice per kind (owned rule).** `lua/lookout/shell/notify.lua` `background(e)` decides with pure `lua/lookout/core/notice.lua` (`key`, `empty`, `decide(seen, key)`; the key is the error kind, or `local_failed:<family>`) over one module-level seen set. It adopts the new set only when the line is shown. It raises on a quiet error, because quiet errors notify nothing (FR-073, ADR-0007). The Session, ObjectStore, Reviewed, Checkouts and Overlay receive it as their `lookout.BackgroundFn` port, wired by `shell/ports.lua` and `init.lua`, so one kind raised by two modules notifies once. User actions fail through `notify.line`, once per press. The Session routes a manual refresh's failure, or the failure of a refresh a manual trigger joined, to `notify` at ERROR. It routes an automatic refresh's failure to `background`. That includes a changed head `sync_heads` could not fetch: the ObjectStore logs it and answers it, and the Session alone shows it. What no refresh waits on (`prune`, `drop_reviewed`) the ObjectStore passes to `background` itself.
- **The two re-attempts.**
  - The first is FR-074, owned by `orchestrator/object_store.lua` `read_objects`. A read that answers `object_missing` starts one refetch through the serialized fetch queue (ADR-0023) and re-runs the read once. A second miss or a failed refetch answers `object_missing`, which the ObjectStore only logs: whoever asked shows it, a user action at ERROR on every press, background work through `background`. A timeout or any other read failure starts no refetch. A refetch that failed only because another process (another Neovim) held one of its ref locks still re-runs the read once, because that process was fetching the same refs. This stays inside the single re-run and fetches nothing extra.
  - The second is FR-057. `orchestrator/comments.lua` drives LC-1 (`core/submit_machine.lua`): a live record of unknown outcome is reconciled by a query before the same drafts can be sent once more (ADR-0005).
- **Mutations never feed the gate and are never repeated.** Only the Session's index refresh enters LC-2, so a mutation's failure never closes the gate. A rate-limited reply, resolve or submission answers `rate_limited{reset_at}` to the user's action, once per press. For a submission, `ending` in `core/gh_mutation.lua` ranks an undecided error (`INTERNAL`, `SERVICE_UNAVAILABLE`, `TIMEOUT`, or GitHub's untyped "Something went wrong") above `RATE_LIMITED`, and the answer is `submit_unknown`. The same ranking holds for replies and resolves, whose unknown outcome is a `fetch_failed` with the may-have-posted note. `orchestrator/comments.lua` moves LC-1 to `unknown` on any submission failure other than `submit_rejected`, so the next submit reconciles before it sends.
- **Tests.** `tests/matrix/background_notice_spec.lua` checks the owner and every sibling row. The rate-gate scenario is in `tests/acceptance/overlay_spec.lua` (FR-072), and `tests/core/index_machine_spec.lua` property-tests `decide`.

## Consequences

**Positive:**
- When GitHub is down or the limit is spent, the cost of lookout is bounded: no timers run, no gh calls are made while gated, and each kind is noticed once.
- Every refresh and gate rule is a pure, property-tested function of `(state, reason, now, ttl_s)`. Callers never re-derive freshness or rate-limit state.
- No mutation is ever sent twice by lookout. An unknown outcome, including a rate-limited submission, always goes through reconciliation.
- The notice rule has one owner. Adding a new background producer means taking the `BackgroundFn` port, not writing a new dedup set.

**Negative:**
- Recovery from a transient failure waits for the next trigger. A user who stays in one buffer sees `stale Nm` grow until they act.
- Dedup is by kind only, except `local_failed`, which is keyed by its op's family (input, store, lock, guess or other; ADR-0007, `core/notice.lua` `key`). A second `fetch_failed` with a different `op` or source is not notified. The ObjectStore logs every failure to the ring log (ADR-0012), but repeated Session refresh failures leave only LC-2's state as a trace.
- The seen set lasts for the Neovim process. A kind noticed early is silent for the rest of a long session, even if the cause changes.
- A rate-limited mutation does not close the index gate, so a user who keeps replying while the limit is spent gets one `rate_limited` answer per press. Each costs a mutation call and a `gh api rate_limit` read.
- A rate-limited submission costs a reconciliation query on the next submit, even though GitHub did not take it.
