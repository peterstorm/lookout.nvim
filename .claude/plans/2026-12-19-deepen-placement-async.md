# Plan: Deepen placement and async flows (lookout.nvim refactor)

**Spec:** .claude/specs/2026-12-19-deepen-placement-async/spec.md
**Created:** 2026-12-19

## Summary

A behaviour-preserving refactor of lookout v1, in three user waves stacked as one PR on PR #1 (branch
`refactor/deepen-placement-async`, cut from `feat/lookout-v1` at add7b10). W1 moves every pure rule out of the
shell, wiring and orchestrators into `lua/lookout/core/`, gives placement one pure rule (`core/placement`)
and hunk derivation one primitive (`drift.changes`, `hunks.from_lines`), and renames DraftDrift to ItemDrift.
W2 gives each review tab one `Placements` (`orchestrator/placements.lua`), built by Review and handed to
Comments in the ReviewHandle, which reads each item drift once per span and warns once per file and commit.
W3 replaces hand-written staleness checks with two flow kinds in `async.lua` (`view`, `effect`, error
handler required), and turns the submission's replace into one pure decision with LC-1's unmatched step
returning the next action.

Interview rulings that shape the design (user, 2026-12-19): primary axis **behaviour safety** (every move is
proven equal before the old code goes); W1 moves **all** pure readers, not only the task's list; Placements
places against the **whole target's span** (narrow and widen read nothing, spec AS-020 amended); executable
models: **LC-1** and **a contract for W2** (no contract for W3); the flows not bound to a tab are **effect
flows**; error handlers come as **named handlers in async**; the replace decision is **one function, asked
twice**; approach **A: Placements module + runtime-guarded flows**. After plan alignment (user, 2026-12-20):
the Placements holder is **LC-2**, a pure typed reducer with a machine file and property tests.

**Spec versus task text.** The task text listed the submission's claim, post and settle as an effect flow.
The spec (FR-032, FR-034, from the user's clarify answer) makes the submission a view flow and the review
document's save queue the only tab-started effect flow. This plan follows the spec, and corrects
`CONTEXT.md`'s Stale work mechanics line to match (Phase 2).

**Waves, phases and PR boundaries.** Loom phases are finer than the user's waves, because tasks inside one
phase run in parallel and several modules are touched by more than one step:

| User wave | Loom phases | User gate (SC-001) after |
|---|---|---|
| W1 pure core | Phase 1, Phase 2 | Phase 2 |
| W2 Placements | Phase 3 (CT-1 contract), Phase 4 | Phase 4 |
| W3 flow kinds and replace decision | Phase 5, Phase 6, Phase 7 | Phase 7 |

Each user wave ends on a coherent, green tree (NFR-022): no half-moved rule, no dead module, no second owner.

**Budgets at every phase, not only at user gates.** Every Loom phase gate runs the same three manifest checks
(Verification): both gate runs of the suite, each killed at 1.10 times its add7b10 wall time (NFR-003,
SC-012), and the v1 latency specs at their declared budgets (NFR-002, FR-003). A latency or wall-time
regression therefore fails the phase that introduced it. For example, W3's runtime check fails Phase 5 or
Phase 6, not Phase 7. For the budgets this replaces a W3 contract, which the user declined at the interview:
they are already decided by executable specs, and the manifest runs them at every phase.

**Every scan lands with the code it judges.** A sealed wave cannot be judged later, so no scan waits for
the end of W3:
- SC-010's trial-transition scan lands in Phase 1, with LC-1's change.
- SC-007's rename scan lands in Phase 2, with the rename.
- W3's structural rules (AS-027, FR-031, FR-032, SC-008) are CT-2, a source-scan contract. Phase 5 writes it
  and observes it RED on the unconverted flows, and Phase 6's conversions turn it green. The user's fifth
  alignment ruling allows this contract.
- Phase 7 judges only its own deletion: `async` exports no `run` (FR-030).

---

## Architectural Decisions

### AD-1: Placements, one per review tab, built by Review and handed to Comments

**Choice:** Approach A from the gate. A new `lua/lookout/orchestrator/placements.lua` holds, for one review
tab, the item drifts of the span the tab loaded, places every draft and note through `core/placement`, and
warns once per (path, commit) when an item drift cannot be read. Review builds it when the tab opens (as it
builds the ReviewState through `deps.states`, ADR-0024) and hands it to Comments as
`ReviewHandle.placements`. Review's panel, Comments' signs and the note copy (`y`) all read it; Review's and
Comments' own drift reads, caches and warnings are deleted. Interface: `loaded(span)`, `placed(cb)`,
`forget_unreadable()`.
- The span is the **whole target's span** (`t.full`). `loaded(span)` is called only when that span is
  (re)loaded: opening the tab, R, a FocusGained reload. Narrowing to a commit and widening back change only
  the view and read nothing, exactly as v1 (FR-001, FR-052); spec AS-020 is amended accordingly.
- The span is a closed union, `lookout.PlacementSpan` = `{ kind = "commits", base, head, pr? }` or
  `{ kind = "worktree", base, root }`. A span with neither a head nor a root, or with both, cannot be built,
  and no `need` is stored beside `pr`: Placements derives each read's object need from the span and the item.
  Review builds the value once, with the pure `placement.span_of(review_span, pr)`. It raises on a review span
  that has neither head nor root, which is a defect, so the illegal shape is refused at the one boundary
  where it could enter.
- An item drift is keyed (side, commit, path) and read at most once per span; concurrent requests join the
  read in flight (the pattern `branch_review.base_of` already uses).
- **Lifecycle as an executable machine (LC-2).** Placements' state is one value, `lookout.placements.Holder`:
  `{ kind = "unloaded" }` or `{ kind = "loaded", generation, span, reads, warned }`, with each item-drift key's
  Read `reading`, `read` or `unreadable` (absent: not wanted yet). Its transitions are the pure typed reducer
  `lua/lookout/core/placements_machine.lua`. `orchestrator/placements.lua` imports it, runs it, and performs
  the effect each step names (`next`): start a read, join one, answer waiting `placed` calls, warn. It never
  edits the Holder itself. `load` is the only event that replaces the span: it always yields a fresh
  `loaded` value with the next `generation`, empty `reads` and empty `warned`. A read's answer carries the
  generation it was started for. An answer for an older generation is `stale`: the Holder is unchanged and
  nothing is said, so no answer can land in another span's reads, and no warning can be said for a span the
  tab no longer shows. The warning is also said only while the tab's token is true.
- `placed(cb)` called while `unloaded` waits in `waiting` until the first `loaded(span)`. Comments' first sign
  drawing attaches before Review has read the span, so it places against the span instead of drawing nothing.
- A read that answers after `loaded` replaced its span is not drawn from. Every `placed(cb)` waiting on it is
  answered with a placement over the holder's current `loaded` value (joining that span's reads), so no caller
  ever receives placements of a span the tab no longer shows.
- LEFT-side drafts are placed against `span.base`, as the panel does in v1 (FR-024). For a PR's whole span
  that base is the merge base Comments used, so signs are unchanged; submission positioning (`placeable_of`,
  `file_lines`) is untouched. The FR-024 positioning rows (`tests/matrix/left_positions_spec.lua`, written
  and observed green on the W1 tree in Phase 3) hold this through setup: a narrowed and an interdiff view with
  LEFT drafts keep the panel's lines, and post byte-identical positions read from the merge base.
- **First ranges have one owner, the relocation path, and `placed` writes nothing.** A working-tree note is
  marked moved (↷, FR-064) when its stored range is not the range the tab first saw it at. That memory
  belongs to the code that moves notes. Review's relocation path keeps `t.first_ranges`, as in v1, and
  captures them only at its own points: when the span loads, before every relocation it applies
  (`relocate`), and at every ReviewState fan-out before it draws. Each of v1's capture calls, made inside
  `placements()`, was preceded by one of these points, so the marks are v1's (AS-009). Placements reads the
  memory through a dependency, `PlacementsDeps.first_range(id)`. It passes `first_range(n.id) or n.range` to
  `placement.place_worktree_note`. A note with no captured range has not been moved by this tab, so its
  current range is its first, which is the value v1's capture-then-place computed. No call order across
  Placements' interface matters, the interface keeps its three methods, and BranchReview's seen-content
  cache stays what it is. That cache records file content last seen per working tree and path, for the
  drift, not ranges of notes, so the two are not duplicates.
**Why:** One owner per rule, testable alone on the shared fake ObjectStore (SC-006 measured directly), the same
hand-off shape as the ReviewState (ADR-0024), and the same read-once cache shape as `branch_review`.
**Rejected:**
- B: Review publishes placements through the handle — `review.lua` (about 2,000 lines) would keep the reads,
  cache and warning, placement could be tested only through review worlds, and Comments would depend on a new
  push-event ordering the stale-work matrix would have to re-prove.
- C: pure placement plus an item-drift cache in the ObjectStore — gives the per-Session ObjectStore tab and
  span lifetimes it does not have (ADR-0022, ADR-0023), and only moves the warn-once mutable state.
- Re-reading item drifts on narrow and widen — same placements as v1 but extra git traffic (FR-052).
**ADR:** new `docs/adr/0029-placements-one-per-review-tab.md`.

### AD-2: Pure rules live in the functional core, and their edge tests are replaced

**Choice:** Every rule that decides from text or data moves to `lua/lookout/core/`, including the pure
readers outside the task's list (user ruling): all of `shell/git.lua`'s parsers (`lines_of`, `parse_lines`,
`nul_fields`, `parse_all`, `sha_line`, `parse_paths`, `head_state`, `parse_remotes`, `parse_remote_heads`,
`parse_refs`, `raw_changes`, `parse_log`, `parse_worktrees`, `parse_generated`, `exit_detail`, `on_success`,
`STATUS`, `LOG_FIELDS`, and the error constructors they use) into a new `core/git_parse.lua`; `shell/gh.lua`'s
mutation outcome classification (`mutation_ending`, `rejection`, `posted_review`, `posted_comment`,
`TRANSIENT`, `REVIEW_STATES`, `message_of`, `thread_index`) into `core/gh_mutation.lua`, its `logged_in_as`
and reading helpers (`decode`, `at`, `is_name`, `is_integer`, `clean`) into `core/gh_parse.lua`, and its
`epoch` replaced by `core/time.parse_utc` once a property test shows they agree on every input (else `epoch`
moves into `core/time.lua` beside it); `shell/store.lua`'s `parse_saved` into `core/store_parse.lua`,
`overlay` and `winners` into `core/store_merge.lua` (with the section list as `store_merge.SECTIONS`);
`wiring/integrations.lua`'s `relay_side`, `hunk_span`, `header_side`, `unified`, `relay_diff`, `all_added`,
`holds_at` into `core/relay_item.lua`, `shown_threads`, `thread_at`, `thread_selection` into
`core/threads.lua`, `is_pr`, `side_commits`, `diff_key` into `core/target.lua`; `wiring/history.lua`'s
`foreign_blame` into `core/history.lua`, with `of_repository`'s `vim.uv.fs_realpath` moving to
`shell/fugitive.lua` so the blame pick carries the real git directory; `orchestrator/review.lua`'s
`worktree_files` selection and per-file decision into `core/review.lua`.
Tests follow the rule ("replace, don't layer", FR-009): each moved rule's edge cases become plain-string or
plain-table core tests and the edge spec's copies are deleted; the edge keeps only tests of its effects.
Where the spec asks for "the same result as before the move" (AS-002, AS-003, AS-010), the former code is
kept **only inside the test file** as an oracle and compared by property; production has one copy.
**Why:** Behaviour safety is the primary axis, and these rules can only be tested through processes and
buffers today. An oracle in the test proves equality without keeping two production owners.
**Rejected:**
- Moving exactly the task's list — leaves pure readers at the edge, which US1 forbids.
- Keeping the edge tests beside the new core tests (layering) — FR-009 forbids it, and it would slow the
  suite against NFR-003.
**ADR:** new `docs/adr/0030-pure-rules-in-the-functional-core.md`.

### AD-3: One pure placement rule, and the Item drift

**Choice:** A new `core/placement.lua` is the only placement rule for drafts and notes. It absorbs
`core/anchor.lua` (`capture`, `relocate`; the module is deleted), `drafts.relocation`, `drafts.place`,
`drafts.place_all`, `notes.place`, and the pure half of `orchestrator/branch_review.lua` (`place`,
`relocations`, `placed_range`, `holds`, `find`). `core/notes.lua` no longer requires `core/drafts.lua`.
`lookout.DraftDrift` is renamed `lookout.ItemDrift` and declared in `types/mapping.lua` beside the anchor and
relocation types. The outdated relocation carries why: `{ kind = "outdated", cause = "changed" | "unreadable" }`,
so the combined warning (W2) and `y`'s "could not be placed" count read one value instead of re-deriving it.
**Why:** Drafts and notes cannot be placed differently by accident (AS-006), and the notes rules stop
depending on the drafts rules (FR-010). The cause is the fact both consumers need; encoding it in the type
removes a parallel count.
**Rejected:**
- Keeping `core/anchor.lua` and adding a facade — two modules for one rule.
- A separate "unreadable" placement kind — every consumer that treats outdated alike (panel, signs, to_file)
  would need a new branch.
**ADR:** new `docs/adr/0031-one-placement-rule-and-the-item-drift.md`.

### AD-4: A drift exposes its changes; every hunk derivation goes through them

**Choice:** `drift.changes(d)` answers the drift's changes in order, scars (both counts 0) left out, each
`{ old_before, old_count, new_before, new_count }`. `core/hunks.from_lines(base, head)` builds
`lookout.PrHunk[]` (git `-U0` numbering, with old and new lines) on it. `branch_review`'s `hunks`,
`core/inline.lua`'s `changes` (line 37) and `orchestrator/overlay.lua`'s `changes` (line 242) are deleted and
take their changes from `drift.changes` / `hunks.from_lines`. After W1, `drift.translate_line` is called only
by Review's gF.
**Why:** The three loops rebuild the same thing three ways (AS-010, FR-011); the drift stays the one
line-translation primitive (ADR-0006).
**Rejected:**
- `hunks.from_lines` alone, with inline and overlay keeping their own derivations — two of three loops survive.
**ADR:** amend `docs/adr/0006-drift-line-translation-primitive.md` in place (Decision gains `changes` and
`hunks.from_lines`; Consequences name the deleted loops). No new number.

### AD-5: Two flow kinds, with the stale check inside the runtime and a required error handler

**Choice:** `async.lua` offers exactly two ways to start a flow; `async.run` is removed (Phase 7).
- `async.view(token, fn, on_error)`: bound to a tab's or buffer's `lookout.Token`. Every `await` and `all`
  checks the token when its answer arrives (also for a synchronous answer); a stale answer never resumes the
  flow, which ends silently there. No flow checks staleness by hand (FR-031).
- `async.effect(fn, on_error)`: runs to its end whatever any tab does. The review document's save queue is
  the one tab-started effect flow (FR-032). The flows that belong to no tab and answer a caller (the internal
  flows of `shell/git.lua` and `shell/gh.lua`, Session's refresh, ObjectStore's three, HunkCache, Checkouts'
  queue, `Targets.resolve`, `Reviewed.read`) are effect flows too (user ruling at the interview). The spec's
  FR-032 and its Effect flow glossary entry were amended to match (change log, 2026-12-19). The save queue
  stays the only effect flow a tab or buffer starts, and ADR-0028 records both halves.
- `on_error` is required: `view` and `effect` raise at the call site when it is not a function, so starting a
  flow without one is impossible (FR-030). Named handlers in async (user ruling): `async.surface(msg)`
  re-raises on the next tick (ADR-0002's surfacing). `local answer, on_error = async.answering(cb, op, log)`
  answers a once-wrapper of the caller's `cb` together with its handler. The flow answers its caller only
  through `answer`, and the wrapper and the handler share the one `answered` flag the wrapper owns. On a
  defect the handler logs, answers `local_failed{op, detail = first line}` through the wrapper when `answered`
  is still false, then surfaces. A defect raised after the flow has answered is surfaced once and never
  answers twice. A flow that calls `answer` twice raises at that call, as the port double-answer guard does
  today. A flow may pass its own function instead (Comments' submission ends its LC-1 run first).
- Cleanup that must run when a view flow is dropped (a pinned target, a ReviewState that `open` loaded) is
  declared, not hand-checked: `async.await(start, dispose)` calls `dispose(answer)` when the flow ends at
  that await because the answer arrived stale (`release` of a target a stale `resolve` pinned), and
  `async.on_stale(fn)` registers a cleanup for any later stale end of the running flow and returns its
  unregister, called once the resource has passed to an owner (the tab). Cleanups run in reverse order;
  a raise in one goes to `on_error`.
- An effect flow whose end draws hands the drawing to a view flow on the tab's token
  (`async.view(token, fan_out, on_error)` after the store answers): ReviewState's "no fan-out after a stale
  store answer" becomes the view flow's start check, not a token call.
- The submission stays a view flow (FR-034): it ends at its next await when its tab closes, a gh post already
  started still runs (OOS-006), the next `s` reconciles.
- Supersession counters inside a live tab (`t.drawing`, `t.seq.view`, `t.seq.show`) are not staleness and
  stay as they are: they choose the newest of a live tab's work, and converting them would change control
  flow (some return true and continue).
**Why:** ADR-0002 accepts that correctness depends on discipline; this removes that reliance where it can
fail silently. The runtime is the only place the check can never be forgotten.
**Rejected:**
- Scan-only enforcement of hand checks — still discipline, only detected later.
- A third flow kind for port flows (`async.port`) — `effect` plus `async.answering` gives the same guarantee
  without a kind the spec does not name.
- Leaving each module to write its own handler — five shapes today, and the git/gh flows have none, so a
  defect there leaves its caller waiting (NFR-021).
**ADR:** new `docs/adr/0028-view-and-effect-flows.md`, superseding ADR-0002's staleness convention; ADR-0002's
Status gains "Superseded in part by ADR-0028 (staleness and error handling)" (FR-033).

### AD-6: The replace decision is one pure function, asked twice; LC-1's unmatched step returns the next action

**Choice:** `core/submit.replacement(input)` decides what an unmatched submission past its settle window does.
`input = { target, old, doc, placeable?, id, now, submit_ms }`; `placeable` is `nil` before it has been read,
else the read's `Result`. Answers (`lookout.Replacement`):
- `unofferable` — the target no longer offers the recorded event (checked first, before anything is read);
- `needs_placeable` — offerable, `review_at` accepts, and `placeable` is nil: the orchestrator reads it and asks
  again;
- `unplaceable{error}` — `review_at` refused the PR and the reviewer, or the placeable read failed: the
  drafts cannot be planned at this PR, so the reconcile fails and the error is reported, as today;
- `replace{plan, record, claim}` — the plan (sent drafts, typed body kept), the new record, the replace claim.
`record_of`, `typed_body` and `permitted_for` move from `orchestrator/comments.lua` into `core/submit.lua`.
LC-1's `transition` answers a step whose `next` names the action, and whose variant fixes the state that
goes with it, so the two cannot disagree:
`{ ok = true, next = "none", state }` for every event but `unmatched`;
`{ ok = true, next = "replace", state = { kind = "replacing", record } }` when `queried_at >= record.settle_until`;
`{ ok = true, next = "wait", state = { kind = "unknown", wait_until = settle_until } }` otherwise.
The record and the time come from the state the step already carries (`replacing.record`,
`unknown.wait_until`, v1's state shapes), so nothing is copied into a second field, and no field is named
with Lua's reserved word `until`. Comments branches on `step.next` and never calls `transition` to probe
(FR-036, SC-010). The type cannot tie the variant to the event it answers. A property in
`tests/core/submit_machine_spec.lua` holds that `next ~= "none"` exactly when the event is `unmatched`.
**Why:** Keeps v1's order of I/O exactly (the placeable read happens only when the event is still offered, so
no extra git read and no object_missing notice v1 never showed, FR-052), while one function holds the whole
decision (FR-035).
**Rejected:**
- Reading placeable first — an unofferable replace would read and might notify.
- Two pure functions (`offered`, then `replacement`) — splits the one decision FR-035 asks for.
**ADR:** amend `docs/adr/0005-exactly-once-submission.md` in place (FR-037): the replace decision, the
machine's returned next action, the orchestrator's steps after W3. No new number.

---

## File Structure

### W1 · Git output parsing

```
lua/lookout/core/git_parse.lua          — NEW: every git output parser and exit classifier moved from shell/git.lua (AD-2)
lua/lookout/shell/git.lua               — keeps argv running, process outcomes, object_missing probing; calls git_parse
tests/core/git_parse_spec.lua           — NEW: every parser case as a plain string; properties on NUL/CRLF framing
tests/shell/git_spec.lua                — parser cases deleted (moved); keeps process, timeout and probe cases
```

### W1 · GitHub mutation outcomes and gh readers

```
lua/lookout/core/gh_mutation.lua        — gains ending (mutation_ending), rejection, posted_review, posted_comment, TRANSIENT, REVIEW_STATES
lua/lookout/core/gh_parse.lua           — gains logged_in_as and the reading helpers decode, at, is_name, is_integer, clean
lua/lookout/core/time.lua               — parse_utc replaces gh's epoch (or epoch moves here if the property finds a difference)
lua/lookout/shell/gh.lua                — keeps the port: runs gh, arms timeouts, calls the core classifiers
tests/core/gh_mutation_spec.lua         — classification cases from plain answers; oracle property against the former classifiers (AS-002)
tests/core/gh_parse_spec.lua            — logged_in_as cases (both gh report formats, several accounts, active account)
tests/core/time_spec.lua                — property: parse_utc agrees with the former epoch on generated strings
tests/shell/gh_spec.lua                 — classification cases deleted (moved); keeps process and timeout cases
```

### W1 · Stored review files

```
lua/lookout/core/store_parse.lua        — gains parse_saved(ok, decoded)
lua/lookout/core/store_merge.lua        — gains SECTIONS, overlay(saved, more), winners(entries)
lua/lookout/shell/store.lua             — keeps lock, read, decode, write; calls the core
tests/core/store_parse_spec.lua         — parse_saved cases
tests/core/store_merge_spec.lua         — overlay and winners cases; property: merged bytes equal the former path's (AS-003)
tests/shell/store_spec.lua              — parse_saved, overlay, winners cases deleted (moved)
```

### W1 · Relay items, threads and target classification

```
lua/lookout/core/relay_item.lua         — gains relay_side, hunk_span, header_side, unified, relay_diff, all_added, holds_at
lua/lookout/core/threads.lua            — gains shown_threads, thread_at, thread_selection
lua/lookout/core/target.lua             — gains is_pr, side_commits, diff_key
lua/lookout/wiring/integrations.lua     — keeps only wiring: reads, sources, decide
tests/core/relay_item_spec.lua          — the moved rules' cases
tests/core/threads_spec.lua             — the moved rules' cases
tests/core/target_spec.lua              — the moved rules' cases
tests/wiring/integrations_wiring_spec.lua — pure cases deleted (moved); keeps wiring cases
```

### W1 · Blame attribution

```
lua/lookout/core/history.lua            — gains foreign_blame(git_dir_real, common_dir), a string-prefix rule
lua/lookout/shell/fugitive.lua          — the blame pick resolves fugitive's git dir with vim.uv.fs_realpath
lua/lookout/wiring/history.lua          — calls history.foreign_blame; of_repository deleted
tests/core/history_spec.lua             — foreign_blame cases
tests/shell/fugitive_spec.lua           — the pick carries the real git dir (symlinked repository case)
tests/wiring/history_wiring_spec.lua    — foreign-blame cases deleted (moved)
```

### W1 · Hunk derivation

```
lua/lookout/core/drift.lua              — gains changes(d)
lua/lookout/core/hunks.lua              — gains from_lines(base, head)
lua/lookout/core/inline.lua             — its changes loop deleted; takes drift.changes
lua/lookout/orchestrator/overlay.lua    — its changes loop deleted; takes drift.changes
lua/lookout/orchestrator/branch_review.lua — its hunks loop deleted; diff takes hunks.from_lines
lua/lookout/types/mapping.lua           — lookout.drift.Change and the changes/from_lines signatures
tests/core/drift_spec.lua               — property AS-011: translating an unchanged line agrees with changes
tests/core/hunks_spec.lua               — property AS-010: from_lines equals each of the three former loops (oracles in the test)
tests/core/inline_spec.lua              — unchanged goldens stay green
tests/matrix/drift_translation_spec.lua — rows for hunks.from_lines; catch-all: translate_line only in review.lua (gF)
```

### W1 · Worktree file selection

```
lua/lookout/core/review.lua             — gains worktree_candidates, worktree_file, worktree_merge (worktree_file takes the buffer's diff as input; no core/hunks dependency)
lua/lookout/orchestrator/review.lua     — worktree_files keeps only the reads (show, hash_object) and calls the core
tests/core/review_spec.lua              — the selection rule's cases and a property (deleted file never a candidate, unreported unchanged buffer skipped)
tests/orchestrator/review_worktree_spec.lua — pure cases deleted (moved)
```

### W1 · LC-1 next action

```
lua/lookout/core/submit_machine.lua     — every step names next: "none", or for unmatched "replace" (state replacing{record}) | "wait" (state unknown{wait_until})
lua/lookout/types/submit.lua            — lookout.SubmitStep becomes the three-variant union keyed by next, plus the illegal step
lua/lookout/orchestrator/comments.lua   — reconcile branches on the step's next; the trial transition is deleted
tests/core/submit_machine_spec.lua      — properties: next ~= "none" iff the event is unmatched; "replace" iff queried_at >= settle_until; no undeclared transition (AS-033, AS-034)
tests/architecture/refactor_spec.lua    — NEW: this refactor's structural scans, on architecture.source's tokenizer; Phase 1: no trial transition (SC-010, below)
```

### W1 · One placement rule and the ItemDrift rename

```
lua/lookout/core/placement.lua          — NEW: capture, relocate, relocation, place_file_draft, place_line_draft, place_drafts, place_file_note, place_line_note, place_worktree_note, worktree_relocations
lua/lookout/core/anchor.lua             — DELETED (absorbed)
lua/lookout/core/drafts.lua             — relocation, place, place_all deleted
lua/lookout/core/notes.lua              — place deleted; no longer requires core/drafts
lua/lookout/orchestrator/branch_review.lua — pure note half deleted; on_change calls placement.worktree_relocations
lua/lookout/orchestrator/review.lua     — places through core/placement; ItemDrift
lua/lookout/orchestrator/comments.lua   — places through core/placement; ItemDrift
lua/lookout/types/mapping.lua           — lookout.ItemDrift; RelocationOutdated gains cause; PlacementModule replaces AnchorModule
lua/lookout/types/comments.lua          — DraftDrift removed; DraftsModule and NotesModule lose their place fields
tests/core/placement_spec.lua           — NEW: from anchor_spec, the drafts and notes placement cases, branch_review's pure cases; property AS-006
tests/core/anchor_spec.lua              — DELETED (moved)
tests/core/drafts_spec.lua              — placement cases deleted (moved)
tests/core/notes_spec.lua               — placement cases deleted (moved)
tests/orchestrator/branch_review_spec.lua — pure note cases deleted (moved)
tests/matrix/drift_translation_spec.lua — anchor/drafts/notes/branch_review rows point at core/placement
tests/acceptance/mapping_spec.lua       — requires core/placement for capture and relocate
tests/harness/source_scan_spec.lua      — its nested-file example names a file that still exists
tests/architecture/refactor_spec.lua    — gains the SC-007 scan: the retired name absent from lua/, tests/, doc/, README.md; CONTEXT.md and docs/adr/ are outside the scan by design (AS-013, SC-007 as amended)
tests/architecture/core_tests_spec.lua  — NEW: SC-009 scan: the moved rules' specs start no git or gh process, make no buffer and no repository (below)
CONTEXT.md                              — Item drift _Avoid_ keeps DraftDrift as the retired name (the one exempt mention); Stale work _Mechanics_ names the save queue as the tab-started effect flow and the submission as a view flow (FR-034)
```

### W2 · Placements contract (CT-1)

```
lua/lookout/types/placements.lua        — NEW (---@meta): lookout.Placements, lookout.PlacementSpan (commits | worktree union), lookout.PlacedItems, lookout.PlacementsDeps (with first_range), lookout.PlacementsModule
tests/acceptance/placements_spec.lua    — NEW: CT-1's acceptance spec through setup
```

### W2 · Placements holder machine (LC-2)

```
lua/lookout/core/placements_machine.lua — NEW: LC-2, the pure typed reducer transition(holder, event) -> step, plus EMPTY (the unloaded holder)
lua/lookout/types/placements_machine.lua — NEW (---@meta): lookout.placements.Holder, lookout.placements.Read, lookout.placements.Event, lookout.placements.Step
tests/core/placements_machine_spec.lua  — NEW: LC-2's transition table written out independently, and its properties (below)
```

### W2 · Submission positioning rows (FR-024)

```
tests/matrix/left_positions_spec.lua    — NEW: the narrowed-span and interdiff rows with LEFT drafts (panel lines unchanged, posted positions byte-identical, read from the merge base) and the catch-all; written and observed green on the W1 tree
```

### W2 · Placements

```
lua/lookout/orchestrator/placements.lua — NEW: the per-tab owner of placement (AD-1); runs LC-2 (core/placements_machine) and performs the effect each step names
lua/lookout/core/placement.lua          — gains unreadable_notice(path, commit, counts, why): FR-021's line
lua/lookout/orchestrator/review.lua     — builds Placements per tab, calls loaded(span) and forget_unreadable; panel reads placed(); missing_drifts, read_drift, say_unreadable, forget_unreadable, placements, drift_key, AT_HEAD, UNREADABLE and the tab's drifts and reading fields deleted; first_ranges kept (captured at load, before relocate and at every fan-out) and read by Placements through first_range; the span built with placement.span_of
lua/lookout/orchestrator/comments.lua   — signs and y read h.placements; drift_key, drift_between, draft_drift, read_drift, forget_unreadable, placed_drafts, AT_HEAD, UNREADABLE and the tab's drifts, reading fields deleted; copy_notes reads no drift itself
lua/lookout/types/review.lua            — ReviewHandle gains placements: lookout.Placements
lua/lookout/types/comments.lua          — header text: placement comes from the handle's Placements
tests/orchestrator/placements_spec.lua  — NEW: on tests/orchestrator/support/object_store.lua (read counts, joins, spans, warnings)
tests/core/placement_spec.lua           — unreadable_notice over the 0/1/n matrix and hostile paths
tests/orchestrator/review_spec.lua      — the notes-only warning case replaced by the combined line
tests/orchestrator/comments_spec.lua    — sign and copy cases read a fake Placements
tests/matrix/notify_text_spec.lua       — rows: the combined warning, clean and one line (FR-027, SC-004)
tests/matrix/background_notice_spec.lua — the drafts-only warning row becomes the combined line
tests/matrix/stale_work_spec.lua        — row: an item-drift read answering after the tab closed or reloaded draws and says nothing (AS-021, FR-026)
tests/matrix/object_refetch_spec.lua    — Comments' placement-read row moves to Placements
doc/lookout.txt                         — :help names the combined warning
CONTEXT.md                              — Placements _Mechanics_ (waits for the first load; whole-target span)
```

### W3 · Flow runtime and replace decision

```
lua/lookout/async.lua                   — view, effect, await(start, dispose), all(starts, dispose), on_stale, surface, answering (answers a once-wrapper and its handler) (run kept until Phase 7)
lua/lookout/core/submit.lua             — replacement, record_of, typed_body, permitted_for
lua/lookout/types/submit.lua            — lookout.Replacement, lookout.ReplacementInput
tests/async_spec.lua                    — the flow kinds' rules (AS-023, AS-024, AS-025 runtime half, AS-027, AS-028); a counting token: exactly one token call per answer a view flow awaits
tests/core/submit_spec.lua              — replacement cases and properties (AS-030 to AS-032)
tests/matrix/stale_work_spec.lua        — catch-all 1 (v1's token call after each await) and its scanner fixtures deleted, superseded by CT-2; catch-all 2 (no path to the screen) unchanged, its list renamed to the effect-flow orchestrators plus branch_review and interdiff
```

### W3 · Flow kinds contract (CT-2)

```
tests/acceptance/flow_kinds_spec.lua    — NEW: CT-2's source scans per flow-starting module (AS-027, FR-031, FR-032); written and observed RED on the Phase 5 tree, frozen, turned green by Phase 6
```

### W3 · Review's flows

```
lua/lookout/orchestrator/review.lua     — every flow a view flow on the tab's token (open's on its new key); every `live()` check after an await deleted; "nil/false when stale" returns removed; open and refresh release pins through dispose and on_stale
tests/orchestrator/review_spec.lua      — cases that drove hand checks drive the same outcomes
tests/orchestrator/review_dispatch_spec.lua — as above
```

### W3 · Comments' flows and the replace

```
lua/lookout/orchestrator/comments.lua   — view flows on h.current; replace asks submit.replacement twice; record_of, typed_body, permitted_for deleted
tests/orchestrator/comments_spec.lua    — replace paths through the decision; submission ends at its next await after close
tests/matrix/submit_events_spec.lua     — Comments' row: the replace looks the event up through submit.replacement
```

### W3 · History, Overlay and Placements flows

```
lua/lookout/orchestrator/history.lua    — view flows per bufnr; await_current and answer_unless_stale deleted
lua/lookout/orchestrator/overlay.lua    — view flow per bufnr; the token check after hunks deleted
lua/lookout/orchestrator/placements.lua — its reads run in a view flow on the tab's token
tests/orchestrator/history_spec.lua     — stale cases unchanged in outcome
tests/orchestrator/overlay_spec.lua     — stale cases unchanged in outcome
tests/orchestrator/placements_spec.lua  — stale cases unchanged in outcome
```

### W3 · Effect flows

```
lua/lookout/orchestrator/review_state.lua — the save queue is an effect flow; its fan-out a view flow on the tab's token
lua/lookout/orchestrator/session.lua    — effect, async.answering-shaped handler (log, local_failed{op})
lua/lookout/orchestrator/object_store.lua — three effect flows
lua/lookout/orchestrator/hunk_cache.lua — effect, answering
lua/lookout/orchestrator/checkouts.lua  — effect, answering
lua/lookout/orchestrator/targets.lua    — effect, answering
lua/lookout/orchestrator/reviewed.lua   — effect, answering
lua/lookout/shell/git.lua               — flow() is an effect flow with answering
lua/lookout/shell/gh.lua                — flow() is an effect flow with answering
tests/orchestrator/review_state_spec.lua — a save completes after the tab closes; no fan-out (AS-025)
tests/shell/git_spec.lua                — a defect in a flow answers local_failed and surfaces
tests/shell/gh_spec.lua                 — as above
tests/matrix/stale_work_spec.lua        — INV-13 rows: per effect flow that answers a caller, a port raising before the answer answers local_failed{op} once and surfaces once; a control per row
```

### W3 · Removal and docs

```
lua/lookout/async.lua                   — run deleted
tests/async_spec.lua                    — case: async exports no run, only view, effect, await, all, on_stale, surface, answering (FR-030)
CONTEXT.md                              — Stale work _Mechanics_ names async.view / async.effect
```

`README.md` and `doc/lookout.txt` say nothing about the async convention, so W3 changes neither. `doc/lookout.txt`
changes once, in Phase 4, for the combined warning (FR-027).

### W3 · ADRs (decompose's final wave: one task per AD)

```
docs/adr/0028-view-and-effect-flows.md  — NEW (AD-5), superseding ADR-0002's staleness convention
docs/adr/0002-coroutine-async-generation-tokens.md — Status: "Superseded in part by ADR-0028 (staleness and error handling)" (AD-5's task, FR-033)
docs/adr/0029-placements-one-per-review-tab.md — NEW (AD-1)
docs/adr/0030-pure-rules-in-the-functional-core.md — NEW (AD-2)
docs/adr/0031-one-placement-rule-and-the-item-drift.md — NEW (AD-3)
docs/adr/0006-drift-line-translation-primitive.md — amended in place (AD-4): changes and hunks.from_lines; current-state mentions of anchor.lua and DraftDrift pointed at core/placement and ItemDrift, historical text kept
docs/adr/0005-exactly-once-submission.md — amended in place (AD-6, FR-037)
```

---

## Component Design

### core/git_parse (W1)

**Responsibility:** Turn git's output and exit into lookout's typed answers, purely.
**Files:** `lua/lookout/core/git_parse.lua`
**Interface:**

```lua
-- every function pure; ProcessOutput is plain data { code, stdout, stderr, timed_out }
M.lines_of(stdout: string): string[]
M.parse_lines(stdout: string): lookout.Result<string[]>
M.nul_fields(stdout: string): string[]
M.parse_all(op: string, list: any[], parse: fun(v): lookout.Result<T>): lookout.Result<T[]>
M.sha_line(op: string, stdout: string): lookout.Result<lookout.Sha>
M.parse_paths(stdout: string): lookout.Result<{ toplevel: string, common_dir: string }>
M.head_state(symbolic: lookout.ProcessOutput, resolved: lookout.ProcessOutput): lookout.Result<lookout.HeadState>
M.parse_remotes(stdout: string): lookout.Result<lookout.GitRemote[]>
M.parse_remote_heads(stdout: string): lookout.Result<table<string, string>>
M.parse_refs(op: string, stdout: string): lookout.Result<lookout.RefEntry[]>
M.raw_changes(worktree: boolean): fun(stdout: string): lookout.Result<lookout.FileChange[]>
M.parse_log(stdout: string): lookout.Result<lookout.LogCommit[]>
M.parse_worktrees(stdout: string): lookout.Result<lookout.WorktreeEntry[]>
M.parse_generated(stdout: string): lookout.Result<table<lookout.RepoPath, boolean>>
M.exit_detail(out: lookout.ProcessOutput): string
M.on_success(parse: fun(stdout: string): lookout.Result): fun(out: lookout.ProcessOutput): lookout.Result?
```

**Depends on:** core/hunks, core/path, core/result, core/text, core/generated

### core/gh_mutation, core/gh_parse, core/time additions (W1)

**Responsibility:** Classify how a gh mutation ended and what GitHub posted, and read gh's auth report, purely.
**Files:** `lua/lookout/core/gh_mutation.lua`, `lua/lookout/core/gh_parse.lua`, `lua/lookout/core/time.lua`
**Interface:**

```lua
---@alias lookout.gh.MutationEnding  -- moves from shell/gh.lua unchanged
gh_mutation.TRANSIENT  -- table<string, "rate_limited" | "undecided">
gh_mutation.ending(out: lookout.ProcessOutput): lookout.gh.MutationEnding
gh_mutation.rejection(errors: table[], plan: lookout.SubmitPlan): lookout.Err
gh_mutation.posted_review(review: any, plan: lookout.SubmitPlan): lookout.ReviewSummary?
gh_mutation.posted_comment(c: any): lookout.ThreadComment?
gh_parse.logged_in_as(output: string, host: string): string?
time.parse_utc(v: any): integer?   -- now also gh's submittedAt / createdAt reader
```

`shell/gh.lua` still loads `core/gh_mutation` on first use (its header's lazy load is kept).
**Depends on:** core/gh_query, core/path, core/submit, core/text, core/time

### Store, relay, threads, target, history and review core additions (W1)

**Responsibility:** The remaining pure rules, each beside the rules of its concept.
**Files:** `core/store_parse.lua`, `core/store_merge.lua`, `core/relay_item.lua`, `core/threads.lua`, `core/target.lua`, `core/history.lua`, `core/review.lua`
**Interface:**

```lua
store_parse.parse_saved(ok: boolean, decoded: any): lookout.SavedRevs, lookout.Dropped[]
store_merge.SECTIONS  -- { "drafts", "viewed", "notes", "refused", "submissions" }
store_merge.overlay(saved: lookout.SavedRevs, more: lookout.SavedRevs): lookout.SavedRevs
store_merge.winners(entries: lookout.LostEntry[]): lookout.SavedRevs
relay_item.relay_side(side: lookout.Side): string
relay_item.relay_diff(hunks: lookout.PrHunk[], side: lookout.Side, range: lookout.LineRange, selected: string[]): lookout.RelayDiff
relay_item.unified(hunk: lookout.PrHunk): string[]
threads.shown_threads(lines: string[], candidates: lookout.Thread[]): { thread: lookout.Thread, first: integer, last: integer }[]
threads.thread_at(shown, line: integer): lookout.Thread?
threads.thread_selection(t: lookout.Thread): lookout.RelayThreadSelection
target.is_pr(t: lookout.ReviewTarget): boolean
target.side_commits(t: lookout.ReviewTarget): { base: lookout.Sha?, head: lookout.Sha? }
target.diff_key(t: lookout.ReviewTarget): string?
history.foreign_blame(git_dir_real: string?, common_dir: string): lookout.Error?
review.worktree_candidates(changes: lookout.FileChange[], loaded_paths: lookout.RepoPath[]): { candidates: lookout.FileChange[], unreported: table<lookout.RepoPath, true> }
review.worktree_file(input: {
  change: lookout.FileChange,
  base: string[]?,                                          -- the merge base's lines; nil: the path is new
  disk_diff: lookout.FileDiff?,                             -- git's diff of the file on disk
  buffer: { lines: string[], diff: lookout.FileDiff }?,     -- a loaded buffer's lines and their diff; nil: none loaded
  unreported: boolean,
}): { kind: "skip" } | { kind: "file", content: string[], diff: lookout.FileDiff? }
review.worktree_merge(changes, diffs, candidates, files): { changes, blobs, contents, diffs }
```

Exact shapes follow the moved code; an implementer keeps each function's current contract and documents it.
`worktree_file` decides only: it takes a loaded buffer's diff as input. `orchestrator/review.lua` computes
that diff with `branch_review.diff(path, base, lines)`, as v1 does at its line 760. The worktree rule
therefore depends on no Phase 1 sibling: the hunk task changes how `branch_review.diff` derives its hunks
(`hunks.from_lines`), and the worktree task never calls either.
**Depends on:** core/text, core/result

### drift.changes and hunks.from_lines (W1)

**Responsibility:** One definition of a drift's line changes, and the one hunk derivation from two line lists.
**Files:** `lua/lookout/core/drift.lua`, `lua/lookout/core/hunks.lua`
**Interface:**

```lua
---@class lookout.drift.Change
---@field old_before integer
---@field old_count integer
---@field new_before integer
---@field new_count integer   -- never both counts 0 (scars are left out)
drift.changes(d: lookout.Drift): lookout.drift.Change[]   -- in order; at least one kept line between two
hunks.from_lines(base: string[], head: string[]): lookout.PrHunk[]  -- -U0 numbering, old_lines/new_lines filled
```

Laws (property-tested): every old line outside a change translates `same` or `moved` to the line the changes
imply, and every line inside one does not (AS-011); `from_lines(a, b)` equals each former loop's output on
generated pairs (AS-010).
**Depends on:** none

### core/placement (W1, gains unreadable_notice in W2)

**Responsibility:** Decide where any stored draft or note stands on the loaded content.
**Files:** `lua/lookout/core/placement.lua`, `lua/lookout/types/mapping.lua`
**Interface:**

```lua
---@alias lookout.ItemDrift
---| { kind: "head" }                          -- written on the loaded content
---| { kind: "drift", drift: lookout.Drift }   -- from the content its numbers count to the loaded one
---| { kind: "unreadable" }                    -- that drift could not be read
---@alias lookout.Relocation
---| { kind: "anchored", range: lookout.LineRange }
---| { kind: "drifted", range: lookout.LineRange }
---| { kind: "outdated", cause: "changed" | "unreadable" }
placement.capture(lines: string[], range: lookout.LineRange): lookout.LinesAnchor
placement.relocate(a: lookout.LinesAnchor, d: lookout.Drift): lookout.Relocation
placement.relocation(a: lookout.LinesAnchor, at: lookout.ItemDrift): lookout.Relocation
-- One entry point per item kind: a line item cannot be placed without its ItemDrift, a file item takes none.
placement.place_file_draft(d: lookout.FileDraft): lookout.PlacedFileDraft
placement.place_line_draft(d: lookout.LineDraft, at: lookout.ItemDrift): lookout.PlacedLineDraft
placement.place_drafts(drafts: lookout.Draft[], drift_of: fun(side: lookout.Side, commit: lookout.Sha, path: lookout.RepoPath): lookout.ItemDrift): lookout.PlacedDraft[]
  -- dispatches on d.kind; drift_of is total and is called for line drafts only
placement.place_file_note(n: lookout.FileNote): lookout.PlacedNote
placement.place_line_note(n: lookout.LinesNote, at: lookout.ItemDrift): lookout.PlacedNote   -- rev commit
placement.place_worktree_note(n: lookout.LinesNote, now: string[]?, first: lookout.LineRange): lookout.PlacedNote
  -- rev worktree; now nil: the tab has no content for the file (placed on its stored range, as v1);
  -- first is required: the caller passes the captured first range, or the note's range when none was captured
placement.worktree_relocations(doc: lookout.ReviewDoc, path: lookout.RepoPath, seen: string[]?, now: string[]): lookout.DocChange[]
placement.span_of(s: lookout.review.Span, pr: lookout.PrCore?): lookout.PlacementSpan  -- W2; raises on a span with neither head nor root
placement.unreadable_notice(path: lookout.RepoPath, commit: lookout.Sha, counts: { drafts: integer, notes: integer }, why: string): string  -- W2
```

The type checker in the gate (AS-014) rejects a call that places a line item with no ItemDrift, because no
entry point takes an optional drift.

`unreadable_notice` gives FR-021's line: kinds with a count of 0 left out, `1 draft` / `1 note` singular,
drafts first joined by `and`, `is outdated` when exactly one item is named else `are outdated`, the path and
reason sanitized to one line (`text.single_line(text.sanitize(...))`, NFR-011), `<sha7>`, `; R reads it again`.
`branch_review.on_change` keeps its seen-content cache and its merge-base read, and calls
`placement.worktree_relocations(doc, path, seen[key], now)`.
**Depends on:** core/drift, core/text

### Submission machine: the next action (W1)

**Responsibility:** Make every step say what follows, so no caller probes the machine.
**Files:** `lua/lookout/core/submit_machine.lua`, `lua/lookout/types/submit.lua`
**Interface:**

```lua
---@alias lookout.SubmitStep
---| { ok: true, next: "none", state: lookout.SubmitState }                                    -- every event but unmatched
---| { ok: true, next: "replace", state: { kind: "replacing", record: lookout.SubmissionRecord } }  -- unmatched, queried_at >= settle_until
---| { ok: true, next: "wait", state: { kind: "unknown", wait_until: integer } }               -- unmatched, inside the window
---| { ok: false, illegal: { from: lookout.SubmitStateKind, event: lookout.SubmitEventKind } }
```

The variant fixes the state that goes with each action, so `replace` cannot come with `unknown`, nor `wait`
with `replacing`. The record and the time are read from the state, which uses v1's `replacing.record` and
`unknown.wait_until`, so no field duplicates them and none is named with Lua's reserved word `until`.
`comments.lua`'s `step(t, event)` returns the step. `reconcile` replaces from `step.state.record` on
`next == "replace"` and says pending on `"wait"`. The replace's own body changes only in W3.
**Depends on:** none

### Placements (W2)

**Responsibility:** For one review tab, read each item drift at most once per loaded span, place every draft
and note, and warn once per (path, commit) when an item drift cannot be read.
**Files:** `lua/lookout/orchestrator/placements.lua`, `lua/lookout/types/placements.lua`
**Interface:**

```lua
---The span placement reads against: commits from base to head (a PR's carries its number and base, for LEFT
---items and object needs), or the working tree at root. Needs are derived per read, never stored.
---@alias lookout.PlacementSpan
---| { kind: "commits", base: lookout.Sha, head: lookout.Sha, pr: { number: integer, base_oid: lookout.Sha }? }
---| { kind: "worktree", base: lookout.Sha, root: string }

---@class lookout.PlacedItems
---@field drafts lookout.PlacedDraft[]
---@field notes lookout.PlacedNote[]

---@class lookout.PlacementsDeps
---@field objects lookout.ObjectStore
---@field state lookout.ReviewState                           -- the document is read from state:loaded()
---@field token lookout.Token                                 -- the tab's
---@field notify lookout.NotifyFn
---@field content_of fun(path: lookout.RepoPath): string[]?   -- the working-tree content the tab has
---@field first_range fun(id: string): lookout.LineRange?      -- the range the tab first saw a working-tree note at (Review's relocation path owns it)

---@class lookout.Placements
---@field loaded fun(self: lookout.Placements, span: lookout.PlacementSpan)
---@field placed fun(self: lookout.Placements, cb: fun(p: lookout.PlacedItems))
---@field forget_unreadable fun(self: lookout.Placements)

---@class lookout.PlacementsModule
---@field new fun(deps: lookout.PlacementsDeps): lookout.Placements
```

State: LC-2's machine (`core/placements_machine.lua`, types in `types/placements_machine.lua`, Lifecycles).
The Holder is plain data. The callbacks waiting on it are effects, so the orchestrator keeps them beside the
Holder: a list of `placed` calls waiting for the first load, and the joiners of each `reading` key, by
generation. The machine never sees a function.

Rules:
- **Every change is a machine step.** `loaded(span)` runs `load`. A needed key runs `want`, and `next`
  answers `start_read`, `join` or `none` (already known). A read's answer runs `answer{generation, key,
  result, warn_key = path|commit}`. `forget_unreadable()` runs `forget_unreadable`. The orchestrator assigns
  the step's `holder` and performs its `next`, and nothing else writes the Holder.
- **Item drift per item.** File drafts and file notes read nothing (`place_file_draft`, `place_file_note`).
  On a `commits` span, a line item written at `span.head` takes `{ kind = "head" }`. A RIGHT draft or a note at
  commit C (≠ head) takes the drift of `show(C, path)` to `show(span.head, path)`, with need
  `need.pr_oids(pr.number, { C })` when `span.pr` is set, else `need.oids({ C, span.head })`. A LEFT draft takes
  `merge_base(pr.base_oid, C)`, then the drift from that base's file to `show(span.base, path)`. With no
  `span.pr` it is unreadable with `local_failed{op = "placements.drift"}` naming the missing PR base (as v1).
  On a `worktree` span, a working-tree note is placed by
  `placement.place_worktree_note(n, content_of(path), first_range(n.id) or n.range)`, and a commit-rev line
  note is left out, as in v1.
- **Read once.** Key `side|commit|path`. The machine answers `start_read` only for a key absent from the
  current generation's `reads`, so each key is read at most once per span. A `reading` key is joined, a
  `read` key is kept for the span, and an `unreadable` key is kept until `forget_unreadable`.
- **Answers.** `placed(cb)` answers once with `PlacedItems` over the Holder's current `loaded` value, after
  every item drift it needs is `read` or `unreadable`. While `unloaded` it waits. `load`'s step answers
  `next = "flush"`, which answers those waiting calls over the new value. If the generation changed while a
  call waited for a read, the call places over the new value, joining that value's reads. `placed` changes
  the Holder only through `want` steps.
- **Warning.** An `answer` whose result failed and whose generation is current marks the key `unreadable`. If
  `warn_key` is not yet in `warned`, the machine adds it and answers `next = "warn"`; otherwise it answers
  `"none"`. On `"warn"`, every live line draft and line note whose item drift is unreadable is counted for
  that (path, commit), across sides. One `notify(placement.unreadable_notice(...), WARN)` is said, with
  `why = result.describe(e)` minus its `lookout: ` prefix, and only while the tab's token is true (FR-026).
  An answer from an older generation steps to `next = "stale"` with the Holder unchanged, so it never warns.
  `forget_unreadable` empties `warned` and re-arms it (AS-019).
- **First ranges.** Read through `first_range(id)`. Placements keeps none (AD-1).
Review builds it in `new_tab` with `content_of` reading `t.full_files.contents` and `first_range` reading
`t.first_ranges`. It calls `loaded(placement.span_of(t.full, pr))` as soon as `full_span` answers in
`load_target` (before `follow_notes`), and calls `forget_unreadable()` where it called its own (start of R,
FocusGained). It renders the panel from `placed`. Review's `remember_ranges(t)` runs when the span loads,
before every relocation it applies (`relocate`, as v1), and first in its ReviewState subscriber, before it
draws. Comments draws signs from `placed`'s
drafts (RIGHT only, as `threads.signs` keeps) and `y` copies from `placed`'s notes: a commit-rev note whose
relocation is `drifted` is copied at, and written back to, its new range at `span.head`; its unread count is
the notes with `cause = "unreadable"`. The copy message is unchanged.
**Depends on:** core/placements_machine (LC-2), core/placement, core/drift, core/object_need, core/result, async; ObjectStore and ReviewState
ports

### Flow runtime (W3)

**Responsibility:** Start flows only as view or effect flows, end view flows at the first stale answer, and
route every defect to a handler.
**Files:** `lua/lookout/async.lua`
**Interface:**

```lua
async.view(token: lookout.Token, fn: fun(), on_error: fun(msg: string))  -- raises unless all three are functions
async.effect(fn: fun(), on_error: fun(msg: string))
async.await(start: fun(cb: lookout.Callback<T>), dispose: fun(answer: lookout.Result<T>)?): lookout.Result<T>
async.all(starts: fun(cb)[], dispose: fun(answers: lookout.Result<any>[])?): lookout.Result<any>[]
async.on_stale(fn: fun()): fun()       -- inside a view flow; answers unregister
async.surface(msg: string)             -- re-raise on the next tick
async.answering(cb: lookout.Callback<T>, op: string, log: fun(line: string)?): lookout.Callback<T>, fun(msg: string)
  -- answers (answer, on_error): answer is a once-wrapper of cb; on_error answers through it only while unanswered
async.Generations                      -- unchanged
```

Usage: `local answer, on_error = async.answering(cb, "objects.read", log)`, then
`async.effect(function() ... answer(r) end, on_error)`. The flow never calls `cb` directly. `answer` raises on
a second call. `on_error` logs, then answers `local_failed{op, detail}` through `answer` when the wrapper has
not answered, then surfaces. A defect raised after the answer is surfaced once, and the caller is not
answered twice.

A view flow whose token is false at start runs nothing. A stale answer runs `dispose`, then the registered
cleanups in reverse order, then drops the coroutine (never resumed). A port answering twice still raises in
the port. `await`/`all` outside a flow raise, as today.
**Depends on:** none

### Replace decision (W3)

**Responsibility:** Decide, purely, what an unmatched submission past its window does.
**Files:** `lua/lookout/core/submit.lua`, `lua/lookout/types/submit.lua`
**Interface:**

```lua
---@class lookout.ReplacementInput
---@field target lookout.ReviewTarget
---@field old lookout.SubmissionRecord
---@field doc lookout.ReviewDoc
---@field placeable lookout.Result<lookout.Placeable>?   -- nil: not read yet
---@field id string
---@field now integer
---@field submit_ms integer
---@alias lookout.Replacement
---| { kind: "unofferable" }
---| { kind: "needs_placeable" }
---| { kind: "unplaceable", error: lookout.Error }
---| { kind: "replace", plan: lookout.SubmitPlan, record: lookout.SubmissionRecord, claim: lookout.SubmissionClaim }
submit.replacement(input: lookout.ReplacementInput): lookout.Replacement
submit.record_of(id: string, plan: lookout.SubmitPlan, doc: lookout.ReviewDoc, started_at: integer, submit_ms: integer): lookout.SubmissionRecord
```

Comments' `replace(t, old)`: ask with `placeable = nil`; on `unofferable` take `reconcile_failed`, warn the
existing line, settle rejected; on `unplaceable` take `reconcile_failed` and report; on `needs_placeable` read
`placeable_of` and ask again; on `replace` claim and send with `{ won = "replaced", failed = "reconcile_failed" }`.
**Depends on:** core/submit's existing plan, allowed_events, review_at

### SC-009 scan: the moved rules are tested without processes (W1)

**Responsibility:** Make "replace, don't layer" checkable. No test of a rule moved in this refactor may need a
git or gh process, a buffer or a temporary repository (SC-009, AS-001, FR-004).
**Files:** `tests/architecture/core_tests_spec.lua`
**Rules** (read with `architecture.source`'s tokenizer, so comments and strings never trip it, as
`tests/core/purity_spec.lua` does):
- **Scanned specs:** a named list, `MOVED_RULE_SPECS`. It holds the specs of every core module that gains a moved
  rule: `tests/core/{git_parse,gh_mutation,gh_parse,time,store_parse,store_merge,relay_item,threads,target,
  history,review,drift,hunks,placement,submit_machine,submit}_spec.lua`. Each listed file must exist, so a
  renamed spec fails the scan instead of leaving it. A Task that moves a rule into a core module not on the list
  adds that module's spec to it.
- **Requires fail closed:** a scanned spec may require only `lookout.core.*`, `core.support.*` and the named
  pure helpers `support.gen`, `support.results`, `support.patch`, `support.display` and `architecture.source`.
  Every other name is flagged: `support.world`, `support.repo`, `support.system`, `support.gh`,
  `support.fake_git`, `support.driver`, `support.bench`, `acceptance.*`, `orchestrator.support.*`,
  `lookout.shell.*`, `lookout.orchestrator.*`, `lookout.wiring.*`, `lookout`, `lookout.async`, and a computed
  name.
- **Forbidden reach:** a scanned spec references none of `vim.api`, `vim.system`, `vim.uv`, `vim.loop`,
  `vim.fn.system`, `vim.fn.systemlist`, `vim.fn.jobstart`, `vim.fn.termopen`, `vim.fn.tempname`,
  `vim.fn.bufadd`, `vim.fn.bufload`, `io.popen`, `os.execute` or `os.tmpname`.
- **Helpers stay pure:** each allowed helper module is scanned for the same forbidden process, buffer and
  temporary-file reach. `support.display` reads a window's config and is allowed that, but no buffer
  creation, process or temporary file.
- **Self-test:** fixtures in the spec show each flagged spelling is caught, and an allowed spec is clean.
- **Controls:** fixture sources shaped like v1's edge tests (one requiring `support.repo` and running git, one
  calling `vim.system`, one creating a buffer with `vim.api.nvim_create_buf`) are each flagged, so the scan
  cannot pass vacuously.
**Depends on:** `tests/architecture/source.lua`

### FR-024 positioning rows (W2, written before Placements)

**Responsibility:** Prove, through setup, that Placements moves where LEFT drafts are shown but never where
they are posted (FR-024, spec Risks row 3).
**Files:** `tests/matrix/left_positions_spec.lua`
**Rows** (the CT-6 comments world, `tests/acceptance/support/comments_world.lua`; real git in a temporary
repository with a bare origin; the stand-in gh's call log `LOOKOUT_FAKE_GH_LOG` and the fake git log
`LOOKOUT_FAKE_GIT_LOG`):
- **Narrowed view:** a PR of two commits, where the second commit's first parent is not the merge base. It has a
  LEFT draft on merge-base lines 3 to 5, a RIGHT draft as control, and a LEFT draft written at the first commit.
  The panel's draft lines are the same literal lines before narrowing, while narrowed to the second commit and
  after widening back. `s` pressed while narrowed posts a Comment whose mutation `variables` JSON equals a
  literal expected string byte for byte. The LEFT comment is at `side = "LEFT", startLine = 3, line = 5`, the
  RIGHT one at its head lines. The git log shows `file_lines` and `placeable_of` reading the merge base, and no
  read of the narrowed commit's parent for positioning.
- **Interdiff view:** the same after a push, with a reviewed baseline and the interdiff view shown (set up as
  `tests/acceptance/review_keys_spec.lua` sets up its interdiff): the same three checks.
- **Catch-all:** the names `placeable_of` and `file_lines` appear only in `orchestrator/comments.lua`;
  `orchestrator/placements.lua` names neither, nor `submit`, `placeable` or `review_at`. A Placements value
  therefore cannot feed submission positioning.
- **Frozen bytes:** the expected strings are literals written from the fixture's design and observed green on
  the W1 tree in Phase 3, which equals v1 behaviour (the W1 gate passed). Phases 4 and 6 must keep them green
  without editing them. A Task that changes an expected literal fails review (FR-001, FR-040).
**Depends on:** the CT-6 comments world, `support.gh` (call log), `support.world` (git shim log),
`support.source_scan`

---

## Data Flow

```
W1  git/gh process output → core/git_parse, core/gh_mutation, core/gh_parse (pure) → shell answers a Result
    review file bytes → shell/store decode → core/store_parse.parse_saved / core/store_merge (pure) → write
W2  ReviewState doc + span ─┐
    ObjectStore reads ──────┴→ Placements (item drift per side|commit|path, once per span)
                                  → core/placement (pure) → PlacedItems → Review panel · Comments signs · y
                                  → on unreadable: core/placement.unreadable_notice → notify, once per (path, commit)
W3  port answer → async.await → token true?  yes: resume the view flow
                                             no:  dispose(answer), on_stale cleanups, flow dropped
    s past the window → submit.replacement (pure) → needs_placeable? read placeable, ask again → claim and send
```

Every decision is a pure core call between a shell read and a shell write. The only state Placements holds is
its LC-2 Holder: the current generation's span, item-drift reads and warned set, replaced by the next `load` step and
discarded with the tab. First ranges stay with Review's relocation path.

---

## Lifecycles

### LC-1: Review submission

**Machine file:** `lua/lookout/core/submit_machine.lua`
**Kind:** typed-reducer
**States:** idle, recorded, sent, posted, rejected, unknown, reconciling, replacing

| Event | From | To |
|---|---|---|
| record | idle | recorded |
| send | recorded | sent |
| succeed | sent | posted |
| reject | sent | rejected |
| lose | sent | unknown |
| reload | recorded, sent, unknown | unknown |
| retry | unknown | reconciling |
| match | reconciling | posted |
| unmatched | reconciling | replacing, unknown |
| replaced | replacing | recorded |
| claim_lost_record | idle, replacing | unknown |
| claim_lost_none | idle, replacing | idle |
| reconcile_failed | reconciling, replacing | unknown |
| clear | posted, rejected | idle |

- The table is v1's; the only change is the step's answer, which names `next` (AD-6). Every event but
  `unmatched` answers `next = "none"`. `unmatched` answers `next = "replace"` with state `replacing{record}`
  when `queried_at >= record.settle_until`, else `next = "wait"` with state `unknown{wait_until}`. The variant
  ties each action to its state, so the two cannot disagree.
- Properties (`tests/core/submit_machine_spec.lua`): no undeclared (state, event) pair is accepted (AS-034);
  `next ~= "none"` exactly when the event is `unmatched`; `next == "replace"` exactly when
  `queried_at >= record.settle_until`; at most one `send` follows each won claim over generated sequences;
  `hydrate` unchanged.
- The machine task lands in Phase 1 with its one consumer change (Comments' `reconcile`), so W1 ends with no
  trial transition.
- The same task writes SC-010's scan, which creates `tests/architecture/refactor_spec.lua`, so the phase that
  deletes the trial transition is the one that is judged on it.
  - It runs over every file in `lua/lookout/orchestrator/` and flags any `submit_machine.transition(` call
    whose result is not bound to a local: one read only through `).ok`, or one called inside an `if` or
    `elseif` condition. v1's `comments.lua:1029` was such a call.
  - It is not vacuous: `comments.lua` must still call `submit_machine.transition` at least once and read
    `.next` at least once.
  - Its fixtures are two inline sources, scanned by the same function. v1's probe line is flagged; a
    `local s = submit_machine.transition(...)` followed by a branch on `s.next` is clean.

### LC-2: Placements holder

**Machine file:** `lua/lookout/core/placements_machine.lua`
**Kind:** typed-reducer
**States:** unloaded, loaded

| Event | From | To |
|---|---|---|
| load | unloaded, loaded | loaded |
| want | loaded | loaded |
| answer | loaded | loaded |
| forget_unreadable | loaded | loaded |

`transition(holder, event) -> step` is pure, over closed unions declared in
`lua/lookout/types/placements_machine.lua`:

```lua
---@alias lookout.placements.Read
---| { kind: "reading" }
---| { kind: "read", at: lookout.ItemDrift }          -- head or drift
---| { kind: "unreadable", error: lookout.Error }
---@alias lookout.placements.Holder
---| { kind: "unloaded" }
---| { kind: "loaded", generation: integer, span: lookout.PlacementSpan, reads: table<string, lookout.placements.Read>, warned: table<string, true> }
---@alias lookout.placements.Event
---| { kind: "load", span: lookout.PlacementSpan }
---| { kind: "want", key: string }
---| { kind: "answer", generation: integer, key: string, result: lookout.Result<lookout.ItemDrift>, warn_key: string }
---| { kind: "forget_unreadable" }
---@alias lookout.placements.Step
---| { ok: true, next: "flush", holder: lookout.placements.Holder }                    -- load
---| { ok: true, next: "start_read", holder: lookout.placements.Holder, key: string }  -- want, key absent
---| { ok: true, next: "join", holder: lookout.placements.Holder, key: string }        -- want, key reading
---| { ok: true, next: "warn", holder: lookout.placements.Holder, warn_key: string }   -- answer failed, current generation, warn_key not yet warned
---| { ok: true, next: "stale", holder: lookout.placements.Holder }                    -- answer for an older generation: holder returned unchanged
---| { ok: true, next: "none", holder: lookout.placements.Holder }                     -- every other legal step
---| { ok: false, illegal: { from: string, event: string } }
```

- The Read of one key moves through absent (no entry), `reading`, then `read` or `unreadable`:
  `want` takes absent to `reading` (`start_read`), and leaves `reading` (`join`), `read` and `unreadable`
  (`none`) as they are. An `answer` for the current generation takes `reading` to `read` when its result
  is ok, else to `unreadable` (`warn` when `warn_key` is new to `warned`, else `none`). `forget_unreadable`
  takes every `unreadable` key back to absent and empties `warned`. `load` gives a fresh `loaded` value,
  generation 1 from `unloaded` or the previous generation plus 1, with every key absent and `warned` empty.
- Illegal, answered `ok = false` and changing nothing: `want`, `answer` and `forget_unreadable` while
  `unloaded`, and an `answer` for the current generation whose key is not `reading` (a port answering twice).
- Properties (`tests/core/placements_machine_spec.lua`, the table written out independently of the machine,
  as `submit_machine_spec` does):
  - no undeclared (holder kind, event) pair is accepted;
  - over generated event sequences, `start_read` is answered at most once per key per generation, which is
    SC-006 and NFR-001 at the machine;
  - a `stale` step returns the Holder unchanged, and no older-generation answer ever yields `warn`, which is
    FR-026 and AS-021;
  - `warn` is answered at most once per `warn_key` between two `load` or `forget_unreadable` steps
    (FR-021, AS-018);
  - after `load` every key is absent, and `warned` is empty, so a new span reads afresh (FR-023, AS-020);
  - `forget_unreadable` changes only `unreadable` keys and `warned` (AS-019);
  - the input Holder is never mutated: each step builds a new value.
- The machine task lands in Phase 3, beside the CT-1 contract task, and imports nothing outside `lookout.core`
  (v1's purity scan, `tests/core/purity_spec.lua`, covers it). The Placements task in Phase 4 depends on it and imports it.
  Nothing calls the machine until Phase 4, which is still W2, so no wave ends with a dead module.

## Invariants

Every entry is `advisory` and unowned in Loom's grammar, by the user's ruling (2026-12-20). Loom's linter does
not read Lua, so no rule can be `checkable`. Loom's owner verification reads only TypeScript and Java
(`engine/src/core/owner-verification/language.ts`), so an owned Lua invariant blocks every Wave Gate as
`unsupported-language`, whatever its tier (ADR-0009). Each rule does have one owner. Its statement names that
owner, every sibling entry point, and the project matrix spec that runs the rule through all of them. That
spec runs in the suite at every task and every Wave Gate. The engine does not verify these invariants;
the matrix specs and review do.

### INV-1: One placement rule for drafts and notes

**Tier:** advisory
**Owner module:** none
**Unowned reason:** Loom's owner verification cannot read Lua (ADR-0009). The real owner, the siblings and the matrix spec are named in the statement and enforced by that project spec.
**Statement:** Every placement of a stored line draft or line note, working-tree notes included, is decided by `lua/lookout/core/placement.lua` (FR-010, AD-3). Its siblings call it and never relocate an anchor themselves: `lua/lookout/orchestrator/placements.lua` from W2; `lua/lookout/orchestrator/branch_review.lua` through `placement.worktree_relocations`; and, in W1 only, `lua/lookout/orchestrator/review.lua` and `lua/lookout/orchestrator/comments.lua`, which from W2 read Placements instead. `core/notes.lua` requires no `core/drafts.lua`. Matrix spec: `tests/matrix/drift_translation_spec.lua`. It has a row per sibling. Its catch-all checks that `relocate`, `relocation` and `place_*` are defined only in `core/placement.lua`, and that from W2 `review.lua` and `comments.lua` call no `placement.place_*` and no `drift.compute`.

### INV-2: Every line translation goes through drift

**Tier:** advisory
**Owner module:** none
**Unowned reason:** Loom's owner verification cannot read Lua (ADR-0009). The real owner, the siblings and the matrix spec are named in the statement and enforced by that project spec.
**Statement:** Every translation of a line, or of a range, from one version of a file to another uses `lua/lookout/core/drift.lua` (`compute`, then `translate_line` or a relocation built on the drift), and changed or deleted lines are never mapped onto other code (FR-053, ADR-0006). Siblings: `lua/lookout/core/mapping.lua`, `lua/lookout/core/placement.lua` (anchor relocation), `lua/lookout/orchestrator/placements.lua` (item drifts) and `lua/lookout/orchestrator/review.lua` (gF, the only direct `drift.translate_line` caller after W1). Matrix spec: `tests/matrix/drift_translation_spec.lua`. It has a translation row per sibling, and its catch-all checks that `drift.translate_line` is called only in `orchestrator/review.lua`.

### INV-3: Every hunk derivation goes through drift's changes

**Tier:** advisory
**Owner module:** none
**Unowned reason:** Loom's owner verification cannot read Lua (ADR-0009). The real owner, the siblings and the matrix spec are named in the statement and enforced by that project spec.
**Statement:** Every derivation of hunks from two versions of lines is built by `lua/lookout/core/hunks.lua` (`from_lines`), on the changes `drift.changes(d)` reports, and no module rebuilds hunks with a loop of its own (FR-011, AD-4). Siblings: `lua/lookout/core/inline.lua` (the inline view), `lua/lookout/orchestrator/overlay.lua` (the overlay) and `lua/lookout/orchestrator/branch_review.lua` (the branch review's live diff), which are the three former loops. Matrix spec: `tests/matrix/drift_translation_spec.lua`. It has a `from_lines` row per sibling, and its catch-all checks that no hunk-rebuilding loop remains. `tests/core/hunks_spec.lua` (AS-010, `from_lines` equals each former loop's output by an oracle property) and `tests/core/drift_spec.lua` (AS-011) hold it at the owner.

### INV-4: Every notification is one clean line

**Tier:** advisory
**Owner module:** none
**Unowned reason:** Loom's owner verification cannot read Lua (ADR-0009). The real owner, the siblings and the matrix spec are named in the statement and enforced by that project spec.
**Statement:** Every message lookout shows goes through `lua/lookout/shell/notify.lua`, as one line with no control character, and any path or reason it quotes is sanitized (AD-8 of v1, NFR-011). Every module that builds message text is its sibling. This plan adds one: `lua/lookout/core/placement.lua` (`unreadable_notice`, the combined warning of FR-021), whose only caller is `lua/lookout/orchestrator/placements.lua`. Matrix spec: `tests/matrix/notify_text_spec.lua`. It has a row for every message, including the combined warning with hostile paths and reasons and the 0/1/n wording rows (SC-004). Its catch-all checks that nothing outside `shell/notify.lua` calls `vim.notify`.

### INV-5: LEFT drafts are posted from the merge base

**Tier:** advisory
**Owner module:** none
**Unowned reason:** Loom's owner verification cannot read Lua (ADR-0009). The real owner, the siblings and the matrix spec are named in the statement and enforced by that project spec.
**Statement:** Where a LEFT draft is posted (the lines GitHub can comment on, and a LEFT comment's file lines) is decided only by `lua/lookout/orchestrator/comments.lua` (`placeable_of`, `file_lines`), from the PR's merge base, whatever view the tab shows (FR-024). Siblings: `lua/lookout/orchestrator/placements.lua`, which never positions a submission, and `lua/lookout/orchestrator/review.lua`, whose narrow, widen and interdiff views never change what is posted. Matrix spec: `tests/matrix/left_positions_spec.lua`. Its narrowed-view and interdiff-view rows check that `s` posts `variables` byte-identical to v1's, read from the merge base. Its catch-all checks that `placeable_of` and `file_lines` appear only in `comments.lua`, and that `placements.lua` names no `submit`, `placeable` or `review_at`.

### INV-6: LEFT drafts are shown on the span base

**Tier:** advisory
**Owner module:** none
**Unowned reason:** Loom's owner verification cannot read Lua (ADR-0009). The real owner, the siblings and the matrix spec are named in the statement and enforced by that project spec.
**Statement:** Where a LEFT draft is shown is decided only by `lua/lookout/orchestrator/placements.lua`, whose LEFT item drift runs from the draft's merge base to the loaded span's base (`span.base`, the whole target's span), as v1's panel did (FR-024, AS-020). Siblings: `lua/lookout/orchestrator/review.lua`, whose panel shows Placements' LEFT placements and whose narrow, widen and interdiff views change only the view, never the span placement reads against. Comments' signs draw RIGHT items only, so they show no LEFT draft. Matrix spec: `tests/matrix/left_positions_spec.lua`. Its narrowed-view and interdiff-view rows check that the panel's LEFT draft lines stay the same literal lines before narrowing, while narrowed, and after widening back. `tests/orchestrator/placements_spec.lua` holds the rule at the owner: LEFT against `span.base`.

### INV-7: Each item drift is read at most once per span

**Tier:** advisory
**Owner module:** none
**Unowned reason:** Loom's owner verification cannot read Lua (ADR-0009). The real owner, the siblings and the matrix spec are named in the statement and enforced by that project spec.
**Statement:** Per loaded span, each item drift (side, commit, path) is read at most once, and concurrent wants join that read (FR-022, NFR-001, SC-006, AS-016). LC-2's machine, `lua/lookout/core/placements_machine.lua`, owns the rule: it answers `start_read` only for a key absent from the current generation. Siblings: `lua/lookout/orchestrator/placements.lua` performs the reads the machine asks for. The three consumers, Review's panel (`lua/lookout/orchestrator/review.lua`) and Comments' signs and note copy `y` (`lua/lookout/orchestrator/comments.lua`), read Placements and from W2 never read an item drift themselves. Matrix spec: `tests/acceptance/placements_spec.lua` (CT-1, through setup). Its AS-015 row has the panel, the signs and `y` agree while the file is read once, and its AS-018 and AS-020 rows show no second read in a span and a fresh read in a new one. The catch-all in `tests/matrix/drift_translation_spec.lua` checks that no module but `placements.lua` computes an item drift. `tests/core/placements_machine_spec.lua` holds the at-most-once property at the owner.

### INV-8: An unreadable item drift is warned once per file and commit per span

**Tier:** advisory
**Owner module:** none
**Unowned reason:** Loom's owner verification cannot read Lua (ADR-0009). The real owner, the siblings and the matrix spec are named in the statement and enforced by that project spec.
**Statement:** When item drifts cannot be read, exactly one warning is said per (path, commit) per loaded span, naming every affected draft and note, until R or FocusGained re-arms it (FR-021, FR-023, AS-017, AS-018, AS-019, AS-022). LC-2's machine, `lua/lookout/core/placements_machine.lua`, owns the rule: it answers `warn` only for a `warn_key` not yet in `warned` and never for an older generation. Siblings: `lua/lookout/orchestrator/placements.lua`, the only module that says the warning (text from `placement.unreadable_notice`). `lua/lookout/orchestrator/review.lua` and `lua/lookout/orchestrator/comments.lua` lose v1's two separate warnings in W2 and say none. Matrix spec: `tests/acceptance/placements_spec.lua` (CT-1, through setup). Its AS-017, AS-018, AS-019 and AS-022 rows show one combined line, none again in the same span, one again after R or FocusGained, and only the unreadable file named. `tests/matrix/background_notice_spec.lua` and `tests/matrix/notify_text_spec.lua` check that the drafts-only and notes-only lines are gone. `tests/core/placements_machine_spec.lua` holds the at-most-once property at the owner.

### INV-9: Stale work is dropped, never drawn

**Tier:** advisory
**Owner module:** none
**Unowned reason:** Loom's owner verification cannot read Lua (ADR-0009). The real owner, the siblings and the matrix spec are named in the statement and enforced by that project spec.
**Statement:** No async answer is drawn, said or signalled into a tab or buffer that has moved on (NFR-006 of v1, FR-026, FR-031, NFR-021). The check is owned by `lua/lookout/async.lua`: `async.view` and the token check in `await` and `all`, from W3. Until then v1's convention holds. Siblings are every flow. View flows: `lua/lookout/orchestrator/review.lua`, `lua/lookout/orchestrator/comments.lua`, `lua/lookout/orchestrator/history.lua`, `lua/lookout/orchestrator/overlay.lua`, `lua/lookout/orchestrator/placements.lua` and ReviewState's fan-out in `lua/lookout/orchestrator/review_state.lua`. Effect flows, which have no path to the screen: the save queue in `lua/lookout/orchestrator/review_state.lua`, plus `lua/lookout/orchestrator/session.lua`, `lua/lookout/orchestrator/object_store.lua`, `lua/lookout/orchestrator/hunk_cache.lua`, `lua/lookout/orchestrator/checkouts.lua`, `lua/lookout/orchestrator/targets.lua`, `lua/lookout/orchestrator/reviewed.lua`, `lua/lookout/shell/git.lua` and `lua/lookout/shell/gh.lua`. Matrix spec: `tests/matrix/stale_work_spec.lua`. Each row holds an async step while its tab or buffer moves on, has a control, and gains the Placements row in W2 (AS-021). From Phase 5 its v1 catch-all 1 (a token call right after each await) is deleted, and CT-2's FR-031 testcases in `tests/acceptance/flow_kinds_spec.lua` take over the structural half of this rule: no token call after an await outside the named sync guards (Comments' `tab_of`, Review's key-dispatch guards), and no `await_current` or `answer_unless_stale`. CT-2 is written RED in Phase 5 and turned green in Phase 6. The stale-work spec keeps the catch-all that checks an effect-flow orchestrator file has no path to the screen. The handler at every flow start is INV-12's rule, and an effect flow answering its caller on a defect is INV-13's.

### INV-10: Approve and Request changes are offered only through allowed_events

**Tier:** advisory
**Owner module:** none
**Unowned reason:** Loom's owner verification cannot read Lua (ADR-0009). The real owner, the siblings and the matrix spec are named in the statement and enforced by that project spec.
**Statement:** Approve and Request changes are impossible on one's own, a merged or a closed PR, in every submission path (FR-055 and NFR-013 of v1). `lua/lookout/core/submit.lua` owns the rule. Its `allowed_events` is the only constructor of a permitted event, and from W3 `permitted_for` and the replace decision `submit.replacement` live there too. Siblings: `lua/lookout/shell/submit_view.lua` offers exactly the issued events; `lua/lookout/orchestrator/comments.lua` posts the chosen event, and from W3 replaces only through `submit.replacement`; and `lua/lookout/core/gh_mutation.lua` sends only an issued event. Matrix spec: `tests/matrix/submit_events_spec.lua`, with a row per sibling; from W3 Comments' row drives the replace through the decision. Its catch-all checks that the event literals and `permitted = true` appear only in `core/submit.lua` (and the event names in `core/review_event.lua`), and from W3 that `permitted_for` exists only in `core/submit.lua`.

### INV-11: A missing object is refetched once

**Tier:** advisory
**Owner module:** none
**Unowned reason:** Loom's owner verification cannot read Lua (ADR-0009). The real owner, the siblings and the matrix spec are named in the statement and enforced by that project spec.
**Statement:** A read that finds its commit missing is refetched exactly once, then answers its object or `object_missing{sha, pr?}`, with one notice the first time. Concurrent misses of one object share that fetch (FR-074 of v1). `lua/lookout/orchestrator/object_store.lua` owns the rule: it holds the recorded OIDs and the serialized fetch queue (ADR-0023). Siblings are the readers whose misses it refetches. This plan moves the item-drift reads from `lua/lookout/orchestrator/review.lua` and `lua/lookout/orchestrator/comments.lua` to `lua/lookout/orchestrator/placements.lua`. The other readers keep their rows: `lua/lookout/orchestrator/hunk_cache.lua`, `lua/lookout/orchestrator/reviewed.lua`, `lua/lookout/orchestrator/review.lua` (its file reads), `lua/lookout/orchestrator/comments.lua` (submission positioning: `placeable_of`, `file_lines`), `lua/lookout/orchestrator/targets.lua`, `lua/lookout/shell/object_buf.lua` and `lua/lookout/shell/fugitive.lua`. Matrix spec: `tests/matrix/object_refetch_spec.lua`. It has a row per reader, plus the owner's rows per ObjectNeed kind and the parallel-miss row. In W2, Comments' placement-read row moves to Placements.

### INV-12: Every flow starts with an error handler

**Tier:** advisory
**Owner module:** none
**Unowned reason:** Loom's owner verification cannot read Lua (ADR-0009). The real owner, the siblings and the matrix spec are named in the statement and enforced by that project spec.
**Statement:** Every asynchronous flow starts as a view flow or an effect flow and is given an error handler, so starting a flow without one is impossible (FR-030, SC-008, AS-027). `lua/lookout/async.lua` owns the rule from W3: `async.view(token, fn, handler)` and `async.effect(fn, handler)` raise when the handler is missing, only `async.lua` calls `coroutine.create`, and Phase 7 deletes `async.run`, the one start that takes no handler. Siblings are the fourteen flow-starting modules. The view flows are in `lua/lookout/orchestrator/review.lua`, `lua/lookout/orchestrator/comments.lua`, `lua/lookout/orchestrator/history.lua`, `lua/lookout/orchestrator/overlay.lua` and `lua/lookout/orchestrator/placements.lua`. `lua/lookout/orchestrator/review_state.lua` starts both kinds: its fan-out is a view flow and its save queue an effect flow. The other effect flows are in `lua/lookout/orchestrator/session.lua`, `lua/lookout/orchestrator/object_store.lua`, `lua/lookout/orchestrator/hunk_cache.lua`, `lua/lookout/orchestrator/checkouts.lua`, `lua/lookout/orchestrator/targets.lua`, `lua/lookout/orchestrator/reviewed.lua`, `lua/lookout/shell/git.lua` and `lua/lookout/shell/gh.lua`. Matrix spec: CT-2's acceptance spec `tests/acceptance/flow_kinds_spec.lua`, written RED in Phase 5 and green from Phase 6. It has an AS-027 or FR-032 testcase per sibling, counting `async.run(` calls and `async.view(` or `async.effect(` calls missing their handler. Its whole-tree AS-027 testcase is the catch-all: no file but `async.lua` calls `async.run` or `coroutine.create`. `tests/async_spec.lua` holds the rule at the owner: a missing handler raises at the start (Phase 5), and from Phase 7 `async` exports no `run` (FR-030).

### INV-13: An effect flow answers its caller even on a defect

**Tier:** advisory
**Owner module:** none
**Unowned reason:** Loom's owner verification cannot read Lua (ADR-0009). The real owner, the siblings and the matrix spec are named in the statement and enforced by that project spec.
**Statement:** An effect flow that answers a caller answers it exactly once, with its result or with `local_failed{op}` when a defect is raised before the answer, and then surfaces the defect; a defect after the answer is surfaced and never answers again, so no caller hangs (FR-032, NFR-021). `lua/lookout/async.lua` owns the rule from W3: `async.answering(cb, op, log)` returns the once-wrapped answer and the handler that answers `local_failed{op}` when nothing has answered yet, then surfaces. Siblings are the eight effect flows that answer a caller, each passing the handler `async.answering` returns: `lua/lookout/orchestrator/session.lua` (which passes its log, so it logs and answers `local_failed{op}` as today), `lua/lookout/orchestrator/object_store.lua` (three flows), `lua/lookout/orchestrator/hunk_cache.lua`, `lua/lookout/orchestrator/checkouts.lua`, `lua/lookout/orchestrator/targets.lua`, `lua/lookout/orchestrator/reviewed.lua`, `lua/lookout/shell/git.lua` and `lua/lookout/shell/gh.lua`. Matrix spec: `tests/matrix/stale_work_spec.lua`, which Phase 6's effect-flow task gives a row per sibling: a port the flow calls raises before the flow answers, and the caller is answered once with `local_failed{op}` and the defect is surfaced once; its control answers the result. The catch-all is CT-2's FR-032 testcase per sibling in `tests/acceptance/flow_kinds_spec.lua`, which also requires each `async.effect(` call's handler to be the second value of an `async.answering(` call in the same module. `tests/async_spec.lua` holds the rule at the owner (Phase 5): a defect before the answer answers once and surfaces, a defect after it only surfaces, and a second answer through the wrapper raises.

---

## Contracts

The acceptance spec is a Lua spec run by `tests/run.lua`; every testcase name starts with the Requirement id
it decides and a colon. Production modules are `require`d inside each `it`. The types file is a `---@meta`
declaration file required by no module; no Export bindings (ADR-0009). Runtime seams follow ADR-0009 and
ADR-0015: the spec performs each seam call itself and support worlds inject no port. CT-2 is a source-scan
contract; its scope note says how these rules apply to it.

### CT-1: Placements per review tab

**Types file:** `lua/lookout/types/placements.lua`
**Acceptance tests:**
- `tests/acceptance/placements_spec.lua` — AS-015, AS-017, AS-018, AS-019, AS-020, AS-021, AS-022, FR-021, FR-022, FR-023, FR-026
**Entry point:** `lua/lookout/init.lua`
**Runtime seams:**
- `setup` (lua/lookout/init.lua: real ports and wiring)
- `nvim_exec_autocmds` (autocmds: FocusGained reads an unreadable item drift again)
- `nvim_cmd` (commands: Review, and the narrowing and widening commands)
- `nvim_feedkeys` (keys: R, y, the panel's narrow key)
- `wait` (vim.wait: the event loop)
**Statement:** Reviews open through `:Review` on a temp repository with a bare origin (`tests/acceptance/support/review_world.lua`, `comments_world.lua`); drafts and notes are seeded on disk at older commits; the git shim's log (`LOOKOUT_FAKE_GIT_LOG`) counts the reads of each (commit, path); the captured `vim.notify` is observed, with the panel, the signs and the unnamed register.
- **One read, one answer (AS-015, FR-022):** 3 drafts and 2 notes at commit C on path P: the panel, the signs and `y` agree on every placement, and P is read once from C for the span.
- **Combined warning (AS-017, FR-021):** with P's content at C deleted from the repository and the origin, exactly one line `lookout: 2 drafts and 1 note on src/auth.lua written at <sha7> are outdated, as how that file changed since could not be read (<why>); R reads it again`; the 3 line items are outdated, a file draft is not. Wording rows: `1 draft … is outdated`, `3 notes … are outdated`, `1 draft and 2 notes …`.
- **Once per span (AS-018):** another sign refresh and panel redraw in the same span: no second line, no second read.
- **Read again (AS-019, FR-023):** R and FocusGained each read it again: restored at the origin it places by the drift; still gone, the one line shows again.
- **New span (AS-020):** R reads every item drift afresh; narrowing to a commit and widening back read none and change no placement.
- **Stale (AS-021, FR-026):** the read held by `LOOKOUT_SLOW_GIT` while the tab closes, or while R loads a new span: no warning, no sign, no panel line from it.
- **Per file (AS-022):** two files at one commit, one unreadable: only its items are outdated and one line names it.
- **Controls that must fail without Placements:** the v1 build shows two lines (drafts, then notes) for AS-017 and reads P twice for AS-015.

### CT-2: Flow kinds in every flow-starting module

**Types file:** none
**No types reason:** The contract decides the structure of shipped source, not a new interface: the runtime's types (`async.view`, `async.effect`, `async.answering`) are built and unit-tested by Phase 5's runtime task, and no consumer implements against a frozen declaration.
**Acceptance tests:**
- `tests/acceptance/flow_kinds_spec.lua` — AS-027, FR-031, FR-032
**Entry point:** `lua/lookout/async.lua`
**Statement:** W3's structural rules (SC-008) are decided as a contract, so the scans exist before the code they judge and Phase 6, which builds that code, turns them green. The user's fifth-pass ruling allows this ("make it a contract Phase 6 turns green"). It replaces the interview's "no W3 contract" answer for these scans only; the budgets stay with the manifest checks (Summary). The spec is a set of source scans over the shipped modules that start asynchronous flows. It uses the existing `architecture.source` tokenizer and `support.source_scan`, with no new support module, so it collects on the Phase 5 tree. Its scanner is written inline, in the spec. There is one testcase per module and rule, each named `<ANCHOR>: <module> …`. The testcases are listed below.
- **View-flow modules** (`orchestrator/review.lua`, `orchestrator/comments.lua`, `orchestrator/history.lua`, `orchestrator/overlay.lua`, `orchestrator/placements.lua`):
  - `AS-027: <module> starts every flow through async.view(token, fn, handler)`. It counts `async.run(` calls (must be 0) and `async.view(` calls missing their third argument (must be 0).
  - `FR-031: <module> checks no lookout.Token after an await`. It finds:
    - no token call (`live()`, `current()`, `token()`, `.current()`) in the statements that follow an `async.await` or `async.all` inside a flow;
    - no `await_current` and no `answer_unless_stale`.
    The sync guards outside any flow are named as exceptions: Comments' `tab_of` and Review's key-dispatch guards. This testcase takes over from v1's stale-work catch-all 1, including Comments' awaits that no stale-work row drives (the composer's read, the resolve toggle, `y`, and the claim, settle and my-reviews query).
- **Effect-flow modules** (`orchestrator/session.lua`, `orchestrator/object_store.lua`, `orchestrator/hunk_cache.lua`, `orchestrator/checkouts.lua`, `orchestrator/targets.lua`, `orchestrator/reviewed.lua`, `shell/git.lua`, `shell/gh.lua`):
  - `FR-032: <module> runs its flows as async.effect with the handler async.answering returns`. It counts 0 `async.run(` calls and 0 `async.effect(` calls missing their second argument. Each `async.effect(` call's handler must be the second value of an `async.answering(` call in the same module, so every effect flow that answers a caller answers it on a defect (INV-13).
  - "No path to the screen" is not judged here. It stays in `tests/matrix/stale_work_spec.lua` (INV-9), green throughout.
- **`orchestrator/review_state.lua`:**
  - `FR-032: review_state.lua's save queue is an async.effect flow with a handler`;
  - `FR-031: review_state.lua's fan-out runs as async.view on the tab's token, with no token call after a store answer`.
- **Whole tree:**
  - `AS-027: no file but lua/lookout/async.lua calls async.run or coroutine.create, so no flow starts without a handler`.
  - It is anchored to AS-027, not FR-030, so that it is due at Phase 6's gate. FR-030 completes in Phase 7, when `async.run` is deleted. Its last piece is the `tests/async_spec.lua` case Phase 7 adds: `async` exports no `run`.
- **Not vacuous:** each per-module testcase first asserts that the module exists and starts at least one flow. Each FR-031 testcase also asserts that the module has at least one await.
- **RED on the Phase 5 tree, by construction:**
  - Every listed module still starts its flows through `async.run`, and the view-flow modules and review_state still call their token after awaits. On v1's convention, `orchestrator/placements.lua`, which Phase 4 writes, does too. So every testcase fails.
  - Observing that RED proves the frozen scanner detects the real hand checks and `async.run` calls in real code.
  - Phase 6 turns each module's testcases green as its task converts that module, and the whole-tree testcase once all of them have.
- **Scope note:** ADR-0015's production-path rule is for behaviour contracts. CT-2 decides the structure of shipped source, so:
  - its entry point is the runtime whose two constructors the scans require;
  - its "production path" is the source the scanner reads;
  - it declares no runtime seams.

---

## Owned rules (project-suite matrix specs)

This table records each changed row of the project's matrix specs. A Task that changes a sibling updates its
matrix row.

**Decision (user, 2026-12-20, after plan alignment).** The rules this refactor creates or reshapes are
declared as `## Invariants`, one rule each, as split after the fourth alignment pass (user: "Re-run to
split"): INV-1 placement; INV-2 line translation; INV-3 hunk derivation; INV-4 one-line notifications; INV-5
LEFT drafts posted from the merge base; INV-6 LEFT drafts shown on the span base; INV-7 read once; INV-8 warn
once.
- Each is `**Tier:** advisory` with `**Owner module:** none`, and its `**Unowned reason:**` is ADR-0009's:
  Loom's owner verification reads only TypeScript and Java, so an owned Lua invariant would block every
  Wave Gate as `unsupported-language`.
- Each statement names the real owner, the siblings and the matrix spec, which enforces the rule at every
  gate.
- This deviates from Loom's guidance, which reserves `none` for rules that have no owner. The user accepted
  that deviation knowingly, so a reviewer who objects to `none` here is pointed to this record.
- The same ruling covers every rule this plan owns. The three v1 owned rules this plan extends are declared
  the same way (coordinator, applying the user's decision, 2026-12-20): INV-9 stale work dropped, INV-10
  Approve and Request changes only through `allowed_events`, and INV-11 a missing object refetched once.
- Sixth alignment pass (user: "Add INV-12, last loop"): the flow-handler rule had no invariant of its own,
  and its checks sat inside INV-9. It is declared the same way, split in two because it bundled two rules:
  INV-12, every flow starts with an error handler (FR-030), and INV-13, an effect flow answers its caller
  even on a defect (FR-032, NFR-021). INV-9 now states only stale work.
- Every row of this table is therefore also one or more `INV-N`. Its drift row is INV-2 and INV-3, its LEFT
  row INV-5 and INV-6, its placement row INV-1, and its two flow rows INV-12 and INV-13. INV-7 and INV-8
  have no table row; CT-1's acceptance spec is their matrix.
  The table remains the record of what each phase changes in each matrix spec.
- Audit for bundled rules, done with the split: INV-1, INV-4 and INV-9 to INV-13 each state one rule.
  INV-11's statement was narrowed to the refetch rule; the separate routing rule, that every object read goes
  through the ObjectStore, is v1's ADR-0022, which this plan leaves unchanged.

| Rule | Owner | Siblings (after this plan) | Matrix spec | Changes |
|---|---|---|---|---|
| Every line translation and hunk derivation uses drift (FR-053, FR-011, AD-6) | `lua/lookout/core/drift.lua` | `core/mapping.lua`, `core/placement.lua` (replaces anchor, drafts, notes, branch_review's pure half), `core/hunks.lua` (`from_lines`), `core/inline.lua`, `orchestrator/overlay.lua`, `orchestrator/branch_review.lua`, `orchestrator/placements.lua`, `orchestrator/review.lua` (gF) | `tests/matrix/drift_translation_spec.lua` | W1: rows for placement and from_lines; catch-all adds: `drift.translate_line` is called only in `orchestrator/review.lua`; W2: Placements row |
| One placement rule for drafts and notes (FR-010) | `lua/lookout/core/placement.lua` | `orchestrator/placements.lua` (W2), `orchestrator/branch_review.lua` (`worktree_relocations`); W1 interim: `review.lua`, `comments.lua` | `tests/matrix/drift_translation_spec.lua` | W1: catch-all: `relocate`/`relocation`/`place_*` defined only in `core/placement.lua`; `core/notes.lua` requires no `core/drafts`; W2: `review.lua`, `comments.lua` call no `placement.place_*` and no `drift.compute` (they read Placements) |
| Stale work is dropped, never drawn (NFR-006) | `lua/lookout/async.lua` (`view`, `await`'s check) | view flows: `review.lua`, `comments.lua`, `history.lua`, `overlay.lua`, `placements.lua`, ReviewState's fan-out; effect flows: `review_state.lua` (save queue), `session.lua`, `object_store.lua`, `hunk_cache.lua`, `checkouts.lua`, `targets.lua`, `reviewed.lua`, `shell/git.lua`, `shell/gh.lua` | `tests/matrix/stale_work_spec.lua` | W2: Placements row (AS-021); Phase 5 (runtime task): catch-all 1, v1's "call the token right after each await", is deleted with its scanner fixtures, because CT-2's FR-031 testcases (`tests/acceptance/flow_kinds_spec.lua`) decide from then on that no token call follows an await outside Comments' `tab_of` and Review's key-dispatch guards. Catch-all 2, "no path to the screen", stays green unchanged over the same orchestrator files, its list renamed from the exemptions to the effect-flow orchestrators plus `branch_review` and `interdiff` |
| Every flow starts with an error handler (FR-030, SC-008; INV-12) | `lua/lookout/async.lua` (`view`, `effect`) | the fourteen flow-starting modules: `review.lua`, `comments.lua`, `history.lua`, `overlay.lua`, `placements.lua`, `review_state.lua` (both kinds), `session.lua`, `object_store.lua`, `hunk_cache.lua`, `checkouts.lua`, `targets.lua`, `reviewed.lua`, `shell/git.lua`, `shell/gh.lua` | `tests/acceptance/flow_kinds_spec.lua` (CT-2) | Phase 5: written RED (an AS-027 or FR-032 testcase per sibling; whole-tree catch-all: no `async.run` or `coroutine.create` outside `async.lua`); `tests/async_spec.lua`: a missing handler raises. Phase 6: green. Phase 7: `async` exports no `run` |
| An effect flow answers its caller even on a defect (FR-032, NFR-021; INV-13) | `lua/lookout/async.lua` (`answering`) | `session.lua`, `object_store.lua` (three flows), `hunk_cache.lua`, `checkouts.lua`, `targets.lua`, `reviewed.lua`, `shell/git.lua`, `shell/gh.lua` | `tests/matrix/stale_work_spec.lua` | Phase 6 (effect-flow task): a defect row and its control per sibling; catch-all: CT-2's FR-032 testcases require each `async.effect(` handler to come from `async.answering` |
| Approve and Request changes only through `allowed_events` (FR-055) | `lua/lookout/core/submit.lua` | `shell/submit_view.lua`, `orchestrator/comments.lua` (through `submit.replacement`), `core/gh_mutation.lua` | `tests/matrix/submit_events_spec.lua` | W3: Comments' row drives the replace through the decision; catch-all: `permitted_for` exists only in `core/submit.lua` |
| Every notification is one clean line (AD-8) | `lua/lookout/shell/notify.lua` | adds `core/placement.lua` (`unreadable_notice`) | `tests/matrix/notify_text_spec.lua` | W2: rows for the combined line with hostile paths and reasons |
| LEFT drafts are shown on the span base, posted from the merge base (FR-024) | `lua/lookout/orchestrator/comments.lua` (`file_lines`, `placeable_of`) | `orchestrator/placements.lua` (shows LEFT drafts on `span.base`, never positions), `orchestrator/review.lua` (narrow, widen, interdiff views) | `tests/matrix/left_positions_spec.lua` (NEW) | Phase 3: narrowed and interdiff rows plus catch-all, observed green on the W1 tree; Phases 4 and 6 keep them green with their expected literals unedited |
| Missing objects refetch once (FR-074, AD-22) | `lua/lookout/orchestrator/object_store.lua` | Comments' placement read moves to `placements.lua` | `tests/matrix/object_refetch_spec.lua` | W2: the row moves |

---

## Implementation Phases

Each phase ends with a **Completes** line: the FR and AS ids whose last piece it builds. Every task's suite
must stay green except two sets of acceptance testcases. CT-1's are excused from the Phase 3 freeze until
Phase 4 turns them green; CT-2's from the Phase 5 freeze until Phase 6 does. Loom's expected-RED rule excuses
exactly those (Verification), and nothing else. Both red windows sit inside one user wave, between its user
gates, so every user gate sees a fully green suite (SC-001, NFR-022). The CT-1 contract task belongs to
**Phase 3**, not Phase 1: W1's user gate (after Phase 2) requires a fully green suite (SC-001).
Phase 1's groups are disjoint, both in files and in what they call: the worktree rule takes the buffer's
diff as input, so it does not wait on the hunk task (Component Design).

**Every phase's gate** runs the three wave-scope manifest checks in Verification, in order:
`project:suite`, `project:suite-seed2` and `project:latency`. Together they hold, at every phase, FR-002
(the v1 suite), FR-003 and NFR-002 (latency at the declared budgets), and NFR-003 and SC-012 (each run within
1.10 times its add7b10 wall time). They also run the stale-work matrix (SC-011), which is inside `--all`. A
phase whose gate fails any check with an unexcused failure is not done. Each **Gate** line below names what
that phase most risks.

### Phase 1: W1 pure rules and hunk primitive (no dependencies)

Tasks run in parallel, one per group; they touch disjoint files.
- Move git's parsers to `core/git_parse.lua`; replace `tests/shell/git_spec.lua`'s parser cases with
  plain-string cases in `tests/core/git_parse_spec.lua` (FR-004, AS-001).
- Move gh's mutation classification to `core/gh_mutation.lua` and its readers to `core/gh_parse.lua`; prove
  `time.parse_utc` equals `epoch` by property, then delete `epoch`; an oracle property (former classifiers kept
  in the test) proves AS-002.
- Move `parse_saved`, `overlay`, `winners` to `core/store_parse.lua` / `core/store_merge.lua`; the store-writes
  matrix stays byte-identical (AS-003, SC-005).
- Move the relay, thread and target rules out of `wiring/integrations.lua` (FR-007; FR-050 unchanged).
- Move `foreign_blame` to `core/history.lua` and the real-path resolution to `shell/fugitive.lua` (FR-008,
  FR-051).
- Add `drift.changes` and `hunks.from_lines`; delete the loops in `branch_review.lua`, `core/inline.lua`,
  `orchestrator/overlay.lua`; oracle properties for AS-010 and AS-011; matrix catch-all on `translate_line`.
- Move `worktree_files`' pure rule to `core/review.lua` (FR-008). `review.worktree_file` takes a loaded
  buffer's lines and diff as input. `orchestrator/review.lua` keeps computing that diff with
  `branch_review.diff`, and the worktree task neither calls `hunks.from_lines` nor edits `branch_review.lua`.
  That keeps it independent of the hunk task, which is what makes this phase's groups disjoint.
- LC-1: `unmatched` returns `next`; Comments' `reconcile` uses it; properties (AS-033, AS-034). The same task
  deletes the trial transition and creates `tests/architecture/refactor_spec.lua` with SC-010's scan
  (Lifecycles, LC-1), so the scan lands with the change it judges.
- **Files:** `lua/lookout/core/git_parse.lua`, `lua/lookout/shell/git.lua`, `tests/core/git_parse_spec.lua`, `tests/shell/git_spec.lua`, `lua/lookout/core/gh_mutation.lua`, `lua/lookout/core/gh_parse.lua`, `lua/lookout/core/time.lua`, `lua/lookout/shell/gh.lua`, `tests/core/gh_mutation_spec.lua`, `tests/core/gh_parse_spec.lua`, `tests/core/time_spec.lua`, `tests/shell/gh_spec.lua`, `lua/lookout/core/store_parse.lua`, `lua/lookout/core/store_merge.lua`, `lua/lookout/shell/store.lua`, `tests/core/store_parse_spec.lua`, `tests/core/store_merge_spec.lua`, `tests/shell/store_spec.lua`, `lua/lookout/core/relay_item.lua`, `lua/lookout/core/threads.lua`, `lua/lookout/core/target.lua`, `lua/lookout/wiring/integrations.lua`, `tests/core/relay_item_spec.lua`, `tests/core/threads_spec.lua`, `tests/core/target_spec.lua`, `tests/wiring/integrations_wiring_spec.lua`, `lua/lookout/core/history.lua`, `lua/lookout/shell/fugitive.lua`, `lua/lookout/wiring/history.lua`, `tests/core/history_spec.lua`, `tests/shell/fugitive_spec.lua`, `tests/wiring/history_wiring_spec.lua`, `lua/lookout/core/drift.lua`, `lua/lookout/core/hunks.lua`, `lua/lookout/core/inline.lua`, `lua/lookout/orchestrator/overlay.lua`, `lua/lookout/orchestrator/branch_review.lua`, `lua/lookout/types/mapping.lua`, `tests/core/drift_spec.lua`, `tests/core/hunks_spec.lua`, `tests/core/inline_spec.lua`, `tests/matrix/drift_translation_spec.lua`, `lua/lookout/core/review.lua`, `lua/lookout/orchestrator/review.lua`, `tests/core/review_spec.lua`, `tests/orchestrator/review_worktree_spec.lua`, `lua/lookout/core/submit_machine.lua`, `lua/lookout/types/submit.lua`, `lua/lookout/orchestrator/comments.lua`, `tests/core/submit_machine_spec.lua`, `tests/architecture/refactor_spec.lua`
- **Gate:** the three checks. The hunk derivation (`hunks.from_lines`, used by the inline view and the overlay)
  is on the edit-remap (30 ms) and buffer-entry paths that `project:latency` measures. SC-010's scan runs
  inside both suite runs and must pass.
- **Completes:** FR-004, FR-005, FR-006, FR-007, FR-008, FR-011, FR-036, AS-001, AS-002, AS-003, AS-010, AS-011, AS-012, AS-033, AS-034, SC-010

### Phase 2: W1 one placement rule and the rename (depends on Phase 1)

- Create `core/placement.lua` from `core/anchor.lua`, `drafts.relocation`/`place`/`place_all`, `notes.place` and
  branch_review's pure half; delete `core/anchor.lua`; `core/notes.lua` stops requiring `core/drafts`; the
  outdated relocation carries `cause`. Review, Comments and BranchReview call it. Property AS-006: a line draft
  and a line note with the same anchor and item drift get the same placement; AS-007, AS-008, AS-009 cases.
- Rename `lookout.DraftDrift` to `lookout.ItemDrift` everywhere. Add the SC-007 scan to
  `tests/architecture/refactor_spec.lua`, which Phase 1 created. `tests/architecture/source_spec.lua` stays
  the tokenizer's own unit spec.
  - The scan reads `lua/`, `tests/`, `doc/` and `README.md`. By design it excludes `CONTEXT.md`, whose Item
    drift _Avoid_ entry names the retired term, and `docs/adr/` (historical ADR text). These are the
    exemptions of AS-013 and SC-007 as amended (spec change log, 2026-12-20).
  - It builds the searched name by concatenation (`"Draft" .. "Drift"`), so its own source never matches.
  - It is not vacuous: it asserts that it read at least one file under each scanned root.
- Add the SC-009 scan (`tests/architecture/core_tests_spec.lua`, Component Design) over `MOVED_RULE_SPECS`.
  The task that creates `tests/core/placement_spec.lua` writes it, because that is the last moved rule's
  spec W1 creates, so every listed file exists when the scan first runs.
- Correct `CONTEXT.md`: Item drift's _Avoid_ keeps DraftDrift, as its retired name, and that is the only
  mention left (the scan above excludes `CONTEXT.md`, so this entry stays); the Stale work
  _Mechanics_ line names the review document's save queue as the tab-started effect flow and the submission
  as a view flow that ends with its tab (FR-034). ADR-0006 is not touched here: AD-4's ADR task in Phase 7
  owns every ADR-0006 change, the current-state mentions included (ADR text is outside SC-007's scan).
- **Gate (W1 user gate):** the three checks. They are the two SC-001 runs at their wall-time budgets, the
  stale-work matrix inside them, and the latency specs at declared budgets. Add the type checker (AS-014).
- **Files:** `lua/lookout/core/placement.lua`, `lua/lookout/core/anchor.lua`, `lua/lookout/core/drafts.lua`, `lua/lookout/core/notes.lua`, `lua/lookout/orchestrator/branch_review.lua`, `lua/lookout/orchestrator/review.lua`, `lua/lookout/orchestrator/comments.lua`, `lua/lookout/types/mapping.lua`, `lua/lookout/types/comments.lua`, `tests/core/placement_spec.lua`, `tests/core/anchor_spec.lua`, `tests/core/drafts_spec.lua`, `tests/core/notes_spec.lua`, `tests/orchestrator/branch_review_spec.lua`, `tests/matrix/drift_translation_spec.lua`, `tests/acceptance/mapping_spec.lua`, `tests/harness/source_scan_spec.lua`, `tests/architecture/refactor_spec.lua`, `tests/architecture/core_tests_spec.lua`, `CONTEXT.md`
- **Completes:** FR-009, FR-010, FR-012, AS-004, AS-005, AS-006, AS-007, AS-008, AS-009, AS-013, AS-014, SC-007, SC-009

### Phase 3: W2 Placements contract (depends on Phase 2)

- CT-1's contract task: write `lua/lookout/types/placements.lua` and `tests/acceptance/placements_spec.lua`;
  observed failing on the W1 tree, then frozen. Every testcase name starts with its anchor and a colon
  (`AS-017: …`), so the Wave Gate can classify it, because an unanchored testcase is never excused. Every
  testcase must be collected: the file loads, and any module it requires exists on the W1 tree. A file that
  fails to collect is no behavioural RED, and Loom refuses it. Each testcase waits on events both trees
  produce (the tab's `LookoutReviewChanged`, the git shim's log settling, the captured notifications after
  the panel draws), then asserts. None waits for the W2 outcome itself, so a RED testcase fails by
  assertion in about the time a GREEN one takes. A wait that ran to its 5,000 ms limit on every testcase
  would spend the 1.10x wall-time budget on the contract alone.
- The FR-024 positioning rows (a second task, in parallel): write `tests/matrix/left_positions_spec.lua`
  (Component Design). It must be observed **green** on the W1 tree, because its expected panel lines and
  posted bytes are v1's. Phase 4 must keep it green without editing its expected literals.
- LC-2's machine task (a third task, in parallel): write `lua/lookout/core/placements_machine.lua`, its types
  file `lua/lookout/types/placements_machine.lua` and `tests/core/placements_machine_spec.lua` with every
  LC-2 property (Lifecycles). It is a pure core module with no caller until Phase 4.
- **Gate:** the three checks, judged by Loom's expected-RED rule (Verification). `project:suite` and
  `project:suite-seed2` run `--all`, which collects `tests/acceptance/placements_spec.lua`. Its testcases fail
  by design. The Wave Gate observes that RED in the same JUnit reports, stamps the Acceptance Freeze, and
  excuses each check's non-zero exit only if every failing testcase in that report is a collected, anchored,
  pending CT-1 testcase. No skip, filter or exclusion is added. Any other failure fails the gate, including
  one in `left_positions_spec.lua`, which must pass. No production path changes in this phase (the LC-2
  machine has no caller yet), so the checks also re-confirm the W1 baseline that later phases are judged
  against.
- **Files:** `lua/lookout/types/placements.lua`, `tests/acceptance/placements_spec.lua`, `tests/matrix/left_positions_spec.lua`, `lua/lookout/core/placements_machine.lua`, `lua/lookout/types/placements_machine.lua`, `tests/core/placements_machine_spec.lua`
- **Completes:** none

### Phase 4: W2 Placements (depends on Phase 3)

- Build `orchestrator/placements.lua` on LC-2's machine: it imports `core/placements_machine`, and every
  Holder change is a machine step. Its unit spec runs on the shared fake ObjectStore: one read per
  (side, commit, path) per span, joins (AS-016), the 50% read count where panel and signs place the same
  items (SC-006, NFR-001), LEFT against `span.base` (FR-024), working-tree notes (FR-025), waiting while
  `unloaded`, a span changed mid-read (the old value's read lands in its own `reads`, its waiters re-place over
  the new value, and its failure warns nothing), warnings once per (path, commit) and re-armed by
  `forget_unreadable`, and first ranges read only through `first_range` (`placed` captures nothing).
- Add `placement.span_of` (both union variants; a review span with neither head nor root raises) and
  `placement.unreadable_notice` with the wording matrix.
- Review keeps `t.first_ranges` and its `remember_ranges`, now called when the span loads, in `relocate`
  before apply (as v1), and first in its ReviewState subscriber. The AS-009 cases in `review_spec` hold the
  moved marks unchanged.
- Review builds one per tab and hands it in the ReviewHandle (FR-020); delete Review's and Comments' drift
  code listed in File Structure; Comments' signs and `y` read it. Turn CT-1 green.
- Update the notify-text, background-notice, stale-work and object-refetch matrix rows, `doc/lookout.txt`
  (FR-027), `CONTEXT.md`'s Placements _Mechanics_.
- `tests/matrix/left_positions_spec.lua` stays green, unedited (FR-024: submission positioning stays on the
  merge base).
- **Gate (W2 user gate):** the three checks. Placements sits on the panel's path (500 ms), the first file
  diff (1 s) and the signs drawn on buffer entry, all of which `project:latency` measures.
- **Files:** `lua/lookout/orchestrator/placements.lua`, `lua/lookout/core/placement.lua`, `lua/lookout/orchestrator/review.lua`, `lua/lookout/orchestrator/comments.lua`, `lua/lookout/types/review.lua`, `lua/lookout/types/comments.lua`, `tests/orchestrator/placements_spec.lua`, `tests/core/placement_spec.lua`, `tests/orchestrator/review_spec.lua`, `tests/orchestrator/comments_spec.lua`, `tests/matrix/notify_text_spec.lua`, `tests/matrix/background_notice_spec.lua`, `tests/matrix/stale_work_spec.lua`, `tests/matrix/object_refetch_spec.lua`, `doc/lookout.txt`, `CONTEXT.md`
- **Completes:** FR-020, FR-021, FR-022, FR-023, FR-024, FR-025, FR-026, FR-027, FR-041, AS-015, AS-016, AS-017, AS-018, AS-019, AS-020, AS-021, AS-022

### Phase 5: W3 flow runtime, the replace decision and the flow-kinds contract (depends on Phase 4)

- Add `async.view`, `async.effect`, `await`/`all` with `dispose`, `on_stale`, `surface`, `answering` beside
  `async.run` (kept for this phase so nothing breaks); unit-test every rule in `tests/async_spec.lua`,
  including a counting token. A view flow calls its token exactly once per awaited answer, for an `await`
  and for each answer of an `all`, so the runtime's cost stays the one token call that Security & NFR Notes
  claim. `async.answering` cases: a defect before the answer answers `local_failed{op}` once through the
  wrapper, then surfaces; a defect after the answer surfaces and does not answer again; a flow answering twice
  through the wrapper raises at the second call.
- Add `submit.replacement` and move `record_of`, `typed_body`, `permitted_for` into `core/submit.lua`; cases
  and properties for every answer; the `replace` answer's record and plan equal the current flow's for the
  same inputs (an oracle of today's Comments code kept in the test, AS-030).
- The runtime task also deletes the stale-work catch-all 1 (v1's "call the token right after each await") and
  its scanner fixtures from `tests/matrix/stale_work_spec.lua`, because CT-2 supersedes it. It renames
  catch-all 2's list (no path to the screen) from the exemptions to the effect-flow orchestrators plus
  `branch_review` and `interdiff`, with the same files, so catch-all 2 stays green. Catch-all 1 cannot
  stay: every Phase 6 conversion deletes the token calls it requires.
- CT-2's contract task (a third task, in parallel): write `tests/acceptance/flow_kinds_spec.lua` (Contracts,
  CT-2). It is observed failing on this phase's tree, then frozen. Every testcase name starts with its
  anchor and a colon. The file requires only `architecture.source`, `support.source_scan` and the scanned
  files, all of which exist on this tree, so it collects.
- **Gate:** the three checks, judged by Loom's expected-RED rule (Verification). `--all` collects
  `tests/acceptance/flow_kinds_spec.lua`, and every CT-2 testcase fails by design. The Wave Gate observes
  that RED and stamps CT-2's Acceptance Freeze. It excuses a check's non-zero exit only if every failing
  testcase is a collected, anchored, pending CT-2 testcase. Any other failure fails the gate. The new runtime
  has no callers yet, so these checks are also the baseline Phase 6's conversions are judged against. The
  scan spec adds milliseconds to each suite run, well inside the 1.10x budget.
- **Files:** `lua/lookout/async.lua`, `tests/async_spec.lua`, `tests/matrix/stale_work_spec.lua`, `lua/lookout/core/submit.lua`, `lua/lookout/types/submit.lua`, `tests/core/submit_spec.lua`, `tests/acceptance/flow_kinds_spec.lua`
- **Completes:** FR-035

### Phase 6: W3 flows converted (depends on Phase 5)

Tasks run in parallel, one per group in File Structure (Review; Comments and the replace; History, Overlay
and Placements; effect flows). Each deletes every token call after an await in its files, the "nil/false
when stale" returns that only carried staleness, and any helper that took a `live` parameter for it.
- Review: `open` starts its view flow on the new key's token; resolve's and `with_checkout`'s pins are
  released through `dispose`/`on_stale` until the tab owns them; `refresh` releases its re-resolved target by
  `dispose`.
- Comments: submission is a view flow on `h.current` with a handler that ends its LC-1 run and surfaces; the
  replace asks `submit.replacement` twice.
- ReviewState: the save queue is an effect flow; its fan-out is a view flow on the tab's token (AS-025).
- Session, ObjectStore, HunkCache, Checkouts, Targets, Reviewed, shell/git, shell/gh: effect flows whose
  handler is the one `async.answering` returns. Session passes its log, so it logs and answers
  `local_failed{op}` as today. The same task gives `tests/matrix/stale_work_spec.lua` INV-13's rows: per
  effect flow, a port it calls raises before it answers, and the caller is answered once with
  `local_failed{op}` while the defect surfaces once; each row has a control that answers the result. No other
  Phase 6 task edits that spec.
- `tests/matrix/left_positions_spec.lua` stays green, unedited: the replace now goes through
  `submit.replacement`, and its positions must not move.
- Each task turns its own modules' CT-2 testcases green (`tests/acceptance/flow_kinds_spec.lua`, frozen; no
  task edits it). The whole-tree AS-027 testcase turns green once every task has converted its modules.
  While CT-2 is red the per-task regression run is waived, so each task is judged at this phase's gate.
- **Gate:** the three checks. CT-2's testcases are due here, so every one must pass: no `async.run` or
  `coroutine.create` outside `async.lua`, a handler at every flow start, every effect handler from
  `async.answering`, and no token call after an await (SC-008, INV-12, INV-13). INV-13's new stale-work rows
  must pass too. Every flow on a budgeted path now runs through `async.view` or `async.effect`: overlay marks on
  buffer entry and edit remap, the panel, the first file diff, and the index refresh through Session. A
  runtime regression fails here, before Phase 7 deletes `async.run`.
- **Files:** `lua/lookout/orchestrator/review.lua`, `tests/orchestrator/review_spec.lua`, `tests/orchestrator/review_dispatch_spec.lua`, `lua/lookout/orchestrator/comments.lua`, `tests/orchestrator/comments_spec.lua`, `tests/matrix/submit_events_spec.lua`, `lua/lookout/orchestrator/history.lua`, `lua/lookout/orchestrator/overlay.lua`, `lua/lookout/orchestrator/placements.lua`, `tests/orchestrator/history_spec.lua`, `tests/orchestrator/overlay_spec.lua`, `tests/orchestrator/placements_spec.lua`, `lua/lookout/orchestrator/review_state.lua`, `lua/lookout/orchestrator/session.lua`, `lua/lookout/orchestrator/object_store.lua`, `lua/lookout/orchestrator/hunk_cache.lua`, `lua/lookout/orchestrator/checkouts.lua`, `lua/lookout/orchestrator/targets.lua`, `lua/lookout/orchestrator/reviewed.lua`, `lua/lookout/shell/git.lua`, `lua/lookout/shell/gh.lua`, `tests/orchestrator/review_state_spec.lua`, `tests/shell/git_spec.lua`, `tests/shell/gh_spec.lua`, `tests/matrix/stale_work_spec.lua`
- **Completes:** FR-031, FR-032, FR-034, FR-042, AS-023, AS-024, AS-025, AS-026, AS-027, AS-028, AS-030, AS-031, AS-032, SC-008

### Phase 7: W3 removal and docs (depends on Phase 6)

- Delete `async.run`, and add the case that judges the deletion to `tests/async_spec.lua`: `async` exports
  no `run`, only `view`, `effect`, `await`, `all`, `on_stale`, `surface` and `answering` (FR-030). No other
  scan lands here. SC-010's scan landed in Phase 1 and SC-007's in Phase 2, and CT-2 (AS-027, FR-031,
  FR-032, SC-008) was written in Phase 5 and turned green in Phase 6.
- `CONTEXT.md`'s Stale work _Mechanics_ names `async.view` / `async.effect`. `README.md` and `doc/lookout.txt`
  describe no async convention, so W3 changes neither. `doc/lookout.txt`'s only change is Phase 4's (FR-027).
- ADR tasks (decompose's final wave), one per AD, each owning only its files:
  AD-5 writes `docs/adr/0028-view-and-effect-flows.md` and adds ADR-0002's status line
  (`docs/adr/0002-coroutine-async-generation-tokens.md`, FR-033);
  AD-1 writes `docs/adr/0029-placements-one-per-review-tab.md`;
  AD-2 writes `docs/adr/0030-pure-rules-in-the-functional-core.md`;
  AD-3 writes `docs/adr/0031-one-placement-rule-and-the-item-drift.md`;
  AD-4 amends `docs/adr/0006-drift-line-translation-primitive.md`, the only task that touches it;
  AD-6 amends `docs/adr/0005-exactly-once-submission.md` (FR-037).
- **Gate (W3 user gate):** the three checks, plus CI on the 4 configurations before merge (SC-002).
- **Files:** `lua/lookout/async.lua`, `tests/async_spec.lua`, `CONTEXT.md`, `docs/adr/0028-view-and-effect-flows.md`, `docs/adr/0002-coroutine-async-generation-tokens.md`, `docs/adr/0029-placements-one-per-review-tab.md`, `docs/adr/0030-pure-rules-in-the-functional-core.md`, `docs/adr/0031-one-placement-rule-and-the-item-drift.md`, `docs/adr/0006-drift-line-translation-primitive.md`, `docs/adr/0005-exactly-once-submission.md`
- **Completes:** FR-001, FR-002, FR-003, FR-030, FR-033, FR-037, FR-040, FR-050, FR-051, FR-052, NFR-002, NFR-003, AS-029, AS-035, AS-036, AS-037, SC-012 (FR-003, NFR-002, NFR-003 and SC-012 are also held at every earlier phase's gate; this is their last)

---

## Testing Strategy

The rule for every move: write the core test first (red against a missing function), move the rule, delete the
edge copy of its cases in the same task. Where an equality "with the former behaviour" is required, the former
code lives only in the test file as an oracle. New property tests run at the default case count; the second gate
run raises it to 300.

| Component | Unit Tests | Integration Tests | Property Tests |
|-----------|-----------|-------------------|----------------|
| core/git_parse | every parser from plain strings: framing, CRLF, NUL fields, renames and copies, unborn HEAD, detached HEAD, localized-free failures | `tests/shell/git_spec.lua` keeps process, timeout and object_missing probes only | NUL/LF framing round-trips over generated fields |
| core/gh_mutation, gh_parse, time | each ending (answered, refused, rate_limited, undecided, timed_out, failed), rejection per thread, posted review and comment validity, logged_in_as variants | `tests/shell/gh_spec.lua` keeps process and timeout cases | classification equals the oracle over generated answers (AS-002); parse_utc equals the former epoch |
| core/store_parse, store_merge | parse_saved drops per section and item; overlay; winners | `store_writes_spec` byte-identity unchanged (SC-005) | merge through the core equals the former shell path (AS-003) |
| core/relay_item, threads, target | the moved cases | `integrations_wiring_spec` keeps wiring cases; relay acceptance unchanged (FR-050) | relay_diff covers exactly the overlapping hunks |
| core/history foreign_blame | none, foreign, same, linked worktree | fugitive pick with a symlinked repository | — |
| core/review worktree rule | candidates, skip unchanged buffer, edited diff | `review_worktree_spec` keeps the reads | a deleted file is never a candidate |
| drift.changes, hunks.from_lines | edge pairs (empty, all added, all deleted, trailing deletion) | inline, overlay and branch-review goldens unchanged (AS-012) | AS-010 against the three oracle loops; AS-011 |
| core/placement | anchor capture and relocation, unreadable, the per-kind entry points (file items take no drift, line items require one), worktree notes with a captured and an uncaptured first range, worktree relocations, span_of over both variants and the raising shape, unreadable_notice wording matrix | drift_translation matrix rows | AS-006; any changed or deleted anchored line → outdated, never placed on other code (AS-007) |
| LC-1 | next on every step; replace carries replacing{record}, wait carries unknown{wait_until} | comments' reconcile | AS-034; next ~= "none" iff unmatched; replace iff queried_at >= settle_until |
| LC-2 placements machine | each event from each holder kind; the illegal steps; fresh holder per load | — (pure) | no undeclared transition; start_read at most once per key per generation; stale answers change nothing and never warn; warn at most once per warn_key between load/forget; load empties reads and warned; inputs never mutated |
| Placements | read counts per (side, commit, path), joins, spans, LEFT base, worktree notes through first_range, waiting while unloaded, warn once and re-arm, a read answering for an older generation (holder unchanged, warns nothing, waiters re-place over the current value) | CT-1 acceptance; stale-work, notify-text, background-notice, object-refetch rows | read count ≤ 1 per key over generated item sets (SC-006) |
| async runtime | view ends silently at a stale await (async and sync answers), dispose and on_stale order, effect completes, handler required, defect to handler with traceback, double answer raises; a counting token sees exactly one call per awaited answer; answering's wrapper answers once (defect before the answer: one local_failed; after: surfaced only) | stale-work matrix rows and controls (AS-029) | random interleavings of answers and token drops: a flow resumes only while current |
| Refactor scans (`tests/architecture/refactor_spec.lua`) | SC-010 (Phase 1): fixtures, v1's `transition(...).ok` probe flagged, a bound step branched on `next` clean; SC-007 (Phase 2): the name built by concatenation, so the spec never matches itself | SC-010 over `lua/lookout/orchestrator/` (comments.lua still calls `transition` and reads `.next`); SC-007 over `lua/`, `tests/`, `doc/`, `README.md`, with `CONTEXT.md` and `docs/adr/` excluded by design | — |
| CT-2 flow kinds (`tests/acceptance/flow_kinds_spec.lua`) | the RED observation on the Phase 5 tree is the scanner's proof: it detects the real `async.run` calls and token checks after awaits; per-module "starts at least one flow" and "has an await" assertions keep it from passing vacuously | per module: AS-027 (view flows through `async.view` with a handler), FR-031 (no token call after an await, named sync guards excepted), FR-032 (effect flows through `async.effect`, each handler from `async.answering`); whole tree: no `async.run` or `coroutine.create` outside `async.lua`; green from Phase 6 | — |
| SC-009 scan (`tests/architecture/core_tests_spec.lua`) | fixtures: each forbidden require, process, buffer and temporary-file spelling is flagged; an allowed spec is clean; a missing listed spec fails | the real `MOVED_RULE_SPECS` and their allowed helpers, scanned | — |
| FR-024 positioning rows (`tests/matrix/left_positions_spec.lua`) | catch-all: `placeable_of`/`file_lines` only in comments.lua; placements.lua names no positioning | narrowed and interdiff views with LEFT drafts: panel lines unchanged, posted `variables` byte-identical, positions read from the merge base (green from Phase 3 on) | — |
| Latency budgets (v1 CT-13, CT-14, CT-15) | — | `project:latency` at every phase gate: `overlay_latency_spec`, `review_latency_spec`, `session_spec`'s budget share, at the declared budgets (load factor 1) | — |
| submit.replacement | each answer; asked twice keeps v1's I/O order | `submit_events_spec`, `tests/acceptance/submit_spec.lua` unchanged | `replace`'s record and plan equal the oracle's (AS-030) |

---

## Security & NFR Notes

- **Security:** No new trust boundary. The combined warning's path and reason are sanitized to one line
  (NFR-011) through `core/text`; the notify-text matrix holds it. Writes are unchanged (NFR-010).
- **Performance:** Placements halves item-drift reads where panel and signs place the same items (NFR-001).
  The runtime check is one token call per awaited answer, pinned by `tests/async_spec.lua`'s counting token.
  Every phase gate runs the v1 latency specs at their declared budgets (`project:latency`: buffer entry 50 ms
  cached and 300 ms on a miss, edit remap 30 ms, panel 500 ms, first file diff 1 s, index refresh 2 s, p95 over
  20 samples on the v1 benchmark world, NFR-002 and FR-003). Both suite runs are killed at 1.10 times their
  add7b10 wall time (NFR-003, SC-012). Oracle and property tests use the default case count, so the budget holds.
- **Reliability:** Effect flows always answer their caller through `async.answering`, including on a defect
  (NFR-021); a view flow ends in a result, a silent stale end (with its cleanups) or a surfaced error.

---

## Verification

Every Loom phase gate (Phases 1 to 7) runs these wave-scope manifest checks. The engine runs a manifest's
checks one after another under the operator's shell environment, and fails a check it kills at `timeoutMs`.
Each check pins its own environment with `env`, so a variable left set in the shell cannot change what the
check measures.

**"0 failures" means 0 failures the Wave Gate does not excuse.** Loom's acceptance rule (Loom
`docs/verification.md`, Acceptance Contracts; `judgeAcceptance` in the engine) excuses a check's non-zero
exit only when every failing testcase in its JUnit report is a collected, anchored contract testcase that
is still pending. That covers two windows:
- CT-1: RED in its contract wave (Phase 3), pending until the wave that completes its anchors (Phase 4).
- CT-2: RED in Phase 5, pending until Phase 6.
Nothing else is excused: a failure in any other spec, a due contract testcase (CT-1 from Phase 4, CT-2 from
Phase 6), an uncollected or unanchored acceptance file, or a run killed at `timeoutMs`, which writes no
report. `scripts/loom-test.ts` is each check's last step (it runs `tests/run.lua` and exits with its code),
which is the shape the rule requires: the report is the whole verdict. The same rule waives the per-task
regression run while a contract is red, so Phase 3 to Phase 6 tasks are judged by these gate checks. No
exclusion, skip or filter is added for either contract, so each contract wave still proves RED, and the wave
after it proves GREEN, on the same `--all` run.

1. **`project:suite`** (SC-001 run 1, SC-011, FR-002, NFR-003):
   `env -u LOOKOUT_SEED -u LOOKOUT_PROPERTY_RUNS LOOKOUT_WAIT_MS=5000 bun scripts/loom-test.ts --junit .loom/completion-reports/suite.junit.xml --all`.
   0 unexcused failures (above). `timeoutMs` = ⌊1.10 × B1⌋, where B1 is this exact command's wall time at
   add7b10 on the gate machine. The kill is the wall-time budget, and it fails closed, because a killed run
   writes no JUnit report and so is never excused.
2. **`project:suite-seed2`** (SC-001 run 2, NFR-003):
   `env LOOKOUT_WAIT_MS=5000 LOOKOUT_SEED=20261219 LOOKOUT_PROPERTY_RUNS=300 bun scripts/loom-test.ts --junit .loom/completion-reports/suite-seed2.junit.xml --all`.
   0 unexcused failures. `timeoutMs` = ⌊1.10 × B2⌋, measured the same way.
3. **`project:latency`** (FR-003, NFR-002):
   `env -u LOOKOUT_WAIT_MS bun scripts/loom-test.ts --junit .loom/completion-reports/latency.junit.xml tests/acceptance/overlay_latency_spec.lua tests/acceptance/review_latency_spec.lua tests/acceptance/session_spec.lua`.
   0 failures. With `LOOKOUT_WAIT_MS` unset, `support.budget.load()` is 1, so `tests/support/bench.lua` judges
   every p95 against the declared v1 budget: buffer entry 50 ms cached and 300 ms on a miss, edit remap 30 ms,
   panel 500 ms, first file diff 1 s, index refresh 2 s, and CT-15's budget share. Inside runs 1 and 2 the same
   specs judge at 3.3 times the budget, which is why this separate run exists. It runs last, after the suite
   runs, on an otherwise idle machine. `timeoutMs` 600000.
4. The type checker in the gate reports no new diagnostics after the rename (AS-014), at the W1 gate and later.
5. CI's 4 configurations green on the PR before merge (SC-002).
6. Manual: open a PR review with a draft and a note at an older commit whose file is unreadable; one combined
   line appears; R after restoring it places both.

**Prerequisites (operator, before Tasks are populated):**
- The schema-2 `.loom/verification-manifest.json` with JUnit-writing suite, acceptance and affected runners is
  already installed (ADR-0009). Change its `checks` to the three above: replace `project:suite`'s args and
  `timeoutMs`, and add `project:suite-seed2` and `project:latency` with `scope: "wave"`, `executable: "env"` and
  a `required-file` report at the JUnit path each names.
- Measure B1 and B2 before the first phase gate. Make a worktree at add7b10
  (`git worktree add ../lookout.nvim-baseline add7b10`), fetch its test dependencies
  (`scripts/fetch-test-deps.sh`), then run each command three times on the gate machine with nothing else
  running, and take the median wall time. Record B1, B2 and the two `timeoutMs` values in the PR description,
  so SC-012 is auditable, then remove the worktree.
- The thirteen `## Invariants` are advisory and unowned (ADR-0009), so none needs a lint rule file, an owner
  obligation or a mutation run. Loom's linter does not read Lua, so no lint rules are written. The existing
  `affectedRunner` serves the stop checks as before.
