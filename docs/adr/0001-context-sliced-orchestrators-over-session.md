# ADR-0001: Context-sliced orchestrators over a per-repository Session

## Status
Accepted (2026-12-14). Amended 2026-12-26: there is one Session per worktree, not per git common directory ([ADR-0032](0032-one-session-per-worktree.md)). Amended 2026-12-28: the large modules are owners with parts ([ADR-0035](0035-large-modules-are-an-owner-and-its-parts.md)).

## Context
lookout.nvim has four editor-facing features: the overlay (open PRs' hunks marked on the buffers you edit), the review tab, comments and submission, and history (blame to PR, catch-up, merged code, branch review), plus optional relay and fugitive integrations. All of them read the same repository state: the open-PR index from `gh` and its freshness (LC-2), and git objects of PRs that may be missing locally and need fetching. Every worktree of a repository shares those refs and objects. Fetches into `refs/lookout/*` must not race (ADR-0023), and background failures must notify once per kind across features (ADR-0013).

Counted together, the features need about 30 ports: git, gh, the store, views, pickers, notify, clock and config. Each policy (single-flight refresh, generation discard, the submission machine, the object refetch) has to be testable alone against small fakes. The plan builds the features in parallel Waves, so a layout where every feature edits one shared file serializes the build. Several features also react to the same autocmds (`TextChanged`, `FocusGained`), and their handlers have to run in a fixed order. The functional core (`lua/lookout/core/**`) stays pure, so the coordination has to live in a layer between the core and the shell.

## Options Considered

1. **One application module (`app.lua`, as relay.nvim and the design doc do it)**
   - Pros: one place to read the whole flow; no cross-module seams; shared state is a local variable.
   - Cons: roughly 2000 lines over about 30 ports; every fake world has to supply every port; parallel Waves serialize on one file. Moving all the wiring into `init.lua` brings the same problem back under another name.

2. **A reactive repository store with subscribed views**
   - Pros: one state value; views redraw on change without explicit calls.
   - Cons: subscription plumbing; a single state type couples every feature; close to the Elm-style architecture the interview declined; policies like single-flight and stale-work discard still need homes outside the store.

3. **Context-sliced orchestrators over a per-repository Session (chosen)**
   - Pros: each orchestrator has a narrow Ports table, so its fakes stay small; the slices match the acceptance contracts (CT-2 overlay, CT-5 review, CT-6/CT-7 comments, CT-9 history); parallel Waves rarely share a file.
   - Cons: shared state goes through explicit references and injected functions; a composition root has to wire them; module boundaries need a static test of their own (see Consequences).

## Decision
**Four orchestrators (overlay, review, comments, history), each over its own Ports table, share by reference one Session per worktree and that Session's ObjectStore. No orchestrator requires another. The composition root wires them through per-context wiring modules.**

- **Session** (`lua/lookout/orchestrator/session.lua`, `Session.for_dir(cwd, ports, cb)`) holds the repository choice and facts, the PR index under LC-2 (`core/index_machine.lua`, ADR-0018), single-flight refresh, the TTL and rate gate, and the `refreshed` event. It builds the **ObjectStore** (`orchestrator/object_store.lua`, `session:objects()`), which is the only holder of the full `GitPort` and handles every object read and fetch (ADR-0022, ADR-0023). From `ports.git` the Session keeps only the `facts` reader. **HunkCache** (`orchestrator/hunk_cache.lua`, one per Session) serves the overlay its PR hunks through `objects:reads`.
- **Orchestrators and their ports** (`lua/lookout/types/*.lua`): `Overlay.new(session, hunks, OverlayPorts)` (7 fields), `Review.new(ReviewDeps, ReviewPorts)` (9), `Comments.new(objects, CommentsPorts)` (8), `History.new(objects, HistoryPorts)` (8). Ports other than the Session's and the ObjectStore's carry `LocalGitPort`: no object content and no fetch. The Session receives the full `GitPort` only to build the ObjectStore over it, and keeps only its `facts` reader (ADR-0022).
- **Review's collaborators** are passed in through `ReviewDeps`, draw nothing, and are called only by Review: `targets.lua` (`TargetsPorts`, 5 fields), `reviewed.lua`, `review_state.lua`, `placements.lua`, `checkouts.lua`, `branch_review.lua` (ADR-0020, ADR-0024, ADR-0025, ADR-0029).
- **Module graph.** Orchestrators require only `lookout.core.*`, `lookout.types`, `lookout.async` and their own parts. The only orchestrator-to-orchestrator requires are `session → object_store`, and `review` and `comments` each to its own parts (ADR-0035). None requires `lookout.shell.*`. `tests/architecture/dependency_spec.lua` holds this rule over the static require graph.
- **Three published functions, injected:**
  - `review:open(request, at?)` reaches the peek's `o` as `WiringDeps.open_review`.
  - `review:on_open(fn)` delivers each tab's `ReviewHandle` to Comments.
  - History's `catch_up` reaches `TargetsPorts.catch_up`.

  The last two go through `WiringDeps.reviews` (`lookout.ReviewSeam` in `setup/review_seam.lua`): `provide`/`parts` for each Session's `ReviewParts`, `on_parts` for later wiring, and `provide_catch_up`/`catch_up`, which is looked up at each call. `setup` raises when either has no provider.
- **Composition root.** `lua/lookout/init.lua` `setup` parses config, makes the Session registry (`setup/sessions.lua`, keyed by the worktree's git directory, over the real ports of `shell/ports.session_ports`) and the review seam, and calls `attach(deps)` on each module in `WIRING`: `lua/lookout/wiring/{overlay,review,comments,history,integrations}.lua`, in that order. A wiring module owns its context's commands, keymaps, autocmd handlers and User events. Registrations raise once every attach has returned.
- **Shared autocmd order** is pure data in `core/event_order.lua`:
  - `buf_changed` (debounced `TextChanged`/`TextChangedI`): `overlay`, then `review`.
  - `focus_gained`: `session_refresh`, then `review_reload`.

  Wiring modules fill slots with `deps.fill(trigger, slot, handler)`. `init.lua` runs `event_order.sequence` and skips empty slots. An undeclared slot or trigger raises.

## Consequences

**Positive:**
- Each policy is tested alone against small fakes: `tests/orchestrator/{session,object_store,hunk_cache,overlay,review,comments,history,targets,...}_spec.lua`. CT-15 and CT-16 judge the Session before `setup` exists (ADR-0015, ADR-0016).
- The features of a worktree share one Session, one ObjectStore and one fetch queue, so refresh, fetch and notice rules hold across them. The worktrees of a repository share what must agree between them (ADR-0032).
- Phases added a wiring module and one `WIRING` line each. `tests/init_spec.lua` checks that modules not yet installed are skipped.
- Handler order is a tested value (`tests/core/event_order_spec.lua`), not a side effect of attach order.
- The static scan in `tests/core/purity_spec.lua` keeps the shell and the orchestrators out of `lookout.core`.

**Negative:**
- Narrow ports bound how many dependencies each orchestrator has, not how big it is. Option 1's size problem partly moved into `orchestrator/review.lua`, `orchestrator/comments.lua` and `init.lua`, until ADR-0035 split them into owners and parts.
- "No orchestrator requires another or the shell" is held by `tests/architecture/dependency_spec.lua`. It reads every require in `lua/lookout/**` from the tokens and allows an orchestrator only the core, the types, `async` and the edges above. The same spec keeps shell adapters from requiring orchestrators or wiring modules, and keeps wiring modules from requiring each other (`wiring/shared` aside).
- **Departures from the plan:**
  - The plan had `comments.attach(handle)` and one-line wiring. The build added the `ReviewSeam` (`provide`, `on_parts`, `parts`, `provide_catch_up`, `catch_up`) so wiring/comments and wiring/history reach Review's parts and supply the catch-up without requiring wiring/review.
  - Comments and History take the ObjectStore rather than the Session.
  - The Session's late-bound ports are `lookout.LateSessionPorts` (`shell/ports.lua`).
- The injected catch-up and the on_open subscription are runtime contracts. A module that provides neither is found by `setup`, not when it loads.
