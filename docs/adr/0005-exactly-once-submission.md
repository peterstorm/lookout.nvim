# ADR-0005: Exactly-once submission, a compare-and-swap claim before the effect

## Status
Accepted (2026-12-14). Text corrected 2026-12-24 for the replace decision and LC-1's unmatched step (AD-6 of plan `2026-12-19-deepen-placement-async`); the protocol is unchanged. Amended 2026-12-27, after the first submissions to the real GitHub: the record holds the typed body, a review that cannot be read makes the match unsure, and drafts are placed on the head's lines before they are planned. Amended again the same day: the record holds its inline comments and a match compares them, and a review is never sent again as another account.

## Context
Submitting a review sends every pending draft to GitHub in one `addPullRequestReview` mutation. That call takes no idempotency key and has three outcomes: posted, rejected (all or nothing), or unknown when the client times out at `submit_ms` or the connection drops. A blind retry after an unknown outcome can post the review twice. Clearing the drafts on an unknown outcome can lose them when the review never arrived (FR-057, FR-102, AS-051).

Several Neovim sessions and worktrees share one review file (ADR-0004). Two of them can confirm the same drafts at once, or both try to repair the same unknown submission. A tab may restart at any point between the claim and the answer. A draft edited during the send, here or in another session, must survive the settle (AS-052). The rule must hold after any number of restarts and be testable without a real GitHub. The seed is AD-5 of `.claude/plans/2026-12-11-lookout-nvim.md`.

## Options Considered

1. **Hidden HTML-comment marker in the review body, found later by search**
   - Pros: No local record. GitHub itself would hold the deduplication key.
   - Cons: Alters the text the user wrote. A marker search is still a check-then-act race between sessions.

2. **Record, then clear it on timeout and retry**
   - Pros: Simple. The user is never blocked.
   - Cons: A timed-out request may still post, so the retry posts twice.

3. **Reconcile by clearing the old record and claiming a new one in two writes**
   - Pros: Reuses ordinary saves.
   - Cons: Two reconcilers can both clear and both claim, so both post.

4. **Settle by merging `DocChange`s through the normal save path**
   - Pros: One write path.
   - Cons: The merge's "mine wins" rule would tombstone a draft that another session edited during the send.

5. **The settle window as a check each caller makes**
   - Pros: Fewer types.
   - Cons: A code path that skips the check still type-checks. A retrying session with a smaller `submit_ms` could end the window early.

6. **A compare-and-swap claim of a stored record before the effect, a typed reducer whose `send` needs a won claim, and reconciliation by querying GitHub (chosen)**
   - Pros: Every send is preceded by a won, serialized claim. An unknown outcome stays pending. A premature replace is unrepresentable in the reducer.
   - Cons: Correctness rests on a timing assumption (see Negative). Each submission costs a claim write and a settle write.

## Decision
**A `SubmissionRecord` is claimed under the review-file lock before the mutation, LC-1 lets `send` follow only a won claim, and an unsettled record is reconciled by a `my_reviews` query before anything is sent again.**

- **Plan** (`lua/lookout/core/submit.lua`, pure). `allowed_events(target, viewer)` is the only constructor of a `PermittedEvent`. On the viewer's own PR, and on merged or closed PRs, it offers Comment only. It registers each value it issues in a weak table, and `is_permitted` rejects copies or forgeries. `drafts.follow` first counts each draft that still stands on the head's lines there, so a comment written before a push goes on its line. `plan` places each draft inline or in the body (FR-056; one on a whole file always in the body, [ADR-0033](0033-file-comments-go-into-the-review-body.md); one on the base side only where the diff's base lines hold the code it quotes, since the PR's base can change while its head stays, and no draft records the base its lines were counted in) and computes a SHA-256 fingerprint over the login, PR, commit, event, final body and the inline threads in draft-id order. `settle_until(started_at, submit_ms) = started_at + ceil(submit_ms/1000) + 30`.
- **Match** (`submit.match`). A review on GitHub is the recorded submission when its author is the recorded login (any case), its commit is the recorded commit, its inline count is equal, its comments can be the recorded ones, it was submitted at or after `started_at` minus 5 minutes, and its body equals the recorded body after one normalization (CRLF and lone CR become LF, trailing whitespace is dropped from each line and the end). The comments are compared by path and text, in any order, because two short reviews a few minutes apart often have the same empty body and one comment each: without it the first is taken for a second that never arrived, whose drafts are then cleared. A comment edited on GitHub since is compared by its path, and one past the first 100 or that could not be read only by the count. Its state must be one the event posts: `COMMENTED` for Comment; `APPROVED` or `DISMISSED` for Approve; `CHANGES_REQUESTED` or `DISMISSED` for Request changes, since a dismissed review was still posted. The answer is `posted{review}`, `absent`, or `unsure{unread}`: no review matches, but some of the viewer's could not be read (`gh_parse.my_reviews` lists them as `unread`) and were submitted late enough, or at a time that could not be read either, to be the recorded one.
- **Record** (`lua/lookout/types/submit.lua`, CT-7). The record holds an id, login, PR, commit, event, the typed body, the final body, inline count, the path and text of each inline comment, `draft_revs` (draft id to the revision the plan read), the fingerprint, `started_at` and `settle_until`. The claiming session writes `settle_until` once, from its own `submit_ms`, so no later session can shorten it. A record stored before the typed body was is read as typed whole, and one stored before the comments were is matched by their count. The record holds no state: live means "sent or about to be, outcome not settled".
- **Claim and settle** (`lua/lookout/core/review_doc.lua` `claim`/`settle`, run by `shell/store.lua` under the lock on the freshly parsed file in one tmp+rename write, reached only through `orchestrator/review_state.lua`):
  - A `new{record}` claim wins only when no record is live.
  - A `replace{expected_id, record}` claim wins only when the live record's id is `expected_id`, and it tombstones that record in the same write.
  - Either claim also needs every draft in `draft_revs` to be live at its planned revision.
  - The answer is `claimed | record_exists | record_changed | drafts_changed`, each carrying the fresh document.
  - `posted{record_id}` tombstones the record and each draft still at its sent revision. `rejected{record_id}` tombstones only the record. Settling a record that is no longer live changes nothing.
  - `store_parse` refuses a file with two live records (ADR-0026).
- **LC-1** (`lua/lookout/core/submit_machine.lua`, pure reducer).
  - Start: `hydrate(record?)` gives `idle`, or `unknown` when a record is live, however many restarts there have been.
  - Normal path: `idle -record-> recorded -send-> sent`, then `succeed`, `reject` or `lose`.
  - Reconciling: `unknown -retry-> reconciling`. A `match` goes to `posted`. A won replace goes `replacing -replaced-> recorded`. `reconciling` and `replacing` carry the record.
  - No match is its own step, `unmatched(state, queried_at)`, whose answer names the next action: `replace` with state `replacing{record}` when `queried_at >= record.settle_until`, else `wait` with state `unknown{wait_until}`. `transition` takes every other event and never answers `replacing`.
  - Failure exits: `reconcile_failed`, `claim_lost_record{existing}` (another live record won) and `claim_lost_none` (lost, and no record is live).
  - Any other (state, event) pair is illegal and changes no state.
- **Replace decision** (`submit.replacement`, pure): what an unmatched record past its window becomes, checked in this order.
  - `other_account`: `gh` is logged in as someone else than the recorded login. The record is settled rejected and every draft stays.
  - `unofferable`: the current target's `allowed_events` no longer hold the recorded event (an Approve, the PR since merged).
  - `unplaceable{error}`: `review_at` refuses the PR, or the placeable lines were read and the read failed.
  - `needs_placeable`: the placeable lines have not been read.
  - `replace{plan, record, claim}`: the old record's still-live drafts, planned again with its event and typed body, and the claim that stores the new record. The sections of the drafts are made anew, so the text of a draft changed or deleted since is not sent beside the new one.
- **Orchestration** (`lua/lookout/orchestrator/comments_submission.lua`, a part of Comments). `s` and confirm do nothing while a submission runs. Otherwise `s` on a live record reads `queried_at`, then queries. A match settles posted, and the threads are read again so that its comments show. An `unsure` match steps `reconcile_failed`, sends nothing at any time, and tells the user to look at the PR. With no match, it branches on the step's `next` and never makes a trial transition.
  - `wait` sends nothing and shows `settle_until`. `replace` asks `submit.replacement` without the placeable lines. Only on `needs_placeable` does it read them, then it asks again with them and the document and clock as the read ended.
  - A `replace` answer is claimed, and a won claim is sent. The other two step `reconcile_failed`. `unofferable` shows one warning line and settles the record rejected: nothing posts and every draft stays pending. `unplaceable` reports its error and leaves the record live.
- **Unknown outcome.** A send that ends in anything but a posted answer or `submit_rejected` leaves the outcome unknown and the record live. The next `s` reconciles it.

**Exactly-once argument.** `send` leaves only `recorded`. Only `record` (a won `new`) and `replaced` (a won `replace`) enter it, and each entry sends once. A second send of the same drafts needs a second won claim. A `new` claim fails while the first record is live, and also after it settles posted, because the drafts at their planned revisions are then tombstoned. A `replace` claim wins only while the old record is live and its drafts are unchanged. Neither the claim nor `submit.replacement` checks that a query started at or after `settle_until` found no match. Comments holds that, by asking for a replacement only when `unmatched` answers `replace`. Claims serialize on the lock, so of two sessions replacing one record, one wins and the other gets `record_changed` and posts nothing.

## Consequences

**Positive:**
- The property is tested directly. `tests/core/submit_machine_spec.lua` shows by property that no undeclared transition is accepted, `tests/core/submit_spec.lua` checks `submit.replacement` against a reference model, and `tests/acceptance/submit_spec.lua` drives two sessions, timeouts and lost connections through the production path.
- An unknown outcome never loses drafts and never posts blind. A failed query, replace claim or settle leaves the record and its drafts live, and so does a tab closed during the send ([ADR-0028](0028-view-and-effect-flows.md)). The next `s` reconciles and finishes without a second post, under the timing assumption below.
- Matching on the recorded login keeps a changed `gh` account from matching someone else's review. The login is read anew for every send, and `submit.replacement` answers `other_account` when it is not the recorded one: the record is settled rejected, and its drafts and typed body stay for the next `s`.

**Negative:**
- **Timing assumption accepted.** The design assumes that by `settle_until` the earlier request has ended at GitHub. The client kills it at `submit_ms`, GitHub ends requests within about 10 s, and the 30 s margin also covers the gap from claim to send. If GitHub posts later than that, a replace can post twice.
- If the review never arrived, the user waits until `settle_until` before `s` re-sends it. `submit_unknown{retry_after}` tells them when.
- A review lookout can never read, submitted after the recorded attempt, blocks that attempt until the drafts are edited in another session or the review file is mended. Posting twice was judged worse.
- If GitHub changes a body beyond the normalization `submit.match` applies, a posted review goes unmatched, and after the window it is re-sent.
- One replace asks `submit.replacement` twice. Reading the lines first would need one call, but an unofferable replace would then read a diff for nothing.
- An unofferable replace is a warning line, not a `submit_rejected` error.
