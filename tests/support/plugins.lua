-- The optional plugins a testcase runs beside (AD-21: plenary, telescope, fugitive, …), pinned checkouts under
-- tests/deps, and what each leaves in the editor. Specs load one with world.use_deps; world.reset() takes it out.

local ROOT = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h"))

local M = {}

M.MAP_MODES = { "n", "v", "x", "s", "o", "i", "c", "t" }

---The names of every g: variable (vim.g cannot be iterated).
---@return string[]
function M.global_names()
  return vim.fn.eval("keys(g:)")
end

local loaded_deps = {} ---@type { name: string, dir: string, modules: string[], added: table }[]

local function editor_surface()
  local s = { commands = {}, groups = {}, gvars = {}, maps = {} }
  for name in pairs(vim.api.nvim_get_commands({})) do
    s.commands[name] = true
  end
  for _, au in ipairs(vim.api.nvim_get_autocmds({})) do
    if au.group_name then
      s.groups[au.group_name] = true
    end
  end
  for _, k in ipairs(M.global_names()) do
    s.gvars[k] = true
  end
  for _, mode in ipairs(M.MAP_MODES) do
    for _, m in ipairs(vim.api.nvim_get_keymap(mode)) do
      s.maps[mode .. "\0" .. m.lhs] = { mode = mode, lhs = m.lhs }
    end
  end
  return s
end

local function surface_added(before, after)
  local added = { commands = {}, groups = {}, gvars = {}, maps = {} }
  for _, kind in ipairs({ "commands", "groups", "gvars" }) do
    for k in pairs(after[kind]) do
      if not before[kind][k] then
        added[kind][#added[kind] + 1] = k
      end
    end
  end
  for k, m in pairs(after.maps) do
    if not before.maps[k] then
      added.maps[#added.maps + 1] = m
    end
  end
  return added
end

local function top_modules(dir)
  local mods = {}
  for name, kind in vim.fs.dir(dir .. "/lua") do
    mods[#mods + 1] = kind == "directory" and name or name:gsub("%.lua$", "")
  end
  return mods
end

---Loads pinned optional plugins from tests/deps (AD-21): prepends each checkout to 'runtimepath' and
---sources its plugin/ files. reset() removes them and unloads their modules, commands, autocmd groups,
---g: variables and global maps. A missing checkout raises (failing the testcase, never skipping).
---@param names string[]
function M.use(names)
  for _, name in ipairs(names) do
    local dir = ROOT .. "/tests/deps/" .. name
    if vim.fn.isdirectory(dir) == 0 then
      error(("tests/deps/%s is missing: run scripts/fetch-test-deps.sh"):format(name), 2)
    end
    local already = vim.iter(loaded_deps):any(function(d)
      return d.name == name
    end)
    if not already then
      local before = editor_surface()
      vim.opt.rtp:prepend(dir)
      local files = vim.fn.globpath(dir, "plugin/**/*.vim", false, true)
      vim.list_extend(files, vim.fn.globpath(dir, "plugin/**/*.lua", false, true))
      table.sort(files)
      local sourced, e = pcall(function()
        for _, f in ipairs(files) do
          vim.cmd.source(vim.fn.fnameescape(f))
        end
      end)
      -- Recorded even when a plugin file raised (one refusing this Neovim's version), so reset() still
      -- takes the checkout off 'runtimepath' and undoes what its files did before the error.
      loaded_deps[#loaded_deps + 1] = { name = name, dir = dir, modules = top_modules(dir), added = surface_added(before, editor_surface()) }
      if not sourced then
        error(e, 2)
      end
    end
  end
end

---Forgets every loaded module named one of `prefixes`, or below one.
---@param prefixes string[]
function M.unload_modules(prefixes)
  for mod in pairs(package.loaded) do
    for _, p in ipairs(prefixes) do
      if mod == p or vim.startswith(mod, p .. ".") then
        package.loaded[mod] = nil
      end
    end
  end
end

---Takes every plugin use() loaded out again, last first.
function M.remove()
  for i = #loaded_deps, 1, -1 do
    local d = loaded_deps[i]
    vim.opt.rtp:remove(d.dir)
    M.unload_modules(d.modules)
    for _, c in ipairs(d.added.commands) do
      pcall(vim.api.nvim_del_user_command, c)
    end
    for _, g in ipairs(d.added.groups) do
      pcall(vim.api.nvim_del_augroup_by_name, g)
    end
    for _, k in ipairs(d.added.gvars) do
      vim.g[k] = nil
    end
    for _, m in ipairs(d.added.maps) do
      pcall(vim.keymap.del, m.mode, m.lhs)
    end
  end
  loaded_deps = {}
end

return M
