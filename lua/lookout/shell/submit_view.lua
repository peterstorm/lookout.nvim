-- The submit view (AS-047, AS-048, AS-049, FR-055, FR-056; types/submit.lua "On screen: the submit
-- view"). Every buffer comes from safe_buf (AD-8).
--
-- The view is two floats in the review's tab: the summary (a read-only scratch buffer titled by the PR)
-- and below it the body editor, composer.text_area's acwrite buffer, which holds the cursor and starts
-- with SubmitViewModel.body. The summary reads, two spaces between parts:
--   Event: [Comment]  Approve  Request changes     the offered events, each by its label, chosen in brackets
--   Inline  <n>                                    then "  <path>:<line>[-<last>]  <first body line>" per draft
--   Into the body  <m>                             then "  <path>:<line>[-<last>][ (LEFT)]  <first body line>"
--                                                  and its snapshot, each line "    > <code>"
-- A file draft is "  <path>  <first body line>"; a draft with no text shows its place alone.
-- Its keys are config.view_keys(cfg, "submit"), in normal mode in both floats and named in the editor's
-- title; a key set to false is not mapped:
--   next_event (<Tab>)   choose the next offered event, wrapping
--   confirm (<C-s>)      confirm(the chosen PermittedEvent itself, the body); the view closes
--   cancel (q)           cancel(the body as typed); the view closes
-- Closing either float any other way closes the other and reports cancel the same way, but :q! in the editor
-- discards the body: cancel(""). close(tab) reports nothing.
-- Opening in a tab that is no longer valid draws nothing and reports cancel(model.body), once, on the next tick.
-- :w in the editor sends nothing. One view per tab: opening it again redraws it in place, keeping the
-- body and the chosen event while the new model still offers it (else its first, Comment).
--
-- Owned rule (tests/matrix/submit_events_spec.lua): the view offers only PermittedEvents
-- core/submit.allowed_events issued, and refuses a model holding anything else before drawing.

local composer = require("lookout.shell.composer")
local config = require("lookout.core.config")
local safe_buf = require("lookout.shell.safe_buf")
local submit = require("lookout.core.submit")
local text = require("lookout.core.text")

local M = {}

local GROUP = "lookout_submit_view"
local EDITOR_ROWS = 8

-- Pure: what the floats say ---------------------------------------------------------------------------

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
---@class lookout.submit_view.Choice
---@field model lookout.SubmitViewModel
---@field event lookout.PermittedEvent   one of model.events, itself (never a copy)

---`model` with the event `previous` names chosen when it still offers it, else its first (Comment).
---@param model lookout.SubmitViewModel
---@param previous lookout.PermittedEvent?
---@return lookout.submit_view.Choice
local function choose(model, previous)
  for _, p in ipairs(model.events) do
    if previous and p.event == previous.event then
      return { model = model, event = p }
    end
  end
  return { model = model, event = model.events[1] }
end

---The same model with the event after the chosen one chosen, wrapping.
---@param shown lookout.submit_view.Choice
---@return lookout.submit_view.Choice
local function next_choice(shown)
  local events = shown.model.events
  for i, p in ipairs(events) do
    if rawequal(p, shown.event) then
      return { model = shown.model, event = events[i % #events + 1] }
    end
  end
  return { model = shown.model, event = events[1] }
end

---"Event: " and each offered event's label, the chosen one in brackets.
---@param shown lookout.submit_view.Choice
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
  local r = d.kind == "line" and { first = d.line, last = d.line } or d.range
  local where = r.first == r.last and tostring(r.first) or ("%d-%d"):format(r.first, r.last)
  return d.path .. ":" .. where .. ((name_side and d.side == "LEFT") and " (LEFT)" or "")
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
---@param shown lookout.submit_view.Choice
---@return string[]
local function summary_lines(shown)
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
local function body_of(lines)
  local last = #lines
  while last > 0 and lines[last] == "" do
    last = last - 1
  end
  return table.concat(lines, "\n", 1, last)
end

---The editor's title: its keys as configured, e.g. "review body  <Tab> event · <C-s> submit · q cancel".
---@param keys table<string, string>
---@return string
local function editor_title(keys)
  local parts = {}
  for _, action in ipairs({ { "next_event", "event" }, { "confirm", "submit" }, { "cancel", "cancel" } }) do
    if keys[action[1]] then
      parts[#parts + 1] = keys[action[1]] .. " " .. action[2]
    end
  end
  return text.sanitize(#parts == 0 and "review body" or ("review body  " .. table.concat(parts, " · ")))
end

---The two floats, centered in the editor: the summary as tall as it fits, the body editor below.
---@param rows integer   the summary's lines
---@param pr integer
---@param title string   the editor's title
---@return vim.api.keyset.win_config summary
---@return vim.api.keyset.win_config editor
local function layout(rows, pr, title)
  local screen = vim.o.lines - vim.o.cmdheight
  local width = math.max(20, math.min(vim.o.columns - 4, 100))
  local height = math.max(1, math.min(rows, screen - EDITOR_ROWS - 6))
  local row = math.max(0, math.floor((screen - height - EDITOR_ROWS - 4) / 2))
  local col = math.max(0, math.floor((vim.o.columns - width) / 2) - 1)
  local function float(at, h, t)
    return { relative = "editor", row = at, col = col, width = width, height = h, border = "rounded", style = "minimal", title = t, title_pos = "left" }
  end
  return float(row, height, ("submit review · #%d"):format(pr)), float(row + height + 2, EDITOR_ROWS, title)
end

---Raises unless the model offers at least one event and every one is a PermittedEvent allowed_events
---issued, unchanged: the view never offers anything else (FR-055, NFR-013).
---@param events lookout.PermittedEvent[]
local function require_permitted(events)
  if #events == 0 then
    error("submit_view.open: the model offers no PermittedEvent", 3)
  end
  for i, p in ipairs(events) do
    if not submit.is_permitted(p) then
      error(("submit_view.open: events[%d] is not a PermittedEvent allowed_events issued"):format(i), 3)
    end
  end
end

-- Shell -----------------------------------------------------------------------------------------------

---@param win integer?
---@return boolean
local function valid(win)
  return win ~= nil and vim.api.nvim_win_is_valid(win)
end

---@param win integer?
local function close(win)
  if valid(win) then
    vim.api.nvim_win_close(win --[[@as integer]], true)
  end
end

---Runs `fn` in `tab`: directly when it is the current tab, else from one of its windows, which leaves
---the cursor where it is.
---@param tab integer
---@param fn fun()
local function in_tab(tab, fn)
  if tab == vim.api.nvim_get_current_tabpage() then
    fn()
  else
    vim.api.nvim_win_call(vim.api.nvim_tabpage_get_win(tab), fn)
  end
end

---@class lookout.submit_view.Open
---@field summary lookout.SafeBuf
---@field editor lookout.TextArea
---@field shown lookout.submit_view.Choice   the latest open's model and the event chosen in it
---@field on lookout.SubmitViewEvents        the latest open's events: every key reads them when pressed

---The review body the view's editor holds; "" once :q! unloaded it.
---@param view lookout.submit_view.Open
---@return string
local function typed_body(view)
  local buf = view.editor.bufnr
  return vim.api.nvim_buf_is_loaded(buf) and body_of(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) or ""
end

---@param cfg lookout.Config
---@return lookout.SubmitView
function M.new(cfg)
  local keys = config.view_keys(cfg, "submit")
  local title = editor_title(keys)
  local open = {} ---@type table<integer, lookout.submit_view.Open>  by tab

  ---Closes the tab's view, reporting nothing; a float closed another way closes the other through its
  ---WinClosed.
  ---@param tab integer
  local function close_view(tab)
    local view = open[tab]
    if view == nil then
      return
    end
    open[tab] = nil
    close(view.summary.win)
    close(view.editor.win)
  end

  ---Closes `view` and reports `report`, once: nothing when the view already ended.
  ---@param tab integer
  ---@param view lookout.submit_view.Open
  ---@param report fun()
  local function finish(tab, view, report)
    if open[tab] ~= view then
      return
    end
    close_view(tab)
    report()
  end

  ---@param view lookout.submit_view.Open
  ---@param tab integer
  local function bind(view, tab)
    local function cancel()
      local body = typed_body(view)
      finish(tab, view, function()
        view.on.cancel(body)
      end)
    end
    ---keys.views.submit's actions: what each does and its map's description.
    local actions = {
      next_event = {
        desc = "choose the next event",
        fn = function()
          view.shown = next_choice(view.shown)
          safe_buf.set_lines(view.summary.bufnr, 0, -1, summary_lines(view.shown))
        end,
      },
      confirm = {
        desc = "submit the review",
        fn = function()
          local choice = view.shown.event
          local body = typed_body(view)
          finish(tab, view, function()
            view.on.confirm(choice, body)
          end)
        end,
      },
      cancel = { desc = "cancel the review", fn = cancel },
    }
    for action, lhs in pairs(keys) do
      for _, buf in ipairs({ view.summary.bufnr, view.editor.bufnr }) do
        vim.keymap.set("n", lhs, actions[action].fn, { buffer = buf, nowait = true, desc = "lookout: " .. actions[action].desc })
      end
    end
    -- Closing the other float inside WinClosed would abort the close in progress, so it waits a tick.
    local group = vim.api.nvim_create_augroup(GROUP, { clear = false })
    for _, win in ipairs({ view.summary.win, view.editor.win }) do
      vim.api.nvim_create_autocmd("WinClosed", {
        group = group,
        pattern = tostring(win),
        once = true,
        callback = function()
          vim.schedule(cancel)
        end,
      })
    end
  end

  ---Opens the two floats in `tab` and records them as its view, showing `shown`.
  ---@param tab integer
  ---@param shown lookout.submit_view.Choice
  ---@param on lookout.SubmitViewEvents
  ---@param summary_float vim.api.keyset.win_config
  ---@param editor_float vim.api.keyset.win_config
  ---@return lookout.submit_view.Open
  local function create(tab, shown, on, summary_float, editor_float)
    local summary, editor ---@type lookout.SafeBuf, lookout.TextArea
    local enter = tab == vim.api.nvim_get_current_tabpage()
    in_tab(tab, function()
      summary = safe_buf.create({ kind = "scratch", float = summary_float, enter = false })
      vim.bo[summary.bufnr].modifiable = false
      editor = composer.text_area({
        name = "submit",
        float = editor_float,
        enter = enter,
        lines = vim.split(shown.model.body, "\n", { plain = true }),
        -- :w keeps the text and sends nothing; :q! closes the editor, which its WinClosed reports.
        write = function()
          return true
        end,
        discard = function() end,
      })
    end)
    local view = { summary = summary, editor = editor, shown = shown, on = on }
    open[tab] = view
    bind(view, tab)
    return view
  end

  ---A tab that is gone draws nothing and reports cancel, on the next tick as a closed float does: the
  ---caller always hears how the view ended.
  ---@param tab integer
  ---@param model lookout.SubmitViewModel
  ---@param on lookout.SubmitViewEvents
  local function open_view(tab, model, on)
    require_permitted(model.events)
    if not vim.api.nvim_tabpage_is_valid(tab) then
      vim.schedule(function()
        on.cancel(model.body)
      end)
      return
    end
    local stale = open[tab]
    -- A float closed this tick leaves the view in `open` until its WinClosed runs: it is replaced too, by a
    -- view starting with the body typed in it, since it will not report its cancel any more.
    if stale and not (valid(stale.summary.win) and valid(stale.editor.win)) then
      model = vim.tbl_extend("force", model, { body = typed_body(stale) })
      close_view(tab)
    end
    local view = open[tab]
    local shown = choose(model, view and view.shown.event)
    local lines = summary_lines(shown)
    local summary_float, editor_float = layout(#lines, model.pr, title)
    if view then
      view.shown, view.on = shown, on
      vim.api.nvim_win_set_config(view.summary.win --[[@as integer]], summary_float)
      vim.api.nvim_win_set_config(view.editor.win --[[@as integer]], editor_float)
    else
      view = create(tab, shown, on, summary_float, editor_float)
    end
    safe_buf.set_lines(view.summary.bufnr, 0, -1, lines)
  end

  return { open = open_view, close = close_view }
end

return M
