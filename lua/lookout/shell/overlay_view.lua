-- shell/overlay_view: the overlay on screen (FR-003, FR-004, FR-005, FR-011). The module is the
-- lookout.OverlayView the Overlay orchestrator draws through (`draw`, `clear`), plus the ]p/[p region
-- jump and the highlight groups its signs and labels are drawn in.
--
-- Two namespaces, both "lookout…" so the acceptance specs read them (types/overlay.lua):
--   * lookout.overlay: one sign extmark per (line, PR) in its kind's glyph (▍ exact, ┆ nearby, ⌄ insert)
--     and lookout.OverlaySignHl, and, while labels are shown, one eol label per region through
--     safe_buf.chunks (AD-8's screen rule). A label extmark carries no sign, so hiding the labels
--     (FR-005) deletes only them and leaves every sign extmark as it was.
--   * lookout.overlay.regions: one bare anchor on each region's first line. Anchors move with edits like
--     any extmark, so ]p/[p land on the regions as the user sees them, labels shown or not.
-- A draw touches only the extmarks that differ from what the buffer already holds (NFR-002's edit
-- remap): an extmark is identified by its row and its look, never by a remembered id, so the screen is
-- the only state and a draw over any earlier one converges to exactly the given overlay.

local overlay_core = require("lookout.core.overlay")
local safe_buf = require("lookout.shell.safe_buf")

local M = {}

local MARKS = vim.api.nvim_create_namespace("lookout.overlay")
local REGIONS = vim.api.nvim_create_namespace("lookout.overlay.regions")

---@type table<lookout.OverlayMarkKind, string>
local GLYPH = { exact = "▍", nearby = "┆", insert = "⌄" }

local LABEL_HL = "LookoutOverlayLabel"

---An extmark to have on screen: its 0-based row and its nvim_buf_set_extmark options.
---@class lookout.overlay_view.Want
---@field row integer
---@field opts vim.api.keyset.set_extmark

---What tells two extmarks of one namespace apart on screen: the row and the sign group or label chunks.
---Built from set_extmark options and from read-back extmark details alike, which share these fields.
---@param row integer
---@param d { sign_hl_group: string?, virt_text: lookout.VirtChunk[]? }
---@return string
local function identity(row, d)
  if d.sign_hl_group then
    return ("%d\0s\0%s"):format(row, d.sign_hl_group)
  end
  if d.virt_text then
    local parts = {}
    for i, chunk in ipairs(d.virt_text) do
      parts[i] = chunk[1] .. "\0" .. tostring(chunk[2])
    end
    return ("%d\0l\0%s"):format(row, table.concat(parts, "\0"))
  end
  return tostring(row)
end

---Makes `ns`'s extmarks in `bufnr` exactly `wanted`, as a multiset of identities: each extmark already
---showing a wanted identity is kept (as many as are wanted), every other is deleted, and only the wanted
---ones still missing are created, in `wanted`'s order.
---@param bufnr integer
---@param ns integer
---@param wanted lookout.overlay_view.Want[]
local function reconcile(bufnr, ns, wanted)
  local keys, need = {}, {}
  for i, w in ipairs(wanted) do
    keys[i] = identity(w.row, w.opts)
    need[keys[i]] = (need[keys[i]] or 0) + 1
  end
  local kept = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })) do
    local key = identity(m[2], m[4])
    if (kept[key] or 0) < (need[key] or 0) then
      kept[key] = (kept[key] or 0) + 1
    else
      vim.api.nvim_buf_del_extmark(bufnr, ns, m[1])
    end
  end
  for i, w in ipairs(wanted) do
    if (kept[keys[i]] or 0) > 0 then
      kept[keys[i]] = kept[keys[i]] - 1
    else
      vim.api.nvim_buf_set_extmark(bufnr, ns, w.row, 0, w.opts)
    end
  end
end

---The signs and, when `virt_text`, the labels of `ov` that fit in a buffer of `len` lines.
---@param ov lookout.Overlay
---@param virt_text boolean
---@param len integer
---@return lookout.overlay_view.Want[]
local function marks_and_labels(ov, virt_text, len)
  local out = {}
  for _, m in ipairs(ov.marks) do
    if m.line <= len then
      out[#out + 1] = {
        row = m.line - 1,
        opts = { sign_text = GLYPH[m.kind], sign_hl_group = overlay_core.sign_hl(m.kind, m.style) },
      }
    end
  end
  if virt_text then
    for _, label in ipairs(ov.labels) do
      if label.line <= len then
        out[#out + 1] = {
          row = label.line - 1,
          opts = { virt_text = safe_buf.chunks({ { label.text, LABEL_HL } }), virt_text_pos = "eol" },
        }
      end
    end
  end
  return out
end

---One anchor per region of `ov` that starts in a buffer of `len` lines.
---@param ov lookout.Overlay
---@param len integer
---@return lookout.overlay_view.Want[]
local function anchors(ov, len)
  local out = {}
  for _, region in ipairs(ov.regions) do
    if region.first <= len then
      out[#out + 1] = { row = region.first - 1, opts = {} }
    end
  end
  return out
end

---Shows `ov` in `bufnr`: its signs, its labels when `opts.virt_text`, and its regions for jump. Marks and
---labels past the buffer's last line (it shrank since `ov` was built) are left out. A buffer that is no
---longer loaded has nothing to show and is left alone.
---@param bufnr integer
---@param ov lookout.Overlay
---@param opts { virt_text: boolean }
function M.draw(bufnr, ov, opts)
  if not vim.api.nvim_buf_is_loaded(bufnr) then
    return
  end
  local len = vim.api.nvim_buf_line_count(bufnr)
  reconcile(bufnr, MARKS, marks_and_labels(ov, opts.virt_text, len))
  reconcile(bufnr, REGIONS, anchors(ov, len))
end

---Removes every sign, label and region anchor of the overlay from `bufnr`.
---@param bufnr integer
function M.clear(bufnr)
  if not vim.api.nvim_buf_is_loaded(bufnr) then
    return
  end
  vim.api.nvim_buf_clear_namespace(bufnr, MARKS, 0, -1)
  vim.api.nvim_buf_clear_namespace(bufnr, REGIONS, 0, -1)
end

---]p / [p (FR-011): moves `win`'s cursor to the first line of the `count`-th region (default 1) after
---(`dir` 1) or before (`dir` -1) the cursor's line, or of the farthest one when fewer lie that way.
---From inside a region, forward goes on to the next region and backward to the region's own first
---line. Returns the 1-based line moved to, or nil, leaving the cursor where it is, when no region lies
---that way.
---@param win integer
---@param dir 1|-1
---@param count integer?
---@return integer? line
function M.jump(win, dir, count)
  local bufnr = vim.api.nvim_win_get_buf(win)
  local row = vim.api.nvim_win_get_cursor(win)[1] - 1
  local ahead = {} -- distinct region rows that way, ascending (edits can pile anchors onto one row)
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(bufnr, REGIONS, 0, -1, {})) do
    if (m[2] - row) * dir > 0 and ahead[#ahead] ~= m[2] then
      ahead[#ahead + 1] = m[2]
    end
  end
  local n = math.min(count or 1, #ahead)
  if n == 0 then
    return nil
  end
  local line = (dir > 0 and ahead[n] or ahead[#ahead + 1 - n]) + 1
  vim.api.nvim_win_set_cursor(win, { line, 0 })
  return line
end

-- FR-003's colors: one hue per style (open blue, draft grey-blue, mine green), the draft dimmer than the
-- open PR, and nearby marks dimmed (the design's "┆ dimmed"). Insert marks share exact's colors.
---@type table<"exact"|"nearby", table<lookout.OverlayStyle, { fg: integer, ctermfg: integer }>>
local COLORS = {
  exact = {
    open = { fg = 0x61afef, ctermfg = 75 },
    draft = { fg = 0x4b6a85, ctermfg = 60 },
    mine = { fg = 0x98c379, ctermfg = 114 },
  },
  nearby = {
    open = { fg = 0x3d7099, ctermfg = 67 },
    draft = { fg = 0x36495a, ctermfg = 238 },
    mine = { fg = 0x5f7d4a, ctermfg = 65 },
  },
}

---Gives `name` the default definition `spec` unless it already reads non-empty. A group an earlier
---nvim_set_hl(0, name, {}) emptied ignores a default link (default attributes still apply), so an empty
---group is cleared first: `:highlight clear` lifts that pin and the default link takes.
---@param name string
---@param spec vim.api.keyset.highlight
local function define_default(name, spec)
  if vim.tbl_isempty(vim.api.nvim_get_hl(0, { name = name })) then
    vim.cmd.highlight({ "clear", name })
  end
  vim.api.nvim_set_hl(0, name, vim.tbl_extend("error", spec, { default = true }))
end

---Defines the nine lookout.OverlaySignHl groups and LookoutOverlayLabel as defaults: a group that reads
---empty is undefined and gets lookout's definition, while one the user or a colorscheme already defines
---keeps it. Idempotent, so it can run again after `:colorscheme` cleared the groups.
function M.define_highlights()
  for _, style in ipairs({ "open", "draft", "mine" }) do
    for kind, by_style in pairs(COLORS) do
      local color = by_style[style]
      define_default(overlay_core.sign_hl(kind, style), { fg = color.fg, ctermfg = color.ctermfg })
    end
    define_default(overlay_core.sign_hl("insert", style), { link = overlay_core.sign_hl("exact", style) })
  end
  define_default(LABEL_HL, { link = "Comment" })
end

return M
