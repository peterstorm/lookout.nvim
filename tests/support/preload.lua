-- Run a body with stand-in modules for `require` (package.preload), for the specs of lookout's optional
-- integrations (telescope, fzf-lua, snacks, fugitive, relay) that must see a plugin present, broken or
-- absent without installing it.
--
--   local with_preload = require("support.preload").with_preload
--   with_preload({ ["telescope.pickers"] = function() return fake_pickers end }, function()
--     eq("loaded", optional_plugin.load("telescope.pickers").kind)
--   end)
--
-- Each named module is unloaded before the body (so the stand-in's loader runs on the first require) and
-- again after it (so no spec after this one sees the stand-in), and package.preload is restored however
-- the body ends; only then is the body's error re-raised, unchanged (support.patch.with_patched).
--
-- Replaces the identical copies in optional_plugin_spec, picker_spec and start_picker_spec (round-2
-- review, SUP rows of s24) one for one; it also answers what the body answers.

local patch = require("support.patch")

local M = {}

---A patch: `loaders` installed in package.preload with their modules unloaded; undoing it restores the
---old loaders and unloads the modules again.
---@param loaders table<string, fun(name: string): any>
---@return support.patch.Patch
function M.preloaded(loaders)
  return function()
    local saved = {}
    for name, loader in pairs(loaders) do
      saved[name] = { loader = package.preload[name] }
      package.preload[name] = loader
      package.loaded[name] = nil
    end
    return function()
      for name, old in pairs(saved) do
        package.preload[name] = old.loader
        package.loaded[name] = nil
      end
    end
  end
end

---Runs `body` with `loaders` as package.preload's loaders for their names, and answers what it answers.
---@param loaders table<string, fun(name: string): any>
---@param body fun(): ...
---@return ...
function M.with_preload(loaders, body)
  return patch.with_patched(M.preloaded(loaders), body)
end

return M
