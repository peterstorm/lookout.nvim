-- core/submit_summary: what the submit view (shell/submit_view) says and which event is chosen in it (AS-047 to
-- AS-049, FR-055, FR-056). Pure. The summary reads, two spaces between parts:
--   Event: [Comment]  Approve  Request changes     the offered events, each by its label, chosen in brackets
--   Inline  <n>                                    then "  <path>:<line>[-<last>]  <first body line>" per draft
--   Into the body  <m>                             then "  <path>:<line>[-<last>][ (LEFT)]  <first body line>"
--                                                  and its snapshot, each line "    > <code>"
-- A file draft is "  <path>  <first body line>"; a draft with no text shows its place alone.

local submit = require("lookout.core.submit")
local text = require("lookout.core.text")

local M = {}

---The one ReviewEvent -> ReviewEventLabel table; every label the view shows is read from it. A label is
---GitHub's event name in sentence case ("Comment", "Approve", "Request changes"). It is built over
---core/submit's EVENTS because outside core/submit and types/ the event literals do not appear
---(tests/matrix/submit_events_spec.lua's catch-all).
---@type table<lookout.ReviewEvent, lookout.ReviewEventLabel>
local LABEL = {}
for _, event in ipairs(submit.EVENTS) do
  LABEL[event] = event:sub(1, 1) .. (event:sub(2):lower():gsub("_", " "))
end

---What the view shows: a model and the event chosen among its events. The two are one value, replaced
---together, so the chosen event always belongs to the model shown.
---@class lookout.submit_summary.Choice
---@field model lookout.SubmitViewModel
---@field event lookout.PermittedEvent   one of model.events, itself (never a copy)

---`model` with the event `previous` names chosen when it still offers it, else its first (Comment).
---@param model lookout.SubmitViewModel
---@param previous lookout.PermittedEvent?
---@return lookout.submit_summary.Choice
function M.choose(model, previous)
  for _, p in ipairs(model.events) do
    if previous and p.event == previous.event then
      return { model = model, event = p }
    end
  end
  return { model = model, event = model.events[1] }
end

---The same model with the event after the chosen one chosen, wrapping.
---@param shown lookout.submit_summary.Choice
---@return lookout.submit_summary.Choice
function M.next_choice(shown)
  local events = shown.model.events
  for i, p in ipairs(events) do
    if rawequal(p, shown.event) then
      return { model = shown.model, event = events[i % #events + 1] }
    end
  end
  return { model = shown.model, event = events[1] }
end

---"Event: " and each offered event's label, the chosen one in brackets.
---@param shown lookout.submit_summary.Choice
---@return string
local function event_line(shown)
  local parts = {}
  for i, p in ipairs(shown.model.events) do
    parts[i] = rawequal(p, shown.event) and ("[" .. LABEL[p.event] .. "]") or LABEL[p.event]
  end
  return "Event: " .. table.concat(parts, "  ")
end

---Where a draft sits: `path`, or `path:line` / `path:first-last`, with " (LEFT)" on the base side when
---`name_side` is set.
---@param d lookout.Draft
---@param name_side boolean
---@return string
local function place(d, name_side)
  if d.kind == "file" then
    return d.path
  end
  local range = d.kind == "line" and { first = d.line, last = d.line } or d.range
  return d.path .. ":" .. text.range(range) .. ((name_side and d.side == "LEFT") and " (LEFT)" or "")
end

---A draft's entry: its place and the first line of its text.
---@param d lookout.Draft
---@param name_side boolean
---@return string
local function entry(d, name_side)
  local first = vim.split(d.body, "\n", { plain = true })[1]
  local at = "  " .. place(d, name_side)
  return first == "" and at or (at .. "  " .. first)
end

---The summary's lines: the event line, the drafts going inline, and the drafts going into the body
---with their code quoted (FR-056).
---@param shown lookout.submit_summary.Choice
---@return string[]
function M.lines(shown)
  local model = shown.model
  local out = { event_line(shown), ("Inline  %d"):format(#model.inline) }
  for _, d in ipairs(model.inline) do
    out[#out + 1] = entry(d, false)
  end
  out[#out + 1] = ("Into the body  %d"):format(#model.to_body)
  for _, d in ipairs(model.to_body) do
    out[#out + 1] = entry(d, true)
    for _, code in ipairs(d.snapshot or {}) do
      out[#out + 1] = "    > " .. code
    end
  end
  return out
end

---The review body: the editor's lines joined by "\n", trailing empty lines dropped.
---@param lines string[]
---@return string
function M.body_of(lines)
  local last = #lines
  while last > 0 and lines[last] == "" do
    last = last - 1
  end
  return table.concat(lines, "\n", 1, last)
end

---The editor's title: its keys as configured, e.g. "review body  <Tab> event · <C-s> submit · q cancel".
---@param keys table<string, string>
---@return string
function M.editor_title(keys)
  return text.key_title("review body", text.key_hints(keys, { { "next_event", "event" }, { "confirm", "submit" }, { "cancel", "cancel" } }))
end

return M
