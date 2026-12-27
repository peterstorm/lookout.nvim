-- Buffers as data: a BufferSnapshot of a loaded buffer (its lines with unsaved edits, its changedtick,
-- its repository-relative path) and the per-buffer edit debounce (config.debounce_ms, 150 ms by
-- default) behind the debounced TextChanged/TextChangedI slot; and whether a directory has unsaved edits. Draws
-- nothing.
-- Types: lookout.BufferSnapshot (types/overlay.lua, CT-2).

local text = require("lookout.core.text")

local M = {}

-- Pure: the repository-relative path ------------------------------------------------------------------

---True when `segment` cannot be part of a RepoPath: empty, `.`/`..`, or starting with `-`.
---@param segment string
---@return boolean
local function bad_segment(segment)
  return segment == "" or segment == "." or segment == ".." or segment:sub(1, 1) == "-"
end

---`abs` relative to `root` as a RepoPath, or nil when it is not a file of that repository: outside the
---root, the root itself, inside `.git`, or a name no RepoPath can hold (a control character, a segment
---starting with `-`). Both arguments are normalized absolute paths with symlinks resolved.
---@param root string
---@param abs string
---@return lookout.RepoPath?
local function repo_relative(root, abs)
  local prefix = root:sub(-1) == "/" and root or (root .. "/")
  if abs:sub(1, #prefix) ~= prefix then
    return nil
  end
  local rel = abs:sub(#prefix + 1)
  if rel == "" or text.sanitize(rel) ~= rel then
    return nil
  end
  local segments = vim.split(rel, "/", { plain = true })
  if segments[1] == ".git" then
    return nil
  end
  for _, segment in ipairs(segments) do
    if bad_segment(segment) then
      return nil
    end
  end
  return rel
end

-- Shell: buffers and the file system ---------------------------------------------------------------------

---`p` with symlinks resolved, also when it (or its parents) does not exist yet: the deepest existing
---ancestor is resolved and the rest appended.
---@param p string normalized absolute path
---@return string
local function resolve(p)
  local real = vim.uv.fs_realpath(p)
  if real then
    return real
  end
  local parent = vim.fs.dirname(p)
  if parent == p then
    return p
  end
  local base = resolve(parent)
  return (base == "/" and "" or base) .. "/" .. vim.fs.basename(p)
end

---The absolute path of a buffer's file, symlinks resolved, or nil for a buffer that is not a file on disk
---(unnamed, special `buftype`, a `scheme://` name such as fugitive's).
---@param bufnr integer
---@return string?
local function file_of(bufnr)
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" or vim.bo[bufnr].buftype ~= "" or name:match("^%a[%w+.-]*://") then
    return nil
  end
  return resolve(vim.fs.normalize(name))
end

---The repository-relative path of a buffer's file, or nil for a buffer that is not a file on disk or not in the
---repository.
---@param root string
---@param bufnr integer
---@return lookout.RepoPath?
local function buf_path(root, bufnr)
  local file = file_of(bufnr)
  return file and repo_relative(resolve(vim.fs.normalize(root)), file)
end

---Whether a loaded buffer holds unsaved edits of a file under `dir`, one not on disk yet included.
---@param dir string absolute; a trailing slash or symlink is fine
---@return boolean
function M.unsaved_under(dir)
  local prefix = resolve(vim.fs.normalize(dir)) .. "/"
  return vim.iter(vim.api.nvim_list_bufs()):any(function(bufnr)
    if not (vim.api.nvim_buf_is_loaded(bufnr) and vim.bo[bufnr].modified) then
      return false
    end
    local file = file_of(bufnr)
    return file ~= nil and vim.startswith(file, prefix)
  end)
end

---A snapshot of a loaded buffer; nil when the buffer is wiped or not loaded.
---@param root string the repository's work tree (absolute; a trailing slash or symlink is fine)
---@param bufnr integer
---@return lookout.BufferSnapshot?
function M.snapshot(root, bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_buf_is_loaded(bufnr) then
    return nil
  end
  return {
    bufnr = bufnr,
    path = buf_path(root, bufnr),
    lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false),
    changedtick = vim.api.nvim_buf_get_changedtick(bufnr),
  }
end

---Per-buffer debounce: `touch` (re)starts a buffer's quiet period; `fire(bufnr)` runs once it passes
---without another touch, on the main loop (not in fast-event context), and never for a wiped buffer.
---@class lookout.Debounce
---@field touch fun(self: lookout.Debounce, bufnr: integer)
---@field cancel fun(self: lookout.Debounce, bufnr: integer)   drops the buffer's pending firing
---@field cancel_all fun(self: lookout.Debounce)               drops every pending firing

---@param ms integer the quiet period
---@param fire fun(bufnr: integer)
---@return lookout.Debounce
function M.debounce(ms, fire)
  local pending = {} ---@type table<integer, uv.uv_timer_t>

  local function cancel(bufnr)
    local timer = pending[bufnr]
    if timer then
      pending[bufnr] = nil
      timer:stop()
      timer:close()
    end
  end

  return {
    touch = function(_, bufnr)
      cancel(bufnr)
      local timer = assert(vim.uv.new_timer())
      pending[bufnr] = timer
      -- libuv counts from its cached loop time, stale by however long this loop iteration has run so
      -- far; without the refresh a slow handler before this touch shortens the quiet period.
      vim.uv.update_time()
      timer:start(
        ms,
        0,
        vim.schedule_wrap(function()
          -- A touch or cancel between expiry and this scheduled run replaced or dropped the timer.
          if pending[bufnr] ~= timer then
            return
          end
          cancel(bufnr)
          if vim.api.nvim_buf_is_valid(bufnr) then
            fire(bufnr)
          end
        end)
      )
    end,
    cancel = function(_, bufnr)
      cancel(bufnr)
    end,
    cancel_all = function()
      for bufnr in pairs(pending) do
        cancel(bufnr)
      end
    end,
  }
end

return M
