# ADR-0028: Two flow kinds with the stale check inside the runtime

## Status
Accepted (2026-12-24). Supersedes [ADR-0002](0002-coroutine-async-generation-tokens.md) in part: its staleness rule and its error handling

## Context
ADR-0002 runs every multi-step operation as a coroutine flow over callback ports and marks stale work with generation tokens. It left two duties to each orchestrator: call the token after every await, and choose an error handler. It named the cost itself: "Correctness depends on discipline."

Both duties fail silently. A missed check draws into a tab the user has closed, and only a stale-work test for that exact step would notice. A flow started without a handler raises into whatever port callback resumed it, and a flow that answers a caller can stop on a defect and leave the caller waiting forever.

The flows also differ in what a closed tab means. Reading a file for the pane is worthless once the tab is gone. Saving a draft is not: the user's edit must reach the disk (ADR-0024). With a single `async.run`, that difference was visible only in where the checks stood.

## Options Considered

1. **Two flow kinds, with the check in the runtime and a required handler (chosen)**
   - Pros: A stale view flow cannot continue past an await. The kind is stated where the flow starts. A flow without a handler cannot start.
   - Cons: A flow can end at any await, so cleanup has to be declared before it. Steps with no await in between are not covered.

2. **Keep `async.run` and enforce the checks with a source scan**
   - Pros: No runtime change.
   - Cons: Every await keeps its hand-written check. A scan cannot follow every alias or helper, and what it misses is a real defect.

3. **A third kind, `async.port`, for flows that answer a caller**
   - Pros: Answering the caller on a defect would be part of the kind.
   - Cons: Such a flow is an effect flow in every other respect. Every effect flow turned out to answer a caller, so the guarantee became part of `async.effect` itself.

4. **Two kinds, with each module writing its own handler**
   - Pros: No shared handler to design.
   - Cons: "Log, answer once, surface" would be repeated in every module that answers a caller, and each copy could get the "once" wrong.

## Decision
**`lua/lookout/async.lua` starts a flow in exactly two ways, `async.view` and `async.effect`. The runtime checks the token of a view flow at every await. A view flow states what becomes of its defects, and an effect flow answers its caller with the Result it returns.** The seed is AD-5 in `.claude/plans/2026-12-19-deepen-placement-async.md`. `async.run` is gone.

- **`async.view(token, fn, opts)`** is work for a tab or buffer. It does not start when the token is already stale. `await` and `all` call the token as each answer arrives, synchronous answers included. A stale answer never resumes the flow, which ends there silently. An `all` with a stale answer ends once its last answer is in.
- **`async.effect(op, fn, cb, opts)`** runs to its end whatever any tab does, and answers `cb` once with the `lookout.Result` that `fn` returns.
- **Which is which.**
  - View flows: all flows of `review.lua`, `review_record.lua`, `comments.lua`, `overlay.lua` and `placements.lua`, and History's blames. The submission is one too: it ends with its tab, and its live record is reconciled by the next submit (ADR-0005).
  - Effect flows: ReviewState's save queue, the only one that belongs to a tab, and the flows that belong to no tab and answer a caller: `session.lua`, `object_store.lua`, `hunk_cache.lua`, `checkouts.lua`, `targets.lua`, `reviewed.lua`, History's catch-up, `shell/git.lua`, `shell/gh.lua` and `shell/store.lua`.
  - The answer to a reply can come after its tab closed. The view flow has ended by then, so the await's `dispose` stores the text of a reply that did not post, through ReviewState's queue (`apply_owed`, ADR-0024), and says so in one line.
  - So can the answer to a viewed mark's save, which `<Space>` does not wait for. The await's `dispose` says a save that failed, and hands the reviewed head to `Reviewed`, whose effect flow records it (ADR-0020).
  - The save queue tells its subscribers through a view flow on the tab's token, so a closed tab's edit is stored and nothing is drawn.
- **Defects.** `view` raises at the call when it is given neither `opts.log` nor `opts.caught`, and `effect` when `cb` or `opts.log` is not a function.
  - A view flow has a defect when `fn`, a `dispose` or a cleanup raises. The defect is logged, `opts.on_defect` lets go of what the flow held, and it surfaces: `async.surface(msg)` re-raises it on the next tick. Comments' submission ends its run in `on_defect`.
  - One view flow gives `opts.caught` instead and takes its defect itself. ReviewState's fan-out raises a subscriber's defect again at once, into the save-queue flow that called it. That flow logs it, answers `local_failed` if its caller has no answer yet, and surfaces it. Logging it in the fan-out too would log it twice.
  - An effect flow has a defect when `fn` raises or returns something that is no Result. The defect is logged, answered as `local_failed{op}` and surfaced. `opts.defect` may turn that failure into another answer: a git fetch marks it as already shown, and ReviewState words it for its review. A raise in `cb` is logged and surfaced, and answers nothing more. Until #6 the flow called an `answer` it was handed by `async.answering`, so a way out that forgot to call it left the caller waiting.
  - `opts.log` is required, so a new flow cannot leave it out. Until #20 it was optional, and only `session.lua`, `checkouts.lua` and `object_store.lua` gave one: a defect in any other effect flow surfaced once and never reached `:Lookout log`. Each module that starts effect flows now takes a `log` function, and the wiring hands it the Session's log (`shell/ports.lua` does for git and gh). `shell/gh.lua` answers a defect in reading a reply's or toggle's answer itself, and logs it the same way.
  - The health check's three reads (`git.version`, `gh.version`, `gh.auth_status_for`) run without a Session, so there is no log to write to. They give a function that drops the line. The health report names the failure, and the defect surfaces.
  - Until #22 a view flow was given a handler, which was `async.surface` nearly everywhere, so its defects surfaced and were never logged. So did a raise in a callback: a waiter, a subscriber, a caller hearing its answer.
  - `async.reporting(log, fn, ...)` calls such a callback. A raise in it is logged and surfaces, and the callbacks after it still run. `async.report(log, msg)` does the same with a message. Without a log they are `async.surfacing` and `async.surface`. Three files use those: `init.lua` and `wiring/review.lua`, for handlers of editor events and of setup, which run outside every Session, and `shell/windows.lua`, for errors of the user's own autocommands. CT-2 holds the list.
  - Every orchestrator but the Session takes its log as a plain function. The LogPort is a callable table, and `shell/ports.line_log` makes the function of it.
- **Cleanup is declared.** `async.await(start, dispose)` and `async.all(starts, dispose)` hand the answer to `dispose` when the flow ends stale at that await. `async.on_stale(fn)` registers a cleanup for any later stale end and returns its unregister, called once the resource has an owner. Review's `open` holds its PR pin and its ReviewState this way until the tab exists.
- **Turns.** `async.lane()` runs work that must not overlap one turn at a time, in the order asked for. It starts no flow: a turn hands its work to an effect flow, and that flow's callback ends the turn. `Checkouts` and the fetch queues use the lanes of `RepoShare` ([ADR-0032](0032-one-session-per-worktree.md)).
- **Ports are functions.** `await`, `all` and `effect` refuse anything that is not a function, callable tables included, at the call. The LogPort is a callable table, so it is passed as a function (`shell/ports.line_log`). `all` checks its whole list before it starts any port, and `await` and `all` check `dispose` too. Lua cannot see a trailing nil in a list, so a caller whose port may be nil checks it where the list is built.

**Token checks that stay by hand.** The runtime checks at awaits. These guard a synchronous step, where a subscriber or the user's `vim.notify` may close the tab with no await in between:
- Comments' `tab_of`, at the start of its public methods, drops a closed tab's record.
- Comments' `update_thread` runs right after a flow set the tab's threads or said a message. It only redraws an open view of that thread.
- Placements' `take` checks as it starts, before each caller it answers and before each warning, because an answered caller may close the tab.
- The state subscriber in `wiring/review.lua` checks before it fires the tab's change event.

Review's key dispatch, in `orchestrator/review.lua`, also guards a synchronous step: before its flow starts it looks the tab up in `tabs`, which `close` empties. It calls no token.

**The newest work of a live tab is not staleness.** `orchestrator/review_loads.lua` ([ADR-0034](0034-one-value-for-what-a-review-tab-has-loaded.md)) and `drawing` in `comments.lua` pick it. The tab's token is still current there, so the flow asks the load, or compares the counter, itself.

**What stands of ADR-0002.** Coroutine flows over callback ports that answer exactly once with a `lookout.Result`; `await` and `all` ordering; `Generations` and its tokens; resumption through `shell/process.lua`; a core without an event loop; and dropping stale work instead of cancelling its process. Superseded are `async.run` with its optional handler, the rule that an orchestrator calls its token after each await, and the per-module error handling. ADR-0020, ADR-0024 and ADR-0025 described the old checks and are corrected to match.

**Tests.** `tests/async_spec.lua` covers the runtime. `tests/acceptance/flow_kinds_spec.lua` (CT-2) scans the source for the kind each module uses, a token call after an await, coroutines created outside the runtime, and defects that surface past the log. `tests/matrix/stale_work_spec.lua` drives view flows into closed tabs and left buffers, and a defect through every effect flow except the store's, which `tests/shell/store_spec.lua` covers, and the catch-up, which `tests/orchestrator/history_spec.lua` covers. All three check that the defect is logged. `tests/wiring/review_wiring_spec.lua` and `tests/shell/ports_spec.lua` check that the log each module is handed is the Session's.

## Consequences

**Positive:**
- A new view flow is safe at every await without its author doing anything.
- A defect always surfaces, one in a Session's work is in `:Lookout log` afterwards, and a caller of an effect flow gets an answer even when the flow raises.
- Whether work outlives its tab can be read at the line that starts it.

**Negative:**
- Synchronous steps still rely on discipline. CT-2 looks only for a token call after an await, so it neither demands nor checks the guards listed above. It also cannot see a check made after calling a helper that awaits; such a check is redundant, not wrong.
- Choosing the wrong kind is still possible. An edit saved in a view flow would be lost with its tab.
- `dispose` and `on_stale` cleanups run only on a stale end. A flow that raises runs none, so a defect in Review's `open` before its tab exists can leave the PR pinned.
- `all` cannot detect a nil in the last place of its list: Lua keeps no trace of it, so the flow gets one answer fewer. A nil before another port raises.
- An effect flow whose port never answers still leaves its caller waiting.
