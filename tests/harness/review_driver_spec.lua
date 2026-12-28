-- tests/acceptance/support/review_driver.lua: driving review_world's PR #142 through the production path.
local rd = require("acceptance.support.review_driver")
local content = require("acceptance.support.review_content")
local screen = require("acceptance.support.review_screen")
local cw = require("acceptance.support.comments_world")
local world = require("support.world")

local AUTH = "src/auth.lua"

describe("review_driver start and panel", function()
  it("start builds the world, enters it and sets lookout up; open_review answers the review's tab", function()
    local w = rd.start()
    eq(w.root, vim.fn.getcwd())
    truthy(not rd.panel_ready(), "no panel before :Review")
    local before = vim.api.nvim_get_current_tabpage()
    local tab = rd.open_review("142")
    truthy(tab ~= before, "a new tab")
    eq(vim.api.nvim_get_current_tabpage(), tab)
    truthy(rd.panel_ready())
    eq(rd.TITLE, screen.panel_lines()[1])
  end)

  it("panel_ready checks the title unless told not to, and a listed file in place of the Files section", function()
    rd.start()
    rd.open_review("142")
    truthy(rd.panel_ready({ title = false }))
    truthy(not rd.panel_ready({ title = "#7 Something else" }), "another title")
    truthy(rd.panel_ready({ file = AUTH }))
    truthy(not rd.panel_ready({ file = "no/such/file.lua" }))
  end)

  it("start runs before, serve as a function of the world, deps hook and setup's extra options in order", function()
    local order = {}
    local w = rd.start({
      threads = true,
      before = function(w)
        order[#order + 1] = "before"
        eq(#content.THREADS, #w:pr().threads, "threads put on before `before`")
      end,
      serve = function(w)
        order[#order + 1] = "serve"
        truthy(w.root)
        return nil
      end,
      before_setup = function(w)
        order[#order + 1] = "before_setup"
        eq(w.root, vim.fn.getcwd(), "after enter")
      end,
      setup = { keys = {} },
    })
    eq({ "before", "serve", "before_setup" }, order)
    truthy(w.root)
  end)

  it("open_review fails naming the panel it waited for, with what the tab shows", function()
    rd.start()
    local ok, e = pcall(rd.open_review, "999") -- no such PR: no review panel ever opens
    truthy(not ok, "no panel for #999")
    e = tostring(e)
    truthy(e:find(("timed out waiting for the review panel of #%d after %d ms; now: "):format(content.PR, 2 * rd.WAIT_MS), 1, true), e)
  end)
end)

describe("review_driver files", function()
  it("open_file opens a panel row in the pane and answers its window and buffer", function()
    rd.start()
    rd.open_review("142")
    local win, buf = rd.open_file(AUTH, "head")
    eq(buf, vim.api.nvim_win_get_buf(win))
    eq(content.lines("head", AUTH), screen.buf_lines(buf))
    truthy(rd.pane_shows(AUTH))
    truthy(rd.pane_shows(AUTH, "head"))
    truthy(rd.pane_shows(AUTH, content.lines("head", AUTH)))
    truthy(not rd.pane_shows(AUTH, { "not", "these" }))
    truthy(not rd.pane_shows("README.md"))
    local w2, b2 = rd.wait_pane(AUTH, "head")
    eq({ win, buf }, { w2, b2 })
  end)

  it("open_file takes the open key, the wait and the focus as options", function()
    rd.start()
    rd.open_review("142")
    local focused
    local _, buf = rd.open_file(AUTH, nil, {
      key = "<CR>",
      ms = 2 * world.WAIT_MS,
      focus = function(path)
        focused = path
        screen.focus_file(path)
      end,
    })
    eq(AUTH, focused)
    truthy(vim.endswith(vim.api.nvim_buf_get_name(buf), "/" .. AUTH))
  end)

  it("wait_pane fails naming the path, with what the pane shows", function()
    rd.start()
    rd.open_review("142")
    rd.open_file(AUTH)
    local ok, e = pcall(rd.wait_pane, AUTH, { "never" }, 30)
    truthy(not ok)
    truthy(tostring(e):find("timed out waiting for the pane to show " .. AUTH, 1, true), tostring(e))
    truthy(tostring(e):find("; now:", 1, true), tostring(e))
  end)

  it("a revision name the world does not have for that path is refused, not taken as 'any lines'", function()
    rd.start()
    rd.open_review("142")
    rd.open_file(AUTH)
    truthy(not pcall(rd.pane_shows, "no/such/file.lua", "head"))
  end)
end)

describe("review_driver composer", function()
  it("draft_at writes a draft on a pane line and answers the time just before the write", function()
    local w = rd.start({ comments = true })
    rd.open_review("142")
    rd.open_file(AUTH, "head")
    local t0 = vim.uv.hrtime() / 1e6
    local at = rd.draft_at(45, "a draft at 45")
    truthy(at >= t0 and at <= vim.uv.hrtime() / 1e6, "a monotonic time within the call")
    local d = rd.wait_for("the draft on disk", function()
      return cw.draft(w, "a draft at 45")
    end)
    eq("a draft at 45", d.body)
    truthy(not screen.in_float(), "the composer closed")
  end)

  it("draft_at with `last` drafts a line range; with `keys` opens the composer with them", function()
    local w = rd.start({ comments = true })
    rd.open_review("142")
    rd.open_file(AUTH, "head")
    rd.draft_at(10, "range at 10", { last = 11 })
    rd.draft_at(45, "keyed", { keys = "c" })
    rd.wait_for("both drafts on disk", function()
      return cw.draft(w, "range at 10") and cw.draft(w, "keyed")
    end)
  end)

  it("compose types into the composer a key opened, writes and closes it", function()
    local w = rd.start({ comments = true })
    rd.open_review("142")
    local win = rd.open_file(AUTH, "head")
    screen.focus(win, 45)
    rd.press("c")
    rd.compose("composed")
    rd.wait_for("the draft on disk", function()
      return cw.draft(w, "composed")
    end)
    truthy(not screen.in_float())
  end)

  it("composer answers the composer's window and buffer; type_text replaces its text, in place or in a named window", function()
    rd.start({ comments = true })
    rd.open_review("142")
    local pane = rd.open_file(AUTH, "head")
    screen.focus(pane, 45)
    rd.press("c")
    local win, buf = rd.composer()
    eq(win, vim.api.nvim_get_current_win())
    eq(buf, vim.api.nvim_win_get_buf(win))
    rd.type_text("one")
    eq({ "one" }, screen.buf_lines(buf))
    vim.api.nvim_set_current_win(pane)
    rd.type_text("two", { win = win })
    eq(win, vim.api.nvim_get_current_win())
    eq({ "two" }, screen.buf_lines(buf))
    rd.close_composer()
    truthy(not screen.in_float(), "closed")
    rd.close_composer() -- not in a float: nothing to close
  end)
end)
