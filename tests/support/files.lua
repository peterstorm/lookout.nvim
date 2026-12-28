-- Whole files, for specs: read as bytes, written as bytes. (tests/support/gh.lua keeps its own reader and writer: the
-- stand-in gh loads it by path, with nothing on package.path.)
--
--   local files = require("support.files")
--   files.write(common .. "/lookout/reviews/x.json", "not json\n")   -- its directory is made
--   eq("not json\n", files.read(path)); eq(nil, files.read(path .. ".tmp"))

local M = {}

---`path`'s bytes, or nil when it cannot be opened.
---@param path string
---@return string?
function M.read(path)
  local fd = io.open(path, "rb")
  if not fd then
    return nil
  end
  local bytes = fd:read("*a")
  fd:close()
  return bytes
end

---Replaces `path`'s content, making its directory; raises when it cannot be written.
---@param path string
---@param bytes string
function M.write(path, bytes)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local fd = assert(io.open(path, "wb"), "cannot write " .. path)
  assert(fd:write(bytes))
  assert(fd:close())
end

---Writes an executable: a stand-in for a program lookout or git runs.
---@param path string
---@param text string
function M.script(path, text)
  M.write(path, text)
  assert(vim.uv.fs_chmod(path, tonumber("755", 8)))
end

---A fresh directory's resolved path: git answers resolved ones (macOS's temp dir is a symlink).
---@return string
function M.tmpdir()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  return assert(vim.uv.fs_realpath(dir))
end

return M
