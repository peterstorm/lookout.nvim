# ADR-0016: Latency, timeout and non-blocking requirements are acceptance contracts of the building phase

## Status
Accepted (2026-12-14)

## Context
The spec sets numeric p95 budgets on a benchmark with a 2,000-line file touched by 5 PRs, 200 open PRs and network time excluded. NFR-002 sets overlay marks at 50 ms on buffer entry when cached, 300 ms on a hunk-cache miss and 30 ms after the 150 ms edit pause. NFR-005 sets the review panel at 500 ms, the first file diff at 1 s and an index refresh at 2 s. SC-009 restates both. NFR-022 sets per-kind timeouts (gh 30 s, `git fetch` 120 s, local git 10 s, submit 60 s), each configurable. NFR-001 says no git or GitHub work may block editor input.

These figures are end to end: dispatch, adapters, processes, parsing, drawing. The code they measure is built across several Loom phases. Phase 3 builds the Session, ObjectStore, HunkCache and the real `git`/`gh` adapters. Phase 4 builds `init.lua` and the overlay. Phase 5 builds the review tab. Phases 6 and 7 build comments, submit and safety. A Loom phase can be repaired only while it is open. Once its Wave Gate passes, a slow adapter found later becomes a cross-phase rewrite. So a budget has to be judged in the phase that builds the code it measures, and Phase 3 cannot run the end-to-end figures because `init.lua` does not exist yet (ADR-0015). Every judgement also has to fit Loom's per-Task runner budget (ADR-0009) and stay stable on noisy shared CI runners.

## Options Considered

1. **Hold Phase 3 open until the end-to-end overlay contract (CT-13) is green**
   - Pros: one set of numbers, measured end to end only.
   - Cons: CT-13 needs `init.lua`, which Phase 4 builds, so Phase 3 could not close. That serializes the plan and blurs which phase owns a slow path.

2. **A standalone benchmark judged in Phase 8 ("measured, not a contract")**
   - Pros: simple. No budget split, and no latency spec runs inside a Task.
   - Cons: a breach shows up after every phase that could fix it has closed. "Measured" is not "met", so NFR-002/005 would be unenforced.

3. **Per-platform scale factors on the budgets**
   - Pros: fewer CI flakes on slower runners (macOS).
   - Cons: weakens the spec's numbers where users run them. Calibrating the factor becomes its own moving target.

4. **Acceptance contracts in the building phase, with a fixed split of each end-to-end budget into a Phase 3 share** (chosen)
   - Pros: each phase answers for its own code while it can still be fixed. The Phase 3 share leaves an explicit remainder for later phases.
   - Cons: the split is a guess fixed up front. A second set of numbers has to be maintained. Latency specs run on every CI configuration and add noise risk.

## Decision
**Latency, timeout and non-blocking requirements are decided by acceptance contracts that the phase building the measured code must turn green. Each end-to-end latency budget has a fixed Phase 3 share.**

**Budget split.** CT-15 (`tests/acceptance/session_spec.lua`, "CT-15 budget share") measures the Phase 3 shares below `setup`, through `ports.session_ports(config)` and `Session.for_dir`. CT-13 (`tests/acceptance/overlay_latency_spec.lua`, Phase 4) and CT-14 (`tests/acceptance/review_latency_spec.lua`, Phase 5) measure the full figures through `setup`:

| End-to-end budget | Phase 3 share (CT-15) | CT-15 times |
|---|---|---|
| Index refresh 2 s (CT-13) | 1.8 s | `session:refresh("manual")` → its callback (two index pages, parse, fetch of 200 changed heads) |
| Buffer entry, hunk-cache miss 300 ms (CT-13) | 250 ms | `hunk_cache:hunks` for the 5 touching PRs via `async.all` → last answer |
| Buffer entry, cached 50 ms (CT-13) | 5 ms | the same calls on a cache hit |
| Review panel 500 ms (CT-14) | 350 ms | `gh.pr`, `objects:fetch_pr` with refs at their OIDs, then `diff_files`, `check_attr`, `log` in parallel |
| First file diff 1 s (CT-14) | 200 ms | base and head `show` of the 2,000-line file in parallel |

The 30 ms edit remap (NFR-002) has no Phase 3 share. It is drift and drawing only, and CT-13 judges it end to end, with the configured 150 ms debounce subtracted from each sample.

**Timeouts and non-blocking.** CT-16 (`tests/acceptance/adapters_spec.lua`, Phase 3) checks that `shell/gh.lua` and `shell/git.lua` arm `config.timeouts` (defaults in `core/config.lua`) per kind through `shell/process.lua`. It reads the `timeout_ms` each run logs to the ring log (ADR-0012), so no real default is ever waited out. Configured timeouts of a few hundred ms against stand-in delays of up to 1,500 ms must answer once with `fetch_failed{from = "github" | "remote"}` or `local_failed` (ADR-0007), and a local timeout never triggers a refetch. With 1,000 ms delays, `session:refresh`, `objects:fetch_pr`, `objects:reads(need).show` and `hunk_cache:hunks` each return within 50 ms, a 10 ms timer shows no gap over 100 ms, and each callback runs once outside a fast event. `tests/support/loop_monitor.lua` measures the gap for every such contract. A second thread naps beside the loop, and only time in which that thread was stopped too (100 ms or more: the machine stalled, not lookout) is taken off a gap. A blocked loop leaves the thread running, so it still counts in full. The same rule then carries through later phases: CT-2 (overlay dispatch, Phase 4), CT-5 (`:Review`, Phase 5), CT-6 and CT-7 (reply, resolve, composer save, submit with `submit_ms`, Phase 6), and CT-10 (all features end to end, Phase 7).

**Benchmark world.** `tests/support/bench.lua` builds the model with one `git fast-import` stream straight into the bare origin, once per run, and `world.template` copies it for each use. The model (`bench.model()`, pure) has src/big.lua (2,000 lines) and 24 src/modNN.lua files on main. PRs #1 to #5 each edit their own region of src/big.lua. PR #5 is also the 25-file PR. PRs #6 to #200 each add a doc file. Every head lives only at `refs/pull/<n>/head` in the origin. `bench.gh_responses` serves the 200-PR index as two undelayed pages of 100, plus every PR detail.

**Measurement.** `bench.measure` takes 3 warm-ups, then 20 samples, and reports the p95 by nearest rank (`bench.p95`: the 19th sorted sample). A sample runs from `vim.uv.hrtime()` just before the dispatch, with the loop's cached time brought up to date first so that a timer the dispatch starts is not cut short, to the User autocmd fired after drawing (CT-13, CT-14) or to the call's callback (CT-15). Its wait is capped at twice the budget, and a capped sample is recorded at the cap. A warm-up is untimed and waited for up to `WAIT_MS` instead, because it may fill the cache that the samples then hit; cut off at the cap, its rest was timed as the first samples (macOS CI, 2026-12-31). Measurement stops at the second over-budget sample, since the p95 of 20 tolerates only one over-budget sample. `bench.assert_budget` fails with the p95 and every sample (`bench.describe`). Untimed `before`/`after` hooks reset state between samples. A budget holds as declared on an idle host; under a longer declared wait (`LOOKOUT_WAIT_MS`, which CI sets) it is multiplied by `support.budget.load()`. CI (`.github/workflows/test.yml`) runs the same specs on Linux with Neovim 0.10.4, stable and nightly, and on macOS with stable.

## Consequences

**Positive:**
- A slow adapter, a blocking call or a mis-armed timeout fails the Phase 3 Wave Gate, while the Session and adapters are still open for change.
- Each later phase inherits a known remainder (for example, 150 ms for panel rendering), so a CT-13/CT-14 breach points at that phase's own code.
- The early stop and per-sample cap bound a failing budget's cost to about twice its budget per sample, which fits ADR-0009's runner budget.
- Timeout behavior is proven without waiting out 30 s or 120 s defaults: arming is read from the log and expiry is forced with short configured values.
- The numbers measure the shipped path (ADR-0015), not a separate harness.

**Negative:**
- The split ratios are a judgement fixed up front. If Phase 3 lands well under its share, the slack is not given back to later phases without a new ADR.
- Unscaled budgets on shared CI runners can flake. A p95 over 20 samples absorbs one outlier, and we accept the risk that a persistent breach is a real finding, not noise.
- Budget specs rebuild state per sample (the refresh share clones a fresh benchmark world each time so every head is a changed head). That makes them the slowest acceptance files.
- The benchmark excludes the network by design. Real GitHub latency is bounded only by NFR-022's timeouts, not by these budgets.
- **Departure from the plan:** CT-16 as built adds two timeout cases for `hunk_cache:hunks`, with the shim delaying `diff` and `merge-base`, next to the plan's `show` case. Its non-blocking case for `hunk_cache:hunks` delays all three subcommands. Each answers `local_failed` with no `git fetch`.
- **Departure from the plan:** the sampler also exposes `subtract_ms` (for the edit-remap debounce) and untimed `before`/`after` hooks. The plan named only the cap, the early stop and the p95.
