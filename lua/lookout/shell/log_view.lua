-- `:Lookout log` (AD-12, FR-100): core/log's rows over the process runs and a Session's log notes (shell/ports
-- LogPort: e.g. a stored draft the parser dropped), in a list float (shell/list_float) with the cursor on the newest.

local list_float = require("lookout.shell.list_float")
local log = require("lookout.core.log")

local M = {}

local show = list_float.new({ view = "log", title = "lookout log", what = "the log", cursor = "last" })

---@param at integer
---@return string
local function stamp(at)
  return os.date("%Y-%m-%d %H:%M:%S", at) --[[@as string]]
end

---Opens the log over `entries` and `notes`, each oldest first.
---@param entries lookout.LogEntry[]
---@param cfg lookout.Config
---@param notes lookout.LogNote[]  a caller with no Session passes {}
---@return lookout.SafeBuf
function M.open(entries, cfg, notes)
  assert(type(notes) == "table", "log_view.open: notes must be a list of log notes ({} for none)")
  return show(log.rows(entries, notes, stamp), cfg)
end

return M
