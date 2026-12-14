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
--               health_deps().kept_checkouts lists the ones kept dirty (FR-106).
--   parts       this module provides them (deps.reviews.provide); init builds them at the Session's first
--               deps.reviews.parts call: the first :Review that reaches it, or another wiring module's
--               first need (History's <leader>rb). init answers every :Review but refresh and close
--               itself while the Session's repository is not chosen, so the Session's facts and objects
--               are there. The Review's collaborators: the Session's ObjectStore, Targets, Reviewed, a
--               ReviewState per tab over the Session's one Store, Checkouts, BranchReview and Interdiff.
--               Targets' catch_up forwards to deps.reviews.catch_up at each call (History's, AD-1).
--               The parts hand on the same Store (History's commit-prs cache), the keys port, the pane
--               (Comments' signs, ]t / [t and where a comment key acts) and `ranged`.
--
--   :Review <request>  the current directory's Review opens it (deps.open_review reaches it too, with `at`);
--                      `:Review` alone first waits for the Session's index when it holds none, since
--                      the default target is the open PR of the checked-out branch
--   :Review pick       the open-PR picker, over the index (waited for the same way)
--   :Review worktree   the review of the current tab reopened in a private checkout; Review says in one
--                      line when the current tab reviews no open PR
--   :Review close      the review of the current tab closed, whatever the current directory; one line
--                      when the current tab is no review tab
--   :tabclose          a review tab closed by Neovim ends its review (keys, state, pin, checkout)
--   FocusGained        every open review reloads its document (event_order's review_reload slot, AD-4)
--   buf_changed        (init debounces it) every Review re-reads a branch review's edited file (FR-064)
--   statusline         review_status(): the current tab's review summary, "" in a tab without one
--
-- The view is shell/tab and the Session's shell/file_pane; where the panel cursor goes is Review's
-- (draw_panel's cursor). gF opens the working tree's file in a new tab after the review tab, at the line
-- Review translated. ]c / [c are the file pane's hunk jumps; every other key is Review's own (it
-- registers them), Comments' or History's.
--
-- Ranged keys (ReviewParts.ranged): shell/review_keys maps Normal mode only, so the keys port Review
-- attaches buffers through is wrapped here to give an action a Visual-mode twin: in the file buffers
-- (object and worktree) its Normal-mode key is mapped in, under the same lhs, following the same claims
-- (mapped at attach for the latest claim's buffer kind and target, gone at detach and at BufWipeout).
-- A twin leaves Visual mode and hands its handler the selection's lines.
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
local keys_core = require("lookout.core.review_keys")
local repo = require("lookout.core.repo")
local review_state = require("lookout.orchestrator.review_state")
local buffers = require("lookout.shell.buffers")
local file_pane = require("lookout.shell.file_pane")
local picker = require("lookout.shell.picker")
local ports_mod = require("lookout.shell.ports")
local review_keys = require("lookout.shell.review_keys")
local store = require("lookout.shell.store")
local tab_view = require("lookout.shell.tab")

local M = {}

local EVENT = "LookoutReviewChanged"

---The checks part's groups (AD-19), as defaults: a user's or a colorscheme's definition stays.
local CHECKS_HL = {
  LookoutChecksPass = "DiagnosticOk",
  LookoutChecksFail = "DiagnosticError",
  LookoutChecksPending = "DiagnosticWarn",
}

---The buffer kinds a ranged key's twin is mapped in: the ones showing a file's lines.
local FILE_KINDS = { object = true, worktree = true }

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

---`claims` without `tab`'s.
---@param claims lookout.wiring.review.Claim[]
---@param tab integer
---@return lookout.wiring.review.Claim[]
local function without(claims, tab)
  return vim.tbl_filter(function(c)
    return c.tab ~= tab
  end, claims)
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

---A fresh revision id for the review document's stamps: 96 random bits in hex.
---@return string
local function rev_id()
  return (vim.uv.random(12):gsub(".", function(c)
    return ("%02x"):format(c:byte())
  end))
end

---A review tab's claim on a file buffer, as the keys port was handed it.
---@class lookout.wiring.review.Claim
---@field tab integer
---@field buf_kind lookout.ReviewBufKind

---A Visual-mode twin this module mapped: its lhs and callback, so only that map is ever deleted.
---@class lookout.wiring.review.Twin
---@field lhs string
---@field fn fun()

---A file buffer carrying twins: its claims (latest last; the twins follow it), its twins and its
---BufWipeout autocmd.
---@class lookout.wiring.review.Twinned
---@field claims lookout.wiring.review.Claim[]
---@field twins lookout.wiring.review.Twin[]
---@field on_wipe integer

---@param bufnr integer
---@param entry lookout.wiring.review.Twinned
local function unmap_twins(bufnr, entry)
  for _, twin in ipairs(entry.twins) do
    local ours = vim.api.nvim_buf_call(bufnr, function()
      local m = vim.fn.maparg(twin.lhs, "x", false, true)
      return m.buffer == 1 and m.callback == twin.fn
    end)
    if ours then
      vim.keymap.del("x", twin.lhs, { buffer = bufnr })
    end
  end
  entry.twins = {}
end

---`keys` with Visual-mode twins (see the header): the wrapped port, and `ranged`, which gives an action
---its twin's handler (one per action, raised when it has one).
---@param keys lookout.ReviewKeysPort
---@param cfg lookout.Config
---@param target_kind fun(tab: integer): lookout.ReviewTargetKind?
---@return lookout.ReviewKeysPort
---@return fun(id: lookout.ReviewActionId, handler: lookout.RangedKeyHandler)
local function with_twins(keys, cfg, target_kind)
  local resolved = keys_core.resolve(keys_core.SPECS, cfg.keys)
  local handlers = {} ---@type table<lookout.ReviewActionId, lookout.RangedKeyHandler>
  local twinned = {} ---@type table<integer, lookout.wiring.review.Twinned>

  ---Leaves Visual mode and runs `id`'s handler over the selection, for the claim of the tab it is
  ---pressed in (else the latest).
  ---@param bufnr integer
  ---@param id lookout.ReviewActionId
  local function press(bufnr, id)
    local claims = twinned[bufnr].claims
    local here = vim.api.nvim_get_current_tabpage()
    local c = vim.iter(claims):find(function(x)
      return x.tab == here
    end) or claims[#claims]
    local a, b = vim.fn.line("v"), vim.fn.line(".")    vim.cmd("normal! \27")
    local range = { first = math.min(a, b), last = math.max(a, b) }
    handlers[id]({ tab = c.tab, buf_kind = c.buf_kind, line = range.first }, range)
  end

  ---Maps, in place of the buffer's earlier twins, the twin of every ranged action of the latest claim's
  ---buffer kind that applies to its target.
  ---@param bufnr integer
  ---@param entry lookout.wiring.review.Twinned
  local function map(bufnr, entry)
    unmap_twins(bufnr, entry)
    local c = entry.claims[#entry.claims]
    local target = target_kind(c.tab)
    for _, r in ipairs(resolved) do
      local id = r.spec.id
      if r.buf_kind == c.buf_kind and handlers[id] and target and keys_core.applies(r.spec, target) then
        local fn = function()
          press(bufnr, id)
        end
        vim.keymap.set("x", r.lhs, fn, { buffer = bufnr, nowait = true, desc = "lookout: " .. r.spec.desc })
        entry.twins[#entry.twins + 1] = { lhs = r.lhs, fn = fn }
      end
    end
  end

  ---@type lookout.ReviewKeysPort
  local port = {
    register = keys.register,
    help = keys.help,
    attach = function(tab, bufnr, buf_kind)
      keys.attach(tab, bufnr, buf_kind)
      if not FILE_KINDS[buf_kind] then
        return
      end
      local entry = twinned[bufnr]
      if entry == nil then
        entry = {
          claims = {},
          twins = {},
          on_wipe = vim.api.nvim_create_autocmd("BufWipeout", {
            buffer = bufnr,
            once = true,
            callback = function()
              twinned[bufnr] = nil
            end,
          }),
        }
        twinned[bufnr] = entry
      end
      entry.claims = without(entry.claims, tab)
      entry.claims[#entry.claims + 1] = { tab = tab, buf_kind = buf_kind }
      map(bufnr, entry)
    end,
    detach = function(tab, bufnr)
      keys.detach(tab, bufnr)
      local entry = twinned[bufnr]
      if entry == nil then
        return
      end
      entry.claims = without(entry.claims, tab)
      if #entry.claims > 0 then
        return map(bufnr, entry)
      end
      unmap_twins(bufnr, entry)
      vim.api.nvim_del_autocmd(entry.on_wipe)
      twinned[bufnr] = nil
    end,
  }

  local function ranged(id, handler)
    if handlers[id] then
      error(("wiring/review: %s already has a ranged handler"):format(id), 2)
    end
    handlers[id] = handler
    for bufnr, entry in pairs(twinned) do
      map(bufnr, entry)
    end
  end

  return port, ranged
end

---What the pane of a review tab shows: the file and the buffers it is in.
---@class lookout.wiring.review.Shown
---@field file lookout.PaneFile
---@field bufs lookout.file_pane.Buffers

---One open review tab: the Review that owns it and what its pane shows (nil until the pane first shows a
---file). Made when the Review opens the tab and dropped when it closes it, so the pane's record never
---outlives its owner.
---@class lookout.wiring.review.Tab
---@field review lookout.ReviewOrchestrator
---@field shown lookout.wiring.review.Shown?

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

  deps.on_session(function(session, ports)
    local checkouts = Checkouts.new(session, {
      git = ports_mod.local_git(ports.git),
      notify = deps.notify,
      background = deps.background,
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
      -- the port declares it (types/review.lua); Review takes the cursor from the key press instead
      cursor = function(tab)
        local win = vim.api.nvim_tabpage_get_win(tab)
        local buf, line = vim.api.nvim_win_get_buf(win), vim.api.nvim_win_get_cursor(win)[1]
        local s = tabs[tab] and tabs[tab].shown
        if s and buf == s.bufs.head then
          return { buf_kind = s.file.kind, line = line, path = s.file.path }
        elseif s and buf == s.bufs.base then
          return { buf_kind = "object", line = line, path = s.file.path }
        end
        return { buf_kind = "panel", line = line }
      end,
      goto_worktree = function(abs, line)
        vim.api.nvim_cmd({ cmd = "tabedit", args = { abs }, magic = { file = false } }, {})
        local last = vim.api.nvim_buf_line_count(0)
        vim.api.nvim_win_set_cursor(0, { math.max(1, math.min(line, last)), 0 })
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
    return win and { path = s.file.path, side = side, win = win, line = vim.api.nvim_win_get_cursor(win)[1] }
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
      rev_id = rev_id,
      now = deps.now,
      on_lost = deps.on_lost,
      on_dropped = function(path, dropped)
        for _, d in ipairs(dropped) do
          ports.log(("store %s dropped %s %s: %s"):format(path, d.section, d.id or "(no id)", d.reason))
        end
      end,
    })
    local pane = file_pane.new({ repo_key = repo.repo_key(facts.github.repo), common_dir = facts.common_dir })
    local review ---@type lookout.ReviewOrchestrator
    local function target_kind(tab)
      return review:target_kind(tab)
    end
    local keys, ranged = with_twins(
      review_keys.new({
        config = cfg,
        target_kind = target_kind,
        panel_action = function(tab, line)
          return review:panel_action(tab, line)
        end,
        notify = deps.notify,
      }),
      cfg,
      target_kind
    )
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
      reviewed = Reviewed.new(objects, { git = git, background = deps.background }),
      states = function(key, token)
        return review_state.new(key, { store = saved, rev_id = rev_id, now = deps.now }, token)
      end,
      checkouts = checkouts,
      branch = BranchReview.new(objects),
      interdiff = Interdiff.new(objects),
    }, {
      git = git,
      view = view_over(pane),
      picker = picker.new(deps.notify),
      keys = keys,
      open_url = deps.ui.open,
      notify = deps.notify,
      now = deps.now,
      config = cfg,
    })
    review:on_open(function(h)
      tabs[h.tab] = { review = review }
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
      ranged = ranged,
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
        if t and not vim.api.nvim_tabpage_is_valid(tab) then
          t.review:close(tab) -- its close_tab drops the record
        end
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

  ---Runs `fn` once the Session holds a good index: at once when it does, else after the refresh it
  ---joins or starts ("enter": past the TTL only), whatever that refresh left.
  ---@param session lookout.Session
  ---@param fn fun()
  local function with_index(session, fn)
    if index_machine.good_index(session:index_state()) then
      fn()
    else
      session:refresh("enter", fn)
    end
  end

  deps.review_command("open", function(command, session, ports, at)
    local review = review_of(session, ports)
    local function open()
      review:open(command.request, at)
    end
    if command.request.kind == "default" then
      with_index(session, open) -- the default target is the open PR of the branch, read from the index
    else
      open()
    end
  end)

  deps.review_command("pick", function(_, session, ports)
    local review = review_of(session, ports)
    with_index(session, function()
      review:pick()
    end)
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

  deps.status("review", function()
    local tab = vim.api.nvim_get_current_tabpage()
    local t = tabs[tab]
    return t and t.review:status(tab) or ""
  end)

  deps.kept_checkouts(function(session)
    local checkouts = checkouts_of[session]
    return checkouts and checkouts:kept_dirty() or {}
  end)
end

return M
