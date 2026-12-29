-- wiring/shared: shell helpers more than one wiring module needs, each written once here so the copies
-- cannot drift apart. Not a wiring module: init.lua never attaches it.
--
--   random_id()          a fresh id of 96 random bits in 24 hex characters. The review document's
--                        revision ids (wiring/review) and the draft and note ids (wiring/comments) are
--                        this one shape.
--   line_log(log)        a Session's LogPort as the plain function async.effect takes: the LogPort is a callable
--                        table.
--   global_keys(prefix)  the global normal-mode keys a wiring module owns, told apart by a desc starting
--                        with `prefix`: `map` maps one (a key set to false is not mapped), and
--                        `unmap_earlier` deletes every one an earlier attach mapped (setup with another
--                        config attaches the module again).

local M = {}

---@return string
function M.random_id()
  return (vim.uv.random(12):gsub(".", function(c)
    return ("%02x"):format(c:byte())
  end))
end

---@param log lookout.LogPort
---@return fun(line: string)
function M.line_log(log)
  return function(line)
    log(line)
  end
end

---The global normal-mode keys a wiring module owns (see the header).
---@class lookout.wiring.GlobalKeys
---@field map fun(lhs: lookout.Lhs, fn: fun(), what: string)   desc = prefix .. what
---@field unmap_earlier fun()

---@param prefix string  every desc this module's keys carry starts with it
---@return lookout.wiring.GlobalKeys
function M.global_keys(prefix)
  return {
    map = function(lhs, fn, what)
      if lhs then
        vim.keymap.set("n", lhs, fn, { desc = prefix .. what })
      end
    end,
    unmap_earlier = function()
      for _, m in ipairs(vim.api.nvim_get_keymap("n")) do
        if type(m.desc) == "string" and vim.startswith(m.desc, prefix) then
          vim.keymap.del("n", m.lhs)
        end
      end
    end,
  }
end

return M
