# ADR-0018: The PR index freshness is a typed reducer (LC-2)

## Status
Accepted (2026-12-14)

## Context
The open-PR index feeds the overlay's marks, the statusline, the review panel and checkout cleanup. Whether that index is usable, and whether lookout may fetch it again, depends on several overlapping rules (lifecycle LC-2 and AD-18 in `.claude/plans/2026-12-11-lookout-nvim.md`):

- A failed refresh keeps the last good index on screen and the statusline shows its age in whole minutes (FR-072, SC-007).
- A missing `gh` or a repository with no GitHub remote switches the overlay off without a notification (FR-073). A manual `:Review refresh` must be able to turn it back on, for example after `gh` is installed, without restarting Neovim.
- Refreshes run on focus, on buffer entry once the data is older than the TTL, and on `:Review refresh` (FR-008). Buffer entry refreshes at most once per interval (NFR-004).
- A `rate_limited{reset_at}` failure closes a gate until `reset_at`, and no trigger calls gh while it is closed (ADR-0013).

These rules interact. A `stale` index can also be rate-gated. `off` must ignore the TTL and the gate alike. A failure with no good index must draw nothing, and one with a good index must draw it. If the rules live in the Session's control flow, every new trigger or consumer has to re-derive them, and the mixed cases are where bugs would hide. Lua has no static type checker at runtime, so "a quiet error never makes the index stale" has to be enforced by code, not by annotations alone.

## Options Considered

1. **A pure typed reducer: closed state and event unions, a transition table, and a separate `decide`**
   - Pros: Every rule is a pure function of `(state, event)` or `(state, reason, now, ttl_s)`, so it can be property-tested. The table can be checked row for row against LC-2's declared transitions. Each state variant carries only its own fields, so `failing` cannot hold an index and `off` cannot hold a loud error (ADR-0027). Callers branch on a returned value and never re-derive the rules.
   - Cons: More ceremony than a few flags. An illegal step has to be reported somehow, and the Session must treat a refused step as a defect.

2. **Freshness flags on the Session** (`last_ok_at`, `last_error`, `off`, `tried_at` as mutable fields)
   - Pros: Least code to write at first, with no separate module.
   - Cons: It is a descriptive model. Nothing stops `off = true` from sitting beside a fresh index, or a quiet error from being stored as `last_error`. Gate, TTL and off checks get spread over `refresh` and its consumers, and none of them can be tested without a Session and its ports.

3. **A boolean `may_refresh(state, now)`**
   - Pros: Smallest interface for the trigger decision.
   - Cons: It cannot say why. A manual refresh into a closed gate must answer `rate_limited{reset_at}`, and a refresh from `off` must reset first, so the Session would re-derive the gate's reset time and the off case itself. It also says nothing about the state transitions.

## Decision
**`lua/lookout/core/index_machine.lua` is a pure reducer over the closed `lookout.IndexState`/`lookout.IndexEvent` unions. Its `decide` answers a closed `lookout.RefreshDecision`. The Session branches only on what these return, and single-flight stays a Session concern.**

- **Types** (`lua/lookout/types/overlay.lua`, CT-2):
  - `IndexState` has five variants: `empty`, `fresh{index, at, tried_at}`, `stale{index, at, tried_at, error: LoudError}`, `failing{tried_at, error: LoudError}` and `off{reason: QuietError}`.
  - `IndexEvent` has four: `succeed{index, at}`, `fail{error: LoudError, at}`, `switch_off{reason: QuietError}` and `reset`.
  - `RefreshDecision` is `go{reset} | skip | gated{reset_at}`.
- **`transition(state, event) -> IndexTransition`** accepts exactly LC-2's table:
  - `succeed` from any non-off state goes to `fresh`.
  - `fail` from `fresh` or `stale` goes to `stale`, keeping the last index and its `at`. From `empty` or `failing` it goes to `failing`.
  - `switch_off` from any non-off state goes to `off`, and `reset` goes only from `off` to `empty`.
  - Every other step answers `{ok = false, illegal = {from, event}}`; the core never raises on input. Error classes are checked through `result.split`, the one owner of the quiet/loud split (ADR-0007, ADR-0027), so a quiet `fail`, a loud `switch_off` or a missing or unknown error is illegal too.
  - The function never mutates its inputs.
- **`decide(state, reason, now, ttl_s)`:**
  - `off` answers `go{reset = true}` for `manual` and `skip` otherwise.
  - A `stale` or `failing` state holding `rate_limited` with `now < reset_at` answers `gated{reset_at}` for every reason.
  - `enter` answers `skip` while `now - tried_at < ttl_s`. The TTL counts from the last attempt, not the last success, so a failing repository is not retried on every BufEnter.
  - Otherwise `decide` answers `go{reset = false}`.
- **Readers:**
  - `good_index(state)` is the single place that says which states hold a good index: the index of a `fresh` or `stale` state, nil otherwise. Consumers ask it instead of matching state kinds.
  - `age_minutes(state, now)` gives whole minutes since the last good index (non-negative), or nil unless the state is `stale`. It feeds the statusline's `· stale Nm`. Time arrives as a parameter (INV-1).
- **Session** (`lua/lookout/orchestrator/session.lua`):
  - It holds one `IndexState` and applies events through a local `step`. If LC-2 refuses an event the Session built, `step` raises that as a defect.
  - `failure_event` maps a quiet error to `switch_off` and a loud one to `fail`.
  - `refresh` joins an in-flight refresh before it asks `decide` (single-flight). It then acts on `go`, `skip` or `gated`, and a gated manual trigger answers `rate_limited{reset_at}`.
  - `succeed` is applied only after the changed PR heads are synced locally. A failed sync therefore leaves the last good index `stale`.
- **Tests.** `tests/core/index_machine_spec.lua` property-tests, against LC-2's declared table, that exactly the declared transitions are accepted and land on their declared targets, that random event runs visit only well-formed states, the gate, off and TTL rules of `decide`, that `age_minutes` is non-negative and monotone, and that no function mutates its inputs. `tests/orchestrator/session_spec.lua` covers the Session's use of the machine.

## Consequences

**Positive:**
- Every freshness, off, TTL and rate-gate rule is a pure, seeded, property-tested function. Bugs in mixed cases, such as stale and gated, or off with a manual refresh, show up in `tests/core/` without editor fakes.
- The decision carries its reason. The Session never re-derives `reset_at` or the off-reset, and ADR-0013's gate has a single home.
- Illegal combinations cannot be represented through the reducer. A quiet error can never leave a stale index behind, and `failing` never draws marks.
- `wiring/overlay.lua`, `wiring/review.lua`, `orchestrator/review.lua`, `orchestrator/checkouts.lua` and `init.lua` ask `good_index` instead of matching state kinds themselves.

**Negative:**
- A refused transition is a runtime value, not a compile-time error. The guarantee depends on the Session raising it and on the property tests, because LuaLS annotations are not enforced.
- Single-flight and the deferral of triggers until the repository is chosen live in the Session, outside the machine. Their tests need the Session's fakes.
- Some readers still read the state directly instead of going through `good_index`. `health.lua` renders state kinds and reads `state.index`; `core/overlay.lua` `status` checks `state.index`; `orchestrator/overlay.lua` `load` tests `state.kind == "off"` and `state.index` and reads `state.index.prs`. None re-derives a transition or a decision, but each could drift if a variant gains or loses its index.
