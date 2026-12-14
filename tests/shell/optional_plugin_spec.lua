-- shell/optional_plugin: the one optional-plugin detection (AD-11, ADR-0011). `load(name)` answers
-- loaded, absent or broken from requiring the plugin at the call; `new(name, notify, without).use(answer,
-- with, fallback)` answers through the plugin when it loads and `with` does not raise, else through
-- `fallback`, telling a broken plugin once per port and dropping a raised `with`'s late answers. Plugins
-- are stand-ins in package.preload, so no case needs tests/deps.

require("support.world")

local NAME = "lookout_test_plugin"

---@return table
local function optional_plugin()
  return require("lookout.shell.optional_plugin")
end

---Runs `body` with `loaders` in package.preload, each module unloaded first; afterwards, failed or not,
---puts the previous loaders back and unloads the modules again.
---@param loaders table<string, function>
---@param body fun()
local function with_preload(loaders, body)
  local saved = {}
  for name, loader in pairs(loaders) do
    saved[name] = package.preload[name]
    package.preload[name] = loader
    package.loaded[name] = nil
  end
  local ok, e = xpcall(body, debug.traceback)
  for name in pairs(loaders) do
    package.preload[name] = saved[name]
    package.loaded[name] = nil
  end
  if not ok then
    error(e, 0)
  end
end

---A port over NAME whose notes are recorded.
---@return lookout.OptionalPlugin port
---@return { msg: string, level: integer }[] notes
local function port()
  local notes = {}
  local p = optional_plugin().new(NAME, function(msg, level)
    notes[#notes + 1] = { msg = msg, level = level }
  end, "going on without it")
  return p, notes
end

---Every answer `use` gives, and which backend gave it.
---@return { answers: any[], answer: fun(v: any) }
local function recorder()
  local r = { answers = {} }
  r.answer = function(v)
    r.answers[#r.answers + 1] = v
  end
  return r
end

local function by_fallback(answer)
  answer("fallback")
end

describe("optional_plugin.load", function()
  it("answers loaded with the module when it loads", function()
    local module = { name = "the plugin" }
    with_preload({
      [NAME] = function()
        return module
      end,
    }, function()
      local loaded = optional_plugin().load(NAME)
      eq("loaded", loaded.kind)
      truthy(loaded.module == module, "the module itself")
    end)
  end)

  it("answers absent when the plugin itself is not installed", function()
    eq({ kind = "absent" }, optional_plugin().load(NAME))
  end)

  it("answers broken with the error when the plugin raises while it loads", function()
    with_preload({
      [NAME] = function()
        error("bad user config", 0)
      end,
    }, function()
      eq({ kind = "broken", error = "bad user config" }, optional_plugin().load(NAME))
    end)
  end)

  it("answers broken, not absent, when a module the plugin requires is missing", function()
    with_preload({
      [NAME] = function()
        return require("lookout_test_no_such_dependency")
      end,
    }, function()
      local loaded = optional_plugin().load(NAME)
      eq("broken", loaded.kind)
      truthy(loaded.error:find("lookout_test_no_such_dependency", 1, true), loaded.error)
    end)
  end)

  it("detects at every call: a plugin installed later is loaded from then on", function()
    eq("absent", optional_plugin().load(NAME).kind)
    with_preload({
      [NAME] = function()
        return {}
      end,
    }, function()
      eq("loaded", optional_plugin().load(NAME).kind)
    end)
  end)
end)

describe("optional_plugin use", function()
  it("answers through the plugin when it loads, handing `with` the module, and notifies nothing", function()
    local module = {}
    with_preload({
      [NAME] = function()
        return module
      end,
    }, function()
      local p, notes = port()
      local r, got = recorder(), nil
      p.use(r.answer, function(plugin, answer)
        got = plugin
        answer("plugin")
      end, by_fallback)
      eq({ "plugin" }, r.answers)
      truthy(got == module, "with is handed the loaded module")
      eq({}, notes)
    end)
  end)

  it("answers through the fallback, silently, when the plugin is absent", function()
    local p, notes = port()
    local r = recorder()
    p.use(r.answer, function()
      error("with must not run")
    end, by_fallback)
    eq({ "fallback" }, r.answers)
    eq({}, notes)
  end)

  it("answers through the fallback and warns once per port when the plugin fails to load", function()
    with_preload({
      [NAME] = function()
        error("bad\27[31m user\nconfig", 0)
      end,
    }, function()
      local p, notes = port()
      local r = recorder()
      p.use(r.answer, function() end, by_fallback)
      p.use(r.answer, function() end, by_fallback)
      eq({ "fallback", "fallback" }, r.answers)
      eq({ { msg = "lookout: " .. NAME .. " failed to load, going on without it: bad[31m user config", level = vim.log.levels.WARN } }, notes)
      local other, other_notes = port()
      other.use(r.answer, function() end, by_fallback)
      eq(1, #other_notes, "each port warns once of its own")
    end)
  end)

  it("answers through the fallback and warns once when `with` raises after the plugin loaded", function()
    with_preload({
      [NAME] = function()
        return {}
      end,
    }, function()
      local p, notes = port()
      local r = recorder()
      for _ = 1, 2 do
        p.use(r.answer, function()
          error(NAME .. ".pickers: broken", 0)
        end, by_fallback)
      end
      eq({ "fallback", "fallback" }, r.answers)
      eq({ { msg = "lookout: " .. NAME .. " failed, going on without it: " .. NAME .. ".pickers: broken", level = vim.log.levels.WARN } }, notes)
    end)
  end)

  it("drops every answer a raising `with` gives afterwards, so the fallback's is the only one", function()
    with_preload({
      [NAME] = function()
        return {}
      end,
    }, function()
      local p = port()
      local r = recorder()
      local late
      p.use(r.answer, function(_, answer)
        late = answer
        error("raised", 0)
      end, by_fallback)
      late("late")
      eq({ "fallback" }, r.answers)
    end)
  end)

  it("keeps the answer a `with` gave before it raised and runs no fallback, warning once", function()
    with_preload({
      [NAME] = function()
        return {}
      end,
    }, function()
      local p, notes = port()
      local r = recorder()
      p.use(r.answer, function(_, answer)
        answer("plugin")
        error("raised after answering", 0)
      end, by_fallback)
      eq({ "plugin" }, r.answers)
      eq(1, #notes)
    end)
  end)

  it("raises what the fallback raises: the caller's error, not the plugin's", function()
    local p = port()
    local ok, err = pcall(p.use, recorder().answer, function() end, function()
      error("vim.ui.select raised", 0)
    end)
    eq(false, ok)
    eq("vim.ui.select raised", err)
  end)
end)
