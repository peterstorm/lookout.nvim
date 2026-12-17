-- shell/optional_plugin: the one place lookout detects an optional plugin (AD-11, ADR-0011). Each
-- plugin is detected at every use, never required while a module loads, so a lazily loaded plugin is used
-- as soon as it loads (tests/architecture/dependency_spec.lua holds that, and that this is the only shell
-- module requiring a computed name).
--
--   load(name)             requires `name` and answers what that gave: loaded (with the module), absent
--                          (`name` itself is not installed), or broken (installed, but raising while it
--                          loads, with the error; a module it requires being missing is broken too).
--   new(name, notify, without)
--                          one port's use of the plugin: `use(answer, with, fallback)` answers through
--                          the plugin when it loads and `with` does not raise, else through `fallback`.
--                          A broken load or a raising `with` is told through `notify` at WARN, once per
--                          port, as "lookout: <name> failed to load, <without>: <error>" (or "failed,"
--                          for a raise after it loaded), the error on one line without control characters.
--                          `answer` is called at most once per use: when `with` answered before it raised,
--                          that answer stands and `fallback` is not run; otherwise any answer `with` still
--                          gives after raising is dropped, so `fallback`'s is the only one.

local text = require("lookout.core.text")

local M = {}

---What requiring an optional plugin gave.
---@alias lookout.PluginLoad
---| { kind: "loaded", module: any }
---| { kind: "absent" }                  -- the plugin is not installed
---| { kind: "broken", error: string }   -- installed, but raising while it loads

---@param name string  the plugin's module, e.g. "telescope"
---@return lookout.PluginLoad
function M.load(name)
  local ok, loaded = pcall(require, name)
  if ok then
    return { kind = "loaded", module = loaded }
  end
  local msg = tostring(loaded)
  -- only the plugin itself missing is absent; a module it requires being missing is a broken install
  if vim.startswith(msg, ("module '%s' not found"):format(name)) then
    return { kind = "absent" }
  end
  return { kind = "broken", error = msg }
end

---One port's use of an optional plugin.
---@class lookout.OptionalPlugin
---@field use fun(answer: fun(value: any), with: fun(plugin: any, answer: fun(value: any)), fallback: fun(answer: fun(value: any)))

---@param name string               the plugin's module, e.g. "telescope"
---@param notify lookout.NotifyFn
---@param without string            how the port goes on without it, e.g. "picking with vim.ui.select"
---@return lookout.OptionalPlugin
function M.new(name, notify, without)
  local reported = false

  ---@param how string   "failed to load" or "failed"
  ---@param err string
  local function report(how, err)
    if not reported then
      reported = true
      local line = text.single_line(text.sanitize(err))
      notify(("lookout: %s %s, %s: %s"):format(name, how, without, line), vim.log.levels.WARN)
    end
  end

  ---Answers through the plugin when it loads and `with` does not raise; else through `fallback`, after
  ---telling a broken plugin once.
  ---@param answer fun(value: any)
  ---@param with fun(plugin: any, answer: fun(value: any))
  ---@param fallback fun(answer: fun(value: any))
  local function use(answer, with, fallback)
    local loaded = M.load(name)
    if loaded.kind == "loaded" then
      local live, answered = true, false
      local ok, err = pcall(with, loaded.module, function(value)
        if live then
          answered = true
          answer(value)
        end
      end)
      if ok then
        return
      end
      live = false
      report("failed", tostring(err))
      if answered then
        return -- `with` answered before it raised: that answer stands, and `fallback` would be a second
      end
    elseif loaded.kind == "broken" then
      report("failed to load", loaded.error)
    end
    fallback(answer)
  end

  return { use = use }
end

return M
