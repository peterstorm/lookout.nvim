-- orchestrator/comments_submission: a review tab's submission of its drafts as one GitHub review (LC-1, AD-5; FR-054 to
-- FR-057, FR-102). One per tab, over what the tabs of a Session share. Comments calls press for s and confirm for the
-- submit view's; both return at once and do nothing while a submission runs.
--
-- It runs LC-1 (core/submit_machine) over AD-5's claims and settles, branching only on the steps the machine answers. At
-- rest no state is kept: a press starts one submission from hydrate(live record), and a step the machine refuses is a
-- defect, raised.
--   press    with no live record opens the submit view. With one it queries first: a match settles posted; no match
--            inside the record's window waits (naming settle_until); past it submit.replacement decides what the record
--            becomes, usually a replace claim that sends the same drafts once.
--   confirm  claims a new record, sends, and settles posted or rejected; any other failure leaves the record live
--            (unknown). While a record is live it sends nothing and names when s may retry, and an event the PR no longer
--            takes (merged or closed since the view opened) sends nothing and says so.
-- A submission ends with its tab like any other flow (FR-034): a post already started completes, and the record stays
-- live for the next s. Every ending says one line. The body typed in the submit view is kept, and the view opens with it
-- again, until a review holding it is posted.

local async = require("lookout.async")
local drafts = require("lookout.core.drafts")
local result = require("lookout.core.result")
local review_doc = require("lookout.core.review_doc")
local submit = require("lookout.core.submit")
local submit_machine = require("lookout.core.submit_machine")

local M = {}

local ERROR, WARN, INFO = vim.log.levels.ERROR, vim.log.levels.WARN, vim.log.levels.INFO

---What the tabs of a Session share.
---@class lookout.comments_submission.Deps
---@field gh lookout.CommentsGhPort
---@field open fun(tab: integer, model: lookout.SubmitViewModel, on: lookout.SubmitViewEvents)   the submit view
---@field placeable_of fun(pr: lookout.PrCore): lookout.Result<lookout.submit.Placeable>   comments_reads'
---@field notify lookout.NotifyFn
---@field report fun(e: lookout.Error)
---@field log lookout.LogPort
---@field now fun(): integer
---@field new_id fun(): string
---@field submit_ms integer

---The tab as this module has it.
---@class lookout.comments_submission.Tab
---@field h lookout.ReviewHandle
---@field placed_drafts fun(): lookout.PlacedDraft[]   awaits
---@field run fun(fn: fun(), ended: fun()?)            a flow of the tab; `ended` when it returns or raises
---@field read_threads fun()                           awaits

---@class lookout.comments_submission.Submission
---@field press fun()
---@field confirm fun(choice: lookout.PermittedEvent, body: string)

---@param deps lookout.comments_submission.Deps
---@return fun(tab: lookout.comments_submission.Tab): lookout.comments_submission.Submission
function M.new(deps)
  local notify, report = deps.notify, deps.report
  local viewer ---@type string?  the gh account's login, read once per Session

  ---Names the PR of a live record whose outcome is still unknown, and when s may retry it.
  ---@param pr integer
  ---@param retry_after integer
  local function say_pending(pr, retry_after)
    notify(result.describe({ kind = "submit_unknown", pr = pr, retry_after = retry_after }), WARN)
  end

  ---The gh account's login now: what a send goes by, for the user may have switched accounts since the last one.
  ---@return lookout.Result<string>
  local function current_login()
    local r = async.await(function(cb)
      deps.gh.viewer(cb)
    end)
    if r.ok then
      viewer = r.value
    end
    return r
  end

  ---The gh account's login as last read: enough for what the submit view offers.
  ---@return lookout.Result<string>
  local function viewer_login()
    return viewer and result.ok(viewer) or current_login()
  end

  return function(tab)
    local h = tab.h
    local running ---@type lookout.SubmitState?  where the steps of a submission in flight have taken it; nil at rest
    local kept = "" -- the review body typed and not posted yet
    local submission = {}

    ---@return lookout.ReviewDoc?
    local function doc_of()
      local loaded = h.state:loaded()
      return loaded and loaded.doc
    end

    ---The tab's document as a submission takes it: its drafts on the lines of the PR's head they stand on now
    ---(drafts.follow). The placements are read first, the document as that read ended.
    ---@return lookout.ReviewDoc
    local function doc_to_send()
      local placed = tab.placed_drafts()
      return drafts.follow(assert(doc_of(), "a review tab's document is loaded"), placed, h.target.pr.head_oid)
    end

    ---The LC-1 state of the tab's running submission, where its next step starts.
    ---@return lookout.SubmitState
    local function running_state()
      return assert(running, "an LC-1 step needs a running submission")
    end

    ---Moves the tab's running submission to the state of `s`, the step it just took. Every flow below takes
    ---only the steps the machine declares from where it stands, so a refused step is a defect: raised, and
    ---the submission ends.
    ---@param s lookout.SubmitStep|lookout.UnmatchedStep
    local function adopt(s)
      if not s.ok then
        error(("LC-1 refused %s from %s"):format(s.illegal.event, s.illegal.from), 0)
      end
      running = s.state
    end

    ---One LC-1 step of the tab's running submission, on any event but unmatched.
    ---@param event lookout.SubmitSettledEvent
    local function step(event)
      local s = submit_machine.transition(running_state(), event)
      adopt(s)
    end

    ---LC-1's unmatched step of the tab's running submission: the step, naming the next action.
    ---@param queried_at integer
    ---@return lookout.UnmatchedStep
    local function unmatched_step(queried_at)
      local s = submit_machine.unmatched(running_state(), queried_at)
      adopt(s)
      return s
    end

    ---Runs a submission flow for the tab from LC-1's state at rest, hydrate(live record). While it runs, s
    ---and confirm do nothing; when it returns or raises, the tab is at rest again. One that ends with its tab
    ---is left as it stands: no key reaches a closed tab, and a new one starts from the record.
    ---@param flow fun()
    local function start(flow)
      local doc = doc_of()
      running = submit_machine.hydrate(doc and review_doc.live_record(doc))
      tab.run(flow, function()
        running = nil
      end)
    end

    ---Settles the record (AD-5). Answers why not when the settle failed: the record then stays live, so the
    ---next s reconciles.
    ---@param s lookout.SubmissionSettle
    ---@return string? failure
    local function settle(s)
      local r = async.await(function(cb)
        h.state:settle_submission(s, cb)
      end)
      return not r.ok and result.reason(r.error) or nil
    end

    ---Settles posted: GitHub holds the review (succeed, match), so its body needs no keeping.
    ---@param record lookout.SubmissionRecord
    local function posted(record)
      h.note_review_work()
      if record.typed == kept then
        kept = ""
      end
      local line = ("lookout: the review on PR #%d was posted"):format(record.pr)
      local failure = settle({ kind = "posted", record_id = record.id })
      if failure then
        return notify(("%s, but its record could not be settled (%s); s finishes it, posting nothing"):format(line, failure), WARN)
      end
      step({ kind = "clear" })
      notify(line, INFO)
      tab.run(function() -- its comments are threads now; a flow of its own, so s need not wait for it
        tab.read_threads()
      end)
    end

    ---Keeps `typed`, the text of a review that will not be sent, for the next submit view; what the user typed since
    ---comes first.
    ---@param typed string
    local function keep_body(typed)
      if kept == "" then
        kept = typed
      end
    end

    ---Settles rejected, saying `line`, why nothing was posted, and with it that the record stayed when its settle
    ---failed. True once it is settled.
    ---@param record lookout.SubmissionRecord
    ---@param line string
    ---@param level integer
    ---@return boolean
    local function rejected(record, line, level)
      local failure = settle({ kind = "rejected", record_id = record.id })
      if failure then
        line = ("%s; its record could not be settled (%s), so s asks GitHub about it again first"):format(line, failure)
      end
      notify(line, level)
      return failure == nil
    end

    ---addPullRequestReview of `plan`, whose record a won claim stored. Posted and rejected settle; any other
    ---failure leaves the outcome unknown and the record live, so the next s reconciles. Its cause (a timeout, an
    ---error of GitHub's, gh missing, a spawn error) is named after the unknown line and written to the log, so an
    ---environment problem reads as one and not only as "may have posted". Of an answer that came after the tab
    ---closed nothing is said (FR-034); one that did not post is in the log.
    ---@param plan lookout.SubmitPlan
    ---@param record lookout.SubmissionRecord
    local function send(plan, record)
      step({ kind = "send" })
      ---@param e lookout.Error
      ---@return string
      local function cause_of(e)
        return e.kind == "submit_unknown" and e.cause or result.reason(e)
      end
      local r = async.await(function(cb)
        deps.gh.submit_review(plan, cb)
      end, function(late)
        if not late.ok then
          deps.log(("submit of the review on PR #%d, answered after its review was closed: %s"):format(record.pr, cause_of(late.error)))
        end
      end)
      if r.ok then
        step({ kind = "succeed" })
        return posted(record)
      elseif r.error.kind == "submit_rejected" then
        step({ kind = "reject" })
        if rejected(record, result.describe(r.error), ERROR) then
          step({ kind = "clear" })
        end
        return
      end
      step({ kind = "lose" })
      local cause = cause_of(r.error)
      deps.log(("submit of the review on PR #%d: outcome unknown, the cause: %s"):format(record.pr, cause))
      notify(result.describe({ kind = "submit_unknown", pr = record.pr, cause = cause }), WARN)
    end

    ---A lost claim, in which nothing was sent. The claim's step goes by the document: unknown while a record is
    ---live in it, idle when none is. What is said goes by why the claim lost:
    ---  drafts_changed   another session changed the drafts it would have sent; a replace leaves its old record
    ---                   live, so the next s asks GitHub again
    ---  another record   its session's submission is out: named with its window
    ---  none             a replace found its old record already settled by another session
    ---@param outcome lookout.ClaimOutcome
    local function lost(outcome)
      local existing = review_doc.live_record(outcome.doc)
      step(existing and { kind = "claim_lost_record", existing = existing } or { kind = "claim_lost_none" })
      if outcome.kind == "drafts_changed" then
        local next_s = existing and "s asks GitHub about it again, then sends them as they are now" or "s shows them again"
        return notify(("lookout: the drafts changed in another session before the review was sent, so nothing was sent; %s"):format(next_s), WARN)
      elseif existing then
        return say_pending(existing.pr, existing.settle_until)
      end
      notify("lookout: another session settled the recorded review meanwhile, so nothing was sent; s shows the drafts still pending", WARN)
    end

    ---Claims `claim`; a won claim sends `plan`, a lost or failed one ends the press. The claim's kind names its
    ---steps: a new one won is `record`, and failed takes none (the press ends where it began); a replace won is
    ---`replaced`, failed `reconcile_failed`.
    ---@param claim lookout.SubmissionClaim
    ---@param plan lookout.SubmitPlan
    local function claim_and_send(claim, plan)
      local replacing = claim.kind == "replace"
      local r = async.await(function(cb)
        h.state:claim_submission(claim, cb)
      end)
      if not r.ok then
        if replacing then
          step({ kind = "reconcile_failed" })
        end
        return report(r.error)
      end
      local outcome = r.value ---@type lookout.ClaimOutcome
      if outcome.kind ~= "claimed" then
        return lost(outcome)
      end
      step({ kind = replacing and "replaced" or "record" })
      send(plan, claim.record)
    end

    ---confirm: plans the tab's drafts with the chosen event and body, claims a new record and sends. The target
    ---may have been read again since the event was offered: one it no longer takes claims and sends nothing.
    ---@param choice lookout.PermittedEvent
    ---@param body string
    local function send_new(choice, body)
      local pr = h.target.pr
      local login = current_login()
      if not login.ok then
        return report(login.error)
      end
      local at = submit.review_at(pr, login.value)
      if not at.ok then
        return report(at.error)
      end
      local placeable = deps.placeable_of(pr)
      if not placeable.ok then
        return report(placeable.error)
      end
      if not submit.permitted_for(h.target, login.value, choice.event) then
        local event = choice.event:lower():gsub("_", " ")
        return notify(("lookout: PR #%d no longer takes the chosen event (%s), so nothing was sent; s offers what it takes now, your text kept"):format(pr.number, event), WARN)
      end
      local doc = doc_to_send()
      local plan = submit.plan(review_doc.live(doc.drafts), placeable.value, choice, body, at.value)
      local record = submit.record_of(deps.new_id(), plan, doc, deps.now(), deps.submit_ms)
      claim_and_send({ kind = "new", record = record }, plan)
    end

    ---Past the window with no review found, `old` becomes what submit.replacement answers: replaced in one
    ---claim and its drafts sent once; settled rejected, nothing posted and every draft and its text kept, when the
    ---target no longer offers its event or gh is logged in as someone else; or left live when the drafts cannot be
    ---placed or the login not read. It is asked first without the
    ---placeable lines, so they are read only when its answer needs them, and again with the document (its
    ---drafts on the head's lines) and clock as the reads ended.
    ---@param old lookout.SubmissionRecord
    local function replace(old)
      local login = current_login()
      if not login.ok then
        step({ kind = "reconcile_failed" })
        return report(login.error)
      end
      local id = deps.new_id()
      ---@param doc lookout.ReviewDoc
      ---@param placeable lookout.Result<lookout.submit.Placeable>?
      ---@return lookout.Replacement
      local function ask(doc, placeable)
        return submit.replacement({
          target = h.target,
          old = old,
          viewer = login.value,
          doc = doc,
          placeable = placeable,
          id = id,
          now = deps.now(),
          submit_ms = deps.submit_ms,
        })
      end
      local answer = ask(assert(doc_of(), "a review tab's document is loaded"), nil)
      if answer.kind == "needs_placeable" then
        local placeable = deps.placeable_of(h.target.pr)
        answer = ask(doc_to_send(), placeable)
      end
      if answer.kind == "replace" then
        return claim_and_send(answer.claim, answer.plan)
      end
      step({ kind = "reconcile_failed" })
      if answer.kind == "unplaceable" then
        return report(answer.error)
      end
      assert(answer.kind ~= "needs_placeable", "submit.replacement asked again for the placeable lines it was given")
      keep_body(old.typed)
      local why = answer.kind == "unofferable" and "this PR no longer takes its event"
        or ("it was written as @%s, while gh is now logged in as @%s"):format(old.login, login.value)
      rejected(old, ("lookout: the review recorded for PR #%d never reached GitHub and %s, so it was not sent; its drafts stay pending"):format(old.pr, why), WARN)
    end

    ---s with a live record (AS-051): the viewer's reviews first. A match settles posted; no match ends
    ---inside the record's window (nothing sent) or, past it, replaces the record. While one of the reviews could
    ---not be read and may be it, nothing is sent and the record stays: it could be posted twice.
    ---@param record lookout.SubmissionRecord
    local function reconcile(record)
      local queried_at = deps.now()
      local r = async.await(function(cb)
        deps.gh.my_reviews(record.pr, record.login, cb)
      end)
      if not r.ok then
        step({ kind = "reconcile_failed" })
        return report(r.error)
      end
      local found = submit.match(record, r.value)
      if found.kind == "posted" then
        step({ kind = "match" })
        return posted(record)
      elseif found.kind == "unsure" then
        step({ kind = "reconcile_failed" })
        local which = found.unread == 1 and "one of your reviews" or ("%d of your reviews"):format(found.unread)
        return notify(("lookout: %s on PR #%d could not be read and may be the one sent before, so nothing was sent; look at the PR on GitHub (:Lookout log says what could not be read)"):format(which, record.pr), WARN)
      end
      local unmatched = unmatched_step(queried_at)
      if unmatched.next == "replace" then
        return replace(unmatched.state.record)
      end
      say_pending(record.pr, unmatched.state.wait_until)
    end

    ---s with no live record: the submit view, offering the events allowed and the drafts as a plan of them
    ---splits (placement depends on neither event nor body).
    local function open_submit()
      local pr = h.target.pr
      local login = viewer_login()
      if not login.ok then
        return report(login.error)
      end
      local at = submit.review_at(pr, login.value)
      if not at.ok then
        return report(at.error)
      end
      local events = submit.allowed_events(h.target, login.value)
      if #events == 0 then
        return
      end
      local placeable = deps.placeable_of(pr)
      if not placeable.ok then
        return report(placeable.error)
      end
      local doc = doc_to_send()
      if running then
        return -- an earlier s opened a view, already confirmed: a second would offer what is being sent
      end
      local plan = submit.plan(review_doc.live(doc.drafts), placeable.value, events[1], "", at.value)
      local model = {
        pr = pr.number,
        events = events,
        inline = vim.tbl_map(function(thread)
          return review_doc.live_value(doc.drafts, thread.draft_id)
        end, plan.inline),
        to_body = plan.to_body,
        body = kept,
      }
      deps.open(h.tab, model, {
        confirm = submission.confirm,
        cancel = function(body)
          kept = body
        end,
      })
    end

    function submission.press()
      local doc = doc_of()
      if not (doc and h.target.pr) or running then
        return
      end
      local record = review_doc.live_record(doc)
      if not record then
        return tab.run(open_submit)
      end
      start(function()
        step({ kind = "retry", record = record })
        reconcile(record)
      end)
    end

    function submission.confirm(choice, body)
      if not h.current() then
        return
      end
      kept = body -- the view that held it is closed: kept until a review holding it is posted
      local doc = doc_of()
      if not (doc and h.target.pr) or running then
        return
      end
      -- A record went live since the view opened (a reload brought another session's): a new claim would
      -- lose to it, so nothing is claimed and the next s reconciles it.
      local record = review_doc.live_record(doc)
      if record then
        return say_pending(record.pr, record.settle_until)
      end
      start(function()
        send_new(choice, body)
      end)
    end

    return submission
  end
end

return M
