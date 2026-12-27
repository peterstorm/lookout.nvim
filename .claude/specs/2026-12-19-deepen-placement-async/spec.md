# Feature: Deepen placement and async flows (lookout.nvim refactor)

**Spec ID:** 2026-12-19-deepen-placement-async
**Created:** 2026-12-19
**Status:** Draft
**Owner:** Peter Storm

> **Provenance.** No brainstorm document exists for this run. Loom ran with `--skip-brainstorm`
> because a deepen session with the user had already settled the approach. This spec draws on three
> sources: the task text (three waves), the vocabulary in `CONTEXT.md` at the repository root, and
> the user's answers. Those answers came from the deepen session (placement ownership, the combined
> warning, the two flow kinds) and from the specify interview, which the orchestrator relayed
> (priorities, delivery, gate bar, the behaviour rule). Where the user did not rule, the spec relies on
> the v1 spec (`.claude/specs/2026-12-11-lookout-nvim/spec.md`) and the ADRs and cites them. A
> clarification marker covers what is still open. No answer is guessed.

## Summary

lookout's v1 works, but several of its rules sit in the wrong place, and each costs something.

- Pure decisions are buried in the code that runs git, gh and the editor. These include parsing tool output, classifying GitHub's answers, merging stored files, building relay items, choosing threads and attributing blame. They can only be tested through processes and buffers.
- Placing a stored draft or note on the loaded content has two owners (the panel side and the comments side). Each reads the same item drift separately, warns about it separately, and the notes rules depend on the drafts rules.
- Every asynchronous flow guards against stale work by hand.
- The submission's replace decision is spread across probes of the state machine.

This refactor serves the maintainers and reviewers of lookout. Each rule gets exactly one owner, and the async guard is built into the kind of flow. For users, the plugin behaves exactly as before, except for one change: a combined, clearer warning when an item drift cannot be read.

---

## User Scenarios

### US1: [P1] Pure rules are checkable without processes or an editor (W1)

**As a** lookout maintainer
**I want to** have every rule that decides something from text or data (parsing git and gh output, classifying a GitHub mutation's outcome, parsing and merging stored review files, building relay items, choosing threads, classifying the target, attributing blame, selecting worktree files) live in the functional core
**So that** each rule is tested with plain inputs, quickly and by property, and the code at the edge only runs effects

**Why this priority:** The user ranked it P1. Waves 2 and 3 build on the pure rules this wave extracts.

**Acceptance Scenarios:**
- AS-001: Given the git output parsing rules, When their tests run, Then every case is fed as a plain string and no git process, buffer or temporary repository is started
- AS-002: Given a GitHub mutation's answer, When its outcome is classified (mutation ending, rejection with reason, posted review, posted comment, transient failure), Then the classification is a pure decision tested from plain answers, and every classification gives the same result as before the move for the same answer
- AS-003: Given two sessions' versions of a stored review file, When they are merged, Then the parse and the item-by-item merge (including which version wins) are pure decisions, and the merged result is byte-identical to the result before the move (NFR-023 of the v1 spec still holds)
- AS-004: Given a rule that moved, When its tests are counted, Then its old tests at the edge were replaced by tests on the pure rule, not kept alongside them ("replace, don't layer")
- AS-005: Given the whole suite after W1, When it runs, Then every user-visible behaviour (messages, signs, panel lines, keys, stored-file bytes) is the same as before W1

### US2: [P1] One placement rule for drafts and notes (W1)

**As a** lookout maintainer
**I want to** have a single pure placement rule decide where any stored draft or note stands on the loaded content: anchored, drifted or outdated. This covers notes on the working tree too
**So that** drafts and notes cannot be placed differently by accident, and the notes rules no longer depend on the drafts rules

**Why this priority:** The user ranked it P1. Wave 2's Placements is built on it.

**Acceptance Scenarios:**
- AS-006: Given a line draft and a line note with the same anchor and the same item drift, When each is placed, Then both get the same placement
- AS-007: Given an anchor whose lines moved but are unchanged in the loaded content, When it is placed, Then its placement is drifted onto the new lines. Given any anchored line changed or deleted, Then it is outdated and never placed on different code (FR-053 of the v1 spec)
- AS-008: Given an item drift that could not be read, When a line draft or note is placed through it, Then it is outdated. A file-level draft is unaffected
- AS-009: Given a note written on the working tree of a branch review, When the working tree changes, Then the note follows its code or becomes outdated by the same rule as drafts (FR-064 of the v1 spec), and is listed as moved when it has moved since the tab first saw it, exactly as before

### US3: [P1] One line-change primitive for hunks (W1)

**As a** lookout maintainer
**I want to** have every place that rebuilds hunks from a drift take them from one definition of a drift's changes
**So that** the three separate hunk-rebuilding loops (branch review hunks, the inline view, the overlay) cannot drift apart, and the drift stays the single line-translation primitive (ADR-0006)

**Why this priority:** The user ranked it P1.

**Acceptance Scenarios:**
- AS-010: Given any pair of old and new lines, When hunks are derived from them, Then the hunks are identical to those the three former loops produced. A property over generated line pairs checks this
- AS-011: Given a drift, When its changes are read, Then translating any unchanged line through the drift agrees with the changes it reports (a property)
- AS-012: Given the branch review, the inline diff view and the overlay after W1, When each draws a file, Then its hunks, signs and highlights are the same as before W1

### US4: [P1] The vocabulary matches the domain: Item drift (W1)

**As a** lookout maintainer
**I want to** have the concept that tells placement whether a stored item's content is the loaded content, drifted from it, or unreadable carry the name Item drift
**So that** code, tests and docs speak the language of `CONTEXT.md`, and a name that says "draft" stops being used for notes

**Why this priority:** The user ranked it P1.

**Acceptance Scenarios:**
- AS-013: Given the codebase, tests and docs after W1, When they are searched for the old name DraftDrift, Then no occurrence is found outside historical ADR text, change logs and the _Avoid_ list of the Item drift entry in CONTEXT.md, which names it as the retired term
- AS-014: Given the type checker run in CI (`scripts/typecheck.lua`), When it checks the code after the rename, Then it reports no new diagnostics

### US5: [P1] A review tab reads each item drift once and warns once (W2)

**As a** reviewer whose drafts or notes were written before a push or on an older commit
**I want** my review tab to read how each file changed only once, place all my drafts and notes from that, and tell me once, in one line, which of my items became outdated when that change could not be read
**So that** the panel, the signs and the note copy always agree, the tab does half the git reads, and I get one clear warning per file instead of a separate one for drafts and one for notes

**Why this priority:** The user ranked it P1. It is the one user-visible change in this run.

**Acceptance Scenarios:**
- AS-015: Given a tab whose loaded span has 3 drafts and 2 notes written at commit C on path P (same side), When the tab places them for the panel, the signs and the note copy, Then how P changed from C to the loaded content is read exactly once for that span, and all three consumers agree on every placement
- AS-016: Given two placements that ask for the same item drift while its read is still running, When the read answers, Then both get that one answer and no second read starts
- AS-017: Given the item drift of `src/auth.lua` at commit `1a2b3c4…` cannot be read, and 2 drafts and 1 note were written there, When the tab places them, Then all 3 line items are outdated and exactly one warning appears: `lookout: 2 drafts and 1 note on src/auth.lua written at 1a2b3c4 are outdated, as how that file changed since could not be read (<why>); R reads it again`
- AS-018: Given that warning has been shown, When the tab places items again within the same loaded span (another sign refresh or panel redraw), Then no second warning appears for that file and commit, and nothing is read again
- AS-019: Given an unreadable item drift, When the user presses R or Neovim regains focus, Then that item drift is read again. If it reads, the items are placed by it. If it fails again, the one warning is shown again
- AS-020: Given the tab loads the whole target's span again (R reloads the PR), When items are placed, Then every item drift for the new span is read afresh. Narrowing to a commit or widening back changes only the view: placement stays on the whole target's span and no item drift is read, as in v1
- AS-021: Given an item drift read that answers after its tab was closed or reloaded, When the answer arrives, Then nothing is drawn and no warning is shown (NFR-006 of the v1 spec, stale-work matrix)
- AS-022: Given two different files at the same commit and one of them is unreadable, When the tab places items, Then only the unreadable file's items are outdated and exactly one warning names that file

### US6: [P1] Stale work is dropped by kind of flow, and effects always finish (W3)

**As a** lookout maintainer
**I want to** declare each asynchronous flow as either a view flow, which ends silently at the first answer arriving after its tab or buffer moved on, or an effect flow, which runs to the end whatever the tab does, with an error handler required for both
**So that** no flow can forget the stale guard, no effect that must finish (the review document's save queue) can be cut off half done, and no defect inside a flow can vanish

**Why this priority:** The user ranked it P1. ADR-0002 accepts that correctness depends on discipline. This removes that reliance.

**Acceptance Scenarios:**
- AS-023: Given a view flow for a tab or buffer, When an awaited answer arrives after the tab or buffer moved on (left, re-entered, closed or reloaded), Then the flow ends at that await without drawing, notifying or signalling, and with no hand-written staleness check in the flow
- AS-024: Given a view flow whose tab is still current, When its awaited answers arrive, Then it resumes once per answer and draws exactly as before
- AS-025: Given a save that the review document's save queue holds, When the tab closes before the save answers, Then the save still completes and the edit is stored (ADR-0024)
- AS-026: Given a submission that has claimed its record, When its tab closes while the post is in flight, Then the submission flow ends at its next await as in v1 (FR-034). The gh post that is already running still completes, the record stays live, nothing is said, no stored file changes beyond v1's, the next `s` reconciles the record, and exactly-once holds (FR-042)
- AS-027: Given code that starts a flow without an error handler, When the gate runs, Then that code is rejected (a check in the suite fails)
- AS-028: Given a defect raised inside a flow, When it is raised, Then it reaches the flow's error handler with its traceback and is surfaced as before (ADR-0002's error surfacing), and no port callback is left unanswered
- AS-029: Given every row of the stale-work matrix, When it runs after W3, Then every row passes unchanged, and so does every control row

### US7: [P1] The replace decision is one pure decision (W3)

**As a** lookout maintainer
**I want to** have the decision of what to do with an unmatched submission past its settle window be one pure decision, whose answer is replace (with the new record and plan), unofferable or unplaceable (with the error), and have the submission state machine's unmatched step return the next action
**So that** the orchestrator stops probing the state machine to learn what happened, the exactly-once argument stays easy to audit, and ADR-0005 describes the code accurately

**Why this priority:** The user ranked it P1.

**Acceptance Scenarios:**
- AS-030: Given an unmatched submission whose query started at or after its settle window ended, and a target that still offers the old event, When the decision is taken, Then it is replace, carrying a record and plan identical to those the current flow builds for the same inputs
- AS-031: Given the target no longer offers the old event (for example, an Approve on a PR merged since), When the decision is taken, Then it is unofferable, one warning line is shown, the record is settled rejected, nothing posts and every draft stays pending (ADR-0005, unchanged)
- AS-032: Given the drafts' placeability cannot be determined, When the decision is taken, Then it is unplaceable carrying that error, the reconcile fails, and the error is reported exactly as today
- AS-033: Given an unmatched step before the settle window ends, When the machine takes it, Then the next action it returns is "wait", the user sees the same pending message as today, and nothing is sent
- AS-034: Given generated sequences of (state, event) pairs, When the machine runs them, Then no undeclared transition is accepted and at most one send follows each won claim (property, as in ADR-0005)

### US8: [P1] Each wave lands on its own as a coherent, green tree

**As** the user who owns lookout
**I want** each wave to be gated on its own and delivered in a PR stacked on PR #1
**So that** stopping after any wave leaves a working, fully tested plugin

**Why this priority:** The user's delivery ruling.

**Acceptance Scenarios:**
- AS-035: Given the last commit of W1, W2 or W3, When the full suite runs with the long wait (5,000 ms) at the default seed, and again at a second seed with 300 property cases, Then both runs report zero failures
- AS-036: Given the PR, When CI runs, Then all 4 configurations of the supported matrix (NFR-024 of the v1 spec) pass before merge
- AS-037: Given any single test failure in a gate run, When the wave is assessed, Then the wave is not done. No failure is tolerated as a flake

---

## Functional Requirements

### Core Requirements

#### Behaviour preserved

- FR-001: System MUST keep every user-visible behaviour identical to v1 (PR #1 head), with the single exception in FR-021. This covers every message text, sign, panel line, key and highlight, and every byte of every stored file
- FR-002: System MUST keep every acceptance scenario and requirement of the v1 spec satisfied after each wave
- FR-003: System MUST continue to meet the v1 latency targets (NFR-002, NFR-005 of the v1 spec) after each wave

#### W1: pure rules in the functional core

- FR-004: The rules that parse git output MUST be pure and testable from plain strings, with no process started
- FR-005: The rules that classify a GitHub mutation's outcome MUST be pure. The outcomes are: how the mutation ended, a rejection and its reason, a posted review, a posted comment, and a transient failure
- FR-006: The rules that parse a stored review file and merge concurrent versions of it item by item (including which version wins) MUST be pure
- FR-007: The rules that build an agent-bound relay item (its diff, its hunk span and its unified text), choose which threads are shown, find the thread at a line and the selected thread, and classify the target (whether it is a PR, the commits of each side, the diff's identity) MUST be pure
- FR-008: The rule that attributes a blame line to a foreign commit MUST be pure. The rule that selects a worktree's files for review MUST be pure. Resolving a real filesystem path MUST stay at the editor-integration boundary
- FR-009: Every rule moved in W1 MUST have its edge tests replaced by tests on the pure rule. A rule MUST NOT be tested both ways ("replace, don't layer"). The coverage of each moved rule MUST NOT shrink
- FR-010: One pure placement rule MUST place every stored line draft and line note, including notes on the working tree, from its anchor and its item drift. The rules for notes MUST NOT depend on the rules for drafts
- FR-011: A drift MUST expose its line changes, and every derivation of hunks from two versions of lines MUST go through that one definition. The three existing hunk-rebuilding loops MUST be removed
- FR-012: The concept formerly named DraftDrift MUST be named Item drift throughout code, tests and current docs

#### W2: one Placements per review tab

- FR-020: Each review tab MUST have exactly one Placements. It is created when the tab opens, and the panel, the signs and the note copy all read placements from it
- FR-021: When an item drift cannot be read, System MUST show exactly one warning per file and commit for the loaded span. The warning names the counts of drafts and notes affected, the path, the 7-character commit, the reason, and that R reads it again, in the form `lookout: 2 drafts and 1 note on <path> written at <sha7> are outdated, as how that file changed since could not be read (<why>); R reads it again`. This one warning replaces the two separate warnings for drafts and for notes. The warning names only the kinds affected: a kind with a count of 0 is left out, and a count of 1 takes the singular noun. Examples: `1 draft on src/a.lua …`, `3 notes on …`, `1 draft and 2 notes on …`. When both kinds appear, drafts come first, joined by `and`. The verb follows the same singular/plural rule: `is outdated` when the warning names exactly one item (`1 draft` or `1 note` alone), otherwise `are outdated`. The rest of the line is unchanged
- FR-022: Placements MUST read each item drift (per side, commit and path) at most once per loaded span. Concurrent requests for the same item drift MUST share one read
- FR-023: An unreadable item drift MUST make every line draft and line note that depends on it outdated, and MUST stay unreadable for the loaded span until R or Neovim regaining focus asks for it to be read again. A newly loaded span MUST start with no item drifts read
- FR-024: Placements MUST place LEFT-side drafts against the base of the span the tab loaded, as the panel does in v1. Where that base differs from the PR's merge base (a review narrowed to one commit, or an interdiff span), what the user sees does not change. The panel already uses the span base. v1's Comments placement against the merge base only fed the signs, and signs are drawn for RIGHT threads and drafts only (`core/threads.lua`, `head_lines` and `M.signs`), so it never drew a LEFT draft. Its one visible trace was its own "drafts on … are outdated" warning, which FR-021 replaces. FR-001 therefore holds. This rule covers only where stored drafts stand on the loaded content. Submission positioning (the lines GitHub can comment on and a LEFT comment's file lines, both from the merge base GitHub diffs against) MUST NOT change
- FR-025: Placements MUST place notes written on the working tree of a branch review by the same rule as other items (FR-010), keeping v1's moved/outdated behaviour (FR-064 of the v1 spec)
- FR-026: No warning, sign or panel update from Placements MUST reach a tab that has closed or loaded another span (NFR-006 of the v1 spec)
- FR-027: The help documentation and the user-facing message catalogue MUST describe the combined warning, and the tests that pin every user-facing message MUST cover it

#### W3: flow kinds and the replace decision

- FR-030: Every asynchronous flow MUST be declared as a view flow or an effect flow, and MUST be given an error handler. Starting a flow without one MUST be impossible
- FR-031: A view flow MUST end silently at the first await whose answer arrives after its tab or buffer moved on. No view flow may check staleness by hand
- FR-032: An effect flow MUST run to its end whatever happens to the tab or buffer that started it. Among the work a tab or buffer starts, the effect flows are exactly the work that must finish in v1: the review document's save queue. The submission is not an effect flow (FR-034). Flows that no tab or buffer starts and that answer a caller are effect flows too: the git and gh runs (`shell/git`, `shell/gh`), the Session's refresh, the ObjectStore, the HunkCache, Checkouts, Targets and Reviewed. They have no tab or buffer to go stale against, and each MUST answer its caller even when a defect is raised inside it (NFR-021). Staleness for their answers stays with the view flow that awaits them (FR-031)
- FR-033: A new decision record MUST supersede ADR-0002's staleness convention and describe the two flow kinds and the required error handler. ADR-0002 MUST be marked as superseded on that point
- FR-034: When a submission's tab closes, the submission MUST behave as in v1. Its flow ends at its next await, including after the claim was won. A gh post already started still runs to completion (stale work is dropped, not cancelled: OOS-006). The record stays live and is reconciled by the next `s`, nothing is said, and no stored file changes beyond v1's. The submission is therefore not an effect flow (FR-032), and closed tabs keep refusing new store calls (ADR-0024)
- FR-035: The decision for an unmatched submission past its settle window MUST be one pure decision. It answers replace (with the new record and plan), unofferable, or unplaceable (with the error), from the target, the old record, the drafts, their placeability and the reviewer's identity
- FR-036: The submission state machine's unmatched step MUST return the next action (wait or replace). The orchestrator MUST NOT probe the machine with trial transitions to learn the outcome
- FR-037: ADR-0005's text MUST be corrected to describe the orchestrator and the replace decision as they are after W3

### Data Requirements

- FR-040: The stored review document's format and content MUST NOT change. Every stored file written for the same sequence of user actions MUST be byte-identical to v1's
- FR-041: Placements and item drifts MUST NOT be stored. They are computed per loaded span and discarded with the span or the tab (AD-6, `CONTEXT.md`)
- FR-042: Exactly-once submission (ADR-0005, NFR-021 of the v1 spec) MUST hold after W3: no review is posted twice and no draft is lost

### Integration Requirements

- FR-050: The relay bridge MUST send the same items as v1 for the same input (FR-151, FR-152 of the v1 spec), except where v1 named the wrong file or commit (2026-12-26: a private checkout's file, an unsaved buffer, a base side's commit). Relay itself MUST NOT change
- FR-051: The fugitive integration MUST behave as in v1 (FR-154 of the v1 spec), with and without fugitive loaded
- FR-052: The plugin MUST still reach git and GitHub only through the same tools as v1. The only intended change in tool traffic is fewer item drift reads (FR-022)

---

## Non-Functional Requirements

### Performance

- NFR-001: For any loaded span, the git reads used to place items MUST be at most 1 per (side, commit, path). For a span with both panel and signs placing the same items, that is at most half of v1's count
- NFR-002: The v1 latency targets MUST still be met at p95 on the v1 benchmark: buffer entry 50 ms cached and 300 ms on a hunk cache miss, edit remap 30 ms, tab panel 500 ms, first file diff 1 s, index refresh 2 s
- NFR-003: Each gate run's full-suite wall time MUST be no more than 110% of the same run (same wait, seed and property case count) at commit add7b10, measured on the same machine. The number of tests may grow or shrink freely

### Security

- NFR-010: The refactor MUST NOT widen what lookout writes. It writes only its private references, private state and private checkouts (FR-070, NFR-011 of the v1 spec)
- NFR-011: Text shown in the combined warning MUST be sanitized to a single line, as path text in v1 warnings is

### Reliability

- NFR-020: No user edit may be lost because a tab closed while a save was queued or in flight
- NFR-021: No async answer may be drawn into a tab or buffer that moved on (NFR-006 of the v1 spec). Every flow ends in a result, a silent stale exit, or a surfaced error. None may hang (NFR-022 of the v1 spec)
- NFR-022: Each wave MUST leave the tree releasable on its own. Stopping after W1 or W2 MUST NOT leave half-moved rules, dead modules or duplicated owners

---

## Success Criteria

- SC-001: At the end of each of W1, W2 and W3, the full suite reports 0 failures in 2 runs: wait 5,000 ms at the default seed, and wait 5,000 ms at a second seed with 300 property cases. That makes 6 of 6 runs green across the three waves
- SC-002: CI passes on 4 of 4 configurations (Linux stable, Linux nightly, macOS stable, and the 0.10 floor, per the v1 matrix) before merge
- SC-003: 0 tolerated flakes: a single failed run fails the gate
- SC-004: The tests that pin every user-facing message differ from v1 in exactly the rows for the combined warning. Every other message is byte-identical
- SC-005: For every scenario in the store and stale-work matrices, the stored files are byte-identical to v1's
- SC-006: Item drift reads per loaded span count at most 1 per (side, commit, path), measured on the shared fake object store in the new Placements tests. The count for a span where the panel and signs place the same items is at most 50% of v1's
- SC-007: 0 occurrences of the name DraftDrift in code, tests and current docs, except the _Avoid_ list of the Item drift entry in CONTEXT.md, which names it as the retired term
- SC-008: 0 flows started without an error handler, and 0 hand-written staleness checks after awaits in orchestrators, enforced by a check in the suite
- SC-009: 0 tests of moved W1 rules need a git or gh process, a buffer or a temporary repository
- SC-010: 0 trial transitions of the submission state machine in the orchestrator
- SC-011: Every stale-work matrix row and control passes after each wave: 100% of rows
- SC-012: At the end of each wave, both gate runs take no more than 1.10 times their add7b10 baseline's wall time, measured on the same machine (NFR-003). Test count is not a criterion

**Measurement approach:** The gate is the full suite: property tests at a raised case count, golden and matrix tests, and acceptance worlds driven through the production path with a stand-in GitHub CLI and real git in temporary repositories. Placement reads are counted on the shared fake object store. Message identity is checked by the message-pinning matrix. Stored-file identity is checked by the store-writes matrix. Structural rules (error handlers, no hand staleness checks, no trial transitions, no old name) are enforced by the suite's architecture and source-scan checks. Latency uses the v1 latency specs. Suite runtime is timed per gate run and compared with the same run at add7b10 on the same machine. CI runs the 4-configuration matrix.

---

## Out of Scope

- OOS-001: The deepen session's further candidates 4 to 8. They are not part of this run
- OOS-002: Any new user-facing feature, key, command, panel section or setting
- OOS-003: Any change to message wording other than the combined outdated warning (FR-001, FR-021)
- OOS-004: Any change to the stored review document's format or a migration of stored files
- OOS-005: Changes to relay.nvim, fugitive or any optional integration's behaviour
- OOS-006: Stopping processes whose work went stale. Stale work is still dropped, not cancelled (ADR-0002, `CONTEXT.md`)
- OOS-007: Changes to the exactly-once protocol itself: the claim, the settle window, matching, or the timing assumption (ADR-0005)
- OOS-008: Overlay (PR marks on browsed branches) placement. Overlay only takes part through the shared hunk derivation (FR-011)

---

## Open Questions

None. The user answered all four questions on 2026-12-19, asked through the parent session (see `clarifications/log.md`):

1. Combined warning wording for a 0 or 1 count: a kind with 0 items is left out and a count of 1 takes the singular. Resolved in FR-021
2. LEFT-draft placement: the loaded span's base, as the panel does in v1. Resolved in FR-024
3. Submission after its tab closes: keep v1's behaviour. Resolved in FR-034 and FR-032
4. Suite runtime: no more than 10% slower than add7b10. Test count is free. Resolved in NFR-003 and SC-012

---

## Dependencies

- PR #1 (`feat/lookout-v1`): the base this work stacks on. The PR targets that branch
- The v1 spec (`.claude/specs/2026-12-11-lookout-nvim/spec.md`) and its acceptance suite, the behaviour contract FR-001 preserves
- ADR-0002 (async convention, to be superseded), ADR-0005 (exactly-once, text to be corrected), ADR-0006 (drift primitive), ADR-0024 (one ReviewState per tab, the model for handing Placements to Comments), ADR-0026 (stored files parsed at the boundary)
- `CONTEXT.md` (the ubiquitous language: Item drift, Placement, Placements, Outdated, Stale work)
- The CI matrix of 4 configurations (NFR-024 of the v1 spec)

---

## Risks

| Risk | Impact | Mitigation Direction |
|------|--------|---------------------|
| A moved rule changes behaviour subtly (parse edge case, merge winner, hunk boundary) | High | Property tests that compare against the former behaviour before the old code is deleted; byte-identity matrices |
| Making the submission a flow that ends with its tab (FR-034) leaves a claimed record live after the tab closes | Low | Unchanged from v1: the next `s` reconciles it. Keep the stale-work matrix rows for a submission whose tab closes after its claim |
| Placements might move submission positioning onto the span base by mistake, when only the tab's draft placement should use it | Med | FR-024 keeps submission positioning on the merge base. Add a matrix row for a narrowed span with LEFT drafts that checks the panel is unchanged and the posted positions are byte-identical |
| A moved rule or a new test layer slows the gate beyond the budget | Low | NFR-003 and SC-012: time each gate run against add7b10 on the same machine |
| A wave is stopped halfway and leaves two owners of placement or staleness | Med | Gate each wave on its own (US8); remove the old owner in the same wave |
| Timing-dependent tests flake under the doubled gate | Med | Zero tolerance; fix the test's wait rather than retry |

---

## Appendix: Glossary

| Term | Definition |
|------|------------|
| Review document | The one stored record of a review: its drafts, notes, viewed marks, refused replies and submission records |
| Draft | A review comment not yet submitted to GitHub, written at a commit on one side of the diff |
| Note | A local comment on a target that has no PR, never sent to GitHub |
| Anchor | The lines a draft or note was written on, with a snapshot of their code |
| Loaded content | The file contents a review tab shows: the head and base of the span it loaded, or the working tree for a branch review |
| Span | The range of the target a review tab has loaded for placement: the whole target's base and head. Opening the tab and R load a new span; FocusGained reloads only the stored document; narrowing to a commit or widening back changes only the view |
| Drift | How one version of a file's lines became another, as line changes. The single line-translation primitive |
| Item drift | What placing a stored item needs to know: its content is the loaded content, reached the loaded content by a drift, or that drift could not be read. Formerly DraftDrift |
| Placement | Where a stored draft or note stands on the loaded content: anchored, drifted or outdated. Computed, never stored |
| Outdated | A line draft or note whose code is gone from, or rewritten in, the loaded content, or whose item drift could not be read |
| Placements | A review tab's one owner of placement. It reads each item drift at most once per span, places every draft and note, and warns once per file and commit |
| Stale work | An answer that arrives for a buffer or tab that has since moved on, and so must not be drawn |
| View flow | An asynchronous flow bound to its tab or buffer. It ends silently at the first answer that arrives stale. Drawing flows and the submission (FR-034) are view flows |
| Effect flow | An asynchronous flow that must finish. It runs to its end whatever the tab does. Among the work a tab or buffer starts, that is only the review document's save queue. The flows no tab or buffer starts (the git and gh runs, and the shared ports that answer callers: Session, ObjectStore, HunkCache, Checkouts, Targets, Reviewed) are effect flows too (FR-032) |
| Functional core | The pure rules of the plugin: decisions over plain data, with no process, filesystem or editor access |
| Replace decision | The pure decision for an unmatched submission past its settle window: replace, unofferable or unplaceable |
| Wave | One independently gated stage of this refactor: W1 pure core, W2 Placements, W3 flow kinds and the replace decision |
| Gate | The full suite run twice (default seed; second seed with 300 property cases) at a 5,000 ms wait, with zero failures |
| Stale-work matrix | The suite's table of async steps held while a tab or buffer moves on, each with a control, proving stale work is never drawn |

---

## Change Log

| Date | Change | Author |
|------|--------|--------|
| 2026-12-19 | Initial draft from the task text, CONTEXT.md, the deepen session and the relayed interview answers | specify-agent |
| 2026-12-19 | Clarify: the 7 markers (4 distinct questions) are rewritten as deferrals that each name the user ruling that unblocks them and the wave that ruling blocks. The question tool was not available to the clarify agent, so nothing was ruled. See `clarifications/log.md` | clarify-agent |
| 2026-12-19 | Clarify: the four deferrals are resolved with the user's answers, asked through the parent session. Changed FR-021 (wording for a 0 or 1 count), FR-024 (span base; corrects the claim that LEFT-draft signs would move, since signs are RIGHT-only), FR-032 and FR-034 (keep v1's submission behaviour; the save queue is the only effect flow), AS-026, US6, FR-040 and SC-005 (no FR-034 exception), the Glossary flow kinds and Risks. Added NFR-003 and SC-012 (runtime no more than 10% slower than add7b10) | clarify-agent |
| 2026-12-19 | Architecture: AS-020 and the Span glossary entry follow the user's ruling at the architecture interview ("Whole-target span"). Placements places against the whole target's span, which only opening and reloading load; narrowing and widening read no item drift, as in v1 (FR-001, FR-052) | architecture-agent |
| 2026-12-19 | Architecture (plan alignment): FR-032 and the Effect flow glossary entry follow the user's ruling at the architecture interview ("Effect flows" for the flows no tab starts). The save queue stays the only effect flow a tab or buffer starts. The flows no tab or buffer starts (`shell/git`, `shell/gh`, Session, ObjectStore, HunkCache, Checkouts, Targets, Reviewed) are effect flows that always answer their caller | architecture-agent |
| 2026-12-20 | Architecture (plan alignment, fifth pass): AS-013 and SC-007 follow the user's ruling to keep DraftDrift in CONTEXT.md as the retired term on the Item drift entry's _Avoid_ list. That one mention is exempt, and the SC-007 scan excludes CONTEXT.md by design. The rename is otherwise unchanged | architecture-agent |
| 2026-12-26 | PR #5 review and fixes: AS-014 names where the type check runs (CI, against a recorded baseline). AS-020 and the Span glossary entry no longer say FocusGained loads a span: it reloads the stored document. FR-050 excepts the inputs for which v1 named the wrong file or commit | PR #5 remediation |
