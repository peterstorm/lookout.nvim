# Plan Alignment Report

**Spec:** .claude/specs/2026-12-11-lookout-nvim/spec.md
**Plan:** .claude/plans/2026-12-11-lookout-nvim.md
**Date:** 2026-12-11

> **Snapshot.** This report is the plan-alignment check as of 2026-12-11. It is not kept current. Its two gaps were closed in the implementation:
> - **OWN-1:** fixed in the tests. `tests/matrix/safe_display_spec.lua` has rows for `object_buf` with fugitive loaded and for `shell/fugitive.lua`'s browse and blame paths, through `setup`, and the plan's "Owned rules" sibling list now names `shell/fugitive.lua`.
> - **OWN-2:** fixed in code. `core/gh_query.lua`'s `graphql` is the one owner of the `gh api graphql --hostname <host> --input -` encoding, `core/gh_mutation.lua` builds every mutation through it, and `tests/core/gh_query_spec.lua` ("OWN-2: the GraphQL encoding has one owner") is the catch-all.

## Summary

2 gaps found. Both are owned-rule declaration gaps (OWN). Every FR, NFR, SC, US and AS id is covered by the plan's design, its phase "Completes" lines and its contract acceptance lists. No FEAS, MODEL, JUDGE or SEAM gaps.

## Gaps

- **OWN-1** — Safe display of text in buffers lookout creates (sanitized, modelines off; owner `shell/safe_buf.lua`): the plan applies the rule at `shell/fugitive.lua` too. That file loads `fugitive://` buffers through `safe_buf.load_named`, with global `modeline` off during the load (Component Design "Safe display"; Phase 8; AD-11). The "Owned rules" table lists the siblings as overlay_view, peek, picker, picker_telescope, log_view, tab, file_pane, object_buf, help_view, thread_view, composer and submit_view. `shell/fugitive.lua` is not among them. Phase 8 patches this in prose ("the fugitive-loaded case joins `safe_display_spec`'s object_buf row"), so the table and the matrix spec's catch-all do not agree with the plan's own File Structure. Fix: add `shell/fugitive.lua` to the sibling list, with its own row in `tests/matrix/safe_display_spec.lua`.
- **OWN-2** — GraphQL call encoding (every `gh api graphql --input -` with one JSON `{query, variables}` body on stdin, never `-F` or `-f`, nothing spliced into the query; AD-8): the plan applies this rule at `core/gh_query.lua` (reads), `core/gh_mutation.lua` (reply, resolve, submit) and `shell/gh.lua` (`--hostname` and dispatch). It names no single owner or shared builder. It has no owned-rule row and no matrix spec. Only per-file argv goldens (`gh_query_spec`, `gh_mutation_spec`) and CT-7/CT-10 encoding cases check it, so a third GraphQL call site could drift without any catch-all failing. Fix: name one owner, for example one argv/stdin builder in `core/gh_query.lua` that `gh_mutation.lua` reuses. Add an "Owned rules" row with siblings and a matrix spec. Its catch-all would assert that `-F`/`-f` and `"graphql"` argv literals appear only in the owner.

## Supporting Documents Checked

- `clarifications/log.md` — 0 recorded discoveries. It holds 11 user decisions and no measured facts about the harness, providers or libraries. Each decision was checked against the plan, and all 11 are honored: scenario priorities (health check P1), item-level merge (AD-4), upstream repository with override (AD-14), review-state retention and clean-checkout removal (FR-106, AD-14), persisted local notes keyed by target (notes, `ReviewKey`), branch review including the working tree (`BranchReview`), closed-PR target (`closed_pr`, `allowed_events`), PR limit with a quiet hidden count (`pick_list`, `hidden_line`), latency targets (AD-16, CT-13 to CT-15), per-kind configurable timeouts (CT-16) and refused reply or resolve (`RefusedReply`, `reply_refused`).

No `feasibility.md`, research notes, probe records or ADR drafts exist in `.claude/specs/2026-12-11-lookout-nvim`, so no FEAS checks were possible beyond the log above.

## Executable-models, judgement and seam checks

- **Models:** LC-1 (submission) and LC-2 (index freshness) are bound to machine files (`core/submit_machine.lua`, `core/index_machine.lua`) with typed reducers. No pipeline is described. Both invariants (INV-1, INV-2) are advisory with a stated reason for `Owner module: none`. Every contract's `**Types file:**` is a new `---@meta` declarations file under `lua/lookout/types/`, or `none` with a reason. Every acceptance list names Requirements that a test can decide.
- **Owned rules:** the plan keeps its owned rules in a table (owner, siblings, matrix spec, catch-all) rather than as `## Invariants` entries. AD-9 records this as a deliberate deviation, because Loom cannot verify Lua owners. It was treated as satisfying ownership, apart from OWN-1 and OWN-2.
- **Judgement repair (JUDGE):** the latency, timeout and non-blocking Requirements are split by AD-16. CT-15 and CT-16 are turned green by Phase 3 (Session, ObjectStore, adapters). CT-13 and CT-2 are turned green by Phase 4 (overlay). CT-14 and CT-5 are turned green by Phase 5 (review). CT-6 and CT-7 are turned green by Phase 6, and CT-10 by Phase 7. Each is green in the phase that builds the constrained code, so there is no JUDGE gap.
- **Production seams (SEAM):** every editor-facing contract (CT-2 to CT-14) declares `setup`, the dispatcher seams it uses (`nvim_exec_autocmds`, `nvim_feedkeys`, `nvim_cmd`) and `wait`, and runs real git and the stand-in `gh` on `PATH`. CT-15 and CT-16 run below `setup`. They use the production constructors (`ports.session_ports`, `Session.for_dir`), and the plan states why. CT-1 is a pure property suite with no route.

## Coverage

| ID | Description | Status |
|----|-------------|--------|
| FR-001 to FR-009 | Overlay marks, outcomes, colors, labels, toggle, exclusion, drafts, refresh triggers, remap (Phase 4, CT-1/2/13) | Covered |
| FR-010 | Open-PR limit, hidden count in health and pick header (Phase 5, CT-2/4/11) | Covered |
| FR-011 | Navigation, peek, picker (Phase 4, CT-3) | Covered |
| FR-012 | Statusline count and staleness (Phase 4, CT-2) | Covered |
| FR-020 to FR-024 | Review targets, `:Review` default and arguments, PR state, pick order (Phase 5/7, CT-4) | Covered |
| FR-030 to FR-040 | Tab isolation, panel, generated files, inline/split, read-only vs real files, viewed, narrow, keys, summary, divergence, worktree (Phase 5/6/7, CT-5) | Covered |
| FR-050 to FR-058 | Threads, reply/resolve refusal, drafts, relocation, submission, permitted events, body placement, exactly once, local notes (Phase 6/7, CT-6/7/9) | Covered |
| FR-060 to FR-064 | Blame to PR, last-look, first catch-up pick, interdiff, branch review (Phase 7, CT-9) | Covered |
| FR-070 to FR-076 | Git write confinement, 13 error kinds, quiet failures, quiet off-switch, refetch once, remappable keys, repository choice (Phase 3/4/5/7, CT-2/4/10/11/15) | Covered |
| FR-100 to FR-107 | Persistence, atomic writes, submission record, PR content cleanup, commit-PR cache, draft snapshot, retention, local notes (Phase 3/5/6/7, CT-8/9/11/15) | Covered |
| FR-150 to FR-155 | gh-only, relay and fugitive integration, no agent comments, health check (Phase 5/7/8, CT-10/11/12) | Covered |
| NFR-001 | Non-blocking (process.run, CT-2/5/6/7/10/16) | Covered |
| NFR-002, NFR-005, SC-009 | Latency budgets (AD-16, CT-13/14/15) | Covered |
| NFR-003, NFR-004, NFR-006 | Single-flight, once per interval, stale work dropped (CT-2) | Covered |
| NFR-010, NFR-011 | No credentials, confined writes (CT-10, git_write_confinement matrix) | Covered |
| NFR-012, NFR-013 | Attributed quotes, impossible Approve/Request (CT-12, CT-7, submit_events matrix) | Covered |
| NFR-020, NFR-023 | Atomic writes, per-item merge (AD-4, CT-8) | Covered |
| NFR-021 | Exactly once (AD-5, CT-7) | Covered |
| NFR-022 | Per-kind configurable timeouts (CT-16, CT-7, CT-10) | Covered |
| NFR-024, SC-010 | Platform and CI matrix (Phase 1 workflow) | Covered |
| SC-001 | Mapping property laws (CT-1) | Covered |
| SC-002 | No user git state changes (runner after-each check, CT-10) | Covered |
| SC-003 | No duplicate reviews or lost drafts (CT-7) | Covered |
| SC-004 | Drafts across restart and worktrees (CT-8) | Covered |
| SC-005 | Body-bound drafts in the review body (CT-7) | Covered |
| SC-006, SC-007 | Single refresh, stale marks and notices (CT-2) | Covered |
| SC-008 | 13 error kinds, one message each (result_spec, CT-10) | Covered |
| SC-011 | Every AS has an automated test; manual checks listed in Verification | Covered |
| US1, AS-001 to AS-010 | Overlay (Phase 4, CT-2) | Covered |
| US2, AS-011 to AS-014 | Navigation, peek, picker (Phase 4/5, CT-3) | Covered |
| US3, AS-015 to AS-020 | Degradation (Phase 4, CT-2) | Covered |
| US4, AS-021 to AS-033 | Review tab (Phase 5/6, CT-4/5) | Covered |
| US5, AS-034 to AS-037 | Checked-out and private worktree review (Phase 5/6, CT-5) | Covered |
| US6, AS-038 to AS-041 | Threads (Phase 6, CT-6) | Covered |
| US7, AS-042 to AS-046 | Drafts (Phase 6, CT-6/8) | Covered |
| US8, AS-047 to AS-052 | Submission (Phase 6/7, CT-7) | Covered |
| US9, AS-053 to AS-055 | Blame to PR (Phase 7, CT-9) | Covered |
| US10, AS-056 to AS-059 | Merged, commit and closed reviews (Phase 7, CT-9) | Covered |
| US11, AS-060 to AS-063 | Catch-up (Phase 7, CT-9) | Covered |
| US12, AS-064 to AS-066 | Interdiff (Phase 7, CT-9) | Covered |
| US13, AS-067 to AS-069 | Branch review (Phase 7, CT-9) | Covered |
| US14, AS-070 to AS-073 | relay (Phase 8, CT-12) | Covered |
| US15, AS-074 to AS-076 | fugitive (Phase 8, CT-12) | Covered |
| US16, AS-077, AS-078 | Health check (Phase 4, CT-11) | Covered |
| OWN-1 | Safe-display siblings omit `shell/fugitive.lua` | Gap |
| OWN-2 | GraphQL encoding rule applied in gh_query, gh_mutation and gh.lua with no owner | Gap |
