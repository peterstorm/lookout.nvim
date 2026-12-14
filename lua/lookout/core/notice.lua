-- Whether a background failure is shown: once per kind per Neovim session (AD-13, FR-072). Pure over a
-- seen set; shell/notify.background is its only caller and holds the one process-wide set, adopting the
-- set a `show` answers. A quiet answer carries no set, so nothing is remembered without being shown.

---@class lookout.NoticeSeen
---@field package kinds table<string, true>

---@alias lookout.NoticeDecision { show: true, seen: lookout.NoticeSeen } | { show: false }

local M = {}

---@return lookout.NoticeSeen
function M.empty()
  return { kinds = {} }
end

---@param seen lookout.NoticeSeen
---@param kind string   a lookout.LoudError kind
---@return lookout.NoticeDecision
function M.decide(seen, kind)
  if type(kind) ~= "string" or kind == "" then
    error("notice: kind must be a non-empty string, got " .. vim.inspect(kind), 2)
  end
  if seen.kinds[kind] then
    return { show = false }
  end
  local kinds = vim.deepcopy(seen.kinds)
  kinds[kind] = true
  return { show = true, seen = { kinds = kinds } }
end

return M
