# ADR-0020: The last-reviewed head is recorded on review work

## Status
Accepted (2026-12-14). Text corrected 2026-12-24: the runtime makes the stale check (ADR-0028). Amended 2026-12-27: a failed read is `unread`, not "never reviewed", and a head is recorded once its write is answered (#6). Amended 2026-12-28: `review_record` is the one way to the write ([ADR-0035](0035-large-modules-are-an-owner-and-its-parts.md)).

## Context
FR-063 asks that an open PR reviewed before offers the interdiff between the last-reviewed head and the current head, limited to the PR's files, and says so when a rebase pulled in base-branch changes. AS-064 adds the `↻ N commits since your last look [i]` line in the panel header (ADR-0019). Both need a durable answer to "which head did this reviewer last review?". That answer has to survive Neovim restarts, be shared by every worktree of the repository, and be written by more than one Neovim session at once without corrupting it.

Two questions remain open. The first is *when* a head counts as reviewed. Many reviewers read a PR and mark files viewed without ever submitting a GitHub review. Others only reply to threads. Opening a PR to glance at it is not reviewing it. The second is *how recording interacts with the tab that records*. If the tab writes the new head and then re-reads the ref, its own baseline vanishes: the `↻` line and `i` would disappear the moment the user marks the first file viewed.

Only an open PR has a meaningful "next head". Merged and closed PRs, commits, branch reviews and catch-ups have nothing to come back to, so recording there would only leave refs to clean up.

## Options Considered

1. **Record on review work at the loaded head, with a per-tab baseline fixed at load (chosen)**
   - Pros: Matches how people actually review: `<Space>`, a saved draft, a posted reply and a confirmed submission all count. Opening alone records nothing, so a glance never erases the baseline for the next real look. The baseline is read once per loaded head, so recording never removes the tab's own `↻` line or interdiff.
   - Cons: Four trigger sites must all route through one entry point. The rules need a small state (`recorded`, the ref answer) per tab.

2. **Record on submit only**
   - Pros: One trigger, tied to an event GitHub also knows about.
   - Cons: A PR read and marked viewed without a submission gets no interdiff on the next push. That is the common case the feature is for.

3. **Record on tab close**
   - Pros: One trigger, after all the work in the tab.
   - Cons: Lost when Neovim quits or crashes. Records a head the user may only have glanced at.

4. **An explicit key (`D`, "mark reviewed")**
   - Pros: The user controls it exactly.
   - Cons: Overloads `D`, which already means "mark caught up" in a catch-up (ADR-0014's last-look refs). People forget it, and a forgotten mark is a silently missing interdiff.

5. **Record on open**
   - Pros: Simplest, no triggers at all.
   - Cons: The open itself erases the baseline the next open needs. Reading a PR twice would show no `↻` line the second time.

## Decision
**Only open-PR reviews record a last-reviewed head, in `refs/lookout/reviewed/<repo-key>/<n>`. Each tab reads it once per loaded head into a fixed baseline. The first review work at that head moves the ref to it by compare-and-swap, and a lost CAS is not an error.**

- **The record.** The ref `refs/lookout/reviewed/<repo-key>/<n>` is the only record; it is not a store item (ADR-0004). It lives in the common git directory, so worktrees share it, and it keeps the old head reachable for the interdiff. ObjectStore `prune` and `drop_reviewed` delete it once a PR is known closed (ADR-0014).
- **Types.** `lua/lookout/types/review.lua` declares `ReviewedRef = none | at_head | behind { baseline }`, with `Baseline { reviewed, commits, rebased }`. `ReviewedHead = tracked { ref, recorded } | untracked` sits on `Review.reviewed`, where `ref` is a `ReviewedRef` or `unread`: `reviewed:read` has not answered, or failed. `Review` is a union: `OpenPrReview` holds an open PR's target with a `tracked` head, `UntrackedReview` every other target with `untracked`. `review_core.new` builds the one its target asks for, so every other target kind cannot record by construction. `with_ref`, `recorded` and `cas_old` raise on an untracked review, and `cas_old` on an `unread` ref: what it holds is not known. `ReviewedMove = { moved = true } | { moved = false, now }` is the write's answer.
- **Read.** `orchestrator/reviewed.lua` (`Reviewed.new(objects, { git, repo, background })`, collaborator of Review per ADR-0025) answers `reviewed:read(pr, head)`: `none` with no ref, `at_head` when the ref is the head, otherwise `behind` with `commits = rev_list_count(reviewed, head)` and `rebased = not is_ancestor(reviewed, head)`. Both object reads go through `objects:reads(need.pr_oids(pr, { reviewed }))`, so a missing object costs the single refetch FR-074 allows. `orchestrator/review_record.lua` calls it on open and whenever a reload brings a new head, and stores it with `review_core.with_ref`, which resets `recorded` to false. The header's count and rebase flag, the `↻` line, the CAS old value and the interdiff (`review_reads.since`) all derive from that one answer for the life of that head in the tab.
- **When to write.** Pure `review_core.should_record(r)` holds iff the review is tracked, has not recorded at this head, and the ref is not `at_head`. The triggers are: `<Space>` (`decide` emits a `record_reviewed` effect, run once the viewed mark is saved; a failed save records nothing), and a composer-saved draft, a posted thread reply, and a submission settled `posted` under LC-1 (ADR-0005). These last three call `ReviewHandle.note_review_work()` from `orchestrator/comments.lua`, which reaches `Review:note_review_work(tab)`. Both end in the tab's recorder, `orchestrator/review_record.lua`: `record` in the key's flow, `note` from outside any. It marks the review `recorded` once the write was answered, a lost CAS included. While a write is out the tab notes its head and starts no second one. A write that failed is made again by the next review work. An `unread` ref is read again first, and the `↻` line appears if that read answers. A viewed mark or a draft is on screen before it is stored (ADR-0024), so its tab may close in between: the head is then recorded once the save answers, by `note`, unless the ref is still `unread`.
- **Write.** `reviewed:record(pr, head, review_core.cas_old(r))` runs `update-ref --no-deref refs/lookout/reviewed/<repo-key>/<n> <head> <old>` through `core/gitcmd.update_ref`. `cas_old` is nil for `none`, which `gitcmd` turns into the zero OID of the head's length ("must not exist yet"), and the baseline's `reviewed` for `behind`. When git refuses, `shell/git.lua` re-reads the ref. If it no longer holds `old`, another session won and the answer is `{ moved = false, now }`, with no notice. Any other failure is `local_failed` (ADR-0007), passed to `background` (one notice per kind per session) inside `reviewed.lua` and then answered, so callers never notify it again.
- **Stale work.** `reviewed.lua` draws nothing: its reads and writes are effect flows, which no closed tab ends. `review_record` awaits them in view flows on the tab's token, and the runtime ends a stale one at the await (ADR-0028, `tests/matrix/stale_work_spec.lua`).

## Consequences

**Positive:**
- Reviewers who mark files viewed, reply, or draft without submitting still get `↻` and `i` on the next push.
- Glancing at a PR records nothing, so the next real look keeps its baseline.
- A tab that records keeps its `↻` line and interdiff until it closes, because the baseline is read per loaded head, not per write.
- Two sessions recording at once cannot corrupt the ref. The CAS loser learns where it is and moves on quietly.
- The "only open PRs" rule is a type fact (`untracked`), not a check at each trigger. Commit, branch, catch-up, merged and closed reviews create no ref, as the acceptance suite asserts.
- `should_record` and `cas_old` are pure and unit-tested in `tests/core/review_spec.lua`. `reviewed.lua` is tested over fake ports and over a temp repository in `tests/orchestrator/reviewed_spec.lua`. The triggers are covered end to end by the AS-064 to AS-066 and FR-063 cases in `tests/acceptance/history_spec.lua`.

**Negative:**
- A lost CAS leaves the ref at the other session's head, which may be older or newer than this tab's. The rule is last-writer-loses, not newest-head-wins.
- A write that fails for a non-CAS reason waits for the next review work in the tab. When there is none, the head is not recorded; the user saw one background notice.
- A failed `reviewed:read` is said each time it is tried: when the target loads, and at each review work until it answers.
- With an always-capped PR index, a closed PR that is never resolved again keeps its `reviewed/<n>` ref (ADR-0014).
- The reviewed head is per repository, not per GitHub account. Two people sharing a clone share it.
- There are two triggers of the write: `decide`'s `record_reviewed` effect for `<Space>`, and `note_review_work` for the comment-side ones. Both reach the tab's `review_record`, the only module that calls `reviewed:record`, and it asks `should_record` for an open tab and a closed one alike.
