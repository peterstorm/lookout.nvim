-- shell/files: a working tree file's bytes, read on a worker thread so a large one blocks nothing. What a
-- buffer cannot say: a binary file's content (its lines are not it), for the blob a branch review marks it
-- viewed at.
--
--   read(abs, cb)   the bytes; local_failed{op = "files.read"} naming the path when it cannot be read. cb
--                   runs once, outside a fast event, after read returned.

local result = require("lookout.core.result")

local M = {}

---Runs on the worker thread, which shares nothing with this one: arguments and answers are plain values.
---@param abs string
---@return string? bytes
---@return string? why   set when bytes is nil
local function read_whole(abs)
  local file, why = io.open(abs, "rb")
  if not file then
    return nil, why
  end
  local bytes, read_why = file:read("*a")
  file:close()
  return bytes, read_why
end

---@param abs string
---@param cb lookout.Callback<string>
function M.read(abs, cb)
  local work = vim.uv.new_work(
    read_whole,
    vim.schedule_wrap(function(bytes, why)
      if bytes then
        return cb(result.ok(bytes))
      end
      cb(result.err({ kind = "local_failed", op = "files.read", detail = ("%s: %s"):format(abs, why or "cannot be read") }))
    end)
  )
  work:queue(abs)
end

return M
