# ADR-0027: Illegal states are unrepresentable in the cross-module ADTs

## Status
Accepted (2026-12-14)

## Context
Lookout's modules pass a small set of values between each other: errors, review targets, stored items and documents, drafts, object needs, submission claims and outcomes, `:Review` commands and the per-tab `Review`. Each value has states that must never mix. A merged PR has a merger and no checkout. A draft on lines has to be relocated before it is drawn. A document written by a newer lookout must never be saved over. A quiet error must never notify. Only an open PR has a last-reviewed head (ADR-0020).

If these values are records with optional fields, every consumer has to check which combination it was given. One consumer that forgets will render a wrong header, send an event GitHub refuses, or overwrite a file it could not read. The panel, the submit path and the store each consume several of these values. The spec also asks for goldens and property tests per state, and a test can only enumerate states that have names.

Lua has no static checker in this project's CI. The types are LuaLS `---@meta` declarations in `lua/lookout/types/` (ADR-0009, ADR-0015), so a "type" here is a declared shape plus whatever code and tests enforce it.

## Options Considered

1. **Tagged unions declared once per contract, each variant carrying exactly its own fields, built by named constructors**
   - Pros: Each state has a `kind`, so dispatch tables, goldens and property tests enumerate it. A field that exists only in one state cannot be read in another. A single constructor per union holds the invariant in one place.
   - Cons: There are more declared types and more `kind` literals. LuaLS cannot derive a union of literals, so some literal lists are repeated by hand. In Lua, "does not type" is enforced by constructors and tests, not by a compiler.

2. **Flat records with optional fields, checked at use**
   - Pros: Fewer declarations. Adding a field is cheap.
   - Cons: Every consumer re-checks, and one that forgets fails silently (for example `merged_by` read on an open PR). Tests cannot list the states, because the states are implicit.

3. **Unions only at the trust boundaries (gh and store parsing), plain records inside**
   - Pros: Less ceremony in the functional core.
   - Cons: The parsed shape is lost as soon as it crosses the next module. The bad combinations that matter (an unplaced line draft reaching submission, an interdiff without a baseline) arise inside the core, not at the boundary.

## Decision
**Each type crossing a module boundary is a union whose variants carry exactly their own fields. It is declared once in its contract's types file, and unions with an invariant beyond their shape have a single constructor.**

- **Errors** (`types/errors.lua`, ADR-0007): `Error = QuietError | LoudError`, told apart only by `result.split`. LC-2's `IndexState`/`IndexEvent` carry the narrow half (ADR-0018).
- **PRs and targets** (`types/target.lua`):
  - `PrDetail{core: PrCore, state: PrState}`, with `PrState = open | merged{merged_by, merged_at} | closed{closed_by, closed_at}`.
  - `Actor = user{login} | unknown`. `core/gh_parse.lua` reads GitHub's null merger or deleted author as `unknown`.
  - `ReviewTarget` has six variants. The PR variants `OpenPrTarget{pr, mode}`, `MergedPrTarget` and `ClosedPrTarget` hold the state-free `PrCore`, so base and head are only `pr.base_oid`/`pr.head_oid`.
  - `core/target.lua`'s `of_detail` is the only constructor of `PrTarget`. It dispatches on `d.state.kind` and raises on a state outside `PrState`.
- **Commands** (`types/target.lua`): `ReviewCommand = open{request} | pick | worktree | refresh | close | done | invalid{text, usage}` and `TargetRequest = default | pr | commit{rev: RevArg} | since{rev?}`. `orchestrator/targets.lua`'s `RESOLVE` table has one entry per request kind, which makes `targets:resolve` total. It raises on anything else.
- **Review** (`types/review.lua`):
  - `ReviewedHead = tracked{ref: none | at_head | behind{baseline}, recorded} | untracked`. It is `tracked` iff the target is `open_pr`: `Review` is `OpenPrReview` or `UntrackedReview` (since #29), and only the first has a `tracked` head and an `interdiff` view. `core/review.lua`'s `new` is the only constructor. R's next review comes from `with_target`, which refuses a target of another kind, or `rebuilt`; no orchestrator puts one together itself.
  - `with_ref`, `recorded` and `cas_old` raise on an untracked review.
  - `ReviewView = full | narrowed{sha} | interdiff{baseline}`. `decide` asks for `interdiff` only from a `behind` ref, and no view is entered until its files are read: `with_view` then applies view and files together.
  - `Byline` has one variant per target kind (ADR-0019). Only `OpenPrByline` carries the checkout, and the reviewed head: `Review.reviewed.ref` itself, never a `Baseline?` read off it.
  - `ReviewEffect` is closed.
- **Store** (`types/store.lua`, ADR-0004, ADR-0026):
  - Every section's items are `Live*Item{deleted = false, value} | Tombstone`.
  - `Loaded = writable{doc} | readonly{doc, reason = newer_schema | unparseable}`. `shell/store.lua` answers every write to a `readonly` file with its refusal.
  - `ReviewKey = pr | commit | branch{name, hash8} | since{branch, hash8, from}` is built only by `repo.review_key` and rendered only by `repo.key_string`, which raises on a key `review_key` could not have built.
- **Drafts and notes** (`types/comments.lua`):
  - `Draft = FileDraft | LineDraft`, with `LineDraft = LineDraftOne | LineDraftRange | SuggestionDraft`. A suggestion's `side` admits `"RIGHT"` only.
  - `PlacedDraft = file{draft} | lines{draft, relocation}` comes from `core/placement.lua` (`place_file_draft`, `place_line_draft`, `place_drafts`), so drawing, the panel and planning never see an unplaced line draft. `Note`/`PlacedNote` mirror this shape, and relocation is never stored (ADR-0006).
- **ObjectNeed** (`types/overlay.lua`, ADR-0022): `pr | oids | pr_oids`, never empty.
  - `core/object_need.lua` is the only builder. `oids`/`pr_oids` answer `local_failed` for an empty or non-SHA list and copy the input, so the caller cannot empty the need later.
- **Submission** (`types/submit.lua`, ADR-0005):
  - `SubmissionClaim = new | replace{expected_id}`.
  - `ClaimOutcome = claimed | record_exists | record_changed | drafts_changed`, each carrying the fresh `doc`.
  - `SubmissionSettle = posted | rejected`.
  - `PermittedEvent{event, permitted = true}` is built only by `submit.allowed_events`. `submit.plan` and `core/gh_mutation.lua` accept it only through `submit.is_permitted`.

Consumers dispatch on `kind` through tables keyed by the closed set. A kind outside the set raises as a defect (as `of_detail`, `allowed_events` and `RESOLVE` do), so it never falls through to a default branch. The tables over the review target's kinds are built by `core/target_kind.lua`'s `total`, which also raises, as the module loads, when a table misses a kind or names another (issue #2).

## Consequences

**Positive:**
- Tests and goldens enumerate the states by name:
  - `tests/core/review_spec.lua` has a property test that the reviewed head is tracked iff the target is `open_pr`, plus a well-formedness assertion that `interdiff` occurs only behind a tracked ref.
  - `tests/core/gh_parse_spec.lua` reads a null merger as `unknown`.
  - `tests/core/object_need_spec.lua` checks that an empty list is refused.
- Several wrong states cannot be built through the constructors at all:
  - a merged PR in an `open_pr` target
  - a quiet `fail` in LC-2
  - a save over a newer-schema file
  - a hand-built or edited submit event
- A field is read only from its own variant, so a header or a mutation never has to ask whether a field is present.

**Negative:**
- The static check is partial. CI runs LuaLS over `lua/` and refuses only diagnostics beyond those `scripts/typecheck-baseline.txt` records, and LuaLS does not tie one field of a variant to another. So enforcement still comes from the sole constructors, the raising dispatch tables and the tests, and a module that builds a variant literal by hand may be caught only by review or by a test that reaches it.
- `kind` literals are repeated by hand. `ReviewTargetKind` repeats `ReviewTarget`'s six kinds, `Byline`'s variants and `core/target_kind.ALL`, and only the FR-020 kinds testcase in `tests/acceptance/target_spec.lua` stops them drifting apart. ADR-0007 notes the same cost for `QuietKind`/`LoudKind`.
- Where the build departs from the plan:
  - The plan had `interdiff` derive its range from the one `Baseline` in `Review.reviewed`. As built, `ReviewView.interdiff` carries a copy of that `Baseline`, taken from the `behind` ref when `decide` asks for it. The view is self-contained, but the same baseline is held twice: `with_ref` moves the view along with the ref, and `review_spec`'s well-formedness check holds the two equal over every reachable review.
  - `PermittedEvent` is checked by identity (a weak-keyed table of issued values), not only by its `permitted = true` field, which the plan did not specify. A copied event is refused even when its fields are equal.
- More declarations and constructors to maintain. Adding a state means a contract revision of the types file plus a new ADR that amends this one, never an ad hoc optional field.
