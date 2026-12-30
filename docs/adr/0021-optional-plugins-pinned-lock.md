# ADR-0021: Optional plugins in tests come from a pinned lock, fetched once

## Status
Accepted (2026-12-14)

## Context
lookout runs without any other plugin, but some of its behaviour exists only when one is present (ADR-0011). FR-011's PR preview is delivered by telescope.nvim when it is installed. FR-154 wants `:Gdiffsplit`, `:GBrowse` and blame-to-PR to work with vim-fugitive. CT-12 hands review items to relay.nvim (ADR-0010). telescope needs plenary.nvim. These paths are in the acceptance contracts (CT-3, CT-4, CT-12), and ADR-0015 requires every contract to be accepted through the production path: `setup`, then the real plugin, not a stand-in for its API. So the suite needs the real plugins.

The suite also has to stay offline and reproducible. Loom settles every Task on runs the engine makes itself (ADR-0009), CI runs on four Neovim configurations, and a spec that reached the network would fail or slow down for reasons unrelated to lookout. Plugins installed on the developer's machine are not an option either: their versions vary, and a spec that silently picks them up passes on one machine and fails on another. A plugin that is not there must not let its tests pass by being skipped, because a skipped telescope test means FR-011 was never checked.

## Options Considered

1. **Pinned lock, fetched once by a script, loaded per spec**
   - Pros: exact versions recorded in the repository; one network step outside the suite; the suite stays offline; each spec opts in to only the plugins it uses, so the no-plugin fallbacks are tested by default.
   - Cons: a step to run before the suite; checkouts the harness has to add and remove cleanly between testcases.

2. **Commit the plugins into the repository (vendoring or submodules)**
   - Pros: no fetch step; works offline from the first clone.
   - Cons: thousands of third-party files in lookout's history and diffs; upgrades become large commits; submodules add their own init step anyway.

3. **Clone inside the specs that need a plugin**
   - Pros: no separate step.
   - Cons: puts the network inside the test run, against the offline rule; slow, flaky, and repeated across specs and CI jobs.

4. **Skip a spec when its plugin is absent**
   - Pros: the suite runs anywhere with no setup.
   - Cons: a missing checkout looks like a pass; FR-011, FR-154 and CT-12 could go unchecked with a green suite.

## Decision
**`tests/deps.lock` pins each optional plugin by URL and commit; `scripts/fetch-test-deps.sh` clones them once into the gitignored `tests/deps/*`; specs load them with `world.use_deps`, and a missing checkout fails the testcase.**

- **Lock.** `tests/deps.lock` has one `<name> <url> <40-hex commit>` line each for `plenary.nvim`, `telescope.nvim`, `vim-fugitive` and `relay.nvim`. `#` lines are comments.
- **Fetch.** `scripts/fetch-test-deps.sh` checks each line (name, `https://` URL, full commit) and refuses a malformed one. It shallow-fetches the commit into a temporary directory, checks that `HEAD` is the pinned commit, and only then moves it to `tests/deps/<name>`. A checkout already at its pin is left alone, so a second run does nothing. A checkout at another commit is replaced. This is the suite's only network step: the operator runs it before Task population, and `.github/workflows/test.yml` runs it before both suite runs.
- **Never collected.** `tests/deps/*` is in `.gitignore`. `tests/run.lua --all` collects no spec under `tests/deps/*` (or `tests/support/`), and `scripts/loom-test.ts` drops any handed file there.
- **Hermetic runtime.** `tests/run.lua` removes every `runtimepath` entry under the user's data directory and clears `packpath`, so the only plugins a spec can see are the ones it loads through `use_deps`.
- **Load.** `world.use_deps(names)` in `tests/support/world.lua` prepends each `tests/deps/<name>` to `runtimepath` and sources its `plugin/*` files. Loading a plugin twice does nothing. A missing directory raises `tests/deps/<name> is missing: run scripts/fetch-test-deps.sh`, which fails the testcase.
- **Unload.** `world.reset()` removes each loaded checkout from `runtimepath`, unloads its Lua modules, and deletes the user commands, autocmd groups, `g:` variables and global maps that loading it added. The next testcase starts with no plugins.
- **Who uses it.** CT-3 and CT-4 (`tests/acceptance/overlay_view_spec.lua`, `target_spec.lua`) load plenary and telescope before `setup`. CT-12 (`tests/acceptance/integrations_spec.lua`) loads relay.nvim and vim-fugitive. The shell, matrix and health specs for these integrations do the same. `tests/harness/world_spec.lua` checks the missing-checkout error and the load/reset round trip.

## Consequences

**Positive:**
- The telescope, fugitive and relay paths are accepted through `setup` against the real plugins (ADR-0011, ADR-0015), on the same commits on every machine and CI job.
- The suite is offline after one fetch. Moving a pin is a one-line change to the lock.
- A spec that does not call `use_deps` sees no optional plugin, so each fallback (native picker, no fugitive, no relay) is the default under test.
- An absent plugin cannot hide behind a skip: the error names the fix.
- The fetch script refuses malformed lock lines and checks the commit it fetched, so it is safe to run more than once and adds a pinned supply-chain check (plan, Security).

**Negative:**
- Contributors and CI must run the fetch script before the suite. Without it, every spec that uses a plugin fails, by design.
- Pins go stale. Updating telescope, fugitive or relay is manual, and drift from upstream shows up only when someone moves a pin.
- Unloading a plugin is best-effort. `reset()` removes only what it can see: `runtimepath`, modules, commands, autocmd groups, `g:` variables and global maps. Other state a plugin creates, such as highlight groups or buffer-local state, can outlive the testcase.
- Where the build goes beyond the plan: the plan described the fetch as "no-op when present". The built script is a no-op only when the checkout is at its pin, and replaces it otherwise, so a stale checkout cannot pass for the pinned one. The plan's `use_deps` only prepended the checkout and unloaded modules. The built one also sources `plugin/*` files and removes the editor state they add, which fugitive's commands require. The `runtimepath` filter in `tests/run.lua` is also not in AD-21.
