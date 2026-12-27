-- shell/files: a working tree file's bytes as they are on disk, NUL bytes included; a file that cannot be
-- read is one local_failed naming it. The answer comes after read returned, outside a fast event.

local files = require("lookout.shell.files")
local result = require("lookout.core.result")

---@param abs string
---@return lookout.Result<string>
local function read(abs)
  local got, fast
  files.read(abs, function(r)
    assert(got == nil, "answered twice")
    got, fast = r, vim.in_fast_event()
  end)
  eq(nil, got, "not before read returned")
  vim.wait(2000, function()
    return got ~= nil
  end, 5)
  eq(false, fast)
  return assert(got, "read never answered")
end

describe("files.read", function()
  it("answers the file's bytes, NUL and CR included, and an empty file's none", function()
    for _, bytes in ipairs({ "\137PNG\r\n\26\n\0\0\1\255", "" }) do
      local abs = vim.fn.tempname()
      local f = assert(io.open(abs, "wb"))
      f:write(bytes)
      f:close()
      eq({ ok = true, value = bytes }, read(abs))
      os.remove(abs)
    end
  end)

  it("a file that is gone, or a directory, is one local_failed naming the path", function()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir)
    for _, abs in ipairs({ dir .. "/gone.png", dir }) do
      local r = read(abs)
      eq(false, r.ok)
      eq({ "local_failed", "files.read" }, { r.error.kind, r.error.op })
      truthy(r.error.detail:find(abs, 1, true), r.error.detail)
      eq(nil, result.describe(r.error):find("\n", 1, true))
    end
    vim.fn.delete(dir, "d")
  end)
end)
