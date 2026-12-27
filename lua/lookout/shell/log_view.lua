-- `:Lookout log` (AD-12, FR-100): core/log's entries and a Session's log notes (shell/ports LogPort: e.g. a
-- stored draft the parser dropped), merged oldest first, one row per process run and per note, in a float
-- lookout made through safe_buf (AD-8) with the cursor on the newest row. A note logged in the same second
-- as a run follows the run. Its keys are `config.view_keys(cfg, "log")`: `close` (default `q`) closes it; a key set
-- to false is not mapped. One log float at a time: opening it again replaces the one already open.

local config = require("lookout.core.config")
local safe_buf = require("lookout.shell.safe_buf")
local text = require("lookout.core.text")

local M = {}

local EMPTY = "no git or gh run logged yet"
local STAMP = "%Y-%m-%d %H:%M:%S"

local log_win ---@type integer?  the open log's float

---@param s string
---@return string
local function one_line(s)
  return text.single_line(text.sanitize(s))
end

---@param e lookout.LogEntry
---@return string
local function outcome(e)
  return one_line(e.error_kind and (e.outcome .. " " .. e.error_kind) or e.outcome)
end

---One row per entry: when it started, its outcome (and kind) padded to the widest, its duration
---right-aligned to the widest against the timeout it was armed with, its op and its argv summary.
---@param entries lookout.LogEntry[]
---@return { at: integer, line: string }[]
local function run_rows(entries)
  local outcomes, outcome_width, ms_width = {}, 0, 0
  for i, e in ipairs(entries) do
    outcomes[i] = outcome(e)
    outcome_width = math.max(outcome_width, #outcomes[i])
    ms_width = math.max(ms_width, #tostring(e.ms))
  end
  local row = ("%%s  %%-%ds  %%%dd ms / %%d ms  %%s  %%s"):format(outcome_width, ms_width)
  local out = {}
  for i, e in ipairs(entries) do
    local line = row:format(os.date(STAMP, e.at), outcomes[i], e.ms, e.timeout_ms, one_line(e.op), one_line(e.argv_summary))
    out[i] = { at = e.at, line = line }
  end
  return out
end

---The runs' rows and the notes' (when, then the line), merged by time, oldest first; on a tie the run
---first, since a note is logged after what it reports.
---@param entries lookout.LogEntry[]  oldest first
---@param notes lookout.LogNote[]     oldest first
---@return string[]
local function rows(entries, notes)
  if #entries == 0 and #notes == 0 then
    return { EMPTY }
  end
  local runs, out, r, n = run_rows(entries), {}, 1, 1
  while runs[r] or notes[n] do
    if runs[r] and (not notes[n] or runs[r].at <= notes[n].at) then
      out[#out + 1] = runs[r].line
      r = r + 1
    else
      out[#out + 1] = ("%s  %s"):format(os.date(STAMP, notes[n].at), one_line(notes[n].line))
      n = n + 1
    end
  end
  return out
end

---@param win integer?
local function close(win)
  if win and vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_win_close(win, true)
  end
end

---A centered float as wide as the longest row and as tall as the rows, within the editor.
---@param lines string[]
---@return vim.api.keyset.win_config
local function centered(lines)
  local longest = 0
  for _, l in ipairs(lines) do
    longest = math.max(longest, vim.fn.strdisplaywidth(l))
  end
  local width = math.max(1, math.min(vim.o.columns - 4, longest))
  local height = math.max(1, math.min(vim.o.lines - vim.o.cmdheight - 4, #lines))
  return {
    relative = "editor",
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
    width = width,
    height = height,
    border = "rounded",
    title = " lookout log ",
    title_pos = "center",
    style = "minimal",
  }
end

---Opens the log over `entries` and `notes` (each oldest first), replacing a log already open; the cursor
---moves into it.
---@param entries lookout.LogEntry[]
---@param cfg lookout.Config
---@param notes lookout.LogNote[]  a caller with no Session passes {}
---@return lookout.SafeBuf
function M.open(entries, cfg, notes)
  assert(type(notes) == "table", "log_view.open: notes must be a list of log notes ({} for none)")
  close(log_win)
  local lines = rows(entries, notes)
  local view = safe_buf.create({ kind = "scratch", float = centered(lines) })
  local win = view.win --[[@as integer]]
  log_win = win
  safe_buf.set_lines(view.bufnr, 0, -1, lines)
  vim.bo[view.bufnr].modifiable = false
  vim.api.nvim_win_set_cursor(win, { #lines, 0 })
  local keys = config.view_keys(cfg, "log")
  if keys.close then
    vim.keymap.set("n", keys.close, function()
      close(win)
    end, { buffer = view.bufnr, nowait = true, desc = "lookout: close the log" })
  end
  return view
end

return M
