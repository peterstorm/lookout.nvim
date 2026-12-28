-- lookout's modules as a new Neovim session loads them.
--
--   local fresh = require("support.fresh")
--   local notify = fresh.module("lookout.shell.notify")   -- nothing seen yet
--   fresh.lookout()                                        -- every module unloaded

local M = {}

---`name` loaded anew; what was loaded before stays with those who hold it.
---@param name string
---@return any
function M.module(name)
  package.loaded[name] = nil
  return require(name)
end

---Unloads every lookout module, so what is required next loads as in a new session.
function M.lookout()
  for name in pairs(package.loaded) do
    if name == "lookout" or vim.startswith(name, "lookout.") then
      package.loaded[name] = nil
    end
  end
end

return M
