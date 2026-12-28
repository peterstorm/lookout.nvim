# ADR-0034: One value for what a review tab has loaded, and one owner of which load wins

## Status
Accepted (2026-12-28). Refines [ADR-0028](0028-stale-work-ends-at-the-await.md): which of a live tab's loads is the newest.

## Context
A review tab in `orchestrator/review.lua` held what it had read of its target in six fields: `full` and `full_files` (the whole target), `span` and `diffs` (the current view), `commits`, and `listing` (whether the files were being read, unreadable or read). Every place that changed one had to change the others with it. Nothing said that `full_files` is nil exactly when `listing` is `unreadable`, or that `span` is the whole target's in the full view.

Which of two loads wins was decided by five counters (`seq.target`, `view`, `show`, `asked`, `adopted`) beside `loading` and `opening`, compared by hand after each await.

One combination was wrong. A commit's files are read, then listed with the blobs of the whole target. If an `R` meanwhile found a pushed head that could not be read, the whole target was gone by then, and the late answer raised instead of being dropped: the read used the tab's fields after its await, before anything compared the counter.

## Options Considered

1. **One union for what is loaded, and one module for which load wins (chosen)**
   - Pros: A state that cannot be is not written, and each transition is a pure function with its own test. The order of loads is tested without a review.
   - Cons: Two more modules beside Review.

2. **A state machine for the whole tab, in core**
   - Pros: Every event of a tab in one place.
   - Cons: A tab's flows await reads, and draw between them. Splitting each into events would undo ADR-0002's flows for one orchestrator only.

3. **Keep the fields, and set them in one helper**
   - Pros: The smallest change.
   - Cons: The combinations stay writable, and the reads after an await stay possible.

## Decision
**`t.loaded` is one closed union, changed only by `core/review_loaded`. `t.loads` (`orchestrator/review_loads`) alone says which load is the latest.**

- **What is loaded.** `reading`, `unreadable`, `placing` (the files are read, the drafts and notes not yet placed) or `read`. The last two carry `whole`, the target's span, files, diffs, contents and commits, and `view`, the span and diffs of the current view. In the full view `view` is `whole` itself, so an edit of a branch review's file is in both at once.
- **Which load wins.** `target()`, `view(asked)` and `pane()` each answer a function that tells whether that load is still the latest of its kind. Reading the target again ends a view being read. `ask()` and `take(ask)` order the runs of `R` and `:Review worktree`.
- **A view's read never looks at the target.** It answers how the view's files follow from the target's, as a function. `enter_view` calls it on the target as it is by then, and only once the read is known to be the latest.
- **What is not in it.** A head being recorded and an edit being taken are work under way, not something loaded: `review_record` and `review_edits` hold them (ADR-0035).

## Consequences

**Positive:**
- The late answer to a commit's or an interdiff's files after a failed reload changes and says nothing (`tests/orchestrator/review_dispatch_spec.lua`).
- A key pressed while a pushed head is read finds no files of the head before it, though that panel is still on screen.

**Negative:**
- After an await a flow must still ask whether it is the latest. Forgetting to is not caught by a scan, as ADR-0028 notes of its own guards.
