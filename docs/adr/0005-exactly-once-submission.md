# ADR-0005: Exactly-once submission, a compare-and-swap claim before the effect

## Status
Accepted (2026-12-14)

## Context
Submitting a review sends every pending draft to GitHub in one `addPullRequestReview` mutation. That call takes no idempotency key and has three outcomes: posted, rejected (all or nothing), or unknown when the client times out at `submit_ms` or the connection drops. A blind retry after an unknown outcome can post the review twice. Clearing the drafts on an unknown outcome can lose them when the review never arrived (FR-057, FR-102, AS-051).

Several Neovim sessions and worktrees share one review file (ADR-0004). Two of them can confirm the same drafts at once, or both try to repair the same unknown submission. A tab may restart at any point between the claim and the answer. A draft may also be edited, here or in another session, while its submission is in flight. That edit must survive the settle (AS-052). The rule has to hold after any number of restarts, and it has to be testable without a real GitHub. The decision seed is AD-5 of `.claude/plans/2026-12-11-lookout-nvim.md`.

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
   - Cons: A code path that skips the check still type-checks. Recomputing the window from the retrying session's config can end it early when that session has a smaller `submit_ms`.

6. **A compare-and-swap claim of a stored record before the effect, a typed reducer whose `send` needs a won claim, and reconciliation by querying GitHub (chosen)**
   - Pros: Every send is preceded by a won, serialized claim. An unknown outcome stays pending. The window travels with the record. A premature replace is unrepresentable in the reducer.
   - Cons: Correctness rests on a timing assumption (see Consequences). Each submission costs a claim write and a settle write. A user may wait up to the window before an unconfirmed review is re-sent.

## Decision
**A `SubmissionRecord` is claimed under the review-file lock before the mutation, LC-1 lets `send` follow only a won claim, and an unsettled record is reconciled by a `my_reviews` query before anything is sent again.**

- **Plan** (`lua/lookout/core/submit.lua`, pure). `allowed_events(target, viewer)` is the only constructor of a `PermittedEvent`. On the viewer's own PR, and on merged or closed PRs, it offers Comment only. It registers each value it issues in a weak table, and `is_permitted` rejects copies or forgeries. `plan` places each draft inline or in the body (FR-056) and computes a SHA-256 fingerprint over the login, PR, commit, event, final body and the inline threads in draft-id order. `settle_until(started_at, submit_ms) = started_at + ceil(submit_ms/1000) + 30`.
- **Match** (`submit.match`). A review on GitHub is the recorded submission when its author is the recorded login (any case), its commit is the recorded commit, its inline count is equal, it was submitted at or after `started_at` minus 5 minutes, and its body equals the recorded body after one normalization (CRLF and lone CR become LF, trailing whitespace is dropped from each line and the end). Its state must be one the event posts: `COMMENTED` for Comment; `APPROVED` or `DISMISSED` for Approve; `CHANGES_REQUESTED` or `DISMISSED` for Request changes, since a dismissed review was still posted.
- **Record** (`lua/lookout/types/submit.lua`, CT-7). The record holds an id, login, PR, commit, event, body, inline count, `draft_revs` (draft id to the revision the plan read), the fingerprint, `started_at` and `settle_until`. The claiming session writes `settle_until` once, from its own `submit_ms`. The record carries no state. A live record means "sent or about to be, outcome not settled".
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
  - Reconciling: `unknown -retry-> reconciling`. A `match` goes to `posted`. An `unmatched{queried_at}` goes to `replacing` only when `queried_at >= record.settle_until`, and otherwise back to `unknown{wait_until}`. A won replace goes `replacing -replaced-> recorded`. `reconciling` and `replacing` carry the record.
  - Failure exits: `reconcile_failed`, `claim_lost_record{existing}` (another live record won) and `claim_lost_none` (lost, and no record is live).
  - Any other (state, event) pair is an illegal step and does nothing. Pressing `s` while a submission is in flight is one.
- **Orchestration** (`lua/lookout/orchestrator/comments.lua`). The orchestrator branches only on `transition`'s steps. It reads `queried_at` just before the query. A replace re-plans the drafts the old record sent with the old event, through `allowed_events` of the current target. If the target no longer offers that event (an Approve on a PR merged since), it steps `reconcile_failed`, shows one warning line and settles the record rejected: nothing posts and every draft stays pending.

**Exactly-once argument.** Only `send` leaves `recorded`. Only `record` (a won `new`) and `replaced` (a won `replace`) enter it, and each entry sends once. A second send of the same drafts needs a second won claim. A `new` claim fails while the first record is live, and also after it settles posted, because the drafts at their planned revisions are then tombstoned. A `replace` claim needs the record still live, a query started at or after `settle_until`, and no match. Claims serialize on the lock, so when two sessions replace one record, one wins and the other gets `record_changed` and posts nothing.

## Consequences

**Positive:**
- The tests can check the property directly. `tests/core/submit_machine_spec.lua` shows by property that no undeclared transition is accepted. `tests/core/review_doc_spec.lua` covers claim and settle. `tests/acceptance/submit_spec.lua` drives two sessions, timeouts, lost connections and edits during a send through the production path. `tests/matrix/submit_events_spec.lua` checks that no other path builds a review event.
- An unknown outcome never loses drafts and never posts blind. A failed settle, or an answer that arrives after the tab closed, leaves the record live. The next `hydrate` then gives `unknown`, and the next `s` reconciles.
- The window is stored with the record, so a later session with a smaller `submit_ms` cannot shorten it.
- Matching on the recorded login keeps a changed `gh` account from matching someone else's review.

**Negative:**
- **Timing assumption accepted.** The design assumes that by `settle_until` the earlier request has ended at GitHub. The client kills it at `submit_ms`, GitHub ends requests within about 10 s, and 30 s of margin also covers the gap between claim and send. If GitHub posts later than that, a replace can post twice.
- If the review never arrived, the user waits until `settle_until` before `s` re-sends it. `submit_unknown{retry_after}` tells them when.
- Each submission costs a claim write and a settle write under the lock.
- Matching relies on GitHub's review fields. If GitHub changes a body beyond the normalization `submit.match` applies, a posted review goes unmatched, and after the window it is re-sent.
- A recorded event the target no longer allows is reported as a warning line, not as a `submit_rejected` error, so it carries no per-thread reasons.
