-- `:checkhealth lookout` for the specs (FR-155, AS-077/078): the one place that runs the report through
-- Neovim's dispatcher, finds the buffer it renders into, and knows that buffer's markup. A spec asserts
-- on the lines (tests/health_spec.lua) or on the entries parsed from them (the background-notice matrix,
-- the setup-and-health acceptance spec).
--
--   local health = require("support.health")
--   local lines = health.run(10000)                      -- the report buffer's lines, once rendered
--   local report = health.entries(lines)                 -- { level = "warn", text = "...", advice = {...} }

local M = {}

---One reported item: its level, its text without the bullet and the level marker (a line vim.health
---wrapped joined back into one), and the lines under its ADVICE heading.
---@class lookout.test.HealthEntry
---@field level "ok" | "warn" | "error" | "info"
---@field text string
---@field advice string[]

---vim.health's markers and the level each names; a line with none of them is info.
local LEVELS = { { "OK", "ok" }, { "WARNING", "warn" }, { "ERROR", "error" } }

---Runs `:checkhealth lookout` and answers the lines of the checkhealth buffer it opens. Raises when no
---new checkhealth buffer appears within `ms`.
---@param ms integer
---@return string[]
function M.run(ms)
  local before = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    before[b] = true
  end
  vim.api.nvim_cmd({ cmd = "checkhealth", args = { "lookout" } }, {})
  local buf
  vim.wait(ms, function()
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if not before[b] and vim.api.nvim_buf_is_valid(b) and vim.bo[b].filetype == "checkhealth" then
        buf = b
        return true
      end
    end
    return false
  end, 10)
  if not buf then
    error(("support.health: no :checkhealth lookout buffer within %d ms"):format(ms), 2)
  end
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

---The report's items: each "- " line, its level from its OK/WARNING/ERROR marker (plain "- OK" or
---"- ✅ OK"; else info) and its text after the marker, with the "    - " lines under its "  - ADVICE:"
---heading as its advice. An indented line continuing an item or an advice line (vim.health wraps long
---ones) is joined onto it. Headings and blank lines end an item and are not items. Pure.
---@param lines string[]
---@return lookout.test.HealthEntry[]
function M.entries(lines)
  local out, cur, in_advice = {}, nil, false
  for _, line in ipairs(lines) do
    local body = line:match("^%- (.*)$")
    if body then
      local level, text = "info", body
      for _, l in ipairs(LEVELS) do
        local t = body:match("^[^%w]*" .. l[1] .. " (.*)$") or (body:match("^[^%w]*" .. l[1] .. "$") and "")
        if t then
          level, text = l[2], t
          break
        end
      end
      cur = { level = level, text = text, advice = {} }
      out[#out + 1] = cur
      in_advice = false
    elseif cur and line:match("^  %- ADVICE:%s*$") then
      in_advice = true
    elseif cur and in_advice and line:match("^    %- ") then
      cur.advice[#cur.advice + 1] = line:match("^    %- (.*)$")
    elseif cur and in_advice and #cur.advice > 0 and line:match("^      %S") then
      cur.advice[#cur.advice] = cur.advice[#cur.advice] .. " " .. vim.trim(line)
    elseif cur and not in_advice and line:match("^  %S") then
      cur.text = cur.text .. " " .. vim.trim(line)
    else
      cur, in_advice = nil, false
    end
  end
  return out
end

return M
