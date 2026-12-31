-- The editor-side test world (AD-15, AD-21). Requiring it, once per run:
--   * points HOME and the XDG dirs at a temp tree (with a hermetic ~/.gitconfig), puts
--     tests/support/bin (stand-in gh, git shim) first on PATH and the real git in LOOKOUT_REAL_GIT;
--   * installs stand-ins for vim.notify, vim.ui.select, vim.ui.open, vim.lsp.buf.hover and os.time,
--     looked up at call time by lookout, capturing every call;
--   * installs pass-through stand-ins for vim.system, vim.uv.spawn, vim.schedule, vim.schedule_wrap,
--     vim.defer_fn and vim.uv.new_timer: the callbacks lookout's code hands them are wrapped to do nothing
--     once restart() ends lookout's lifetime, and the timers it creates are registered for restart() to
--     close (lookout/shell/process.lua spawns through vim.uv.spawn, looked up at each run, so a run still
--     in flight at a restart is never answered, and its timeout timer is closed): support/lifetime. It also counts
--     lookout's file calls off the main loop, which settle and settle_processes wait for;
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
local git_shim = require("support.git_shim")
local lifetime = require("support.lifetime")
local plugins = require("support.plugins")
local repo = require("support.repo")

local M = {}

M.ROOT = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h"))
M.BIN = M.ROOT .. "/tests/support/bin"
M.WAIT_MS = require("support.budget").WAIT_MS

-- What each testcase starts afresh, from the modules that own it (restart ends lookout's lifetime, reset the rest):
-- the work lookout has in flight, the git shim's log and delays, the optional plugins.
M.spawned, M.timer_armed = lifetime.spawned, lifetime.timer_armed
M.settle_processes, M.settle = lifetime.settle_processes, lifetime.settle
M.git_log, M.git_calls, M.slow_git = git_shim.log, git_shim.calls, git_shim.slow
M.use_deps = plugins.use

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
  lifetime.install()
end

---Puts the real functions back (until the next install or reset).
function M.restore()
  vim.notify = originals.notify
  vim.ui.select = originals.select
  vim.ui.open = originals.open
  vim.lsp.buf.hover = originals.hover
  os.time = originals.time
  lifetime.restore()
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

-- Restart and reset -----------------------------------------------------------------------------------

local MAP_MODES, global_names = plugins.MAP_MODES, plugins.global_names

local function is_lookout(name)
  return type(name) == "string" and name:lower():find("^lookout") ~= nil
end

---A Neovim restart as far as lookout can tell: stops the timers lookout started and drops every callback
---it scheduled and every one of its child processes (which run on to their end), so no work of the old
---instance runs after it; unloads every `lookout`/`lookout.*` module, deletes its autocmd groups, user commands
---(Review, Lookout*), g:lookout* variables, maps whose desc starts with "lookout" and the extmarks of
---its namespaces. Only disk state crosses; the spec calls setup again.
function M.restart()
  lifetime.finish()
  plugins.unload_modules({ "lookout" })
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

---The user quits Neovim: its VimLeavePre runs, where lookout waits for the disk to have the last edits, then
---restart(). What a later session finds is what a real one would; restart() alone is a Neovim that was killed, and
---drops the answer of a save still under way.
function M.quit()
  vim.api.nvim_exec_autocmds("VimLeavePre", {})
  M.restart()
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
  plugins.remove()
  M.install()
  gh.clear()
  git_shim.clear()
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
