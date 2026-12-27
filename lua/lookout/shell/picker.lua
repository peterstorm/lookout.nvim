-- The PickerPort (AD-11), built by `new(notify)`: `pick(entries, opts, on_choice)` answers `on_choice`
-- exactly once, with the chosen entry itself or nil (cancelled, or nothing to pick); a backend's later
-- answer is dropped. Telescope is detected at each pick, so a lazily loaded telescope is used as soon as
-- it loads (shell/picker_telescope.lua). Without it the pick is `vim.ui.select` beside a `lookout
-- preview` float on the right half that lists every entry's precomputed preview under the heading
-- "<i>. #<n> <title>" (its list number, PR number and title). That float closes when the choice returns
-- (chosen or cancelled) and on a new pick. Telescope is detected through shell/optional_plugin: not
-- installed falls back silently; installed but failing to load, or raising as the telescope picker is
-- built (a broken telescope.pickers, say), falls back too, the error told through `notify` once per port,
-- and a late answer from the broken telescope is dropped, so `on_choice` still answers exactly once.
-- Either backend shows each entry's text, each heading and the header on one line without control
-- characters, and every preview through safe_buf (AD-8).

local optional_plugin = require("lookout.shell.optional_plugin")
local safe_buf = require("lookout.shell.safe_buf")
local text = require("lookout.core.text")

local M = {}

---An entry as a picker shows it.
---@class lookout.PickerItem
---@field entry lookout.PickerEntry
---@field label string   the entry's text on one line, without control characters

---What a backend shows: the entries labelled, in order, and the header cleaned like a label. Made only
---by `labelled`, which makes none from no entries, so `items` is never empty.
---@class lookout.Pick
---@field items lookout.PickerItem[]
---@field header string?

---@param s string
---@return string
local function one_line(s)
  return text.single_line(text.sanitize(s))
end

---The pick over `entries`, or nil when there is nothing to pick.
---@param entries lookout.PickerEntry[]
---@param header string?
---@return lookout.Pick?
local function labelled(entries, header)
  if #entries == 0 then
    return nil
  end
  return {
    items = vim.tbl_map(function(e)
      return { entry = e, label = one_line(e.text) }
    end, entries),
    header = header and one_line(header),
  }
end

---@param on_choice fun(entry: lookout.PickerEntry?)
---@return fun(entry: lookout.PickerEntry?)   passes the first answer on and drops every later one
local function once(on_choice)
  local answered = false
  return function(entry)
    if not answered then
      answered = true
      on_choice(entry)
    end
  end
end

-- The native backend -----------------------------------------------------------------------------------------

local preview_win ---@type integer?  the native pick's float, while it is open: one for every port

---@param win integer?
local function close(win)
  if win and vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_win_close(win, true)
  end
end

---Every item's preview under the heading "<i>. #<n> <title>" (the PR's title on one line, not the
---item's full label), one blank line between items.
---@param items lookout.PickerItem[]
---@return string[]
local function preview_lines(items)
  local lines = {}
  for i, item in ipairs(items) do
    if i > 1 then
      lines[#lines + 1] = ""
    end
    local pr = item.entry.pr
    lines[#lines + 1] = ("%d. #%d %s"):format(i, pr.number, one_line(pr.title))
    vim.list_extend(lines, item.entry.preview)
  end
  return lines
end

---Opens the `lookout preview` float on the editor's right half, leaving the cursor where it is.
---@param items lookout.PickerItem[]
---@return integer win
local function open_preview(items)
  local col = math.floor(vim.o.columns / 2)
  local float = safe_buf.create({
    kind = "scratch",
    enter = false,
    float = {
      relative = "editor",
      row = 1,
      col = col,
      width = math.max(1, vim.o.columns - col - 2),
      height = math.max(1, vim.o.lines - vim.o.cmdheight - 4),
      border = "rounded",
      title = " lookout preview ",
      title_pos = "center",
      style = "minimal",
      focusable = false,
      zindex = 40, -- below the default 50, so a floating vim.ui.select UI stays on top
    },
  })
  safe_buf.set_lines(float.bufnr, 0, -1, preview_lines(items))
  vim.bo[float.bufnr].modifiable = false
  return float.win --[[@as integer]]
end

---@param pick lookout.Pick
---@param answer fun(entry: lookout.PickerEntry?)
local function native(pick, answer)
  local win = open_preview(pick.items)
  preview_win = win
  local ok, err = pcall(vim.ui.select, pick.items, {
    prompt = pick.header,
    format_item = function(item)
      return item.label
    end,
  }, function(item)
    close(win)
    answer(item and item.entry)
  end)
  if not ok then
    close(win)
    error(err, 0)
  end
end

-- The port ---------------------------------------------------------------------------------------------------

---The PickerPort, telling a broken telescope through `notify` (WARN) the first time it happens.
---@param notify lookout.NotifyFn
---@return lookout.PickerPort
function M.new(notify)
  local telescope = optional_plugin.new("telescope", notify, "picking with vim.ui.select")

  ---Offers `entries`; answers `on_choice` once with the chosen entry, or nil when the pick is cancelled
  ---or there is no entry (then nothing opens and the answer is immediate).
  ---@param entries lookout.PickerEntry[]
  ---@param opts { header: string? }
  ---@param on_choice fun(entry: lookout.PickerEntry?)
  local function pick(entries, opts, on_choice)
    close(preview_win)
    preview_win = nil
    local answer = once(on_choice)
    local p = labelled(entries, opts.header)
    if not p then
      answer(nil)
      return
    end
    telescope.use(answer, function(_, answer_telescope)
      require("lookout.shell.picker_telescope").pick(p, answer_telescope)
    end, function(answer_native)
      native(p, answer_native)
    end)
  end

  return { pick = pick }
end

return M
