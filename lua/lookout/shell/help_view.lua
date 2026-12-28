-- The review tab's g? help (AD-17, FR-037): the lines core/review_keys.help_lines gives, in a list float
-- (shell/list_float) with the cursor on its first line.

local list_float = require("lookout.shell.list_float")

local M = {}

local show = list_float.new({ view = "help", title = "lookout keys", what = "the help", cursor = "first" })

---Opens the help over `lines` (one active key each). No lines: it says no key is active.
---@param lines string[]
---@param cfg lookout.Config
---@return lookout.SafeBuf
function M.open(lines, cfg)
  return show(#lines > 0 and lines or { "no review keys are active" }, cfg)
end

return M
