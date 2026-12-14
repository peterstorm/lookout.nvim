-- The optional relay.nvim bridge (AD-10, FR-151, FR-152, OOS-009): detected, never required, and relay is
-- never changed. `attach` shadows relay's own selection keys buffer-locally in a review buffer or peek
-- float: the global maps whose desc reads `relay: draft…`, `relay: ask…` or `relay: add…`, at the same lhs
-- and mode, so lookout adds no key of its own. A shadow hands the selected lines (Visual mode) or the
-- whole buffer (Normal mode) to the caller's source, and relay receives what core/relay_item builds:
--   draft  -> relay.send(items, { delivery = "draft" })
--   ask    -> a question from relay's default questions or typed, then
--             relay.send(items, { delivery = "submit", question = q })
--   add    -> relay.add(snapshot): relay's basket takes snapshots, so the snapshot is synthesized to
--             hold one text item, the selection's origin over the context line and the selection
--             fenced (a real file's lines go as text, cleaned like every other line: AD-10's limit).
-- relay notifies its own failures (no session, a dismissed target picker); this module adds none.

local optional_plugin = require("lookout.shell.optional_plugin")
local relay_item = require("lookout.core.relay_item")
local text = require("lookout.core.text")

local M = {}

---What a shadow asks its buffer's owner: what the selected lines send, total over the lines it is
---handed (the whole buffer when the key is pressed in Normal mode).
---@alias lookout.RelaySource fun(range: lookout.LineRange): lookout.RelaySend

---@alias lookout.RelayAction "draft" | "ask" | "add"

---One of relay's own selection keys, to shadow.
---@class lookout.RelayKey
---@field mode "n" | "x"
---@field lhs string
---@field desc string       relay's own, e.g. `relay: draft (selection)`
---@field action lookout.RelayAction

local MAP_MODES = { "n", "x" }
local TYPED_QUESTION = "Type a question…"

---relay's module, or nil when relay is not installed. relay failing to load is relay's error, raised.
---@return table?
local function load_relay()
  local loaded = optional_plugin.load("relay")
  if loaded.kind == "broken" then
    error(loaded.error, 0)
  end
  return loaded.kind == "loaded" and loaded.module or nil
end

---The lines a key press acts on: the live Visual selection (left at once, as relay's own keys leave
---it), else the whole buffer.
---@param mode "n" | "x"
---@param bufnr integer
---@return lookout.LineRange
local function pressed_range(mode, bufnr)
  if mode == "n" then
    return { first = 1, last = vim.api.nvim_buf_line_count(bufnr) }
  end
  local from, to = vim.fn.getpos("v")[2], vim.fn.getpos(".")[2]
  vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
  return { first = math.min(from, to), last = math.max(from, to) }
end

---Offers relay's default questions and a typed one; calls `on_question` with the chosen, non-blank
---question. Dismissing either prompt asks nothing.
---@param questions string[]
---@param on_question fun(question: string)
local function ask_question(questions, on_question)
  local choices = vim.list_extend(vim.list_slice(questions), { TYPED_QUESTION })
  vim.ui.select(choices, { prompt = "Ask" }, function(choice, idx)
    if choice == nil then
      return
    end
    if idx ~= #choices then
      return on_question(choice)
    end
    vim.ui.input({ prompt = "Ask: " }, function(typed)
      if typed and vim.trim(typed) ~= "" then
        on_question(typed)
      end
    end)
  end)
end

---`<first>-<last>`, or `<first>` alone when first == last (relay's own rendering of a ref).
---@param r lookout.LineRange
---@return string
local function range_text(r)
  return r.first == r.last and tostring(r.first) or ("%d-%d"):format(r.first, r.last)
end

---A relay.Snapshot relay's basket turns into one text item: origin, then the context line over the
---selection fenced. relay builds a ref from a snapshot only when it is not force_text, and names a text
---item by its `path` (taken as is: an origin is never under the absolute cwd).
---@param send lookout.RelaySend
---@param filetype string   the buffer's, the fence's language for a real file's lines
---@return relay.Snapshot
local function basket_snapshot(send, filetype)
  local selection, context = unpack(relay_item.items(send))
  local origin, lang, body
  if selection.kind == "ref" then
    origin = ("%s:%s"):format(selection.path, range_text(selection.range))
    lang, body = filetype, table.concat(vim.tbl_map(text.sanitize, send.selection.lines), "\n")
  else
    origin, lang, body = selection.origin, selection.lang, selection.text
  end
  local fence = text.fence_for(body)
  return {
    cwd = vim.uv.cwd(),
    path = origin,
    buftype = "",
    filetype = "markdown",
    modified = false,
    on_disk = false,
    text = table.concat({ context.text, "", fence .. lang, body, fence }, "\n"),
    partial = false,
    force_text = true,
  }
end

---What each of relay's selection keys does, by the verb its desc starts with ("draft as text" drafts,
---"ask with text" asks: lookout's items are already what each selection kind must send). Its keys are
---the action set: `M.action_of` answers only one of them.
---@type table<lookout.RelayAction, fun(relay: table, send: lookout.RelaySend, bufnr: integer)>
local ACT = {
  draft = function(relay, send)
    relay.send(relay_item.items(send), { delivery = "draft" })
  end,
  ask = function(relay, send)
    local items = relay_item.items(send)
    ask_question(relay.defaults.questions, function(question)
      relay.send(items, { delivery = "submit", question = question })
    end)
  end,
  add = function(relay, send, bufnr)
    relay.add(basket_snapshot(send, vim.bo[bufnr].filetype))
  end,
}

---The action a map's desc names: the verb after relay's `relay: ` prefix, when it is one of ACT's keys;
---nil for relay's other keys, any other map and a map without a desc. Only a verb ACT implements is
---ever answered.
---@param desc string?
---@return lookout.RelayAction?
function M.action_of(desc)
  local verb = type(desc) == "string" and desc:match("^relay: (%a+)") or nil
  if verb and ACT[verb] then
    return verb
  end
  return nil
end

---relay's selection keys as relay mapped them, read from its global maps.
---@return lookout.RelayKey[]
local function relay_keys()
  local keys = {}
  for _, mode in ipairs(MAP_MODES) do
    for _, m in ipairs(vim.api.nvim_get_keymap(mode)) do
      local action = M.action_of(m.desc)
      if action then
        keys[#keys + 1] = { mode = mode, lhs = m.lhs, desc = m.desc, action = action }
      end
    end
  end
  return keys
end

---Shadows relay's selection keys in `bufnr` (Normal and Visual mode, buffer-local, same lhs), each
---sending what `source` answers for the pressed lines. Attaching again replaces the shadows. Without
---relay, or with relay set up without its keys, it maps nothing.
---@param bufnr integer
---@param source lookout.RelaySource
function M.attach(bufnr, source)
  local relay = load_relay()
  if relay == nil then
    return
  end
  for _, key in ipairs(relay_keys()) do
    vim.keymap.set(key.mode, key.lhs, function()
      ACT[key.action](relay, source(pressed_range(key.mode, bufnr)), bufnr)
    end, { buffer = bufnr, silent = true, desc = "lookout: " .. key.desc })
  end
end

return M
