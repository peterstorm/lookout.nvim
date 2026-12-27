-- Read-only object buffers (AD-11, FR-034, FR-154): a file as it is at a commit, shown in the review
-- tab's pane. With fugitive loaded it is fugitive's buffer `fugitive://<common-dir>//<sha>/<path>`, so
-- :Gdiffsplit and :GBrowse work on it, opened by shell/fugitive.open_object (modelines off while it
-- loads, the blob checked); without fugitive it is lookout's own `lookout://<repo-key>/<sha>/<path>`,
-- filled through safe_buf with the lines Review read. Either way it is read-only, b:lookout_safe, and
-- wiped once no window shows it, so no buffer lookout marked outlives its protection (a reopen loads
-- it afresh, marked again). A file the head deleted is no object, so fugitive has nothing to read: it is an
-- empty buffer of lookout's own whether fugitive is loaded or not, `lookout://<repo-key>/deleted/<sha>/<path>`,
-- a name no object has.
-- Callers open one only after Review's own read of the blob through `objects:reads` answered (FR-074's
-- one refetch ran first), so fugitive finds the object; this module runs no git and starts no process.

local fugitive = require("lookout.shell.fugitive")
local result = require("lookout.core.result")
local safe_buf = require("lookout.shell.safe_buf")

local M = {}

---One object to show: what Review read, and where its buffer name comes from.
---@class lookout.ObjectBufSpec
---@field repo_key string            core/repo.repo_key of the session's repository
---@field common_dir string          the git common directory (GitFacts.common_dir), fugitive's object root
---@field sha lookout.Sha            the commit
---@field path lookout.RepoPath
---@field lines string[]             the blob's lines as Review read them (lookout's own buffer only)
---@field deleted boolean?           the head lacks the file: `lines` is empty

---The commit and path an object buffer shows.
---@class lookout.ObjectRef
---@field sha lookout.Sha
---@field path lookout.RepoPath

---The buffer whose name is exactly `name`, if any.
---@param name string
---@return integer?
local function named(name)
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(bufnr) == name then
      return bufnr
    end
  end
  return nil
end

---fugitive's buffer of the object, read by fugitive. Raises fugitive's local_failed line, leaving no
---buffer it added, when fugitive could not read the object.
---@param spec lookout.ObjectBufSpec
---@return integer
local function fugitive_buffer(spec)
  local opened = fugitive.open_object({ common_dir = spec.common_dir, sha = spec.sha, path = spec.path })
  if not opened.ok then
    error(result.describe(opened.error), 0)
  end
  return opened.value
end

---lookout's own buffer of the object, or of a deleted file, filled with the lines Review read. Neither changes, so a
---buffer already showing it is the answer. Raises, naming the buffer, when one lookout did not make
---(no b:lookout_safe, e.g. a user's `:edit lookout://…`) holds the name: it is left as it was.
---@param spec lookout.ObjectBufSpec
---@return integer
local function own_buffer(spec)
  local name = ("lookout://%s/%s%s/%s"):format(spec.repo_key, spec.deleted and "deleted/" or "", spec.sha, spec.path)
  local existing = named(name)
  if existing then
    if not vim.b[existing].lookout_safe then
      error(("lookout: buffer %d already holds %s and is not lookout's; wipe it to show the object"):format(existing, name), 0)
    end
    return existing
  end
  local filetype = vim.filetype.match({ filename = spec.path, contents = spec.lines })
  local bufnr = safe_buf.create({ kind = "scratch", name = name, filetype = filetype }).bufnr
  safe_buf.set_lines(bufnr, 0, -1, spec.lines)
  vim.bo[bufnr].modified = false
  return bufnr
end

---The read-only buffer of `spec`'s object (fugitive's when fugitive is loaded and the head has the file, else
---lookout's own),
---marked b:lookout_safe with modelines off, wiped once no window shows it, not shown in any window yet.
---Opening the same object again answers the same buffer while it lives. Raises when fugitive fails to
---read the object.
---@param spec lookout.ObjectBufSpec
---@return integer bufnr
function M.open(spec)
  local bufnr = fugitive.active() and not spec.deleted and fugitive_buffer(spec) or own_buffer(spec)
  vim.bo[bufnr].modifiable = false
  vim.b[bufnr].lookout_object = { sha = spec.sha, path = spec.path }
  return bufnr
end

---The commit and path `bufnr` shows when it is an object buffer, else nil.
---@param bufnr integer
---@return lookout.ObjectRef?
function M.object_of(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end
  return vim.b[bufnr].lookout_object
end

return M
