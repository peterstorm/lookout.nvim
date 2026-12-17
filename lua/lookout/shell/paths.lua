-- shell/paths: the file-system path questions lookout asks, answered the same on every supported Neovim
-- (NFR-024: 0.10 and later). vim.fs.abspath, vim.fs.relpath and isabsolutepath() arrived in 0.11; these
-- mirror their Unix behaviour (Windows is out of scope, OOS-011) with what 0.10 has, so no caller
-- branches on the version. Shell, not core: a relative path is resolved against the process's working
-- directory (vim.uv.cwd), and `~` against the user's home (vim.uv.os_homedir).
--
--   is_absolute(path)       isabsolutepath(): the path starts with `/` or `~`.
--   absolute(path)          vim.fs.normalize(vim.fs.abspath(path)): `~` expanded, a relative path joined
--                           to the working directory, then normalized.
--   within(base, target)    vim.fs.relpath(base, target) ~= nil: `target` is `base` or below it, both
--                           made absolute first; a sibling sharing a prefix (`/a/.gitx` of `/a/.git`) is not.

local M = {}

---Whether `path` is absolute as isabsolutepath() says on Unix: it starts with `/` or `~`.
---@param path string
---@return boolean
function M.is_absolute(path)
  return path:match("^[/~]") ~= nil
end

---`path` with a leading `~` replaced by the user's home directory (no trailing `/`), as vim.fs does.
---@param path string
---@return string
local function expand_home(path)
  if path:sub(1, 1) ~= "~" then
    return path
  end
  local home = vim.uv.os_homedir() or "~"
  if home:sub(-1) == "/" then
    home = home:sub(1, -2)
  end
  return home .. path:sub(2)
end

---vim.fs.abspath on Unix: `~` expanded; a path not starting with `/` joined to the working directory.
---@param path string
---@return string
local function abspath(path)
  path = expand_home(path)
  if vim.startswith(path, "/") then
    return path
  end
  local cwd = assert(vim.uv.cwd(), "shell/paths: no working directory")
  if path == "." then
    return cwd
  end
  local joined = (cwd .. "/" .. path):gsub("//+", "/")
  return joined
end

---`path` made absolute and normalized: vim.fs.normalize(vim.fs.abspath(path)).
---@param path string
---@return string
function M.absolute(path)
  return vim.fs.normalize(abspath(path))
end

---Whether `target` is `base` or a path below it, both made absolute (vim.fs.relpath answering non-nil).
---@param base string
---@param target string
---@return boolean
function M.within(base, target)
  local b, t = M.absolute(base), M.absolute(target)
  if b == t then
    return true
  end
  local prefix = b ~= "/" and (b .. "/") or b
  return vim.startswith(t, prefix)
end

return M
