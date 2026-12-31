-- wiring/review (AD-1): what the review tab's wiring adds over orchestrator/review, through the real
-- `setup` in the CT-5 review world (tests/acceptance/support/review_world.lua). CT-5 and CT-14 decide the
-- review tab itself; these cases decide the wiring's own choices: the User LookoutReviewChanged events
-- it fires, the statusline of the current tab, the checks highlight groups defined again on ColorScheme,
-- the tab-scoped :Review commands (worktree, close) acting on the review that owns the current tab (and
-- answering one line in a tab that holds none), a review tab closed with :tabclose ending its review, gF
-- opening a new tab (and none for a file that is gone), gF and gx from the split's base window and gx in a branch
-- review, the pane emptied when a pushed head cannot be read, lookout's keys staying in the review's tab, FocusGained reloading the review document, an
-- edit made just before Neovim quits stored by then, the buf_changed slot reaching a branch review, :Review pick and the default target waiting for the index (and what the latter opens when it cannot
-- be read), the marks on a real file that moved on from the PR's head, private checkouts cleaned up on the
-- Session's refresh (whatever first met the Session) and the ones kept listed through health_deps,
-- and init's answer to a :Review in a directory whose repository is not chosen.
--
-- Triggers are Neovim's own dispatchers (nvim_cmd, nvim_feedkeys "mx", nvim_exec_autocmds), through
-- support.driver; the loop runs through vim.wait. vim.notify and vim.ui.select are support.world's
-- stand-ins. Each case ends by closing every review tab it left open (`:Review close`, wiring.support.cases)
-- while lookout is still loaded, so its work in flight drops before the world's reset and restart, which
-- closes the tab and unloads lookout.

local world = require("support.world")
local gh = require("support.gh")
local driver = require("support.driver")
local rd = require("acceptance.support.review_driver")
local content = require("acceptance.support.review_content")
local github = require("acceptance.support.review_github")
local screen = require("acceptance.support.review_screen")
local rw = require("acceptance.support.review_world")
local cw = require("acceptance.support.comments_world")
local case = require("wiring.support.cases").case
local private_worktree = rw.private_worktree
local files_header = screen.files_header

local WAIT = world.WAIT_MS
local AUTH = "src/auth.lua"
local HEAD = content.lines("head", AUTH)

local review, press, wait_for, settle, fire, messages =
  driver.review, driver.press, driver.wait_for, driver.settle, driver.fire, driver.messages

-- The world ----------------------------------------------------------------------------------------------------

---A checked-out branch without a PR whose one commit changes line 3 of src/user.lua (start's `before`).
---@param w review_world.World
local function on_topic(w)
  w.repo:git({ "checkout", "-q", "-b", "topic" })
  local lines = content.lines("base", "src/user.lua")
  lines[3] = "local u3 = 33"
  w.repo:commit({ ["src/user.lua"] = content.text(lines) }, "topic change")
end

---@param opts review_driver.StartOpts?   before, checkout, serve
---@return review_world.World
local function start(opts)
  return rd.start(opts)
end

---Waits until the pane shows `path` (with `lines` when given); answers its window and buffer.
local shown = rd.wait_pane

---#142's panel listing its files, src/auth.lua among them.
local function panel_ready()
  return rd.panel_ready({ file = AUTH })
end

---`:Review <args>`, then #142's panel and its first file (src/auth.lua at the head) in the pane; answers
---the review tab.
---@param ... string
---@return integer
local function open_review(...)
  local tab = rd.open_review(...)
  shown(AUTH, HEAD)
  return tab
end

local open_file = rd.open_file

---Serves #142 closed from now on. No refresh is running then: the case's own would join it (session.lua) and be
---answered #142 open.
---@param w review_world.World
local function close_pr(w)
  world.settle_processes(nil, WAIT * 4)
  local pr = w:pr()
  pr.state = "CLOSED"
  pr.closed_by = "alice"
  pr.updated_at = pr.updated_at + 60
  w:serve()
end

---Waits until the private checkout `wt` is gone, from the disk and then from git's list.
local function removed(w, wt)
  rw.wait_worktree_removed("the private checkout removed", wt.path, function()
    return private_worktree(w)
  end, WAIT * 2)
end

---Records every User LookoutRefreshed from now on.
local function record_refreshes()
  local seen = { n = 0 }
  local group = vim.api.nvim_create_augroup("review_wiring_refreshes", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "LookoutRefreshed",
    callback = function()
      seen.n = seen.n + 1
    end,
  })
  return seen
end

---`:Review refresh`, then its LookoutRefreshed.
local function refresh(seen)
  local before = seen.n
  review("refresh")
  wait_for("the outcome of :Review refresh", function()
    return seen.n > before
  end, WAIT * 2)
end

-- User events --------------------------------------------------------------------------------------------------

describe("review wiring: User LookoutReviewChanged", function()
  case("FR-030: fires { tab, what = 'panel' } when the panel draws and { tab, what = 'file' } when the pane shows a file", function()
    start()
    local rec = screen.record_events()
    local tab = open_review("142")
    shown(AUTH, HEAD)
    wait_for("a panel and a file event naming the tab", function()
      local seen = {}
      for _, c in ipairs(rec.changes) do
        if c.tab == tab then
          seen[c.what] = true
        end
      end
      return seen.panel and seen.file
    end, nil, function()
      return rec.changes
    end)
  end)

  case("FR-035: a viewed mark fires { tab, what = 'state' }", function()
    start()
    local tab = open_review("142")
    shown(AUTH, HEAD)
    local rec = screen.record_events()
    screen.focus_file(AUTH)
    press("<Space>")
    wait_for("a state event naming the tab", function()
      return vim.iter(rec.changes):any(function(c)
        return c.tab == tab and c.what == "state"
      end)
    end, nil, function()
      return rec.changes
    end)
  end)
end)

-- The statusline ---------------------------------------------------------------------------------------------------

describe("review wiring: review_status", function()
  case("FR-038: is the current tab's review summary, and empty in a tab without a review", function()
    start()
    open_review("142")
    wait_for("the summary", function()
      return require("lookout").review_status() == "#142 · 0/7 · 0 drafts"
    end, nil, require("lookout").review_status)
    vim.api.nvim_cmd({ cmd = "tabfirst" }, {})
    eq("", require("lookout").review_status())
  end)
end)

-- Highlight groups -------------------------------------------------------------------------------------------------

describe("review wiring: highlight groups", function()
  local CHECKS = {
    LookoutChecksPass = "DiagnosticOk",
    LookoutChecksFail = "DiagnosticError",
    LookoutChecksPending = "DiagnosticWarn",
  }

  -- `:highlight clear` keeps a default link and clears a default colour: the checks groups (links) come
  -- through a colorscheme's clear, the pane's sign groups (colours) are defined again by ColorScheme.
  case("FR-031: the review groups are defined at setup and again on ColorScheme, as defaults a user's definition keeps", function()
    start()
    for group, link in pairs(CHECKS) do
      eq(link, vim.api.nvim_get_hl(0, { name = group }).link, group .. " at setup")
    end
    truthy(vim.api.nvim_get_hl(0, { name = "LookoutThreadOpen" }).fg ~= nil, "the pane's sign group at setup")
    vim.cmd("highlight clear")
    eq({}, vim.api.nvim_get_hl(0, { name = "LookoutThreadOpen" }), "the colorscheme cleared the sign group")
    vim.api.nvim_set_hl(0, "LookoutChecksFail", { fg = 0xff00ff })
    fire("ColorScheme")
    truthy(vim.api.nvim_get_hl(0, { name = "LookoutThreadOpen" }).fg ~= nil, "the sign group defined again")
    eq("DiagnosticOk", vim.api.nvim_get_hl(0, { name = "LookoutChecksPass" }).link, "Pass after ColorScheme")
    eq("DiagnosticWarn", vim.api.nvim_get_hl(0, { name = "LookoutChecksPending" }).link, "Pending after ColorScheme")
    local mine = vim.api.nvim_get_hl(0, { name = "LookoutChecksFail" })
    eq(nil, mine.link, "the user's definition is not replaced")
    eq(0xff00ff, mine.fg, "the user's colour stays")
  end)
end)

-- Tab-scoped commands ---------------------------------------------------------------------------------------------

describe("review wiring: :Review worktree and :Review close", function()
  case("AS-037: :Review worktree outside a review tab opens nothing and says so in one line", function()
    local w = start()
    open_review("142")
    vim.api.nvim_cmd({ cmd = "tabfirst" }, {})
    local before = screen.layout()
    review("worktree")
    wait_for("a message", function()
      return #messages() > 0
    end)
    settle(300)
    eq(1, #messages(), vim.inspect(messages()))
    truthy(messages()[1]:find(":Review worktree", 1, true), messages()[1])
    eq(before, screen.layout(), "nothing opened")
    eq(nil, private_worktree(w), "no private checkout")
  end)

  case("AS-033: :Review close closes the review tab it runs in, even with the current directory elsewhere", function()
    local w = start()
    local tab = open_review("142")
    vim.fn.chdir(world.tmpdir("review-wiring-elsewhere"))
    review("close")
    wait_for("the review tab to close", function()
      return not vim.api.nvim_tabpage_is_valid(tab)
    end)
    eq({}, messages(), "closed without a message")
    vim.fn.chdir(w.root)
  end)

  case("AS-033: :Review close in a tab that holds no review says so in one line and leaves every tab open", function()
    start()
    local tab = open_review("142")
    vim.api.nvim_cmd({ cmd = "tabfirst" }, {})
    local before = screen.layout()
    review("close")
    wait_for("a message", function()
      return #messages() > 0
    end)
    settle(300)
    eq(1, #messages(), vim.inspect(messages()))
    truthy(messages()[1]:find(":Review close", 1, true), messages()[1])
    eq(vim.log.levels.WARN, world.notifications()[1].level)
    eq(before, screen.layout(), "every tab as it was")
    vim.api.nvim_set_current_tabpage(tab)
    eq("#142 · 0/7 · 0 drafts", require("lookout").review_status(), "its review still runs")
  end)

  case("AS-033: closing the review tab with :tabclose ends the review: its clean private checkout of a closed PR goes", function()
    local w = start()
    local seen = record_refreshes()
    local tab = open_review("142")
    review("worktree")
    local wt = wait_for("the private checkout of #142", function()
      return screen.panel() ~= nil and vim.endswith(screen.panel_lines()[2] or "", "checked out · private") and private_worktree(w)
    end, WAIT * 2)
    close_pr(w)
    refresh(seen)
    settle(300)
    truthy(private_worktree(w) ~= nil, "kept while its review tab is open")
    vim.api.nvim_set_current_tabpage(tab)
    vim.api.nvim_cmd({ cmd = "tabclose" }, {})
    removed(w, wt)
    eq("", require("lookout").review_status(), "no review in the current tab")
  end)
end)

-- Private checkouts and the Session's refresh ------------------------------------------------------------------------

---Opens #142, reopens it in a private checkout (`edit` runs in it, if given), closes the review; answers
---the checkout, left on disk. Ends with no refresh in flight: a refresh joins the one running (session.lua),
---so a refresh the review's opening started and still running would answer the case's own
---`:Review refresh` with GitHub's state from before the case changed it. It lands here, #142 still open,
---so the checkout stays.
---@param w review_world.World
---@param seen { n: integer }   record_refreshes()'s count
---@param edit fun(dir: string)?
local function private_checkout_left(w, seen, edit)
  open_review("142")
  review("worktree")
  local wt = wait_for("the private checkout of #142", function()
    return screen.panel() ~= nil and vim.endswith(screen.panel_lines()[2] or "", "checked out · private") and private_worktree(w)
  end, WAIT * 2)
  if edit then
    edit(wt.path)
  end
  review("close")
  wait_for("no review panel", function()
    return screen.panel() == nil
  end)
  refresh(seen)
  truthy(private_worktree(w) ~= nil, "precondition: an open PR's private checkout stays on a refresh")
  return wt
end

---Another setup, so a new registry whose Session of this directory nothing met yet: as in a Neovim
---started again over the checkouts left on disk, with no file entered.
---@param w review_world.World
local function set_up_again(w)
  require("lookout").setup(w:setup_opts({ debounce_ms = 151 }))
end

describe("review wiring: another setup with review tabs open", function()
  local CLOSED = "lookout: setup ran with other options, so the review tab was closed: open it again with :Review"

  case("closes every review tab of the old setup and says so in one line; the next :Review opens one the new setup owns", function()
    local w = start()
    open_review("142")
    review("since", w.repo:rev("HEAD~1"))
    wait_for("the second review tab", function()
      return #vim.api.nvim_list_tabpages() == 3
    end, WAIT)
    set_up_again(w)
    eq(1, #vim.api.nvim_list_tabpages(), "the user's own tab alone")
    eq({ "lookout: setup ran with other options, so the 2 review tabs were closed: open them again with :Review" }, driver.messages())
    local tab = open_review("142")
    wait_for("the statusline", function()
      return require("lookout").review_status() == "#142 · 0/7 · 0 drafts"
    end, nil, require("lookout").review_status)
    review("close")
    wait_for("the tab closed", function()
      return not vim.api.nvim_tabpage_is_valid(tab)
    end)
    eq(1, #driver.messages(), vim.inspect(driver.messages()))
  end)

  case("is refused while a composer holds text not saved, which stays; saved, it goes", function()
    local w = start()
    local tab = open_review("142")
    open_file(AUTH, HEAD)
    press("c")
    local float = wait_for("the composer", function()
      local buf = vim.api.nvim_get_current_buf()
      return vim.bo[buf].buftype == "acwrite" and buf
    end)
    press("Ahalf a thought<Esc>")
    set_up_again(w)
    eq(true, vim.api.nvim_tabpage_is_valid(tab), "the review stays")
    eq({ "half a thought" }, vim.api.nvim_buf_get_lines(float, 0, -1, false))
    eq({
      "lookout: setup with other options changed nothing: a review tab holds text you have not saved or sent: save, send or discard it, then call setup again",
    }, driver.messages())
    wait_for("the old setup's statusline", function()
      return require("lookout").review_status() == "#142 · 0/7 · 0 drafts"
    end, nil, require("lookout").review_status)
    vim.cmd("write")
    set_up_again(w)
    eq(false, vim.api.nvim_tabpage_is_valid(tab), "the text is a draft now, so the tab closes")
    eq(CLOSED, driver.messages()[2])
  end)

  case("a review the old setup was still opening closes as it opens, and says so", function()
    local w = start()
    w:serve({ detail_delay_ms = 500 })
    review("142")
    wait_for("the review reading its PR", function()
      return gh.count(github.OPS.detail) > 0
    end)
    eq(1, #vim.api.nvim_list_tabpages(), "precondition: no review tab yet")
    set_up_again(w)
    wait_for("the line", function()
      return driver.messages()[1]
    end, WAIT * 2)
    eq({ CLOSED }, driver.messages())
    eq(1, #vim.api.nvim_list_tabpages())
  end)
end)

local function add_fix(dir)
  vim.fn.writefile({ "-- my unfinished fix" }, dir .. "/src/auth.lua", "a")
end

describe("review wiring: private checkouts on refresh (FR-106)", function()
  case("FR-040: a clean private checkout of a PR that closed is removed on the Session's next refresh after its tab closed", function()
    local w = start()
    local seen = record_refreshes()
    local wt = private_checkout_left(w, seen)
    close_pr(w)
    refresh(seen)
    removed(w, wt)
  end)

  case("FR-106: the first refresh of a Session met only by :Review refresh removes the clean private checkout of a closed PR", function()
    local w = start()
    local seen = record_refreshes()
    local wt = private_checkout_left(w, seen)
    set_up_again(w)
    close_pr(w)
    refresh(seen)
    removed(w, wt)
  end)

  case("FR-106: a Session another wiring module's attach made is met too: its first refresh removes the clean private checkout of a closed PR", function()
    local w = start()
    local seen = record_refreshes()
    local wt = private_checkout_left(w, seen)
    local overlay = require("lookout.wiring.overlay")
    package.loaded["lookout.wiring.overlay"] = { -- world.restart unloads the stand-in
      attach = function(deps)
        assert(deps.session_for(vim.fn.getcwd()), "the current directory's Session, made before wiring/review attaches")
        overlay.attach(deps)
      end,
    }
    set_up_again(w)
    close_pr(w)
    refresh(seen)
    removed(w, wt)
  end)
end)

describe("review wiring: private checkouts kept dirty (FR-106)", function()
  case("FR-106: a private checkout of a closed PR with uncommitted changes is kept on refresh and health_deps lists it", function()
    local w = start()
    local seen = record_refreshes()
    local wt = private_checkout_left(w, seen, add_fix)
    local deps = assert(require("lookout").health_deps())
    local session = assert(deps.session_for(vim.fn.getcwd()))
    eq({}, deps.kept_checkouts(session), "nothing kept while #142 is open")
    close_pr(w)
    refresh(seen)
    local kept = wait_for("the dirty checkout listed", function()
      local list = deps.kept_checkouts(session)
      return #list > 0 and list
    end, WAIT * 2)
    eq({ { kind = "uncommitted", dir = vim.uv.fs_realpath(wt.path) } }, kept)
    truthy(private_worktree(w) ~= nil, "kept on disk")
  end)

  case("FR-106: one with a file you edited in the review and did not write is kept, so `:w` still can; it is listed for that", function()
    local w = start()
    local seen = record_refreshes()
    local buf
    local wt = private_checkout_left(w, seen, function(dir)
      buf = vim.fn.bufadd(dir .. "/src/auth.lua")
      vim.fn.bufload(buf)
      vim.api.nvim_buf_set_lines(buf, -1, -1, true, { "-- not written yet" })
    end)
    local deps = assert(require("lookout").health_deps())
    local session = assert(deps.session_for(vim.fn.getcwd()))
    close_pr(w)
    refresh(seen)
    local kept = wait_for("the checkout listed", function()
      local list = deps.kept_checkouts(session)
      return #list > 0 and list
    end, WAIT * 2)
    eq({ { kind = "unsaved", dir = vim.uv.fs_realpath(wt.path) } }, kept)
    vim.api.nvim_buf_call(buf, function()
      vim.cmd("silent write")
    end)
    local lines = vim.fn.readfile(wt.path .. "/src/auth.lua")
    eq("-- not written yet", lines[#lines])
  end)

  case("FR-106: a dirty private checkout of a closed PR left on disk is listed after the first refresh of a Session met only by FocusGained", function()
    local w = start()
    local seen = record_refreshes()
    local wt = private_checkout_left(w, seen, add_fix)
    set_up_again(w)
    close_pr(w)
    local before = seen.n
    fire("FocusGained")
    wait_for("FocusGained's refresh", function()
      return seen.n > before
    end, WAIT * 2)
    local deps = assert(require("lookout").health_deps())
    local session = assert(deps.session_for(vim.fn.getcwd()))
    local kept = wait_for("the dirty checkout listed", function()
      local list = deps.kept_checkouts(session)
      return #list > 0 and list
    end, WAIT * 2)
    eq({ { kind = "uncommitted", dir = vim.uv.fs_realpath(wt.path) } }, kept)
  end)
end)

-- gF ------------------------------------------------------------------------------------------------------------------

describe("review wiring: gF", function()
  case("AS-030: gF opens the working tree's file in a new tab after the review tab, which stays as it was", function()
    local w = start()
    local tab = open_review("142")
    local win = open_file(AUTH, HEAD)
    local layout = screen.layout()
    local tabs = #vim.api.nvim_list_tabpages()
    screen.focus(win, 40)
    press("gF")
    wait_for("the working tree's src/auth.lua", function()
      return screen.buf_path(vim.api.nvim_get_current_buf()) == w:path(AUTH)
    end)
    eq(tabs + 1, #vim.api.nvim_list_tabpages(), "one tab more")
    eq(vim.api.nvim_tabpage_get_number(tab) + 1, vim.api.nvim_tabpage_get_number(0), "right after the review tab")
    eq(39, vim.api.nvim_win_get_cursor(0)[1])
    local kept = vim.tbl_filter(function(t)
      return t.tab ~= vim.api.nvim_get_current_tabpage()
    end, screen.layout())
    eq(layout, kept, "the review tab and the user's tabs unchanged")
  end)

  case("AS-030: in the split's base window gF opens the base line's own place in the working tree, gx the base's page", function()
    local w = start()
    local tab = open_review("142")
    screen.focus(open_file(AUTH, HEAD), 32)
    press("t")
    local split = wait_for("the side-by-side diff", screen.split)
    -- base lines 46-60 are head lines 48-62, and main (the working tree) is the base
    screen.focus(split.base, 48)
    press("gx")
    wait_for("the base's page", function()
      return vim.list_contains(world.opened(), ("%s/blob/%s/%s#L48"):format(content.URL, w:pr().base, AUTH))
    end, nil, world.opened)
    press("gF")
    wait_for("the working tree's src/auth.lua", function()
      return vim.api.nvim_get_current_tabpage() ~= tab and screen.buf_path(vim.api.nvim_get_current_buf()) == w:path(AUTH)
    end)
    eq({ 48, "local v48 = 48" }, { vim.api.nvim_win_get_cursor(0)[1], vim.api.nvim_get_current_line() })
  end)
end)

-- A branch review's own file -----------------------------------------------------------------------------------------

describe("review wiring: a branch review's file", function()
  local USER = "src/user.lua"

  ---`:Review` on a branch that changes src/user.lua, that file in the pane: the review opens its first file
  ---itself. No key opens it again, so no read of it is under way when a case takes it from the disk.
  ---@return review_world.World w, integer win, integer buf
  local function branch_review()
    local w = start({ before = on_topic })
    review()
    local win, buf
    wait_for("the branch review's src/user.lua in the pane", function()
      win, buf = screen.pane()
      return buf ~= nil and vim.endswith(vim.api.nvim_buf_get_name(buf), "/" .. USER)
    end, WAIT * 2)
    return w, win, buf
  end

  case("FR-037: gx opens the last commit's page at that commit's line, wherever uncommitted lines moved it", function()
    local w, win, buf = branch_review()
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "-- mine 1", "-- mine 2" })
    screen.focus(win, 7)
    press("gx")
    wait_for("the page", function()
      return vim.list_contains(world.opened(), ("%s/blob/%s/%s#L5"):format(content.URL, w.repo:rev("HEAD"), USER))
    end, nil, world.opened)
    vim.bo[buf].modified = false
  end)

  case("FR-037: gF on a file no longer on disk says so in one line and opens no tab", function()
    local w, _, buf = branch_review()
    local tabs = #vim.api.nvim_list_tabpages()
    screen.focus_file("src/user.lua")
    vim.api.nvim_win_set_buf(assert(screen.pane()), vim.api.nvim_create_buf(false, true))
    vim.api.nvim_buf_delete(buf, { force = true })
    vim.fn.delete(w:path(USER))
    press("gF")
    wait_for("the message", function()
      return #messages() > 0
    end)
    w.repo:git({ "checkout", "--", USER }) -- the case deleted it, not lookout
    eq({ "lookout: src/user.lua is not in the working tree" }, messages())
    eq(tabs, #vim.api.nvim_list_tabpages())
  end)

  case("FR-037: in your own window on the reviewed file, in another tab, lookout's keys are not there", function()
    local _, win = branch_review()
    local review_tab = vim.api.nvim_get_current_tabpage()
    vim.api.nvim_set_current_win(win)
    truthy(screen.lookout_map(vim.api.nvim_win_get_buf(win), "gF"), "precondition: the review's window has them")
    vim.cmd("tab split")
    eq(nil, screen.lookout_map(vim.api.nvim_get_current_buf(), "gF"))
    eq(nil, screen.lookout_map(vim.api.nvim_get_current_buf(), "]f"))
    vim.api.nvim_set_current_tabpage(review_tab)
    truthy(screen.lookout_map(vim.api.nvim_get_current_buf(), "gF"), "and back in the review they are")
  end)
end)

-- R on a head that cannot be read ------------------------------------------------------------------------------------

describe("review wiring: R on a pushed head whose files cannot be read", function()
  case("empties the pane of the old head's file, and says so for a comment key; the next R shows the new head's", function()
    local shim = world.tmpdir("failing-git")
    local flag = shim .. "/fails"
    local w = start({
      before = function()
        -- `git diff` fails while the flag file is there; everything else is the git that was on the PATH
        local git = vim.fn.exepath("git")
        vim.fn.writefile({
          "#!/bin/sh",
          ('if [ -e "%s" ]; then for a in "$@"; do if [ "$a" = diff ]; then echo "fatal: no diff today" >&2; exit 128; fi; done; fi'):format(flag),
          ('exec "%s" "$@"'):format(git),
        }, shim .. "/git")
        vim.uv.fs_chmod(shim .. "/git", 493) -- 0755
        require("support.cleanup").after_this_testcase(require("support.fake_git").env({ PATH = shim .. ":" .. vim.env.PATH })())
      end,
    })
    open_review("142")
    local pushed = vim.list_extend({ "-- pushed" }, HEAD)
    w:push({ [AUTH] = pushed })
    w:serve()
    vim.fn.writefile({}, flag)
    screen.focus_panel("^#142")
    press("R")
    wait_for("the pane without a file", function()
      local _, buf = screen.pane()
      return buf ~= nil and screen.buf_path(buf) == "" and vim.deep_equal({ "" }, screen.buf_lines(buf))
    end, WAIT * 2)
    local said = messages()
    eq(1, #said, vim.inspect(said))
    truthy(said[1]:find("no diff today", 1, true), said[1])
    eq({}, screen.paths(screen.panel_lines()), "no file of the old head is listed")
    screen.focus(assert(screen.panel()), 1)
    press("c")
    wait_for("the comment key's answer", function()
      return #messages() == 2
    end, nil, messages)
    eq("lookout: the review shows no file to comment on: open one from the panel first", messages()[2])

    vim.fn.delete(flag)
    press("R")
    shown(AUTH, pushed)
    truthy(screen.file(screen.panel_lines(), AUTH), "and its files are listed")
  end)
end)

-- FocusGained ------------------------------------------------------------------------------------------------------

describe("review wiring: FocusGained", function()
  case("FR-035: FocusGained reloads the review document: a viewed mark another Neovim stored shows", function()
    local w = start()
    open_review("142")
    shown(AUTH, HEAD)
    local store = require("lookout.shell.store").new({
      common_dir = w.git_dir,
      repo = { host = "github.com", owner = "lookout", name = "demo" },
      writer = "/another/neovim",
      rev_id = function()
        return tostring(vim.uv.hrtime())
      end,
      now = os.time,
      on_lost = function() end,
      on_notice = function() end,
      on_dropped = function() end,
      log = function() end,
    })
    local key = { kind = "pr", n = content.PR }
    local loaded, saved
    store.load(key, function(r)
      loaded = r
    end)
    wait_for("the other Neovim's load", function()
      return loaded ~= nil
    end)
    local doc = assert(loaded.ok and loaded.value.loaded.doc, vim.inspect(loaded))
    local blob = vim.trim(w.repo:query({ "rev-parse", w:pr().head .. ":src/user.lua" }))
    local mine = require("lookout.core.review_doc").apply(doc, {
      { kind = "put_viewed", viewed = { path = "src/user.lua", blob = blob } },
    }, { now = os.time(), rev_ids = { "other-rev-1" } })
    store.save(key, doc, mine, function(r)
      saved = r
    end)
    wait_for("the other Neovim's save", function()
      return saved ~= nil
    end)
    truthy(saved.ok, vim.inspect(saved))
    eq("Files  0/7 viewed", files_header(), "not seen before FocusGained")
    fire("FocusGained")
    wait_for("the other Neovim's mark", function()
      return files_header() == "Files  1/7 viewed"
    end, nil, files_header)
    eq("viewed", assert(screen.file(screen.panel_lines(), "src/user.lua")).status)
  end)
end)

-- Leaving Neovim ----------------------------------------------------------------------------------------------------

describe("review wiring: VimLeavePre", function()
  case("FR-100: a mark made just before Neovim quits is stored, however slow the disk is", function()
    local w = start()
    open_review("142")
    shown(AUTH, HEAD)
    local fsync = vim.uv.fs_fsync
    vim.uv.fs_fsync = function(fd, cb)
      vim.defer_fn(function()
        fsync(fd, cb)
      end, 200)
    end
    local good, e = xpcall(function()
      screen.focus_panel(vim.pesc(AUTH))
      press("<Space>")
      eq({}, cw.review_files(w), "the mark was stored before Neovim quit: this case shows nothing")
      vim.api.nvim_exec_autocmds("VimLeavePre", {})
    end, debug.traceback)
    vim.uv.fs_fsync = fsync
    truthy(good, e)
    local file = assert(cw.review_files(w)[1], "nothing was stored")
    truthy(assert(vim.json.decode(table.concat(vim.fn.readfile(file), "\n"))).viewed[AUTH], "the mark is not in " .. file)
    eq({}, messages())
  end)
end)

-- buf_changed --------------------------------------------------------------------------------------------------------

describe("review wiring: the buf_changed slot", function()
  case("FR-064: an edit of a branch review's file updates its counts once the pause passed", function()
    local w = start({ before = on_topic })
    review()
    local function user_line()
      if screen.panel() == nil then
        return nil
      end
      local f = screen.file(screen.panel_lines(), "src/user.lua")
      return f and f.text
    end
    wait_for("the branch review's src/user.lua", function()
      return user_line() == "    M src/user.lua  +1 −1"
    end, WAIT * 2, user_line)
    local _, buf = open_file("src/user.lua")
    eq(w:path("src/user.lua"), screen.buf_path(buf), "the real file")
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "-- added while reviewing" })
    fire("TextChanged", buf)
    wait_for("the edited counts", function()
      return user_line() == "    M src/user.lua  +2 −1"
    end, WAIT * 2, user_line)
    vim.bo[buf].modified = false
  end)
end)

-- :Review pick and the catch-up -------------------------------------------------------------------------------------

describe("review wiring: :Review pick", function()
  case("FR-010: :Review pick offers the open PRs and opens the one chosen", function()
    start()
    local seen = record_refreshes()
    refresh(seen)
    review("pick")
    local pick = wait_for("the picker", function()
      return world.selects()[1]
    end)
    eq(1, #pick.items, vim.inspect(pick.items))
    pick.choose(1)
    wait_for("the review panel of #142", panel_ready)
  end)
end)

describe("review wiring: the catch-up", function()
  case("AS-063: :Review since <rev> reaches History's catch-up through the seam: the catch-up tab opens over <rev>..head", function()
    local w = start()
    review("since", w.initial)
    local header = ("main · %s..%s"):format(rw.short(w.initial), rw.short(w.repo:rev("main")))
    wait_for("the catch-up panel", function()
      return screen.panel() ~= nil and screen.find(screen.panel_lines(), "^" .. vim.pesc(header)) ~= nil
    end, WAIT * 2, function()
      return screen.panel() and screen.panel_lines() or messages()
    end)
    eq({}, messages())
  end)

  case("FR-021: :Review on the default branch with no merge to start a first catch-up from says so in one line and opens no tab", function()
    start()
    local before = screen.layout()
    review()
    wait_for("a message", function()
      return #messages() > 0
    end, WAIT * 2)
    settle(300)
    eq(1, #messages(), vim.inspect(messages()))
    truthy(messages()[1]:find("catch-up", 1, true), messages()[1])
    eq(before, screen.layout(), "no tab")
  end)
end)

describe("group.default-target-says: :Review alone when gh cannot read the open PRs", function()
  case("opens the branch review from git alone and says in one line that the PRs could not be read, and why", function()
    start({
      checkout = {},
      serve = { responses = { [github.OPS.index] = { { stderr = "error connecting to api.github.com\n", exit = 1, repeats = true } } } },
    })
    review()
    wait_for("the branch's review", function()
      return screen.panel() ~= nil and screen.find(screen.panel_lines(), "^feature/auth") ~= nil and files_header() ~= nil
    end, WAIT * 2, messages)
    local said = vim.tbl_filter(function(m)
      return m:find("the open PRs could not be read", 1, true) ~= nil
    end, messages())
    eq(1, #said, vim.inspect(messages()))
    truthy(said[1]:find("api.github.com", 1, true) and said[1]:find(":Review <number>", 1, true), said[1])
  end)
end)

-- A checked-out PR's real files -------------------------------------------------------------------------------------

describe("review wiring: a real file that moved on from the PR's head", function()
  case("the PR's added lines are marked where they are now, one a local commit changed is not, and the commit's own lines are not", function()
    local mine = { "-- mine 1", "-- mine 2", "-- mine 3" }
    local now = vim.list_extend(vim.list_slice(mine), HEAD)
    local samesite
    for i, line in ipairs(now) do
      if line == 'local samesite = "strict"' then
        samesite, now[i] = i, 'local samesite = "lax"'
      end
    end
    start({ checkout = { local_commits = { { files = { [AUTH] = now } } } } })
    rd.open_review("142")
    local _, buf = shown(AUTH, now)
    local marked = vim.tbl_filter(function(line)
      return screen.line_highlighted(buf, line, "DiffAdd")
    end, { 1, 2, 3, 4, 5, samesite })
    eq({ 4, 5 }, marked, "the PR's first two lines, below the three of mine")
  end)
end)

-- The visual twins of the comment keys -----------------------------------------------------------------------------

---The buffer-local Visual-mode mapping lookout made for `lhs` in `buf`, or nil.
local function visual_map(buf, lhs)
  return vim.api.nvim_buf_call(buf, function()
    local m = vim.fn.maparg(lhs, "x", false, true)
    if type(m) == "table" and m.buffer == 1 and type(m.desc) == "string" and m.desc:find("^lookout") then
      return m
    end
    return nil
  end)
end

describe("review wiring: the comment keys on a visual range", function()
  case("AS-049: c and S have Visual-mode twins in an object buffer, none in the panel", function()
    start()
    open_review("142")
    local _, buf = shown(AUTH, HEAD)
    local _, panel_buf = screen.panel()
    for _, lhs in ipairs({ "c", "S" }) do
      truthy(visual_map(buf, lhs), lhs .. " in Visual mode in the file")
      eq(nil, visual_map(assert(panel_buf), lhs), lhs .. " not in the panel's Visual mode")
    end
    eq(nil, visual_map(buf, "C"), "C (the whole file) has no range")
  end)

  case("AS-049: a checked-out file's twins are <leader>rc and <leader>rS, and they go with the review", function()
    local w = start({ checkout = {} })
    open_review()
    local _, buf = open_file(AUTH, HEAD)
    eq(w:path(AUTH), screen.buf_path(buf), "the real file")
    truthy(visual_map(buf, "<leader>rc"), "<leader>rc in Visual mode")
    truthy(visual_map(buf, "<leader>rS"), "<leader>rS in Visual mode")
    eq(nil, visual_map(buf, "c"), "Visual c left to Vim")
    review("close")
    wait_for("no review panel", function()
      return screen.panel() == nil
    end)
    eq(nil, visual_map(buf, "<leader>rc"), "<leader>rc unmapped with the review")
    eq(nil, visual_map(buf, "<leader>rS"), "<leader>rS unmapped with the review")
  end)
end)

-- What a review leaves in the user's Neovim -----------------------------------------------------------------------

describe("review wiring: the buffers a review shares", function()
  ---Every extmark of lookout's namespaces in `buf`.
  local function lookout_marks(buf)
    local n = 0
    for name, ns in pairs(vim.api.nvim_get_namespaces()) do
      if name:find("^lookout") then
        n = n + #vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {})
      end
    end
    return n
  end

  for how, close in pairs({
    [":Review close"] = function()
      review("close")
    end,
    [":tabclose"] = function()
      vim.api.nvim_cmd({ cmd = "tabclose" }, {})
    end,
  }) do
    case(("AS-033: %s leaves no highlight, deleted line, sign, fold or window option of the review in the checked-out file"):format(how), function()
      local w = start({ checkout = {} })
      local signcolumn = vim.wo.signcolumn
      open_review()
      local _, buf = open_file(AUTH, HEAD)
      eq(w:path(AUTH), screen.buf_path(buf), "the real file")
      truthy(lookout_marks(buf) > 0, "drawn while the review shows it")
      close()
      wait_for("no review panel", function()
        return screen.panel() == nil
      end)
      settle(300)
      eq(0, lookout_marks(buf))
      vim.api.nvim_win_set_buf(0, buf)
      eq({ signcolumn, -1 }, { vim.wo.signcolumn, vim.fn.foldclosed(1) })
    end)
  end

  case("AS-033: two worktrees' reviews of one PR share its buffers, and each tab's keys stay its own when the other closes", function()
    local w = start()
    local wt = assert(vim.uv.fs_realpath(w.repo:add_worktree("second", "main").dir))
    require("lookout").setup(w:setup_opts({ repos = { [wt] = content.SLUG } }))
    local first = open_review("142")
    local _, buf = shown(AUTH, HEAD)
    vim.cmd("$tabnew")
    vim.cmd.tcd(vim.fn.fnameescape(wt))
    local second = open_review("142")
    truthy(second ~= first, "a second review tab")
    local _, again = shown(AUTH, HEAD)
    eq(buf, again, "one buffer for both tabs")

    local function next_file_moves(tab, other)
      vim.api.nvim_set_current_tabpage(tab)
      local win = shown(AUTH, HEAD)
      vim.api.nvim_set_current_win(win)
      press("]f")
      wait_for("the pane of the pressed tab to move on", function()
        local _, now = screen.pane()
        return now ~= nil and now ~= buf
      end)
      if other then
        vim.api.nvim_set_current_tabpage(other)
        shown(AUTH, HEAD) -- the other tab's pane did not move
      end
    end
    next_file_moves(first, second)
    vim.api.nvim_set_current_tabpage(first)
    open_file(AUTH, HEAD)
    vim.api.nvim_set_current_tabpage(second)
    review("close")
    wait_for("the second review closed", function()
      return not vim.api.nvim_tabpage_is_valid(second)
    end)
    truthy(lookout_marks(buf) > 0, "the first tab's marks stay")
    next_file_moves(first)
  end)
end)

-- init: a directory whose repository is not chosen ----------------------------------------------------------------

describe("review wiring: :Review without a chosen repository", function()
  case("AS-032: :Review 142 outside any repository says why in one line and opens no tab", function()
    local dir = world.tmpdir("review-wiring-plain")
    vim.fn.chdir(dir)
    require("lookout").setup({})
    local before = screen.layout()
    review("142")
    wait_for("a message", function()
      return #messages() > 0
    end)
    settle(300)
    eq(1, #messages(), vim.inspect(messages()))
    truthy(messages()[1]:lower():find("git", 1, true), messages()[1])
    eq(before, screen.layout(), "no tab")
  end)
end)

describe("review wiring: the Session's log", function()
  case("FR-032: every module that starts a flow of a Session is given that Session's log", function()
    -- What each module does with it is the matrix's (tests/matrix/stale_work_spec.lua). Each is built for real here,
    -- with the log it was handed kept.
    ---@type table<string, fun(...): fun(line: string)>
    local LOG_OF = {
      ["lookout.orchestrator.hunk_cache"] = function(_, log)
        return log
      end,
      ["lookout.orchestrator.object_store"] = function(_, ports)
        return ports.log
      end,
      ["lookout.orchestrator.checkouts"] = function(_, ports)
        return ports.log
      end,
      ["lookout.orchestrator.overlay"] = function(_, _, ports)
        return ports.log
      end,
      ["lookout.orchestrator.comments"] = function(_, ports)
        return ports.log
      end,
      ["lookout.orchestrator.review"] = function(_, ports)
        return ports.log
      end,
      ["lookout.orchestrator.placements"] = function(deps)
        return deps.log
      end,
      ["lookout.orchestrator.review_edits"] = function(_, _, log)
        return log
      end,
      ["lookout.orchestrator.review_record"] = function(_, tab)
        return tab.log
      end,
      ["lookout.orchestrator.reviewed"] = function(_, ports)
        return ports.log
      end,
      ["lookout.orchestrator.targets"] = function(_, ports)
        return ports.log
      end,
      ["lookout.orchestrator.history"] = function(_, ports)
        return ports.log
      end,
      ["lookout.orchestrator.review_state"] = function(_, ports)
        return ports.log
      end,
      ["lookout.shell.store"] = function(opts)
        return opts.log
      end,
    }
    local logs = {} ---@type table<string, fun(line: string)>
    for name, log_of in pairs(LOG_OF) do -- lookout is unloaded after the testcase, and these with it
      local module = require(name)
      local new = module.new
      module.new = function(...)
        logs[name] = log_of(...)
        return new(...)
      end
    end
    local w = start()
    vim.cmd.edit(vim.fn.fnameescape(w:path("src/user.lua"))) -- the overlay's HunkCache
    open_review(tostring(content.PR))
    local _, ports = require("lookout").health_deps().session_for(w.repo.dir)
    for name in vim.spairs(LOG_OF) do
      assert(logs[name], name .. " was not built")("a defect in " .. name)
    end
    local noted = vim.tbl_map(function(n)
      return n.line
    end, assert(ports).log.notes())
    for name in vim.spairs(LOG_OF) do
      truthy(vim.list_contains(noted, "a defect in " .. name), name .. ": not in the Session's log: " .. vim.inspect(noted))
    end
  end)
end)
