-- What the editor shows of a review: the tab's panel, file pane and split, floats, extmarks and maps, read only. The
-- waits here are focus_panel's and focus_file's: they poll for the line they focus for world.WAIT_MS, as a wait_for
-- does, so a line a later read draws is found once it is drawn.
--
--   local screen = require("acceptance.support.review_screen")
--   screen.focus_file("src/auth.lua"); eq(content.lines("head", "src/auth.lua"), screen.buf_lines(buf))

local world = require("support.world")
local display = require("support.display")

local M = {}

---The tab's non-floating windows, left to right (then top to bottom).
---@param tab integer?
---@return integer[]
function M.windows(tab)
  local wins = {}
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab or vim.api.nvim_get_current_tabpage())) do
    if vim.api.nvim_win_get_config(w).relative == "" then
      wins[#wins + 1] = w
    end
  end
  table.sort(wins, function(a, b)
    local pa, pb = vim.api.nvim_win_get_position(a), vim.api.nvim_win_get_position(b)
    if pa[2] ~= pb[2] then
      return pa[2] < pb[2]
    end
    return pa[1] < pb[1]
  end)
  return wins
end

---True for buffers lookout created through shell/safe_buf (AD-8).
---@param buf integer
---@return boolean
function M.is_safe(buf)
  return vim.api.nvim_buf_is_valid(buf) and vim.b[buf].lookout_safe == true
end

---The review tab's panel: its leftmost window, when that holds a lookout buffer.
---@param tab integer?
---@return integer? win
---@return integer? buf
function M.panel(tab)
  local win = M.windows(tab)[1]
  if win == nil then
    return nil
  end
  local buf = vim.api.nvim_win_get_buf(win)
  if not M.is_safe(buf) then
    return nil
  end
  return win, buf
end

---The panel's lines. Raises, naming the tab, when the tab has no lookout panel: a read of a missing
---panel is never an empty panel. A poll that runs before the panel exists checks M.panel first.
---@param tab integer?
---@return string[]
function M.panel_lines(tab)
  local _, buf = M.panel(tab)
  if buf == nil then
    local page = tab or vim.api.nvim_get_current_tabpage()
    error(("no lookout panel in tab %d (tabpage %d): its leftmost window holds no lookout buffer"):format(
      vim.api.nvim_tabpage_get_number(page),
      page
    ), 2)
  end
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

---The file pane: the review tab's rightmost window (in split mode, the head side).
---@param tab integer?
---@return integer? win
---@return integer? buf
function M.pane(tab)
  if M.panel(tab) == nil then
    return nil
  end
  local wins = M.windows(tab)
  if #wins < 2 then
    return nil
  end
  return wins[#wins], vim.api.nvim_win_get_buf(wins[#wins])
end

---The split pair of a review tab in side-by-side mode (panel, base, head): nil in inline mode.
---@param tab integer?
---@return { base: integer, head: integer }?
function M.split(tab)
  local wins = M.windows(tab)
  if M.panel(tab) == nil or #wins ~= 3 then
    return nil
  end
  return { base = wins[2], head = wins[3] }
end

---@param buf integer
---@return string[]
function M.buf_lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

---The buffer's name, resolved through the filesystem when it names a file.
---@param buf integer
---@return string
function M.buf_path(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  return vim.uv.fs_realpath(name) or name
end

---The row (1-based) of the first line matching a Lua pattern, from `from`.
---@param lines string[]
---@param pattern string
---@param from integer?
---@return integer?
function M.find(lines, pattern, from)
  for i = from or 1, #lines do
    if lines[i]:find(pattern) then
      return i
    end
  end
  return nil
end

---The row of a section header ("Files", "Threads", "Pending", "Outdated", "Commits", "Description"),
---collapsed ("▸ Files …") or expanded ("Files …").
---@param lines string[]
---@param name string
---@return integer?
function M.section(lines, name)
  return M.find(lines, "^▸ " .. name .. "%f[^%w]") or M.find(lines, "^" .. name .. "%f[^%w]")
end

---The panel's section `name`: its header and the lines indented under it; {} when the panel has none.
---@param name string
---@param tab integer?
---@return string[]
function M.panel_block(name, tab)
  local lines = M.panel_lines(tab)
  local first = M.section(lines, name)
  if first == nil then
    return {}
  end
  local block = { lines[first] }
  for i = first + 1, #lines do
    if not vim.startswith(lines[i], "  ") then
      break
    end
    block[#block + 1] = lines[i]
  end
  return block
end

---The panel's "Files  n/m viewed" line, or nil.
---@return string?
function M.files_header()
  return M.panel_block("Files")[1]
end

local MARKS = { ["✓"] = "viewed", ["•"] = "changed", [" "] = "unviewed" }

---@class review_world.FileLine
---@field row integer
---@field status "viewed"|"changed"|"unviewed"
---@field change string   A, M, D, R or C
---@field path string
---@field text string

---The panel's file lines ("  <mark> <change> <path>…", mark ✓, • or a space), in order.
---@param lines string[]
---@return review_world.FileLine[]
function M.files(lines)
  local out = {}
  for row, line in ipairs(lines) do
    for mark, status in pairs(MARKS) do
      local change, path = line:match("^  " .. vim.pesc(mark) .. " ([AMDRC]) (%S+)")
      if change then
        out[#out + 1] = { row = row, status = status, change = change, path = path, text = line }
        break
      end
    end
  end
  return out
end

---The paths of the panel's file lines, in order.
---@param lines string[]
---@return string[]
function M.paths(lines)
  return vim.tbl_map(function(f)
    return f.path
  end, M.files(lines))
end

---The file line for a path, or nil.
---@param lines string[]
---@param path string
---@return review_world.FileLine?
function M.file(lines, path)
  for _, f in ipairs(M.files(lines)) do
    if f.path == path then
      return f
    end
  end
  return nil
end

---Makes a window current with the cursor on a line (what a user's motion does; no lookout code runs).
---@param win integer
---@param line integer
function M.focus(win, line)
  vim.api.nvim_set_current_win(win)
  vim.api.nvim_win_set_cursor(win, { line, 0 })
end

---The row `row_of` finds in the current tab's panel lines, polled for world.WAIT_MS as a wait_for does:
---a line a later read draws (the threads FR-037's gx follows) is found once drawn. Nil when none is
---drawn within the wait, or the panel went away meanwhile.
---@param row_of fun(lines: string[]): integer?
---@return integer?
local function panel_row(row_of)
  local row
  vim.wait(world.WAIT_MS, function()
    row = M.panel() and row_of(M.panel_lines())
    return row ~= nil
  end, 10)
  return row
end

---Focuses the panel on its first line matching `pattern`, waiting for it to be drawn; raises when none is
---within the wait. Returns the row.
---@param pattern string
---@return integer
function M.focus_panel(pattern)
  local win = assert(M.panel(), "no review panel in the current tab")
  local row = panel_row(function(lines)
    return M.find(lines, pattern)
  end)
  if row == nil then
    error(("no panel line matches %q in:\n%s"):format(pattern, table.concat(M.panel_lines(), "\n")), 2)
  end
  M.focus(win, row)
  return row
end

---Focuses the panel on a file's line, waiting for it to be drawn; raises when the panel lists no such
---file within the wait. Returns the row.
---@param path string
---@return integer
function M.focus_file(path)
  local win = assert(M.panel(), "no review panel in the current tab")
  local row = panel_row(function(lines)
    local f = M.file(lines, path)
    return f and f.row
  end)
  if row == nil then
    error(("the panel lists no %s:\n%s"):format(path, table.concat(M.panel_lines(), "\n")), 2)
  end
  M.focus(win, row)
  return row
end

---The panel cursor's row.
---@return integer?
function M.panel_cursor()
  local win = M.panel()
  return win and vim.api.nvim_win_get_cursor(win)[1]
end

---@class review_world.Float
---@field win integer
---@field buf integer
---@field title string      the float's title as one string ("" when untitled; support.display.win_title)
---@field lines string[]    its buffer's lines
---@field safe boolean      its buffer is a lookout buffer

---The floating windows of the current tab (every tab's with `opts.all_tabs`), each with its title and
---its buffer's lines. The one float reader of the worlds: overlay_world.floats is its every-tab view.
---@param opts { all_tabs: boolean? }?
---@return review_world.Float[]
function M.floats(opts)
  local wins = (opts and opts.all_tabs) and vim.api.nvim_list_wins() or vim.api.nvim_tabpage_list_wins(0)
  local out = {}
  for _, w in ipairs(wins) do
    if vim.api.nvim_win_get_config(w).relative ~= "" then
      local buf = vim.api.nvim_win_get_buf(w)
      out[#out + 1] = { win = w, buf = buf, title = display.win_title(w), lines = M.buf_lines(buf), safe = M.is_safe(buf) }
    end
  end
  return out
end

---The first float whose text, its title then its buffer's lines, contains `needle` (plain), or nil.
---Its `lines` are that text, the title first when the float has one: what the user reads in it (the
---blame card puts "#<n> <title>" in the title, shell/peek).
---@param needle string
---@return review_world.Float?
function M.float_with(needle)
  for _, f in ipairs(M.floats()) do
    local lines = f.title == "" and f.lines or vim.list_extend({ f.title }, f.lines)
    if table.concat(lines, "\n"):find(needle, 1, true) then
      return { win = f.win, buf = f.buf, title = f.title, lines = lines, safe = f.safe }
    end
  end
  return nil
end

---True when the current window is a float holding a lookout buffer (a composer, view or peek).
---@return boolean
function M.in_float()
  local win = vim.api.nvim_get_current_win()
  return vim.api.nvim_win_get_config(win).relative ~= "" and M.is_safe(vim.api.nvim_win_get_buf(win))
end

---Every tab's non-floating windows and their buffers: the user's layout.
---@return { tab: integer, wins: { win: integer, buf: integer }[] }[]
function M.layout()
  local out = {}
  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    local wins = {}
    for _, w in ipairs(M.windows(tab)) do
      wins[#wins + 1] = { win = w, buf = vim.api.nvim_win_get_buf(w) }
    end
    out[#out + 1] = { tab = tab, wins = wins }
  end
  return out
end

---vim.fn.foldclosed(line) in a window: -1 when the line is not in a closed fold.
---@param win integer
---@param line integer
---@return integer
function M.foldclosed(win, line)
  return vim.api.nvim_win_call(win, function()
    return vim.fn.foldclosed(line)
  end)
end

---@class review_world.Mark
---@field ns string
---@field row integer   0-based
---@field col integer   0-based
---@field details vim.api.keyset.extmark_details

---Every extmark of lookout's namespaces (named "lookout…") in a buffer.
---@param buf integer
---@return review_world.Mark[]
function M.marks(buf)
  local out = {}
  for name, ns in pairs(vim.api.nvim_get_namespaces()) do
    if name:lower():find("^lookout") then
      for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
        out[#out + 1] = { ns = name, row = m[2], col = m[3], details = m[4] }
      end
    end
  end
  table.sort(out, function(a, b)
    return a.row < b.row or (a.row == b.row and a.col < b.col)
  end)
  return out
end

---True when highlight group `group` is `target` or links to it.
---@param group any
---@param target string
---@return boolean
function M.resolves_to(group, target)
  if type(group) == "table" then
    for _, g in ipairs(group) do
      if M.resolves_to(g, target) then
        return true
      end
    end
    return false
  end
  for _ = 1, 20 do
    if type(group) ~= "string" then
      return false
    end
    if group == target then
      return true
    end
    group = vim.api.nvim_get_hl(0, { name = group, link = true }).link
  end
  return false
end

---Virtual lines lookout drew: their anchor row (0-based), side and texts.
---@param buf integer
---@return { row: integer, above: boolean, lines: string[] }[]
function M.virt_lines(buf)
  local out = {}
  for _, m in ipairs(M.marks(buf)) do
    if m.details.virt_lines then
      local lines = {}
      for i, chunks in ipairs(m.details.virt_lines) do
        local parts = {}
        for _, chunk in ipairs(chunks) do
          parts[#parts + 1] = chunk[1]
        end
        lines[i] = table.concat(parts)
      end
      out[#out + 1] = { row = m.row, above = m.details.virt_lines_above == true, lines = lines }
    end
  end
  return out
end

---True when a whole line (1-based) is highlighted with `target` (a line highlight, or a highlight from
---column 0 to the end of the line or beyond).
---@param buf integer
---@param line integer
---@param target string
---@return boolean
function M.line_highlighted(buf, line, target)
  local row = line - 1
  local len = #(vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or "")
  for _, m in ipairs(M.marks(buf)) do
    local d = m.details
    if m.row == row then
      if d.line_hl_group and M.resolves_to(d.line_hl_group, target) then
        return true
      end
      if d.hl_group and M.resolves_to(d.hl_group, target) and m.col == 0 then
        local end_row = d.end_row or row
        if d.hl_eol or end_row > row or (d.end_col or 0) >= len then
          return true
        end
      end
    end
  end
  return false
end

---The byte columns [col, end_col) highlighted with `target` on a line (1-based), merged and sorted.
---@param buf integer
---@param line integer
---@param target string
---@return { [1]: integer, [2]: integer }[]
function M.spans(buf, line, target)
  local row = line - 1
  local len = #(vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or "")
  local spans = {}
  for _, m in ipairs(M.marks(buf)) do
    local d = m.details
    if m.row == row and d.hl_group and M.resolves_to(d.hl_group, target) then
      local end_col = ((d.end_row or row) > row) and len or (d.end_col or len)
      spans[#spans + 1] = { m.col, end_col }
    end
  end
  table.sort(spans, function(a, b)
    return a[1] < b[1]
  end)
  local merged = {}
  for _, s in ipairs(spans) do
    local last = merged[#merged]
    if last and s[1] <= last[2] then
      last[2] = math.max(last[2], s[2])
    else
      merged[#merged + 1] = { s[1], s[2] }
    end
  end
  return merged
end

---The highlight extmarks of a line (1-based) whose group starts with `prefix`: { col, end_col, hl }.
---@param buf integer
---@param line integer
---@param prefix string
---@return { col: integer, end_col: integer, hl: string }[]
function M.hl_marks(buf, line, prefix)
  local out = {}
  for _, m in ipairs(M.marks(buf)) do
    local hl = m.details.hl_group
    if m.row == line - 1 and type(hl) == "string" and vim.startswith(hl, prefix) then
      out[#out + 1] = { col = m.col, end_col = m.details.end_col, hl = hl }
    end
  end
  return out
end

---A buffer-local normal-mode mapping lookout made (desc "lookout…") for `lhs`, or nil.
---@param buf integer
---@param lhs string   key notation: "<CR>", "]c", "<leader>rc"
---@return table?
function M.lookout_map(buf, lhs)
  return vim.api.nvim_buf_call(buf, function()
    local m = vim.fn.maparg(lhs, "n", false, true)
    if type(m) == "table" and m.buffer == 1 and type(m.desc) == "string" and m.desc:lower():find("^lookout") then
      return m
    end
    return nil
  end)
end

---Records every User LookoutReviewChanged event's data ({ tab, what }) from now on.
---@return { changes: { tab: integer?, what: string? }[] }
function M.record_events()
  local rec = { changes = {} }
  local group = vim.api.nvim_create_augroup("review_world_events", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "LookoutReviewChanged",
    callback = function(ev)
      rec.changes[#rec.changes + 1] = type(ev.data) == "table" and ev.data or {}
    end,
  })
  return rec
end

---What a user could see change after a key: the panel (false once the current tab has none, which is
---itself a visible change), the tab's windows (buffer, cursor), floats, tabs, and the browser and hover
---stand-ins.
---@return table
function M.observe()
  local wins = {}
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(w)
    wins[#wins + 1] = {
      buf = vim.api.nvim_buf_get_name(buf),
      lines = vim.api.nvim_buf_line_count(buf),
      cursor = vim.api.nvim_win_get_cursor(w),
      float = vim.api.nvim_win_get_config(w).relative ~= "",
    }
  end
  return {
    panel = M.panel() ~= nil and M.panel_lines() or false,
    wins = wins,
    tabs = #vim.api.nvim_list_tabpages(),
    opened = #world.opened(),
    hovers = #world.hovers(),
  }
end

---The texts a vim.ui.select call (support.world's stand-in, world.selects()) shows for its items: each
---item's format_item text when the call gave one, else the item itself when it is a string, else its
---`text` field, else vim.inspect of it. The one reader of a select's texts (history and overlay views).
---@param sel lookout.test.Select
---@return string[]
function M.select_texts(sel)
  return vim.tbl_map(function(item)
    if sel.opts.format_item then
      return sel.opts.format_item(item)
    elseif type(item) == "string" then
      return item
    elseif type(item) == "table" and type(item.text) == "string" then
      return item.text
    end
    return vim.inspect(item)
  end, sel.items)
end

return M
