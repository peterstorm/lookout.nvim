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
-- Three parts are modules of their own, required here alone: setup/sessions, the registry of one Session per
-- worktree (ADR-0032); setup/registration, what a wiring module registers while it attaches; setup/review_seam,
-- deps.reviews. deps.on_session(fn) runs fn for every Session the registry holds and for each one it makes from then
-- on, as it makes it, whatever first asked for it (a buffer, FocusGained, a :Review command, health).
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
-- deps.reviews (setup/review_seam) is the one seam between the review wiring and the wiring after it. Setup raises
-- when no wiring module provides the review parts or the catch-up.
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
local registration = require("lookout.setup.registration")
local result = require("lookout.core.result")
local review_seam = require("lookout.setup.review_seam")
local sessions = require("lookout.setup.sessions")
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

---@class lookout.init.State
---@field config lookout.Config
---@field session_for fun(dir: string): lookout.Session?, lookout.LateSessionPorts?
---@field kept_checkouts fun(session: lookout.Session): lookout.KeptCheckout[]
---@field statuses table<lookout.StatusKind, fun(): string>
---@field debounce lookout.Debounce
---@field on_replace lookout.OnReplace[]  in attach order

local state ---@type lookout.init.State?

---@param msg string
local function show_error(msg)
  notify.line(msg, vim.log.levels.ERROR)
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
  local registrations = registration.new()
  local during_attach = registrations.during_attach
  local reviews, reviews_complete = review_seam.new(during_attach)
  local made = {} ---@type lookout.setup.Entry[]  every entry the registry made, in order
  local session_handlers = {} ---@type fun(session: lookout.Session, ports: lookout.LateSessionPorts)[]
  local entry_for = sessions.new(cfg, function(entry)
    made[#made + 1] = entry
    for _, fn in ipairs(session_handlers) do
      async.reporting(ports.line_log(entry.ports.log), fn, entry.session, entry.ports)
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
  ---@param fn fun(entry: lookout.setup.Entry, answer: lookout.Result<lookout.Session>)
  local function with_current(fn)
    local dir = vim.fn.getcwd()
    local entry = entry_for(dir)
    if not entry then
      return show_error(("lookout: the current directory %s does not exist"):format(dir))
    end
    sessions.when_settled(entry, function(answer)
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
      return registration.claim(review_handlers, ":Review handler", kind, handler)
    end),
    lookout_command = during_attach(function(name, handler)
      return registration.claim(lookout_handlers, ":Lookout subcommand", name, handler)
    end),
    status = during_attach(function(kind, fn)
      if not STATUS_KINDS[kind] then
        return ("lookout: no status %q"):format(tostring(kind))
      end
      return registration.claim(statuses, "status", kind, fn)
    end),
    kept_checkouts = during_attach(function(fn)
      if kept_of then
        return registration.twice("provider of", "kept_checkouts")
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
    reviews = reviews,
  }

  for _, name in ipairs(WIRING) do
    local wiring = require(name) ---@type lookout.Wiring
    wiring.attach(deps)
  end
  registrations.seal()
  reviews_complete()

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
