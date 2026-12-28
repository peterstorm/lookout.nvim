-- The git shim's controls (tests/support/bin/git, first on PATH through support.world): the calls it logs and the
-- delays it makes. Specs reach them as world.git_log, world.git_calls and world.slow_git; world.reset() clears both.

local files = require("support.files")

local M = {}

---Starts a fresh git shim log (LOOKOUT_FAKE_GIT_LOG); returns its path.
---@return string
function M.log()
  local path = files.tmpdir() .. "/calls.jsonl"
  files.write(path, "")
  vim.env.LOOKOUT_FAKE_GIT_LOG = path
  return path
end

---@class lookout.test.GitCall
---@field argv string[]
---@field sub string?
---@field cwd string
---@field start_ms number
---@field end_ms number
---@field exit integer
---@field signal string?

---The calls the shim logged since git_log(), in completion order; `sub` keeps one subcommand.
---@param sub string?
---@return lookout.test.GitCall[]
function M.calls(sub)
  local path = vim.env.LOOKOUT_FAKE_GIT_LOG
  assert(path and path ~= "", "git_calls: call world.git_log() first")
  local text = files.read(path) or ""
  -- Only whole lines: a shim still writing its line leaves a partial one at the end, read next time.
  local complete = text:match("^.*\n") or ""
  local calls = {}
  for line in complete:gmatch("[^\n]+") do
    local c = vim.json.decode(line)
    if sub == nil or c.sub == sub then
      calls[#calls + 1] = c
    end
  end
  return calls
end

---Delays named git subcommands through the shim: { diff = 200, fetch = 1500 } (nil: no delays).
---@param delays table<string, integer>?
function M.slow(delays)
  if delays == nil then
    vim.env.LOOKOUT_SLOW_GIT = nil
    return
  end
  local parts = {}
  for _, sub in ipairs(vim.tbl_keys(delays)) do
    local ms = delays[sub]
    assert(type(ms) == "number" and ms >= 0 and ms == math.floor(ms), "slow_git: delays are whole milliseconds")
    parts[#parts + 1] = ("%s:%d"):format(sub, ms)
  end
  table.sort(parts)
  vim.env.LOOKOUT_SLOW_GIT = table.concat(parts, ",")
end

---No log and no delay.
function M.clear()
  vim.env.LOOKOUT_SLOW_GIT = nil
  vim.env.LOOKOUT_FAKE_GIT_LOG = nil
end

return M
