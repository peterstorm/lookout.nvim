-- The optional vim-fugitive bridge (AD-11, FR-154, OOS-009): detected, never required.
--
--   * Object buffers: a file at a commit is fugitive's buffer `fugitive://<common-dir>//<sha>/<path>`, so
--     :Gdiffsplit and :GBrowse work on it, loaded through safe_buf.load_named (modelines off while it
--     loads) and wiped once no window shows it. fugitive's own bufhidden=delete would only unload it:
--     the buffer and its name would survive, but the unload drops both protections (b:lookout_safe is
--     cleared and 'modeline' goes back to the user's value), so a later reload of that name would read
--     the object with the user's modelines. Callers open one only after Review's own read of the blob
--     through `objects:reads` answered (FR-074's one refetch ran first), so fugitive finds the object
--     locally.
--   * Blame: lookout's blame key in fugitive's `fugitiveblame` buffers hands the caller what the cursor
--     line names, read by core/history's pure parser (`parse_fugitive_blame_line`): its commit, with the
--     git directory fugitive blamed in (lookout.BlameDir: as fugitive names it, and its real path,
--     resolved here so core/history.foreign_blame compares plain strings), no commit yet, or the error of
--     a line the parser cannot read.
--
-- This module runs no git and starts no process: fugitive reads the object, Review read it first.

local paths = require("lookout.shell.paths")
local result = require("lookout.core.result")
local safe_buf = require("lookout.shell.safe_buf")

local M = {}

---An object Review's own read already answered: the commit, the path, and the git common directory
---(GitFacts.common_dir) fugitive reads it from.
---@class lookout.FugitiveObject
---@field common_dir string    absolute; open_object refuses any other as local_failed
---@field sha lookout.Sha
---@field path lookout.RepoPath

---@class lookout.FugitiveBlameHook
---@field lhs string|false                        config keys.blame_pr; false maps nothing
---@field parse fun(line: string): lookout.Result<lookout.FugitiveBlameLine>   core/history.parse_fugitive_blame_line
---@field on_pick fun(pick: lookout.FugitiveBlamePick)   called on the key press, before any work it starts

local GROUP = "lookout.fugitive_blame"
local BLAME_FILETYPE = "fugitiveblame"
local DESC = "lookout: the pull request of this blame line"

---True when fugitive itself is loaded: g:loaded_fugitive alone is also its documented way to disable it.
---@return boolean
function M.active()
  return vim.g.loaded_fugitive ~= nil and vim.fn.exists("*FugitiveFind") == 1
end

---@param detail string
---@return lookout.Err
local function failed(detail)
  return result.err({ kind = "local_failed", op = "fugitive.open_object", detail = detail })
end

---`common_dir` without its trailing slashes, or nil when what is left is no absolute path (empty,
---relative, or `/` alone): fugitive would read such a name against some other directory, or not at all.
---@param common_dir string
---@return string?
local function absolute_dir(common_dir)
  local dir = common_dir:gsub("/+$", "")
  if not paths.is_absolute(dir) then
    return nil
  end
  return dir
end

---fugitive's read-only buffer of `object`, loaded with modelines off, marked b:lookout_safe and wiped
---once no window shows it (bufhidden=wipe, in place of fugitive's delete); opening the same object again
---answers the same buffer while it lives. local_failed, leaving no buffer it added (a buffer that
---already held the name stays), when fugitive is not active, `common_dir` is no absolute path (refused
---before any name is built), or fugitive could not read the object (it leaves b:fugitive_type unset then).
---@param object lookout.FugitiveObject
---@return lookout.Result<integer>
function M.open_object(object)
  if not M.active() then
    return failed("vim-fugitive is not active")
  end
  local dir = absolute_dir(object.common_dir)
  if not dir then
    return failed(("common dir %q is not an absolute path"):format(object.common_dir))
  end
  local name = ("fugitive://%s//%s/%s"):format(dir, object.sha, object.path)
  local what = ("%s:%s"):format(object.sha, object.path)
  local added = vim.fn.bufexists(name) == 0
  local ok, loaded = pcall(safe_buf.load_named, name) -- a failed load leaves no buffer it added
  if not ok then
    return failed(("%s: %s"):format(what, tostring(loaded)))
  end
  if vim.b[loaded].fugitive_type ~= "blob" then
    if added then
      vim.api.nvim_buf_delete(loaded, { force = true })
    end
    return failed(what .. ": fugitive could not read it")
  end
  vim.bo[loaded].bufhidden = "wipe"
  return result.ok(loaded)
end

---The git directory fugitive blamed in for `bufnr`, as fugitive names it and as its real path (the name
---itself when it has none: fs_realpath failed), or nil when fugitive cannot say.
---@param bufnr integer
---@return lookout.BlameDir?
local function blame_dir(bufnr)
  if vim.fn.exists("*FugitiveGitDir") == 0 then
    return nil
  end
  local raw = vim.fn.FugitiveGitDir(bufnr)
  if raw == "" then
    return nil
  end
  return { raw = raw, real = vim.uv.fs_realpath(raw) or raw }
end

---@param hook lookout.FugitiveBlameHook
---@param bufnr integer
local function map_blame(hook, bufnr)
  vim.keymap.set("n", hook.lhs, function()
    local row = vim.api.nvim_win_get_cursor(0)[1]
    local line = vim.api.nvim_buf_get_lines(bufnr, row - 1, row, true)[1]
    local parsed = hook.parse(line)
    if not parsed.ok then
      hook.on_pick({ kind = "unreadable", error = parsed.error })
    elseif parsed.value.kind == "commit" then
      hook.on_pick({ kind = "commit", rev = parsed.value.rev, dir = blame_dir(bufnr) })
    else
      hook.on_pick(parsed.value)
    end
  end, { buffer = bufnr, nowait = true, silent = true, desc = DESC })
end

---Removes the blame hook: its autocmd, and its key from every buffer (found by its desc, so a user's
---own map of the same key stays). A no-op when none is attached.
function M.detach_blame()
  pcall(vim.api.nvim_del_augroup_by_name, GROUP)
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(bufnr, "n")) do
      if m.desc == DESC then
        vim.keymap.del("n", m.lhs, { buffer = bufnr })
      end
    end
  end
end

---Maps `hook.lhs` buffer-locally in every fugitiveblame buffer, those open now and those fugitive makes
---later, replacing any hook attached before (idempotent: setup may run again). Adds no global key.
---@param hook lookout.FugitiveBlameHook
function M.attach_blame(hook)
  M.detach_blame()
  if hook.lhs == false then
    return
  end
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) and vim.bo[bufnr].filetype == BLAME_FILETYPE then
      map_blame(hook, bufnr)
    end
  end
  vim.api.nvim_create_autocmd("FileType", {
    group = vim.api.nvim_create_augroup(GROUP, { clear = true }),
    pattern = BLAME_FILETYPE,
    callback = function(ev)
      map_blame(hook, ev.buf)
    end,
  })
end

return M
