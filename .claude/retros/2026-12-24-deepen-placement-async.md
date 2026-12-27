# Retro: deepen-placement-async, whole Loom run (Waves 1–10)

Spec `.claude/specs/2026-12-19-deepen-placement-async/spec.md`, plan
`.claude/plans/2026-12-19-deepen-placement-async.md`, worktree `lookout.nvim-v1`, branch
`refactor/deepen-placement-async`. 47 Tasks completed: 33 planned, 9 distill Tasks added by the engine (T34–T42),
5 added during the run (T43–T47). Final gate `w10-gate-a`: 4626 of 4626 tests at both seeds, 28 of 28 latency
tests, no critical finding in any Wave. No per-Wave retro was recorded.

## Facts

From `helper retro-facts` and the reasons in each run's `abandoned.json`:

| Wave | Gate runs (done/abandoned) | Reopenings | Plan edits | Retries | Advisories open at the end |
|---|---|---|---|---|---|
| 1 | 1/10 | 14 | 8 | 6 | 23 |
| 2 | 1/1 | 1 | 1 | 1 | 9 |
| 3 | 1/0 | 1 | 3 | 0 | 7 |
| 4 | 1/2 | 4 | 1 | 0 | 4 |
| 5 | 1/1 | 2 | 3 | 0 | 4 |
| 6 | 1/3 | 2 | 8 | 0 | 13 |
| 7 | 1/1 | 1 | 1 | 0 | 5 |
| 8 | 1/6 | 1 | 3 | 0 | 31 |
| 9 | 1/0 | 0 | 5 | 0 | 33 |
| 10 | 1/0 | 0 | 0 | 0 | 26 |

34 gate runs for 10 Waves, 24 abandoned:

- **15 on time limits or timing assertions,** with no fault found in the code under review: `w1-gate-a`, `-f`, `-h`,
  `-i`; `w4-gate-a`; `w5-gate-a`; `w6-gate-a`, `-b`, `-c`; `w8-gate-a` to `-f`.
- **6 to fix advisories the user chose to fix:** `w1-gate-b`, `-d`, `-j`; `w2-gate-a`; `w4-gate-b`; `w7-gate-a`.
- **2 on real races in the tests:** `w1-gate-c` (a half-written fake gh log line), `w1-gate-e` (K pressed before the
  threads were read).
- **1 with no reviewer result captured** (`w1-gate-g`, loom#422), which also had advisories to fix.

Two escalations: T7 (Wave 1) and T9 (Wave 2, after its reservation was reclaimed four times as `unclaimed`).

## Findings

### HIGH: Suite time limits sat too close to the real run time, on a shared machine
- Evidence: the manifest froze 616.8 s and 625.0 s. The Wave 8 suite needed 618–620 s when it passed
  (`w8-gate-a`, `-b`). Other sessions held the load at 5–79. Nobody could raise the limits: the manifest is
  immutable once Tasks are populated.
- Two causes were found late, after five and six lost gates. The suite's largest idle waits were in two matrix
  specs (122 s, cut to 36 s by T25). Disk flushes cost about 7 ms each and wait on other sessions' writes; test
  temp files in memory removed that.
- Class: a wall-clock limit used as a verdict while the load is outside the run's control.
- Prevention test: a limit with room for load, plus an engine verdict that separates "ran out of time" from "a test
  failed", would have kept the time-limit kills from voiding whole gates. It would not have prevented the timing assertions.
- Fix tier: 1 (engine) for the verdict and an audited way to change a limit; 2 (project) for the temp files.
- Destination: Loom, extend #257 (budget), #284 (flake policy) and #240 (manifest). Project: set the gate's temp
  directory in `scripts/loom-gate.ts` instead of by hand.

### HIGH: Advisory rounds do not converge
- Evidence: Wave 8's 30 points became four Tasks (T44–T47) in Wave 9, whose reviews raised 33 more. Wave 10
  changed only seven ADRs and drew 26. No Wave had a critical finding.
- Class: each round reviews the bytes the last round changed, and the gate has no last round.
- Prevention test: an operator-set number of fix rounds, then deferral, covers every occurrence.
- Fix tier: 1. Destination: Loom, extend #256.

### MEDIUM: A file listed only to stay green owes a change
- Evidence: T1, T3, T6, T7 and T8 failed `proof:declared-artifact-not-changed` on pinning tests the plan forbade them to
  change. Nine Tasks were rescoped for it.
- Class: `file_list` does not separate "must change" from "may touch" or "must stay green".
- Prevention test: a typed entry prevents every case.
- Fix tier: 1. Destination: Loom, extend #366.

### MEDIUM: The type checker runs in neither CI nor the gate
- Evidence: Waves 1 and 2 added 25 diagnostics that AS-014 forbids; they were found in Wave 3. Wave 8 added five more,
  found only because the operator ran the checker by hand.
- Class: an acceptance scenario with no automated check.
- Prevention test: a check against a stored baseline fails on each occurrence.
- Fix tier: 2. Destination: project, a CI job comparing `lua-language-server --check` with a baseline.

### MEDIUM: Work that spans Tasks had no owner
- Evidence: `review_world.lua` lacked the new constructor (given to T17), both specs calling `async.run` (given to
  T27), and the owner check that refused `placements.lua` (T14) each needed a rescope. Three copies of
  `without_disk_flush` and two of `timer_armed` and `settled` remain because no Task lists a shared home.
- Class: decompose lists the files a change is made in, not those the change breaks.
- Prevention test: a patch. A search for callers of each deleted or changed name at decompose finds the first two,
  not the duplicated helpers.
- Fix tier: 2. Destination: Loom, new issue.

### MEDIUM: ADR text repeated the plan's or an agent's reading as fact
- Evidence: 26 points on seven ADRs. ADR-0031 said a placement is never stored, but `copy_notes` stores one. ADR-0030
  counted four oracles; there are five. ADR-0020 and ADR-0024 still described the replaced token checks, and no Task
  listed them.
- Class: documents whose claims nothing checks, and superseding a decision without finding who cites it.
- Prevention test: a patch. A step in the ADR writer that lists every ADR citing the superseded one finds 0020 and 0024;
  the wrong claims still need a reader.
- Fix tier: 3. Destination: Loom, the ADR writer's instructions.

### MEDIUM: Document-only Tasks get code reviewers
- Evidence: Wave 10 sent 24 reviews for six document Tasks. The silent-failure and type reviewers returned nothing for
  half of them, and mostly repeats for the rest.
- Class and fix: as #394. Destination: Loom, extend #394.

### LOW: `retro-facts` undercounts abandoned gates
- Evidence: it reports 13 abandoned; the run directories hold 24 `abandoned.json` files (Wave 1: 6 against 10; Wave 8: 1
  against 6). I did not trace why.
- Class: friction that the digest misses, so a retro built on it alone understates the cost.
- Prevention test: counting the run directories covers every case.
- Fix tier: 1. Destination: Loom, new issue.

### LOW: Operator slips
- Evidence: one gate was started at load 6–8 against the agreed idle rule and failed (`w8-gate-f`); several commands that
  mixed state reads with other work were refused by the guard and had to be split.
- Fix tier: 2. An idle check inside `scripts/loom-gate.ts` prevents the first. Destination: project, proposed.

## What worked

- Contract tests frozen before the code (CT-1, CT-2) made the runtime change in Wave 8 checkable module by module.
- Temp files in memory: the suite took 469–550 s. The code before the refactor, run the same way, took 551 s for fewer
  tests.
- Mutation checks on scratch copies showed that new guard tests failed for the right reason.

## Applied

- During the run: no-fsync git config in the test world, disk flushes kept out of the timing cases, shorter idle waits in two
  matrix specs.
- Nothing filed or changed from this retro yet. The Loom issues (extend #240, #256, #257, #284, #366, #394; new ones for
  cross-Task ownership and the `retro-facts` count) and the project checks wait for the user's approval.
- The ADR points are to be corrected after the run closes, before the commit.
