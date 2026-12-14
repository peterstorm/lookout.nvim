-- lookout.StartPicker (CT-9), built by `new(notify)`: the first catch-up's start-point choice among
-- recent merges (FR-062). `choose(merges, on_choice)` answers `on_choice` exactly once, with the chosen
-- lookout.RecentMerge itself or nil (dismissed, or no merge to offer: then nothing opens and the answer is
-- immediate); a backend's later answer is dropped. Each merge shows as "<short commit> <subject>", the
-- subject on one line without control characters (AD-8), in the order given (newest first).
-- Telescope is detected at each choice, as shell/picker.lua does: loaded, the choice is a telescope
-- picker; not installed, vim.ui.select, silently; installed but failing to load, vim.ui.select too, the
-- load error (one line, without control characters) told through `notify` once per StartPicker. Telescope's answer is scheduled after its picker
-- closed: the merge `<CR>` chose, else nil for any way the prompt goes away.

local text = require("lookout.core.text")

local M = {}

local PROMPT = "lookout: catch up from which merge?"

---@param s string
---@return string   `s` on one line, without control characters (AD-8)
local function shown(s)
  return text.single_line(text.sanitize(s))
end

---A merge as the choice shows it.
---@class lookout.StartItem
---@field merge lookout.RecentMerge
---@field label string   "<short commit> <subject>" on one line, without control characters

---@param m lookout.RecentMerge
---@return lookout.StartItem
local function item(m)
  return { merge = m, label = m.merge:sub(1, 7) .. " " .. shown(m.subject) }
end

---@param on_choice fun(merge: lookout.RecentMerge?)
---@return fun(merge: lookout.RecentMerge?)   passes the first answer on and drops every later one
local function once(on_choice)
  local answered = false
  return function(merge)
    if not answered then
      answered = true
      on_choice(merge)
    end
  end
end

---@return lookout.TelescopeLoad   (declared in shell/picker.lua); a broken load's error is already `shown`
local function load_telescope()
  local ok, err = pcall(require, "telescope")
  if ok then
    return { kind = "loaded" }
  end
  local msg = tostring(err)
  -- only telescope itself missing; a module telescope requires being missing is a broken install
  if vim.startswith(msg, "module 'telescope' not found") then
    return { kind = "absent" }
  end
  return { kind = "broken", error = shown(msg) }
end

---@param items lookout.StartItem[]
---@param answer fun(merge: lookout.RecentMerge?)
local function native(items, answer)
  vim.ui.select(items, {
    prompt = PROMPT,
    format_item = function(i)
      return i.label
    end,
  }, function(i)
    answer(i and i.merge)
  end)
end

---@param items lookout.StartItem[]
---@param answer fun(merge: lookout.RecentMerge?)
local function telescope(items, answer)
  local actions = require("telescope.actions")
  local action_state = require("telescope.actions.state")

  ---@param merge lookout.RecentMerge?
  local function answer_later(merge)
    vim.schedule(function()
      answer(merge)
    end)
  end

  require("telescope.pickers")
    .new({}, {
      prompt_title = PROMPT,
      finder = require("telescope.finders").new_table({
        results = items,
        ---@param i lookout.StartItem
        entry_maker = function(i)
          return { value = i.merge, display = i.label, ordinal = i.label }
        end,
      }),
      sorter = require("telescope.config").values.generic_sorter({}),
      attach_mappings = function(prompt_bufnr)
        vim.api.nvim_create_autocmd("BufWipeout", {
          buffer = prompt_bufnr,
          once = true,
          callback = function()
            answer_later(nil)
          end,
        })
        actions.select_default:replace(function()
          local selected = action_state.get_selected_entry()
          answer_later(selected and selected.value)
          actions.close(prompt_bufnr)
        end)
        return true
      end,
    })
    :find()
end

---The StartPicker, telling a telescope load error through `notify` (WARN) the first time it happens.
---@param notify lookout.NotifyFn
---@return lookout.StartPicker
function M.new(notify)
  local reported = false

  ---@param merges lookout.RecentMerge[]
  ---@param on_choice fun(merge: lookout.RecentMerge?)
  local function choose(merges, on_choice)
    local answer = once(on_choice)
    if #merges == 0 then
      answer(nil)
      return
    end
    local items = vim.tbl_map(item, merges)
    local loaded = load_telescope()
    if loaded.kind == "loaded" then
      telescope(items, answer)
      return
    end
    if loaded.kind == "broken" and not reported then
      reported = true
      notify("lookout: telescope failed to load, choosing with vim.ui.select: " .. loaded.error, vim.log.levels.WARN)
    end
    native(items, answer)
  end

  return { choose = choose }
end

return M
