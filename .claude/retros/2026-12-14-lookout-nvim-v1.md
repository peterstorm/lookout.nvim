# Retro: lookout.nvim v1 — whole Loom run (Waves 1–13)

Run: `.claude/specs/2026-12-11-lookout-nvim/spec.md`, plan `.claude/plans/2026-12-11-lookout-nvim.md`,
worktree `lookout.nvim-v1`, branch `feat/lookout-v1`. 162 Tasks completed (136 planned, T1–T136, + 30 added,
T137–T166, − 4 withdrawn, T150–T153). Final full suite: 3470 passed / 0 failed (T165 run); Wave 13 completion suite accepted
(`project:suite`). No per-Wave retros were recorded; this whole-run retro covers every Wave from the engine's
`helper retro-facts` digest plus the operator carry-notes kept during the run.

## Facts

Friction digest (`helper retro-facts`):

| Wave | Gate runs (done/abandoned) | Reopenings (tests-only) | Plan edits | Retries | Escal./Remed. | Advisories fixed/deferred/dismissed |
|---|---|---|---|---|---|---|
| 1 | 1/1 | 2 (1) | 0 | 19 | 0/0 | 36/0/23 — plus 42 infrastructure blocks (reservation reclaims: 22 unclaimed, 20 agent-aborted) |
| 2 | 1/1 | 2 (0) | 0 | 0 | 0/0 | 51/0/14 |
| 3 | 1/3 | 7 (4) | 0 | 0 | 0/0 | 35/2/30 |
| 4 | 1/3 | 6 (1) | 2 | 3 | 0/0 | 42/1/5 |
| 5 | 1/1 | 4 (1) | 1 | 2 | 0/0 | 13/0/5 |
| 6 | 1/2 | 2 (1) | 1 | 0 | 0/0 | 4/0/1 |
| 7 | 1/2 | 3 (1) | 5 | 2 | 0/0 | 14/0/1 |
| 8 | 1/2 | 3 (0) | 2 | 0 | 0/0 | 8/1/2 |
| 9 | 1/1 | 2 (1) | 8 | 3 | 0/0 | 16/0/4 |
| 10 | 1/1 | 3 (1) | 7 | 1 | 1/1 | 9/0/2 |
| 11 | 1/1 | 6 (3) | 26 | 3 | 2/2 | 16/1/0 |
| 12 | 1/4 | 7 (0) | 5 | 1 | 0/0 | 13/0/2 |
| 13 | 1/2 | 4 (1) | 4 | 2 | 0/0 | 11/1/1 |

Totals: 37 Wave Gate runs for 13 Waves (24 abandoned), 51 Task reopenings, 61 plan edits, 36 retries,
3 escalations, 3 remediations, 0 criticals, 0 agent faults. Every Wave crossed a retro threshold.

Proof failure kinds across the run, counted by Task: `proof:new-tests-not-observed` ×19 (18 in Wave 1,
plus T78), `red-then-green-unproven:implementation-write-missing` ×6 (T61, T69, T78, T79, T82, T89),
`green-missing` ×2 (T64, T73), `untrusted-regression-tests-failed` ×2 (T137, T164),
`regression-tests-failed` ×2 (T82, T89), `test-files-pass-unproven` ×3 (T83, T96, T148),
`test-files-not-changed` ×1 (T148), `declared-artifact-not-changed` ×2 (T78, T155),
`task-byte-scope-violation` ×2 (T5, T101).

Operator-side facts (session transcript, `$CLAUDE_JOB_DIR/tmp/carry-notes.md`):
- Contract Revisions made by operator Bash edits + `helper revise-contract` (user-authorised "Option A"):
  CT-2 revs 1–8, CT-4 revs 1–2, CT-5 revs 1–4, CT-6 revs 1–4, CT-7 revs 1–2, CT-8 rev 1, CT-9 rev 1,
  CT-10 rev 1, CT-12 revs 1–2. Later revisions of CT-5/CT-8/CT-9 were **refused** because claimants sat in
  completed Waves; T159's on_lost advisory and T124's OpenPrByline advisory were deferred `after-run` for that
  reason alone.
- T150–T153 withdrawn: attestation arming on T89 made `add-task --before T89` illegal, so the fix Tasks could
  not be ordered before it (W11).
- T89 (W11): a tests-only reopen uncovered an implementation bug (init.lua duplicate `provide` never refused);
  the only route to full scope was a no-change attempt → escalation → `remediate`.
- T86 (W10): `--needs tests` on a Task whose support file (`tests/support/world.lua`) the engine classifies as
  implementation could not be widened; attempt burned + escalation + remediation.
- W13: 20 concurrent `adr-writer-agent` spawns → 13 refused with
  `Could not acquire anchored lock after 50 attempts: .task_graph`; batches of 7 then succeeded.
- W13: T101 failed `task-byte-scope-violation` and T164 lost its trusted regression evidence because their
  attempts overlapped T166's code edit and sibling ADR writes (no per-Task isolation).
- W13 gate issued 124 reviewer requests for 27 Markdown ADRs + 4 code Tasks: code-reviewer,
  silent-failure-hunter, type-design-analyzer and comment-analyzer per ADR; type-design-analyzer and
  silent-failure-hunter mostly answered "markdown, no types / no error handling".
- Completion suite exceeded 10 min from Wave 8 on; every `start`/`resume`/`decide` had to run under `nohup`
  and be polled (`pgrep -f` self-matched the polling shell; `/proc/$PID` was needed).
- Guard hook (`guard-state-file.sh`) refused: a helper write and a `jq` state read in one command (several
  times), `sed -i` with `|` delimiters on test files, and an `nvim` test run redirected into `$T` in the same
  command as a state read. Each cost a retry with the command split.
- An implementer's main edit in T163 went through an `nvim -l` script; the evidence ledger did not see it and
  the agent had to re-touch the file through Edit to be credited (same class as the 6
  `implementation-write-missing` failures).
- Spawn of `loom:adr-writer-agent` without `model` was refused by the model-policy hook although the rendered
  brief names `model: opus` (operator slip; the hook worked).
- Cross-Task obligations kept only in operator carry-notes were lost for ten Waves: carry-note (W3, T50)
  "config.lua must add review_keys.conflicts … until then a remap onto another action's default passes setup
  then resolve raises" resurfaced only when the ADR-0017 writer (T114, W13) re-found the bug → T163/T164/T165.
- Flakes: FR-037 gx raced the threads read in the completion suite (W12; fixed by making `rw.focus_panel`
  wait, T160); `stale_work_spec` order-dependent failure in a combined matrix run (W11); 3 timing failures in
  `tests/acceptance/safety_spec.lua` and `tests/matrix/store_writes_spec.lua` in one full run (W13 T165),
  clean on rerun.
- Reviewer accuracy: one W12 pr-test-analyzer verdict claimed `history_wiring_spec` used a local `float_with`
  copy; the tests at :703–731 call `rw.float_with` (dismissed with evidence).

## Findings

### HIGH: A frozen contract shared across Waves becomes unrevisable once any claimant's Wave completes
- Evidence: CT-5, CT-8, CT-9 revisions refused (W11–W13); T159 on_lost channel and T124 OpenPrByline variant
  split deferred `after-run` only because the contract could not move; CT-12 and CT-10 (claimants in the live
  Wave) revised fine.
- Class: any correction to a contract type or acceptance spec discovered after its first claimant Wave closes —
  i.e. most real design learning in a 13-Wave run. Every such case becomes a deferral or a workaround.
- Prevention test: an engine path that revises a contract and re-verifies completed claimants (re-runs their
  frozen acceptance testcases and reopens failing ones) would have admitted both deferred advisories.
- Fix tier: 1 (engine invariant: revision = new freeze + claimant re-verification, not refusal).
- Destination: Loom — extend open issue #259 ("Contract Revisions and plan sync have no first-class operator
  write path") with this evidence. Not yet filed (awaiting approval).

### HIGH: Parallel attempts in one Wave corrupt each other's evidence and contend on the graph lock
- Evidence: W1 42 infrastructure blocks, all reservation reclaims (22 unclaimed, 20 agent-aborted); W13 T101 `task-byte-scope-violation`,
  T164 `untrusted-regression-tests-failed` (overlap with T166 and sibling ADRs); 13 of 20 W13 spawns refused
  on the `.task_graph` lock.
- Class: any Wave dispatched wider than ~7 concurrent attempts in one worktree.
- Prevention test: per-attempt isolation (#248) removes the cross-attempt byte attribution; a queued (not
  50-try) lock acquisition removes spawn refusals. Batching by hand is a **patch**.
- Fix tier: 1.
- Destination: Loom — extend open #248 with the W13 evidence; new issue for spawn-gate lock contention
  (fair queue / longer bounded wait). Not yet filed.

### HIGH: Each advisory fix costs a full new Wave Gate, and doc-only Tasks get code reviewers
- Evidence: 37 gate runs / 24 abandoned; each fresh start re-ran a >10 min completion suite; W13 issued 124
  requests, ~60 of them type-design/silent-failure reviews of Markdown.
- Class: review cost scales with Task count, not with change kind; small advisory fixes pay the whole suite.
- Prevention test: a doc-only roster (comment-analyzer + code-reviewer; ADR-0114 already drops
  pr-test-analyzer) would have cut W13's first batch by ~54; an incremental completion suite (affected specs
  when only docs/tests changed since the accepted run) removes most re-run time.
- Fix tier: 1.
- Destination: Loom — new issue (doc-only roster); extend #257 (completion suite budget / blocking start).

### MEDIUM: A narrowed reopen cannot widen when the work turns out larger
- Evidence: T89 (W11) tests-only reopen found an implementation bug → no-change attempt, escalation,
  remediate; T86 (W10) `--needs tests` blocked by a support file classified as implementation.
- Class: any `--needs tests|comments` reopen whose finding needs a production change.
- Prevention test: a `rescope-reopening --widen` (or an implementer "needs implementation" stop that the engine
  converts without spending an attempt) closes both.
- Fix tier: 1.
- Destination: Loom — new issue, link #251 and #322.

### MEDIUM: Attestation arming blocks ordering fix Tasks before the armed Task
- Evidence: T150–T153 withdrawn (W11); T89 attest → regression fail → escalate → remediate loop.
- Class: any Task armed for attestation that a later-discovered fix must precede.
- Fix tier: 1 (disarm on add-task --before, or let the fix Task re-arm).
- Destination: Loom — new issue, link #251.

### MEDIUM: Writes made outside Edit/Write are invisible to the evidence ledger
- Evidence: 6 × `implementation-write-missing` (T61, T69, T78, T79, T82, T89); T163's `nvim -l` edit.
- Class: any implementer that edits scope files through Bash/scripts.
- Prevention test: a ledger that diffs scope bytes at stop (not only tool-call writes) credits every write.
- Fix tier: 1 (engine) — a PreToolUse rule refusing Bash writes into scope files would be tier 2 but a patch.
- Destination: Loom — new issue.

### MEDIUM: Cross-Task obligations held in operator notes instead of the TaskGraph get lost
- Evidence: W3 carry-note on `config.parse`/`review_keys.conflicts` (T50) never became a Task or a typed
  deferral; the defect lived until T163 (W13). Several other carry-notes ("must pass", "owed") were satisfied
  only because a later brief happened to mention them.
- Class: any obligation discovered by an implementer that belongs to another Task.
- Prevention test: turning each such report line into `add-task` or a typed `deferred` advisory at the time
  makes it impossible to drop (the engine reissues deferrals to the target Task).
- Fix tier: 3 (orchestrator rule in the `/loom` skill: implementer-reported cross-Task obligations become
  `add-task`/typed deferrals before the next dispatch) — tier 1 would be an implementer report schema with a
  typed "obligation for another Task" field the engine routes.
- Destination: Loom — new issue.

### MEDIUM (project): Malformed stored items are silently erased on the next save
- Evidence: ADR-0026 (T123, W13) verified against `shell/store.lua`, `core/store_merge.lua`: every write is
  rebuilt from the parsed file, so an item dropped at load is removed on the next save; the only trace is a
  `:Lookout log` line; the writing session is not told.
- Class: user data loss on schema drift or hand edits of `<git common dir>/lookout/reviews/*.json`.
- Prevention test: either preserve dropped items' raw bytes through merge+save, or notify once per file with
  drops. Both are product decisions the spec does not settle.
- Fix tier: 2 (store behaviour + test) once decided.
- Destination: project — decision needed from the user; deferred. Until it is settled, README ("Where state
  lives") and `doc/lookout.txt` (`lookout-dropped`) say plainly that such an item is dropped at load and erased
  on the next write, instead of promising that two Neovims never lose each other's work.

### LOW: Guard hook false positives on mixed read/write commands
- Evidence: refused `add-task …` + `jq` state read in one command; `sed -i 's|…|'`; `nvim … > $T/x` beside a
  state read; each re-run split.
- Class: harmless compound commands; #282 (closed) fixed a sibling set.
- Fix tier: 2 (hook parses segments: allow a whitelisted helper write plus read-only reads in one chain).
- Destination: Loom — new issue, link #282.

### LOW (project): Lua types and shell confinement are unenforced
- Evidence: ADR-0022 and ADR-0027 record that CI runs no Lua type checker; ADR-0008 records no test that only
  `shell/process.lua` calls `vim.system` (purity scan covers `core/` only).
- Fix tier: 2 — add a `lua-language-server --check` CI job and a matrix row scanning `lua/lookout/**` for
  `vim.system` outside `shell/process.lua`.
- Destination: project — proposed, not applied.

### LOW (project): Timing flakes remain in two specs
- Evidence: W13 T165 full run: 3 failures in `tests/acceptance/safety_spec.lua` and
  `tests/matrix/store_writes_spec.lua`, clean on rerun and in isolation.
- Fix tier: 2 — rerun each spec N× under `LOOKOUT_WAIT_MS` stress to find the race, then make the harness wait
  on state like `rw.focus_panel` now does.
- Destination: project — proposed, not applied.

### Deepen candidates (project, for a `deepen` session)
Optional-module loader written five times (init, health, shell/relay, picker, start_picker); health matches
Session's error text to detect "repository not chosen"; ReviewViewPort lacks `list_bufs`; `core/review` OPEN has
no `target` entry; `base_hunks` belongs in `core/inline`; relay key-mode constant duplicated (health,
integrations); store_parse duplicates the login rule; shell/relay cannot decline a send; ReviewParts.pane lacks
base/head lines; plan line 271 (split-mode diff motions) is stale.

## Applied
- In-run fixes already landed through Loom Tasks: T160 (`rw.focus_panel`/`focus_file` wait — FR-037 flake),
  T163–T165 (key clashes refused at `config.parse`; complete clash pairs; non-vacuous properties), T166
  (`process.run` always delivers its answer when the log refuses an entry).
- Nothing else applied: the Loom issues above (extend #248, #257, #259; new issues for doc-only roster,
  reopen widening, attestation ordering, write ledger, obligation routing, spawn lock, guard parsing) and the
  project proposals (type-check CI job, `vim.system` confinement row, flake hunt, dropped-item behaviour) await
  the user's approval.
