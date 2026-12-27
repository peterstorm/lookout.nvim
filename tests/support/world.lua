-- The editor-side test world (AD-15, AD-21). Requiring it, once per run:
--   * points HOME and the XDG dirs at a temp tree (with a hermetic ~/.gitconfig), puts
--     tests/support/bin (stand-in gh, git shim) first on PATH and the real git in LOOKOUT_REAL_GIT;
--   * installs stand-ins for vim.notify, vim.ui.select, vim.ui.open, vim.lsp.buf.hover and os.time,
--     looked up at call time by lookout, capturing every call;
--   * installs pass-through stand-ins for vim.system, vim.uv.spawn, vim.schedule, vim.schedule_wrap,
--     vim.defer_fn and vim.uv.new_timer: the callbacks lookout's code hands them are wrapped to do nothing
--     once restart() ends lookout's lifetime, and the timers it creates are registered for restart() to
--     close (lookout/shell/process.lua spawns through vim.uv.spawn, looked up at each run, so a run still
--     in flight at a restart is never answered, and its timeout timer is closed);
--   * registers an after-each cleanup, world.cleanup (restart(), then support.repo's SC-002 check, then
--     reset()), so each testcase starts clean; it raises when loaded outside tests/run.lua.
-- It never calls setup, dispatches or waits (AD-9): specs do that themselves.
--
--   local world = require("support.world")
--   vim.wait(world.WAIT_MS, done)               -- 1500, or LOOKOUT_WAIT_MS
--   local r = world.template("ct2", function(r) r:pr_head(1, { files = {...} }) end); world.builds("ct2")
--   world.notifications(); world.selects()[1].choose(2); world.set_time(1765411200)
--   world.use_deps({ "plenary.nvim", "telescope.nvim" }); world.slow_git({ diff = 200 }); world.git_calls()

local gh = require("support.gh")
local repo = require("support.repo")

local M = {}

M.ROOT = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h"))
M.BIN = M.ROOT .. "/tests/support/bin"
M.WAIT_MS = require("support.budget").WAIT_MS

-- Environment -----------------------------------------------------------------------------------------

M.TMP = repo.canonical_dir(vim.fn.tempname())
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
  -- git flushes nothing in the world's repositories: a flush waits for other writes, so a timed case would
  -- time the disk. lookout's own store still fsyncs each save (shell/store.lua).
  "[core]",
  "\tfsync = none",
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

---A fresh empty directory under the world's temp tree, resolved (as git answers it).
---@param name string?
---@return string
function M.tmpdir(name)
  return repo.canonical_dir(vim.fn.tempname() .. (name and ("-" .. name:gsub("[^%w_.-]", "_")) or ""))
end

-- Templates ------------------------------------------------------------------------------------------

local templates = {} ---@type table<string, lookout.test.Repo>
local build_runs = {} ---@type table<string, integer>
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
    build_runs[name] = (build_runs[name] or 0) + 1
    build(t)
    templates[name] = t
  end
  copies = copies + 1
  return repo.copy(t, ("%s/copies/%s-%d"):format(M.TMP, name:gsub("[^%w_.-]", "_"), copies))
end

---How many times template `name`'s build ran this run (0 if never asked; above 1 only if a build raised).
---@param name string
---@return integer
function M.builds(name)
  return build_runs[name] or 0
end

-- Lookout's in-flight work ----------------------------------------------------------------------------
-- A restart ends what lookout's code left in flight, as quitting Neovim does: its timers stop, and the
-- callbacks it scheduled and those of its child processes (on_exit, stdout, stderr) never run. The
-- processes themselves run on to their end, as vim.system's children outlive a Neovim that quits (and as
-- the stand-in gh must, to consume its scripted answer). Each stand-in acts only while a lua/lookout/ file
-- is on the call stack, so the harness's own work (support.system's runs, peers, a spec's timers) is
-- never touched: vim.system, vim.uv.spawn, vim.schedule, vim.schedule_wrap and vim.defer_fn wrap the
-- callbacks lookout hands them with while_alive (wrapped where lookout hands them over, since Neovim's
-- own timer callbacks for vim.defer_fn and vim.schedule_wrap later call vim.schedule with no lookout file
-- on the stack), and vim.uv.new_timer registers the timer in the lifetime for restart() to close.

local LOOKOUT_SOURCE = "@" .. M.ROOT .. "/lua/lookout/"

---What one lookout lifetime (from load to restart) left in flight.
---@class lookout.test.Lifetime
---@field alive boolean               false once a restart ended it: its callbacks do nothing
---@field timers uv.uv_timer_t[]

---@return lookout.test.Lifetime
local function new_lifetime()
  return { alive = true, timers = {} }
end

local lifetime = new_lifetime()

---Whether a lookout module is on the call stack of the stand-in that asks.
---@return boolean
local function started_by_lookout()
  local level = 3 -- 1: this function, 2: the stand-in, 3: its caller
  local info = debug.getinfo(level, "S")
  while info do
    if vim.startswith(info.source, LOOKOUT_SOURCE) then
      return true
    end
    level = level + 1
    info = debug.getinfo(level, "S")
  end
  return false
end

---`f` as a callback that does nothing once `owner` has ended; anything but a function stays as it is.
---@generic T
---@param owner lookout.test.Lifetime
---@param f T
---@return T
local function while_alive(owner, f)
  if type(f) ~= "function" then
    return f
  end
  return function(...)
    if owner.alive then
      return f(...)
    end
  end
end

---Ends the current lifetime: closes its timers and turns every callback it left (on_exit, stdout, stderr,
---scheduled, schedule_wrap'd, deferred) into a no-op. What lookout starts next belongs to a new one.
local function end_lifetime()
  local ended = lifetime
  lifetime = new_lifetime()
  ended.alive = false
  for _, timer in ipairs(ended.timers) do
    if not timer:is_closing() then
      timer:stop()
      timer:close()
    end
  end
end

-- Stand-ins -------------------------------------------------------------------------------------------

local originals = {
  notify = vim.notify,
  select = vim.ui.select,
  open = vim.ui.open,
  hover = vim.lsp.buf.hover,
  time = os.time,
  system = vim.system,
  spawn = vim.uv.spawn,
  new_timer = vim.uv.new_timer,
  schedule = vim.schedule,
  schedule_wrap = vim.schedule_wrap,
  defer_fn = vim.defer_fn,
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
  system = function(cmd, opts, on_exit)
    if not started_by_lookout() then
      return originals.system(cmd, opts, on_exit)
    end
    if type(opts) == "function" then -- the vim.system(cmd, on_exit) form
      opts, on_exit = nil, opts
    end
    local owner = lifetime
    local own_opts = vim.tbl_extend("force", {}, opts or {})
    own_opts.stdout = while_alive(owner, own_opts.stdout)
    own_opts.stderr = while_alive(owner, own_opts.stderr)
    return originals.system(cmd, own_opts, while_alive(owner, on_exit))
  end,
  -- lookout/shell/process spawns here: its exit callback, which answers the run once the output is read,
  -- belongs to the lifetime that started it. Only a spawn lookout's own code makes: vim.system spawns
  -- through here too, and its internal exit callback must run for its wait() to return (the vim.system
  -- stand-in already wraps the callbacks lookout hands it).
  spawn = function(path, options, on_exit)
    local caller = debug.getinfo(2, "S")
    if caller and vim.startswith(caller.source, LOOKOUT_SOURCE) then
      local record = { path = path, args = vim.deepcopy(options and options.args or {}), exited = false }
      captured.spawn[#captured.spawn + 1] = record
      local answer = while_alive(lifetime, on_exit)
      on_exit = function(...)
        record.exited = true -- whether or not the lifetime that started it still answers
        if answer then
          return answer(...)
        end
      end
    end
    return originals.spawn(path, options, on_exit)
  end,
  new_timer = function()
    local timer, err, name = originals.new_timer()
    if timer and started_by_lookout() then
      lifetime.timers[#lifetime.timers + 1] = timer
    end
    return timer, err, name
  end,
  schedule = function(fn)
    if started_by_lookout() then
      fn = while_alive(lifetime, fn)
    end
    return originals.schedule(fn)
  end,
  schedule_wrap = function(fn)
    if started_by_lookout() then
      fn = while_alive(lifetime, fn)
    end
    return originals.schedule_wrap(fn)
  end,
  defer_fn = function(fn, timeout)
    if started_by_lookout() then
      fn = while_alive(lifetime, fn)
    end
    return originals.defer_fn(fn, timeout)
  end,
}

---Installs fresh stand-ins (captures emptied, real time). reset() does this; so does requiring the world.
function M.install()
  captured = { notify = {}, select = {}, open = {}, hover = {}, spawn = {} }
  clock = nil
  vim.notify = stand_ins.notify
  vim.ui.select = stand_ins.select
  vim.ui.open = stand_ins.open
  vim.lsp.buf.hover = stand_ins.hover
  os.time = stand_ins.time
  vim.system = stand_ins.system
  vim.uv.spawn = stand_ins.spawn
  vim.uv.new_timer = stand_ins.new_timer
  vim.schedule = stand_ins.schedule
  vim.schedule_wrap = stand_ins.schedule_wrap
  vim.defer_fn = stand_ins.defer_fn
end

---Puts the real functions back (until the next install or reset).
function M.restore()
  vim.notify = originals.notify
  vim.ui.select = originals.select
  vim.ui.open = originals.open
  vim.lsp.buf.hover = originals.hover
  os.time = originals.time
  vim.system = originals.system
  vim.uv.spawn = originals.spawn
  vim.uv.new_timer = originals.new_timer
  vim.schedule = originals.schedule
  vim.schedule_wrap = originals.schedule_wrap
  vim.defer_fn = originals.defer_fn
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

---The processes lookout's own code spawned since the last reset, in order, each named by its
---arguments: `sub` keeps those whose arguments hold it (a git subcommand such as "blame"). A spawn is
---recorded when it starts, so this shows a call that is still running, which git_calls (written when
---a call ends) cannot.
---@param sub string?
---@return { path: string, args: string[], exited: boolean }[]
function M.spawned(sub)
  return vim.tbl_filter(function(s)
    return sub == nil or vim.tbl_contains(s.args, sub)
  end, captured.spawn)
end

---Waits until lookout has run no process for `quiet_ms` (every one it spawned has exited, and none
---started since): its work in flight has landed, as far as processes show it. Raises after `ms`
---(default WAIT_MS), naming the processes still running.
---@param quiet_ms integer?   default 100
---@param ms integer?
---@param held (fun(args: string[]): boolean)?   the argv of a process the test holds, which is not waited for
function M.settle_processes(quiet_ms, ms, held)
  quiet_ms = quiet_ms or 100
  local function running()
    return vim.tbl_filter(function(s)
      return not s.exited and not (held and held(s.args))
    end, captured.spawn)
  end
  local quiet_since, seen = nil, #captured.spawn
  local done = vim.wait(ms or M.WAIT_MS, function()
    local now = vim.uv.hrtime() / 1e6
    if #running() > 0 or #captured.spawn ~= seen then
      quiet_since, seen = nil, #captured.spawn
    elseif quiet_since == nil then
      quiet_since = now
    end
    return quiet_since ~= nil and now - quiet_since >= quiet_ms
  end, 10)
  if not done then
    error("lookout's processes did not settle; still running: " .. vim.inspect(running()), 2)
  end
end

---Whether a one-shot timer of lookout's is armed: a debounce, a retry, a deferred call, a run's timeout. Read
---from the timers its lifetime registered: vim.uv.walk reaches Neovim's own handles too, and crashes on them
---in Neovim 0.10.
---@return boolean
function M.timer_armed()
  return vim.iter(lifetime.timers):any(function(timer)
    return not timer:is_closing() and timer:is_active() and timer:get_repeat() == 0
  end)
end

---Waits until lookout has nothing left to do: no one-shot timer is armed, no process of it runs, and
---`quiet_ms` of the event loop brought neither. What takes time, on a loaded host more of it, is a process or
---a timer, and each is waited for until it ended; the quiet window has to outlast only the work the event loop
---already holds, a few turns of it, so it does not grow with the wait budget. Raises when either outlasts `ms`.
---@param ms integer?         default WAIT_MS
---@param quiet_ms integer?   default 100
function M.settle(ms, quiet_ms)
  repeat
    local quiet = vim.wait(ms or M.WAIT_MS, function()
      return not M.timer_armed()
    end, 10)
    if not quiet then
      error("lookout's timers did not settle: one is still armed", 2)
    end
    M.settle_processes(quiet_ms, ms)
  until not M.timer_armed()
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
  -- Only whole lines: a shim still writing its line leaves a partial one at the end, read next time.
  local complete = text:match("^.*\n") or ""
  local calls = {}
  for line in complete:gmatch("[^\n]+") do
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

---A Neovim restart as far as lookout can tell: stops the timers lookout started and drops every callback
---it scheduled and every one of its child processes (which run on to their end), so no work of the old
---instance runs after it; unloads every `lookout`/`lookout.*` module, deletes its autocmd groups, user commands
---(Review, Lookout*), g:lookout* variables, maps whose desc starts with "lookout" and the extmarks of
---its namespaces. Only disk state crosses; the spec calls setup again.
function M.restart()
  end_lifetime()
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

local WIN_OPTION_DEFAULTS = {} ---@type table<string, any>
for name, info in pairs(vim.api.nvim_get_all_options_info()) do
  if info.scope == "win" then
    WIN_OPTION_DEFAULTS[name] = info.default
  end
end

---Back to one brand-new tab (so no t: variable, such as a review tab's lookout_panel, survives), one plain
---window (a split, every window-local option at its default, so no leftover 'winfixbuf' or
---'previewwindow' from e.g. a fugitive blame) and one empty buffer; optional plugins removed; fresh
---stand-ins (captures emptied, real time); per-testcase env cleared (gh scenario, git shim log and delays);
---typeahead drained unexecuted (telescope's Picker:find queues an "A" no testcase may inherit).
---Raises if more than one tabpage or window, or any buffer besides the fresh one, survives the closes and
---deletes, naming each that failed; it still finishes the rest of the reset first, so the next testcase
---does not inherit plugins or stand-ins too.
function M.reset()
  while vim.fn.getchar(1) ~= 0 do
    vim.fn.getchar(0)
  end
  vim.cmd("tabnew")
  local close_errors = {} ---@type string[]
  local function close(what, f, ...)
    local ok, e = pcall(f, ...)
    if not ok then
      close_errors[#close_errors + 1] = ("%s: %s"):format(what, tostring(e))
    end
  end
  close("tabonly!", vim.cmd, "silent! tabonly!")
  local keep = vim.api.nvim_get_current_win() -- the new tab's only window, a split
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if w ~= keep and vim.api.nvim_win_is_valid(w) then -- a close's autocmds may already have closed it
      close(("nvim_win_close(%d)"):format(w), vim.api.nvim_win_close, w, true)
    end
  end
  -- Counted now: deleting the buffers below would close a surviving window and hide the failure.
  local tabs, wins = #vim.api.nvim_list_tabpages(), #vim.api.nvim_list_wins()
  for name, default in pairs(WIN_OPTION_DEFAULTS) do
    vim.api.nvim_set_option_value(name, default, { win = keep })
  end
  local fresh = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_win_set_buf(keep, fresh)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if b ~= fresh and vim.api.nvim_buf_is_valid(b) then -- a delete's autocmds may already have wiped it
      close(("nvim_buf_delete(%d)"):format(b), vim.api.nvim_buf_delete, b, { force = true })
    end
  end
  -- A surviving buffer carries its lines, buffer-local maps and autocmds into the next testcase.
  local survivors = vim.tbl_filter(function(b)
    return b ~= fresh and vim.api.nvim_buf_is_valid(b)
  end, vim.api.nvim_list_bufs())
  remove_deps()
  M.install()
  gh.clear()
  vim.env.LOOKOUT_SLOW_GIT = nil
  vim.env.LOOKOUT_FAKE_GIT_LOG = nil
  local failed = #close_errors > 0 and table.concat(close_errors, "; ") or "none"
  if tabs ~= 1 or wins ~= 1 then
    error(("world.reset: %d tabpage%s and %d window%s remain, not one of each; failed closes: %s"):format(
      tabs,
      tabs == 1 and "" or "s",
      wins,
      wins == 1 and "" or "s",
      failed
    ), 2)
  elseif #survivors > 0 then
    error(("world.reset: buffer%s %s remain%s besides the fresh one; failed closes: %s"):format(
      #survivors == 1 and "" or "s",
      table.concat(survivors, ", "),
      #survivors == 1 and "s" or "",
      failed
    ), 2)
  end
end

---The after-each cleanup the world registers, in this order: restart(), so lookout starts no more work;
---then SC-002's check that every registered repository is unchanged (support.repo), so a git mutation
---lookout made up to its end is caught; then reset(). A failed check is raised after the reset, so the
---next testcase still starts clean.
function M.cleanup()
  M.restart()
  local checked, e = pcall(repo.check)
  M.reset()
  if not checked then
    error(e, 0)
  end
end

M.install()
-- Fails closed: loaded any other way, the specs would run without SC-002 and the per-testcase cleanup.
assert(_G.after_each_check, "support.world: run specs through tests/run.lua (nvim -l tests/run.lua <specs>), whose after_each_check runs world.cleanup")
_G.after_each_check(M.cleanup)
repo.arm()

return M
