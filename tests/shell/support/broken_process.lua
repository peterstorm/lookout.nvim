-- A defect at shell/process, for the specs of the ports over it (shell/git, shell/gh): what a port's caller is then
-- answered and what surfaces.
--
--   local broken = require("shell.support.broken_process")
--   broken.with_broken_process(function()
--     local seen = broken.outcome(function(cb) git.facts(cb) end, "facts")   -- { answers, surfaced }
--   end)

local defects = require("support.defects")
local driver = require("support.driver")
local patch = require("support.patch")

local M = {}

---How long a second answer gets to arrive.
local SETTLE_MS = 40

function M.boom()
  error("boom", 0)
end

---Runs `fn` with process.run raising.
---@param fn fun()
function M.with_broken_process(fn)
  patch.with_patched(patch.field(require("lookout.shell.process"), "run", M.boom), fn)
end

---Runs `fn` with process answering each run whose argv holds `word` with an ok output that raises when read, in a tick
---of its own as a real answer comes; every other run is process's own.
---@param word string
---@param fn fun()
function M.with_unreadable_output(word, fn)
  local process = require("lookout.shell.process")
  local run = process.run
  patch.with_patched(patch.field(process, "run", function(spec, cb)
    if not vim.list_contains(spec.argv, word) then
      return run(spec, cb)
    end
    vim.schedule(function()
      cb({ ok = true, value = setmetatable({}, { __index = M.boom }) })
    end)
  end), fn)
end

---Every answer `start`'s callback was given and every defect that surfaced, once it answered and any second answer had
---its time to arrive.
---@param start fun(cb: fun(r: lookout.Result))
---@param what string
---@param on_answer fun(r: lookout.Result)?  what the caller does with each answer
---@return { answers: lookout.Result[], surfaced: string[] }
function M.outcome(start, what, on_answer)
  local answers = {}
  local surfaced = defects.surfaced_by(function()
    start(function(r)
      answers[#answers + 1] = r
      if on_answer then
        on_answer(r)
      end
    end)
    driver.wait_for(what .. "'s answer", function()
      return #answers > 0
    end)
    driver.settle(SETTLE_MS)
  end)
  return { answers = answers, surfaced = surfaced }
end

return M
