# ADR-0003: Conform to relay.nvim conventions, extended

## Status
Accepted (2026-12-14)

## Context
lookout.nvim is the second Neovim plugin from the same owner as relay.nvim, and the two run in the same editor: lookout bridges into relay (ADR-0010) and is installed the same way. relay already settled a set of idioms: a pure `core/` and an I/O `shell/`, a `Result` with a closed error set and one human line per kind, LuaLS annotations, one `M` table per module, a dependency-free runner (`nvim -l tests/run.lua`) that is hermetic against the developer's own plugins, and a four-configuration CI matrix. A second idiom set across two plugins by the same author would cost every later reader and maintainer.

relay's files cannot be taken unchanged, though. lookout is built and verified through Loom (ADR-0009), which needs a JUnit report, file arguments to run one spec at a time, and a recognizable collection error for a spec that fails to load; relay's runner takes only a positional name filter and prints a summary. lookout is also much larger than relay: it has async chains (ADR-0002), per-repository Sessions and a review tab, which relay's single app.lua composition does not scale to. And lookout's optional plugins (telescope, fugitive, relay itself) must be loaded only by the specs that exercise them, whereas relay's runner prepends every checkout in `tests/deps/*` for every spec.

## Options Considered

1. **Conform to relay's conventions, extending them where lookout or Loom needs more**
   - Pros: one idiom set across the owner's plugins; relay's runner already proves the hermetic `nvim -l` model on every supported Neovim; no new test dependency; fakes stay plain Lua tables.
   - Cons: the runner diverges from relay's and must be maintained separately; extensions must be kept from drifting into a second style.

2. **Byte-compatible copies of relay's files**
   - Pros: a fix in one plugin copies verbatim into the other.
   - Cons: relay's runner has no JUnit output, no file arguments and no load-error testcase, so Loom could not run or trust it; relay's global `tests/deps/*` loading defeats per-spec dependency isolation; app.lua as the only composition point would serialize every Wave on one file.

3. **busted or plenary's test harness**
   - Pros: established runners with JUnit reporters and familiar `describe` and `it`.
   - Cons: a new test dependency the owner's other plugin does not have; a second assertion and async style; plenary would be loaded for every spec, not only the picker specs that need it, breaking the hermetic model.

## Decision
**Adopt relay.nvim's layout, idioms, runner and CI matrix, and extend each only where lookout's size or Loom's verification requires it.**

- **Layout.** `lua/lookout/core/` is pure (no editor, I/O, clock or randomness; INV-1, enforced by the token scan in `tests/core/purity_spec.lua`); `lua/lookout/shell/` holds every I/O adapter and view. Extensions over relay: `lua/lookout/orchestrator/` (Sessions, Review and its collaborators, ADR-0001) and `lua/lookout/wiring/` (one composition module per context, discovered by `init.lua`) replace relay's single app.lua; `lua/lookout/types/` holds `---@meta` contract declarations; `lua/lookout/async.lua` is the coroutine layer (ADR-0002).
- **Idioms.** `core/result.lua` builds `Ok`/`Err` and owns `describe` (one line per kind) over the closed error set declared in `types/errors.lua` (ADR-0007), adding `split` for the quiet/loud distinction relay lacks. Every runtime module returns one `local M = {}` table; types files return none. Types are `---@class`/`---@alias` LuaLS annotations.
- **Runner.** `tests/run.lua` keeps relay's model (dependency-free, `nvim -l`, `filetype on`, data directory and `packpath` stripped from `runtimepath`) and its globals `describe`, `it`, `eq` and `truthy`, and adds: spec file arguments or `--all` (every `tests/**/*_spec.lua` outside `tests/deps/*` and `tests/support/`), `--filter <text>`, `--junit <path>` (one `<testsuite>` per spec file, one `<testcase>` per `it`), `await`, `property` and `fixture` helpers, `after_each_check`, and the environment variables `LOOKOUT_SEED` (default 20261211), `LOOKOUT_PROPERTY_RUNS` and `LOOKOUT_WAIT_MS`. A run with neither files nor `--all` runs nothing. `scripts/loom-test.ts` is Loom's entry into it.
- **CI.** `.github/workflows/test.yml` keeps relay's matrix (Ubuntu on Neovim 0.10.4, stable, nightly; macOS on stable) and relay's two suite runs, the second on a per-run seed, here with 300 cases per property. Since 2026-12-31 the two run as separate jobs: in one, Neovim 0.10.4 took up to 45 minutes and was stopped by the time limit.
- **Optional plugins** are detected at every use and never required while a module loads. `shell/optional_plugin.lua` is the single owner of that detection: its `load` answers loaded, absent or broken, and its `use` answers through the plugin or a fallback, at most once, warning once per port about a broken plugin. `shell/relay.lua`, `shell/picker.lua`, `shell/start_picker.lua` and `health.lua` all go through it; a new optional plugin does too, rather than a further `pcall(require, ...)`. `init.lua`'s `installed` is a separate check for lookout's own wiring modules (a phase not built yet), not an optional plugin. In tests they come only from the pinned `tests/deps.lock` through `world.use_deps` (ADR-0021), not from relay's global `tests/deps/*` prepend.

## Consequences

**Positive:**
- A reader of relay can read lookout: the same directories, `Result` shape, error rendering and test globals.
- The runner is Loom-readable (JUnit, per-file runs) with no third-party test dependency, so a spec can be run alone and its pass trusted.
- Property tests reproduce from a printed seed, and CI exercises a fresh seed on every run.
- Without telescope, fugitive or relay, lookout still loads and works; health reports which are present.

**Negative:**
- The two runners now differ (argument syntax, `RELAY_SEED` versus `LOOKOUT_SEED`, global versus per-spec dependency loading); a fix to one is ported by hand, not copied.
- `orchestrator/`, `wiring/` and `types/` have no relay counterpart, so "relay's layout" is a starting point, not the whole map; a new contributor needs this ADR and ADR-0001 for the extra layers.
- Departures from the plan as written: a spec that fails to load is reported as a testcase named by its own file path with `<error>`, not one named `(load)`, because Loom's JUnit reader recognizes a collection error by `name == classname == file`, and would read `(load)` as an ordinary failed test. The runner also exits 2 on a usage error, beyond the plan's 0/1. `shell/start_picker.lua`, a second optional-telescope consumer, is not in the plan's file list.
- relay's CI pins telescope per Neovim version in the matrix; lookout pins one telescope commit in `tests/deps.lock` for every configuration, so a telescope that drops Neovim 0.10 support needs a lock change. The lock holds telescope's v0.2.2 tag (`5255aa27`), whose own floor is Neovim 0.10.4, so the whole suite runs on the oldest Neovim lookout supports.
