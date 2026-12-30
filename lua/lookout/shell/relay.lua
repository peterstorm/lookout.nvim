-- The optional relay.nvim bridge (ADR-0036, FR-151, FR-152, OOS-009): detected, never required. relay asks
-- the source lookout sets (relay.set_source) on every send and basket add from a buffer, by its keys, its
-- commands or its Lua API, and sends what the source answers in place of relay's own item. So lookout adds no
-- key, and the questions, the basket and the target are relay's. core/relay_item builds every item.
--
--   state()                what relay is here: ready, outdated (it takes no source), absent or broken.
--   new(notify)            one bridge: `offer(source)` sets the source, again at each call, since relay may load
--                          late or be loaded anew; a relay that cannot take it is told once, at WARN.

local optional_plugin = require("lookout.shell.optional_plugin")
local relay_item = require("lookout.core.relay_item")
local text = require("lookout.core.text")

local M = {}

local NAME = "lookout"
local OUTDATED = "it is too old to ask lookout what a review file sends; update relay.nvim"

---What relay is about to send: whole lines of a buffer, or, when `inline`, `text` exactly (a selection cutting
---through its lines, or a send asking for the text itself).
---@class lookout.RelayPress
---@field bufnr integer
---@field range lookout.LineRange   the lines selected; the whole buffer's when none are
---@field text string
---@field inline boolean

---Answers for a buffer: what it sends, or nil and why it can send nothing, or nil for a buffer relay sends as its
---own.
---@alias lookout.RelaySource fun(press: lookout.RelayPress): lookout.RelaySend?, string?

---@alias lookout.RelayState
---| { kind: "ready", relay: table }
---| { kind: "outdated" }                -- loaded, but it takes no source
---| { kind: "absent" }                  -- not installed
---| { kind: "broken", error: string }   -- installed, but raising while it loads

---@return lookout.RelayState
function M.state()
  local loaded = optional_plugin.load("relay")
  if loaded.kind == "absent" then
    return { kind = "absent" }
  elseif loaded.kind == "broken" then
    return { kind = "broken", error = loaded.error }
  elseif type(loaded.module.set_source) ~= "function" then
    return { kind = "outdated" }
  end
  return { kind = "ready", relay = loaded.module }
end

---`source` as relay asks it.
---@param source lookout.RelaySource
---@return fun(snap: lookout.RelaySnapshot): lookout.RelayItem?, string?
local function answering(source)
  return function(snap)
    local send, why = source({
      bufnr = snap.buf,
      range = snap.range or { first = 1, last = vim.api.nvim_buf_line_count(snap.buf) },
      text = snap.text,
      inline = snap.partial or snap.force_text,
    })
    if send == nil then
      return nil, why
    end
    local item = relay_item.item(send)
    if item.kind == "text" and not item.text:find("%S") then
      return nil, "nothing selected"
    end
    return item
  end
end

---@class lookout.RelayBridge
---@field offer fun(source: lookout.RelaySource)

---@param notify lookout.NotifyFn
---@return lookout.RelayBridge
function M.new(notify)
  local told = false

  ---@param why string
  local function tell(why)
    if not told then
      told = true
      notify("lookout: relay.nvim sends review files without their review: " .. why, vim.log.levels.WARN)
    end
  end

  return {
    offer = function(source)
      local state = M.state()
      if state.kind == "ready" then
        state.relay.set_source(NAME, answering(source))
      elseif state.kind == "outdated" then
        tell(OUTDATED)
      elseif state.kind == "broken" then
        tell("it failed to load: " .. text.single_line(text.sanitize(state.error)))
      end
    end,
  }
end

return M
