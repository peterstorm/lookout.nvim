# ADR-0033: A comment on a whole file goes into the review body

## Status
Accepted (2026-12-27). Refines the plan of [ADR-0005](0005-exactly-once-submission.md).

## Context
A draft can be on a whole file (`C`, FR-052), and an outdated draft can be turned into one (AS-046). `submit.plan` sent such a draft as a thread with `subjectType: FILE`, as GitHub shows file comments. The first review submitted to the real GitHub was refused: `DraftPullRequestReviewThread`, the input type of a review's threads, has no such field. Its fields are `path`, `line`, `side`, `startLine`, `startSide` and `body`. GitHub refuses the whole request for one field it does not know, so one file comment blocked every other draft of the review. No test saw it, since the `gh` stand-in accepts any variable.

What GitHub offers was tried on a private repository:
- `addPullRequestReview` and `POST /pulls/{n}/reviews` take comments on lines only.
- `addPullRequestReviewThread` takes `subjectType: FILE`, but adds to a pending review, one call per thread. A user has at most one pending review on a PR, and it may be one they began on the web.
- Several mutations fit in one request, but they are not one transaction: when one fails, the others stay done.

FR-054 asks for one review, all or nothing. FR-056 asks that no draft is lost and that the user sees beforehand which drafts go into the body.

## Options Considered

1. **The body: `path`, then the text (chosen)**
   - Pros: One call, so posted-or-not stays one question and ADR-0005 holds unchanged. FR-056 already has the place for a draft GitHub cannot place, and the submit view already lists those before the user confirms.
   - Cons: The comment is no thread on GitHub: nobody can reply to it in place or resolve it.

2. **A pending review, its threads added one by one, then submitted**
   - Pros: File comments are threads.
   - Cons: A failure halfway leaves a pending review on GitHub. A pending review the user began on the web would be joined and submitted with it. Each step has its own unknown outcome, so matching one posted review no longer answers whether to send again.

3. **All of that in one request with several mutations**
   - Pros: One round trip.
   - Cons: As option 2, since the mutations are not one transaction: a file thread that fails is lost without a word while the review is posted.

4. **Post file comments after the review, one call each**
   - Pros: File comments are threads, and the review stays one call.
   - Cons: Each is a review of its own on GitHub, breaking FR-054, and each needs its own claim, match and settle.

## Decision
**`submit.plan` puts every file draft in the review body, as `path` and then its text. An `InlineThread` is always on lines.**

- **The type.** `lookout.InlineThread` has no `kind`: a file-level thread cannot be planned, so `core/gh_mutation.lua` has no case for one.
- **The body.** `submit.plan` orders file drafts before the line drafts of the same path. The submit view lists them under "Into the body".
- **An outdated suggestion** turned into a file comment keeps the lines it proposed, after the code it was written on (`drafts.to_file`).
- **Reading.** File-level threads others wrote on the web are still read and shown (`gh_parse`, `subjectType`).
- **The contract test.** `tests/core/gh_mutation_spec.lua` checks every field the submission names against the fields of GitHub's input types, written out there.

## Consequences

**Positive:**
- A review with a file comment is posted, and it is still one call with one outcome.
- A field GitHub does not know fails a test instead of a user's review.

**Negative:**
- A file comment cannot be replied to or resolved on GitHub.
- The contract test holds a copy of GitHub's schema. A field GitHub removes is not noticed until the copy is updated.
