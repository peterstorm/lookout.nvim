# ADR-0009: How Loom verifies a Lua project

## Status
Accepted (2026-12-14). Amended 2026-12-30: Loom's linter is set up for what it can read here (see Lint).

## Context
lookout.nvim is built by Loom, which settles every Task on test evidence it runs itself: a red-then-green proof for each new test, an acceptance run over the contracts a Task claims, an affected run over the specs it changed, and a whole-suite check at each Wave Gate. Loom's built-in support targets TypeScript and Java. A Neovim plugin in Lua is outside that support in four places:

- **No runner Loom can read.** relay.nvim's runner, which lookout conforms to (ADR-0003), takes no file arguments and writes no JUnit, so Loom can neither run a chosen subset nor parse an outcome.
- **No typed contracts.** Loom writes export skeletons and checks frozen signatures for TS/Java only. Its runtime-seam check follows relative imports, which Lua's `require` is not.
- **No owner verification.** Loom verifies an owned invariant (owner, siblings, matrix test) only in TS/Java. A Lua owner, sibling or matrix test blocks every Wave Gate as `unsupported-language`.
- **No lint or mutation.** Neither reads `.lua`, so the functional-core purity rule and mutation checking have no engine enforcement.

There is also a time limit. A Task's acceptance and affected runs execute in sequence inside the 300 s SubagentStop hook, with 30 s held back. A suite that drives real git and gh processes and the real event loop (ADR-0015) can easily overrun that.

## Options Considered

1. **Harness and manifest before Task population, Lua-native stand-ins for the checks Loom cannot do (chosen)**
   - Pros: every Task, Wave 1 included, gets an engine-run red-then-green proof. Acceptance contracts freeze and run through the production path. The plan declares no model the engine would refuse.
   - Cons: an operator prerequisite outside the TaskGraph. The owned rules and purity are enforced by project specs, not by the engine. Mutation testing is lost.

2. **Build the harness in Wave 1**
   - Pros: the harness is decomposed, reviewed and gated like any other work.
   - Cons: Wave-1 Tasks would owe red-then-green before a runner exists. The contract Tasks could not prove their acceptance specs fail, so their freeze would be unproven.

3. **No verification manifest**
   - Pros: nothing to install and no runner budget to design to.
   - Cons: the engine observes no test evidence. Tasks settle on the agent's own claims, which Loom does not trust.

4. **Declare owned rules as `## Invariants` with Lua owners, or as `**Owner module:** none`**
   - Pros: uses Loom's native invariant machinery.
   - Cons: the first form blocks every Wave Gate as `unsupported-language`, and a mutation exemption does not lift the coverage half. The second form is false: these rules do have owners.

## Decision
**The Lua harness and `.loom/verification-manifest.json` are installed before Task population. Lua-native project specs cover each check Loom cannot perform on Lua.**

- **Runner.** `tests/run.lua` (`nvim -l`, no dependencies) takes spec files or `--all`, plus `--filter` and `--junit <path>`. It writes one `<testsuite>` per file and one `<testcase>` per `it`. It reads the property seed from `LOOKOUT_SEED` and the run count from `LOOKOUT_PROPERTY_RUNS`, and runs registered after-each checks (the SC-002 repository-unchanged check in `tests/support/repo.lua`). `scripts/loom-test.ts` is the engine's entry point, `bun scripts/loom-test.ts --junit <path> (--all | files...)`. It keeps only handed `_spec.lua` files under `tests/` (never `tests/deps/*` or `tests/support/`). If none remain, it writes an empty report and exits 0. It never falls back to the whole suite. The harness's own behavior is specified by `tests/harness/*_spec.lua`; the runner script's by `scripts/loom-test.test.ts` (`bun test scripts/`), which also runs it as a process against a stub `nvim` for the exit code, signal forwarding and the empty report.
- **Process stand-ins.** `tests/support/bin/gh` is a stand-in gh that answers from a scenario, logs calls and keeps server state. `tests/support/bin/git` is a git shim that logs calls and adds delays through `LOOKOUT_SLOW_GIT`. `tests/support/repo.lua` builds temp repositories with a bare origin. `tests/support/world.lua` sets up a hermetic HOME, puts the stand-ins first on `PATH`, provides UI stand-ins, and handles `restart`/`reset`.
- **Manifest.** The manifest has three entries. The `project:suite` wave check runs `--all` with a 30 min timeout. `acceptanceRunner.timeoutMs` is 160000 and `affectedRunner.timeoutMs` is 100000, so 160 + 100 ≤ 270 s. Test files are recognized by the `_spec.lua` suffix, `distillPass` is on and `taskMutationCheck` is off. The specs are designed to fit this budget: an acceptance run ≤ 150 s, an affected run ≤ 90 s, a unit spec ≤ 5 s, a matrix spec ≤ 20 s. The means are bounded `world.WAIT_MS` waits, fail-fast `require`s inside each `it`, and repository templates built once.
- **Contracts.** Types files are Lua `---@meta` declarations in `lua/lookout/types/`, required by no module. No Export bindings are declared, so no skeletons are written.
- **Runtime seams.** Each acceptance file performs its own seam calls: `setup` (or `ports.session_ports` and `Session.for_dir` for CT-15/16), autocmds, `nvim_feedkeys`, `nvim_cmd` and `vim.wait`. Support worlds build repositories and fixtures and inject no port (ADR-0015).
- **Owned rules.** The plan's "Owned rules" table records each multi-entry rule's owner, every sibling and a matrix spec, using an owned invariant's fields. There are nine matrix specs in `tests/matrix/`: `background_notice_spec.lua`, `drift_translation_spec.lua`, `git_write_confinement_spec.lua`, `notify_text_spec.lua`, `object_refetch_spec.lua`, `safe_display_spec.lua`, `stale_work_spec.lua`, `store_writes_spec.lua` and `submit_events_spec.lua`. Each one drives the rule through the owner and every sibling, one row each, plus a catch-all row that stands in for the engine's sibling check. They run in the project suite at every Task and Wave Gate. Only unowned prohibitions (INV-1, INV-2) are `## Invariants` entries, tier `advisory`. When Loom reads Lua, each table row becomes an `INV-N`.
- **Purity.** `tests/core/purity_spec.lua` enforces INV-1, standing in for the linter. It scans the tokens of every `lua/lookout/core/**/*.lua` for editor, I/O, environment and randomness references.
- **Interfaces** (added 2026-12-31). `tests/architecture/interfaces_spec.lua` holds each module interface declared in `lua/lookout/types` to the names the module exports, both ways. LuaLS reads those declarations and never compares them with the module.
- **Lint** (added 2026-12-30). `.claude/linter/rules/config.json` turns on what Loom's linter can hold here. Every module, function, type and file that the ADRs, `README.md`, `CONTEXT.md` and the scripts' comments name in backticks must exist, and the Bun scripts import no package. Lua itself is not linted: purity stays with the spec above and the layers with `tests/architecture/dependency_spec.lua`. A name from outside the repository is listed in `externalNames` with its reason, and something deliberately gone is named without backticks. This needs a Loom that reads Lua for doc references (2026-12-30 or later).

## Consequences

**Positive:**
- Every Task, Wave 1 included, settles on an engine-run, JUnit-read red-then-green proof. Acceptance contracts are frozen and run through `setup` and real processes.
- The runner never silently widens: a Task handed no runnable spec gets an empty report rather than a 15-minute suite inside a 300 s hook.
- Each owned rule is executable, and its catch-all row fails when a site outside the table applies the rule itself.
- The plan declares no model the engine would refuse, so no Wave Gate is blocked by an unsupported language.

**Negative:**
- Owned rules and core purity are enforced by project specs, not by the engine. A Task that adds a sibling must also add its matrix row. The engine does not check that it did; review does.
- Mutation testing is off. Property tests (seeded, 100 cases by default, a second CI seed at 300) and acceptance specs carry the proof instead.
- Types files are declarations only, so the engine checks no frozen signature. Drift between `---@meta` and the implementation is caught by tests and review, not by the engine.
- The harness is operator-installed, outside the TaskGraph. Defects in it are fixed outside the normal Task flow (`tests/harness/` covers it).
- A run that exceeds its runner timeout fails open at the stop. The Wave Gate's suite then judges the Task, and the overrun is a test-design defect.
- Departures from the plan:
  - A spec that fails to load reports a testcase named by its own path, not `(load)`, because that is how Loom's JUnit reader recognizes a collection error.
  - CI (`.github/workflows/test.yml`) calls `tests/run.lua --all` directly rather than through `scripts/loom-test.ts`.
  - `tests/acceptance/support/review_world.lua` polls with `vim.wait` to find a drawn panel row, and `tests/acceptance/support/overlay_world.lua`'s `wait_marks` and `wait_labels` poll with `vim.wait` until a buffer's marks or labels match. These are observation helpers. They dispatch nothing.
