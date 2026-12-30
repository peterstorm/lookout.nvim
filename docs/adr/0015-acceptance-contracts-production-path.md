# ADR-0015: Acceptance contracts run through the production path

## Status
Accepted (2026-12-14)

## Context
lookout.nvim is an editor plugin. Its functional core (`lua/lookout/core/`) is pure and covered by unit and property specs. Most bugs an editor plugin ships do not live in the core, though. They live in the parts between it and the editor: `init.lua` wiring autocmds, keymaps and commands to orchestrators, the 150 ms `TextChanged` debounce, coroutine resumption after `vim.system` exits and `vim.schedule`, the argv and GraphQL stdin bodies passed to `git` and `gh`, per-kind timeouts and the output cap. An acceptance contract that skips those parts can pass while every one of them is broken.

Each Loom Task is also judged by its contract's acceptance files, which run inside a fixed per-Task time budget (ADR-0009). Contracts CT-2 to CT-14 decide editor-facing behavior. CT-15 and CT-16 (Session refresh and fetching, adapter timeouts and non-blocking calls) must be judged in Phase 3, before `init.lua` exists (ADR-0016). So the decision has to answer three things: how real the acceptance path is, how fast it runs, and what it looks like when `setup` cannot be reached yet.

## Options Considered

1. **Fake-port acceptance worlds**
   - Pros: fast and deterministic. Any failure can be scripted. No processes and no temp repositories.
   - Cons: bypasses `init.lua`, the debounce, coroutine resumption and `shell/gh.lua`'s argv and stdin encoding. A world built from fakes passes with all of these broken. It also needs `setup` to accept port overrides, which is a production seam that exists only for tests.

2. **A child Neovim per test, driven over RPC**
   - Pros: full process isolation, and a real restart for free.
   - Cons: about 10 times slower, which breaks the per-Task acceptance budget. It also needs a second harness (RPC driving, observation across the process boundary). `nvim -l` already runs the real event loop in-process.

3. **In-process production path: real `setup`, real triggers, real processes, observed at the UI boundary** (chosen)
   - Pros: the shipped wiring, debounce, loop, argv and timeouts are what the specs exercise. `setup` keeps no override seam. One harness serves acceptance, wiring and matrix specs.
   - Cons: the specs need temp repositories, a stand-in `gh` and a git shim. Restarting means unloading modules by hand. Run times depend on real process and timer scheduling.

## Decision
**Every editor-facing acceptance contract runs through `require("lookout").setup(opts)` and Neovim's own dispatchers, against real processes. It observes only what the UI shows. Fakes stay in unit specs.**

- **Real setup.** CT-2 to CT-14 call `setup` inside each `it`, directly or through a per-file helper. `setup` (`lua/lookout/init.lua`) accepts no port overrides. It builds the Session registry over `shell/ports.lua`'s real adapters, and every Session gets `ports.session_ports(config)`.
- **Real triggers.** Specs fire autocmds with `vim.api.nvim_exec_autocmds`. An edit is `nvim_buf_set_lines` followed by a dispatched `TextChanged`, so the debounce runs. Specs press keys with `vim.api.nvim_feedkeys(keys, "mx", false)`, so mappings and remaps apply, and run commands with `vim.api.nvim_cmd`. `vim.wait(ms, predicate)` drives the loop. Each acceptance file names these seams in its own code (ADR-0009). The support worlds (`tests/acceptance/support/*_world.lua`) build repositories and fixtures and read what is drawn. They never call `setup`, fire autocmds, press keys or run commands. Their only waits are observation polls for drawn state: `review_world.lua` polls for a drawn panel row and `overlay_world.lua`'s `wait_marks` and `wait_labels` poll for a buffer's marks and labels (ADR-0009).
- **Real processes.** `tests/support/repo.lua` builds a working repository and a bare origin that carries `refs/pull/<n>/head`. It uses the real git, never the shim, so the shim's log holds only lookout's calls. `tests/support/world.lua` points HOME and XDG at a hermetic temp tree and puts `tests/support/bin` first on `PATH`. That directory holds the stand-in `gh` (scenario model in `tests/support/gh.lua`, logging argv, stdin and operationName) and the bash git shim, which logs calls to `LOOKOUT_FAKE_GIT_LOG` and delays named subcommands under `LOOKOUT_SLOW_GIT`.
- **Observation at the UI boundary.** Specs read extmarks and lines in lookout's namespaces and buffers. They watch the User autocmds `LookoutRefreshed`, `LookoutOverlayChanged {bufnr}` and `LookoutReviewChanged {tab, what}`, read the gh and git call logs, and use the world's stand-ins for `vim.notify`, `vim.ui.select`, `vim.ui.open`, `vim.lsp.buf.hover` and `os.time`. lookout looks each of these up at call time.
- **Restart.** `world.restart()` ends lookout's lifetime the way quitting Neovim would. It unloads every `lookout*` module and deletes lookout's augroups, user commands (`Review`, `Lookout*`), `g:lookout*` variables, keymaps whose desc starts with `lookout`, and its namespaces' extmarks. The spec then calls `setup` again. Only disk state survives.
- **Lifetime stand-ins.** `world.lua` wraps `vim.system`, `vim.schedule`, `vim.schedule_wrap`, `vim.defer_fn` and `vim.uv.new_timer` in pass-through stand-ins. They act only while a `lua/lookout/` file is on the call stack: they pass each call through unchanged, tie lookout's callbacks to the current lifetime and register its timers, so `restart()` can drop those callbacks and close those timers. No work of one lifetime runs in the next. They replace no lookout port, and the harness's own processes and timers are untouched.
- **Below `setup`.** CT-15 (`tests/acceptance/session_spec.lua`) and CT-16 (`tests/acceptance/adapters_spec.lua`) build the Session with `Session.for_dir(root, ports.session_ports(config), cb)`, which is the constructor `setup` uses. They run over the same real processes, stand-in `gh` and loop, with no lookout port faked.
- **Fakes stay in unit specs.** Only `tests/core/` and `tests/orchestrator/` fake lookout's ports, for policies that need many combinations: single-flight joins, generation discard, every LC-1/LC-2 path, merge laws. CT-1 (`tests/acceptance/mapping_spec.lua`) is a pure law suite with no editor surface, so it does not call `setup`. A third-party edge may be stood in where it would leave the machine: CT-12 replaces relay.nvim's transport (session discovery and tmux delivery) with a capturing fake, and every other relay module runs as shipped.

This ADR records AD-15 of `.claude/plans/2026-12-11-lookout-nvim.md`.

## Consequences

**Positive:**
- Wiring, debounce, resumption, argv, GraphQL encoding and timeout bugs fail an acceptance contract instead of shipping.
- `setup` has no test-only seam. The code the specs run is the code users run.
- The same world serves the wiring specs (`tests/wiring/*_wiring_spec.lua`) and the owned-rule matrix specs (`tests/matrix/`), so there is one harness to maintain.
- Latency budgets (ADR-0016) measure the shipped path, from dispatch to the User autocmd fired after drawing.

**Negative:**
- The specs depend on real process and timer scheduling. Waits are bounded by `world.WAIT_MS` (1,500 ms, 5,000 on CI), and shared CI runners stay a source of noise.
- Restart is simulated in-process, so it can only be as complete as `world.restart()`'s cleanup list. Global state a future module adds outside that list would leak across testcases, and each new kind of editor state lookout registers must be added to that list.
- The lifetime stand-ins identify lookout's work by call-stack inspection, which costs a `debug.getinfo` walk per wrapped call. `shell/process.lua` captures `vim.system` when it loads, so lookout must load after the world installs its stand-ins.
- Contracts about a second editor process (CT-6 to CT-8 concurrency) use a peer Neovim (`tests/acceptance/support/peer.lua`). That is one long-lived process standing in for another user's session. It is not the per-test RPC harness this ADR rejects.
- Optional plugins (telescope, fugitive, relay) reach the production path only through a pinned, pre-fetched checkout (ADR-0021).
