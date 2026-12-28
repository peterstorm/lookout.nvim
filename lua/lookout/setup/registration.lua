-- setup/registration: a wiring module registers with setup while it attaches, once per name, and never after
-- (init.lua's own part). `new` makes one setup's: `during_attach` turns a function into such a registration, `seal`
-- ends them. A registration that is refused raises at the line of the wiring module that made it.

local M = {}

---Why a second registration of `key` is refused: two wiring modules claiming one name is a wiring defect.
---@param what string
---@param key string
---@return string
function M.twice(what, key)
  return ("lookout: %s %q registered twice"):format(what, key)
end

---Registers `value` as `registered[key]`, or answers why it cannot (see twice): the first claim stays.
---@param registered table<string, any>
---@param what string
---@param key string
---@param value any
---@return string?
function M.claim(registered, what, key, value)
  if registered[key] ~= nil then
    return M.twice(what, key)
  end
  registered[key] = value
end

---@class lookout.setup.Registration
---@field during_attach fun(register: fun(...: any): string?): fun(...: any)
---@field seal fun()   every attach returned

---@return lookout.setup.Registration
function M.new()
  local attaching = true
  return {
    ---`register` as a registration: it answers why it refuses (nil: registered). The refusal is raised at
    ---the line of the wiring module that registered, as is any registration once attach ended: a handler
    ---registered later would never be dispatched in order.
    during_attach = function(register)
      return function(...)
        if not attaching then
          error("lookout: a wiring module registers during attach only", 2)
        end
        local refused = register(...)
        if refused then
          error(refused, 2)
        end
      end
    end,
    seal = function()
      attaching = false
    end,
  }
end

return M
