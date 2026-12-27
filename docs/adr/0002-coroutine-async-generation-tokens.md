# ADR-0002: Coroutine async over callback ports, with generation tokens

## Status
Accepted (2026-12-14). Superseded in part by [ADR-0028](0028-view-and-effect-flows.md) (staleness and error handling)

## Context
Every slow lookout operation is a chain of asynchronous steps over `git` and `gh`. A Session refresh reads repository facts, then the PR index, then syncs changed heads. Opening a review tab resolves the target, reads the reviewed ref, loads files and computes an interdiff. A submission claims a record, posts, then settles. Each chain has 3 to 6 steps, and ordering is part of correctness: the submission record has to be claimed before GitHub is mutated (ADR-0005). NFR-001 requires the editor never to block, so none of these steps can run synchronously.

Results also go stale while a chain runs. The user leaves the buffer, edits it into another file, or closes the review tab, and the answer then arrives for a view that no longer wants it. NFR-006 says such work must be thrown away and never drawn. The guard has to be cheap, the same in every orchestrator, and placed after every await, since that is where the world can have changed.

The plugin also has to test well. Every orchestrator is driven by fake ports in the acceptance worlds, so a port's shape decides how easy those fakes are to write. And libuv callbacks arrive in fast-event context, where most of the Neovim API cannot be called.

## Options Considered

1. **Coroutine flows over callback ports, plus generation tokens**
   - Pros: flows read top to bottom, so ordering such as "record before mutation" can be seen in the code. Ports stay plain `fun(..., cb)` functions, so a fake is a function that calls `cb`. Cancellation is a single boolean check, with no cancellation plumbing through ports.
   - Cons: a small runtime to own (resume bookkeeping, double-answer detection). A flow's errors happen inside a coroutine and need a route back to the editor. Stale work is dropped, not stopped, so a process that is already running still finishes.

2. **Nested callbacks**
   - Pros: no runtime, and it is the idiom Neovim's own APIs use.
   - Cons: chains of 4 to 6 steps nest 4 to 6 deep. Each level has to repeat the staleness check and error forwarding, and a check left out there is invisible in review. Ordering bugs hide in the nesting.

3. **Effects as data (an interpreter of described effects, Elm-style)**
   - Pros: orchestrators become pure, and tests assert on effect values.
   - Cons: the most ceremony. Every port needs an effect constructor plus an interpreter case, for a plugin whose orchestrators are already thin over a pure core. The project's design interview chose coroutine async instead.

## Decision
**Ports stay callback-style and answer exactly once with a `lookout.Result`. Orchestrators sequence them as coroutine flows through `lua/lookout/async.lua`, and they discard stale work with `Generations` tokens checked after every await.** The seed is AD-2 in `.claude/plans/2026-12-11-lookout-nvim.md`.

- **Port shape.** Each port has the form `fun(..., cb: lookout.Callback<T>)`, where `lookout.Callback<T> = fun(r: lookout.Result<T>)` (`lua/lookout/types/errors.lua`). Errors stay inside the closed error set (ADR-0007), so a flow branches on `r.ok` and never needs `pcall` around an await.
- **`async.run(fn, on_error?)`** starts a flow as a coroutine and runs it at once up to its first await. A Lua error, together with the flow's traceback, goes to `on_error`, or is raised when no `on_error` is given.
- **`async.await(start)`** suspends the flow until the port answers. When the port answers synchronously, it returns at once. Calling it outside a flow that `run` started raises. Every callback is wrapped by `once`, so a second answer raises in the port that sent it and never resumes the flow again.
- **`async.all(starts)`** starts every port before any of them answers and returns their results in input order, whatever order the answers arrive in.
- **`async.Generations.new()`** gives `bump(key) -> lookout.Token` and `drop(key)`. A token (`fun(): boolean`) answers true while its generation is current. Bumping a key starts a new generation; dropping it ends the current one without starting another. Either makes every earlier token answer false, permanently. Keys are a bufnr (Overlay, History) or a review key per tab (Review).
- **The rule (NFR-006).** After each await, an orchestrator calls its token and returns without drawing when the token answers false. Overlay bumps on `buf_enter` and drops on `buf_leave`, and after its hunks arrive it re-snapshots the buffer, so a buffer that became another file is reloaded rather than drawn. Review bumps when a tab opens and drops when it closes. The tab's token reaches its collaborators as `lookout.Token`: `ReviewState.new(key, ports, token)` and `ReviewHandle.current`, which Comments uses.
- **Resumption.** `lua/lookout/shell/process.lua` is the only runner of processes, and it answers each callback through `vim.schedule`. Because of that, flows always resume outside fast events.
- **Error surfacing.** A raise inside a flow is a defect. Overlay, Review and Comments pass an `on_error` that re-raises it on the next tick through `vim.schedule`, so it surfaces without unwinding through the port callback that resumed the flow. Session logs it and answers its waiters with `local_failed{op}`, also through `vim.schedule`, so no waiter is left unanswered. Orchestrators therefore use `vim.schedule` for error surfacing and for deferring answers; resumption from processes stays in `shell/process.lua`.
- **The core stays out.** `lua/lookout/core/**` never touches the event loop: `tests/core/purity_spec.lua` (INV-1) rejects `vim.schedule`, `vim.schedule_wrap`, `vim.uv` and the rest of the editor surface there. The core also creates no coroutines, but that is a convention; no test checks it.
- **Tests.** `tests/async_spec.lua` covers the runtime. `tests/matrix/stale_work_spec.lua` holds the NFR-006 owner row (async) and the sibling rows (overlay, review, comments, history), each with a control run.

## Consequences

**Positive:**
- Multi-step flows in `orchestrator/session.lua`, `review.lua`, `comments.lua`, `overlay.lua` and `history.lua` read in execution order, so a reviewer can check step ordering directly.
- Fake ports in the acceptance worlds are plain functions. A delayed or held answer only needs the callback to be stored and called later.
- A port that answers twice fails loudly at the faulty port, instead of silently resuming a flow twice.
- Staleness is one rule with one owner. A new orchestrator gets it by bumping a key and checking the token.

**Negative:**
- Dropping is not cancelling. A `git` or `gh` process for a left buffer runs until it finishes or times out (ADR-0016), and its answer is then discarded. Load from rapid buffer switching is bounded by timeouts and the ObjectStore's joined fetch queue (ADR-0023), not by aborting processes.
- Correctness depends on discipline. An orchestrator that awaits without checking its token afterwards can draw stale work. No type enforces the check. Only the stale-work matrix rows catch it, and only for the flows they list.
- Errors raised inside a flow surface late, one tick after the raise, and only through the `on_error` each orchestrator chooses. A flow started without one raises into whatever port callback resumed it.
- The runtime holds each flow's resume step weakly. A suspended flow stays alive only while its port holds the callback, so a port that never answers leaks nothing, but a lost callback silently ends the flow.
