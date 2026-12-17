-- tests/support/preload.lua: stand-in modules for require, restored however the body ends.
local with_preload = require("support.preload").with_preload

local NAME = "lookout_test_preload_stand_in"
local OTHER = "lookout_test_preload_other"

local function clean()
  package.preload[NAME], package.loaded[NAME] = nil, nil
  package.preload[OTHER], package.loaded[OTHER] = nil, nil
end

describe("support.preload.with_preload", function()
  it("lets require load the stand-ins for the body, and answers what the body answers", function()
    clean()
    local a, b = with_preload({
      [NAME] = function()
        return { name = "stand-in" }
      end,
      [OTHER] = function()
        return "other"
      end,
    }, function()
      return require(NAME).name, require(OTHER)
    end)
    eq("stand-in", a)
    eq("other", b)
  end)

  it("unloads a module loaded before, so the stand-in's loader runs on the body's first require", function()
    clean()
    package.loaded[NAME] = "the real one"
    local seen = with_preload({
      [NAME] = function()
        return "the stand-in"
      end,
    }, function()
      return require(NAME)
    end)
    eq("the stand-in", seen)
    eq(nil, package.loaded[NAME], "unloaded after the body too")
    clean()
  end)

  it("restores package.preload and unloads the modules after the body", function()
    clean()
    local before = function()
      return "the loader before"
    end
    package.preload[NAME] = before
    with_preload({
      [NAME] = function()
        return "stand-in"
      end,
      [OTHER] = function()
        return "other"
      end,
    }, function()
      require(NAME)
      require(OTHER)
    end)
    truthy(package.preload[NAME] == before, "the old loader is back")
    eq(nil, package.preload[OTHER], "a loader that was absent is absent again")
    eq(nil, package.loaded[NAME])
    eq(nil, package.loaded[OTHER])
    eq("the loader before", require(NAME))
    clean()
  end)

  it("restores everything when the body fails, then re-raises the body's error unchanged", function()
    clean()
    local boom = { reason = "the body's own error value" }
    local ok, e = pcall(with_preload, {
      [NAME] = function()
        return "stand-in"
      end,
    }, function()
      require(NAME)
      error(boom)
    end)
    truthy(not ok)
    truthy(e == boom, "the same error value: " .. vim.inspect(e))
    eq(nil, package.preload[NAME])
    eq(nil, package.loaded[NAME])
  end)

  it("re-raises a failing assertion's message with its location", function()
    clean()
    local ok, e = pcall(with_preload, {}, function()
      eq(1, 2, "inside")
    end)
    truthy(not ok)
    truthy(tostring(e):find("preload_spec.lua:%d+: inside: expected 1"), tostring(e))
  end)
end)
