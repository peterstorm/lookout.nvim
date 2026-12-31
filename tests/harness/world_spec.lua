-- tests/support/world.lua: environment, stand-ins, restart, reset, use_deps.
local world = require("support.world")
local repo = require("support.repo")

describe("world environment", function()
  it("points HOME and XDG at a temp tree and puts the stand-ins first on PATH", function()
    eq(world.HOME, vim.env.HOME)
    truthy(vim.startswith(vim.env.XDG_CONFIG_HOME, world.HOME), vim.env.XDG_CONFIG_HOME)
    truthy(vim.startswith(vim.env.XDG_STATE_HOME, world.HOME))
    truthy(vim.startswith(vim.env.PATH, world.BIN .. ":"))
    eq(world.BIN .. "/gh", vim.fn.exepath("gh"))
    eq("Lookout Test", vim.trim(require("support.system").run({ "git", "config", "--global", "user.name" }):wait().stdout))
  end)

  it("git reads core.fsync as none in a fresh world repository", function()
    local r = repo.new()
    local got = require("support.system").run({ "git", "config", "--get", "core.fsync" }, { cwd = r.dir }):wait()
    eq("none", vim.trim(got.stdout))
  end)

  it("WAIT_MS is 1500 unless LOOKOUT_WAIT_MS says otherwise", function()
    eq(tonumber(vim.env.LOOKOUT_WAIT_MS) or 1500, world.WAIT_MS)
  end)
end)

describe("world stand-ins", function()
  it("capture vim.notify, vim.ui.open and vim.lsp.buf.hover, looked up at call time", function()
    vim.notify("hello", vim.log.levels.WARN, { title = "t" })
    local obj = vim.ui.open("https://example.invalid/pr/1")
    eq(0, obj.wait().code)
    vim.lsp.buf.hover({ border = "single" })
    eq({ { msg = "hello", level = vim.log.levels.WARN, opts = { title = "t" } } }, world.notifications())
    eq({ "https://example.invalid/pr/1" }, world.opened())
    eq({ { { border = "single" } } }, world.hovers())
  end)

  it("hold vim.ui.select open until the spec chooses or cancels", function()
    local got = {}
    vim.ui.select({ "a", "b", "c" }, { prompt = "pick" }, function(item, idx)
      got[#got + 1] = { item, idx }
    end)
    vim.ui.select({ "x" }, {}, function(item)
      got[#got + 1] = { item or "cancelled" }
    end)
    local selects = world.selects()
    eq(2, #selects)
    eq({ "a", "b", "c" }, selects[1].items)
    eq("pick", selects[1].opts.prompt)
    eq({}, got)
    selects[1].choose(2)
    selects[2].cancel()
    eq({ { "b", 2 }, { "cancelled" } }, got)
    eq(false, pcall(selects[1].choose, 1), "answers once")
  end)

  it("stand in for os.time with a settable clock; os.time(table) stays real", function()
    local real = os.time()
    world.set_time(1000)
    eq(1000, os.time())
    world.advance_time(60)
    eq(1060, os.time())
    eq(86400, os.time({ year = 1970, month = 1, day = 2, hour = 0 }) - os.time({ year = 1970, month = 1, day = 1, hour = 0 }))
    world.real_time()
    truthy(os.time() >= real)
  end)

  it("restore puts the real functions back and install brings fresh stand-ins", function()
    local STAND_INS = { ["@" .. world.ROOT .. "/tests/support/world.lua"] = true, ["@" .. world.ROOT .. "/tests/support/lifetime.lua"] = true }
    local function installed()
      return {
        notify = vim.notify,
        select = vim.ui.select,
        open = vim.ui.open,
        hover = vim.lsp.buf.hover,
        time = os.time,
        system = vim.system,
        spawn = vim.uv.spawn,
        new_timer = vim.uv.new_timer,
        new_work = vim.uv.new_work,
        fs_fsync = vim.uv.fs_fsync,
        schedule = vim.schedule,
        schedule_wrap = vim.schedule_wrap,
        defer_fn = vim.defer_fn,
      }
    end
    local function from_world(fns)
      return vim.tbl_map(function(f)
        return STAND_INS[debug.getinfo(f, "S").source] == true
      end, fns)
    end
    local stand_ins = installed()
    local every = vim.tbl_map(function()
      return true
    end, stand_ins)
    eq(every, from_world(stand_ins), "the world's stand-ins are installed")
    world.restore()
    eq(vim.tbl_map(function()
      return false
    end, every), from_world(installed()), "the real functions are back")
    world.install()
    eq(stand_ins, installed())
    eq({}, world.notifications())
  end)

  it("start every testcase fresh (the after-each cleanup reset them)", function()
    eq({}, world.notifications())
    eq({}, world.selects())
    eq({}, world.opened())
    truthy(math.abs(os.time() - vim.uv.gettimeofday()) < 5, "real time again")
  end)
end)

describe("world restart and reset", function()
  it("restart unloads lookout and clears its augroups, commands, g: vars, maps and extmarks", function()
    package.loaded["lookout"] = {}
    package.loaded["lookout.core.result"] = {}
    package.loaded["lookoutish"] = {}
    vim.api.nvim_create_augroup("lookout", {})
    vim.api.nvim_create_autocmd("BufEnter", { group = "lookout", callback = function() end })
    vim.api.nvim_create_augroup("LookoutOverlay", {})
    vim.api.nvim_create_autocmd("User", { group = "LookoutOverlay", pattern = "x", callback = function() end })
    local spec_group = vim.api.nvim_create_augroup("spec_listener", {})
    vim.api.nvim_create_autocmd("User", { group = spec_group, pattern = "LookoutRefreshed", callback = function() end })
    vim.api.nvim_create_user_command("Review", function() end, {})
    vim.api.nvim_create_user_command("Lookout", function() end, {})
    vim.api.nvim_create_user_command("Other", function() end, {})
    vim.g.lookout_loaded = 1
    vim.keymap.set("n", "<leader>rP", "<Nop>", { desc = "lookout: peek" })
    vim.keymap.set("n", "<leader>zz", "<Nop>", { desc = "not ours" })
    local buf = vim.api.nvim_get_current_buf()
    vim.keymap.set("n", "]c", "<Nop>", { buffer = buf, desc = "lookout: next hunk" })
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "a", "b" })
    local ns = vim.api.nvim_create_namespace("lookout.overlay")
    vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, {})

    world.restart()

    eq(nil, package.loaded["lookout"])
    eq(nil, package.loaded["lookout.core.result"])
    truthy(package.loaded["lookoutish"], "only lookout and lookout.*")
    package.loaded["lookoutish"] = nil
    eq(0, #vim.api.nvim_get_autocmds({ pattern = "x", event = "User" }))
    eq(false, pcall(vim.api.nvim_get_autocmds, { group = "lookout" }))
    eq(1, #vim.api.nvim_get_autocmds({ group = spec_group }), "other groups kept")
    local commands = vim.api.nvim_get_commands({})
    eq({ nil, nil }, { commands.Review, commands.Lookout })
    truthy(commands.Other)
    vim.api.nvim_del_user_command("Other")
    eq(nil, vim.g.lookout_loaded)
    eq("", vim.fn.maparg("<leader>rP", "n"))
    truthy(vim.fn.maparg("<leader>zz", "n") ~= "")
    vim.keymap.del("n", "<leader>zz")
    eq({}, vim.api.nvim_buf_get_keymap(buf, "n"))
    eq({}, vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {}))
    vim.api.nvim_del_augroup_by_id(spec_group)
  end)

  it("reset leaves one tab, one window and one empty buffer", function()
    vim.cmd("tabnew")
    vim.cmd("vsplit")
    vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false, { relative = "editor", row = 1, col = 1, width = 5, height = 2 })
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "unsaved" })
    world.reset()
    eq(1, #vim.api.nvim_list_tabpages())
    eq(1, #vim.api.nvim_list_wins())
    eq(1, #vim.api.nvim_list_bufs())
    eq({ "" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
  end)

  it("reset ends on a brand-new tabpage: no tab-local variable or extra tab survives", function()
    local first = vim.api.nvim_get_current_tabpage()
    vim.t.lookout_panel = { review = "left behind" }
    vim.cmd("tabnew")
    local second = vim.api.nvim_get_current_tabpage()
    vim.t.lookout_panel = { review = "the review tab" }
    world.reset()
    local tabs = vim.api.nvim_list_tabpages()
    eq(1, #tabs)
    truthy(tabs[1] ~= first and tabs[1] ~= second, "a tabpage the testcase never saw")
    eq(tabs[1], vim.api.nvim_get_current_tabpage())
    eq(nil, vim.t.lookout_panel)
    eq({}, vim.fn.gettabvar(1, ""), "no tab-local variable at all")
  end)

  it("reset replaces the tabpage even when the testcase left a single tab", function()
    local only = vim.api.nvim_get_current_tabpage()
    vim.t.lookout_panel = { review = "the only tab" }
    world.reset()
    eq({}, vim.fn.gettabvar(1, ""))
    truthy(vim.api.nvim_get_current_tabpage() ~= only)
    eq(1, #vim.api.nvim_list_tabpages())
  end)

  it("reset clears the per-testcase env (gh scenario, git log, git delays)", function()
    require("support.gh").scenario({ responses = {} })
    world.git_log()
    world.slow_git({ diff = 1 })
    world.reset()
    eq({ nil, nil, nil, nil, nil }, { vim.env.LOOKOUT_FAKE_GH, vim.env.LOOKOUT_FAKE_GH_LOG, vim.env.LOOKOUT_FAKE_GH_STATE, vim.env.LOOKOUT_FAKE_GIT_LOG, vim.env.LOOKOUT_SLOW_GIT })
  end)
end)

---Runs `f(...)` with a lua/lookout/ file on the call stack (never as a tail call), so the world's stand-ins
---count whatever `f` starts as lookout's.
local as_lookout = assert(load(
  "return function(f, ...) local r = vim.F.pack_len(f(...)) return vim.F.unpack_len(r) end",
  "@" .. world.ROOT .. "/lua/lookout/world_spec_probe.lua"
))()

---Wall-clock milliseconds, the git shim log's clock.
local function wall_ms()
  local s, us = vim.uv.gettimeofday()
  return s * 1000 + math.floor(us / 1000)
end

---Starts `git version` through lookout's process.run, the shim sleeping `delay_ms` (default 1500) first;
---`answers` collects what run calls back.
---@param answers table[]
---@param timeout_ms integer
---@param delay_ms integer?
local function run_slow_git(answers, timeout_ms, delay_ms)
  world.slow_git({ version = delay_ms or 1500 })
  require("lookout.shell.process").run(
    { exe = "git", argv = { "version" }, cwd = world.TMP, timeout_ms = timeout_ms, op = "world_spec" },
    function(r)
      answers[#answers + 1] = r
    end
  )
end

describe("world.restart ends lookout's in-flight work", function()
  it("restart drops a git process lookout's process.run started: it runs to its end, unstopped by its old timeout, and its answer never comes", function()
    world.git_log()
    local answers = {}
    run_slow_git(answers, 400)
    vim.wait(50)
    local restarted = wall_ms()
    world.restart()
    truthy(vim.wait(1500 + 1000, function()
      return #world.git_calls("version") == 1
    end), "the shim logged the call")
    local call = world.git_calls("version")[1]
    eq({ exit = 0, signal = nil }, { exit = call.exit, signal = call.signal }, "ended by itself, never stopped")
    truthy(call.end_ms - restarted >= 1000, ("ended %d ms after the restart"):format(call.end_ms - restarted))
    vim.wait(200) -- what its end would schedule
    eq({}, answers)
  end)

  it("spawned lists a git call lookout started while it still runs, and not a spawn the spec made", function()
    world.git_log()
    local answers = {}
    run_slow_git(answers, 400)
    local mine = vim.uv.spawn("true", {}, function() end)
    eq(1, #world.spawned("version"), "recorded when it starts")
    eq({}, world.git_calls("version"), "still running: the shim has logged nothing")
    eq(1, #world.spawned(), "the spec's own spawn is not lookout's")
    if mine then
      mine:close()
    end
    truthy(vim.wait(1500 + 1000, function()
      return #answers == 1
    end), "the call answered")
  end)

  it("settle_processes waits for lookout's running git call to exit, and raises naming one that outlasts it", function()
    world.git_log()
    run_slow_git({}, 5000, 300)
    eq(false, world.spawned("version")[1].exited)
    world.settle_processes(50)
    eq(true, world.spawned("version")[1].exited)
    eq(1, #world.git_calls("version"), "it ran to its end")

    run_slow_git({}, 5000)
    local ok, err = pcall(world.settle_processes, 50, 200)
    eq(false, ok)
    truthy(tostring(err):find("still running", 1, true), tostring(err))
    world.settle_processes(50, 3000)
  end)

  it("settle waits for lookout's armed timeout and its git call to end, and raises for a timer that outlasts it", function()
    world.git_log()
    run_slow_git({}, 5000, 300)
    world.settle(nil, 50)
    eq(1, #world.git_calls("version"), "the call ran to its end, its timeout disarmed with it")

    run_slow_git({}, 5000)
    local ok, err = pcall(world.settle, 100, 50)
    eq(false, ok)
    truthy(tostring(err):find("one is still armed", 1, true), tostring(err))
    world.settle(3000, 50)
  end)

  ---A FIFO something writes to `ms` from now: reading it takes until then. The write is under way before the case goes
  ---on, since a Neovim whose file call never ends cannot quit.
  local function slow_file(ms)
    local path = vim.fn.tempname()
    eq(0, require("support.system").run({ "mkfifo", path }):wait().code)
    assert(vim.uv.spawn("sh", { args = { "-c", ("sleep %s; echo x > %s"):format(ms / 1000, vim.fn.shellescape(path)) } }, function() end))
    return path
  end

  ---slow_file, open: `r+` waits for no writer, and only a read of it does (libuv 1.48 opens a FIFO without waiting).
  local function slow_fd(ms)
    return assert(vim.uv.fs_open(slow_file(ms), "r+", 0))
  end

  it("settle and settle_processes wait for lookout's file calls off the main loop, and raise when one outlasts them", function()
    for _, wait in ipairs({ world.settle, function(ms, quiet_ms)
      world.settle_processes(quiet_ms, ms)
    end }) do
      local fd, read = slow_fd(500), nil
      as_lookout(vim.uv.fs_read, fd, 2, -1, function(_, bytes)
        read = bytes
      end)
      local ok, err = pcall(wait, 100, 50)
      eq(false, ok)
      truthy(tostring(err):find("1 file call", 1, true), tostring(err))
      wait(3000, 50)
      eq("x\n", read, "the call answered before the wait ended")
      vim.uv.fs_close(fd)
    end
  end)

  it("settle waits for a file lookout reads on a worker thread", function()
    local path, got = slow_file(300), nil
    require("lookout.shell.files").read(path, function(r)
      got = r
    end)
    world.settle(3000, 50)
    eq({ ok = true, value = "x\n" }, got)
  end)

  it("a file call lookout made without a callback, one that could not start, and a spec's own leave nothing to wait for", function()
    local fd, read = slow_fd(500), nil
    truthy(as_lookout(vim.uv.fs_fstat, fd), "answered at once")
    eq(false, pcall(as_lookout, vim.uv.fs_open, world.TMP, "no such mode", 0, function() end))
    vim.uv.fs_read(fd, 2, -1, function(_, bytes)
      read = bytes
    end)
    world.settle(200, 10)
    eq(nil, read, "the spec's own call still waits")
    truthy(vim.wait(3000, function()
      return read ~= nil
    end), "it answered")
    vim.uv.fs_close(fd)
  end)

  it("quit runs what lookout does on Neovim's exit, then restarts it", function()
    local left = 0
    vim.api.nvim_create_autocmd("VimLeavePre", {
      group = vim.api.nvim_create_augroup("lookout_world_spec_quit", {}),
      callback = function()
        left = left + 1
      end,
    })
    world.quit()
    eq(1, left)
    eq(false, (pcall(vim.api.nvim_get_autocmds, { group = "lookout_world_spec_quit" })), "restarted: its group is gone")
  end)

  it("a file call a restart left behind is not waited for by the next testcase", function()
    local fd, read = slow_fd(500), nil
    as_lookout(vim.uv.fs_read, fd, 2, -1, function(_, bytes)
      read = bytes
    end)
    world.restart()
    world.settle(200, 10)
    eq(nil, read, "it still runs")
    truthy(vim.wait(3000, function()
      return read ~= nil
    end), "it ran to its end all the same")
    world.settle(200, 10)
    vim.uv.fs_close(fd)
  end)

  it("a file call a restart left behind runs on, and what lookout starts from its answer ends with its own testcase", function()
    local fd, read, scheduled = slow_fd(300), nil, false
    as_lookout(vim.uv.fs_read, fd, 2, -1, function(_, bytes)
      as_lookout(vim.schedule, function()
        scheduled = true
      end)
      read = bytes
    end)
    world.restart()
    truthy(vim.wait(3000, function()
      return read ~= nil
    end), "it ran to its end")
    vim.wait(50)
    eq(false, scheduled, "work of the old lifetime ran in the next one")
    local own = false
    as_lookout(vim.schedule, function()
      own = true
    end)
    truthy(vim.wait(3000, function()
      return own
    end), "the next lifetime's own work runs")
    vim.uv.fs_close(fd)
  end)

  it("settle does not wait for a spec's own timer", function()
    local mine = assert(vim.uv.new_timer())
    mine:start(60000, 0, function() end)
    world.settle(200, 10)
    mine:close()
  end)

  it("restart drops the callbacks lookout scheduled and stops its timers; a spec's own still run", function()
    local ran = {}
    local function note(what)
      return function()
        ran[#ran + 1] = what
      end
    end
    as_lookout(vim.schedule, note("lookout schedule"))
    local timer = as_lookout(vim.uv.new_timer)
    timer:start(20, 0, note("lookout timer"))
    as_lookout(vim.defer_fn, note("lookout defer_fn"), 20)
    vim.schedule(note("spec schedule"))
    local own = assert(vim.uv.new_timer())
    own:start(20, 0, note("spec timer"))
    world.restart()
    vim.wait(200)
    table.sort(ran)
    eq({ "spec schedule", "spec timer" }, ran)
    truthy(timer:is_closing(), "lookout's timer was closed")
    own:close()
  end)

  it("restart drops the stdout and stderr callbacks of a process lookout started; until then they run", function()
    local function start_echo(got)
      local function collect(stream)
        return function(_, data)
          got[stream] = (got[stream] or "") .. (data or "")
        end
      end
      return as_lookout(vim.system, { "sh", "-c", "sleep 0.2; echo out; echo err >&2" }, {
        text = true,
        stdout = collect("stdout"),
        stderr = collect("stderr"),
      })
    end
    local alive = {}
    eq(0, start_echo(alive):wait().code)
    eq({ stdout = "out\n", stderr = "err\n" }, alive, "a living lookout gets its output")
    local ended = {}
    local obj = start_echo(ended)
    world.restart()
    eq(0, obj:wait().code, "the process ran to its end")
    vim.wait(200) -- what its end would deliver
    eq({}, ended)
  end)

  it("vim.system(cmd, on_exit) from lookout: answered while lookout lives, dropped once a restart ends it", function()
    local exits = {}
    local function note_exit(out)
      exits[#exits + 1] = out.code
    end
    as_lookout(vim.system, { "true" }, note_exit):wait()
    truthy(vim.wait(1000, function()
      return #exits == 1
    end), "answered")
    local obj = as_lookout(vim.system, { "sleep", "0.1" }, note_exit)
    world.restart()
    eq(0, obj:wait().code, "the process ran to its end")
    vim.wait(200)
    eq({ 0 }, exits)
  end)

  it("restart drops what lookout's vim.defer_fn and vim.schedule_wrap queued when their timers fired before it", function()
    local ran = {}
    local function note(what)
      return function()
        ran[#ran + 1] = what
      end
    end
    local deferred = as_lookout(vim.defer_fn, note("lookout defer_fn"), 10)
    local timer = as_lookout(vim.uv.new_timer)
    timer:start(10, 0, as_lookout(vim.schedule_wrap, note("lookout schedule_wrap")))
    truthy(vim.wait(1000, function()
      return not deferred:is_active() and not timer:is_active()
    end), "both timers fired")
    eq({}, ran, "their callbacks are queued, not yet run")
    world.restart()
    vim.wait(200)
    eq({}, ran)
  end)

  it("restart leaves a spec's own processes running, and vim.system(...):wait() works for lookout and the harness", function()
    local exits = {}
    vim.system({ "sleep", "0.2" }, {}, function(out)
      exits[#exits + 1] = out.code
    end)
    local function git_version()
      return vim.system({ "git", "--version" }, { text = true }):wait()
    end
    eq(0, as_lookout(git_version).code)
    world.restart()
    truthy(vim.wait(1000, function()
      return #exits == 1
    end), "the spec's own process ran to its end")
    eq({ 0 }, exits)
    eq(0, git_version().code)
    eq(0, as_lookout(git_version).code)
  end)

  local leaked = {} -- answers lookout's work gave after its testcase ended
  local leaked_log ---@type string  the git shim log of the testcase that left it running

  it("(1 of 2) a testcase may end while lookout's git process is still running", function()
    leaked_log = world.git_log()
    run_slow_git(leaked, 300)
  end)

  it("(2 of 2) the after-each cleanup dropped it: its answer never reaches the next testcase", function()
    vim.env.LOOKOUT_FAKE_GIT_LOG = leaked_log -- the cleanup cleared it; the process still writes there
    truthy(vim.wait(1500 + 1000, function()
      return #world.git_calls("version") == 1
    end), "the process ran to its end")
    vim.wait(200) -- what its end would schedule
    eq({}, leaked)
  end)

  it("reset drains typeahead without executing it: a queued key does not eat the next keys", function()
    vim.api.nvim_feedkeys("A", "ni", false) -- as telescope's Picker:find queues it
    truthy(vim.fn.getchar(1) ~= 0, "queued")
    world.reset()
    eq(0, vim.fn.getchar(1), "drained")
    eq("n", vim.api.nvim_get_mode().mode, "not executed")
    vim.api.nvim_feedkeys("iok\27", "nx", false)
    eq({ "ok" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
  end)
end)

---The window state a plain, fresh testcase starts from.
local function assert_one_plain_window()
  eq(1, #vim.api.nvim_list_tabpages())
  eq({}, vim.fn.gettabvar(1, ""), "no tab-local variable")
  eq(1, #vim.api.nvim_list_wins())
  eq(1, #vim.api.nvim_list_bufs())
  eq({ "" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
  local win = vim.api.nvim_get_current_win()
  eq("", vim.api.nvim_win_get_config(win).relative, "not a floating window")
  eq({ winfixbuf = false, previewwindow = false, scrollbind = false, cursorbind = false }, {
    winfixbuf = vim.wo[win].winfixbuf,
    previewwindow = vim.wo[win].previewwindow,
    scrollbind = vim.wo[win].scrollbind,
    cursorbind = vim.wo[win].cursorbind,
  })
end

---Opens vim-fugitive's :Git blame on a fresh repository's README, leaving the pinned blame split focused.
local function leave_blame_split()
  local r = require("support.repo").new()
  world.use_deps({ "vim-fugitive" })
  vim.cmd.edit(vim.fn.fnameescape(r:path("README.md")))
  vim.cmd("Git blame")
  eq(2, #vim.api.nvim_list_wins(), "the blame split opened")
  truthy(vim.wo.winfixbuf, "fugitive pins the focused blame window")
end

describe("world.reset from whatever windows a testcase left", function()
  it("reset reaches one plain window when the current window is winfixbuf and a preview window", function()
    vim.cmd("vsplit")
    vim.wo.winfixbuf = true
    vim.wo.previewwindow = true
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "pinned" })
    local ok, e = pcall(world.reset)
    eq(true, ok, tostring(e))
    assert_one_plain_window()
  end)

  it("reset reaches one plain window when the current window is a float", function()
    vim.cmd("vsplit")
    vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), true, { relative = "editor", row = 1, col = 1, width = 5, height = 2 })
    vim.wo.winfixbuf = true
    vim.t.lookout_panel = { review = "focused float" }
    local ok, e = pcall(world.reset)
    eq(true, ok, tostring(e))
    assert_one_plain_window()
  end)

  it("reset recovers from a vim-fugitive :Git blame split left focused", function()
    leave_blame_split()
    local ok, e = pcall(world.reset)
    eq(true, ok, tostring(e))
    assert_one_plain_window()
    eq(nil, vim.g.loaded_fugitive, "optional plugins removed")
  end)

  it("reset raises, naming what remains and why, when a window close is blocked", function()
    -- reset's own tab gets a second window, and closing it fails: the end state is not one window.
    local group = vim.api.nvim_create_augroup("world_spec_blocked_close", {})
    vim.api.nvim_create_autocmd("TabNewEntered", { group = group, once = true, command = "vsplit" })
    local real_close = vim.api.nvim_win_close
    vim.api.nvim_win_close = function()
      error("blocked by the testcase")
    end
    local ok, e = pcall(world.reset)
    vim.api.nvim_win_close = real_close
    vim.api.nvim_del_augroup_by_id(group)
    eq(false, ok, "a reset that leaves two windows does not pass")
    truthy(tostring(e):find("world.reset: 1 tabpage and 2 windows remain, not one of each", 1, true), e)
    truthy(tostring(e):find("blocked by the testcase", 1, true), e)
  end)

  it("reset raises, naming the buffer and why, when a buffer delete fails", function()
    local left = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_lines(left, 0, -1, false, { "carried into the next testcase" })
    local real_delete = vim.api.nvim_buf_delete
    vim.api.nvim_buf_delete = function(b, opts)
      if b == left then
        error("delete blocked by the testcase")
      end
      return real_delete(b, opts)
    end
    local ok, e = pcall(world.reset)
    vim.api.nvim_buf_delete = real_delete
    real_delete(left, { force = true })
    eq(false, ok, "a reset that leaves a buffer behind does not pass")
    truthy(tostring(e):find(("world.reset: buffer %d remains besides the fresh one"):format(left), 1, true), e)
    truthy(tostring(e):find(("nvim_buf_delete(%d): "):format(left), 1, true), e)
    truthy(tostring(e):find("delete blocked by the testcase", 1, true), e)
  end)

  it("refuses to load outside tests/run.lua, where no after-each check would run SC-002 or the cleanup", function()
    local script = world.tmpdir("outside") .. "/load_world.lua"
    require("support.files").write(script, ("package.path = %q .. package.path\nrequire('support.world')\n"):format(world.ROOT .. "/tests/?.lua;"))
    local res = require("support.system").run({ vim.v.progpath, "--headless", "--clean", "-l", script }):wait(60000)
    truthy(res.code ~= 0, "loaded without the runner's hook")
    truthy(res.stderr:find("support.world: run specs through tests/run.lua", 1, true), res.stderr)
  end)

  it("the after-each cleanup checks SC-002 after restart() ends lookout's lifetime, and still resets on a failed check", function()
    local r = repo.new()
    local order = {}
    local real_restart = world.restart
    world.restart = function()
      order[#order + 1] = "restart"
      real_restart()
      -- a git mutation landing as lookout's lifetime ends: the check after the restart must see it
      r:query({ "update-ref", "refs/heads/late", "HEAD" })
      order[#order + 1] = "mutated"
    end
    vim.cmd("vsplit")
    local ok, e = pcall(world.cleanup)
    world.restart = real_restart
    eq({ "restart", "mutated" }, order)
    eq(false, ok, "the late mutation fails SC-002")
    truthy(tostring(e):find("SC-002: repository " .. r.dir .. " changed", 1, true), e)
    eq(1, #vim.api.nvim_list_wins(), "reset ran after the failed check")
    eq({}, repo.registered(), "the check cleared the list")
  end)

  it("the after-each cleanup leaves the next testcase clean after a vim-fugitive :Git blame split", function()
    leave_blame_split()
    vim.notify("left behind")
    package.loaded["lookout"] = {}
    local ok, e = pcall(world.cleanup)
    eq(true, ok, tostring(e))
    assert_one_plain_window()
    eq(nil, vim.g.loaded_fugitive, "optional plugins removed")
    eq(0, vim.fn.exists(":Git"))
    eq(nil, package.loaded["lookout"], "lookout restarted")
    eq({}, world.notifications(), "fresh stand-ins")
  end)
end)

describe("world.use_deps (AD-21)", function()
  it("raises for a missing checkout, naming the fetch script", function()
    local ok, e = pcall(world.use_deps, { "no-such.nvim" })
    eq(false, ok)
    truthy(tostring(e):find("tests/deps/no-such.nvim is missing: run scripts/fetch-test-deps.sh", 1, true), e)
  end)

  it("loads pinned plugins onto the runtimepath with their plugin/ files; reset removes them", function()
    eq(false, pcall(require, "telescope"), "no telescope without use_deps")
    world.use_deps({ "plenary.nvim", "telescope.nvim", "vim-fugitive", "relay.nvim" })
    truthy(require("telescope"))
    truthy(require("plenary.path"))
    truthy(require("relay"))
    eq(2, vim.fn.exists(":Telescope"))
    eq(2, vim.fn.exists(":Gdiffsplit"))
    eq(1, vim.g.loaded_fugitive)
    world.use_deps({ "telescope.nvim" }) -- idempotent
    world.reset()
    eq(false, pcall(require, "telescope"))
    eq(false, pcall(require, "relay"))
    eq(0, vim.fn.exists(":Telescope"))
    eq(0, vim.fn.exists(":Gdiffsplit"))
    eq(nil, vim.g.loaded_fugitive)
    for _, p in ipairs(vim.opt.rtp:get()) do
      truthy(not p:find("/tests/deps/", 1, true), p)
    end
  end)

  it("a plugin file that raises (one refusing this Neovim) fails use_deps, and reset still removes the checkout", function()
    -- vim-fugitive's plugin file defines :Git, then raises as a version check would
    local real_source = vim.cmd.source
    rawset(vim.cmd, "source", function(f)
      real_source(f)
      error("fugitive.vim refuses this Neovim")
    end)
    local ok, e = pcall(world.use_deps, { "vim-fugitive" })
    rawset(vim.cmd, "source", nil)
    eq(false, ok)
    truthy(tostring(e):find("fugitive.vim refuses this Neovim", 1, true), e)
    eq(2, vim.fn.exists(":Git"), "what the file did before raising")
    world.reset()
    eq(0, vim.fn.exists(":Git"))
    eq(nil, vim.g.loaded_fugitive)
    for _, p in ipairs(vim.opt.rtp:get()) do
      truthy(not p:find("/tests/deps/", 1, true), p)
    end
  end)
end)
