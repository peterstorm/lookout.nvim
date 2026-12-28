-- What a spec sees of a defect in a flow (FR-032): the error raised on a later tick of the loop, which is how
-- lookout.async surfaces one, and the local_failed its caller is answered.
--
--   local defects = require("support.defects")
--   local surfaced = defects.surfaced_by(function() objects:fetch_pr(1, oids, cb) end)
--   defects.surfaced_once(surfaced, "read_ref exploded")
--   defects.answered_defect(got, "objects.fetch_pr", "read_ref exploded")
--
-- It watches vim.schedule, not async.surface: an error no flow's handler caught is seen too. A spec about the
-- order of the two, or about a handler lookout captured earlier, patches async.surface itself (support.patch).
-- `await`, `eq` and `truthy` are the runner's globals.

local patch = require("support.patch")

local M = {}

---Runs `fn`, then the loop until what was scheduled meanwhile ran; answers every error raised on a later tick, in
---order, and raises what `fn` itself raises.
---@param fn fun()
---@return string[]
function M.surfaced_by(fn)
  local schedule, surfaced, drained = vim.schedule, {}, false
  local function watched(cb)
    schedule(function()
      local good, e = pcall(cb)
      if not good then
        surfaced[#surfaced + 1] = tostring(e)
      end
    end)
  end
  patch.with_patched(patch.field(vim, "schedule", watched), function()
    fn()
    vim.schedule(function()
      vim.schedule(function() -- after what the first tick scheduled
        drained = true
      end)
    end)
    await(function()
      return drained
    end, nil, "the scheduled work")
  end)
  return surfaced
end

---Fails unless `surfaced` is one error naming `defect`, with a traceback.
---@param surfaced string[]
---@param defect string
---@param what string?   names the case in a failure
function M.surfaced_once(surfaced, defect, what)
  local case = what and (what .. ": ") or ""
  eq(1, #surfaced, case .. "surfaced " .. vim.inspect(surfaced))
  truthy(surfaced[1]:find(defect, 1, true), case .. surfaced[1])
  truthy(surfaced[1]:find("stack traceback", 1, true), case .. surfaced[1])
end

---Fails unless `got` is one local_failed{op} whose detail is one line naming `defect`.
---@param got lookout.Result[]
---@param op string
---@param defect string
---@param what string?   names the case in a failure (default `op`)
function M.answered_defect(got, op, defect, what)
  what = what or op
  eq(1, #got, what .. ": answers " .. vim.inspect(got))
  local e = require("support.results").error_of(got[1], what, "local_failed")
  eq(op, e.op, what)
  truthy(e.detail:find(defect, 1, true), what .. ": " .. e.detail)
  eq(nil, e.detail:find("\n", 1, true), what .. ": the detail is the error's first line")
end

return M
