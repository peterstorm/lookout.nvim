---@meta
-- CT-7 Submission exactly once: the review a submission sends, its permitted events, the record a claim
-- writes before the effect, the claim and settle commands, LC-1's states and events, GitHub's reviews as
-- lookout reads them, and the submit view (plan: AD-5, LC-1, "Comments orchestrator"; FR-054 to FR-057,
-- FR-102, NFR-013). Declarations only: no file requires this module, and implementation files never
-- redeclare these names.
--
-- Names used here and declared by their own contracts: lookout.Sha, lookout.RepoPath (types/overlay.lua,
-- CT-2); lookout.LineRange (types/mapping.lua, CT-1); lookout.Actor (types/target.lua, CT-4);
-- lookout.Side, lookout.Draft (types/comments.lua, CT-6); lookout.ReviewDoc (types/store.lua, CT-8);
-- lookout.ReviewTarget (types/target.lua, CT-4); lookout.Result, lookout.Error (types/errors.lua);
-- lookout.submit.Placeable (core/submit.lua).
--
-- What CT-7's acceptance tests observe (tests/acceptance/submit_spec.lua) is declared in the sections
-- "On screen: the submit view" and "The GitHub boundary" below; the rest is the cross-module surface
-- consumers import. core/submit.lua (allowed_events, permitted_for, review_at, plan, match,
-- settle_until, record_of, replacement) and core/submit_machine.lua (transition, unmatched, hydrate) are the pure modules these
-- shapes are read and built by.

-- Events (FR-054, FR-055, NFR-013) -----------------------------------------------------------------------------

---GitHub's review events, in the order the submit view offers them.
---@alias lookout.ReviewEvent "COMMENT" | "APPROVE" | "REQUEST_CHANGES"

---An event the viewer may submit on the reviewed target. Owned rule (tests/matrix/submit_events_spec.lua):
---core/submit.lua's `allowed_events(target, viewer)` is its only constructor, and `submit.is_permitted`
---recognises only the values it issued, unchanged. It offers Comment alone on the viewer's own PR and on a
---merged or closed PR, and nothing on a target that is no PR. The submit view offers only these values,
---Comments passes the chosen one on while `submit.permitted_for` still finds it offered (the PR may have been
---merged since), and `submit.plan` and core/gh_mutation.lua refuse anything else.
---@class lookout.PermittedEvent
---@field event lookout.ReviewEvent
---@field permitted true

-- The plan (FR-054, FR-056) --------------------------------------------------------------------------------------

---A draft GitHub can place, as the thread the review creates: on lines of one side of the reviewed diff
---(every line of `range` within one hunk of the PR's -U3 diff on `side`; a suggestion is on RIGHT and its
---body carries GitHub's suggestion block). There is no file-level one: GitHub posts those only outside a
---review, one call each, so a file draft goes into the body (ADR-0033).
---@class lookout.InlineThread
---@field draft_id string
---@field path lookout.RepoPath
---@field side lookout.Side
---@field range lookout.LineRange
---@field body string

---Who reviews which PR at which head, built only by `submit.review_at(pr, login)`. addPullRequestReview
---names the PR by its node id, so review_at refuses a PrCore without one as local_failed{op = "submit"}
---naming the missing id, before any GitHub call; a SubmitAt always carries it.
---@class lookout.SubmitAt
---@field login string        the gh account's login
---@field pr integer          PrCore.number
---@field pr_id string        PrCore.id, never ""
---@field commit lookout.Sha  PrCore.head_oid

---What one submission sends, built only by `submit.plan(drafts, placeable, choice, body, at)`. Every draft
---given to the plan is in exactly one of `inline` and `to_body`, so no draft is lost (FR-056).
---@class lookout.SubmitPlan
---@field login string                    the gh account's login (who reviews)
---@field pr integer
---@field pr_id string                    the PR's node id (SubmitAt.pr_id, never ""), sent as pullRequestId; not
---                                       in the fingerprint, since it names the same PR as `pr`
---@field commit lookout.Sha              the head the review is on (GitHub's commitOID)
---@field event lookout.PermittedEvent
---@field inline lookout.InlineThread[]   ascending by draft id
---@field to_body lookout.Draft[]         the drafts GitHub cannot place, in body order (path, then first line)
---@field typed string                    the review body the reviewer typed
---@field body_final string               the typed body, then one section per `to_body` draft: `path:line`
---                                       (`path:first-last`, ` (LEFT)` on the base side) and its code quoted
---                                       from the draft's snapshot in a fence, then its text
---@field fingerprint string              64 hex digits: SHA-256 over login, pr, commit, event, body_final and
---                                       every inline thread in draft-id order

-- The record and its claim (AD-5, FR-057, FR-102) --------------------------------------------------------------------

---What a submission is about to send, written by a won claim before the mutation runs and removed only by a
---settle or a replacing claim (types/store.lua's `submissions` section, keyed by `id`; at most one is live
---per review file). It holds no state: live means "sent or about to be, outcome not settled", so after any
---number of restarts `submit_machine.hydrate(record)` gives `unknown` and the next submit reconciles first.
---@class lookout.SubmissionRecord
---@field id string                        fresh per claim
---@field login string                     plan.login: the reconciling query asks for this author's reviews
---@field pr integer
---@field commit lookout.Sha
---@field event lookout.ReviewEvent        plan.event.event
---@field typed string                     plan.typed: what a replacement sends again, with the drafts' sections
---                                        made anew. A record stored without it reads as its whole body
---@field body string                      plan.body_final, the body GitHub receives
---@field inline_count integer             #plan.inline
---@field comments { path: lookout.RepoPath, body: string }[]?  each inline thread as sent, which tells this
---                                        review from another as short; nil in a record stored without them
---@field draft_revs table<string, string> each sent draft's id -> the revision the plan read
---@field fingerprint string               plan.fingerprint
---@field started_at integer               epoch seconds, read by the claiming session just before its claim
---@field settle_until integer             submit.settle_until(started_at, submit_ms) = started_at +
---                                        ceil(submit_ms / 1000) + 30, from the claiming session's own
---                                        timeout and stored, so the window travels with the record

---The compare-and-swap before a submission, run by shell/store.lua under the review-file lock on the
---freshly parsed file (core/review_doc.lua's `claim`). Either kind wins only when every draft of
---`record.draft_revs` is live at that revision.
---  new:     wins only when no record is live
---  replace: wins only when the live record's id is `expected_id`, tombstoning it in the same write
---@alias lookout.SubmissionClaim
---| { kind: "new", record: lookout.SubmissionRecord }
---| lookout.ReplaceClaim

---The `replace` variant of lookout.SubmissionClaim, the only one lookout.Replacement carries.
---@class lookout.ReplaceClaim
---@field kind "replace"
---@field expected_id string                the live record it replaces
---@field record lookout.SubmissionRecord   the record stored in its place

---A claim's answer. Each carries the fresh document, which ReviewState adopts.
---  claimed:        the record is now live; sending is next
---  record_exists:  a `new` claim met a live record (`existing`)
---  record_changed: a `replace` claim met another live record (`existing`) or none
---  drafts_changed: a sent draft is no longer live at the revision the plan read
---@alias lookout.ClaimOutcome
---| { kind: "claimed", doc: lookout.ReviewDoc }
---| { kind: "record_exists", existing: lookout.SubmissionRecord, doc: lookout.ReviewDoc }
---| { kind: "record_changed", existing: lookout.SubmissionRecord?, doc: lookout.ReviewDoc }
---| { kind: "drafts_changed", doc: lookout.ReviewDoc }

---Ends a live record (core/review_doc.lua's `settle`, under the lock on the fresh file).
---  posted:   GitHub holds the review: tombstones the record and each draft of its `draft_revs` still live
---            at the sent revision (a draft edited during the send, here or elsewhere, stays pending)
---  rejected: GitHub refused it (all or nothing): tombstones only the record; every draft stays
---Settling a record that is no longer live changes nothing.
---@alias lookout.SubmissionSettle
---| { kind: "posted", record_id: string }
---| { kind: "rejected", record_id: string }

-- The replace decision (AD-6, FR-035) ----------------------------------------------------------------------------------

---What `submit.replacement` decides from: an unmatched submission past its settle window.
---@class lookout.ReplacementInput
---@field target lookout.ReviewTarget                               the target as the tab shows it now
---@field old lookout.SubmissionRecord                              the unmatched live record
---@field viewer string                                             the login gh sends as, read for this press
---@field doc lookout.ReviewDoc                                     the document the drafts are read from
---@field placeable lookout.Result<lookout.submit.Placeable>?       nil: not read yet
---@field id string                                                 the new record's id
---@field now integer                                               the new record's started_at, epoch seconds
---@field submit_ms integer                                         the submit timeout

---The one answer, decided in this order:
---  other_account:   gh is logged in as someone else than the recorded login, so the review would be theirs.
---                   Nothing else was looked at. The record is settled rejected and every draft stays pending
---  unofferable:     the target no longer offers the recorded event; nothing else was looked at. The record
---                   is settled rejected and every draft stays pending (ADR-0005)
---  unplaceable:     the drafts cannot be planned at this PR: `submit.review_at` refused it, or the placeable
---                   read failed. The reconcile fails with `error`
---  needs_placeable: still offered, and `placeable` is nil: read it and ask again
---  replace:         `claim` the new `record`, then send `plan`: the old record's drafts still live, with its
---                   event and typed body. `claim.record` is `record`
---@alias lookout.Replacement
---| { kind: "other_account" }
---| { kind: "unofferable" }
---| { kind: "needs_placeable" }
---| { kind: "unplaceable", error: lookout.Error }
---| { kind: "replace", plan: lookout.SubmitPlan, record: lookout.SubmissionRecord, claim: lookout.ReplaceClaim }

-- LC-1: the tab's submission state (core/submit_machine.lua) ----------------------------------------------------------
--
-- Two step functions (AD-6). `submit_machine.unmatched(state, queried_at)` is LC-1's unmatched step, and
-- only its step names the next action (lookout.UnmatchedStep); `submit_machine.transition(state, event)`
-- takes every other event (lookout.SubmitSettledEvent) and answers a lookout.SubmitStep, whose state is
-- never `replacing`, and raises when handed an `unmatched` event. Comments branches only on the step it
-- took, bound to a local (never a trial transition to learn where a step went: FR-036, SC-010), and takes
-- a tab's start state only from `submit_machine.hydrate(live record?)`. `send` leaves only `recorded`,
-- entered only by `record` (a won `new` claim) and `replaced` (a won `replace` claim); `replacing` is
-- entered only by the unmatched step from a query started at or after the record's `settle_until`, so a
-- premature replace cannot be expressed.
--
-- The record is not copied into `unknown`. The live record's one source is the review document, which
-- another session changes (its `replace` tombstones the record and adds its own); a copy held by the tab
-- would be stale exactly when two sessions race. So `retry` carries the record Comments reads from the
-- document at the press, `reconciling` and `replacing` carry that record while their I/O is in flight, and
-- the `replace` claim re-checks it (`expected_id`) under the lock. `unknown.wait_until` is display data, not
-- a guard: it is set only after an in-window query found no match (the time `submit_unknown` names), and
-- both shapes of `unknown` accept exactly `retry` and `reload`; the window itself is enforced by
-- `unmatched` against `record.settle_until`.

---The kinds of lookout.SubmitState, exactly: one per variant below.
---@alias lookout.SubmitStateKind
---| "idle"
---| "recorded"
---| "sent"
---| "posted"
---| "rejected"
---| "unknown"
---| "reconciling"
---| "replacing"

---Every LC-1 state but `replacing`: what `transition` answers, since only the unmatched step enters
---`replacing`.
---@alias lookout.SettledState
---| { kind: "idle" }
---| { kind: "recorded" }                                       -- a won claim; sending is next (no I/O here)
---| { kind: "sent" }                                           -- addPullRequestReview in flight
---| { kind: "posted" }                                         -- settle posted, then clear
---| { kind: "rejected" }                                       -- settle rejected, then clear
---| { kind: "unknown", wait_until: integer? }                  -- a live record, outcome not known
---| { kind: "reconciling", record: lookout.SubmissionRecord }  -- the my_reviews query in flight

---@alias lookout.SubmitState
---| lookout.SettledState
---| { kind: "replacing", record: lookout.SubmissionRecord }    -- the replace claim of `record` in flight

---The kinds of lookout.SubmitEvent, exactly: one per event below.
---@alias lookout.SubmitEventKind
---| "record"
---| "send"
---| "succeed"
---| "reject"
---| "lose"
---| "reload"
---| "match"
---| "replaced"
---| "reconcile_failed"
---| "clear"
---| "retry"
---| "unmatched"
---| "claim_lost_record"
---| "claim_lost_none"

---LC-1's events but `unmatched`: the ones `transition` takes. `claim_lost` is two events: a lost claim
---that met a live record goes to hydrate(existing) = unknown, one that met none to hydrate(nil) = idle.
---@alias lookout.SubmitSettledEvent
---| { kind: "record"|"send"|"succeed"|"reject"|"lose"|"reload"|"match"|"replaced"|"reconcile_failed"|"clear" }
---| { kind: "retry", record: lookout.SubmissionRecord }                 -- the live record, read at the press
---| { kind: "claim_lost_record", existing: lookout.SubmissionRecord }   -- another live record won
---| { kind: "claim_lost_none" }                                         -- lost, and no record is live

---LC-1's events. `unmatched` is taken by its own step, `submit_machine.unmatched(state, queried_at)`.
---@alias lookout.SubmitEvent
---| lookout.SubmitSettledEvent
---| { kind: "unmatched", queried_at: integer }                          -- read just before the query started

---An undeclared (state, event) pair, which does nothing (`s` pressed while a submission is in recorded,
---sent, reconciling or replacing is one). The pair names the state's and the event's kinds, so an illegal
---step reports only kinds LC-1 declares.
---@alias lookout.Illegal { ok: false, illegal: { from: lookout.SubmitStateKind, event: lookout.SubmitEventKind } }

---A `transition` step: the next state, never `replacing` and never with a next action, or illegal.
---@alias lookout.SubmitStep
---| { ok: true, state: lookout.SettledState }
---| lookout.Illegal

---The unmatched step, keyed by the next action, each tied to its state: `replace` from the record's
---`settle_until` on (the replace claim of the record is next), `wait` before it (nothing is sent; the
---pending line names `wait_until`); illegal from any state but reconciling.
---@alias lookout.UnmatchedStep
---| { ok: true, next: "replace", state: { kind: "replacing", record: lookout.SubmissionRecord } }
---| { ok: true, next: "wait", state: { kind: "unknown", wait_until: integer } }
---| lookout.Illegal

-- GitHub's reviews (AS-051) ----------------------------------------------------------------------------------------------

---GitHub's PullRequestReviewState. A review still PENDING has no submittedAt.
---@alias lookout.GhReviewState "PENDING" | "COMMENTED" | "APPROVED" | "CHANGES_REQUESTED" | "DISMISSED"

---The viewer's reviews on the PR (core/gh_parse.lua, from the LookoutMyReviews answer): those read, and those
---that could not be, of which only when they were submitted may be known.
---@class lookout.MyReviews
---@field reviews lookout.ReviewSummary[]
---@field unread lookout.UnreadReview[]

---@class lookout.UnreadReview
---@field submitted_at integer?        epoch seconds; nil: not known

---Whether GitHub holds a recorded submission's review, as submit.match answers it: it does; it is not among
---the viewer's reviews; or it is not among those read, and `unread` others may be it.
---@alias lookout.ReviewMatch
---| { kind: "posted", review: lookout.ReviewSummary }
---| { kind: "absent" }
---| { kind: "unsure", unread: integer }

---A comment of a review, as submit.match compares it. `edited`: changed on GitHub since it was posted, so its
---text is no longer the one sent.
---@class lookout.ReviewComment
---@field path string
---@field body string
---@field edited boolean

---One of the viewer's reviews. `submit.match(record, mine)` takes the first one authored by record.login, on
---record.commit, in a state record.event posts (a posted Approve or Request changes may since be
---DISMISSED), with the recorded body (line endings and trailing whitespace normalized), inline count and
---comments, submitted at or after record.started_at - 5 min.
---@class lookout.ReviewSummary
---@field id string                    GitHub's node id (PRR_...)
---@field author lookout.Actor
---@field commit lookout.Sha?          nil: GitHub gave none
---@field state lookout.GhReviewState
---@field body string
---@field inline_count integer         the review's comments
---@field comments lookout.ReviewComment[]  those that were read, for submit.match
---@field submitted_at integer?        epoch seconds; nil while PENDING

-- On screen: the submit view (AS-047, AS-048, AS-049, FR-055, FR-056) ---------------------------------------------------
--
-- `s` in the review panel with no live record opens the submit view (shell/submit_view.lua, through
-- safe_buf): lookout-safe buffers in floating windows of the review's tab.
--   The summary, a read-only buffer (not acwrite). Its lines, two spaces between parts:
--     "Event: <labels>"            the offered events in ReviewEvent order, each by its label
--                                  (lookout.ReviewEventLabel), the chosen one in brackets:
--                                  "Event: [Comment]  Approve  Request changes"; Comment is chosen first
--     "Inline  <n>"                then one line per draft going inline, as the panel's Pending entries:
--                                  "  <path>:<line>[-<last>]  <first body line>", a file draft "  <path>  <first body line>"
--     "Into the body  <m>"         then, per draft GitHub cannot place (plan.to_body, in body order),
--                                  "  <path>:<line>[-<last>][ (LEFT)]  <first body line>" followed by its
--                                  snapshot, each line as "    > <code>" (FR-056); a file draft "  <path>  <first body line>"
--     Both section headers are present, with 0 when empty.
--   The body editor, a buffer with buftype=acwrite: the current window when the view opens. It starts with
--   the review body typed before and not posted yet, else empty. The review body is its lines joined with
--   "\n", trailing empty lines dropped. The tab keeps it, however the view closes but :q!, until a review
--   holding it is posted.
-- Its keys (keys.views.submit), in normal mode in the body editor:
--   <Tab>  next_event: choose the next offered event, wrapping; with one offered event it stays
--   <C-s>  confirm: submit the chosen event with the body; the view closes
--   q      cancel: close the view; nothing is sent, and the body is kept for the next s
--   :q!    in the body editor: close the view and discard the body
-- `s` with a live record opens no view: it reconciles (LC-1 retry). While a submission is in recorded,
-- sent, reconciling or replacing, `s` does nothing.
--
-- Outcomes, as the user sees them. Each ending of a submission says one line:
--   posted:   that it was posted; the sent drafts leave the panel ("Pending  0 drafts" when none other is
--             left). When the record could not be settled the line says that too, and that s finishes it:
--             the drafts stay until then
--   rejected: result.describe(submit_rejected{per_thread, reason?}), naming each refused thread's reason;
--             every draft stays pending
--   unknown:  result.describe(submit_unknown{pr, retry_after?}); after an in-window query found no match,
--             retry_after is the record's settle_until
--   stale:    the PR no longer takes the chosen event (merged or closed since the view opened): nothing was
--             claimed or sent, and the next s offers what it takes now, with the body
--   lost:     a claim another session beat, nothing sent: that the drafts changed, that its submission is out
--             (as unknown), or that it settled the record

---The label the submit view shows for an event.
---@alias lookout.ReviewEventLabel "Comment" | "Approve" | "Request changes"

---At least one PermittedEvent: element 1 is always present, so a reader may take the first without a
---guard. allowed_events answers `{}` on a target that is no PR; Comments opens no view then, so a list
---it hands the view is always this shape, and submit_view.open raises on an empty one before drawing.
---@alias lookout.NonEmptyPermittedEvents { [1]: lookout.PermittedEvent, [integer]: lookout.PermittedEvent }

---What shell/submit_view.lua draws. Built by Comments from `submit.allowed_events` and the split a plan of
---the current drafts gives (placement depends on neither event nor body).
---@class lookout.SubmitViewModel
---@field pr integer
---@field events lookout.NonEmptyPermittedEvents   allowed_events' answer in its order
---@field inline lookout.Draft[]            the drafts going inline (plan.inline's drafts, in its order)
---@field to_body lookout.Draft[]           plan.to_body, in body order
---@field body string                       the body the editor starts with: typed before and not posted yet, or ""

---What the submit view reports.
---@class lookout.SubmitViewEvents
---@field confirm fun(choice: lookout.PermittedEvent, body: string)   <C-s>: one of model.events, itself (never a copy)
---@field cancel fun(body: string)                                     q, or the view closed otherwise: the body as typed, "" after :q!

---@class lookout.SubmitView
---@field open fun(tab: integer, model: lookout.SubmitViewModel, on: lookout.SubmitViewEvents)   opens the view, or redraws it when open (keeping the body and the chosen event when still offered)
---@field close fun(tab: integer)                                                                 closes it when open

-- The GitHub boundary (AD-8) ---------------------------------------------------------------------------------------------
--
-- Every call is `gh api graphql --input -` with one JSON body { query, variables, operationName } on stdin;
-- no value travels in argv (no -F, -f, --field, --raw-field). The stand-in gh answers by operationName, so
-- these names and the variables it reads are part of the contract. An answer may carry more fields than
-- the ones listed (GitHub's do), which lookout ignores.
--   LookoutMyReviews             read, armed with timeouts.gh_ms; the viewer's reviews on the PR.
--                                data.repository.pullRequest.reviews { pageInfo { hasPreviousPage,
--                                startCursor }, nodes [ { id, author { login }, state, body, submittedAt,
--                                commit { oid }, comments { totalCount } } ] }, newest last.
--   LookoutAddPullRequestReview  addPullRequestReview, armed with timeouts.submit_ms. Its variables carry
--                                GitHub's AddPullRequestReviewInput fields at the top level; the stand-in
--                                reads `commitOID` (plan.commit), `event` (plan.event.event), `body`
--                                (plan.body_final, byte-equal) and `threads` (one DraftPullRequestReviewThread
--                                per plan.inline entry, in its order: { path, body, line, side } and, for a
--                                range, { startLine, startSide }).
--                                Posted: data.addPullRequestReview.pullRequestReview is an object; lookout
--                                needs no field of it.
-- How an addPullRequestReview ends (LC-1):
--   posted    the answer above                                              -> succeed -> settle posted
--   rejected  JSON with a non-empty `errors` list (gh exits non-zero): all or nothing on GitHub, nothing
--             was posted. An error whose `path` holds "threads" followed by an index i refuses the thread
--             sent at threads[i] (0-based): per_thread { draft_id, reason = its message }; any other
--             error's message is the review's `reason`                      -> reject  -> settle rejected
--   unknown   anything else: the submit timeout, a lost connection (a non-zero exit with no JSON answer),
--             a process that fails to start                                 -> lose    -> record kept

---@alias lookout.SubmitGhOperation
---| "LookoutMyReviews"
---| "LookoutAddPullRequestReview"
