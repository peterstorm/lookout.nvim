# ADR-0029: Placements, one per review tab, built by Review and handed to Comments

## Status
Accepted (2026-12-24)

## Context
A stored draft or note is written at one commit and shown on another. Where it stands now depends on its item drift: how its file changed between the two (ADR-0006, [ADR-0031](0031-one-placement-rule-and-the-item-drift.md)). Reading an item drift takes git calls through the ObjectStore (ADR-0022), and it can fail, for instance when a force-push removed the old commit.

Three views need the answer: Review's panel, Comments' signs, and the note copy (`y`) in the review of a commit or a catch-up. Review and Comments each read item drifts, cached them and warned about failures on their own. The same file was read twice, one unreadable commit was reported by both, and a rule changed in one could be missed in the other.

The reads are asynchronous. While one is out the tab can close, load another span (R on a pushed head), or be asked for placements again. An answer must not be drawn on a span it was not read for, and nothing may be said for a closed tab (NFR-006). The decision was seeded as AD-1 in `.claude/plans/2026-12-19-deepen-placement-async.md`.

## Options Considered

1. **A Placements object per tab, built by Review and handed to Comments** (chosen)
   - Pros: one owner for the reads, the cache and the warning. It can be tested alone over a fake ObjectStore. The hand-off has the shape of the ReviewState's (ADR-0024).
   - Cons: another object per tab with its own lifecycle. Comments depends on one more thing Review hands it.

2. **Review places the items and publishes them through the handle**
   - Pros: no new module.
   - Cons: `orchestrator/review.lua`, already the largest orchestrator, keeps the reads, the cache and the warning. Placement can be tested only through a whole review. Comments depends on the order of a new push event.

3. **Pure placement, with an item-drift cache in the ObjectStore**
   - Pros: the cache sits next to the reads.
   - Cons: the ObjectStore is per Session and would gain tab and span lifetimes (ADR-0022, ADR-0023). The warn-once state still needs an owner.

Reading item drifts again on every narrow and widen was also rejected: the placements are the same, for more git traffic.

## Decision
**Each review tab has one Placements (`lua/lookout/orchestrator/placements.lua`). It reads the item drifts of the span the tab loaded, answers where every draft and note stands, and warns about the ones it could not read.**

- **Interface** (`types/placements.lua`). `loaded(span)` sets the span. `placed(cb)` answers with the placed drafts and notes once the item drifts they need are settled. `remember()` keeps the ranges working-tree notes have now. `forget_unreadable()` lets failed reads be tried again.
- **Creation and hand-off.** `lua/lookout/init.lua` passes the constructor to the wiring, and Review calls it as `ReviewDeps.placements` when a tab opens. Review keeps the whole object on its own Tab. `ReviewHandle.placements` offers `placed` alone (`lookout.ReviewPlacements`). The plan put the whole object on the handle; it was narrowed so that Review's load is the only thing that can set the span.
- **The span** is the whole target's, whatever view is current. `core/placement_span.of` makes it of the review's span, `commits` or `worktree` (`core/review_span`), as a closed union: `pr` (with the PR's base), `commits` or `worktree`. Review's `load_target` calls `loaded` on open and when R finds another head, base or state, or the last load could not read the files. Narrowing, widening and the interdiff never call it, so they read nothing and move nothing. When the span itself cannot be read, `loaded` is not called and the previous span stays. When only the span's files cannot be read, Placements is already on the new span and the panel is its header alone.
- **What an item needs** has one rule, `placement_span.need_for`. Planning the reads, placing and counting for the warning all use it. A line item written at `span.head`, a LEFT draft included, needs no read and stands on its own lines. One written at a commit has no place on a `worktree` span and is left out.
- **LEFT drafts** written at another commit are read from the merge base of the PR's base and that commit, to `span.base`. A draft names its file by the path the head has it at, so each of the two is read at the path that base has it at: the one the file was renamed or copied from, found by git's rename detection (`core/renames.lua`). A `commits` span has no PR base, so there the read is refused and the draft is outdated. Submission positioning is separate: it stays in Comments and uses the PR's merge base.
- **Read state** is the pure reducer `core/placements_machine.lua`. Its Holder has the span and its generation, each key's read, the warned pairs and the waiting callers. Each step names its effects as data: reads to start, callers to answer, warnings to say. The orchestrator performs exactly those. An event the Holder cannot take, such as a read answering twice, is a defect and raises.
- **One read per key and span.** The key is (side, commit, path). Calls that need a read already out share it. A failed read stays unreadable, its items outdated, until `forget_unreadable` (at the start of R, and on `FocusGained`) or a new span.
- **Replaced spans.** Each `loaded` starts a new generation with nothing read. An answer for an older generation is dropped. Calls still waiting are planned again on the new span.
- **Calls before the first span** wait for it. The load answers at once every such call with nothing left to read: one that needs no item drift, or whose reads are all refused.
- **One warning per path and commit.** It waits until no read of that pair is out, then counts the affected drafts and notes of both sides in one line (`core/notice.unreadable_items`). It is said again only after `forget_unreadable` or a new span.
- **First ranges.** A branch review's note is marked moved (↷) against the range the tab first saw it at. Placements holds those ranges (`core/first_ranges`) for the life of the tab, across spans. Review calls `remember()` before it applies a relocation.
- **Answering callers.** Each caller runs under `xpcall`. If one raises, its error surfaces, and the other callers and the warnings go on. If one loads another span, the calls left over are asked again on the new span.
- **A closed tab** ends the reads, which are view flows on the tab's token ([ADR-0028](0028-view-and-effect-flows.md)). No further caller is answered and nothing more is said, even when it was a caller that closed the tab.

Where an item stands, given its item drift, is decided by `core/placement.lua` (ADR-0031), which `placements_machine.placed` calls. Keeping the reducer, the span rules and the first ranges in `core/` follows [ADR-0030](0030-pure-rules-in-the-functional-core.md).

Enforcement: `tests/core/placements_machine_spec.lua` property-tests the reducer. `tests/orchestrator/placements_spec.lua` tests the effects, closed tabs and raising callers, and checks that the module requires no submission code. `tests/acceptance/placements_spec.lua` covers the behavior through setup. `tests/matrix/left_positions_spec.lua` checks that LEFT submission positions still come from the merge base. `tests/orchestrator/review_spec.lua` checks that each tab has its own Placements and that the handle offers `placed` alone.

## Consequences

**Positive:**
- The panel, the signs and the note copy place items from the same reads, so they agree on where an item stands.
- Each item drift is read once per span, and a failure is one line that names how many drafts and notes it affects.
- The span, the generation and the waiting calls are one value changed only by a pure reducer, so races between reads, loads and calls are tested without git or a tab.
- Comments cannot change the span or drop a read, because its handle has no function for it.

**Negative:**
- `placed` answers only when every item drift the document needs is settled, so one slow read delays the panel and the signs for all items.
- A failed read is not retried on its own. Its items stay outdated until R, `FocusGained` or a new span.
- A new span reads every item drift again, even those whose content did not change.
- When a tab's first load cannot read the span, `loaded` is not called and waiting calls stay unanswered. R loads again only for another head or state, so until then `y` in a commit or catch-up review copies nothing and says nothing. The load's own error is the only message.
- `placed` never calls back for a closed tab, so a caller cannot put cleanup after it.
- After a load whose files could not be read, Placements and Review's current view are on different spans until the next successful load.
