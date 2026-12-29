-- init.lua (AD-1, AD-15; FR-009): setup, the Session registry, the shared autocmd slots, the :Review and
-- :Lookout dispatch, the public statuses and health_deps.
--
-- Through the real `setup` only (no port overrides exist): the wiring modules setup attaches are stood
-- in with package.preload recorders, so each case sees exactly the deps a wiring module gets and the
-- slots it fills, whichever real wiring modules later phases install. Autocmds are dispatched with
-- nvim_exec_autocmds, commands with nvim_cmd, the loop runs through vim.wait; real git runs behind the
-- shim, vim.notify, vim.ui.*, vim.lsp.buf.hover and os.time are the world's stand-ins.

local driver = require("support.driver")
local world = require("support.world")
local repo = require("support.repo")
local gh = require("support.gh")
local patch = require("support.patch")
local surfaced_by = require("support.defects").surfaced_by

local WIRING = {
  "lookout.wiring.overlay",
  "lookout.wiring.review",
  "lookout.wiring.comments",
  "lookout.wiring.history",
  "lookout.wiring.integrations",
}
local SLUG = { host = "github.com", owner = "lookout", name = "init" }
local DEBOUNCE_MS = 150

---Forgets the wiring modules: no preload stand-in, and no loaded module (stand-in or real) that a
---later `require` would answer instead of the next stand-in.
local function forget_wiring()
  for _, name in ipairs(WIRING) do
    package.preload[name] = nil
    package.loaded[name] = nil
  end
end

after_each_check(forget_wiring)

-- Helpers ----------------------------------------------------------------------------------------------

---Stands in the wiring modules: `attaches[short name]` is that module's attach (the rest attach nothing).
---Any wiring module already loaded (a real one an earlier spec required, or an earlier stand-in) is
---forgotten first, so `require` reaches the stand-in. The review parts and the catch-up, which setup refuses to be
---without, get a provider that is never asked, but for one a stand-in provides and those `unprovided` names. Answers
---the log of attach calls: { name, deps } in call order.
---@param attaches table<string, fun(deps: table)>?
---@param unprovided table<"provide"|"provide_catch_up", true>?
local function stand_in_wiring(attaches, unprovided)
  forget_wiring()
  local provided = vim.deepcopy(unprovided or {})
  local log = {}
  for _, name in ipairs(WIRING) do
    local short = name:match("[^.]+$")
    package.preload[name] = function()
      return {
        attach = function(deps)
          log[#log + 1] = { name = short, deps = deps }
          local reviews = setmetatable({}, { __index = deps.reviews })
          for _, registration in ipairs({ "provide", "provide_catch_up" }) do
            reviews[registration] = function(fn)
              provided[registration] = true
              return deps.reviews[registration](fn)
            end
          end
          if attaches and attaches[short] then
            attaches[short](setmetatable({ reviews = reviews }, { __index = deps }))
          end
          if short == WIRING[#WIRING]:match("[^.]+$") then
            for _, registration in ipairs({ "provide", "provide_catch_up" }) do
              if not provided[registration] then
                deps.reviews[registration](function()
                  error("init_spec: the stand-in " .. registration .. " is never asked")
                end)
              end
            end
          end
        end,
      }
    end
  end
  return log
end

local function lookout()
  return require("lookout")
end

---The deps the first attach got.
local function deps_of(log)
  return truthy(log[1], "no wiring module was attached").deps
end

local function lookout_autocmds()
  local ok, list = pcall(vim.api.nvim_get_autocmds, { group = "lookout" })
  return ok and list or {}
end

local function scratch()
  local b = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(b)
  return b
end

local function lookout_cmd(...)
  vim.api.nvim_cmd({ cmd = "Lookout", args = { ... } }, {})
end

local function has(s, needle)
  return s:find(needle, 1, true) ~= nil
end

---A repository whose `repos` override names SLUG, so its Session chooses it without asking GitHub.
local function github_repo()
  local r = repo.new()
  return r, { repos = { [vim.uv.fs_realpath(r.dir)] = ("%s/%s"):format(SLUG.owner, SLUG.name) } }
end

---The Session's chosen repository once its choice settled (raises on timeout).
local function chosen(session)
  return await(function()
    local choice = session:choice()
    return choice.kind == "chosen" and choice.facts.github.repo
  end, nil, "the Session's repository choice")
end

local function wait_off(session)
  return await(function()
    local s = session:index_state()
    return s.kind == "off" and s
  end, nil, "the Session switched off")
end

-- setup and its configuration -----------------------------------------------------------------------------

describe("setup", function()
  it("parses the options and hands every wiring module, in the declared order, the parsed config", function()
    local log = stand_in_wiring()
    lookout().setup({ max_prs = 7, debounce_ms = 40 })
    eq({ "overlay", "review", "comments", "history", "integrations" }, vim.tbl_map(function(a)
      return a.name
    end, log))
    local expected = require("lookout.core.config").parse({ max_prs = 7, debounce_ms = 40 }).value
    local group = vim.api.nvim_create_augroup("lookout", { clear = false })
    for _, a in ipairs(log) do
      eq(expected, a.deps.config, a.name .. "'s config")
      eq(group, a.deps.augroup, a.name .. "'s augroup")
    end
    eq({}, driver.messages(), "a valid config notifies nothing")
  end)

  it("attaches the stand-ins even over wiring modules an earlier spec left loaded", function()
    for _, name in ipairs(WIRING) do
      package.loaded[name] = {
        attach = function()
          error("the stale " .. name .. " answered instead of its stand-in")
        end,
      }
    end
    local log = stand_in_wiring()
    lookout().setup({})
    eq({ "overlay", "review", "comments", "history", "integrations" }, vim.tbl_map(function(a)
      return a.name
    end, log))
  end)

  it("with an invalid config shows one clean line naming each problem and runs with the defaults", function()
    local log = stand_in_wiring()
    lookout().setup({ max_prs = 0, bogus = true })
    local msgs = driver.messages()
    eq(1, #msgs, vim.inspect(msgs))
    truthy(has(msgs[1], "max_prs") and has(msgs[1], "bogus"), msgs[1])
    eq(nil, msgs[1]:find("\n", 1, true), "one line")
    eq(vim.log.levels.ERROR, world.notifications()[1].level)
    eq(require("lookout.core.config").parse(nil).value, deps_of(log).config, "the defaults")
  end)

  it("is idempotent: the same options again attach nothing twice and leave one set of autocmds and commands", function()
    local log = stand_in_wiring({
      overlay = function(deps)
        deps.on_buf("BufEnter", function() end)
      end,
    })
    lookout().setup({ max_prs = 9 })
    local autocmds = #lookout_autocmds()
    truthy(autocmds > 0, "lookout's autocmds")
    lookout().setup({ max_prs = 9 })
    eq(1, #vim.tbl_filter(function(a)
      return a.name == "overlay"
    end, log), "overlay attached once")
    eq(autocmds, #lookout_autocmds(), "the autocmds")
    truthy(vim.api.nvim_get_commands({}).Review, ":Review")
    truthy(vim.api.nvim_get_commands({}).Lookout, ":Lookout")
  end)

  it("with other options rebuilds: the wiring is attached again with the new config and the old handlers are gone", function()
    local calls = 0
    local log = stand_in_wiring({
      overlay = function(deps)
        deps.on_buf("BufEnter", function()
          calls = calls + 1
        end)
      end,
    })
    lookout().setup({ max_prs = 9 })
    lookout().setup({ max_prs = 11 })
    eq(10, #log, "every module attached again")
    eq(11, log[#log].deps.config.max_prs)
    driver.fire("BufEnter", vim.api.nvim_create_buf(true, false))
    eq(1, calls, "one BufEnter handler")
  end)

  it("with other options closes what the old wiring has open, in attach order, while that setup still stands; the same options close nothing", function()
    local trail = {}
    local function closing(name)
      return function(deps)
        deps.on_replace({
          close = function()
            trail[#trail + 1] = { name, lookout().health_deps().config.max_prs }
          end,
        })
      end
    end
    stand_in_wiring({ overlay = closing("overlay"), review = closing("review") })
    lookout().setup({ max_prs = 9 })
    lookout().setup({ max_prs = 9 })
    eq({}, trail)
    lookout().setup({ max_prs = 11 })
    eq({ { "overlay", 9 }, { "review", 9 } }, trail)
    eq(11, lookout().health_deps().config.max_prs)
  end)

  it("with other options changes nothing while a wiring module refuses to be replaced, and says why in one line", function()
    local closed, why = 0, "a review tab holds unsaved text"
    local function close()
      closed = closed + 1
    end
    local log = stand_in_wiring({
      overlay = function(deps)
        deps.on_replace({ close = close })
      end,
      review = function(deps)
        deps.on_replace({
          refuse = function()
            return why
          end,
          close = close,
        })
      end,
    })
    lookout().setup({ max_prs = 9 })
    local autocmds = #lookout_autocmds()
    lookout().setup({ max_prs = 11 })
    eq(0, closed, "nothing was closed")
    eq(9, lookout().health_deps().config.max_prs)
    eq({ 5, autocmds }, { #log, #lookout_autocmds() }, "attached once, its autocmds in place")
    eq({ "lookout: setup with other options changed nothing: a review tab holds unsaved text" }, driver.messages())
    why = nil
    lookout().setup({ max_prs = 11 })
    eq({ 2, 11 }, { closed, lookout().health_deps().config.max_prs }, "called again, it goes")
  end)

  it("with other options goes on past a close that raises, which surfaces", function()
    stand_in_wiring({
      overlay = function(deps)
        deps.on_replace({
          close = function()
            error("close exploded")
          end,
        })
      end,
    })
    lookout().setup({ max_prs = 9 })
    local surfaced = surfaced_by(function()
      lookout().setup({ max_prs = 11 })
    end)
    eq(1, #surfaced, vim.inspect(surfaced))
    truthy(has(surfaced[1], "close exploded"), surfaced[1])
    eq(11, lookout().health_deps().config.max_prs)
  end)

  it("raises when a wiring module fails to load, naming it", function()
    stand_in_wiring()
    package.preload["lookout.wiring.review"] = function()
      error("boom in review wiring")
    end
    local ok, e = pcall(lookout().setup, {})
    eq(false, ok)
    truthy(has(tostring(e), "boom in review wiring"), tostring(e))
  end)

  it("raises at setup when a wiring module is missing, naming it, never starting without its feature", function()
    stand_in_wiring()
    package.preload["lookout.wiring.integrations"] = nil
    local l = lookout()
    local loaders = package.loaders
    package.loaders = { loaders[1] } -- preload only: the module is not installed
    local ok, e = pcall(l.setup, {})
    package.loaders = loaders
    eq(false, ok, "setup started without lookout.wiring.integrations")
    truthy(has(tostring(e), "lookout.wiring.integrations"), tostring(e))
  end)

  it("seals registration when attach ends: a late registration raises and registers nothing", function()
    local kept
    local log = stand_in_wiring({
      overlay = function(deps)
        kept = deps
      end,
    })
    lookout().setup({})
    truthy(kept, "the overlay attached")
    local ran = false
    local function late()
      ran = true
      return ""
    end
    for name, register in pairs({
      on_buf = function()
        kept.on_buf("BufEnter", late)
      end,
      fill = function()
        kept.fill("focus_gained", "session_refresh", late)
      end,
      review_command = function()
        kept.review_command("refresh", late)
      end,
      lookout_command = function()
        kept.lookout_command("late", late)
      end,
      status = function()
        kept.status("overlay", late)
      end,
    }) do
      local ok, e = pcall(register)
      eq(false, ok, name .. " after attach")
      truthy(has(tostring(e), "during attach"), tostring(e))
    end
    driver.fire("BufEnter", scratch())
    driver.fire("FocusGained")
    lookout_cmd("late")
    eq("", lookout().overlay_status())
    eq(false, ran, "no late handler runs")
    eq(true, deps_of(log).session_for(world.tmpdir("init-sealed")) ~= nil, "the registry stays live")
  end)

  it("binds notify.line, notify.background, on_lost and late-bound os.time, vim.ui.* and vim.lsp.buf.hover", function()
    local log = stand_in_wiring()
    lookout().setup({})
    local deps = deps_of(log)
    deps.notify("a\nb\027c", vim.log.levels.WARN)
    eq("a bc", driver.messages()[1], "one line, the control character stripped")
    local e = { kind = "fetch_failed", from = "github", op = "index", detail = "x" }
    deps.background(e)
    deps.background(e)
    eq(2, #driver.messages(), "background: once per kind")
    deps.on_lost({ "lost one", "lost\ntwo" })
    eq({ "lost one", "lost two" }, vim.list_slice(driver.messages(), 3))

    world.set_time(1234)
    eq(1234, deps.now())
    local selected, opened, hovered
    local real_select, real_open, real_hover = vim.ui.select, vim.ui.open, vim.lsp.buf.hover
    vim.ui.select = function(items)
      selected = items
    end
    vim.ui.open = function(url)
      opened = url
    end
    vim.lsp.buf.hover = function()
      hovered = true
    end
    deps.ui.select({ "x" }, {}, function() end)
    deps.ui.open("https://github.com/lookout/init")
    deps.ui.hover()
    vim.ui.select, vim.ui.open, vim.lsp.buf.hover = real_select, real_open, real_hover
    eq({ "x" }, selected)
    eq("https://github.com/lookout/init", opened)
    eq(true, hovered)
  end)
end)

-- The Session registry ---------------------------------------------------------------------------------

describe("the Session registry", function()
  it("answers nil before setup, then health_deps with the config and session_for", function()
    stand_in_wiring()
    eq(nil, lookout().health_deps())
    lookout().setup({ ttl_s = 30 })
    local deps = truthy(lookout().health_deps())
    eq(30, deps.config.ttl_s)
    truthy(vim.is_callable(deps.session_for))
  end)

  it("keeps one Session per worktree: subdirectories and other spellings share it, a linked worktree has its own", function()
    stand_in_wiring()
    local r, opts = github_repo()
    vim.fn.mkdir(r.dir .. "/src/deep", "p")
    local link = world.tmpdir("init-link") .. "/work"
    assert(vim.uv.fs_symlink(r.dir, link))
    local wt = r:add_worktree("wt")
    lookout().setup(opts)
    local session_for = lookout().health_deps().session_for
    local s = truthy(session_for(r.dir))
    eq(true, s == session_for(r.dir .. "/src/deep"), "a subdirectory")
    eq(true, s == session_for(r.dir .. "/"), "a trailing slash")
    eq(true, s == session_for(link), "a symlink")
    eq(SLUG, chosen(s), "the Session chose with the configured ports")

    local in_wt, wt_ports = session_for(wt.dir)
    eq(false, s == in_wt, "a linked worktree")
    eq(true, in_wt == session_for(wt.dir .. "/"), "kept")
    local _, main_ports = session_for(r.dir)
    eq(true, main_ports.shared == wt_ports.shared, "one repository: what its tabs hold, its fetches and its private checkouts")

    local other = repo.new()
    local s2 = truthy(session_for(other.dir))
    eq(false, s == s2, "another repository, another Session")
    local _, other_ports = session_for(other.dir)
    eq(false, main_ports.shared == other_ports.shared, "another repository shares nothing")
    wait_off(s2)
  end)

  for _, case in ipairs({
    { name = "inside .git", dir = ".git/hooks" },
    { name = "that is removed later", dir = "src/gone", removed = "src" },
  }) do
    it("binds the Session to the worktree's top directory when the first to ask is a directory " .. case.name, function()
      stand_in_wiring()
      local r, opts = github_repo()
      vim.fn.mkdir(r.dir .. "/" .. case.dir, "p")
      lookout().setup(opts)
      local session_for = lookout().health_deps().session_for
      local s = truthy(session_for(r.dir .. "/" .. case.dir))
      if case.removed then
        vim.fn.delete(r.dir .. "/" .. case.removed, "rf")
      end
      eq(true, s == session_for(r.dir), "one Session")
      eq(SLUG, chosen(s))
      eq(vim.uv.fs_realpath(r.dir), s:facts().toplevel)
    end)
  end

  it("answers a Session for a directory outside any repository that switches off quietly, and nil for none", function()
    stand_in_wiring()
    lookout().setup({})
    local session_for = lookout().health_deps().session_for
    local plain = world.tmpdir("init-plain")
    local s = truthy(session_for(plain))
    eq("not_git_repo", wait_off(s).reason.kind)
    eq(true, s == session_for(plain), "kept")
    eq(nil, session_for(plain .. "/missing"), "no such directory")
    eq({}, driver.messages(), "quiet")
  end)

  it("hands wiring modules the same registry, with each Session's own ports", function()
    local log = stand_in_wiring()
    local r, opts = github_repo()
    lookout().setup(opts)
    local s, ports = deps_of(log).session_for(r.dir)
    eq(true, s == lookout().health_deps().session_for(r.dir))
    chosen(s)
    eq(opts.repos, ports.config.repos, "the Session's ports carry the config")
    local _, again = deps_of(log).session_for(r.dir)
    eq(true, ports == again, "one SessionPorts per Session")
  end)
end)

-- When the disk cannot say which repository a directory belongs to (a `.git` pointer or a `commondir`
-- file that cannot be read or names no directory), the directory's Session shares nothing with the
-- repository's others, and the registry writes the cause to that Session's log once, when it makes it.
describe("the Session registry's fallbacks", function()
  ---The registry of a fresh setup whose wiring modules attach nothing.
  ---@return fun(dir: string): lookout.Session?, lookout.LateSessionPorts?
  local function registry()
    stand_in_wiring()
    lookout().setup({})
    return lookout().health_deps().session_for
  end

  ---The lines a Session's log kept.
  ---@param ports lookout.LateSessionPorts
  ---@return string[]
  local function logged(ports)
    return vim.tbl_map(function(n)
      return n.line
    end, ports.log.notes())
  end

  local function any_has(lines, needle)
    return vim.iter(lines):any(function(l)
      return has(l, needle)
    end)
  end

  local write = require("support.files").write

  it("a linked worktree whose commondir cannot be read shares nothing with the repository's others, and its log says why", function()
    local r = repo.new()
    local wt = r:add_worktree("wt")
    local commondir = vim.fs.normalize(r.dir .. "/.git/worktrees/wt/commondir")
    truthy(vim.uv.fs_stat(commondir), "git wrote the worktree's commondir")
    assert(vim.uv.fs_chmod(commondir, tonumber("000", 8)))
    local ok, e = pcall(function()
      local session_for = registry()
      local main, main_ports = session_for(r.dir)
      local split, split_ports = session_for(wt.dir)
      eq(false, main == split)
      eq(false, main_ports.shared == split_ports.shared, "split off the repository's other worktrees")
      eq(true, split == session_for(wt.dir .. "/"), "one Session for the worktree, keyed by its git directory")
      local lines = logged(split_ports)
      eq(1, #vim.tbl_filter(function(l)
        return has(l, "registry:")
      end, lines), vim.inspect(lines))
      truthy(any_has(lines, "commondir") and any_has(lines, "Permission denied"), vim.inspect(lines))
      eq(false, any_has(logged(main_ports), "registry:"), "the repository's own Session logs nothing")
    end)
    vim.uv.fs_chmod(commondir, tonumber("644", 8))
    assert(ok, e)
  end)

  it("a .git file that names no git directory falls back to the directory's own Session, and its log says why", function()
    local dir = world.tmpdir("registry-bad-pointer")
    write(dir .. "/.git", "not a pointer\n")
    local s, ports = registry()(dir)
    truthy(s)
    local lines = logged(ports)
    truthy(any_has(lines, "names no git directory") and any_has(lines, "not a pointer"), vim.inspect(lines))
  end)

  it("a plain repository, its linked worktree and a directory outside any log nothing", function()
    local r = repo.new()
    local wt = r:add_worktree("wt")
    local session_for = registry()
    local s, ports = session_for(r.dir)
    local s2, wt_ports = session_for(wt.dir)
    eq({ false, true }, { s == s2, ports.shared == wt_ports.shared }, "Sessions of one repository")
    eq(false, any_has(logged(ports), "registry:"))
    eq(false, any_has(logged(wt_ports), "registry:"))
    local _, plain = session_for(world.tmpdir("registry-plain"))
    eq(false, any_has(logged(plain), "registry:"))
  end)
end)

-- The shared autocmd slots ----------------------------------------------------------------------------------

describe("autocmd slots", function()
  it("FR-009: an edit runs buf_changed's slots once, in event_order's order, 150 ms after the last edit", function()
    local calls = {}
    local function record(what)
      return function(bufnr)
        calls[#calls + 1] = { what = what, bufnr = bufnr, at = vim.uv.hrtime() }
      end
    end
    -- attached first, but its slot runs second
    stand_in_wiring({
      overlay = function(deps)
        deps.fill("buf_changed", "review", record("review"))
      end,
      review = function(deps)
        deps.fill("buf_changed", "overlay", record("overlay"))
      end,
    })
    lookout().setup({})
    local b = scratch()
    driver.fire("TextChanged", b)
    vim.wait(60)
    local last = vim.uv.hrtime()
    driver.fire("TextChangedI", b)
    eq({}, calls, "the autocmd returned before its handlers ran")
    vim.wait(DEBOUNCE_MS - 40)
    eq({}, calls, "still within the quiet period")
    await(function()
      return #calls == 2
    end, nil, "both slots")
    vim.wait(DEBOUNCE_MS + 50)
    eq({ "overlay", "review" }, vim.tbl_map(function(c)
      return c.what
    end, calls), "once each, overlay first")
    eq({ b, b }, { calls[1].bufnr, calls[2].bufnr })
    truthy((calls[1].at - last) / 1e6 >= DEBOUNCE_MS - 5, ("fired %.0f ms after the last edit"):format((calls[1].at - last) / 1e6))
  end)

  it("debounces each buffer on its own, with config.debounce_ms", function()
    local seen = {}
    stand_in_wiring({
      overlay = function(deps)
        deps.fill("buf_changed", "overlay", function(bufnr)
          seen[#seen + 1] = bufnr
        end)
      end,
    })
    lookout().setup({ debounce_ms = 20 })
    local a, b = scratch(), scratch()
    driver.fire("TextChanged", a)
    driver.fire("TextChanged", b)
    await(function()
      return #seen == 2
    end, 500, "both buffers")
    table.sort(seen)
    eq({ a, b }, seen)
  end)

  it("FocusGained runs session_refresh then review_reload, skipping empty slots", function()
    local calls = {}
    stand_in_wiring({
      overlay = function(deps)
        deps.fill("focus_gained", "review_reload", function()
          calls[#calls + 1] = "review_reload"
        end)
      end,
      history = function(deps)
        deps.fill("focus_gained", "session_refresh", function()
          calls[#calls + 1] = "session_refresh"
        end)
      end,
    })
    lookout().setup({})
    driver.fire("FocusGained")
    eq({ "session_refresh", "review_reload" }, calls)
  end)

  it("runs BufEnter and BufLeave handlers in attach order with the buffer", function()
    local calls = {}
    local function record(what)
      return function(bufnr)
        calls[#calls + 1] = { what, bufnr }
      end
    end
    stand_in_wiring({
      overlay = function(deps)
        deps.on_buf("BufEnter", record("overlay enter"))
        deps.on_buf("BufLeave", record("overlay leave"))
      end,
      review = function(deps)
        deps.on_buf("BufEnter", record("review enter"))
      end,
    })
    lookout().setup({})
    local b = vim.api.nvim_create_buf(true, false)
    driver.fire("BufEnter", b)
    driver.fire("BufLeave", b)
    eq({ { "overlay enter", b }, { "review enter", b }, { "overlay leave", b } }, calls)
  end)

  it("a handler that raises surfaces and keeps none after it from running, in a buffer event and in a trigger's slots", function()
    local ran = {}
    local function raising(name)
      return function()
        ran[#ran + 1] = name
        error(name .. " exploded")
      end
    end
    stand_in_wiring({
      overlay = function(deps)
        deps.on_buf("BufEnter", raising("enter 1"))
        deps.on_buf("BufEnter", raising("enter 2"))
        deps.fill("focus_gained", "session_refresh", raising("focus 1"))
        deps.fill("focus_gained", "review_reload", raising("focus 2"))
      end,
    })
    lookout().setup({})
    local buf = vim.api.nvim_create_buf(true, false)
    local surfaced = surfaced_by(function()
      driver.fire("BufEnter", buf)
      driver.fire("FocusGained")
    end)
    eq({ "enter 1", "enter 2", "focus 1", "focus 2" }, ran)
    eq(4, #surfaced, vim.inspect(surfaced))
  end)

  it("with no handler in any slot, every autocmd still dispatches cleanly", function()
    stand_in_wiring()
    lookout().setup({})
    local b = scratch()
    for _, event in ipairs({ "BufEnter", "BufLeave", "TextChanged", "TextChangedI" }) do
      driver.fire(event, b)
    end
    driver.fire("FocusGained")
    vim.wait(DEBOUNCE_MS + 30)
    eq({}, driver.messages())
  end)
end)

-- :Review and :Lookout ----------------------------------------------------------------------------------

describe(":Review dispatch", function()
  it("parses the arguments and calls the handler of the command's kind with the current directory's Session", function()
    local got = {}
    local log = stand_in_wiring({
      overlay = function(deps)
        deps.review_command("refresh", function(command, session, ports)
          got[#got + 1] = { command = command, session = session, ports = ports }
        end)
      end,
    })
    local r, opts = github_repo()
    vim.api.nvim_set_current_dir(r.dir)
    lookout().setup(opts)
    driver.review("refresh")
    await(function()
      return #got == 1
    end, nil, "the refresh handler")
    local s, ports = deps_of(log).session_for(r.dir)
    eq({ kind = "refresh" }, got[1].command)
    eq(true, got[1].session == s, "the cwd's Session")
    eq(true, got[1].ports == ports, "its ports")
  end)

  it("waits for the repository choice, so a PR URL of the chosen repository opens that PR", function()
    local got = {}
    stand_in_wiring({
      review = function(deps)
        deps.review_command("open", function(command)
          got[#got + 1] = command
        end)
      end,
    })
    local r, opts = github_repo()
    vim.api.nvim_set_current_dir(r.dir)
    lookout().setup(opts)
    driver.review("https://github.com/lookout/init/pull/142")
    await(function()
      return #got == 1
    end, nil, "the open handler")
    eq({ kind = "open", request = { kind = "pr", number = 142 } }, got[1])
  end)

  it("after a failed repository choice a PR URL shows why the choice failed, as a PR number does, and invalid arguments the usage line; other commands still dispatch", function()
    local got = {}
    stand_in_wiring({
      review = function(deps)
        deps.review_command("open", function(command)
          got[#got + 1] = command
        end)
        deps.review_command("refresh", function(command)
          got[#got + 1] = command
        end)
      end,
    })
    local plain = world.tmpdir("init-review-unchosen")
    vim.api.nvim_set_current_dir(plain)
    lookout().setup({})
    wait_off(lookout().health_deps().session_for(plain)) -- not_git_repo: the choice failed
    for i, args in ipairs({ "https://github.com/lookout/init/pull/142", "142", "frobnicate" }) do
      driver.review(args)
      local msg = await(function()
        return driver.messages()[i]
      end, nil, "the line of :Review " .. args)
      truthy(has(msg, args == "frobnicate" and ":Review [" or "is not inside a git repository"), args .. ": " .. msg)
    end
    driver.review("refresh")
    await(function()
      return #got == 1
    end, nil, "the refresh handler")
    eq({ { kind = "refresh" } }, got, "the PR URL reached no handler")
    eq(3, #driver.messages(), vim.inspect(driver.messages()))
  end)

  it("accepts a PR URL of the repository a later refresh chose after the first choice failed", function()
    local got = {}
    stand_in_wiring({
      review = function(deps)
        deps.review_command("open", function(command)
          got[#got + 1] = command
        end)
      end,
    })
    local r = repo.new({ register = false })
    r:git({ "remote", "set-url", "origin", ("https://github.com/%s/%s.git"):format(SLUG.owner, SLUG.name) })
    repo.register(r)
    gh.scenario({
      responses = {
        ["repo view"] = { { stderr = "HTTP 502: Bad Gateway\n", exit = 1 }, { stdout = { parent = vim.NIL } } },
        LookoutOpenPrs = {
          stdout = { data = { repository = { pullRequests = { totalCount = 0, pageInfo = { hasNextPage = false, endCursor = vim.NIL }, nodes = {} } } } },
          repeats = true,
        },
      },
    })
    vim.api.nvim_set_current_dir(r.dir)
    lookout().setup({})
    local s = lookout().health_deps().session_for(r.dir)
    await(function()
      return s:index_state().kind == "failing"
    end, nil, "the failed fork-parent read")
    driver.review("https://github.com/lookout/init/pull/142")
    await(function()
      return vim.iter(driver.messages()):any(function(m)
        return has(m, "HTTP 502")
      end)
    end, nil, "why no repository is chosen")
    eq({}, got)

    local refreshed
    s:refresh("manual", function(answer)
      refreshed = answer
    end)
    eq("fresh", await(function()
      return refreshed
    end, nil, "the refresh that chose").value.kind)
    driver.review("https://github.com/lookout/init/pull/142")
    await(function()
      return #got == 1
    end, nil, "the open handler")
    eq({ kind = "open", request = { kind = "pr", number = 142 } }, got[1])
  end)

  it("opens a review once a refresh chose the repository, though that refresh could not read the open PRs", function()
    local got = {}
    stand_in_wiring({
      review = function(deps)
        deps.review_command("open", function(command)
          got[#got + 1] = command
        end)
      end,
    })
    local r = repo.new({ register = false })
    r:git({ "remote", "set-url", "origin", ("https://github.com/%s/%s.git"):format(SLUG.owner, SLUG.name) })
    repo.register(r)
    local down = { stderr = "HTTP 502: Bad Gateway\n", exit = 1, repeats = true }
    gh.scenario({
      responses = {
        ["repo view"] = { { stderr = "HTTP 502: Bad Gateway\n", exit = 1 }, { stdout = { parent = vim.NIL } } },
        LookoutOpenPrs = down,
      },
    })
    vim.api.nvim_set_current_dir(r.dir)
    lookout().setup({})
    local s = lookout().health_deps().session_for(r.dir)
    await(function()
      return s:choice().kind == "failed"
    end, nil, "the failed fork-parent read")
    local refreshed
    s:refresh("manual", function(answer)
      refreshed = answer
    end)
    eq(false, await(function()
      return refreshed
    end, nil, "the refresh").ok, "precondition: no index")
    eq("chosen", s:choice().kind, "precondition: the repository chosen")
    local said = #driver.messages()
    driver.review("142")
    await(function()
      return #got == 1 or #driver.messages() > said
    end, nil, "the open handler, or a refusal")
    eq({ { kind = "open", request = { kind = "pr", number = 142 } } }, got, vim.inspect(driver.messages()))
  end)

  it("runs every command that waited for the repository choice, though the handler of one before it raises", function()
    local got = {}
    stand_in_wiring({
      review = function(deps)
        deps.review_command("open", function(command)
          got[#got + 1] = command.request.number
          error("open exploded on " .. command.request.number)
        end)
      end,
    })
    local r, opts = github_repo()
    vim.api.nvim_set_current_dir(r.dir)
    lookout().setup(opts)
    local surfaced = surfaced_by(function()
      driver.review("1")
      driver.review("2")
      eq({}, got, "precondition: both wait for the choice")
      await(function()
        return #got == 2
      end, nil, "both handlers")
    end)
    eq({ 1, 2 }, got)
    eq(2, #surfaced, vim.inspect(surfaced))
    truthy(has(surfaced[1], "open exploded on 1") and has(surfaced[2], "open exploded on 2"), vim.inspect(surfaced))
    local _, ports = lookout().health_deps().session_for(r.dir)
    local noted = vim.inspect(ports.log.notes())
    truthy(has(noted, "open exploded on 1") and has(noted, "open exploded on 2"), noted)
  end)

  it("FR-022: shows one usage line for invalid arguments and calls no handler", function()
    local called = false
    stand_in_wiring({
      review = function(deps)
        deps.review_command("open", function()
          called = true
        end)
      end,
    })
    vim.api.nvim_set_current_dir(world.tmpdir("init-review-plain"))
    lookout().setup({})
    driver.review("frobnicate")
    local msg = await(function()
      return driver.messages()[1]
    end, nil, "the usage line")
    vim.wait(50)
    eq(1, #driver.messages(), vim.inspect(driver.messages()))
    truthy(has(msg, ":Review [") and has(msg, "since") and has(msg, "worktree"), msg)
    eq(false, called)
  end)

  it("names a command no wiring module handles yet", function()
    stand_in_wiring()
    vim.api.nvim_set_current_dir(world.tmpdir("init-review-unhandled"))
    lookout().setup({})
    driver.review("close")
    local msg = await(function()
      return driver.messages()[1]
    end, nil, "the line")
    truthy(has(msg, ":Review close"), msg)
  end)

  it("raises when two wiring modules claim one command kind, or one claims invalid", function()
    stand_in_wiring({
      overlay = function(deps)
        deps.review_command("refresh", function() end)
      end,
      review = function(deps)
        deps.review_command("refresh", function() end)
      end,
    })
    eq(false, (pcall(lookout().setup, {})))
    package.loaded["lookout"] = nil
    stand_in_wiring({
      overlay = function(deps)
        deps.review_command("invalid", function() end)
      end,
    })
    eq(false, (pcall(lookout().setup, {})))
  end)
end)

describe(":Lookout dispatch", function()
  it("runs the registered subcommand", function()
    local ran = 0
    stand_in_wiring({
      overlay = function(deps)
        deps.lookout_command("log", function()
          ran = ran + 1
        end)
      end,
    })
    lookout().setup({})
    lookout_cmd("log")
    eq(1, ran)
    eq({}, driver.messages())
  end)

  it("shows one usage line naming the subcommands for an unknown or missing one", function()
    stand_in_wiring({
      overlay = function(deps)
        deps.lookout_command("log", function() end)
      end,
    })
    lookout().setup({})
    lookout_cmd("frob")
    lookout_cmd()
    local msgs = driver.messages()
    eq(2, #msgs, vim.inspect(msgs))
    for _, m in ipairs(msgs) do
      truthy(has(m, ":Lookout") and has(m, "log"), m)
    end
  end)
end)

-- Public statuses ---------------------------------------------------------------------------------------

describe("statuses", function()
  it("answer the empty string before setup and while no wiring module provides them", function()
    stand_in_wiring()
    eq("", lookout().overlay_status())
    eq("", lookout().review_status())
    lookout().setup({})
    eq("", lookout().overlay_status())
    eq("", lookout().review_status())
  end)

  it("answer what the providing wiring module reports at each call", function()
    local count = 3
    stand_in_wiring({
      overlay = function(deps)
        deps.status("overlay", function()
          return ("⎇ %d PRs"):format(count)
        end)
      end,
      review = function(deps)
        deps.status("review", function()
          return "#142 3/7 viewed"
        end)
      end,
    })
    lookout().setup({})
    eq("⎇ 3 PRs", lookout().overlay_status())
    count = 4
    eq("⎇ 4 PRs", lookout().overlay_status())
    eq("#142 3/7 viewed", lookout().review_status())
  end)

  it("raises on a second provider or an unknown status", function()
    stand_in_wiring({
      overlay = function(deps)
        deps.status("overlay", function()
          return ""
        end)
      end,
      review = function(deps)
        deps.status("overlay", function()
          return ""
        end)
      end,
    })
    eq(false, (pcall(lookout().setup, {})))
    package.loaded["lookout"] = nil
    stand_in_wiring({
      overlay = function(deps)
        deps.status("tab", function()
          return ""
        end)
      end,
    })
    eq(false, (pcall(lookout().setup, {})))
  end)
end)

-- deps.on_session -------------------------------------------------------------------------------------------

describe("deps.on_session", function()
  it("runs fn for every Session the registry already holds, then once for each one it makes later", function()
    local seen = {}
    local function record(who)
      return function(session, ports)
        seen[#seen + 1] = { who = who, session = session, ports = ports }
      end
    end
    local r1, r2 = repo.new(), repo.new()
    local made ---@type table?
    local log = stand_in_wiring({
      overlay = function(deps)
        made = { deps.session_for(r1.dir) } -- a Session made during attach, before anyone subscribed
        deps.on_session(record("overlay"))
      end,
      review = function(deps)
        deps.on_session(record("review"))
      end,
    })
    lookout().setup({})
    local s1, p1 = made[1], made[2]
    eq({ "overlay", "review" }, vim.tbl_map(function(c)
      return c.who
    end, seen), "the Session held at registration replayed to each subscriber")
    eq(true, seen[1].session == s1 and seen[1].ports == p1, "with its own ports")

    local s2, p2 = deps_of(log).session_for(r2.dir)
    eq(4, #seen, "the new Session handed to both, once each")
    eq({ "overlay", "review" }, { seen[3].who, seen[4].who }, "in registration order")
    eq(true, seen[3].session == s2 and seen[4].session == s2 and seen[3].ports == p2)
    deps_of(log).session_for(r1.dir)
    deps_of(log).session_for(r2.dir)
    eq(4, #seen, "a Session met again is not handed again")
    wait_off(s1)
    wait_off(s2)
  end)
end)

-- Registration errors ----------------------------------------------------------------------------------------

describe("registration errors", function()
  local HERE = debug.getinfo(1, "S").short_src

  ---setup's error when the overlay stand-in's attach runs `misregister(deps)`.
  ---It also proves this call's `misregister` ran, not one a cached stand-in kept from an earlier call.
  local function setup_error(name, misregister)
    local ran = false
    stand_in_wiring({
      overlay = function(deps)
        ran = true
        misregister(deps)
      end,
    })
    package.loaded["lookout"] = nil
    local ok, e = pcall(lookout().setup, {})
    eq(false, ok, name .. ": setup raises")
    truthy(ran, name .. ": this call's misregister ran")
    return tostring(e)
  end

  it("name the wiring module that misregistered, at its line, never init's wrapper", function()
    local noop = function() end
    for name, misregister in pairs({
      ["a second :Review handler"] = function(deps)
        deps.review_command("refresh", noop)
        deps.review_command("refresh", noop)
      end,
      ["an unknown :Review kind"] = function(deps)
        deps.review_command("invalid", noop)
      end,
      ["an unknown buffer event"] = function(deps)
        deps.on_buf("CursorMoved", noop)
      end,
      ["a slot its trigger does not declare"] = function(deps)
        deps.fill("buf_changed", "session_refresh", noop)
      end,
      ["an unknown trigger"] = function(deps)
        deps.fill("cursor_moved", "overlay", noop)
      end,
      ["an unknown status"] = function(deps)
        deps.status("tab", noop)
      end,
      ["a second :Lookout subcommand"] = function(deps)
        deps.lookout_command("log", noop)
        deps.lookout_command("log", noop)
      end,
      ["a second kept_checkouts provider"] = function(deps)
        deps.kept_checkouts(noop)
        deps.kept_checkouts(noop)
      end,
      ["a second review provider"] = function(deps)
        deps.reviews.provide(noop)
        deps.reviews.provide(noop)
      end,
      ["a second catch-up provider"] = function(deps)
        deps.reviews.provide_catch_up(noop)
        deps.reviews.provide_catch_up(noop)
      end,
    }) do
      local e = setup_error(name, misregister)
      truthy(vim.startswith(e, HERE .. ":"), ("%s: names the caller (%s), got: %s"):format(name, HERE, e))
      eq(nil, e:find("lookout/init.lua", 1, true), name .. ": not init's own line: " .. e)
    end
  end)

  it("name the caller of a registration made after attach", function()
    local kept
    stand_in_wiring({
      overlay = function(deps)
        kept = deps
      end,
    })
    lookout().setup({})
    for name, late in pairs({
      on_session = function()
        kept.on_session(function() end)
      end,
      on_buf = function()
        kept.on_buf("BufEnter", function() end)
      end,
      on_parts = function()
        kept.reviews.on_parts(function() end)
      end,
      provide = function()
        kept.reviews.provide(function() end)
      end,
    }) do
      local ok, e = pcall(late)
      eq(false, ok, name)
      truthy(vim.startswith(tostring(e), HERE .. ":") and has(tostring(e), "during attach"), name .. ": " .. tostring(e))
    end
  end)
end)

-- The review seam ------------------------------------------------------------------------------------------

describe("deps.reviews", function()
  it("parts builds a Session's parts once, through the one provider, and runs every on_parts fn in attach order before answering", function()
    local built, seen = {}, {}
    local log = stand_in_wiring({
      review = function(deps)
        deps.reviews.provide(function(session, ports)
          built[#built + 1] = session
          return { session = session, ports = ports, tag = "parts" }
        end)
      end,
      comments = function(deps)
        deps.reviews.on_parts(function(parts)
          seen[#seen + 1] = { who = "comments", parts = parts }
        end)
      end,
      history = function(deps)
        deps.reviews.on_parts(function(parts)
          seen[#seen + 1] = { who = "history", parts = parts }
        end)
      end,
    })
    local r = repo.new()
    lookout().setup({})
    local deps = deps_of(log)
    local s, ports = deps.session_for(r.dir)
    eq(0, #built, "nothing is built before its first use")
    local parts = deps.reviews.parts(s, ports)
    eq("parts", parts.tag)
    eq(true, parts.session == s and parts.ports == ports, "built over the Session and its ports")
    eq({ "comments", "history" }, vim.tbl_map(function(x)
      return x.who
    end, seen), "every subscriber ran, in attach order, before parts answered")
    eq(true, seen[1].parts == parts and seen[2].parts == parts)
    eq(true, deps.reviews.parts(s, ports) == parts, "the same parts again")
    eq(1, #built, "built once")
    eq(2, #seen, "subscribers ran once")
    wait_off(s)
  end)

  it("an on_parts or on_session fn that raises keeps none after it from running, and surfaces", function()
    local ran = {}
    local function raising(name)
      return function()
        ran[#ran + 1] = name
        error(name .. " exploded")
      end
    end
    local log = stand_in_wiring({
      review = function(deps)
        deps.reviews.provide(function(session)
          return { session = session }
        end)
        deps.on_session(raising("session 1"))
        deps.reviews.on_parts(raising("parts 1"))
      end,
      comments = function(deps)
        deps.on_session(raising("session 2"))
        deps.reviews.on_parts(raising("parts 2"))
      end,
    })
    local r = repo.new()
    lookout().setup({})
    local s, parts
    local ports
    local surfaced = surfaced_by(function()
      s, ports = deps_of(log).session_for(r.dir)
      parts = deps_of(log).reviews.parts(s, ports)
    end)
    eq({ "session 1", "session 2", "parts 1", "parts 2" }, ran)
    eq(4, #surfaced, vim.inspect(surfaced))
    local noted = table.concat(vim.tbl_map(function(n)
      return n.line
    end, ports.log.notes()), "\n")
    for _, what in ipairs(ran) do
      truthy(has(noted, what), what .. " is not in the Session's log: " .. noted)
    end
    eq(true, parts.session == s, "parts answers all the same")
    wait_off(s)
  end)

  it("on_parts replays the parts built before it registered", function()
    local seen = {}
    local early
    local r = repo.new()
    stand_in_wiring({
      review = function(deps)
        deps.reviews.provide(function(session)
          return { session = session }
        end)
        local s, ports = deps.session_for(r.dir)
        early = deps.reviews.parts(s, ports) -- built during attach, before comments subscribes
      end,
      comments = function(deps)
        deps.reviews.on_parts(function(parts)
          seen[#seen + 1] = parts
        end)
      end,
    })
    lookout().setup({})
    eq(1, #seen, "replayed once")
    eq(true, seen[1] == early)
    wait_off(early.session)
  end)

  it("setup raises when no wiring module provides the review parts, or the catch-up, and lookout is not started", function()
    for registration, what in pairs({ provide = "the review parts", provide_catch_up = "the catch-up" }) do
      stand_in_wiring(nil, { [registration] = true })
      local ok, e = pcall(lookout().setup, {})
      eq(false, ok, registration)
      truthy(has(tostring(e), "no wiring module provides " .. what), tostring(e))
      eq(nil, lookout().health_deps(), "not started")
    end
  end)

  it("of_tab answers the parts whose Review holds the tab, with its handle, and tabs every review tab, across Sessions", function()
    local held = {} ---@type table<table, table<integer, table>>  each Session's tabs, with their handles
    local log = stand_in_wiring({
      review = function(deps)
        deps.reviews.provide(function(session)
          return {
            session = session,
            review = {
              handle = function(_, tab) return held[session][tab] end,
              tabs = function() return vim.tbl_keys(held[session]) end,
            },
          }
        end)
      end,
    })
    local one, two = repo.new(), repo.new()
    lookout().setup({})
    local deps = deps_of(log)
    eq({}, deps.reviews.tabs(), "nothing is built yet")
    local s1, p1 = deps.session_for(one.dir)
    local s2, p2 = deps.session_for(two.dir)
    held[s1], held[s2] = { [11] = { tab = 11 } }, { [21] = { tab = 21 }, [22] = { tab = 22 } }
    local parts1, parts2 = deps.reviews.parts(s1, p1), deps.reviews.parts(s2, p2)
    local open = deps.reviews.tabs()
    table.sort(open)
    eq({ 11, 21, 22 }, open)
    for tab, parts in pairs({ [11] = parts1, [22] = parts2 }) do
      local got, handle = deps.reviews.of_tab(tab)
      truthy(rawequal(parts, got), tab)
      eq(tab, handle.tab)
    end
    eq(nil, deps.reviews.of_tab(12))
    held[s1][11] = nil
    eq(nil, deps.reviews.of_tab(11), "asked at each call")
    wait_off(s1)
    wait_off(s2)
  end)

  it("AS-060: catch_up forwards to the CatchUpFn the provider gives for the Session, looked up at each call", function()
    local version = 1
    local log = stand_in_wiring({
      history = function(deps)
        deps.reviews.provide_catch_up(function(session)
          local v = version
          return function(request, cb)
            cb({ ok = true, value = { session = session, request = request, version = v } })
          end
        end)
      end,
    })
    local r = repo.new()
    lookout().setup({})
    local s = deps_of(log).session_for(r.dir)
    local answers = {}
    deps_of(log).reviews.catch_up(s, { branch = "main" }, function(a)
      answers[#answers + 1] = a
    end)
    version = 2
    deps_of(log).reviews.catch_up(s, { branch = "main", from = "abc" }, function(a)
      answers[#answers + 1] = a
    end)
    eq(2, #answers)
    eq(true, answers[1].value.session == s, "the Session's CatchUpFn")
    eq({ branch = "main" }, answers[1].value.request)
    eq({ 1, 2 }, { answers[1].value.version, answers[2].value.version }, "the provider is asked at each call")
    wait_off(s)
  end)
end)

-- deps.chosen ------------------------------------------------------------------------------------------------

describe("deps.chosen", function()
  it("runs fn with the current directory's Session and ports once its repository is chosen", function()
    local got
    local log = stand_in_wiring()
    local r, opts = github_repo()
    vim.api.nvim_set_current_dir(r.dir)
    lookout().setup(opts)
    deps_of(log).chosen(function(session, ports)
      got = { session = session, ports = ports, repo = session:facts().github.repo }
    end)
    await(function()
      return got
    end, nil, "fn after the choice")
    local s, ports = deps_of(log).session_for(r.dir)
    eq(true, got.session == s and got.ports == ports)
    eq(SLUG, got.repo)
  end)

  it("shows a failed repository choice in one line and runs nothing", function()
    local ran = false
    local log = stand_in_wiring()
    local plain = world.tmpdir("init-chosen-plain")
    vim.api.nvim_set_current_dir(plain)
    lookout().setup({})
    deps_of(log).chosen(function()
      ran = true
    end)
    local msg = await(function()
      return driver.messages()[1]
    end, nil, "the failure line")
    truthy(has(msg:lower(), "git"), msg)
    vim.wait(50)
    eq(1, #driver.messages(), vim.inspect(driver.messages()))
    eq(false, ran)
  end)
end)
