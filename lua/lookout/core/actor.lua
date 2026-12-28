-- core/actor: how a GitHub actor is named wherever one is shown. Pure.

local M = {}

---@param actor lookout.Actor
---@return string  the login; "unknown" for a deleted account
function M.name(actor)
  return actor.kind == "user" and actor.login or "unknown"
end

return M
