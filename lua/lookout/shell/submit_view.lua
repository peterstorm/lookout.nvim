-- The submit view (AS-047, AS-048, AS-049, FR-055, FR-056; types/submit.lua "On screen: the submit
-- view"). Every buffer comes from safe_buf (AD-8).
--
-- The view is a float pair in the review's tab (shell/float_pair): the summary (read-only, titled by the PR) and below
-- it the body editor, which holds the cursor and starts with SubmitViewModel.body. What the summary says is
-- core/submit_summary's.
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

local config = require("lookout.core.config")
local float_pair = require("lookout.shell.float_pair")
local safe_buf = require("lookout.shell.safe_buf")
local submit = require("lookout.core.submit")
local summary = require("lookout.core.submit_summary")

local M = {}

local GROUP = "lookout_submit_view"
local EDITOR_ROWS = 8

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

---What the tab's float pair holds: the summary above, the body editor below.
---@class lookout.submit_view.Held
---@field shown lookout.submit_summary.Choice   the latest open's model and the event chosen in it
---@field on lookout.SubmitViewEvents           the latest open's events: every key reads them when pressed

---The review body the view's editor holds; "" once :q! unloaded it.
---@param view lookout.FloatPair
---@return string
local function typed_body(view)
  local buf = view.lower.bufnr
  return vim.api.nvim_buf_is_loaded(buf) and summary.body_of(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) or ""
end

---@param view lookout.FloatPair
local function draw(view)
  safe_buf.set_lines(view.upper.bufnr, 0, -1, summary.lines(view.held.shown))
end

---@param cfg lookout.Config
---@return lookout.SubmitView
function M.new(cfg)
  local keys = config.view_keys(cfg, "submit")
  local title = summary.editor_title(keys)
  local views = float_pair.new({ group = GROUP, lower_rows = EDITOR_ROWS })

  ---Closes `view` and hands `report` the body typed in it, once: nothing when the view already ended.
  ---@param tab integer
  ---@param view lookout.FloatPair
  ---@param report fun(body: string)
  local function finish(tab, view, report)
    if views.of(tab) == view then
      local body = typed_body(view)
      views.close(tab)
      report(body)
    end
  end

  ---Opens the two floats in `tab`.
  ---@param tab integer
  ---@param held lookout.submit_view.Held
  ---@param layout lookout.FloatPairLayout
  ---@return lookout.FloatPair
  local function open(tab, held, layout)
    ---@param view lookout.FloatPair
    local function cancel(view)
      finish(tab, view, function(body)
        held.on.cancel(body)
      end)
    end
    local view = views.open(tab, {
      layout = layout,
      held = held,
      gone = cancel,
      area = {
        name = "submit",
        lines = vim.split(held.shown.model.body, "\n", { plain = true }),
        -- :w keeps the text and sends nothing; :q! closes the editor, which `gone` reports.
        write = function()
          return true
        end,
        discard = function() end,
      },
    })
    float_pair.map(view, keys.next_event, function()
      held.shown = summary.next_choice(held.shown)
      draw(view)
    end, "choose the next event")
    float_pair.map(view, keys.confirm, function()
      finish(tab, view, function(body)
        held.on.confirm(held.shown.event, body)
      end)
    end, "submit the review")
    float_pair.map(view, keys.cancel, function()
      cancel(view)
    end, "cancel the review")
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
    local view = views.of(tab)
    -- A view with a float closed this tick is replaced by one starting with the body typed in it, since it will
    -- not report its cancel any more.
    if view and not float_pair.whole(view) then
      model = vim.tbl_extend("force", model, { body = typed_body(view) })
      views.close(tab)
      view = nil
    end
    local shown = summary.choose(model, view and view.held.shown.event)
    local layout = views.layout(#summary.lines(shown), ("submit review · #%d"):format(model.pr), title)
    if view then
      view.held.shown, view.held.on = shown, on
      float_pair.place(view, layout)
    else
      view = open(tab, { shown = shown, on = on }, layout)
    end
    draw(view)
  end

  return { open = open_view, close = views.close }
end

return M
