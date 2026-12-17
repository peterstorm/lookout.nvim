# PR #1 remediation plan: standalone review of lookout.nvim v1

- **Branch:** `feat/lookout-v1` (worktree `lookout.nvim-v1`), PR peterstorm/lookout.nvim#1
- **Scope:** the whole PR diff against `main`. It is 4,874,449 UTF-16 units, which is over the 240,000-unit read budget of one review, so it was split into 26 file slices. Each slice was reviewed by one standalone review run.
- **Review runs:** `.claude/reviews/review-and-fix-runs/pr1-s01` … `pr1-s26` (kind `all`, all `done`).
- **Policy publications:** `.claude/reviews/review-and-fix-runs/pr1-sNN-disp`, one `standalone-disposition-published` record per review run. The digests are listed below.

## Surviving critical Findings

There are none. All 26 runs report 0 surviving and 0 refuted critical Findings. No Declared Repair Group exists, so each remediation start declares `defectFamily: {"kind":"not-required"}`.

## Refuted-finding audit

There are none. No critical Finding was raised, so the Refutation Panel had nothing to refute.

## Advisory totals

| Decision | Count |
|---|---|
| Accepted | 141 |
| Deferred | 81 |
| Dismissed | 5 |
| **Total** | **227** |

The deferrals go to two tracking issues:
- peterstorm/lookout.nvim#3: test-helper consolidation into `tests/support` (50 advisories).
- peterstorm/lookout.nvim#2: the deepening pass (31 advisories that change module interfaces or move logic across the core/shell seam).

## CI failures on PR #1 (fixed alongside the advisories)

PR #1's first CI run (actions run 49304164313) failed on every platform.

1. **Neovim v0.10.4, 800 failures.** `tests/support/repo.lua` calls `vim.system(..., {env = <map>, clear_env = true})`. On 0.10.x, `setup_env` returns the map unconverted when `clear_env` is set, so libuv receives no environment. Git then fails with "empty ident name". The fix builds the environment in the format each Neovim version expects.
2. **stable and nightly.** `tests/matrix/background_notice_spec.lua:1167` expects 1 refetch but sees 2. Two `R` presses race, and the fix makes the row deterministic.
3. **macOS.** Three specs compare a temp path with a realpath: `/var/…` against `/private/var/…`. They are `tests/harness/git_shim_spec.lua:32`, `tests/harness/repo_spec.lua:100` and `tests/shell/safe_buf_spec.lua:455`. The fix normalises both sides.
4. **Every platform, second seed.** The `review_doc_spec.lua:592` property fails at 300 runs (seed 1). Advisory s16 code-reviewer-1 covers it.

## Accepted fixes by implementation group

The groups own disjoint files:

| Group | Files owned |
|---|---|
| A | `lua/lookout/core`, `lua/lookout/types` and `tests/core` |
| B | `lua/lookout/orchestrator`, `lua/lookout/wiring`, `init.lua`, `tests/orchestrator`, `tests/wiring`, plus `core/notice.lua` and ADR-0007 |
| C | `lua/lookout/shell` and `tests/shell`, plus new architecture scan specs and ADR-0001, ADR-0008 and ADR-0011 |
| D | `tests/acceptance` |
| E | `tests/matrix`, `tests/harness`, `tests/support`, `tests/run.lua`, `tests/init_spec.lua` and `tests/health_spec.lua`, plus CI fixes 1–3 |
| F | the plans, the retro, `doc/`, `README.md`, ADR-0009, ADR-0015 and `scripts/` |

### Group A

- s03 silent-failure-hunter-1, `lua/lookout/core/gh_mutation.lua:127`: A plan without a PR node id is refused locally with local_failed naming the missing id, before any GitHub call.
- s03 comment-analyzer-2, `lua/lookout/core/event_order.lua:19`: The comment names config.debounce_ms (default 150).
- s03 comment-analyzer-3, `lua/lookout/core/drafts.lua:248`: The to_file doc covers the empty-body case.
- s04 silent-failure-hunter-1, `lua/lookout/core/gh_parse.lua:672`: A thread whose comments.totalCount exceeds the nodes read records a dropped/truncated entry instead of looking complete.
- s04 silent-failure-hunter-2, `lua/lookout/core/gh_parse.lua:596`: A null pullRequest with a non-NOT_FOUND error goes through answer_error so the real cause is shown.
- s04 silent-failure-hunter-3, `lua/lookout/core/hunks.lua:215`: A diff section with no path is reported as dropped so the shell can log it.
- s04 architecture-tech-lead-4, `lua/lookout/core/overlay.lua:224`: overlay.status asks index_machine.good_index, the one owner of that rule.
- s05 architecture-tech-lead-3, `lua/lookout/core/store_parse.lua:20`: The review-event vocabulary moves to a leaf module shared by submit and store_parse.
- s09 type-design-analyzer-1, `lua/lookout/types/submit.lua:233`: SubmitViewModel.events is typed non-empty.
- s09 type-design-analyzer-2, `lua/lookout/types/target.lua:173`: Same root as s03 silent-failure-hunter-1: the missing PR node id is refused locally.
- s09 type-design-analyzer-3, `lua/lookout/types/store.lua:135`: Dropped becomes an item/section union and the log formatting follows it.
- s14 code-simplifier-2, `tests/core/history_spec.lua:55`: The require is hoisted once.
- s15 code-reviewer-1, `tests/core/purity_spec.lua:19`: The purity scan covers vim.fs and the other I/O-capable fields.
- s15 architecture-tech-lead-1, `tests/core/purity_spec.lua:19`: The purity scan becomes an allowlist of pure vim helpers, so it fails closed.
- s15 code-simplifier-3, `tests/core/repo_spec.lua:498`: The forged keys join the existing table.
- s15 code-simplifier-4, `tests/core/log_spec.lua:134`: The case moves into the table, and a real absent-at case is added.
- s15 code-simplifier-5, `tests/core/purity_spec.lua:83`: long_open is evaluated once.
- s16 code-reviewer-1, `tests/core/review_doc_spec.lua:592`: Reproduced: fails at 300 runs (seed 1), which CI's second-seed run uses. The property is corrected to the invariant apply holds.
- s16 silent-failure-hunter-1, `tests/core/review_keys_spec.lua:683`: The help_lines properties count checked cases and assert both outcomes occurred.
- s16 pr-test-analyzer-1, `tests/core/result_spec.lua:316`: The prose-matching test is removed; behaviour tests already pin the contract.
- s16 pr-test-analyzer-2, `tests/core/submit_machine_spec.lua:222`: The states are fixed or seeded, so failures replay.
- s16 architecture-tech-lead-1, `tests/core/review_keys_clash_spec.lua:102`: One shared clash oracle under tests/support; the copies had already drifted (SAME_KEY).
- s16 architecture-tech-lead-2, `tests/core/result_spec.lua:316`: Same as pr-test-analyzer-1.
- s16 architecture-tech-lead-3, `tests/core/submit_machine_spec.lua:262`: Same as pr-test-analyzer-2.
- s16 code-simplifier-1, `tests/core/review_keys_spec.lua:415`: Same as architecture-tech-lead-1.
- s16 code-simplifier-3, `tests/core/review_spec.lua:338`: A local all_viewed helper.
- s16 code-simplifier-4, `tests/core/review_spec.lua:895`: A literal context replaces the stub-rand generator call.
- s17 pr-test-analyzer-1, `tests/core/submit_spec.lua:467`: The dead disjunct is removed.
- s17 architecture-tech-lead-1, `tests/core/submit_spec.lua:217`: The stale comment is corrected; the golden stays independent of the parser on purpose.
- s17 architecture-tech-lead-2, `tests/core/target_spec.lua:167`: A with_patched helper owns save, run and restore.
- s17 code-simplifier-1, `tests/core/submit_spec.lua:467`: Same as pr-test-analyzer-1.
- s17 code-simplifier-2, `tests/core/submit_spec.lua:217`: Same as architecture-tech-lead-1.
- s17 code-simplifier-3, `tests/core/submit_spec.lua:484`: One raises_blaming_caller helper.
- s17 code-simplifier-4, `tests/core/submit_spec.lua:346`: Same as architecture-tech-lead-2.
- s17 code-simplifier-6, `tests/core/target_spec.lua:164`: Same as architecture-tech-lead-2.

### Group B

- s02 silent-failure-hunter-1, `docs/adr/0007-closed-error-set-13-kinds.md:74`: A background config notice must not hide a later store or lock failure; the once-per-session key gains the failing op family, and ADR-0007 is updated.
- s02 silent-failure-hunter-2, `docs/adr/0007-closed-error-set-13-kinds.md:76`: An illegal index step from an out-of-set error is logged with its event instead of vanishing.
- s02 architecture-tech-lead-5, `docs/adr/0007-closed-error-set-13-kinds.md:74`: Same defect as silent-failure-hunter-1 in this run; fixed together.
- s05 silent-failure-hunter-1, `lua/lookout/init.lua`: An unreadable or malformed .git pointer or commondir file is logged with its cause instead of silently splitting the Session.
- s06 silent-failure-hunter-1, `lua/lookout/orchestrator/review.lua:1029`: The review tab reports a failed drift read once per key like Comments does, instead of silently marking items outdated.
- s06 silent-failure-hunter-2, `lua/lookout/orchestrator/overlay.lua:147`: A non-object_missing hunk failure is written to the ring log with its reason, so an incomplete overlay is diagnosable.
- s06 silent-failure-hunter-3, `lua/lookout/orchestrator/comments.lua:1039`: moved to dismissed (`pr1-s06-disp-c1`); the branch is unreachable.
- s09 code-reviewer-1, `lua/lookout/wiring/review.lua:186`: The two statements go on separate lines with the read-before-leave order kept.
- s09 code-simplifier-1, `lua/lookout/wiring/review.lua:127`: One shared id helper replaces rev_id and new_id.
- s09 code-simplifier-2, `lua/lookout/wiring/overlay.lua:128`: One shared prefix-unmap helper replaces the two unmap_earlier copies.
- s09 code-simplifier-3, `lua/lookout/wiring/review.lua:186`: Same as code-reviewer-1.
- s21 code-simplifier-4, `tests/orchestrator/comments_spec.lua:1119`: One other_record helper.
- s21 code-simplifier-5, `tests/orchestrator/comments_spec.lua:1368`: One notes_by_id helper.
- s21 code-simplifier-6, `tests/orchestrator/branch_review_spec.lua:514`: The inner generator is renamed.
- s22 silent-failure-hunter-1, `tests/orchestrator/overlay_spec.lua:372`: Paired with s06 silent-failure-hunter-2: the spec asserts the hunk failure is logged.
- s22 pr-test-analyzer-1, `tests/orchestrator/review_spec.lua:204`: Review specs cover a failed reviewed read/record and a lost CAS.
- s22 pr-test-analyzer-2, `tests/orchestrator/review_spec.lua:204`: A spec covers R whose re-resolve fails.
- s22 code-simplifier-1, `tests/orchestrator/review_spec.lua:1463`: The tests use branch_world().
- s22 code-simplifier-2, `tests/orchestrator/review_spec.lua:1500`: The test uses worktree_buf(w).
- s22 code-simplifier-3, `tests/orchestrator/object_store_spec.lua:452`: One describe_error accessor.
- s22 code-simplifier-4, `tests/orchestrator/overlay_spec.lua:284`: pr_numbers and calls_prs helpers.
- s22 code-simplifier-5, `tests/orchestrator/overlay_spec.lua:116`: A two-step path default.
- s22 code-simplifier-6, `tests/orchestrator/reviewed_spec.lua:221`: Named cases replace the false sentinel.
- s23 architecture-tech-lead-1, `tests/orchestrator/session_spec.lua:126`: session_spec's delete_ref fake enforces the old-oid compare like git update-ref; the shared fake is in peterstorm/lookout.nvim#3.
- s23 code-simplifier-4, `tests/orchestrator/session_spec.lua:415`: One settle helper.
- s23 code-simplifier-5, `tests/orchestrator/targets_spec.lua:572`: A topic_branch fixture helper.
- s26 silent-failure-hunter-1, `tests/wiring/review_wiring_spec.lua:160`: close_reviews rethrows a failed close.
- s26 pr-test-analyzer-1, `tests/wiring/comments_wiring_spec.lua:370`: The assertion requires the quoted code line.
- s26 architecture-tech-lead-2, `tests/wiring/history_wiring_spec.lua:97`: The local float helpers give way to rw.float_with.
- s26 code-simplifier-3, `tests/wiring/history_wiring_spec.lua:86`: Same as architecture-tech-lead-2.
- s26 code-simplifier-4, `tests/wiring/history_wiring_spec.lua:360`: merged_142 is hoisted and reused.
- s26 code-simplifier-5, `tests/wiring/review_wiring_spec.lua:317`: close_pr and removed are hoisted and used.

### Group C

- s02 architecture-tech-lead-2, `docs/adr/0001-context-sliced-orchestrators-over-session.md:56`: A dependency-direction scan spec enforces that orchestrators require no shell module and only the two allowed peer edges.
- s02 architecture-tech-lead-4, `docs/adr/0008-strict-trust-boundaries.md:62`: A matrix row enforces that only shell/process.lua calls vim.system.
- s03 architecture-tech-lead-4, `docs/adr/0011-optional-ui-integrations.md:65`: One shell optional-plugin loader replaces the repeated loaded/absent/broken detection in picker, start_picker and their siblings.
- s07 architecture-tech-lead-3, `lua/lookout/shell/ports.lua:31`: A contract test compares each port method list with the adapter's real methods, so drift fails in a test.
- s08 code-reviewer-1, `lua/lookout/shell/review_keys.lua:133`: map no longer overwrites a buffer-local map the user set over a lookout lhs, matching the module contract.
- s08 silent-failure-hunter-2, `lua/lookout/shell/start_picker.lua:75`: A failing telescope submodule falls back to vim.ui.select with one warning, keeping the answered-exactly-once contract.
- s23 pr-test-analyzer-1, `tests/shell/buffers_spec.lua:232`: The debounce specs await a fired signal and scale settles from the wait budget.
- s23 code-simplifier-1, `tests/shell/fugitive_spec.lua:90`: A with_exists helper.
- s23 code-simplifier-2, `tests/shell/gh_spec.lua:202`: open_prs_answer and reply_answer helpers.
- s24 architecture-tech-lead-3, `tests/shell/object_buf_spec.lua:197`: The grep test is replaced by the structural dependency scan added for s02.
- s24 code-simplifier-5, `tests/shell/git_spec.lua:105`: ok_of and failed_of helpers.
- s24 code-simplifier-6, `tests/shell/git_spec.lua:375`: One update helper.
- s24 code-simplifier-7, `tests/shell/relay_spec.lua:482`: A basket_items helper.
- s25 pr-test-analyzer-2, `tests/shell/thread_view_spec.lua`: The cases drive real cursor moves and insert mode.

### Group D

- s10 pr-test-analyzer-1, `tests/acceptance/history_spec.lua:749`: Specs cover blame on an uncached commit while GitHub fails and blame on an uncommitted line.
- s10 pr-test-analyzer-2, `tests/acceptance/history_spec.lua:921`: Specs cover catch-up validation and negative paths.
- s10 pr-test-analyzer-3, `tests/acceptance/overlay_spec.lua:544`: Specs cover an auth failure and a malformed index body.
- s10 code-simplifier-2, `tests/acceptance/overlay_view_spec.lua:369`: A shared wait_marks in overlay_world replaces the copies.
- s10 code-simplifier-3, `tests/acceptance/history_spec.lua:1368`: moved_mark uses one has_arrow predicate.
- s10 code-simplifier-4, `tests/acceptance/integrations_spec.lua:315`: One commit-PR answer builder in review_world, with the __typename drift resolved.
- s10 code-simplifier-5, `tests/acceptance/integrations_spec.lua:484`: browse_handler uses the shared after_this_testcase helper.
- s10 code-simplifier-6, `tests/acceptance/overlay_latency_spec.lua:170`: drawn accepts a constant offset.
- s11 silent-failure-hunter-1, `tests/acceptance/safety_spec.lua:825`: files_under records an unreadable file as a sentinel so confinement cannot pass vacuously.
- s11 pr-test-analyzer-1, `tests/acceptance/safety_spec.lua:1507`: The stored-record retry_after line is asserted exactly; the no-record variant is its own case.
- s11 pr-test-analyzer-2, `tests/acceptance/review_keys_spec.lua:186`: Boundary specs for ]f, [f and ]u.
- s11 pr-test-analyzer-3, `tests/acceptance/review_keys_spec.lua:332`: g? is checked in a catch-up review for D.
- s11 pr-test-analyzer-4, `tests/acceptance/safety_spec.lua:1559`: The read-only directory case is pending when the directory stays writable (root).
- s11 code-simplifier-2, `tests/acceptance/safety_spec.lua:1294`: File-local submit_review and reply_in_thread helpers.
- s12 pr-test-analyzer-1, `tests/acceptance/setup_health_spec.lua:1253`: The all-false keys case also checks a file pane.
- s12 pr-test-analyzer-2, `tests/acceptance/submit_spec.lua:1383`: Non-blocking thresholds scale with the CI wait budget while staying far below the 1 s stand-in delay.
- s12 architecture-tech-lead-2, `tests/acceptance/support/comments_world.lua:244`: One cw.records reader replaces the two diverged submission-record predicates.
- s12 code-simplifier-1, `tests/acceptance/setup_health_spec.lua:331`: record_refreshes uses ow.record_events.
- s12 code-simplifier-3, `tests/acceptance/store_spec.lua:286`: Same as architecture-tech-lead-2.
- s13 pr-test-analyzer-1, `tests/acceptance/target_spec.lua:612`: Specs cover :Review since and default-branch :Review with no stored last-look point.
- s13 pr-test-analyzer-2, `tests/acceptance/target_spec.lua:1000`: A spec covers :Review pick when the index read fails.
- s13 code-simplifier-3, `tests/acceptance/support/review_world.lua:378`: review_world exports iso and the local copies use it.

### Group E

- s17 pr-test-analyzer-2, `tests/harness/bench_spec.lua:71`: Wall-clock upper bounds are loosened or made relative.
- s17 code-simplifier-5, `tests/harness/bench_spec.lua:44`: after_ms is inlined.
- s18 architecture-tech-lead-2, `tests/matrix/background_notice_spec.lua:719`: One shared checkhealth runner returning lines, parsed per spec.
- s18 code-simplifier-1, `tests/matrix/drift_translation_spec.lua:188`: The anchor describe uses relocated().
- s18 code-simplifier-2, `tests/matrix/drift_translation_spec.lua:420`: from_drift is hoisted and shared.
- s18 code-simplifier-4, `tests/matrix/background_notice_spec.lua:719`: Same as architecture-tech-lead-2.
- s18 code-simplifier-5, `tests/init_spec.lua:480`: The subsumed test is removed.
- s19 silent-failure-hunter-1, `tests/matrix/object_refetch_spec.lua:1708`: Each listed file must be present.
- s19 pr-test-analyzer-1, `tests/matrix/object_refetch_spec.lua:1002`: The fetch count is pinned per reader with a sequential case.
- s19 pr-test-analyzer-2, `tests/matrix/git_write_confinement_spec.lua:1080`: A test asserts every git adapter method builds its argv through gitcmd.
- s19 code-simplifier-2, `tests/matrix/object_refetch_spec.lua:601`: lose_locally takes a ref list and both callers use it.
- s19 code-simplifier-3, `tests/matrix/git_write_confinement_spec.lua:126`: common_of is hoisted and used.
- s19 code-simplifier-4, `tests/matrix/object_refetch_spec.lua:1526`: Two pattern lists are built directly.
- s20 pr-test-analyzer-1, `tests/matrix/safe_display_spec.lua:211`: A positive control pins the modeline detector.
- s20 code-simplifier-2, `tests/matrix/stale_work_spec.lua:1318`: The duplicate world and settle copies are removed; the inner KEY is renamed.
- s20 code-simplifier-3, `tests/matrix/safe_display_spec.lua:832`: One with_telescope helper.
- s20 code-simplifier-4, `tests/matrix/safe_display_spec.lua:484`: close_floats reuses floats().
- s20 code-simplifier-5, `tests/matrix/safe_display_spec.lua:984`: HOSTILE_NO_NUL is defined once.
- s20 code-simplifier-6, `tests/matrix/store_writes_spec.lua:249`: live_keys, no_tmp and snapshot_whole are defined once.
- s20 code-simplifier-7, `tests/matrix/store_writes_spec.lua:629`: The StateOp constructor is renamed.
- s21 code-simplifier-2, `tests/matrix/submit_events_spec.lua:202`: The test iterates forgeries().
- s21 code-simplifier-3, `tests/matrix/submit_events_spec.lua:318`: One expected_event_line helper.
- s23 silent-failure-hunter-1, `tests/run.lua:414`: A run that executes zero testcases with spec files given exits non-zero.
- s23 code-simplifier-6, `tests/run.lua:181`: head moves below the early return.
- s25 pr-test-analyzer-1, `tests/support/bin/git:58`: A spec covers the malformed LOOKOUT_SLOW_GIT entry.
- s25 code-simplifier-3, `tests/support/gh.lua:309`: bin/gh uses the exported reader.
- s26 silent-failure-hunter-2, `tests/support/world.lua:631`: Failed buffer deletes join close_errors.
- s26 architecture-tech-lead-3, `tests/support/world.lua:657`: Registration asserts the runner hook and orders repo.check after cleanup's restart.

### Group F

- s01 code-reviewer-1, `.claude/plans/2026-12-11-lookout-nvim.md:28`: AD-1 is corrected to the plan's own field counts: 3 to 8 (OverlayPorts 3, CommentsPorts 5, HistoryPorts 6, ReviewPorts 8). Revised in correction `pr1-s01-disp-c1`.
- s01 comment-analyzer-1, `.claude/plans/2026-12-11-lookout-nvim.md:1662`: FR-010 is added to the list of ids anchored in two contracts (CT-2 and CT-4).
- s01 comment-analyzer-2, `.claude/plans/2026-12-11-lookout-nvim.md:28`: AD-1 is corrected to the plan's own field counts: 3 to 8 (OverlayPorts 3, CommentsPorts 5, HistoryPorts 6, ReviewPorts 8). Revised in correction `pr1-s01-disp-c1`.
- s02 code-reviewer-1, `.claude/retros/2026-12-14-lookout-nvim-v1.md:27`: The retries column sums to 36; the Totals line is corrected to match the engine digest.
- s02 code-reviewer-2, `.claude/retros/2026-12-14-lookout-nvim-v1.md:4`: The plan had T1-T136 (136 Tasks); 136 + 30 added - 4 withdrawn = 162, so the text is corrected.
- s02 silent-failure-hunter-3, `.claude/retros/2026-12-14-lookout-nvim-v1.md:143`: README and doc/lookout.txt stop promising no loss: they state that an unparseable stored item is dropped at load and erased on the next save (ADR-0026); the behaviour change is a pending product decision.
- s02 comment-analyzer-1, `doc/lookout.txt:482`: The help lists all default lockfile names from core/generated.lua.
- s03 comment-analyzer-1, `docs/adr/0015-acceptance-contracts-production-path.md:30`: ADR-0015 is narrowed to match ADR-0009 and review_world's observation polls.
- s03 comment-analyzer-4, `docs/adr/0009-how-loom-verifies-lua.md:40`: ADR-0009 lists the nine matrix specs by name.
- s09 pr-test-analyzer-1, `scripts/loom-test.ts:150`: scripts/loom-test.ts main gets tests against a stub nvim: exit passthrough, signal mapping and the empty report.
- s09 pr-test-analyzer-2, `scripts/fetch-test-deps.sh:24`: fetch-test-deps.sh gets tests for its lock validation errors.

## Every advisory disposition

### pr1-s01 (publication `pr1-s01-disp`, digest `fe4d99f67df34dee`)

- code-reviewer-1 **accepted**: AD-1 is corrected to the plan's own field counts: 3 to 8 (OverlayPorts 3, CommentsPorts 5, HistoryPorts 6, ReviewPorts 8). Revised in correction `pr1-s01-disp-c1`.
- comment-analyzer-1 **accepted**: FR-010 is added to the list of ids anchored in two contracts (CT-2 and CT-4).
- comment-analyzer-2 **accepted**: AD-1 is corrected to the plan's own field counts: 3 to 8 (OverlayPorts 3, CommentsPorts 5, HistoryPorts 6, ReviewPorts 8). Revised in correction `pr1-s01-disp-c1`.
- architecture-tech-lead-1 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- architecture-tech-lead-2 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- architecture-tech-lead-3 **dismissed**: Checked against the code: review.lua releases the Targets pin on every stale or failed exit (lines 1581, 1585, 1599, 1608) and targets.lua:111 unpins a failed fetch, so no pin leaks.
- architecture-tech-lead-4 **dismissed**: AD-1 records the design intent at planning time. The shared-file friction it missed is recorded where the lesson belongs: the run retro and the Loom field-lessons note.

### pr1-s02 (publication `pr1-s02-disp`, digest `02b96ca607f5d120`)

- code-reviewer-1 **accepted**: The retries column sums to 36; the Totals line is corrected to match the engine digest.
- code-reviewer-2 **accepted**: The plan had T1-T136 (136 Tasks); 136 + 30 added - 4 withdrawn = 162, so the text is corrected.
- silent-failure-hunter-1 **accepted**: A background config notice must not hide a later store or lock failure; the once-per-session key gains the failing op family, and ADR-0007 is updated.
- silent-failure-hunter-2 **accepted**: An illegal index step from an out-of-set error is logged with its event instead of vanishing.
- silent-failure-hunter-3 **accepted**: README and doc/lookout.txt stop promising no loss: they state that an unparseable stored item is dropped at load and erased on the next save (ADR-0026); the behaviour change is a pending product decision.
- comment-analyzer-1 **accepted**: The help lists all default lockfile names from core/generated.lua.
- architecture-tech-lead-1 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- architecture-tech-lead-2 **accepted**: A dependency-direction scan spec enforces that orchestrators require no shell module and only the two allowed peer edges.
- architecture-tech-lead-3 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- architecture-tech-lead-4 **accepted**: A matrix row enforces that only shell/process.lua calls vim.system.
- architecture-tech-lead-5 **accepted**: Same defect as silent-failure-hunter-1 in this run; fixed together.
- architecture-tech-lead-6 **dismissed**: The retro records open frictions by design; each one is tracked in peterstorm/lookout.nvim#2.

### pr1-s03 (publication `pr1-s03-disp`, digest `41d998f6a0a19e69`)

- silent-failure-hunter-1 **accepted**: A plan without a PR node id is refused locally with local_failed naming the missing id, before any GitHub call.
- comment-analyzer-1 **accepted**: ADR-0015 is narrowed to match ADR-0009 and review_world's observation polls.
- comment-analyzer-2 **accepted**: The comment names config.debounce_ms (default 150).
- comment-analyzer-3 **accepted**: The to_file doc covers the empty-body case.
- comment-analyzer-4 **accepted**: ADR-0009 lists the nine matrix specs by name.
- architecture-tech-lead-1 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- architecture-tech-lead-2 **deferred**: ADR-0017 accepted this coupling as a known negative; revisiting it belongs to the deepening pass tracked in peterstorm/lookout.nvim#2.
- architecture-tech-lead-3 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- architecture-tech-lead-4 **accepted**: One shell optional-plugin loader replaces the repeated loaded/absent/broken detection in picker, start_picker and their siblings.
- architecture-tech-lead-5 **deferred**: The OpenPrByline variant split was already deferred after-run at the Wave 13 gate (T124); tracked in peterstorm/lookout.nvim#2.

### pr1-s04 (publication `pr1-s04-disp`, digest `91ad70e7f884a6e2`)

- silent-failure-hunter-1 **accepted**: A thread whose comments.totalCount exceeds the nodes read records a dropped/truncated entry instead of looking complete.
- silent-failure-hunter-2 **accepted**: A null pullRequest with a non-NOT_FOUND error goes through answer_error so the real cause is shown.
- silent-failure-hunter-3 **accepted**: A diff section with no path is reported as dropped so the shell can log it.
- architecture-tech-lead-1 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- architecture-tech-lead-2 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- architecture-tech-lead-3 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- architecture-tech-lead-4 **accepted**: overlay.status asks index_machine.good_index, the one owner of that rule.

### pr1-s05 (publication `pr1-s05-disp`, digest `ecc386ca5046ccb8`)

- silent-failure-hunter-1 **accepted**: An unreadable or malformed .git pointer or commondir file is logged with its cause instead of silently splitting the Session.
- architecture-tech-lead-1 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- architecture-tech-lead-2 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- architecture-tech-lead-3 **accepted**: The review-event vocabulary moves to a leaf module shared by submit and store_parse.

### pr1-s06 (publication `pr1-s06-disp`, digest `88187075e6db6a53`)

- silent-failure-hunter-1 **accepted**: The review tab reports a failed drift read once per key like Comments does, instead of silently marking items outdated.
- silent-failure-hunter-2 **accepted**: A non-object_missing hunk failure is written to the ring log with its reason, so an incomplete overlay is diagnosable.
- silent-failure-hunter-3 **dismissed** (corrected from accepted in `pr1-s06-disp-c1`): checked during implementation. submit.allowed_events never returns an empty list for a PR, s is bound only on PR targets, and self:submit returns early without a PR, so the empty-events branch cannot be reached.
- architecture-tech-lead-1 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- architecture-tech-lead-2 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- architecture-tech-lead-3 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.

### pr1-s07 (publication `pr1-s07-disp`, digest `7ee77160e6940bc0`)

- architecture-tech-lead-1 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- architecture-tech-lead-2 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- architecture-tech-lead-3 **accepted**: A contract test compares each port method list with the adapter's real methods, so drift fails in a test.
- architecture-tech-lead-4 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- architecture-tech-lead-5 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- architecture-tech-lead-6 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.

### pr1-s08 (publication `pr1-s08-disp`, digest `0fd78c15c596c2bf`)

- code-reviewer-1 **accepted**: map no longer overwrites a buffer-local map the user set over a lookout lhs, matching the module contract.
- silent-failure-hunter-1 **dismissed**: An empty buffer is legitimate content (an empty file at that revision), so an emptiness guard would raise on correct input; the reviewer marked the failure path itself as an unverified assumption.
- silent-failure-hunter-2 **accepted**: A failing telescope submodule falls back to vim.ui.select with one warning, keeping the answered-exactly-once contract.
- architecture-tech-lead-1 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- architecture-tech-lead-2 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- architecture-tech-lead-3 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.

### pr1-s09 (publication `pr1-s09-disp`, digest `56d7c47b88d8d682`)

- code-reviewer-1 **accepted**: The two statements go on separate lines with the read-before-leave order kept.
- pr-test-analyzer-1 **accepted**: scripts/loom-test.ts main gets tests against a stub nvim: exit passthrough, signal mapping and the empty report.
- pr-test-analyzer-2 **accepted**: fetch-test-deps.sh gets tests for its lock validation errors.
- type-design-analyzer-1 **accepted**: SubmitViewModel.events is typed non-empty.
- type-design-analyzer-2 **accepted**: Same root as s03 silent-failure-hunter-1: the missing PR node id is refused locally.
- type-design-analyzer-3 **accepted**: Dropped becomes an item/section union and the log formatting follows it.
- architecture-tech-lead-1 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- architecture-tech-lead-2 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- architecture-tech-lead-3 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- code-simplifier-1 **accepted**: One shared id helper replaces rev_id and new_id.
- code-simplifier-2 **accepted**: One shared prefix-unmap helper replaces the two unmap_earlier copies.
- code-simplifier-3 **accepted**: Same as code-reviewer-1.

### pr1-s10 (publication `pr1-s10-disp`, digest `a9cf5780d11d5478`)

- pr-test-analyzer-1 **accepted**: Specs cover blame on an uncached commit while GitHub fails and blame on an uncommitted line.
- pr-test-analyzer-2 **accepted**: Specs cover catch-up validation and negative paths.
- pr-test-analyzer-3 **accepted**: Specs cover an auth failure and a malformed index body.
- architecture-tech-lead-1 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-1 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-2 **accepted**: A shared wait_marks in overlay_world replaces the copies.
- code-simplifier-3 **accepted**: moved_mark uses one has_arrow predicate.
- code-simplifier-4 **accepted**: One commit-PR answer builder in review_world, with the __typename drift resolved.
- code-simplifier-5 **accepted**: browse_handler uses the shared after_this_testcase helper.
- code-simplifier-6 **accepted**: drawn accepts a constant offset.

### pr1-s11 (publication `pr1-s11-disp`, digest `9ed38cbadeb4543a`)

- silent-failure-hunter-1 **accepted**: files_under records an unreadable file as a sentinel so confinement cannot pass vacuously.
- pr-test-analyzer-1 **accepted**: The stored-record retry_after line is asserted exactly; the no-record variant is its own case.
- pr-test-analyzer-2 **accepted**: Boundary specs for ]f, [f and ]u.
- pr-test-analyzer-3 **accepted**: g? is checked in a catch-up review for D.
- pr-test-analyzer-4 **accepted**: The read-only directory case is pending when the directory stays writable (root).
- architecture-tech-lead-1 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- architecture-tech-lead-2 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- architecture-tech-lead-3 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-1 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-2 **accepted**: File-local submit_review and reply_in_thread helpers.
- code-simplifier-3 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.

### pr1-s12 (publication `pr1-s12-disp`, digest `209222df6d17b8d5`)

- pr-test-analyzer-1 **accepted**: The all-false keys case also checks a file pane.
- pr-test-analyzer-2 **accepted**: Non-blocking thresholds scale with the CI wait budget while staying far below the 1 s stand-in delay.
- architecture-tech-lead-1 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- architecture-tech-lead-2 **accepted**: One cw.records reader replaces the two diverged submission-record predicates.
- architecture-tech-lead-3 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-1 **accepted**: record_refreshes uses ow.record_events.
- code-simplifier-2 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-3 **accepted**: Same as architecture-tech-lead-2.

### pr1-s13 (publication `pr1-s13-disp`, digest `a4f5699fa0cd56bb`)

- pr-test-analyzer-1 **accepted**: Specs cover :Review since and default-branch :Review with no stored last-look point.
- pr-test-analyzer-2 **accepted**: A spec covers :Review pick when the index read fails.
- architecture-tech-lead-1 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- architecture-tech-lead-2 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- architecture-tech-lead-3 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-1 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-2 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-3 **accepted**: review_world exports iso and the local copies use it.

### pr1-s14 (publication `pr1-s14-disp`, digest `e4d1247ff5a0c116`)

- architecture-tech-lead-1 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- architecture-tech-lead-2 **deferred**: The header test guards the documented -- placement; turning placement into op data belongs with the gitcmd op-registry deepening tracked in peterstorm/lookout.nvim#2.
- architecture-tech-lead-3 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-1 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-2 **accepted**: The require is hoisted once.

### pr1-s15 (publication `pr1-s15-disp`, digest `e2edf9c5f85162a5`)

- code-reviewer-1 **accepted**: The purity scan covers vim.fs and the other I/O-capable fields.
- architecture-tech-lead-1 **accepted**: The purity scan becomes an allowlist of pure vim helpers, so it fails closed.
- architecture-tech-lead-2 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-1 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-2 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-3 **accepted**: The forged keys join the existing table.
- code-simplifier-4 **accepted**: The case moves into the table, and a real absent-at case is added.
- code-simplifier-5 **accepted**: long_open is evaluated once.

### pr1-s16 (publication `pr1-s16-disp`, digest `338fdb9efd2e8bbe`)

- code-reviewer-1 **accepted**: Reproduced: fails at 300 runs (seed 1), which CI's second-seed run uses. The property is corrected to the invariant apply holds.
- silent-failure-hunter-1 **accepted**: The help_lines properties count checked cases and assert both outcomes occurred.
- pr-test-analyzer-1 **accepted**: The prose-matching test is removed; behaviour tests already pin the contract.
- pr-test-analyzer-2 **accepted**: The states are fixed or seeded, so failures replay.
- architecture-tech-lead-1 **accepted**: One shared clash oracle under tests/support; the copies had already drifted (SAME_KEY).
- architecture-tech-lead-2 **accepted**: Same as pr-test-analyzer-1.
- architecture-tech-lead-3 **accepted**: Same as pr-test-analyzer-2.
- code-simplifier-1 **accepted**: Same as architecture-tech-lead-1.
- code-simplifier-2 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-3 **accepted**: A local all_viewed helper.
- code-simplifier-4 **accepted**: A literal context replaces the stub-rand generator call.

### pr1-s17 (publication `pr1-s17-disp`, digest `abef1082f3085ab5`)

- pr-test-analyzer-1 **accepted**: The dead disjunct is removed.
- pr-test-analyzer-2 **accepted**: Wall-clock upper bounds are loosened or made relative.
- architecture-tech-lead-1 **accepted**: The stale comment is corrected; the golden stays independent of the parser on purpose.
- architecture-tech-lead-2 **accepted**: A with_patched helper owns save, run and restore.
- architecture-tech-lead-3 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-1 **accepted**: Same as pr-test-analyzer-1.
- code-simplifier-2 **accepted**: Same as architecture-tech-lead-1.
- code-simplifier-3 **accepted**: One raises_blaming_caller helper.
- code-simplifier-4 **accepted**: Same as architecture-tech-lead-2.
- code-simplifier-5 **accepted**: after_ms is inlined.
- code-simplifier-6 **accepted**: Same as architecture-tech-lead-2.

### pr1-s18 (publication `pr1-s18-disp`, digest `fbfdde7c3578f1ab`)

- architecture-tech-lead-1 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- architecture-tech-lead-2 **accepted**: One shared checkhealth runner returning lines, parsed per spec.
- architecture-tech-lead-3 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-1 **accepted**: The anchor describe uses relocated().
- code-simplifier-2 **accepted**: from_drift is hoisted and shared.
- code-simplifier-3 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-4 **accepted**: Same as architecture-tech-lead-2.
- code-simplifier-5 **accepted**: The subsumed test is removed.

### pr1-s19 (publication `pr1-s19-disp`, digest `214c0bc17424af55`)

- silent-failure-hunter-1 **accepted**: Each listed file must be present.
- pr-test-analyzer-1 **accepted**: The fetch count is pinned per reader with a sequential case.
- pr-test-analyzer-2 **accepted**: A test asserts every git adapter method builds its argv through gitcmd.
- architecture-tech-lead-1 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-1 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-2 **accepted**: lose_locally takes a ref list and both callers use it.
- code-simplifier-3 **accepted**: common_of is hoisted and used.
- code-simplifier-4 **accepted**: Two pattern lists are built directly.

### pr1-s20 (publication `pr1-s20-disp`, digest `9fa190f0584bdb9c`)

- pr-test-analyzer-1 **accepted**: A positive control pins the modeline detector.
- architecture-tech-lead-1 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- architecture-tech-lead-2 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-1 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-2 **accepted**: The duplicate world and settle copies are removed; the inner KEY is renamed.
- code-simplifier-3 **accepted**: One with_telescope helper.
- code-simplifier-4 **accepted**: close_floats reuses floats().
- code-simplifier-5 **accepted**: HOSTILE_NO_NUL is defined once.
- code-simplifier-6 **accepted**: live_keys, no_tmp and snapshot_whole are defined once.
- code-simplifier-7 **accepted**: The StateOp constructor is renamed.

### pr1-s21 (publication `pr1-s21-disp`, digest `d3165aadeb4b803e`)

- architecture-tech-lead-1 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- architecture-tech-lead-2 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-1 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-2 **accepted**: The test iterates forgeries().
- code-simplifier-3 **accepted**: One expected_event_line helper.
- code-simplifier-4 **accepted**: One other_record helper.
- code-simplifier-5 **accepted**: One notes_by_id helper.
- code-simplifier-6 **accepted**: The inner generator is renamed.

### pr1-s22 (publication `pr1-s22-disp`, digest `946db205ef5a8ed2`)

- silent-failure-hunter-1 **accepted**: Paired with s06 silent-failure-hunter-2: the spec asserts the hunk failure is logged.
- pr-test-analyzer-1 **accepted**: Review specs cover a failed reviewed read/record and a lost CAS.
- pr-test-analyzer-2 **accepted**: A spec covers R whose re-resolve fails.
- architecture-tech-lead-1 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- architecture-tech-lead-2 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- code-simplifier-1 **accepted**: The tests use branch_world().
- code-simplifier-2 **accepted**: The test uses worktree_buf(w).
- code-simplifier-3 **accepted**: One describe_error accessor.
- code-simplifier-4 **accepted**: pr_numbers and calls_prs helpers.
- code-simplifier-5 **accepted**: A two-step path default.
- code-simplifier-6 **accepted**: Named cases replace the false sentinel.
- code-simplifier-7 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.

### pr1-s23 (publication `pr1-s23-disp`, digest `c3af12311f3c3f1f`)

- silent-failure-hunter-1 **accepted**: A run that executes zero testcases with spec files given exits non-zero.
- pr-test-analyzer-1 **accepted**: The debounce specs await a fired signal and scale settles from the wait budget.
- architecture-tech-lead-1 **accepted**: session_spec's delete_ref fake enforces the old-oid compare like git update-ref; the shared fake is in peterstorm/lookout.nvim#3.
- code-simplifier-1 **accepted**: A with_exists helper.
- code-simplifier-2 **accepted**: open_prs_answer and reply_answer helpers.
- code-simplifier-3 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-4 **accepted**: One settle helper.
- code-simplifier-5 **accepted**: A topic_branch fixture helper.
- code-simplifier-6 **accepted**: head moves below the early return.

### pr1-s24 (publication `pr1-s24-disp`, digest `c7af2f3ac54c276b`)

- architecture-tech-lead-1 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- architecture-tech-lead-2 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- architecture-tech-lead-3 **accepted**: The grep test is replaced by the structural dependency scan added for s02.
- code-simplifier-1 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-2 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-3 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-4 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-5 **accepted**: ok_of and failed_of helpers.
- code-simplifier-6 **accepted**: One update helper.
- code-simplifier-7 **accepted**: A basket_items helper.

### pr1-s25 (publication `pr1-s25-disp`, digest `60deee2b5d49325a`)

- pr-test-analyzer-1 **accepted**: A spec covers the malformed LOOKOUT_SLOW_GIT entry.
- pr-test-analyzer-2 **accepted**: The cases drive real cursor moves and insert mode.
- architecture-tech-lead-1 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- architecture-tech-lead-2 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-1 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-2 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-3 **accepted**: bin/gh uses the exported reader.

### pr1-s26 (publication `pr1-s26-disp`, digest `76212ed46d1dcdaf`)

- silent-failure-hunter-1 **accepted**: close_reviews rethrows a failed close.
- silent-failure-hunter-2 **accepted**: Failed buffer deletes join close_errors.
- pr-test-analyzer-1 **accepted**: The assertion requires the quoted code line.
- architecture-tech-lead-1 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- architecture-tech-lead-2 **accepted**: The local float helpers give way to rw.float_with.
- architecture-tech-lead-3 **accepted**: Registration asserts the runner hook and orders repo.check after cleanup's restart.
- architecture-tech-lead-4 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- architecture-tech-lead-5 **deferred**: Sound, but it changes a module interface or moves logic across the core/shell seam, which needs a deepen design pass of its own. Tracked in peterstorm/lookout.nvim#2.
- code-simplifier-1 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-2 **deferred**: Sound, and part of one suite-wide move of duplicated helpers into tests/support that touches about 40 specs at once. Tracked in peterstorm/lookout.nvim#3.
- code-simplifier-3 **accepted**: Same as architecture-tech-lead-2.
- code-simplifier-4 **accepted**: merged_142 is hoisted and reused.
- code-simplifier-5 **accepted**: close_pr and removed are hoisted and used.

## Validation

- Run each touched spec with `nvim -l tests/run.lua <spec>`.
- Run the whole suite with `bun scripts/loom-test.ts --all` (default seed).
- Run the second seed with `LOOKOUT_SEED=1 LOOKOUT_PROPERTY_RUNS=300 nvim -l tests/run.lua --all`, which reproduces the CI second-seed failure.
- Run `nvim -l tests/run.lua --all` on Neovim v0.10.4 (local tarball) for CI fix 1.
- Push, then confirm that PR #1's CI is green on all four configurations.

## Registered remediation

One `remediation` run against `pr1-s01` declares `defectFamily: {"kind":"not-required"}`. Its `supportPaths` name every touched path outside s01's frozen scope (this plan included), because the fixes cross the slice boundaries. Declared and observed are kept apart: the engine's own run of the completion suite and its installation receipt are the evidence. This plan is not.

## Implementation outcome

**Groups.** Seven implementation groups ran, A–F plus G for integration, followed by a distill pass in apply mode. All 141 accepted advisories are fixed. s06 silent-failure-hunter-3 was first accepted, then found unreachable and moved to dismissed; it is counted under Dismissed (5), not under the 141.

**Fixes beyond the advisories, all found during validation:**
- **Neovim 0.10.4 compatibility in production code** (NFR-024):
  - `vim.fs.abspath`, `vim.fs.relpath` and `isabsolutepath()` are missing on 0.10; the new `shell/paths.lua` replaces them.
  - 0.10's `vim.system` drops unread output (neovim#30846), so `shell/process.lua` now spawns over `vim.uv.spawn` and answers after exit and EOF.
  - `tab.is_open` now handles a tab that is still valid inside its own `TabClosed`.
- **Test dependencies:** telescope is pinned to v0.2.2, the newest release that supports 0.10.4 (ADR-0003).
- **Test harness:**
  - `tests/support/system.lua` drains process output.
  - The git shim's signal races are fixed.
  - `world.git_calls` only reads whole lines.
  - Temp paths are canonicalised (`TMPDIR` is resolved, and `repo.canonical_dir`), which fixes the macOS failures.
  - The runner gains `_G.pending` and fails a run that executes zero testcases.
- **`:Review pick` product bug:** when the index failed to load, `pick` reported it as "no open PRs". It now refreshes, and reports the Session's failure line if the refresh fails too.
- **Review drift reads:** reads are now tracked in flight by drift key. One R no longer reads the same drift twice, so the object_refetch and background_notice rows are pinned exactly.
- **`shell/optional_plugin.use`:** the distill pass found that an answer given before `with` raises was followed by a second answer from `fallback`. Now `answer` is called at most once per use.

**Product decisions surfaced, not changed:**
- A catch-up with nothing new opens an empty-range tab.
- Blame while GitHub fails shows one ERROR line and no fallback card. This matches NFR-022.

**Local validation:**
- `nvim -l tests/run.lua --all` (0.13-nightly): 3749 passed, 0 failed, 0 pending.
- `LOOKOUT_SEED=1 LOOKOUT_PROPERTY_RUNS=300`, run by Group G: 3749 passed, 0 failed.
- Neovim v0.10.4 `--all`, run by Group G: 3748 passed, 0 failed, 1 pending (the paths property, which has no built-in oracle before 0.11).
- `bun test scripts/`: 36 pass.
