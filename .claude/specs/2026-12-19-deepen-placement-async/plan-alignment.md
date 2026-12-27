# Plan Alignment Report

**Spec:** .claude/specs/2026-12-19-deepen-placement-async/spec.md
**Plan:** .claude/plans/2026-12-19-deepen-placement-async.md
**Date:** 2026-12-21

## Summary

1 gap found.

## Gaps

- **OWN-1** — INV-2, "every line translation goes through drift": the Statement says every translation of a line or a range from one version of a file to another uses `core/drift.lua`. Its `**Sibling entry points:**` list names `core/mapping.lua`, `core/placement.lua`, `orchestrator/placements.lua` and `orchestrator/review.lua` (gF only). The plan's own INV-1 and INV-7 say `orchestrator/comments.lua`'s `on_file` still calls `drift.compute` to translate a note's range, so `comments.lua` applies the rule and is missing from INV-2's siblings. Two other files in the plan's File Structure also compute drifts to translate positions and are not named: `orchestrator/branch_review.lua` (its `on_change` keeps a merge-base read and seen-content cache, and feeds `placement.worktree_relocations`) and `orchestrator/overlay.lua`. The fix is to add each file that applies the rule to INV-2's siblings, with a row in `tests/matrix/drift_translation_spec.lua`. Alternatively, narrow the Statement so it no longer covers them.

Noted, not flagged: all 13 invariants are `advisory` with `**Owner module:** none`, and the stated reason is tooling (Loom's owner verification cannot read Lua), not that no module can own the rule. The plan records this as the user's knowing deviation (2026-12-20, Owned rules decision) and names the real owner in each Statement. It is left to that ruling.

## Supporting Documents Checked

- `clarifications/log.md` — 5 discoveries checked. These are: signs are RIGHT-only (verified at `core/threads.lua:65` and `:88`); Comments' `placed_drafts` has one caller; the submission stays a view flow and the save queue is the only effect flow; the combined-warning wording rule; and the suite-runtime budget. No contradiction with the plan (no FEAS gaps). The plan honors the RIGHT-only fact through INV-6 and FR-024's matrix rows.

## Coverage

| ID | Description | Status |
|----|-------------|--------|
| US1, AS-001 to AS-005, FR-004 to FR-009 | W1 pure rules moved to core, edge tests replaced (AD-2; Phase 1) | Covered |
| US2, AS-006 to AS-009, FR-010, FR-025 | One placement rule, working-tree notes (AD-3; core/placement; Phase 2) | Covered |
| US3, AS-010 to AS-012, FR-011 | drift.changes and hunks.from_lines (AD-4; Phase 1) | Covered |
| US4, AS-013, AS-014, FR-012, SC-007 | ItemDrift rename, scan, type checker at the W1 gate (Phase 2) | Covered |
| US5, AS-015 to AS-022, FR-020 to FR-023, FR-026, FR-027 | Placements and LC-2, CT-1, notice.unreadable_items, docs (AD-1; Phases 3 and 4) | Covered |
| FR-021 | Combined warning wording (0/1/n) | Covered |
| FR-024 | LEFT drafts on span base, positioning unchanged (INV-5, INV-6, left_positions_spec) | Covered |
| US6, AS-023 to AS-029, FR-030 to FR-034, SC-008 | view and effect flows, answering, CT-2 (AD-5; Phases 5 to 7) | Covered |
| US7, AS-030 to AS-034, FR-035 to FR-037, SC-010 | submit.replacement, LC-1 unmatched step, ADR-0005 (AD-6) | Covered |
| US8, AS-035 to AS-037, SC-001, SC-002, SC-003, SC-011, SC-012 | Three manifest checks at every phase gate, CI matrix | Covered |
| FR-001 to FR-003, NFR-002, NFR-003 | Behaviour preserved, latency and wall-time budgets at every gate | Covered |
| FR-040 to FR-042, SC-005 | Byte-identical stored files, Placements not stored, exactly-once | Covered |
| FR-050 to FR-052 | Relay, fugitive and tool traffic unchanged | Covered |
| NFR-001, SC-006 | Item drift reads at most once per key, measured on the fake ObjectStore | Covered |
| NFR-010, NFR-011 | Writes not widened, warning sanitized | Covered |
| NFR-020 to NFR-022 | Save queue is an effect flow, no stale draw, waves releasable | Covered |
| SC-004 | Message-pinning rows differ only for the combined warning | Covered |
| SC-009 | Core-test purity scan (`core_tests_spec.lua`) | Covered |
| OWN-1 | INV-2 sibling list | Gap |

Total requirements checked: 99 (8 US, 37 AS, 34 FR, 8 NFR, 12 SC). Executable-model, SEAM, JUDGE and FEAS checks found no further gaps.
