-- wiring/review: the review tab's composition (AD-1; FR-030 to FR-040, FR-064, FR-106). attach(deps)
-- builds, per Session, one Checkouts and, at the Session's first use, its lookout.ReviewParts: one Review
-- (orchestrator/review) over the ports below, published through deps.reviews for the wiring after it.
-- It owns the review tab's commands, the keys no orchestrator handles, the statusline and the User
-- events. No rule of the review lives here.
--
-- Per Session of init's registry (the current directory's is the one :Review acts on):
--   Checkouts   built as init's registry makes the Session (deps.on_session), whatever met it first, so
--               every refresh of it that left a good index, the first included, removes the clean
--               private checkouts of PRs it no longer holds open (cleanup_closed), and
--               health_deps().kept_checkouts lists the ones kept, and why (FR-106).
--   parts       this module provides them (deps.reviews.provide); init builds them at the Session's first
--               deps.reviews.parts call: the first :Review that reaches it, or another wiring module's
--               first need (History's <leader>rb). init answers every :Review but refresh and close
--               itself while the Session's repository is not chosen, so the Session's facts and objects
--               are there. The Review's collaborators: the Session's ObjectStore, Targets, Reviewed, a
--               ReviewState per tab over the Session's one Store, a Placements per tab (deps.placements),
--               Checkouts, BranchReview and Interdiff.
--               Targets' catch_up forwards to deps.reviews.catch_up at each call (History's, AD-1).
--               The parts hand on the same Store (History's commit-prs cache), the keys port, the pane
--               (Comments' signs, ]t / [t and where a comment key acts).
--
--   :Review <request>  the current directory's Review opens it (deps.open_review reaches it too, with `at`)
--   :Review pick       the open-PR picker, over the index
--   :Review worktree   the review of the current tab reopened in a private checkout; Review says in one
--                      line when the current tab reviews no open PR
--   :Review close      the review of the current tab closed, whatever the current directory; one line
--                      when the current tab is no review tab
--   :tabclose          a review tab closed by Neovim ends its review (keys, state, pin, checkout)
--   FocusGained        every open review reloads its document (event_order's review_reload slot, AD-4)
--   buf_changed        (init debounces it) every Review re-reads a branch review's edited file (FR-064)
--   another setup      closes every open review tab and says so: its keys, options and collaborators are the
--                      old setup's. While a tab holds text typed but not saved or sent, setup is refused
--                      instead, so nothing typed is lost. A review still opening then closes as it opens
--   statusline         review_status(): the current tab's review summary, "" in a tab without one
--
-- `:Review` alone and `:Review pick` read the Session's index; Review refreshes one that holds no good index.
--
-- The view is shell/tab and the Session's shell/file_pane; where the panel cursor goes is Review's
-- (draw_panel's cursor). gF opens the working tree's file in a new tab after the review tab, at the line
-- Review translated. ]c / [c are the file pane's hunk jumps; every other key is Review's own (it
-- registers them), Comments' or History's.
--
-- User LookoutReviewChanged { tab, what } fires after every panel draw ("panel"), every file the pane
-- shows ("file") and every change of a tab's review document ("state"). The pane's sign groups and the
-- checks part's groups are defined at attach and again on ColorScheme, as defaults a user's keep.

local BranchReview = require("lookout.orchestrator.branch_review")
local Checkouts = require("lookout.orchestrator.checkouts")
local Interdiff = require("lookout.orchestrator.interdiff")
local Review = require("lookout.orchestrator.review")
local Reviewed = require("lookout.orchestrator.reviewed")
local Targets = require("lookout.orchestrator.targets")
local index_machine = require("lookout.core.index_machine")
local repo = require("lookout.core.repo")
local store_parse = require("lookout.core.store_parse")
local review_state = require("lookout.orchestrator.review_state")
local async = require("lookout.async")
local buffers = require("lookout.shell.buffers")
local composer = require("lookout.shell.composer")
local file_pane = require("lookout.shell.file_pane")
local files = require("lookout.shell.files")
local picker = require("lookout.shell.picker")
local ports_mod = require("lookout.shell.ports")
local review_keys = require("lookout.shell.review_keys")
local store = require("lookout.shell.store")
local tab_view = require("lookout.shell.tab")
local shared = require("lookout.wiring.shared")

local M = {}

local EVENT = "LookoutReviewChanged"
local EXIT_WAIT_MS = 10000 -- the longest Neovim's exit waits for a disk still taking edits

---The checks part's groups (AD-19), as defaults: a user's or a colorscheme's definition stays.
local CHECKS_HL = {
  LookoutChecksPass = "DiagnosticOk",
  LookoutChecksFail = "DiagnosticError",
  LookoutChecksPending = "DiagnosticWarn",
}

-- Pure --------------------------------------------------------------------------------------------------

---The PR numbers a good index holds open; nil while there is none (nothing is known closed).
---@param state lookout.IndexState
---@return table<integer, true>?
local function open_prs(state)
  local index = index_machine.good_index(state)
  if not index then
    return nil
  end
  local open = {}
  for _, pr in ipairs(index.prs) do
    open[pr.number] = true
  end
  return open
end

-- Shell ---------------------------------------------------------------------------------------------------

---@param tab integer
---@param what "panel"|"file"|"state"
local function fire(tab, what)
  vim.api.nvim_exec_autocmds("User", { pattern = EVENT, data = { tab = tab, what = what }, modeline = false })
end

local function define_highlights()
  file_pane.define_highlights()
  for group, link in pairs(CHECKS_HL) do
    vim.api.nvim_set_hl(0, group, { link = link, default = true })
  end
end

---What the pane of a review tab shows: the file and the buffers it is in (read by `place`).
---@class lookout.wiring.review.Shown
---@field file lookout.PaneFile
---@field bufs lookout.PaneShown

---One open review tab: the Review that owns it and what its pane shows (nil until the pane first shows a
---file). Made when the Review opens the tab and dropped when it closes it, so the pane's record never
---outlives its owner.
---@class lookout.wiring.review.Tab
---@field review lookout.ReviewOrchestrator
---@field shown lookout.wiring.review.Shown?

---What is said of the review tabs another setup closed.
---@param n integer
---@return string
local function closed_line(n)
  return ("lookout: setup ran with other options, so %s closed: open %s again with :Review"):format(
    n == 1 and "the review tab was" or ("the %d review tabs were"):format(n),
    n == 1 and "it" or "them"
  )
end

---The window of `tab` showing `buf`, or nil.
---@param tab integer
---@param buf integer
---@return integer?
local function window_of(tab, buf)
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if vim.api.nvim_win_get_buf(win) == buf then
      return win
    end
  end
  return nil
end

---@param deps lookout.WiringDeps
function M.attach(deps)
  local cfg = deps.config
  local checkouts_of = {} ---@type table<lookout.Session, lookout.Checkouts>  every Session init's registry made
  local reviews = {} ---@type lookout.ReviewOrchestrator[]  every Session's whose parts were built
  local tabs = {} ---@type table<integer, lookout.wiring.review.Tab>  every open review tab
  local replaced = false -- whether another setup took over: a review this one was still opening has no owner

  ---@param n integer
  local function say_closed(n)
    deps.notify(closed_line(n), vim.log.levels.WARN)
  end

  deps.on_session(function(session, ports)
    local checkouts = Checkouts.new(session, {
      git = ports_mod.local_git(ports.git),
      turns = ports.shared.checkouts,
      notify = deps.notify,
      background = deps.background,
      log = ports.log,
      unsaved_under = buffers.unsaved_under,
      config = cfg,
    })
    checkouts_of[session] = checkouts
    session:on_refreshed(function(state)
      local open = open_prs(state)
      if open then
        checkouts:cleanup_closed(open, function() end) -- Checkouts passes its failures to `background`
      end
    end)
  end)

  ---The review tab's view over `pane`, announcing every panel draw and every file shown.
  ---@param pane lookout.FilePane
  ---@return lookout.ReviewViewPort
  local function view_over(pane)
    return {
      open_tab = tab_view.open,
      close_tab = function(tab)
        tabs[tab] = nil
        file_pane.release(tab) -- first: a window hands its options to its buffer as it closes
        tab_view.close(tab)
      end,
      set_label = tab_view.set_label,
      draw_panel = function(tab, lines, cursor)
        tab_view.draw_panel(tab, lines, cursor)
        if tab_view.panel(tab) then
          fire(tab, "panel")
        end
      end,
      show_file = function(tab, file, layout, line)
        local bufs = pane:show_file(tab, file, layout, line)
        if bufs then
          local t = tabs[tab] -- Review opens the tab (on_open) before it shows a file in it
          if t then
            tabs[tab] = { review = t.review, shown = { file = file, bufs = bufs } }
          end
          fire(tab, "file")
        end
        return bufs
      end,
      clear_pane = function(tab)
        pane:clear(tab)
        local t = tabs[tab]
        if t then
          tabs[tab] = { review = t.review }
        end
      end,
      goto_worktree = function(abs, line)
        if not (vim.fn.filereadable(abs) == 1 or vim.fn.bufloaded(abs) == 1) then
          return false -- :tabedit would show an empty buffer, to be written as a new file
        end
        vim.api.nvim_cmd({ cmd = "tabedit", args = { abs }, magic = { file = false } }, {})
        local last = vim.api.nvim_buf_line_count(0)
        vim.api.nvim_win_set_cursor(0, { math.max(1, math.min(line, last)), 0 })
        return true
      end,
      panel_buf = function(tab)
        return select(2, tab_view.panel(tab))
      end,
      snapshot = buffers.snapshot,
    }
  end

  ---Where a comment key pressed now in `tab` acts (lookout.ReviewPane.place): the head or base window it
  ---was pressed in, else (the panel) the pane's head window.
  ---@param tab integer
  ---@return lookout.PanePlace?
  local function place(tab)
    local s = tabs[tab] and tabs[tab].shown
    if not (s and vim.api.nvim_tabpage_is_valid(tab)) then
      return nil
    end
    local win = vim.api.nvim_tabpage_get_win(tab)
    local buf = vim.api.nvim_win_get_buf(win)
    local side = buf == s.bufs.base and "LEFT" or "RIGHT"
    if buf ~= s.bufs.head and buf ~= s.bufs.base then
      win = window_of(tab, s.bufs.head)
    end
    return win and { path = s.file.path, base = s.file.base, side = side, win = win, line = vim.api.nvim_win_get_cursor(win)[1] }
  end

  ---One Session's parts (deps.reviews.provide's build): its repository is chosen by then.
  ---@param session lookout.Session
  ---@param ports lookout.LateSessionPorts
  ---@return lookout.ReviewParts
  local function build(session, ports)
    local checkouts = assert(checkouts_of[session], "wiring/review: a Session init's registry never handed on_session")
    local facts, objects = session:facts(), session:objects()
    local git = ports_mod.local_git(ports.git)
    local saved = store.new({
      common_dir = facts.common_dir,
      repo = facts.github.repo,
      writer = facts.toplevel,
      rev_id = shared.random_id,
      now = deps.now,
      on_lost = deps.on_lost,
      on_dropped = function(path, dropped)
        for _, d in ipairs(dropped) do
          ports.log(store_parse.describe_dropped(path, d))
        end
      end,
    })
    local pane = file_pane.new({ repo_key = repo.repo_key(facts.github.repo), common_dir = facts.common_dir })
    local review ---@type lookout.ReviewOrchestrator
    local keys = review_keys.new({
      config = cfg,
      target_kind = function(tab)
        return review:target_kind(tab)
      end,
      panel_action = function(tab, line)
        return review:panel_action(tab, line)
      end,
      notify = deps.notify,
    })
    keys.register("next_hunk", function(c)
      pane:jump_hunk(c.tab, 1, vim.v.count1)
    end)
    keys.register("prev_hunk", function(c)
      pane:jump_hunk(c.tab, -1, vim.v.count1)
    end)
    review = Review.new({
      session = session,
      objects = objects,
      targets = Targets.new(objects, {
        gh = { pr = ports.gh.pr, viewer = ports.gh.viewer },
        git = git,
        session = {
          default_branch = function()
            return session:facts().default_branch
          end,
          open_prs = function()
            local index = index_machine.good_index(session:index_state())
            return index and index.prs or {}
          end,
        },
        catch_up = function(request, cb)
          deps.reviews.catch_up(session, request, cb)
        end,
        config = cfg,
      }),
      reviewed = Reviewed.new(objects, { git = git, repo = facts.github.repo, background = deps.background }),
      states = function(key, token)
        return review_state.new(key, { store = saved, rev_id = shared.random_id, now = deps.now }, token)
      end,
      placements = deps.placements,
      checkouts = checkouts,
      branch = BranchReview.new(objects),
      interdiff = Interdiff.new(objects),
    }, {
      git = git,
      view = view_over(pane),
      picker = picker.new(deps.notify),
      keys = keys,
      open_url = deps.ui.open,
      read_file = files.read,
      notify = deps.notify,
      now = deps.now,
      config = cfg,
    })
    review:on_open(function(h)
      tabs[h.tab] = { review = review }
      if replaced then
        review:close(h.tab)
        return say_closed(1)
      end
      h.state:subscribe(function()
        if h.current() then
          fire(h.tab, "state")
        end
      end)
    end)
    reviews[#reviews + 1] = review
    return {
      session = session,
      ports = ports,
      review = review,
      keys = keys,
      store = saved,
      pane = {
        signs = {
          set = function(tab, path, signs)
            pane:set_signs(tab, path, signs)
          end,
        },
        jump_sign = function(tab, dir, count)
          pane:jump_sign(tab, dir, count)
        end,
        place = place,
        line_map = function(tab)
          return pane:line_map(tab)
        end,
      },
    }
  end

  deps.reviews.provide(build)

  ---@param session lookout.Session
  ---@param ports lookout.LateSessionPorts
  ---@return lookout.ReviewOrchestrator
  local function review_of(session, ports)
    return deps.reviews.parts(session, ports).review
  end

  define_highlights()
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = deps.augroup,
    desc = "lookout: the review tab's highlight groups",
    callback = define_highlights,
  })

  vim.api.nvim_create_autocmd("TabClosed", {
    group = deps.augroup,
    desc = "lookout: end the review of a closed review tab",
    callback = function()
      for _, tab in ipairs(vim.tbl_keys(tabs)) do
        local t = tabs[tab] -- a close earlier in this loop leaves the others' records
        if t and not tab_view.is_open(tab) then
          t.review:close(tab) -- its close_tab drops the record
        end
      end
    end,
  })

  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = deps.augroup,
    desc = "lookout: store what was edited just before Neovim quits",
    callback = function()
      if not store.finish(EXIT_WAIT_MS) then
        deps.notify("lookout: Neovim quit before the disk had taken the last edits of a review, so they may be lost", vim.log.levels.WARN)
      end
    end,
  })

  deps.fill("buf_changed", "review", function(bufnr)
    for _, review in ipairs(reviews) do
      review:buf_changed(bufnr)
    end
  end)

  deps.fill("focus_gained", "review_reload", function()
    for tab, t in pairs(tabs) do
      t.review:reload_state(tab)
    end
  end)

  deps.review_command("open", function(command, session, ports, at)
    review_of(session, ports):open(command.request, at)
  end)

  deps.review_command("pick", function(_, session, ports)
    review_of(session, ports):pick()
  end)

  deps.review_command("worktree", function(_, session, ports)
    local tab = vim.api.nvim_get_current_tabpage()
    local t = tabs[tab]
    local review = t and t.review or review_of(session, ports)
    review:worktree(tab) -- Review says so when the tab reviews no open PR
  end)

  deps.review_command("close", function()
    local tab = vim.api.nvim_get_current_tabpage()
    local t = tabs[tab]
    if not t then
      deps.notify("lookout: :Review close closes a review tab, and this tab holds no review", vim.log.levels.WARN)
      return
    end
    t.review:close(tab)
  end)

  deps.on_replace({
    refuse = function()
      if vim.iter(vim.tbl_keys(tabs)):any(composer.unsaved_in) then
        return "a review tab holds text you have not saved or sent: save, send or discard it, then call setup again"
      end
    end,
    close = function()
      replaced = true
      local open = vim.tbl_keys(tabs)
      for _, tab in ipairs(open) do
        async.surfacing(function()
          tabs[tab].review:close(tab)
        end)
      end
      if #open > 0 then
        say_closed(#open)
      end
    end,
  })

  deps.status("review", function()
    local tab = vim.api.nvim_get_current_tabpage()
    local t = tabs[tab]
    return t and t.review:status(tab) or ""
  end)

  deps.kept_checkouts(function(session)
    local checkouts = checkouts_of[session]
    return checkouts and checkouts:kept() or {}
  end)
end

return M
