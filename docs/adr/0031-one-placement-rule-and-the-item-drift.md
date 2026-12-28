# ADR-0031: One placement rule and the Item drift

## Status
Accepted (2026-12-24). Builds on ADR-0006, whose decision is unchanged.

## Context
A stored draft or note names lines of the content it was written on. To show it, lookout has to say where it stands on the content the tab loaded: on its own lines, on the lines its unchanged code moved to, or nowhere, because its code changed. CONTEXT.md calls that answer a placement. FR-053 forbids putting an item on code it was not written about.

ADR-0006 made `core/drift.lua` the only line translation. The rule built on it, from an anchor to a placement, was spread over four modules. `core/anchor.lua` captured and relocated anchors. `core/drafts.lua` decided what an item written on the loaded content, or one with an unreadable drift, becomes. `core/notes.lua` required `core/drafts.lua` to reach that rule. `orchestrator/branch_review.lua` held the pure rules for notes on the working tree. A change to one part could place notes differently from drafts, and the rules for notes depended on the rules for drafts.

Two smaller problems came with this. The input to placement was named `DraftDrift`, although notes are placed through it too. And an `outdated` result did not say whether the code had changed or could not be read, although the user is told different things in the two cases.

## Options Considered

1. **One pure module that owns placement, with a cause on `outdated` (chosen)**
   - Pros: Drafts and notes go through one function, so they cannot be placed differently by accident. The notes rules no longer depend on the drafts rules. The working-tree rules are tested without an orchestrator.
   - Cons: The module holds two ways of placing: through an item drift, and by content for working-tree notes. Every caller and test of the old functions has to move.

2. **Keep `core/anchor.lua` and add a facade over it**
   - Pros: A smaller change. Existing callers of `capture` and `relocate` stay as they are.
   - Cons: Two modules for one rule, with `relocate` in one and the unreadable case in the other.

3. **A separate `unreadable` placement kind beside `outdated`**
   - Pros: The two cases differ by `kind`, as other unions do (ADR-0027).
   - Cons: Every consumer that treats both alike needs a new branch, and one that forgets it reads a `range` that is not there. The panel treats them alike: both are listed as outdated with the code they were written on.

## Decision
**`lua/lookout/core/placement.lua` is the only rule for where a stored draft or note stands on the loaded content. A line item written at a commit is placed through a `lookout.ItemDrift`, and an outdated relocation carries its cause.**

- **The Item drift** (`lua/lookout/types/mapping.lua`, beside the anchor and relocation types) is what placing an item needs to know about the content it was written on:
  - `head`: it is the loaded content.
  - `drift{drift}`: it reached the loaded content by this `Drift`.
  - `unreadable`: that drift could not be read.
- **The relocation** is `anchored{range}`, `drifted{range}` or `outdated{cause}`, where `cause` is `changed` or `unreadable`. An outdated relocation has no range, so there is no line to draw it on by mistake.
- **The rule** is `relocation(anchor, item_drift)`:
  - `head` anchors the item on its own lines.
  - `drift` goes to `relocate`, which maps `drift.translate_range`: `same` to `anchored`, `moved` to `drifted`, anything else to `outdated` with cause `changed`. A drift whose old side is too short to hold the anchor also gives `changed`.
  - `unreadable` gives `outdated` with cause `unreadable`, never the stored lines.
  - A missing or unknown item drift raises.
  - `relocate` stays exported, and the matrix spec tests it directly. Items go through `relocation` or a `place_*` function, but nothing stops a new caller from skipping them.
- **One entry point per kind of item.**
  - `place_line_draft` and `place_line_note` require an item drift, and both answer through `relocation`.
  - `place_file_draft` and `place_file_note` take none, because a file item stands on its file.
  - `place_drafts` places a list, asking for each line draft's item drift by its own side, commit and path.
- **Working-tree notes** have no commit for a drift to run from, so they take no item drift.
  - `place_worktree_note` checks the note's code against the content at its stored range. It is `anchored` where the tab first saw it, `drifted` elsewhere, and `outdated` (`changed`) once its code is not there. When the tab has no content for the file, as for one deleted in the working tree, nothing is checked: the note keeps its stored range, `anchored` or `drifted` (FR-064).
  - `worktree_relocations` answers the `put_note` changes that move a note's stored range with its code, using `relocate` and `core/drift`.
- **What is written back.** A placement is not stored as such, but two flows store a new range. Review applies the changes of `worktree_relocations`. The note copy (`y`), in the review of a commit or a catch-up, moves a drifted commit note to its new lines and to the commit reviewed.
- **`capture`** builds an anchor from a file's lines. It moved here from `core/anchor.lua`, which is deleted.
- **Callers.**
  - `core/placements_machine.lua` (`placed`) places a review tab's drafts and notes, for the tab's Placements ([ADR-0029](0029-placements-one-per-review-tab.md)). It leaves out a line item that has no place on the span, or whose item drift is not read yet.
  - `orchestrator/branch_review.lua` and `orchestrator/review.lua` call only `worktree_relocations`.
  - `core/drafts.lua` and `core/notes.lua` call `capture`, and `stands_on` to resume an item by where it stands now, never by its stored lines. `orchestrator/comments.lua` does not require the module.
  - `core/notes.lua` also starts, resumes and rebases notes, and renders the copy. It does not require `core/drafts.lua`.
- **Who reads the cause.** The note copy (`y`; `core/notes.follow`) counts the notes whose cause is `unreadable`, and Comments says so. The combined warning does not read it, although the plan expected it to. `core/placements_machine.lua` takes the warning from its own unreadable reads, because it also needs the error, and it warns per path and commit rather than per item.
- **Submission positions are not placements.** Where a LEFT draft is posted is counted on the PR's merge base, the base GitHub diffs against. `file_lines` and `placeable_of` in `orchestrator/comments_reads.lua` read it there, whatever view the tab shows. Where the same draft is shown is a placement, on the base of the span the tab loaded. `core/placement.lua` never decides what is posted.
- **Enforcement.**
  - `tests/core/placement_spec.lua` has the property that a line draft and a line note with the same anchor and item drift get the same placement, and that no item is placed on lines that do not hold its code.
  - `tests/matrix/drift_translation_spec.lua` checks placement against `translate_range` on shared edit scripts. Its catch-alls fail if `relocate`, `relocation` or a `place_*` function is defined outside `core/placement.lua`, or if `core/notes.lua` requires `core/drafts.lua`. `place_of` in `core/store_merge.lua` is exempt: it names a lost item's path and line, and places nothing.
  - `tests/architecture/refactor_spec.lua` fails if code, tests or `:help` use the retired names.
  - `tests/matrix/left_positions_spec.lua` holds submission positions to the merge base in the narrowed and interdiff views.

This follows [ADR-0030](0030-pure-rules-in-the-functional-core.md): the rule is pure, and reading the item drifts stays in the orchestrator.

## Consequences

**Positive:**
- Drafts and notes written at a commit share one rule, so a fix or a new case reaches both.
- "Written on the loaded content" and "could not be read" are different values. A failed read cannot pass for an unmoved item that is placed through an item drift.
- A consumer that only cares that an item is outdated checks `kind` and ignores `cause`. One that explains it reads `cause` and keeps no count or flag of its own beside the placement.
- The working-tree rules are tested with plain line lists, with no buffer or git.

**Negative:**
- Working-tree notes follow the same principle by a different path: their code is compared at a stored range that moves with it. The shared-placement property does not cover them. They have their own properties and matrix rows.
- Nothing checks types statically (ADR-0027). The guards are the raise on a bad item drift and the source scans. The scan finds the placement functions by name, so a second rule under another name would pass it.
- `cause` has two values and one reader today. A third reason for an item to be outdated needs a change to the type and a look at that reader.
- The unreadable fact is held twice for a tab: as the cause on each item, and as the read's error in the placements machine. Both come from the same read, so they agree, but a change to how a failed read is recorded has to keep them so.
- An unreadable item is listed among the outdated ones although its code may be unchanged. The warning tells the user why, and R or regaining focus reads the item drift again.
