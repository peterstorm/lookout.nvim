# lookout.nvim

Human-driven review of GitHub pull requests inside Neovim, plus a passive overlay of open PRs on any
branch. This file is the ubiquitous language: code, tests, docs and conversation use these words.

## Language

### Where stored items stand

**Review document**:
The one stored record of a review: its drafts, notes, viewed marks, refused replies and submission records.
_Avoid_: review file (that is its on-disk form), store
_Mechanics_: one JSON file per review (ADR-0004), held per tab by the ReviewState (ADR-0024).

**Draft**:
A review comment not yet submitted to GitHub, on a file, a line, a range or as a suggestion, written at a commit on one side of the diff.
_Avoid_: pending comment

**Note**:
A local comment on a target that has no PR, never sent to GitHub.
_Avoid_: local draft, annotation

**Anchor**:
The lines a draft or note was written on, with a snapshot of their code.
_Avoid_: position, location

**Loaded content**:
The file contents a review tab shows: the head and base of the span it loaded, or the working tree for a branch review.
_Avoid_: current file

**Drift**:
How one version of a file's lines became another, as line changes. The one primitive every line translation goes through (AD-6).
_Avoid_: diff (a diff is what git reports for a PR), delta

**Item drift**:
What placing a stored item needs to know about the content it was written on: it is the loaded content, it reached the loaded content by a drift, or that drift could not be read.
_Avoid_: DraftDrift (the retired name: notes are placed through an item drift too)

**Placement**:
Where a stored draft or note stands on the loaded content: anchored (its own lines), drifted (its code moved, unchanged) or outdated.
_Avoid_: position, relocation (a relocation is the result inside a placement)
_Mechanics_: computed from the anchor and its item drift, never stored (AD-6). Any changed or deleted anchored line makes the item outdated, never re-placed on different code.

**Outdated**:
A line draft or note whose code is gone from, or rewritten in, the loaded content, or whose item drift could not be read.
_Avoid_: stale (stale means a tab's async work no longer applies), orphaned

**Placements**:
A review tab's one owner of placement: it reads each item drift once for the span the tab loaded, places every draft and note from them, and says in one line per file and commit how many drafts and notes are outdated because an item drift could not be read.
_Avoid_: drift cache, placement service
_Mechanics_: built by Review when a tab opens and handed to Comments through the ReviewHandle, as the ReviewState is (`orchestrator/placements.lua`). Items are placed on the whole target's span, so narrowing to a commit, widening back and the interdiff read nothing and move nothing. Placements asked for before the first span is loaded wait for it. `forget_unreadable` (on R or FocusGained) lets the item drifts that could not be read be read again, and said again; a newly loaded span reads every item drift afresh. Placements and item drifts are never stored: they go with the span or the tab.

### Reading a pull request's objects

**Lease**:
What a holder of a pull request's pinned objects has: letting go of it, once, lets git prune them again.
_Avoid_: unpin (nobody but the holder can end a pin)
_Mechanics_: answered by the ObjectStore's `pin`, handed on by Targets with the target it resolved, and held by the review tab until it closes.

### Asynchronous work

**Stale work**:
An answer that arrives for a buffer or review tab that has since moved on (left, re-entered, closed or reloaded) and so must not be drawn (NFR-006).
_Avoid_: outdated (that is a placed item), cancelled (stale work is dropped; its process still runs)
_Mechanics_: a view flow (`async.view`) is started with its tab's or buffer's token; `lua/lookout/async.lua` checks that token as each awaited answer arrives and ends the flow at the first await with a stale one, so no flow checks it by hand. The submission is a view flow too: it ends with its tab, even after its claim was won. A gh post already started still completes, and the record stays live for the next submit to reconcile, which keeps exactly-once (ADR-0005). An effect flow (`async.effect`) runs to its end whatever the tab does. The review document's save queue is one (ADR-0024), because the user's edits outlive the tab. So is a git or GitHub call: it always answers, and a view flow that awaits it drops the answer when it is stale.

## Relationships

- A **Review document** holds many **Drafts** and **Notes**; each line **Draft** or **Note** has exactly one **Anchor**.
- A **Placement** is computed from one **Anchor** and one **Item drift**.
- One **Item drift** per (side, commit, path) for the tab's span: every line **Draft** and **Note** written at that commit on that side of that file shares it.
- A review tab has exactly one **Placements**; Review's panel, Comments' signs and, in a commit's review, the note copy (`y`) all read it.
- Drawing a placement is a view flow, so a **Placement** read for a closed tab is **Stale work**; storing an edit is an effect flow and is never dropped.

## Example Dialogue

> **Dev:** "A **Draft** was written at the PR's previous head. Where do its signs go after a push?"
> **Domain expert:** "**Placements** reads the **Item drift** of that file from the draft's commit to the loaded head, once. If the **Anchor**'s lines moved but are unchanged, the **Placement** is drifted and the sign goes to the new lines; if any line changed, the draft is **Outdated** and shows in the panel's Outdated block."
> **Dev:** "And if git cannot read the old file?"
> **Domain expert:** "Then the **Item drift** is unreadable, every line **Draft** and **Note** placed through it is **Outdated**, and **Placements** tells the user in one line, naming how many of each and why. It says nothing more for that file and commit until R or FocusGained reads it again."

## Flagged Ambiguities

- "drift" was used both for the line-change primitive and for the per-item read through git: resolved, the primitive is a **Drift**, what an item is placed through is an **Item drift**.
- "stale" was used both for an outdated draft and for async work whose tab moved on: resolved, items are **Outdated**; "stale" is only the token sense (ADR-0002).
