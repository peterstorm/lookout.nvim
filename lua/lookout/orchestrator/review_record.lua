-- orchestrator/review_record: a review tab's reviewed head, read as its target loads and recorded on review work (AD-20,
-- ADR-0020). One per tab. Only this module calls Reviewed for a tab, so every kind of review work, a <Space> in the tab
-- or a draft, reply or submission of Comments', is recorded by the same rule: once per loaded head.
--
--   read(gone)  the reviewed ref against the loaded head, in the caller's flow. A failure is said, and leaves it unread.
--               Nothing is taken when `gone` says the answer came too late.
--   record()    records the loaded head, in the caller's flow. Nothing when it is recorded already, its record is out,
--               or the target tracks none (review_core.should_record). A record that failed counts as none, so the next
--               review work makes it again. A ref still unread is read first: without what it holds there is nothing to
--               compare and swap, and the ↻ line can appear after all. Reviewed passes a record's failure to
--               `background` itself.
--   note()      records it from outside any flow, for work that was stored just now. The tab may have closed before the
--               answer came: Reviewed then runs the record to its end, with nothing left to draw. A ref still unread
--               stays so: reading it first was the tab's.

local async = require("lookout.async")
local review_core = require("lookout.core.review")

local M = {}

---The tab as this module has it.
---@class lookout.review_record.Tab
---@field live lookout.Token
---@field open fun(): boolean                    false once it closed
---@field review fun(): lookout.Review
---@field take fun(review: lookout.Review)       the review with its reviewed head read or recorded
---@field redraw fun()                           the panel, whose ↻ line a late read may add
---@field report fun(e: lookout.Error)
---@field log fun(line: string)                  given each defect, with its traceback

---@class lookout.review_record.Recorder
---@field read fun(gone: fun(): boolean)
---@field record fun()
---@field note fun()

---@param reviewed lookout.Reviewed
---@param tab lookout.review_record.Tab
---@return lookout.review_record.Recorder
function M.new(reviewed, tab)
  local out ---@type lookout.Sha?  the head whose record is out
  local recorder = {}

  ---The PR whose loaded head is to be recorded now; nil when none is.
  ---@return lookout.PrCore?
  local function due()
    local review = tab.review()
    local pr = review.target.pr
    return review_core.should_record(review) and out ~= pr.head_oid and pr or nil
  end

  ---@return boolean
  local function unread()
    return tab.review().reviewed.ref.kind == "unread"
  end

  ---@param pr lookout.PrCore
  ---@param cb lookout.Callback<lookout.ReviewedMove>
  local function write(pr, cb)
    reviewed:record(pr.number, pr.head_oid, review_core.cas_old(tab.review()), cb)
  end

  function recorder.read(gone)
    local pr = tab.review().target.pr
    local ref = async.await(function(cb)
      reviewed:read(pr.number, pr.head_oid, cb)
    end)
    if gone() then
      return
    elseif ref.ok then
      tab.take(review_core.with_ref(tab.review(), ref.value))
    else
      tab.report(ref.error)
    end
  end

  function recorder.record()
    local pr = due()
    if not pr then
      return
    end
    out = pr.head_oid
    local function gone()
      local target = tab.review().target
      return target.kind ~= "open_pr" or target.pr.head_oid ~= pr.head_oid
    end
    if unread() then
      recorder.read(gone)
      tab.redraw()
    end
    if not gone() and not unread() and review_core.should_record(tab.review()) then
      local written = async.await(function(cb)
        write(pr, cb)
      end)
      if written.ok and not gone() then
        tab.take(review_core.recorded(tab.review()))
      end
    end
    if out == pr.head_oid then
      out = nil
    end
  end

  function recorder.note()
    if tab.open() then
      return async.view(tab.live, recorder.record, { log = tab.log })
    end
    local pr = due()
    if pr and not unread() then
      write(pr, function() end)
    end
  end

  return recorder
end

return M
