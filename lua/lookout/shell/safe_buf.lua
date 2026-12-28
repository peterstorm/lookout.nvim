-- The single way lookout puts text in buffers it creates (AD-8); owner of the safe-display rule
-- (tests/matrix/safe_display_spec.lua). Every buffer create or load_named makes has modelines off and
-- b:lookout_safe = true, and every line, virt-text chunk and virtual line passes core/text.sanitize,
-- which strips control characters but \t. It is the only module that creates buffers or writes their
-- text; views draw extmarks themselves, with `virt_text = safe_buf.chunks(...)` and
-- `virt_lines = safe_buf.virt_lines(...)`. Real files in private worktrees, which load_file loads, are
-- not lookout's buffers: they follow the user's 'modeline' and take no lines from set_lines.

local paths = require("lookout.shell.paths")
local text = require("lookout.core.text")

local M = {}

---scratch: a `nofile` buffer; acwrite: one whose `:w` runs the view's BufWriteCmd (composer, reply area).
---@alias lookout.SafeBufKind "scratch" | "acwrite"

---A virt-text chunk: its text and an optional highlight group (or a stack of them).
---@alias lookout.VirtChunk { [1]: string, [2]: (string|string[])? }

---@class lookout.SafeBufOpts
---@field kind lookout.SafeBufKind
---@field name string?                         a name no other buffer holds, e.g. "lookout://thread/12"
---@field filetype string?                     set last, so FileType handlers already see the safe options
---@field float vim.api.keyset.win_config?     opens the buffer in a float with this config
---@field enter boolean?                       whether the float takes the cursor (default true)

---@class lookout.SafeBuf
---@field bufnr integer
---@field win integer?   the float, when one was asked for

---@type table<lookout.SafeBufKind, string>
local BUFTYPE = { scratch = "nofile", acwrite = "acwrite" }

---@param chunk lookout.VirtChunk
---@return lookout.VirtChunk
local function clean_chunk(chunk)
  return { text.sanitize(chunk[1]), chunk[2] }
end

---@param bufnr integer
local function mark_safe(bufnr)
  vim.bo[bufnr].modeline = false
  vim.b[bufnr].lookout_safe = true
end

---Deletes `bufnr` and re-raises `err`: a buffer whose setup failed must not linger, hidden and never
---wiped (bufhidden=wipe fires only when a window stops showing it).
---@param bufnr integer
---@param err any
local function discard(bufnr, err)
  if vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_buf_delete(bufnr, { force = true })
  end
  error(err, 0)
end

---@param bufnr integer
---@param buftype string
---@param opts lookout.SafeBufOpts
---@return integer? win
local function set_up(bufnr, buftype, opts)
  mark_safe(bufnr)
  local bo = vim.bo[bufnr]
  bo.buftype = buftype
  bo.bufhidden = "wipe"
  bo.swapfile = false
  if opts.name then
    vim.api.nvim_buf_set_name(bufnr, opts.name)
  end
  if opts.filetype then
    bo.filetype = opts.filetype
  end
  if opts.float then
    return vim.api.nvim_open_win(bufnr, opts.enter ~= false, opts.float)
  end
end

---A new unlisted buffer, safe before anything can see it: modelines off, no swapfile, wiped when no
---window shows it, b:lookout_safe = true. Raises on an unknown kind or a taken name, leaving no buffer.
---@param opts lookout.SafeBufOpts
---@return lookout.SafeBuf
function M.create(opts)
  local buftype = BUFTYPE[opts.kind]
  if not buftype then
    error(("safe_buf.create: unknown kind %q (scratch or acwrite)"):format(tostring(opts.kind)), 2)
  end
  local bufnr = vim.api.nvim_create_buf(false, true)
  local ok, win = pcall(set_up, bufnr, buftype, opts)
  if not ok then
    discard(bufnr, win)
  end
  return { bufnr = bufnr, win = win }
end

---Adds the buffer named `name` and runs `load` on it. Raises `load`'s error after deleting the buffer
---when this call added it; a buffer that existed before the call stays.
---@param name string
---@param load fun(bufnr: integer)
---@return integer bufnr
local function add_and_load(name, load)
  local added = vim.fn.bufexists(name) == 0
  local bufnr = vim.fn.bufadd(name)
  local ok, err = pcall(load, bufnr)
  if not ok then
    if added then
      discard(bufnr, err)
    end
    error(err, 0)
  end
  return bufnr
end

---`bufload` with the global 'modeline' off for the load and restored after: Neovim applies modelines
---while loading, before any buffer-local setting could stop it.
---@param bufnr integer
local function load_without_modelines(bufnr)
  local saved = vim.go.modeline
  vim.go.modeline = false
  local ok, err = pcall(vim.fn.bufload, bufnr)
  vim.go.modeline = saved
  if not ok then
    error(err, 0)
  end
end

---Loads the buffer named `name` (a `fugitive://` object) with modelines off: the global 'modeline' is off
---for the load and restored after, and the buffer keeps them off locally. Returns its number; raises the
---load's error, leaving no buffer it added and a buffer that existed before the call in place, unmarked.
---@param name string
---@return integer bufnr
function M.load_named(name)
  local bufnr = add_and_load(name, load_without_modelines)
  mark_safe(bufnr)
  return bufnr
end

---Loads the real file at `abs` (a worktree file) into a listed buffer without showing it, as `:edit`
---would without a window. The buffer is the user's, not lookout's: the user's 'modeline' applies and it
---gets no b:lookout_safe, so set_lines refuses it. A buffer already loaded for the path is returned
---untouched, unsaved edits included, even when its file is gone from disk; one that exists unloaded is
---loaded and listed. Raises, adding and loading nothing, on a relative path or one that is not a readable
---file (missing, unreadable, a directory): `bufload` would quietly give such a path an empty buffer.
---Raises the load's error, leaving no buffer it added and a buffer that existed before the call in place.
---@param abs string
---@return integer bufnr
function M.load_file(abs)
  if not paths.is_absolute(abs) then
    error(("safe_buf.load_file: %q is not an absolute path"):format(abs), 2)
  end
  local existing = vim.fn.bufexists(abs) == 1 and vim.fn.bufadd(abs) or nil
  if existing and vim.api.nvim_buf_is_loaded(existing) then
    return existing
  end
  if vim.fn.filereadable(abs) == 0 then
    error(("safe_buf.load_file: %q is not a readable file"):format(abs), 2)
  end
  return add_and_load(abs, function(bufnr)
    vim.fn.bufload(bufnr)
    vim.bo[bufnr].buflisted = true
  end)
end

---Raises unless `bufnr` is a live buffer that create or load_named marked b:lookout_safe.
---@param bufnr integer
local function require_safe(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    error(("safe_buf.set_lines: buffer %d does not exist (a stale handle)"):format(bufnr), 3)
  end
  if vim.b[bufnr].lookout_safe ~= true then
    error(("safe_buf.set_lines: buffer %d has no b:lookout_safe; only buffers create or load_named made take lines"):format(bufnr), 3)
  end
end

---The cells `s` takes in the current buffer once shown, its control characters stripped: strdisplaywidth raises
---E976 on a NUL. A tab takes the current buffer's 'tabstop'.
---@param s string
---@return integer
function M.width(s)
  return vim.fn.strdisplaywidth(text.sanitize(s))
end

---The width of the widest of `lines`; 0 for none.
---@param lines string[]
---@return integer
function M.widest(lines)
  local widest = 0
  for _, l in ipairs(lines) do
    widest = math.max(widest, M.width(l))
  end
  return widest
end

---`nvim_buf_set_lines` (strict indexing) with every line sanitized; a line break inside an item becomes
---a space. Writes into a buffer the view made read-only and leaves it read-only. Raises, writing nothing,
---on a stale handle or a buffer without b:lookout_safe: a buffer lookout did not make keeps its modelines.
---@param bufnr integer
---@param first integer
---@param last integer
---@param lines string[]
function M.set_lines(bufnr, first, last, lines)
  require_safe(bufnr)
  local clean = vim.tbl_map(text.sanitize, lines)
  local bo = vim.bo[bufnr]
  local read_only = not bo.modifiable
  bo.modifiable = true
  local ok, err = pcall(vim.api.nvim_buf_set_lines, bufnr, first, last, true, clean)
  if read_only then
    bo.modifiable = false
  end
  if not ok then
    error(err, 0)
  end
end

---Virt-text chunks with their text sanitized and their highlights kept (new tables).
---@param parts lookout.VirtChunk[]
---@return lookout.VirtChunk[]
function M.chunks(parts)
  return vim.tbl_map(clean_chunk, parts)
end

---Virtual lines for an extmark's `virt_lines`, sanitized: a string becomes one chunk in `hl`, a chunk
---list keeps its own highlights.
---@param lines (string|lookout.VirtChunk[])[]
---@param hl (string|string[])?
---@return lookout.VirtChunk[][]
function M.virt_lines(lines, hl)
  return vim.tbl_map(function(line)
    if type(line) == "string" then
      return { clean_chunk({ line, hl }) }
    end
    return M.chunks(line)
  end, lines)
end

return M
