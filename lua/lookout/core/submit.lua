-- core/submit: what a review submission may be, what it sends, the record it stores and what replaces it
-- when GitHub never got it (AD-5, AD-6, FR-035, FR-055, FR-056, FR-057, NFR-013). Pure: the target,
-- drafts, diff, ids, clock and GitHub's answers arrive as parameters.
--
-- Owned rule (tests/matrix/submit_events_spec.lua): Approve and Request changes are impossible on one's
-- own, merged or closed PRs. `allowed_events` is the only constructor of a PermittedEvent; outside
-- lua/lookout/types/, `permitted = true` appears only in this file, and the event names only here and in
-- core/review_event.lua, which holds the vocabulary and permits nothing. Each value it builds is
-- registered in a private, weakly keyed table with the event it was built for, and `is_permitted` accepts
-- only those values, unchanged: one built by hand, copied, or edited after issue fails closed in `plan`
-- and in `gh_mutation.submit_review`.
--
-- Shapes this module reads and builds (declared in types/submit.lua, CT-7):
--   PermittedEvent  { event: ReviewEvent, permitted: true }
--   ReviewSummary   { id: string, author: Actor, commit: Sha?, state: string, body: string,
--                     inline_count: integer, submitted_at: integer? }   -- gh_parse's my_reviews answer;
--                     state is GitHub's PullRequestReviewState; nil submitted_at: not submitted (PENDING)
--   InlineThread    { kind: "lines", draft_id, path, side: Side, range: LineRange, body }
--                 | { kind: "file", draft_id, path, body }
--   SubmitAt        { login, pr, pr_id: string (PrCore.id, never ""), commit }   -- review_at's answer;
--                     a PR without a node id is refused there as local_failed, before any GitHub call
--   SubmitPlan      { login, pr, pr_id: string (from SubmitAt; not fingerprinted), commit,
--                     event: PermittedEvent, inline: InlineThread[] (by draft id),
--                     to_body: Draft[] (in body order), body_final: string, fingerprint: string }
--   SubmissionRecord, ReplacementInput, Replacement: see types/submit.lua

local result = require("lookout.core.result")
local review_event = require("lookout.core.review_event")
local sha256 = require("lookout.core.sha256")
local text = require("lookout.core.text")

local M = {}

---GitHub's review events, in the order the submit view offers them (core/review_event). allowed_events
---reads only this private copy, so a caller editing the exported copy below widens nothing it issues.
---@type lookout.ReviewEvent[]
local ALL_EVENTS = review_event.list()

local COMMENT_ONLY = { "COMMENT" }

---A copy of GitHub's review events, in the submit view's order, for the submit view's labels.
---@type lookout.ReviewEvent[]
M.EVENTS = review_event.list()

---The PermittedEvents allowed_events built, each with the event it was built for. Weak keys: a value
---no caller holds any more is collected.
---@type table<lookout.PermittedEvent, lookout.ReviewEvent>
local issued = setmetatable({}, { __mode = "k" })

---@param event lookout.ReviewEvent
---@return lookout.PermittedEvent
local function permit(event)
  local p = { event = event, permitted = true }
  issued[p] = event
  return p
end

---@param pr lookout.PrCore
---@param viewer string
---@return boolean
local function own(pr, viewer)
  local author = pr.author
  return pr.viewer_is_author or (author.kind == "user" and author.login:lower() == viewer:lower())
end

---target kind -> the events it allows the viewer (false: no PR, nothing to submit; a kind absent from
---the table is outside the closed set)
---@type table<lookout.ReviewTargetKind, (fun(target: lookout.ReviewTarget, viewer: string): lookout.ReviewEvent[])|false>
local EVENTS_FOR = {
  open_pr = function(target, viewer)
    return own(target.pr, viewer) and COMMENT_ONLY or ALL_EVENTS
  end,
  merged_pr = function()
    return COMMENT_ONLY
  end,
  closed_pr = function()
    return COMMENT_ONLY
  end,
  commit = false,
  branch = false,
  since_last_look = false,
}

---The events the viewer may submit on the target, each a fresh PermittedEvent: Comment only on the
---viewer's own PR (GitHub's flag, or the author's login in any case) and on merged and closed PRs;
---nothing on a target that is no PR. A target kind outside the closed set is a defect, raised.
---@param target lookout.ReviewTarget
---@param viewer string  the gh account's login
---@return lookout.PermittedEvent[]
function M.allowed_events(target, viewer)
  local events_for = EVENTS_FOR[target.kind]
  if events_for == nil then
    error(("ReviewTarget kind outside the closed set: %s"):format(tostring(target.kind)), 2)
  end
  if not events_for then
    return {}
  end
  local out = {}
  for i, event in ipairs(events_for(target, viewer)) do
    out[i] = permit(event)
  end
  return out
end

---Whether `value` is a PermittedEvent allowed_events built, its fields as it built them.
---@param value any
---@return boolean
function M.is_permitted(value)
  return type(value) == "table" and issued[value] ~= nil and issued[value] == value.event and value.permitted == true
end

---The latest moment a review can still be in flight from a send started at `started_at`, stored with
---the record at claim time (AD-5): the client kills the send at its timeout, rounded up to a whole
---second, and 30 s cover GitHub ending the request and the claim-to-send gap.
---@param started_at integer  epoch seconds
---@param submit_ms integer
---@return integer
function M.settle_until(started_at, submit_ms)
  return started_at + math.ceil(submit_ms / 1000) + 30
end

-- Placeable lines -------------------------------------------------------------------------------------

---@alias lookout.submit.Placeable table<string, { LEFT: table<integer, true>, RIGHT: table<integer, true> }>

---The lines GitHub can place an inline comment on: every line of every hunk of the PR's `-U3` diff,
---context included, per side, keyed by the file's path (a renamed file's new path). A file in the diff
---with no hunk (binary, mode-only) is present with no line, so a file-level comment can still go
---inline; a file outside the diff is absent.
---@param files lookout.FileDiff[]  hunks.parse of the base...head diff with 3 lines of context
---@return lookout.submit.Placeable
function M.placeable(files)
  local out = {}
  for _, file in ipairs(files) do
    local sides = out[file.path] or { LEFT = {}, RIGHT = {} }
    for _, h in ipairs(file.hunks) do
      for l = h.old_start, h.old_start + h.old_count - 1 do
        sides.LEFT[l] = true
      end
      for l = h.new_start, h.new_start + h.new_count - 1 do
        sides.RIGHT[l] = true
      end
    end
    out[file.path] = sides
  end
  return out
end

-- Plan ------------------------------------------------------------------------------------------------

---Line draft kind -> its side and lines: a suggestion is always on the RIGHT. With "file", the closed
---set of Draft kinds plan accepts.
---@type table<string, fun(d: lookout.LineDraft): lookout.Side, lookout.LineRange>
local LINES_OF = {
  line = function(d)
    return d.side, { first = d.line, last = d.line }
  end,
  range = function(d)
    return d.side, d.range
  end,
  suggestion = function(d)
    return "RIGHT", d.range
  end,
}

---A line draft's side and lines; plan has already refused any kind outside LINES_OF.
---@param d lookout.LineDraft
---@return lookout.Side side
---@return lookout.LineRange range
local function lines_of(d)
  return LINES_OF[d.kind](d)
end

---`lines` in a backtick fence longer than any backtick run inside them, optionally with an info string.
---@param lines string[]
---@param info string?
---@return string
local function fenced(lines, info)
  local body = table.concat(lines, "\n")
  local fence = text.fence_for(body)
  local open = fence .. (info or "")
  return #lines == 0 and (open .. "\n" .. fence) or table.concat({ open, body, fence }, "\n")
end

---Joins the non-empty parts with `sep`.
---@param parts string[]
---@param sep string
---@return string
local function join(parts, sep)
  local kept = {}
  for _, p in ipairs(parts) do
    if p ~= "" then
      kept[#kept + 1] = p
    end
  end
  return table.concat(kept, sep)
end

---The comment GitHub shows for a draft placed inline: a suggestion adds GitHub's suggestion block.
---@param d lookout.Draft
---@return string
local function inline_body(d)
  if d.kind == "suggestion" then
    return join({ d.body, fenced(d.replacement, "suggestion") }, "\n\n")
  end
  return d.body
end

---A draft that cannot go inline, as review-body text (FR-056, FR-105): `path:line` (`path:first-last`,
---` (LEFT)` for the old side), the code it was written on quoted from its snapshot, its text, and a
---suggestion's lines. A file draft is its path and its text.
---@param d lookout.Draft
---@return string
local function body_section(d)
  if d.kind == "file" then
    return join({ d.path, d.body }, "\n")
  end
  local side, range = lines_of(d)
  local where = range.first == range.last and tostring(range.first) or ("%d-%d"):format(range.first, range.last)
  local parts = {
    d.path .. ":" .. where .. (side == "LEFT" and " (LEFT)" or ""),
    #d.snapshot > 0 and fenced(d.snapshot) or "",
    d.body,
  }
  if d.kind == "suggestion" then
    parts[#parts + 1] = "suggested change:\n" .. fenced(d.replacement)
  end
  return join(parts, "\n")
end

---The inline thread for `d`, or nil when GitHub cannot place it: a file draft needs its file in the
---diff; a line draft needs to be written at the reviewed commit (its line numbers are that commit's)
---with every line of its range placeable on its side, so the range lies within one hunk.
---@param d lookout.Draft
---@param placeable lookout.submit.Placeable
---@param commit lookout.Sha
---@return lookout.InlineThread?
local function inline_thread(d, placeable, commit)
  local file = placeable[d.path]
  if d.kind == "file" then
    return file and { kind = "file", draft_id = d.id, path = d.path, body = d.body } or nil
  end
  if not file or d.commit ~= commit then
    return nil
  end
  local side, range = lines_of(d)
  for l = range.first, range.last do
    if not file[side][l] then
      return nil
    end
  end
  return { kind = "lines", draft_id = d.id, path = d.path, side = side, range = range, body = inline_body(d) }
end

---A draft's first line for body order; a file draft sorts before every line.
---@param d lookout.Draft
---@return integer
local function first_line(d)
  return d.kind == "file" and 0 or select(2, lines_of(d)).first
end

---Body order: by path, a file draft first, then by first line, then by id.
---@param a lookout.Draft
---@param b lookout.Draft
---@return boolean
local function body_order(a, b)
  local la, lb = first_line(a), first_line(b)
  if a.path ~= b.path then
    return a.path < b.path
  elseif la ~= lb then
    return la < lb
  end
  return a.id < b.id
end

---Each field as `<length>:<value>`, so no two field lists encode alike.
---@param fields (string|integer)[]
---@return string
local function encode(fields)
  local out = {}
  for i, f in ipairs(fields) do
    local s = tostring(f)
    out[i] = #s .. ":" .. s
  end
  return table.concat(out)
end

---The canonical fingerprint of a submission: SHA-256 over login, PR, commit, event, the final body and
---every inline thread in draft-id order.
---@param plan lookout.SubmitPlan  without its fingerprint yet
---@return string  64 hex digits
local function fingerprint(plan)
  local fields = { plan.login, plan.pr, plan.commit, plan.event.event, plan.body_final, #plan.inline }
  for _, t in ipairs(plan.inline) do
    local first, last = t.range and t.range.first or "", t.range and t.range.last or ""
    vim.list_extend(fields, { t.kind, t.draft_id, t.path, t.side or "", first, last, t.body })
  end
  return sha256.hex(encode(fields))
end

---Who reviews which PR at which head, parsed from the PR as GitHub reported it: the one way to a
---SubmitAt. addPullRequestReview names the PR by its node id, so a PR whose answer carried none
---(PrCore.id nil, or not a non-empty string) is refused here as local_failed{op = "submit"} naming the
---missing id and the PR, before any GitHub call: the id is GitHub's to give, never lookout's to invent.
---@param pr lookout.PrCore
---@param login string  the gh account's login
---@return lookout.Result<lookout.SubmitAt>
function M.review_at(pr, login)
  local id = pr.id
  if type(id) ~= "string" or id == "" then
    return result.err({
      kind = "local_failed",
      op = "submit",
      detail = ("PR #%d has no GitHub node id (PrCore.id), which addPullRequestReview needs as pullRequestId, so nothing was sent; reload the PR and submit again"):format(pr.number),
    })
  end
  return result.ok({ login = login, pr = pr.number, pr_id = id, commit = pr.head_oid })
end

---The review to send (FR-054, FR-056): each draft GitHub can place goes inline, every other one into
---the body after the reviewer's text, so no draft is lost. A `choice` that is not a PermittedEvent, a
---draft kind outside the closed set, or an `at.pr_id` that is not a non-empty string (M.review_at
---refuses a PR without one), is a defect (no submission path can produce one), raised at the caller.
---@param drafts lookout.Draft[]
---@param placeable lookout.submit.Placeable  M.placeable of the reviewed diff
---@param choice lookout.PermittedEvent
---@param body string  the review body the reviewer typed
---@param at lookout.SubmitAt  M.review_at's answer: who reviews which PR at which head
---@return lookout.SubmitPlan
function M.plan(drafts, placeable, choice, body, at)
  if not M.is_permitted(choice) then
    error("submit.plan needs a PermittedEvent from submit.allowed_events", 2)
  end
  if type(at.pr_id) ~= "string" or at.pr_id == "" then
    error(("submit.plan needs at.pr_id, the PR's node id, as a non-empty string (submit.review_at), got %s"):format(vim.inspect(at.pr_id)), 2)
  end
  local inline, to_body = {}, {}
  for _, d in ipairs(drafts) do
    if d.kind ~= "file" and not LINES_OF[d.kind] then
      error(("Draft kind outside the closed set: %s"):format(tostring(d.kind)), 2)
    end
    local thread = inline_thread(d, placeable, at.commit)
    if thread then
      inline[#inline + 1] = thread
    else
      to_body[#to_body + 1] = d
    end
  end
  table.sort(inline, function(a, b)
    return a.draft_id < b.draft_id
  end)
  table.sort(to_body, body_order)
  local sections = { body }
  for _, d in ipairs(to_body) do
    sections[#sections + 1] = body_section(d)
  end
  local plan = {
    login = at.login,
    pr = at.pr,
    pr_id = at.pr_id,
    commit = at.commit,
    event = choice,
    inline = inline,
    to_body = to_body,
    body_final = join(sections, "\n\n"),
  }
  plan.fingerprint = fingerprint(plan)
  return plan
end

-- Reconciliation --------------------------------------------------------------------------------------

---Submit event -> the GitHub review states a posted review of that event can have. A posted Approve or
---Request changes can since have been dismissed; it was still posted.
---@type table<lookout.ReviewEvent, table<string, true>>
local POSTED_STATES = {
  COMMENT = { COMMENTED = true },
  APPROVE = { APPROVED = true, DISMISSED = true },
  REQUEST_CHANGES = { CHANGES_REQUESTED = true, DISMISSED = true },
}

---How far before `started_at` GitHub's submittedAt may be and still be this attempt (clock skew).
local SKEW_S = 5 * 60

---The one normalization before bodies are compared: CRLF and lone CR become LF, and trailing
---whitespace goes from every line and from the end, as GitHub and browsers may change those.
---@param s string
---@return string
local function normalized_body(s)
  return (s:gsub("\r\n?", "\n"):gsub("[ \t]+\n", "\n"):gsub("%s+$", ""))
end

---The review GitHub holds for a recorded submission (AD-5, AS-051): authored by the recorded login (any
---case), on the recorded commit, in a state its event posts, with the recorded body (after
---normalized_body) and inline count, submitted at or after started_at - 5 min. The first such review,
---or nil.
---@param record lookout.SubmissionRecord
---@param reviews lookout.ReviewSummary[]  gh.my_reviews of record.login
---@return lookout.ReviewSummary?
function M.match(record, reviews)
  local states = POSTED_STATES[record.event]
  local login, body = record.login:lower(), normalized_body(record.body)
  for _, r in ipairs(reviews) do
    if
      r.author.kind == "user"
      and r.author.login:lower() == login
      and r.commit == record.commit
      and states[r.state]
      and r.inline_count == record.inline_count
      and r.submitted_at ~= nil
      and r.submitted_at >= record.started_at - SKEW_S
      and normalized_body(r.body) == body
    then
      return r
    end
  end
  return nil
end

---Whether the review `record` sent holds `typed`, the text of a review body: it is the whole body, or its
---start, before the sections of the drafts sent in it (M.plan joins them so).
---@param record lookout.SubmissionRecord
---@param typed string
---@return boolean
function M.holds_body(record, typed)
  return record.body == typed or vim.startswith(record.body, typed .. "\n\n")
end

-- Record and replacement ------------------------------------------------------------------------------

---The revision `doc` holds of a draft the plan sends. A draft it lacks is a defect, raised at
---record_of's caller.
---@param doc lookout.ReviewDoc
---@param draft_id string
---@return string
local function sent_rev(doc, draft_id)
  local item = doc.drafts[draft_id]
  if not item then
    error(('submit.record_of needs every draft the plan sends in doc.drafts, which lacks "%s"'):format(draft_id), 3)
  end
  return item.rev
end

---The record a won claim stores before `plan` is sent (AD-5): what it sends, the revision `doc` holds of
---each draft it sends, and the window its outcome may still arrive in. A plan sending a draft `doc` lacks
---was not made from it: a defect, raised at the caller.
---@param id string
---@param plan lookout.SubmitPlan
---@param doc lookout.ReviewDoc  the document the plan's drafts were read from
---@param started_at integer  epoch seconds
---@param submit_ms integer
---@return lookout.SubmissionRecord
function M.record_of(id, plan, doc, started_at, submit_ms)
  local revs = {}
  for _, t in ipairs(plan.inline) do
    revs[t.draft_id] = sent_rev(doc, t.draft_id)
  end
  for _, d in ipairs(plan.to_body) do
    revs[d.id] = sent_rev(doc, d.id)
  end
  return {
    id = id,
    login = plan.login,
    pr = plan.pr,
    commit = plan.commit,
    event = plan.event.event,
    body = plan.body_final,
    inline_count = #plan.inline,
    draft_revs = revs,
    fingerprint = plan.fingerprint,
    started_at = started_at,
    settle_until = M.settle_until(started_at, submit_ms),
  }
end

---The event the target offers now for one chosen or recorded earlier, or nil when it no longer offers it (an
---Approve from before the PR was merged): only allowed_events builds the value plan takes.
---@param target lookout.ReviewTarget
---@param login string  the gh account's login
---@param event lookout.ReviewEvent
---@return lookout.PermittedEvent?
function M.permitted_for(target, login, event)
  for _, p in ipairs(M.allowed_events(target, login)) do
    if p.event == event then
      return p
    end
  end
  return nil
end

---The drafts `record` sent that are still live in `doc`, in no particular order (plan sorts them).
---@param record lookout.SubmissionRecord
---@param doc lookout.ReviewDoc
---@return lookout.Draft[]
local function live_sent(record, doc)
  local out = {}
  for id in pairs(record.draft_revs) do
    local item = doc.drafts[id]
    if item and not item.deleted then
      out[#out + 1] = item.value
    end
  end
  return out
end

---The body to send again as the one the reviewer typed for `record`. The recorded body is that text, then
---the body sections of the drafts sent then; `sections` are those of the drafts sent now (a plan of them
---with an empty body). They are stripped only when they still end the recorded body; otherwise (a draft
---edited since, or gone inline to body because the head moved) all of it is kept. Either way the section
---of a sent draft deleted or changed since can remain in it: no text is lost, but it may be sent again.
---@param record lookout.SubmissionRecord
---@param sections string
---@return string
local function typed_body(record, sections)
  if sections == "" then
    return record.body
  elseif record.body == sections then
    return ""
  end
  local tail = "\n\n" .. sections
  if #record.body > #tail and record.body:sub(-#tail) == tail then
    return record.body:sub(1, #record.body - #tail)
  end
  return record.body
end

---What an unmatched submission past its settle window becomes (AD-6, FR-035): the drafts it sent, planned
---again with its event and typed body, in a replace claim. The recorded event is decided first, so the
---caller asks with no `placeable`, reads it only on `needs_placeable`, and asks again.
---@param input lookout.ReplacementInput
---@return lookout.Replacement
function M.replacement(input)
  local target, old, doc, placeable = input.target, input.old, input.doc, input.placeable
  local choice = M.permitted_for(target, old.login, old.event)
  if not choice then
    return { kind = "unofferable" }
  end
  local at = M.review_at(target.pr, old.login)
  if not at.ok then
    return { kind = "unplaceable", error = at.error }
  elseif placeable == nil then
    return { kind = "needs_placeable" }
  elseif not placeable.ok then
    return { kind = "unplaceable", error = placeable.error }
  end
  local sent = live_sent(old, doc)
  local sections = M.plan(sent, placeable.value, choice, "", at.value).body_final
  local plan = M.plan(sent, placeable.value, choice, typed_body(old, sections), at.value)
  local record = M.record_of(input.id, plan, doc, input.now, input.submit_ms)
  return {
    kind = "replace",
    plan = plan,
    record = record,
    claim = { kind = "replace", expected_id = old.id, record = record },
  }
end

return M
