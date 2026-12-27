-- core/review_event: GitHub's review events, the vocabulary core/submit offers and core/store_parse
-- checks a stored record against (types/submit.lua's lookout.ReviewEvent). Pure, and a leaf: it requires
-- nothing, so the trust-boundary parser reads the vocabulary without the planning machinery.
--
-- The list is private. `list` answers a fresh copy, so a caller editing what it got widens nothing
-- `is_event` accepts or core/submit offers. Which of these events a viewer may send is core/submit's
-- rule (allowed_events), not this module's.

local M = {}

---GitHub's review events, in the order the submit view offers them.
---@type lookout.ReviewEvent[]
local EVENTS = { "COMMENT", "APPROVE", "REQUEST_CHANGES" }

---@type table<string, true>
local IS_EVENT = {}
for _, event in ipairs(EVENTS) do
  IS_EVENT[event] = true
end

---GitHub's review events in the submit view's order, as a fresh list on every call.
---@return lookout.ReviewEvent[]
function M.list()
  return { unpack(EVENTS) }
end

---Whether `v` is one of GitHub's review events.
---@param v any
---@return boolean
function M.is_event(v)
  return type(v) == "string" and IS_EVENT[v] == true
end

return M
