-- orchestrator/comments: the drafts, threads, refused replies, local notes and review submission of every
-- review tab (AD-1, AD-5, AD-6, AD-20, AD-24; LC-1; FR-039, FR-050 to FR-058, FR-102, FR-105, FR-107).
-- Types: lookout.CommentsOrchestrator, lookout.CommentsPorts (types/comments.lua, CT-6) and the
-- submission's (types/submit.lua, CT-7). One per Session; Review's on_open hands it each tab's
-- ReviewHandle (attach). Its keys (]t [t K s c S C y) are registered by its wiring, not here.
--
-- No StorePort and no GitPort: the review document is reached only through the tab's ReviewState (apply's
-- DocChanges, claim_submission, settle_submission), objects only through the ObjectStore. Every public
-- method returns at once; its work runs in a coroutine (async.run) that calls the tab's token,
-- handle.current(), after every await and drops the work once the tab is gone, so a closed tab gets no
-- float, sign or notification (NFR-006, tests/matrix/stale_work_spec.lua).
--
--   attach       a PR's threads read into state:set_threads, the drafts placed and the signs drawn; the
--                panel's thread and draft lines (a note's line is a draft line carrying the note's id)
--                open the thread view and the composer. Every fan-out of the state places the drafts
--                again and redraws the signs; a reload (R, FocusGained) reads the threads again.
--   placement    drafts.place_all decides where each draft stands; Comments only answers its
--                lookout.DraftDrift: head when it was written at the loaded head, else the drift from its
--                side's file at its commit to the loaded one, or unreadable when that drift cannot be read
--                (outdated, never left at its stored lines). A read drift is kept for the tab's life; a
--                failed read is said once and kept only until the next reload, which reads it again.
--   compose      c, S, C on a PR: a draft at the PR's pushed head (FR-039), its code read from the
--                ObjectStore and the requested lines translated from the buffer they were picked in (both
--                compared sanitized, as the object buffer shows them; the draft keeps git's code); on a
--                target without a PR, a local note on the reviewed commit or the working tree. A draft or
--                note on the same lines is resumed. The composer's save and q store the text, :q! deletes
--                what was stored.
--   threads      a reply and a resolve toggle post at once. GitHub's refusal is one message; a refused
--                reply's text stays in the reply area and is stored (put_refused) until a retry posts or
--                :q! drops it; after a failed toggle the threads are read again.
--   submission   LC-1 (core/submit_machine.lua) over AD-5's claims and settles, branching only on the steps
--                the machine answers. At rest the tab's LC-1 state is hydrate(live record); a press runs
--                one submission from there, and a step the machine refuses is a defect, raised. s with no
--                live record opens the submit view; confirm claims a new record, sends, and settles posted
--                or rejected, any other failure leaving the record live (unknown); confirm while a record
--                is live sends nothing and names when s may retry. s with a live record queries first: a
--                match settles posted; no match inside the record's window waits (naming settle_until);
--                past it the same drafts are planned again and a replace claim sends them once.
--   copy_notes   y: every local note as markdown into the unnamed register; a note whose lines moved to the
--                loaded commit is copied, and written back, at its new lines; one whose drift cannot be
--                read is outdated, copied at the lines it was written on, and the message counts it.

local async = require("lookout.async")
local anchor = require("lookout.core.anchor")
local drafts = require("lookout.core.drafts")
local drift = require("lookout.core.drift")
local need = require("lookout.core.object_need")
local notes = require("lookout.core.notes")
local result = require("lookout.core.result")
local submit = require("lookout.core.submit")
local submit_machine = require("lookout.core.submit_machine")
local text = require("lookout.core.text")
local threads = require("lookout.core.threads")

local M = {}

local ERROR, WARN, INFO = vim.log.levels.ERROR, vim.log.levels.WARN, vim.log.levels.INFO

---What the thread view does with its reply area: keep what the user typed, or empty it (a reply posted).
---@type lookout.ReplyArea, lookout.ReplyArea
local LEAVE, EMPTY = { kind = "leave" }, { kind = "empty" }

---Where a draft or note stands against the loaded content (CT-6): written on it, or its drift unreadable.
---@type lookout.DraftDrift, lookout.DraftDrift
local AT_HEAD, UNREADABLE = { kind = "head" }, { kind = "unreadable" }

-- Pure ----------------------------------------------------------------------------------------------------

---A document section's live values, by id.
---@param section table<string, { deleted: boolean, value: any }>
---@return any[]
local function live_values(section)
  local ids = vim.tbl_keys(section)
  table.sort(ids)
  local out = {}
  for _, id in ipairs(ids) do
    if not section[id].deleted then
      out[#out + 1] = section[id].value
    end
  end
  return out
end

---The live value a section holds under `id`, or nil.
---@param section table<string, { deleted: boolean, value: any }>
---@param id string
---@return any?
local function live_value(section, id)
  local item = section[id]
  return item and not item.deleted and item.value or nil
end

---The document's live submission record (at most one, AD-5), or nil.
---@param doc lookout.ReviewDoc?
---@return lookout.SubmissionRecord?
local function live_record(doc)
  return doc and live_values(doc.submissions)[1] or nil
end

---`n` for one line, `first-last` for more.
---@param r lookout.LineRange
---@return string
local function span(r)
  return r.first == r.last and tostring(r.first) or ("%d-%d"):format(r.first, r.last)
end

---@param list lookout.Thread[]
---@param id string
---@return lookout.Thread?
local function find_thread(list, id)
  for _, t in ipairs(list) do
    if t.id == id then
      return t
    end
  end
  return nil
end

---The threads with the one named `id` replaced by `change(it)`.
---@param list lookout.Thread[]
---@param id string
---@param change fun(t: lookout.Thread): lookout.Thread
---@return lookout.Thread[]
local function with_thread(list, id, change)
  return vim.tbl_map(function(t)
    return t.id == id and change(t) or t
  end, list)
end

---Where a target's new comments go: a PR's are drafts at its pushed head (FR-039); a commit's and a
---catch-up's are local notes on the commit reviewed (a catch-up's last); a branch review's are notes on
---the working tree (FR-058, FR-107).
---@alias lookout.comments.Origin
---| { kind: "draft", pr: lookout.PrCore }
---| { kind: "note", rev: lookout.NoteRev }

---@param target lookout.PrTarget
---@return lookout.comments.Origin
local function pr_origin(target)
  return { kind = "draft", pr = target.pr }
end

---ReviewTarget kind -> where its comments go (the closed set; a kind outside it is a defect).
---@type table<lookout.ReviewTargetKind, fun(target: lookout.ReviewTarget): lookout.comments.Origin>
local ORIGIN = {
  open_pr = pr_origin,
  merged_pr = pr_origin,
  closed_pr = pr_origin,
  commit = function(target)
    return { kind = "note", rev = { kind = "commit", sha = target.sha } }
  end,
  since_last_look = function(target)
    return { kind = "note", rev = { kind = "commit", sha = target.to } }
  end,
  branch = function()
    return { kind = "note", rev = { kind = "worktree" } }
  end,
}

---@param target lookout.ReviewTarget
---@return lookout.comments.Origin
local function origin_of(target)
  return assert(ORIGIN[target.kind], "ReviewTarget kind outside the closed set")(target)
end

---What the lines a comment counts are, for the message refusing lines they lack.
---@param origin lookout.comments.Origin
---@return string
local function file_name(origin)
  if origin.kind == "draft" then
    return "the PR's pushed head " .. origin.pr.head_oid:sub(1, 7)
  end
  return origin.rev.kind == "commit" and ("commit " .. origin.rev.sha:sub(1, 7)) or "the working tree"
end

---The request on `file`, the lines a draft or note counts, instead of `shown`, the buffer it was made in
---(nil: that buffer is the file): the same request when the two agree, else its lines translated through
---their drift (FR-039: a checked-out branch that differs from the pushed head). nil when `file` lacks or
---changed one of its lines, so nothing anchors there. Both are compared sanitized: an object buffer shows
---git's lines through shell/safe_buf, so a line holding an escape or a form feed is the same line there.
---@param req lookout.ComposeRequest
---@param shown string[]?
---@param file string[]
---@return lookout.ComposeRequest?
local function on_file(req, shown, file)
  if req.kind == "file" then
    return req
  end
  local r = req.range
  local seen, read = shown and vim.tbl_map(text.sanitize, shown), vim.tbl_map(text.sanitize, file)
  if seen == nil or vim.deep_equal(seen, read) then
    return (r.first >= 1 and r.last <= #file) and req or nil
  end
  if r.first < 1 or r.last > #seen then
    return nil
  end
  local t = drift.translate_range(drift.compute(seen, read), r)
  if t.kind ~= "same" and t.kind ~= "moved" then
    return nil
  end
  return vim.tbl_extend("force", req, { range = t.range })
end

---The note req would edit: the path's file note for C, else the lines note on the same lines.
---@param list lookout.Note[]
---@param req lookout.ComposeRequest
---@return lookout.Note?
local function resume_note(list, req)
  for _, n in ipairs(list) do
    if n.path == req.path and (req.kind == "file") == (n.kind == "file") then
      if n.kind == "file" or (n.range.first == req.range.first and n.range.last == req.range.last) then
        return n
      end
    end
  end
  return nil
end

---A fresh note: on the whole file for C, else on req's lines with the code they hold in `file_lines`. S
---makes a lines note too: a local note proposes a change to no one.
---@param id string
---@param req lookout.ComposeRequest
---@param rev lookout.NoteRev
---@param file_lines string[]
---@return lookout.Note
local function start_note(id, req, rev, file_lines)
  if req.kind == "file" then
    return { kind = "file", id = id, path = req.path, rev = rev, body = "" }
  end
  local a = anchor.capture(file_lines, req.range)
  return { kind = "lines", id = id, path = req.path, rev = rev, range = a.range, snapshot = a.snapshot, body = "" }
end

---The draft a note is composed as: the composer shows a draft's place, code and text, which a note has
---on the side it was written on, and drafts.with_text reads the note's text back.
---@param n lookout.Note
---@return lookout.Draft
local function as_draft(n)
  local at = { id = n.id, path = n.path, side = "RIGHT", commit = n.rev.kind == "commit" and n.rev.sha or "", body = n.body }
  if n.kind == "file" then
    return vim.tbl_extend("force", at, { kind = "file" })
  elseif n.range.first == n.range.last then
    return vim.tbl_extend("force", at, { kind = "line", line = n.range.first, snapshot = n.snapshot })
  end
  return vim.tbl_extend("force", at, { kind = "range", range = n.range, snapshot = n.snapshot })
end

---The drift a line draft on `side` of `path` written at `commit` is placed through on the loaded `head`.
---@param side lookout.Side
---@param commit lookout.Sha
---@param path lookout.RepoPath
---@param head lookout.Sha
---@return string
local function drift_key(side, commit, path, head)
  return ("%s|%s|%s|%s"):format(side, commit, path, head)
end

---The record a won claim stores before `plan` is sent (AD-5): what it sends, the revision `doc` holds of
---each draft it sends, and the window its outcome may still arrive in.
---@param id string
---@param plan lookout.SubmitPlan
---@param doc lookout.ReviewDoc  the document the plan's drafts were read from
---@param started_at integer
---@param submit_ms integer
---@return lookout.SubmissionRecord
local function record_of(id, plan, doc, started_at, submit_ms)
  local revs = {}
  for _, t in ipairs(plan.inline) do
    revs[t.draft_id] = doc.drafts[t.draft_id].rev
  end
  for _, d in ipairs(plan.to_body) do
    revs[d.id] = doc.drafts[d.id].rev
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
    settle_until = submit.settle_until(started_at, submit_ms),
  }
end

---The body the reviewer typed for `record`: its body_final is that text, then `sections`, the body
---sections of the drafts it sent (a plan of them with an empty body). When those drafts changed since,
---the sections no longer end the recorded body and the whole of it is kept as typed, so no text is lost.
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

---The event the target offers for a recorded one, or nil when it no longer offers it (an Approve recorded
---before the PR was merged): only submit.allowed_events builds the value plan takes.
---@param target lookout.ReviewTarget
---@param record lookout.SubmissionRecord
---@return lookout.PermittedEvent?
local function permitted_for(target, record)
  for _, p in ipairs(submit.allowed_events(target, record.login)) do
    if p.event == record.event then
      return p
    end
  end
  return nil
end

-- Shell ---------------------------------------------------------------------------------------------------

---A raise in a flow is a defect: re-raised on the main loop, so it surfaces without unwinding through the
---port callback that resumed the flow.
---@param msg string
local function surface(msg)
  vim.schedule(function()
    error(msg, 0)
  end)
end

---@param fn fun()
local function run(fn)
  async.run(fn, surface)
end

---The current window and its cursor line: where a composer opened from the panel goes.
---@return lookout.ComposerAnchor
local function here()
  local win = vim.api.nvim_get_current_win()
  return { win = win, line = vim.api.nvim_win_get_cursor(win)[1] }
end

---The lines of the buffer `win` shows, or nil when it is no window.
---@param win integer
---@return string[]?
local function shown_lines(win)
  if not vim.api.nvim_win_is_valid(win) then
    return nil
  end
  return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false)
end

---The tab's review submission (LC-1). At rest no submission runs, and the LC-1 state is the one the
---document's live record hydrates (core/submit_machine.lua), never kept beside it. Running, a press's
---claim, send, query or settle is in flight and `state` is where its steps have taken it: s and confirm do
---nothing until it ends.
---@alias lookout.comments.Submission
---| { kind: "resting" }
---| { kind: "running", state: lookout.SubmitState }

---One attached review tab.
---@class lookout.comments.Tab
---@field h lookout.ReviewHandle
---@field submission lookout.comments.Submission
---@field drifts table<string, lookout.DraftDrift>   by drift_key: a read drift for the tab's life; an
---                                                  unreadable one until the next reload reads it again
---@field reading table<string, fun(at: lookout.DraftDrift)[]>  by drift_key: the placements waiting on a
---                                                  read in flight, so each drift is read once at a time
---@field signed table<lookout.RepoPath, true>       the paths whose signs are drawn
---@field drawing integer                           the latest sign drawing started
---@field unsubscribe fun()

---@param objects lookout.ObjectStore
---@param ports lookout.CommentsPorts
---@return lookout.CommentsOrchestrator
function M.new(objects, ports)
  local view, gh, notify = ports.view, ports.gh, ports.notify
  local tabs = {} ---@type table<integer, lookout.comments.Tab>
  local viewer ---@type string?  the gh account's login, read once per Session
  ---@type lookout.CommentsOrchestrator
  local self = {}

  ---A failure shown once; an object_missing the ObjectStore has already shown (FR-074).
  ---@param e lookout.Error
  local function report(e)
    if e.kind ~= "object_missing" then
      notify(result.describe(e), ERROR)
    end
  end

  ---Names a live record whose outcome is still unknown, and when s may retry it.
  ---@param record lookout.SubmissionRecord
  local function say_pending(record)
    notify(result.describe({ kind = "submit_unknown", pr = record.pr, retry_after = record.settle_until }), WARN)
  end

  ---The tab's record while its review is open; a closed tab's is dropped.
  ---@param tab integer
  ---@return lookout.comments.Tab?
  local function tab_of(tab)
    local t = tabs[tab]
    if t and not t.h.current() then
      tabs[tab] = nil
      t.unsubscribe()
      return nil
    end
    return t
  end

  ---@param t lookout.comments.Tab
  ---@return lookout.ReviewDoc?
  local function doc_of(t)
    local loaded = t.h.state:loaded()
    return loaded and loaded.doc
  end

  ---Applies `changes` to the tab's document; `after` runs once they are stored.
  ---@param t lookout.comments.Tab
  ---@param changes lookout.DocChange[]
  ---@param after fun()?
  local function apply(t, changes, after)
    run(function()
      local r = async.await(function(cb)
        t.h.state:apply(changes, cb)
      end)
      if not t.h.current() then
        return
      end
      if not r.ok then
        return report(r.error)
      end
      if after then
        after()
      end
    end)
  end

  -- Reads ---------------------------------------------------------------------------------------------------

  ---The drift of `path` from `from` to `to`, both read through `reads`.
  ---@param reads lookout.ObjectReads
  ---@param from lookout.Sha
  ---@param to lookout.Sha
  ---@param path lookout.RepoPath
  ---@param cb lookout.Callback<lookout.Drift>
  local function drift_between(reads, from, to, path, cb)
    reads.show(from, path, function(a)
      if not a.ok then
        return cb(a)
      end
      reads.show(to, path, function(b)
        if not b.ok then
          return cb(b)
        end
        cb(result.ok(drift.compute(a.value, b.value)))
      end)
    end)
  end

  ---The drift a PR's draft written at another commit is placed through (AD-6): a RIGHT draft's from the
  ---head file at its commit to the loaded head's; a LEFT draft's from the base its commit was diffed
  ---against (the merge base) to the loaded one.
  ---@param pr lookout.PrCore
  ---@param d lookout.LineDraft
  ---@param cb lookout.Callback<lookout.Drift>
  local function draft_drift(pr, d, cb)
    local wanted = need.pr_oids(pr.number, { d.commit })
    if not wanted.ok then
      return cb(wanted)
    end
    local reads = objects:reads(wanted.value)
    if d.side == "RIGHT" then
      return drift_between(reads, d.commit, pr.head_oid, d.path, cb)
    end
    reads.merge_base(pr.base_oid, d.commit, function(from)
      if not from.ok then
        return cb(from)
      end
      reads.merge_base(pr.base_oid, pr.head_oid, function(to)
        if not to.ok then
          return cb(to)
        end
        drift_between(reads, from.value, to.value, d.path, cb)
      end)
    end)
  end

  ---The lines of `path` a new comment on `side` counts, at the commit `origin` names: a PR's RIGHT side
  ---at its pushed head, its LEFT side at the merge base GitHub diffs against; a note's commit.
  ---@param origin lookout.comments.Origin  not the working tree
  ---@param side lookout.Side
  ---@param path lookout.RepoPath
  ---@param cb lookout.Callback<string[]>
  local function file_lines(origin, side, path, cb)
    if origin.kind == "note" then
      local wanted = need.oids({ origin.rev.sha })
      if not wanted.ok then
        return cb(wanted)
      end
      return objects:reads(wanted.value).show(origin.rev.sha, path, cb)
    end
    local pr = origin.pr
    local reads = objects:reads(need.pr(pr.number))
    if side == "RIGHT" then
      return reads.show(pr.head_oid, path, cb)
    end
    reads.merge_base(pr.base_oid, pr.head_oid, function(base)
      if not base.ok then
        return cb(base)
      end
      reads.show(base.value, path, cb)
    end)
  end

  ---The lines GitHub can place an inline comment on: the PR's -U3 diff from the merge base.
  ---@param pr lookout.PrCore
  ---@param live lookout.Token
  ---@return lookout.Result<lookout.submit.Placeable>?  nil when the tab went stale
  local function placeable_of(pr, live)
    local reads = objects:reads(need.pr(pr.number))
    local base = async.await(function(cb)
      reads.merge_base(pr.base_oid, pr.head_oid, cb)
    end)
    if not live() then
      return nil
    end
    if not base.ok then
      return base
    end
    local files = async.await(function(cb)
      reads.diff(base.value, pr.head_oid, {}, 3, cb)
    end)
    if not live() then
      return nil
    end
    return files.ok and result.ok(submit.placeable(files.value)) or files
  end

  ---The gh account's login, read once.
  ---@param live lookout.Token
  ---@return lookout.Result<string>?  nil when the tab went stale
  local function viewer_login(live)
    if viewer then
      return result.ok(viewer)
    end
    local r = async.await(function(cb)
      gh.viewer(cb)
    end)
    if not live() then
      return nil
    end
    if r.ok then
      viewer = r.value
    end
    return r
  end

  ---Reads a PR's threads into the tab's state (open, R); a target without a PR has none.
  ---@param t lookout.comments.Tab
  local function read_threads(t)
    local pr = t.h.target.pr
    if not pr then
      return
    end
    local r = async.await(function(cb)
      gh.threads(pr.number, cb)
    end)
    if not t.h.current() then
      return
    end
    if not r.ok then
      return report(r.error)
    end
    t.h.state:set_threads(r.value)
  end

  -- Signs (AS-038) ------------------------------------------------------------------------------------------

  ---The DraftDrift of the line draft `d`, written at another commit than the PR's loaded head: the one kept
  ---when read, else read now. While a read is out, every placement that needs it waits on that one read.
  ---A failed read is said once, naming the draft's path and commit and why, and kept unreadable (the
  ---draft outdated) until the next reload forgets it.
  ---@param t lookout.comments.Tab
  ---@param pr lookout.PrCore
  ---@param d lookout.LineDraft
  ---@param cb fun(at: lookout.DraftDrift)
  local function read_drift(t, pr, d, cb)
    local k = drift_key(d.side, d.commit, d.path, pr.head_oid)
    if t.drifts[k] then
      return cb(t.drifts[k])
    elseif t.reading[k] then
      table.insert(t.reading[k], cb)
      return
    end
    t.reading[k] = { cb }
    draft_drift(pr, d, function(r)
      local at = r.ok and { kind = "drift", drift = r.value } or UNREADABLE
      local waiting = t.reading[k]
      t.drifts[k], t.reading[k] = at, nil
      if not r.ok and t.h.current() then
        local why = result.describe(r.error):gsub("^lookout: ", "")
        local where = text.single_line(text.sanitize(d.path))
        notify(("lookout: drafts on %s written at %s are outdated, as how that file changed since could not be read (%s); R reads it again"):format(where, d.commit:sub(1, 7), why), WARN)
      end
      for _, waiter in ipairs(waiting) do
        waiter(at)
      end
    end)
  end

  ---Forgets the tab's unreadable drifts, so the next placement reads them again (R, FocusGained).
  ---@param t lookout.comments.Tab
  local function forget_unreadable(t)
    for k, at in pairs(t.drifts) do
      if at.kind == "unreadable" then
        t.drifts[k] = nil
      end
    end
  end

  ---The tab's drafts placed on its loaded head by drafts.place_all, the drifts it needs read first. nil
  ---when the tab went stale.
  ---@param t lookout.comments.Tab
  ---@return lookout.PlacedDraft[]?
  local function placed_drafts(t)
    local pr, doc = t.h.target.pr, doc_of(t)
    if not (pr and doc) then
      return {}
    end
    local list, head = live_values(doc.drafts), pr.head_oid
    local keys, reads = {}, {}
    for _, d in ipairs(list) do
      local k = d.kind ~= "file" and d.commit ~= head and drift_key(d.side, d.commit, d.path, head)
      if k and not keys[k] then
        keys[#keys + 1], keys[k] = k, true
        reads[#reads + 1] = function(cb)
          read_drift(t, pr, d, cb)
        end
      end
    end
    local at = {} ---@type table<string, lookout.DraftDrift>  this placement's, so a reload meanwhile cannot unset one
    if #reads > 0 then
      local got = async.all(reads)
      if not t.h.current() then
        return nil
      end
      for i, k in ipairs(keys) do
        at[k] = got[i]
      end
    end
    return drafts.place_all(list, function(side, commit, path)
      return commit == head and AT_HEAD or at[drift_key(side, commit, path, head)]
    end)
  end

  ---Draws the signs of every path with a thread or a placed draft, and clears those of a path signed
  ---before that has none left. Only the latest drawing started draws: an earlier one may finish its reads
  ---after it.
  ---@param t lookout.comments.Tab
  local function draw_signs(t)
    t.drawing = t.drawing + 1
    local mine = t.drawing
    local placed = placed_drafts(t)
    if placed == nil or mine ~= t.drawing then
      return
    end
    local list = t.h.state:threads()
    local paths = vim.tbl_extend("force", {}, t.signed)
    for _, th in ipairs(list) do
      paths[th.path] = true
    end
    for _, p in ipairs(placed) do
      paths[p.draft.path] = true
    end
    local sorted, signed = vim.tbl_keys(paths), {}
    table.sort(sorted)
    for _, path in ipairs(sorted) do
      local signs = threads.signs(list, placed, path)
      view.signs.set(t.h.tab, path, signs)
      if #signs > 0 then
        signed[path] = true
      end
    end
    t.signed = signed
  end

  -- The composer (AS-042, AS-043) -----------------------------------------------------------------------------

  ---Opens the composer on `d`; its save and q hand the text to `store`. `stored`: `d` is in the document,
  ---so :q! has something to delete.
  ---@param t lookout.comments.Tab
  ---@param d lookout.Draft
  ---@param at lookout.ComposerAnchor
  ---@param stored boolean
  ---@param store fun(text: lookout.Draft)  `d` with the composer's text
  local function open_composer(t, d, at, stored, store)
    local tab = t.h.tab
    local function keep(lines)
      stored = true
      store(drafts.with_text(d, lines))
    end
    view.composer.open(drafts.composer_model(d), at, {
      save = keep,
      keep = keep,
      discard = function()
        if stored then
          self:discard(tab, d.id)
        end
      end,
    })
  end

  ---@param t lookout.comments.Tab
  ---@param d lookout.Draft
  ---@param at lookout.ComposerAnchor
  ---@param stored boolean
  local function compose_draft(t, d, at, stored)
    open_composer(t, d, at, stored, function(text)
      self:save(t.h.tab, text)
    end)
  end

  ---The local note `n` in the composer, shown as the draft it would be (as_draft).
  ---@param t lookout.comments.Tab
  ---@param n lookout.Note
  ---@param at lookout.ComposerAnchor
  ---@param stored boolean
  local function compose_note(t, n, at, stored)
    open_composer(t, as_draft(n), at, stored, function(text)
      apply(t, { { kind = "put_note", note = vim.tbl_extend("force", n, { body = text.body }) } })
    end)
  end

  ---c, S, C: the composer on the draft or note `req` resumes, or on a fresh one.
  ---@param t lookout.comments.Tab
  ---@param req lookout.ComposeRequest
  ---@param at lookout.ComposerAnchor
  local function compose(t, req, at)
    local origin = origin_of(t.h.target)
    local shown = shown_lines(at.win)
    local lines = shown or {}
    if req.kind ~= "file" and not (origin.kind == "note" and origin.rev.kind == "worktree") then
      local r = async.await(function(cb)
        file_lines(origin, req.side or "RIGHT", req.path, cb)
      end)
      if not t.h.current() then
        return
      end
      if not r.ok then
        return report(r.error)
      end
      lines = r.value
    end
    local placed = on_file(req, shown, lines)
    if not placed then
      local where = req.range and span(req.range) or "?"
      return notify(("lookout: lines %s of %s are not in %s, so a comment cannot be anchored there"):format(where, req.path, file_name(origin)), WARN)
    end
    local doc = doc_of(t)
    if not doc then
      return
    end
    if origin.kind == "draft" then
      local found = drafts.resume(live_values(doc.drafts), placed)
      return compose_draft(t, found or drafts.start(ports.new_id(), placed, origin.pr.head_oid, lines), at, found ~= nil)
    end
    local found = resume_note(live_values(doc.notes), placed)
    compose_note(t, found or start_note(ports.new_id(), placed, origin.rev, lines), at, found ~= nil)
  end

  -- Threads (AS-039 to AS-041) --------------------------------------------------------------------------------

  ---:q! in the reply area: drops the thread's kept refused reply.
  ---@param t lookout.comments.Tab
  ---@param id string
  local function drop_refused(t, id)
    local doc = doc_of(t)
    if doc and live_value(doc.refused, id) then
      apply(t, { { kind = "delete_refused", id = id } })
    end
  end

  ---Opens the thread's view, or updates it when open.
  ---@param t lookout.comments.Tab
  ---@param thread lookout.Thread
  ---@param reply lookout.ReplyArea
  local function show_thread(t, thread, reply)
    local tab = t.h.tab
    view.thread.show(tab, { thread = thread, markdown = threads.markdown(thread), reply = reply }, {
      send = function(text)
        self:reply(tab, thread.id, text)
      end,
      toggle_resolved = function()
        self:toggle_resolved(tab, thread.id)
      end,
      discard = function()
        drop_refused(t, thread.id)
      end,
    })
  end

  -- Submission (LC-1, AD-5) -----------------------------------------------------------------------------------

  ---One LC-1 step of the tab's running submission. Every flow below takes only the steps the machine
  ---declares from where it stands, so a refused step is a defect: raised, and the submission ends.
  ---@param t lookout.comments.Tab
  ---@param event lookout.SubmitEvent
  local function step(t, event)
    local running = t.submission
    assert(running.kind == "running", "an LC-1 step needs a running submission")
    local s = submit_machine.transition(running.state, event)
    if not s.ok then
      error(("LC-1 refused %s from %s"):format(s.illegal.event, s.illegal.from), 0)
    end
    t.submission = { kind = "running", state = s.state }
  end

  ---Runs a submission flow for the tab from LC-1's state at rest, hydrate(live record). While it runs, s
  ---and confirm do nothing; when it ends, however it ends, the tab is at rest again.
  ---@param t lookout.comments.Tab
  ---@param flow fun()
  local function submission(t, flow)
    t.submission = { kind = "running", state = submit_machine.hydrate(live_record(doc_of(t))) }
    local function finish()
      t.submission = { kind = "resting" }
    end
    async.run(function()
      flow()
      finish()
    end, function(msg)
      finish()
      surface(msg)
    end)
  end

  ---Settles the record (AD-5). False when the settle failed, so the record stays live and the next s
  ---reconciles, or the tab went stale.
  ---@param t lookout.comments.Tab
  ---@param s lookout.SubmissionSettle
  ---@return boolean
  local function settle(t, s)
    local r = async.await(function(cb)
      t.h.state:settle_submission(s, cb)
    end)
    if not t.h.current() then
      return false
    end
    if not r.ok then
      report(r.error)
      return false
    end
    return true
  end

  ---Settles posted: GitHub holds the review (succeed, match).
  ---@param t lookout.comments.Tab
  ---@param record lookout.SubmissionRecord
  local function posted(t, record)
    t.h.note_review_work()
    if settle(t, { kind = "posted", record_id = record.id }) then
      step(t, { kind = "clear" })
    end
  end

  ---addPullRequestReview of `plan`, whose record a won claim stored. Posted and rejected settle; any other
  ---failure leaves the outcome unknown and the record live, so the next s reconciles. A failure that is
  ---not submit_unknown itself (gh missing, an auth failure, a spawn error) is named after the unknown
  ---line and written to the log, so an environment problem reads as one and not only as "may have posted".
  ---@param t lookout.comments.Tab
  ---@param plan lookout.SubmitPlan
  ---@param record lookout.SubmissionRecord
  local function send(t, plan, record)
    step(t, { kind = "send" })
    local r = async.await(function(cb)
      gh.submit_review(plan, cb)
    end)
    if not t.h.current() then
      return
    end
    if r.ok then
      step(t, { kind = "succeed" })
      return posted(t, record)
    elseif r.error.kind == "submit_rejected" then
      step(t, { kind = "reject" })
      report(r.error)
      if settle(t, { kind = "rejected", record_id = record.id }) then
        step(t, { kind = "clear" })
      end
      return
    end
    step(t, { kind = "lose" })
    local unknown = result.describe({ kind = "submit_unknown", pr = record.pr })
    if r.error.kind == "submit_unknown" then
      return notify(unknown, WARN)
    end
    local cause = result.reason(r.error)
    ports.log(("submit of the review on PR #%d: outcome unknown, the cause: %s"):format(record.pr, cause))
    notify(("%s; the cause: %s"):format(unknown, cause), WARN)
  end

  ---A lost claim: another session's live record won (unknown, named with its window), or none is live
  ---(idle; a new claim whose drafts another session changed says so).
  ---@param t lookout.comments.Tab
  ---@param outcome lookout.ClaimOutcome
  local function lost(t, outcome)
    local existing = live_record(outcome.doc)
    if existing then
      step(t, { kind = "claim_lost_record", existing = existing })
      return say_pending(existing)
    end
    step(t, { kind = "claim_lost_none" })
    if outcome.kind == "drafts_changed" then
      notify("lookout: the drafts changed in another session before the review was sent, so nothing was sent; s shows them again", WARN)
    end
  end

  ---Claims `claim`; a won claim takes the `won` step and sends `plan`, a lost one ends the press, a failed
  ---one takes the `failed` step (none for a new claim: the press ends where it began).
  ---@param t lookout.comments.Tab
  ---@param claim lookout.SubmissionClaim
  ---@param plan lookout.SubmitPlan
  ---@param on { won: "record"|"replaced", failed: "reconcile_failed"? }
  local function claim_and_send(t, claim, plan, on)
    local r = async.await(function(cb)
      t.h.state:claim_submission(claim, cb)
    end)
    if not t.h.current() then
      return
    end
    if not r.ok then
      if on.failed then
        step(t, { kind = on.failed })
      end
      return report(r.error)
    end
    if r.value.kind ~= "claimed" then
      return lost(t, r.value)
    end
    step(t, { kind = on.won })
    send(t, plan, claim.record)
  end

  ---confirm: plans the tab's drafts with the chosen event and body, claims a new record and sends.
  ---@param t lookout.comments.Tab
  ---@param choice lookout.PermittedEvent
  ---@param body string
  local function send_new(t, choice, body)
    local h, pr = t.h, t.h.target.pr
    local login = viewer_login(h.current)
    if login == nil then
      return
    elseif not login.ok then
      return report(login.error)
    end
    local at = submit.review_at(pr, login.value)
    if not at.ok then
      return report(at.error)
    end
    local placeable = placeable_of(pr, h.current)
    if placeable == nil then
      return
    elseif not placeable.ok then
      return report(placeable.error)
    end
    local doc = assert(doc_of(t), "a review tab's document is loaded")
    local plan = submit.plan(live_values(doc.drafts), placeable.value, choice, body, at.value)
    local record = record_of(ports.new_id(), plan, doc, ports.now(), ports.config.timeouts.submit_ms)
    claim_and_send(t, { kind = "new", record = record }, plan, { won = "record" })
  end

  ---Past the window with no review found: the drafts `old` sent, planned again with its event and typed
  ---body, replace it in one claim and are sent once. A target that no longer offers the recorded event
  ---(an Approve on a PR since merged) settles it rejected: nothing posts and every draft stays.
  ---@param t lookout.comments.Tab
  ---@param old lookout.SubmissionRecord
  local function replace(t, old)
    local h, pr = t.h, t.h.target.pr
    local choice = permitted_for(h.target, old)
    if not choice then
      step(t, { kind = "reconcile_failed" })
      notify(("lookout: the review recorded for PR #%d never reached GitHub and this PR no longer takes its event, so it was not sent; its drafts stay pending"):format(old.pr), WARN)
      settle(t, { kind = "rejected", record_id = old.id })
      return
    end
    local at = submit.review_at(pr, old.login)
    if not at.ok then
      step(t, { kind = "reconcile_failed" })
      return report(at.error)
    end
    local placeable = placeable_of(pr, h.current)
    if placeable == nil then
      return
    elseif not placeable.ok then
      step(t, { kind = "reconcile_failed" })
      return report(placeable.error)
    end
    local doc = assert(doc_of(t), "a review tab's document is loaded")
    local sent = vim.tbl_filter(function(d)
      return old.draft_revs[d.id] ~= nil
    end, live_values(doc.drafts))
    local body = typed_body(old, submit.plan(sent, placeable.value, choice, "", at.value).body_final)
    local plan = submit.plan(sent, placeable.value, choice, body, at.value)
    local record = record_of(ports.new_id(), plan, doc, ports.now(), ports.config.timeouts.submit_ms)
    claim_and_send(t, { kind = "replace", expected_id = old.id, record = record }, plan, { won = "replaced", failed = "reconcile_failed" })
  end

  ---s with a live record (AS-051): the viewer's reviews first. A match settles posted; no match ends
  ---inside the record's window (nothing sent) or, past it, replaces the record.
  ---@param t lookout.comments.Tab
  ---@param record lookout.SubmissionRecord
  local function reconcile(t, record)
    local queried_at = ports.now()
    local r = async.await(function(cb)
      gh.my_reviews(record.pr, record.login, cb)
    end)
    if not t.h.current() then
      return
    end
    if not r.ok then
      step(t, { kind = "reconcile_failed" })
      return report(r.error)
    elseif submit.match(record, r.value) then
      step(t, { kind = "match" })
      return posted(t, record)
    end
    step(t, { kind = "unmatched", queried_at = queried_at })
    if submit_machine.transition(t.submission.state, { kind = "replaced" }).ok then -- the step entered replacing
      return replace(t, record)
    end
    say_pending(record)
  end

  ---s with no live record: the submit view, offering the events allowed and the drafts as a plan of them
  ---splits (placement depends on neither event nor body).
  ---@param t lookout.comments.Tab
  local function open_submit(t)
    local h, pr = t.h, t.h.target.pr
    local login = viewer_login(h.current)
    if login == nil then
      return
    elseif not login.ok then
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
    local placeable = placeable_of(pr, h.current)
    if placeable == nil then
      return
    elseif not placeable.ok then
      return report(placeable.error)
    end
    local doc = assert(doc_of(t), "a review tab's document is loaded")
    local plan = submit.plan(live_values(doc.drafts), placeable.value, events[1], "", at.value)
    local model = {
      pr = pr.number,
      events = events,
      inline = vim.tbl_map(function(thread)
        return live_value(doc.drafts, thread.draft_id)
      end, plan.inline),
      to_body = plan.to_body,
    }
    view.submit.open(h.tab, model, {
      confirm = function(choice, body)
        self:confirm(h.tab, choice, body)
      end,
      cancel = function() end,
    })
  end

  -- Local notes (FR-058, FR-107) ------------------------------------------------------------------------------

  ---y: every note as markdown into the unnamed register. A lines note written at another commit than the
  ---one loaded is placed there (notes.place); when its lines moved it is copied, and stored, at its new
  ---lines (notes' markdown prints the stored range). An outdated one, its lines rewritten or its drift
  ---unreadable, is copied at the lines it was written on, quoting the code it was written on, and the
  ---message counts the notes whose drift could not be read.
  ---@param t lookout.comments.Tab
  local function copy_notes(t)
    local origin = origin_of(t.h.target)
    local head = origin.kind == "note" and origin.rev.kind == "commit" and origin.rev.sha or nil
    local list = live_values(assert(doc_of(t), "a review tab's document is loaded").notes)
    local moving = vim.tbl_filter(function(n)
      return head ~= nil and n.kind == "lines" and n.rev.kind == "commit" and n.rev.sha ~= head
    end, list)
    local got = {}
    if #moving > 0 then
      got = async.all(vim.tbl_map(function(n)
        return function(cb)
          local wanted = need.oids({ n.rev.sha, head })
          if not wanted.ok then
            return cb(wanted)
          end
          drift_between(objects:reads(wanted.value), n.rev.sha, head, n.path, cb)
        end
      end, moving))
      if not t.h.current() then
        return
      end
    end
    local moved, changes, unread = {}, {}, 0
    for i, n in ipairs(moving) do
      local r = got[i]
      local placed = notes.place(n, r.ok and { kind = "drift", drift = r.value } or UNREADABLE)
      unread = unread + (r.ok and 0 or 1)
      if placed.relocation.kind == "drifted" then
        moved[n.id] = vim.tbl_extend("force", n, { range = placed.relocation.range, rev = { kind = "commit", sha = head } })
        changes[#changes + 1] = { kind = "put_note", note = moved[n.id] }
      end
    end
    local copied = vim.tbl_map(function(n)
      return moved[n.id] or n
    end, list)
    vim.fn.setreg('"', notes.markdown(copied))
    if #copied > 0 then
      local line = ("lookout: copied %d local note%s as markdown"):format(#copied, #copied == 1 and "" or "s")
      if unread == 0 then
        notify(line, INFO)
      else
        local one = unread == 1
        notify(("%s; %d could not be placed on commit %s (%s code could not be read), so %s copied as outdated, at the lines %s written on"):format(
          line, unread, head:sub(1, 7), one and "its" or "their", one and "it is" or "they are", one and "it was" or "they were"
        ), WARN)
      end
    end
    if #changes > 0 then
      apply(t, changes)
    end
  end

  -- Fan-out ---------------------------------------------------------------------------------------------------

  ---Every change of the tab's document or threads (AD-24).
  ---@param t lookout.comments.Tab
  ---@param why lookout.ReviewStateWhy
  local function on_change(t, why)
    if tabs[t.h.tab] ~= t then
      return
    end
    if why == "reloaded" then
      forget_unreadable(t)
      run(function()
        read_threads(t)
      end)
    end
    run(function()
      draw_signs(t)
    end)
  end

  -- Public ----------------------------------------------------------------------------------------------------

  function self:attach(h)
    local t = { h = h, submission = { kind = "resting" }, drifts = {}, reading = {}, signed = {}, drawing = 0 }
    local unsubscribe_state = h.state:subscribe(function(_, why)
      on_change(t, why)
    end)
    local unsubscribe_items = h.on_panel_item(function(action)
      if action.kind == "thread" then
        self:open_thread(h.tab, action.id)
      elseif action.kind == "draft" then
        self:edit(h.tab, action.id)
      end
    end)
    function t.unsubscribe()
      unsubscribe_state()
      unsubscribe_items()
    end
    tabs[h.tab] = t
    run(function()
      read_threads(t)
    end)
    run(function()
      draw_signs(t)
    end)
  end

  function self:compose(tab, req, at)
    local t = tab_of(tab)
    if t then
      run(function()
        compose(t, req, at)
      end)
    end
  end

  function self:edit(tab, draft_id)
    local t = tab_of(tab)
    local doc = t and doc_of(t)
    if not doc then
      return
    end
    local d = live_value(doc.drafts, draft_id)
    if d then
      return compose_draft(t, d, here(), true)
    end
    local n = live_value(doc.notes, draft_id)
    if n then
      compose_note(t, n, here(), true)
    end
  end

  function self:to_file(tab, draft_id)
    local t = tab_of(tab)
    local doc = t and doc_of(t)
    local d = doc and live_value(doc.drafts, draft_id)
    local pr = t and t.h.target.pr
    if d and pr and d.kind ~= "file" then
      compose_draft(t, drafts.to_file(d, pr.head_oid), here(), false)
    end
  end

  function self:save(tab, draft)
    local t = tab_of(tab)
    if t then
      apply(t, { { kind = "put_draft", draft = draft } }, t.h.note_review_work)
    end
  end

  function self:discard(tab, draft_id)
    local t = tab_of(tab)
    local doc = t and doc_of(t)
    if not doc then
      return
    end
    local note = live_value(doc.notes, draft_id)
    apply(t, { note and { kind = "delete_note", id = draft_id } or { kind = "delete_draft", id = draft_id } })
  end

  function self:threads_at(tab, path, line)
    local t = tab_of(tab)
    return t and threads.at_line(t.h.state:threads(), path, line) or {}
  end

  function self:peek(tab, path, at)
    local found = self:threads_at(tab, path, at.line)
    if #found == 0 then
      return ports.hover()
    end
    view.thread.peek(found, at)
  end

  function self:open_thread(tab, thread_id)
    local t = tab_of(tab)
    local thread = t and find_thread(t.h.state:threads(), thread_id)
    if not thread then
      return
    end
    local doc = doc_of(t)
    local kept = doc and live_value(doc.refused, thread_id)
    show_thread(t, thread, kept and { kind = "restore", text = kept.text } or LEAVE)
  end

  function self:reply(tab, thread_id, text)
    local t = tab_of(tab)
    if not t then
      return
    end
    run(function()
      local r = async.await(function(cb)
        gh.reply(thread_id, text, cb)
      end)
      if not t.h.current() then
        return
      end
      if r.ok then
        local list = with_thread(t.h.state:threads(), thread_id, function(th)
          return vim.tbl_extend("force", th, { comments = vim.list_extend(vim.list_slice(th.comments), { r.value }) })
        end)
        t.h.state:set_threads(list)
        local thread = find_thread(list, thread_id)
        if thread then
          show_thread(t, thread, EMPTY)
        end
        t.h.note_review_work()
        return drop_refused(t, thread_id)
      end
      report(r.error)
      if r.error.kind == "reply_refused" then
        local thread = find_thread(t.h.state:threads(), thread_id)
        if thread then
          show_thread(t, thread, { kind = "restore", text = text })
        end
        apply(t, { { kind = "put_refused", refused = { id = thread_id, text = text, reason = r.error.reason } } })
      end
    end)
  end

  function self:toggle_resolved(tab, thread_id)
    local t = tab_of(tab)
    local thread = t and find_thread(t.h.state:threads(), thread_id)
    if not thread then
      return
    end
    run(function()
      local r = async.await(function(cb)
        gh.set_resolved(thread_id, not thread.resolved, cb)
      end)
      if not t.h.current() then
        return
      end
      if r.ok then
        t.h.state:set_threads(with_thread(t.h.state:threads(), thread_id, function(th)
          return vim.tbl_extend("force", th, { resolved = r.value })
        end))
      else
        report(r.error)
        read_threads(t) -- the state GitHub has (AS-041)
      end
      local now = t.h.current() and find_thread(t.h.state:threads(), thread_id)
      if now then
        show_thread(t, now, LEAVE)
      end
    end)
  end

  function self:submit(tab)
    local t = tab_of(tab)
    local doc = t and doc_of(t)
    if not (doc and t.h.target.pr) or t.submission.kind == "running" then
      return
    end
    local record = live_record(doc)
    if not record then
      return run(function()
        open_submit(t)
      end)
    end
    submission(t, function()
      step(t, { kind = "retry", record = record })
      reconcile(t, record)
    end)
  end

  function self:confirm(tab, choice, body)
    local t = tab_of(tab)
    local doc = t and doc_of(t)
    if not (doc and t.h.target.pr) or t.submission.kind == "running" then
      return
    end
    -- A record went live since the view opened (a reload brought another session's): a new claim would
    -- lose to it, so nothing is claimed and the next s reconciles it.
    local record = live_record(doc)
    if record then
      return say_pending(record)
    end
    submission(t, function()
      send_new(t, choice, body)
    end)
  end

  function self:copy_notes(tab)
    local t = tab_of(tab)
    if t and doc_of(t) then
      run(function()
        copy_notes(t)
      end)
    end
  end

  return self
end

return M
