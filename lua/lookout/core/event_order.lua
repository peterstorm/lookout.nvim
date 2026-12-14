-- Handler order on the autocmds several contexts share (AD-1). Pure: each trigger declares its
-- autocmds and its slots in run order; init.lua fills the slots with the handlers the wiring modules
-- registered and runs what `sequence` returns, in order. Empty and missing slots are skipped.
--
-- An unknown trigger or a slot its trigger does not declare is a wiring defect, raised at once.

---@alias lookout.Trigger "buf_changed" | "focus_gained"
---@alias lookout.Slot "overlay" | "review" | "session_refresh" | "review_reload"
---@alias lookout.EventHandler fun(...: any)
---@alias lookout.SlotFill table<lookout.Slot, lookout.EventHandler[]>  -- a slot's handlers in registration order

---@class lookout.TriggerOrder
---@field trigger lookout.Trigger
---@field autocmds string[]
---@field slots lookout.Slot[]  -- run order

---@type lookout.TriggerOrder[]
local ORDER = {
  -- init.lua debounces it by config.debounce_ms (default 150); review handles the branch reviews of the
  -- changed file (FR-064)
  { trigger = "buf_changed", autocmds = { "TextChanged", "TextChangedI" }, slots = { "overlay", "review" } },
  -- the review reload re-reads every open review's state (AD-4 trigger 3)
  { trigger = "focus_gained", autocmds = { "FocusGained" }, slots = { "session_refresh", "review_reload" } },
}

local M = {}

---@param trigger string
---@return lookout.TriggerOrder
local function order_of(trigger)
  for _, order in ipairs(ORDER) do
    if order.trigger == trigger then
      return order
    end
  end
  error(('event_order: unknown trigger "%s"'):format(tostring(trigger)), 3)
end

---Every trigger, in declaration order.
---@return lookout.Trigger[]
function M.triggers()
  return vim.tbl_map(function(order)
    return order.trigger
  end, ORDER)
end

---The autocmd events that fire `trigger`.
---@param trigger lookout.Trigger
---@return string[]
function M.autocmds(trigger)
  return vim.list_slice(order_of(trigger).autocmds)
end

---`fill`'s handlers concatenated in `trigger`'s slot order: a fresh list; `fill` is left as is.
---@param trigger lookout.Trigger
---@param fill lookout.SlotFill
---@return lookout.EventHandler[]
function M.sequence(trigger, fill)
  local order = order_of(trigger)
  for slot in pairs(fill) do
    if not vim.tbl_contains(order.slots, slot) then
      error(('event_order: no slot "%s" on trigger "%s"'):format(tostring(slot), trigger), 2)
    end
  end
  local handlers = {}
  for _, slot in ipairs(order.slots) do
    vim.list_extend(handlers, fill[slot] or {})
  end
  return handlers
end

return M
