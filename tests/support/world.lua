-- The editor-side test world (AD-15, AD-21). Requiring it, once per run:
--   * points HOME and the XDG dirs at a temp tree (with a hermetic ~/.gitconfig), puts
--     tests/support/bin (stand-in gh, git shim) first on PATH and the real git in LOOKOUT_REAL_GIT;
--   * installs stand-ins for vim.notify, vim.ui.select, vim.ui.open, vim.lsp.buf.hover and os.time,
--     looked up at call time by lookout, capturing every call;
--   * registers an after-each cleanup: restart() then reset(), so each testcase starts clean.
-- It never calls setup, dispatches or waits (AD-9): specs do that themselves.
--
--   local world = require("support.world")
--   vim.wait(world.WAIT_MS, done)               -- 1500, or LOOKOUT_WAIT_MS
--   local r = world.template("ct2", function(r) r:pr_head(1, { files = {...} }) end)
--   world.notifications(); world.selects()[1].choose(2); world.set_time(1765411200)
--   world.use_deps({ "plenary.nvim", "telescope.nvim" }); world.slow_git({ diff = 200 }); world.git_calls()

local gh = require("support.gh")
local repo = require("support.repo")

local M = {}

M.ROOT = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h"))
M.BIN = M.ROOT .. "/tests/support/bin"
M.WAIT_MS = tonumber(vim.env.LOOKOUT_WAIT_MS) or 1500

-- Environment -----------------------------------------------------------------------------------------

M.TMP = vim.fn.tempname()
vim.fn.mkdir(M.TMP, "p")
local home = M.TMP .. "/home"
M.HOME = home
for _, d in ipairs({ "", "/.config", "/.local/share", "/.local/state", "/.cache" }) do
  vim.fn.mkdir(home .. d, "p")
end
vim.env.HOME = home
vim.env.XDG_CONFIG_HOME = home .. "/.config"
vim.env.XDG_DATA_HOME = home .. "/.local/share"
vim.env.XDG_STATE_HOME = home .. "/.local/state"
vim.env.XDG_CACHE_HOME = home .. "/.cache"
local gitconfig = assert(io.open(home .. "/.gitconfig", "wb"))
gitconfig:write(table.concat({
  "[user]",
  "\tname = Lookout Test",
  "\temail = test@lookout.invalid",
  "[init]",
  "\tdefaultBranch = main",
  "[commit]",
  "\tgpgsign = false",
  "[tag]",
  "\tgpgsign = false",
  "[advice]",
  "\tdetachedHead = false",
  "",
}, "\n"))
gitconfig:close()
vim.env.GIT_CONFIG_NOSYSTEM = "1"
vim.env.GIT_TERMINAL_PROMPT = "0"
for _, k in ipairs({ "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_COMMON_DIR", "GIT_CONFIG_GLOBAL" }) do
  vim.env[k] = nil
end
if (vim.env.LOOKOUT_REAL_GIT or "") == "" then
  local real = vim.fn.exepath("git")
  assert(real ~= "" and real ~= M.BIN .. "/git", "support.world: no real git on PATH")
  vim.env.LOOKOUT_REAL_GIT = real
end
if not vim.startswith(vim.env.PATH or "", M.BIN .. ":") then
  vim.env.PATH = M.BIN .. ":" .. (vim.env.PATH or "")
end

---A fresh empty directory under the world's temp tree.
---@param name string?
---@return string
function M.tmpdir(name)
  local d = vim.fn.tempname() .. (name and ("-" .. name:gsub("[^%w_.-]", "_")) or "")
  vim.fn.mkdir(d, "p")
  return d
end

-- Templates ------------------------------------------------------------------------------------------

local templates = {} ---@type table<string, lookout.test.Repo>
local copies = 0

---A repository built once per run by `build(r)` (r from repo.new, unregistered) and copied per call
---(`cp -a`, paths rewritten); each copy is registered for SC-002. `opts` go to repo.new.
---@param name string
---@param build fun(r: lookout.test.Repo)
---@param opts lookout.test.RepoOpts?
---@return lookout.test.Repo
function M.template(name, build, opts)
  local t = templates[name]
  if not t then
    t = repo.new(vim.tbl_extend("force", opts or {}, { root = M.tmpdir("template-" .. name), register = false }))
    build(t)
    templates[name] = t
  end
  copies = copies + 1
  return repo.copy(t, ("%s/copies/%s-%d"):format(M.TMP, name:gsub("[^%w_.-]", "_"), copies))
end

-- Stand-ins -------------------------------------------------------------------------------------------

local originals = {
  notify = vim.notify,
  select = vim.ui.select,
  open = vim.ui.open,
  hover = vim.lsp.buf.hover,
  time = os.time,
}

local captured ---@type { notify: table[], select: table[], open: table[], hover: table[] }
local clock ---@type integer?

---@class lookout.test.Select
---@field items any[]
---@field opts table
---@field on_choice fun(item: any, idx: integer?)
---@field answered boolean
---@field choose fun(i: integer)  answers on_choice with items[i] (once)
---@field cancel fun()            answers on_choice with nil (once)

local stand_ins = {
  notify = function(msg, level, opts)
    captured.notify[#captured.notify + 1] = { msg = msg, level = level, opts = opts }
  end,
  select = function(items, opts, on_choice)
    local entry = { items = items, opts = opts or {}, on_choice = on_choice, answered = false }
    local function answer(item, idx)
      assert(not entry.answered, "vim.ui.select stand-in: answered twice")
      entry.answered = true
      on_choice(item, idx)
    end
    entry.choose = function(i)
      assert(items[i] ~= nil, ("vim.ui.select stand-in: no item %d of %d"):format(i, #items))
      answer(items[i], i)
    end
    entry.cancel = function()
      answer(nil, nil)
    end
    captured.select[#captured.select + 1] = entry
  end,
  open = function(path)
    captured.open[#captured.open + 1] = path
    return {
      wait = function()
        return { code = 0, signal = 0, stdout = "", stderr = "" }
      end,
    }, nil
  end,
  hover = function(...)
    captured.hover[#captured.hover + 1] = { ... }
  end,
  time = function(t)
    if t ~= nil or clock == nil then
      return originals.time(t)
    end
    return clock
  end,
}

---Installs fresh stand-ins (captures emptied, real time). reset() does this; so does requiring the world.
function M.install()
  captured = { notify = {}, select = {}, open = {}, hover = {} }
  clock = nil
  vim.notify = stand_ins.notify
  vim.ui.select = stand_ins.select
  vim.ui.open = stand_ins.open
  vim.lsp.buf.hover = stand_ins.hover
  os.time = stand_ins.time
end

---Puts the real functions back (until the next install or reset).
function M.restore()
  vim.notify = originals.notify
  vim.ui.select = originals.select
  vim.ui.open = originals.open
  vim.lsp.buf.hover = originals.hover
  os.time = originals.time
end

---@return { msg: string, level: integer?, opts: table? }[]
function M.notifications()
  return captured.notify
end

---@return lookout.test.Select[]
function M.selects()
  return captured.select
end

---@return string[]
function M.opened()
  return captured.open
end

---@return any[][]
function M.hovers()
  return captured.hover
end

---os.time() answers `t` from now on (os.time(table) stays real).
---@param t integer
function M.set_time(t)
  clock = t
end

---Moves the stand-in clock forward (starting from the real time when unset).
---@param seconds integer
function M.advance_time(seconds)
  clock = (clock or originals.time()) + seconds
end

---os.time() is the real clock again.
function M.real_time()
  clock = nil
end

-- Git shim controls ----------------------------------------------------------------------------------

---Starts a fresh git shim log (LOOKOUT_FAKE_GIT_LOG); returns its path.
---@return string
function M.git_log()
  local path = M.tmpdir("git-log") .. "/calls.jsonl"
  local fd = assert(io.open(path, "wb"))
  fd:close()
  vim.env.LOOKOUT_FAKE_GIT_LOG = path
  return path
end

---@class lookout.test.GitCall
---@field argv string[]
---@field sub string?
---@field cwd string
---@field start_ms number
---@field end_ms number
---@field exit integer
---@field signal string?

---The calls the shim logged since git_log(), in completion order; `sub` keeps one subcommand.
---@param sub string?
---@return lookout.test.GitCall[]
function M.git_calls(sub)
  local path = vim.env.LOOKOUT_FAKE_GIT_LOG
  assert(path and path ~= "", "git_calls: call world.git_log() first")
  local fd = io.open(path, "rb")
  local text = fd and fd:read("*a") or ""
  if fd then
    fd:close()
  end
  local calls = {}
  for line in text:gmatch("[^\n]+") do
    local c = vim.json.decode(line)
    if sub == nil or c.sub == sub then
      calls[#calls + 1] = c
    end
  end
  return calls
end

---Delays named git subcommands through the shim: { diff = 200, fetch = 1500 } (nil: no delays).
---@param delays table<string, integer>?
function M.slow_git(delays)
  if delays == nil then
    vim.env.LOOKOUT_SLOW_GIT = nil
    return
  end
  local parts = {}
  for _, sub in ipairs(vim.tbl_keys(delays)) do
    local ms = delays[sub]
    assert(type(ms) == "number" and ms >= 0 and ms == math.floor(ms), "slow_git: delays are whole milliseconds")
    parts[#parts + 1] = ("%s:%d"):format(sub, ms)
  end
  table.sort(parts)
  vim.env.LOOKOUT_SLOW_GIT = table.concat(parts, ",")
end

-- Optional plugins (AD-21) ------------------------------------------------------------------------------

local MAP_MODES = { "n", "v", "x", "s", "o", "i", "c", "t" }

---The names of every g: variable (vim.g cannot be iterated).
---@return string[]
local function global_names()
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
  for _, k in ipairs(global_names()) do
    s.gvars[k] = true
  end
  for _, mode in ipairs(MAP_MODES) do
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
function M.use_deps(names)
  for _, name in ipairs(names) do
    local dir = M.ROOT .. "/tests/deps/" .. name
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
      for _, f in ipairs(files) do
        vim.cmd.source(vim.fn.fnameescape(f))
      end
      loaded_deps[#loaded_deps + 1] = { name = name, dir = dir, modules = top_modules(dir), added = surface_added(before, editor_surface()) }
    end
  end
end

local function unload_modules(prefixes)
  for mod in pairs(package.loaded) do
    for _, p in ipairs(prefixes) do
      if mod == p or vim.startswith(mod, p .. ".") then
        package.loaded[mod] = nil
      end
    end
  end
end

local function remove_deps()
  for i = #loaded_deps, 1, -1 do
    local d = loaded_deps[i]
    vim.opt.rtp:remove(d.dir)
    unload_modules(d.modules)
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

-- Restart and reset -----------------------------------------------------------------------------------

local function is_lookout(name)
  return type(name) == "string" and name:lower():find("^lookout") ~= nil
end

---A Neovim restart as far as lookout can tell: unloads every `lookout`/`lookout.*` module, deletes its
---autocmd groups, user commands (Review, Lookout*), g:lookout* variables, maps whose desc starts with
---"lookout" and the extmarks of its namespaces. Only disk state crosses; the spec calls setup again.
function M.restart()
  unload_modules({ "lookout" })
  local groups = {}
  for _, au in ipairs(vim.api.nvim_get_autocmds({})) do
    if is_lookout(au.group_name) then
      groups[au.group_name] = true
    end
  end
  for g in pairs(groups) do
    pcall(vim.api.nvim_del_augroup_by_name, g)
  end
  for name in pairs(vim.api.nvim_get_commands({})) do
    if name == "Review" or is_lookout(name) then
      pcall(vim.api.nvim_del_user_command, name)
    end
  end
  for _, k in ipairs(global_names()) do
    if is_lookout(k) then
      vim.g[k] = nil
    end
  end
  local bufs = vim.api.nvim_list_bufs()
  for _, mode in ipairs(MAP_MODES) do
    for _, m in ipairs(vim.api.nvim_get_keymap(mode)) do
      if is_lookout(m.desc) then
        pcall(vim.keymap.del, mode, m.lhs)
      end
    end
    for _, b in ipairs(bufs) do
      if vim.api.nvim_buf_is_valid(b) then
        for _, m in ipairs(vim.api.nvim_buf_get_keymap(b, mode)) do
          if is_lookout(m.desc) then
            pcall(vim.keymap.del, mode, m.lhs, { buffer = b })
          end
        end
      end
    end
  end
  for name, ns in pairs(vim.api.nvim_get_namespaces()) do
    if is_lookout(name) then
      for _, b in ipairs(bufs) do
        if vim.api.nvim_buf_is_valid(b) then
          vim.api.nvim_buf_clear_namespace(b, ns, 0, -1)
        end
      end
    end
  end
end

---Back to one tab, one window and one empty buffer; optional plugins removed; fresh stand-ins (captures
---emptied, real time); per-testcase env cleared (gh scenario, git shim log and delays).
function M.reset()
  pcall(vim.cmd, "silent! tabonly!")
  local keep = vim.api.nvim_get_current_win()
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if w ~= keep then
      pcall(vim.api.nvim_win_close, w, true)
    end
  end
  local fresh = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_win_set_buf(keep, fresh)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if b ~= fresh then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
  remove_deps()
  M.install()
  gh.clear()
  vim.env.LOOKOUT_SLOW_GIT = nil
  vim.env.LOOKOUT_FAKE_GIT_LOG = nil
end

M.install()
if _G.after_each_check then
  _G.after_each_check(function()
    M.restart()
    M.reset()
  end)
end

return M
