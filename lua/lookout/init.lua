-- lookout: the public face and composition root (AD-1, AD-15; FR-009).
--
--   setup(opts)        parses opts (core/config); an invalid config shows one line and runs with the
--                      defaults. Builds the Session registry over the real ports (shell/ports; no
--                      overrides exist), lookout's autocmds and its :Review and :Lookout commands, then
--                      calls attach(deps) of every wiring module in WIRING, in that order. The same
--                      config again changes nothing; another config replaces all of it: what the old
--                      wiring has open is closed (deps.on_replace: its review tabs, said in one line),
--                      then everything is built again, with a fresh registry, and the wiring attached
--                      again. A wiring module may refuse to be replaced (unsaved text in a review tab):
--                      one line says why, and the running setup stays whole.
--   health_deps()      { config, session_for, kept_checkouts } once setup ran, else nil (health.lua);
--                      kept_checkouts answers what the wiring module that keeps private checkouts
--                      registered, {} while none did.
--   overlay_status()   what wiring/overlay reports, "" until it does; review_status() likewise.
--
-- The registry keeps one Session per worktree, keyed by its git directory (ADR-0032): HEAD, the toplevel and
-- the user's files are the worktree's own. The Sessions of one repository share a lookout.RepoShare, kept per
-- git common directory. Both are found on disk from the directory (`.git`, a `gitdir:` pointer, `commondir`);
-- a directory outside any repository gets a Session of its own, which switches off quietly (not_git_repo). A
-- `.git` pointer or a `commondir` file that cannot be read or names no directory gives the directory a Session
-- that shares nothing, and the registry writes why to that Session's log (:Lookout log). Each Session has its
-- own SessionPorts (ports.session_ports, bound late to its directory and repository). deps.on_session(fn)
-- runs fn for every Session the registry holds and for each one it makes from then on, as it makes it,
-- whatever first asked for it (a buffer, FocusGained, a :Review command, health).
--
-- Autocmds, all in the augroup "lookout": BufEnter and BufLeave run the handlers wiring modules
-- registered, in attach order; the triggers of core/event_order run its slots in its order, skipping
-- empty ones: TextChanged/TextChangedI per buffer once config.debounce_ms (150 ms) passed after its
-- last edit, FocusGained at once. Every callback returns at once: handlers start work, never wait on it.
-- One that raises surfaces (async.surfacing) and keeps no other from running: so for these handlers, what waits
-- on a Session's repository choice, and the on_session and on_parts functions.
--
-- :Review <args> waits for the current directory's Session to answer its first repository choice, then
-- parses the arguments with core/target (a PR URL must name the chosen repository; while that choice failed
-- and no refresh has chosen since, which Session:choice says at each command, any PR URL parses) and calls the
-- handler of the command's kind; `invalid` shows its usage line. While no repository is chosen only `refresh`
-- (whose refresh chooses again) and `close` (a review tab's own) reach their handler: any other kind shows the
-- choice's failure in one line, so a handler that reads the Session's facts or objects always has them.
-- deps.open_review(request, at) is `:Review` opening `request` with no parsing: the `open` handler gets
-- `at` (a file and line to open the review at) as its fourth argument, which is how review:open reaches
-- the peek's `o` (AD-1). :Lookout <name> runs that subcommand.
--
-- deps.chosen(fn) runs fn with the current directory's Session once its repository is chosen, as :Review
-- waits for it; a failed choice is shown in one line instead (a key that needs the repository, <leader>rb).
--
-- deps.reviews is the one seam between the review wiring and the wiring after it (AD-1: orchestrators
-- never require each other). One module provides each Session's lookout.ReviewParts (wiring/review:
-- its Review, review keys, Store and pane), built at the Session's first `parts` call; every on_parts
-- subscriber (wiring/comments, wiring/history) runs with them, in attach order, before `parts` answers,
-- so a subscriber's review:on_open is in place before the first tab opens. One module provides each
-- Session's catch-up (wiring/history); `catch_up` asks it at each call, so the Targets built inside the
-- parts reach History's catch-up without either module requiring the other.
--
-- deps.placements is orchestrator/placements' constructor, for the wiring that builds Review: an
-- orchestrator requires no other (AD-1), so Review is given it and builds one Placements per tab.
--
-- A wiring module registers (on_session, on_buf, on_replace, fill, review_command, lookout_command, status,
-- kept_checkouts, reviews.provide, reviews.on_parts, reviews.provide_catch_up) during its attach only:
-- once every attach returned, a registration raises. A registration's error names the wiring module's
-- line that made it. The other deps stay live.
--
-- Notifying is shell/notify's: wiring modules get notify.line, notify.background and on_lost (notify.line
-- per line), and os.time, vim.ui.* and vim.lsp.buf.hover looked up at each call, so a stand-in replaces
-- the UI boundary, never a lookout port.

local async = require("lookout.async")
local config = require("lookout.core.config")
local buffers = require("lookout.shell.buffers")
local event_order = require("lookout.core.event_order")
local notify = require("lookout.shell.notify")
local placements = require("lookout.orchestrator.placements")
local ports = require("lookout.shell.ports")
local result = require("lookout.core.result")
local Session = require("lookout.orchestrator.session")
local target = require("lookout.core.target")

local M = {}

---The wiring modules, attached in this order. Each is part of lookout: one that cannot be loaded
---(missing, renamed, a broken install) raises at setup, naming it, so lookout never starts without its
---feature.
local WIRING = {
  "lookout.wiring.overlay",
  "lookout.wiring.review",
  "lookout.wiring.comments",
  "lookout.wiring.history",
  "lookout.wiring.integrations",
}

local AUGROUP = "lookout"

---@alias lookout.BufEvent "BufEnter" | "BufLeave"
---@alias lookout.StatusKind "overlay" | "review"
---@alias lookout.ReviewCommandKind "open" | "pick" | "worktree" | "refresh" | "close" | "done"
---Where a review opens: a file and a line in it (the peek's `o`).
---@alias lookout.ReviewAt { path: lookout.RepoPath, line: integer }
---`at` reaches only the `open` handler, and only from deps.open_review.
---@alias lookout.ReviewHandler fun(command: lookout.ReviewCommand, session: lookout.Session, ports: lookout.LateSessionPorts, at: lookout.ReviewAt?)

local BUF_EVENTS = { "BufEnter", "BufLeave" }
local STATUS_KINDS = { overlay = true, review = true }
---lookout.ReviewCommand's kinds a wiring module handles; `invalid` is answered here.
local REVIEW_KINDS = { open = true, pick = true, worktree = true, refresh = true, close = true, done = true }
---The kinds whose handler runs while no repository is chosen: a refresh chooses again; close acts on the
---review tab it runs in, whatever the current directory.
local RUN_UNCHOSEN = { refresh = true, close = true }

---vim.ui and the LSP hover, looked up at each call.
---@class lookout.UiPorts
---@field select fun(items: any[], opts: table, on_choice: fun(item: any?, idx: integer?))
---@field open fun(url: string)
---@field hover fun()

---Where a comment key pressed now acts in a review tab: the file the pane shows, the side and window it
---was pressed in (the pane's head window when pressed in the panel) and that window's cursor line.
---`base` is the commit the pane's base side shows.
---@class lookout.PanePlace
---@field path lookout.RepoPath
---@field base lookout.Sha
---@field side lookout.Side
---@field win integer
---@field line integer

---The review tab's file pane as Comments' wiring reaches it.
---@class lookout.ReviewPane
---@field signs lookout.SignsView
---@field jump_sign fun(tab: integer, dir: 1|-1, count: integer)   ]t / [t
---@field place fun(tab: integer): lookout.PanePlace?               nil: the tab's pane shows no file
---@field line_map fun(tab: integer): (fun(line: integer): integer)?   where a line of the version shown is in the head window's buffer now; nil as for `place`

---One Session's review machinery, as the module that provides it builds it (deps.reviews).
---@class lookout.ReviewParts
---@field session lookout.Session
---@field ports lookout.LateSessionPorts
---@field review lookout.ReviewOrchestrator
---@field keys lookout.ReviewKeysPort                 the review tab's keys: an action's one handler, and its Visual-mode twin's
---@field store lookout.HistoryStorePort              the Session's one Store, as History reads its commit-prs cache
---@field pane lookout.ReviewPane

---The seam between the review wiring and the wiring after it (see the header). provide, on_parts and
---provide_catch_up register during attach only; parts and catch_up raise while nothing provides them.
---@class lookout.ReviewSeam
---@field provide fun(build: fun(session: lookout.Session, ports: lookout.LateSessionPorts): lookout.ReviewParts)   one module
---@field on_parts fun(fn: fun(parts: lookout.ReviewParts))   fn for the parts built so far, then for each Session's as it is built
---@field parts fun(session: lookout.Session, ports: lookout.LateSessionPorts): lookout.ReviewParts   built at the Session's first call (its repository chosen)
---@field provide_catch_up fun(of: fun(session: lookout.Session): lookout.CatchUpFn)   one module
---@field catch_up fun(session: lookout.Session, request: lookout.CatchUpRequest, cb: lookout.Callback<lookout.SinceLastLookTarget>)   the provider's, asked at each call

---What a wiring module does as another setup replaces the one it was attached by.
---@class lookout.OnReplace
---@field refuse (fun(): string?)?   why it cannot be closed now; asked of every module before any is closed
---@field close fun()                 lets go of what it has open; runs while the old setup still stands

---What setup hands every wiring module's attach (AD-1). on_session, on_buf, on_replace, fill, review_command,
---lookout_command, status, kept_checkouts and reviews' registrations raise once every attach returned.
---@class lookout.WiringDeps
---@field config lookout.Config
---@field augroup integer        lookout's autocmd group: a wiring module's own autocmds go here
---@field session_for fun(dir: string): lookout.Session?, lookout.LateSessionPorts?  nil: no such directory
---@field notify lookout.NotifyFn
---@field background lookout.BackgroundFn
---@field on_lost fun(lines: string[])   StoreOpts.on_lost: each line through notify.line
---@field now fun(): integer             os.time
---@field ui lookout.UiPorts
---@field open_review fun(request: lookout.TargetRequest, at: lookout.ReviewAt?)  the current directory's `open` handler, as :Review runs it
---@field on_session fun(fn: fun(session: lookout.Session, ports: lookout.LateSessionPorts))  fn for every Session held and each one made later
---@field on_buf fun(event: lookout.BufEvent, handler: fun(bufnr: integer))
---@field on_replace fun(what: lookout.OnReplace)
---@field fill fun(trigger: lookout.Trigger, slot: lookout.Slot, handler: lookout.EventHandler)  buf_changed handlers get the buffer
---@field review_command fun(kind: lookout.ReviewCommandKind, handler: lookout.ReviewHandler)
---@field lookout_command fun(name: string, handler: fun())
---@field status fun(kind: lookout.StatusKind, fn: fun(): string)
---@field kept_checkouts fun(fn: fun(session: lookout.Session): lookout.KeptCheckout[])   what health_deps().kept_checkouts answers (FR-106)
---@field chosen fun(fn: fun(session: lookout.Session, ports: lookout.LateSessionPorts))   fn once the current directory's repository is chosen; a failed choice is shown instead
---@field placements fun(deps: lookout.PlacementsDeps): lookout.Placements   a review tab's (see the header)
---@field reviews lookout.ReviewSeam

---@class lookout.Wiring
---@field attach fun(deps: lookout.WiringDeps)

---@class lookout.init.Entry
---@field session lookout.Session
---@field ports lookout.LateSessionPorts
---@field waiting (fun(answer: lookout.Result<lookout.Session>))[]?  what to run once for_dir answers; nil once it did: Session:choice then knows the choice

---@class lookout.init.State
---@field config lookout.Config
---@field session_for fun(dir: string): lookout.Session?, lookout.LateSessionPorts?
---@field kept_checkouts fun(session: lookout.Session): lookout.KeptCheckout[]
---@field statuses table<lookout.StatusKind, fun(): string>
---@field debounce lookout.Debounce
---@field on_replace lookout.OnReplace[]  in attach order

local state ---@type lookout.init.State?

-- Pure ----------------------------------------------------------------------------------------------------

---`p` as an absolute path: relative paths are taken from `base`.
---@param p string
---@param base string
---@return string
local function absolute(p, base)
  return vim.fs.normalize(p:sub(1, 1) == "/" and p or (base .. "/" .. p))
end

---The git directory a `.git` file names (`gitdir: <path>`), or nil when it names none.
---@param line string
---@return string?
local function pointed_gitdir(line)
  local p = line:match("^gitdir:%s*(.-)%s*$")
  return p ~= "" and p or nil
end

-- Shell: the registry ---------------------------------------------------------------------------------------

---The errno io.open answers for a file that does not exist.
local ENOENT = 2

---What a file's first line is: absent (no such file), unreadable (with why: an empty file, or the system's
---error), or the line.
---@alias lookout.init.FirstLine
---| { kind: "absent" }
---| { kind: "unreadable", why: string }
---| { kind: "line", line: string }

---Where the registry finds `dir`'s worktree: outside any (no `.git` above it), its git directory and the
---common directory it shares with the repository's other worktrees (real paths; the same one in the main
---worktree), or a fallback when a `.git` pointer or a `commondir` file cannot be read or names no directory:
---then `dir` is the git directory found before the failure (nil: none, so the directory's own real path keys
---its Session), and `cause` says why. A fallback's Session shares nothing with the repository's others, so the
---registry logs its cause. `top` is the directory holding the `.git`, the worktree's top.
---@alias lookout.init.GitDirs
---| { kind: "outside" }
---| { kind: "found", top: string, dir: string, common: string }
---| { kind: "fallback", top: string, dir: string?, cause: string }

---@param path string
---@return lookout.init.FirstLine
local function first_line(path)
  local fd, why, code = io.open(path, "rb")
  if not fd then
    return code == ENOENT and { kind = "absent" } or { kind = "unreadable", why = tostring(why) }
  end
  local line, failed = fd:read("*l") -- `failed`: the system's error, nil at the end of the file
  fd:close()
  if line then
    return { kind = "line", line = line }
  end
  return { kind = "unreadable", why = failed and ("%s: %s"):format(path, failed) or path .. " is empty" }
end

---The real path of the directory `path` names, or what is wrong with it, to follow its name in a sentence.
---@param path string
---@return string? real
---@return string? wrong  set iff real is nil
local function directory(path)
  local real, why, name = vim.uv.fs_realpath(path)
  if not real then
    return nil, name == "ENOENT" and "which does not exist" or ("which cannot be resolved (%s)"):format(why)
  elseif vim.fn.isdirectory(real) == 0 then
    return nil, "which is no directory"
  end
  return real
end

---The git directories of the worktree `dir` is in (see lookout.init.GitDirs).
---@param dir string a real path
---@return lookout.init.GitDirs
local function git_dirs(dir)
  local dotgit = vim.fs.find(".git", { path = dir, upward = true, limit = 1 })[1]
  if not dotgit then
    return { kind = "outside" }
  end
  local top = vim.fs.dirname(dotgit)
  local gitdir = dotgit
  if vim.fn.isdirectory(dotgit) == 0 then
    local read = first_line(dotgit)
    local pointed = read.kind == "line" and pointed_gitdir(read.line) or nil
    if not pointed then
      local why ---@type string
      if read.kind == "unreadable" then
        why = read.why
      elseif read.kind == "line" then
        why = ("%s names no git directory: %q"):format(dotgit, read.line)
      else
        why = dotgit .. " is gone"
      end
      return { kind = "fallback", top = top, cause = why }
    end
    gitdir = absolute(pointed, top)
  end
  local real_gitdir, wrong = directory(gitdir)
  if not real_gitdir then
    return { kind = "fallback", top = top, cause = ("%s names git directory %s, %s"):format(dotgit, gitdir, wrong) }
  end
  local commondir = gitdir .. "/commondir"
  local read = first_line(commondir)
  if read.kind == "absent" then
    return { kind = "found", top = top, dir = real_gitdir, common = real_gitdir }
  elseif read.kind == "unreadable" then
    return { kind = "fallback", top = top, dir = real_gitdir, cause = read.why }
  end
  local named = vim.trim(read.line)
  if named == "" then
    return { kind = "fallback", top = top, dir = real_gitdir, cause = commondir .. " names no directory: its first line is blank" }
  end
  local common = absolute(named, gitdir)
  local real_common, common_wrong = directory(common)
  if not real_common then
    return { kind = "fallback", top = top, dir = real_gitdir, cause = ("%s names %s, %s"):format(commondir, common, common_wrong) }
  end
  return { kind = "found", top = top, dir = real_gitdir, common = real_common }
end

---The registry: the entry of `dir`'s worktree, made on first use and then handed to `on_made`; nil
---when `dir` is no directory. Its Session runs git in the worktree's top directory, whichever directory asked
---first: that one may be inside `.git`, where git knows no worktree, or be removed later.
---@param cfg lookout.Config
---@param on_made fun(entry: lookout.init.Entry)
---@return fun(dir: string): lookout.init.Entry?
local function registry(cfg, on_made)
  local entries = {} ---@type table<string, lookout.init.Entry>  by git directory
  local shares = {} ---@type table<string, lookout.RepoShare>  by common directory
  return function(dir)
    local real = vim.uv.fs_realpath(dir)
    if not real or vim.fn.isdirectory(real) == 0 then
      return nil
    end
    local found = git_dirs(real)
    local key = found.kind ~= "outside" and found.dir or real
    if not entries[key] then
      local share = found.kind == "found" and shares[found.common] or ports.repo_share()
      if found.kind == "found" then
        shares[found.common] = share
      end
      local entry = { ports = ports.session_ports(cfg, share), waiting = {} }
      if found.kind == "fallback" then
        entry.ports.log(
          ("registry: %s, so %s's Session does not know what the repository's other worktrees have open"):format(found.cause, key)
        )
      end
      entry.session = Session.for_dir(found.kind == "outside" and real or found.top, entry.ports, function(answer)
        local waiting = assert(entry.waiting, "lookout: for_dir answered twice")
        entry.waiting = nil
        for _, fn in ipairs(waiting) do
          async.surfacing(fn, answer)
        end
      end)
      entries[key] = entry
      on_made(entry)
    end
    return entries[key]
  end
end

---Runs `fn` with `entry`'s repository choice once its Session answered it: now, as the Session has it (a refresh
---may have chosen since a failure), or then.
---@param entry lookout.init.Entry
---@param fn fun(answer: lookout.Result<lookout.Session>)
local function when_settled(entry, fn)
  if entry.waiting then
    entry.waiting[#entry.waiting + 1] = fn
    return
  end
  local choice = entry.session:choice()
  assert(choice.kind ~= "pending", "lookout: for_dir answered with its choice pending")
  fn(choice.kind == "failed" and result.err(choice.error) or result.ok(entry.session))
end

-- Shell: wiring ------------------------------------------------------------------------------------------------

---Why a second registration of `key` is refused: two wiring modules claiming one name is a wiring defect.
---@param what string
---@param key string
---@return string
local function twice(what, key)
  return ("lookout: %s %q registered twice"):format(what, key)
end

---Registers `value` as `registered[key]`, or answers why it cannot (see twice): the first claim stays.
---@param registered table<string, any>
---@param what string
---@param key string
---@param value any
---@return string?
local function claim(registered, what, key, value)
  if registered[key] ~= nil then
    return twice(what, key)
  end
  registered[key] = value
end

---@param msg string
local function show_error(msg)
  notify.line(msg, vim.log.levels.ERROR)
end

---The review seam of one setup (lookout.ReviewSeam, see the header); `during_attach` seals its
---registrations.
---@param during_attach fun(register: function): function
---@return lookout.ReviewSeam
local function review_seam(during_attach)
  local build ---@type (fun(session: lookout.Session, ports: lookout.LateSessionPorts): lookout.ReviewParts)?
  local catch_up_of ---@type (fun(session: lookout.Session): lookout.CatchUpFn)?
  local parts_of = {} ---@type table<lookout.Session, lookout.ReviewParts>
  local built = {} ---@type lookout.ReviewParts[]  in build order
  local subscribers = {} ---@type fun(parts: lookout.ReviewParts)[]

  ---@type lookout.ReviewSeam
  return {
    provide = during_attach(function(fn)
      if build then
        return twice("provider of", "review parts")
      end
      build = fn
    end),
    on_parts = during_attach(function(fn)
      subscribers[#subscribers + 1] = fn
      for _, parts in ipairs(built) do
        fn(parts)
      end
    end),
    parts = function(session, ports)
      if parts_of[session] then
        return parts_of[session]
      elseif not build then
        error("lookout: no wiring module provides the review parts", 2)
      end
      local parts = build(session, ports)
      parts_of[session] = parts
      built[#built + 1] = parts
      for _, fn in ipairs(subscribers) do
        async.surfacing(fn, parts)
      end
      return parts
    end,
    provide_catch_up = during_attach(function(of)
      if catch_up_of then
        return twice("provider of", "catch_up")
      end
      catch_up_of = of
    end),
    catch_up = function(session, request, cb)
      if not catch_up_of then
        error("lookout: no wiring module provides the catch-up", 2)
      end
      catch_up_of(session)(request, cb)
    end,
  }
end

---@param t table<string, any>
---@return string[]
local function sorted_keys(t)
  local keys = vim.tbl_keys(t)
  table.sort(keys)
  return keys
end

---Everything one setup builds over `cfg`: the registry, the autocmds, the commands, the attached wiring.
---@param cfg lookout.Config
---@return lookout.init.State
local function build(cfg)
  local group = vim.api.nvim_create_augroup(AUGROUP, { clear = true })
  local made = {} ---@type lookout.init.Entry[]  every entry the registry made, in order
  local session_handlers = {} ---@type fun(session: lookout.Session, ports: lookout.LateSessionPorts)[]
  local entry_for = registry(cfg, function(entry)
    made[#made + 1] = entry
    for _, fn in ipairs(session_handlers) do
      async.surfacing(fn, entry.session, entry.ports)
    end
  end)
  local fills = {} ---@type table<lookout.Trigger, lookout.SlotFill>
  for _, trigger in ipairs(event_order.triggers()) do
    fills[trigger] = {}
  end
  local on_buf = {} ---@type table<lookout.BufEvent, fun(bufnr: integer)[]>
  for _, event in ipairs(BUF_EVENTS) do
    on_buf[event] = {}
  end
  local on_replace = {} ---@type lookout.OnReplace[]
  local review_handlers = {} ---@type table<lookout.ReviewCommandKind, lookout.ReviewHandler>
  local lookout_handlers = {} ---@type table<string, fun()>
  local statuses = {} ---@type table<lookout.StatusKind, fun(): string>
  local kept_of ---@type (fun(session: lookout.Session): lookout.KeptCheckout[])?

  ---@param dir string
  ---@return lookout.Session?
  ---@return lookout.LateSessionPorts?
  local function session_for(dir)
    local entry = entry_for(dir)
    if entry then
      return entry.session, entry.ports
    end
    return nil
  end

  ---@param trigger lookout.Trigger
  local function run(trigger, ...)
    for _, handler in ipairs(event_order.sequence(trigger, fills[trigger])) do
      async.surfacing(handler, ...)
    end
  end

  local debounce = buffers.debounce(cfg.debounce_ms, function(bufnr)
    run("buf_changed", bufnr)
  end)

  ---Runs `fn` with the current directory's entry once its repository choice is answered; a directory
  ---that is gone is said in one line instead.
  ---@param fn fun(entry: lookout.init.Entry, answer: lookout.Result<lookout.Session>)
  local function with_current(fn)
    local dir = vim.fn.getcwd()
    local entry = entry_for(dir)
    if not entry then
      return show_error(("lookout: the current directory %s does not exist"):format(dir))
    end
    when_settled(entry, function(answer)
      fn(entry, answer)
    end)
  end

  ---Runs the current directory's handler of the command `command_of` makes of its Session's chosen
  ---repository, once that choice is answered; `invalid` shows its usage line (see the header).
  ---@param command_of fun(repo: lookout.GitHubRepo?): lookout.ReviewCommand  repo: nil while none is chosen
  ---@param at lookout.ReviewAt?
  local function review(command_of, at)
    with_current(function(entry, answer)
      local command = command_of(answer.ok and answer.value:facts().github.repo or nil)
      local handler = review_handlers[command.kind]
      if command.kind == "invalid" then
        show_error("lookout: usage: " .. command.usage)
      elseif not (answer.ok or RUN_UNCHOSEN[command.kind]) then
        show_error(result.describe(answer.error))
      elseif handler then
        handler(command, entry.session, entry.ports, at)
      else
        show_error(("lookout: :Review %s is not available"):format(command.kind))
      end
    end)
  end

  local attaching = true -- the registrations below are sealed once every attach returned

  ---`register` as a registration: it answers why it refuses (nil: registered). The refusal is raised at
  ---the line of the wiring module that registered, as is any registration once attach ended: a handler
  ---registered later would never be dispatched in order.
  ---@param register fun(...: any): string?
  ---@return fun(...: any)
  local function during_attach(register)
    return function(...)
      if not attaching then
        error("lookout: a wiring module registers during attach only", 2)
      end
      local refused = register(...)
      if refused then
        error(refused, 2)
      end
    end
  end

  ---@type lookout.WiringDeps
  local deps = {
    config = cfg,
    augroup = group,
    session_for = session_for,
    notify = notify.line,
    background = notify.background,
    on_lost = function(lines)
      for _, line in ipairs(lines) do
        notify.line(line, vim.log.levels.WARN)
      end
    end,
    now = function()
      return os.time()
    end,
    ui = {
      select = function(items, opts, on_choice)
        return vim.ui.select(items, opts, on_choice)
      end,
      open = function(url)
        return vim.ui.open(url)
      end,
      hover = function()
        return vim.lsp.buf.hover()
      end,
    },
    open_review = function(request, at)
      review(function()
        return { kind = "open", request = request }
      end, at)
    end,
    on_session = during_attach(function(fn)
      session_handlers[#session_handlers + 1] = fn
      for _, entry in ipairs(made) do
        fn(entry.session, entry.ports)
      end
    end),
    on_buf = during_attach(function(event, handler)
      local handlers = on_buf[event]
      if not handlers then
        return ("lookout: no buffer event %q"):format(tostring(event))
      end
      handlers[#handlers + 1] = handler
    end),
    on_replace = during_attach(function(what)
      on_replace[#on_replace + 1] = what
    end),
    fill = during_attach(function(trigger, slot, handler)
      -- event_order raises on a trigger or slot it does not declare
      local declared, why = pcall(event_order.sequence, trigger, { [slot] = {} })
      if not declared then
        return tostring(why)
      end
      local fill = fills[trigger]
      fill[slot] = fill[slot] or {}
      table.insert(fill[slot], handler)
    end),
    review_command = during_attach(function(kind, handler)
      if not REVIEW_KINDS[kind] then
        return ("lookout: no :Review command kind %q"):format(tostring(kind))
      end
      return claim(review_handlers, ":Review handler", kind, handler)
    end),
    lookout_command = during_attach(function(name, handler)
      return claim(lookout_handlers, ":Lookout subcommand", name, handler)
    end),
    status = during_attach(function(kind, fn)
      if not STATUS_KINDS[kind] then
        return ("lookout: no status %q"):format(tostring(kind))
      end
      return claim(statuses, "status", kind, fn)
    end),
    kept_checkouts = during_attach(function(fn)
      if kept_of then
        return twice("provider of", "kept_checkouts")
      end
      kept_of = fn
    end),
    chosen = function(fn)
      with_current(function(entry, answer)
        if answer.ok then
          fn(entry.session, entry.ports)
        else
          show_error(result.describe(answer.error))
        end
      end)
    end,
    placements = placements.new,
    reviews = review_seam(during_attach),
  }

  for _, name in ipairs(WIRING) do
    local wiring = require(name) ---@type lookout.Wiring
    wiring.attach(deps)
  end
  attaching = false

  for _, trigger in ipairs(event_order.triggers()) do
    vim.api.nvim_create_autocmd(event_order.autocmds(trigger), {
      group = group,
      desc = "lookout: " .. trigger,
      callback = function(args)
        if trigger == "buf_changed" then
          debounce:touch(args.buf)
        else
          run(trigger)
        end
      end,
    })
  end
  for _, event in ipairs(BUF_EVENTS) do
    vim.api.nvim_create_autocmd(event, {
      group = group,
      desc = "lookout: " .. event,
      callback = function(args)
        for _, handler in ipairs(on_buf[event]) do
          async.surfacing(handler, args.buf)
        end
      end,
    })
  end

  vim.api.nvim_create_user_command("Review", function(cmd)
    review(function(repo)
      return target.parse(cmd.args, repo)
    end)
  end, { nargs = "*", desc = "lookout: review a PR, a commit, a catch-up or a branch" })

  vim.api.nvim_create_user_command("Lookout", function(cmd)
    local handler = lookout_handlers[vim.trim(cmd.args)]
    if handler then
      return handler()
    end
    show_error(("lookout: usage: :Lookout <%s>"):format(table.concat(sorted_keys(lookout_handlers), " | ")))
  end, {
    nargs = "?",
    desc = "lookout: lookout's own views",
    complete = function()
      return sorted_keys(lookout_handlers)
    end,
  })

  return {
    config = cfg,
    session_for = session_for,
    kept_checkouts = function(session)
      return kept_of and kept_of(session) or {}
    end,
    statuses = statuses,
    debounce = debounce,
    on_replace = on_replace,
  }
end

---Closes what `old`'s wiring has open, for another setup to take its place; nothing is touched when a wiring
---module refuses.
---@param old lookout.init.State
---@return string? refused  why it stays
local function replace(old)
  for _, what in ipairs(old.on_replace) do
    local refused = what.refuse and what.refuse()
    if refused then
      return refused
    end
  end
  for _, what in ipairs(old.on_replace) do
    async.surfacing(what.close)
  end
  old.debounce:cancel_all() -- no edit of the old setup fires into its handlers
end

-- Public --------------------------------------------------------------------------------------------------------

---Starts lookout. Idempotent: the same options again change nothing; other options replace the running setup
---(see the header).
---@param opts table?
function M.setup(opts)
  local parsed = config.parse(opts)
  if not parsed.ok then
    show_error(("%s (running with the defaults)"):format(result.describe(parsed.error)))
    parsed = config.parse(nil)
  end
  local cfg = parsed.value
  if state and vim.deep_equal(state.config, cfg) then
    return
  end
  if state then
    local refused = replace(state)
    if refused then
      return show_error("lookout: setup with other options changed nothing: " .. refused)
    end
    state = nil -- a build that raises leaves lookout not started
  end
  state = build(cfg)
end

---The configuration, the Session registry and the private checkouts kept, for health.lua; nil
---before setup.
---@return lookout.HealthDeps?
function M.health_deps()
  return state and { config = state.config, session_for = state.session_for, kept_checkouts = state.kept_checkouts }
end

---@param kind lookout.StatusKind
---@return string
local function status(kind)
  local fn = state and state.statuses[kind]
  return fn and fn() or ""
end

---The overlay's statusline text for the current buffer ("⎇ 3 PRs", "⎇ 3 PRs · stale 9m"), or "".
---@return string
function M.overlay_status()
  return status("overlay")
end

---The current review tab's statusline text, or "".
---@return string
function M.review_status()
  return status("review")
end

return M
