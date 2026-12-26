# Clarification Log: 2026-12-19-deepen-placement-async

The spec had 7 `NEEDS CLARIFICATION` markers covering 4 distinct questions. The Open Questions section repeated three of them. All 4 are business (WHAT) questions. The clarify agent had no `AskUserQuestion`, so it first rewrote them as deferrals. The parent session then asked the user through `AskUserQuestion`. The answers below are the user's own selections, relayed verbatim by the coordinator. They are not orchestrator decisions.

Priority (Impact x Uncertainty), highest first: FR-034, FR-024, FR-021, suite budget.

## 2026-12-19: Submission after its tab closes (FR-034)

**Question:** Once a submission has won its claim and its tab closes, should the post and the settle complete? If they do, is the outcome message shown, logged only or dropped?
**Answer (user, via the parent session):** "Keep v1 behaviour". The submission stays a flow that ends when its tab goes. The gh post still runs to completion, and the next `s` reconciles the live record. Effect flows cover only work that must finish today: the review document's save queue. No stored file or message changes.
**Updated:** FR-034, FR-032, AS-026, US6's "So that", FR-040 and SC-005 (the "subject to FR-034" exception is removed), the Glossary (view flows and effect flows are now defined by lifetime, and the submission is a view flow), Risks, Open Question 3
**Rationale:** Preserves FR-001 and FR-040 without exception, and keeps ADR-0024's closed-tab store refusal. Exactly-once (FR-042) holds as in v1 through the next `s` reconcile.

## 2026-12-19: LEFT-draft base (FR-024)

**Question, as shown to the user:** "LEFT-side drafts: the panel places them against the loaded span's base, while Comments places them against the PR merge base but never draws them (signs are RIGHT-only, core/threads.lua:65,88). Should Placements use the loaded span's base?"
**Answer (user, via the parent session):** "Span base, as the panel". This keeps what the user sees today in the panel. The Comments copy that disagreed was never visible, so FR-001 holds.
**Verification:** `lua/lookout/core/threads.lua:65` (`head_lines` keeps `a.side == "RIGHT"`) and `:88` (`M.signs` keeps `p.draft.side == "RIGHT"`) confirm that signs are RIGHT-only. Comments' `placed_drafts` (`orchestrator/comments.lua:627`) has one caller, `draw_signs` (`:665`). Its one visible trace is its own "drafts on … are outdated" warning when the merge-base drift cannot be read, and FR-021 replaces that warning.
**Updated:** FR-024, which also corrects the earlier claim that LEFT-draft signs would move. FR-024 now states that submission positioning (`placeable_of` and `file_lines`, from the merge base GitHub diffs against) MUST NOT change. Risks and Open Question 2 were also updated.

## 2026-12-19: Combined warning wording for a 0 or 1 count (FR-021)

**Question:** How does the combined outdated warning read when one kind has a count of 0, or when a count is 1?
**Answer (user, via the parent session):** "Omit zero, singular for 1". The warning names only the kinds affected and uses the singular for one: `1 draft on src/a.lua …`, `3 notes on …`, `1 draft and 2 notes on …`.
**Derived, not separately asked:** The verb follows the same singular/plural rule: `is outdated` when the line names exactly one item, otherwise `are outdated`. The coordinator said to follow this rule, and it applies the user's "singular for 1". Drafts come before notes, as in both user examples. If the user wants a different verb rule, only FR-021 and its message-pinning rows change.
**Updated:** FR-021, Open Question 1

## 2026-12-19: Suite runtime budget (Open Question 4)

**Question:** Does the full suite's runtime at the 5,000 ms wait have a ceiling after the moves?
**Answer (user, via the parent session):** "No more than 10% slower", measured against add7b10's full pass on the same machine. The test count may grow or shrink freely.
**Interpretation:** Each gate run (default seed; second seed with 300 property cases) is compared with the same configuration run at add7b10.
**Updated:** added NFR-003 and SC-012, plus a line in the Measurement approach, and Open Question 4

## Implicit-ambiguity scan

The P1 scenarios (US1 to US8) were scanned for vague adjectives, undefined terms, missing edge cases, passive voice and unbounded lists. Nothing new was found. The terms used are defined in the glossary and in `CONTEXT.md`, and the thresholds are numeric (NFR-001 to NFR-003, SC-001 to SC-012).
