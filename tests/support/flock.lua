-- The kernel's flock(2) on a file, the lock lookout's shell/store takes on `<review file>.lock` (AD-4), held as another
-- Neovim mid-save holds it: by a descriptor of its own, so the store's attempts find it busy, in this process too.
--
--   local flock = require("support.flock")
--   local release = flock.hold(file .. ".lock")   -- waits for it
--   release()                                     -- once; again does nothing
--   local got = flock.try(file .. ".lock")        -- its release, or nil while another holds it
--
-- A peer process loads it by path (acceptance/support/peer.lua): it requires nothing of the tests.

local ffi = require("ffi")
pcall(ffi.cdef, "int flock(int fd, int operation);") -- raises only when declared before (shell/store)
local LOCK_EX, LOCK_NB, LOCK_UN = 2, 4, 8

local M = {}

---@param path string
---@param operation integer
---@return fun()? release  nil when the lock was not had
local function lock(path, operation)
  local fd = assert(vim.uv.fs_open(path, "a", 420)) -- 0644
  if ffi.C.flock(fd, operation) ~= 0 then
    vim.uv.fs_close(fd)
    return nil
  end
  local held = true
  return function()
    if held then
      held = false
      ffi.C.flock(fd, LOCK_UN)
      vim.uv.fs_close(fd)
    end
  end
end

---Locks `path` if it is free, making the file; callable in a fast event, so its directory must exist.
---@param path string
---@return fun()? release
function M.try(path)
  return lock(path, LOCK_EX + LOCK_NB)
end

---Locks `path`, making it and its directory; blocks until it is free.
---@param path string
---@return fun() release
function M.hold(path)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local release = assert(lock(path, LOCK_EX), "flock failed on " .. path)
  return release -- alone: assert answers its message too
end

return M
