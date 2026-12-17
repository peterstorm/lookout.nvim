-- The single way a line reaches vim.notify (AD-8), and the once-per-key background notice (AD-13,
-- FR-072). Owner of two rules: every notification is one line with no control character but `\t`
-- (tests/matrix/notify_text_spec.lua), and a background failure notifies once per notice key per
-- Neovim session (tests/matrix/background_notice_spec.lua). The notice key is core/notice.key's: the
-- error's kind, and for local_failed its op's family too, so a failed store write and a failed git
-- read each notify once. The only reference to vim.notify, looked up at each call so a stand-in
-- replaces the UI boundary (tests/architecture/owners_spec.lua holds that). Bound as lookout.NotifyFn /
-- lookout.BackgroundFn by shell/ports.lua and init.lua only.

local notice = require("lookout.core.notice")
local result = require("lookout.core.result")
local text = require("lookout.core.text")

local M = {}

---The notice keys shown this Neovim session: the one process-wide set, replaced only by a shown notice.
local seen = notice.empty()

---Shows `msg` as one line: sanitized, then single-lined.
---@param msg string
---@param level integer   a vim.log.levels value
function M.line(msg, level)
  vim.notify(text.single_line(text.sanitize(msg)), level)
end

---Shows a background failure's line at WARN, once per notice key (core/notice.key) per Neovim session.
---The key is remembered only once its line was shown. A quiet error here is a defect (FR-073: it notifies nothing), raised.
---@param e lookout.LoudError
function M.background(e)
  if result.split(e).kind ~= "loud" then
    error("notify.background: a quiet error never notifies, got " .. tostring(e.kind), 2)
  end
  local decision = notice.decide(seen, notice.key(e))
  if decision.show then
    M.line(result.describe(e), vim.log.levels.WARN)
    seen = decision.seen
  end
end

return M
