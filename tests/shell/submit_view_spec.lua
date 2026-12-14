-- shell/submit_view: the submit view (types/submit.lua "On screen: the submit view"; AS-047, AS-048,
-- AS-049, FR-055, FR-056) over real windows. Two lookout-safe floats in the review's tab: a read-only
-- summary ("Event: " line, "Inline  <n>" and "Into the body  <m>" sections) and the acwrite body editor,
-- which holds the cursor. Its keys (keys.views.submit): <Tab> next_event, <C-s> confirm, q cancel. It
-- offers only the PermittedEvents core/submit.allowed_events issued, each by the view's one label table.
-- world's after-each cleanup unloads lookout and closes every window, so each testcase requires the
-- module afresh.

require("support.world")

local HEAD = ("a"):rep(40)

---Closes every float, leaving a normal window current: world's reset keeps the current window, which
---must not be a float a testcase left behind.
local function close_floats()
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(w).relative ~= "" then
      pcall(vim.api.nvim_win_close, w, true)
    end
  end
end

---A testcase whose floats are closed after it, failed or not.
---@param name string
---@param body fun()
local function case(name, body)
  it(name, function()
    local ok, e = xpcall(body, debug.traceback)
    close_floats()
    if not ok then
      error(e, 0)
    end
  end)
end

---@return table
local function submit_view()
  return require("lookout.shell.submit_view")
end

---A parsed Config over `opts`.
---@param opts table?
---@return lookout.Config
local function config(opts)
  local r = require("lookout.core.config").parse(opts)
  assert(r.ok, vim.inspect(r.error))
  return r.value
end

---@return integer
local function this_tab()
  return vim.api.nvim_get_current_tabpage()
end

-- Permitted events, as core/submit issues them ---------------------------------------------------------------

---PR #142's core, written by `author`.
local function pr_core(author, viewer_is_author)
  return {
    number = 142,
    title = "Parse nested tables",
    body = "",
    author = { kind = "user", login = author },
    url = "https://github.com/acme/widgets/pull/142",
    is_draft = false,
    base_ref = "main",
    base_oid = ("b"):rep(40),
    head_ref = "feat",
    head_oid = HEAD,
    viewer_is_author = viewer_is_author,
    checks = "passing",
    updated_at = 1765447351,
  }
end

---What allowed_events offers bob on alice's open PR: Comment, Approve, Request changes.
---@return lookout.PermittedEvent[]
local function all_events()
  return require("lookout.core.submit").allowed_events({ kind = "open_pr", pr = pr_core("alice", false), mode = { kind = "snapshot" } }, "bob")
end

---What allowed_events offers bob on his own PR: Comment alone.
---@return lookout.PermittedEvent[]
local function comment_only()
  return require("lookout.core.submit").allowed_events({ kind = "open_pr", pr = pr_core("bob", true), mode = { kind = "snapshot" } }, "bob")
end

-- Drafts -------------------------------------------------------------------------------------------------

local function line_draft(id, line, body, over)
  local d = { kind = "line", id = id, path = "src/auth.lua", side = "RIGHT", commit = HEAD, line = line, snapshot = { "code " .. line }, body = body }
  return vim.tbl_extend("force", d, over or {})
end

local function range_draft(id, first, last, body, over)
  local snapshot = {}
  for l = first, last do
    snapshot[#snapshot + 1] = "code " .. l
  end
  local d = { kind = "range", id = id, path = "src/auth.lua", side = "RIGHT", commit = HEAD, range = { first = first, last = last }, snapshot = snapshot, body = body }
  return vim.tbl_extend("force", d, over or {})
end

local function file_draft(id, path, body)
  return { kind = "file", id = id, path = path, side = "RIGHT", commit = HEAD, body = body }
end

local function suggestion_draft(id, first, last, body)
  return {
    kind = "suggestion",
    id = id,
    path = "src/util.lua",
    side = "RIGHT",
    commit = HEAD,
    range = { first = first, last = last },
    snapshot = { "old " .. first },
    replacement = { "new " .. first },
    body = body,
  }
end

---A SubmitViewModel over alice's PR; `over` replaces fields.
---@param over table?
---@return lookout.SubmitViewModel
local function model(over)
  local m = {
    pr = 142,
    events = all_events(),
    inline = { line_draft("d2", 32, "draft at 32"), range_draft("d3", 45, 47, "range at 45\nsecond line") },
    to_body = { line_draft("d1", 10, "draft at 10") },
  }
  for k, v in pairs(over or {}) do
    m[k] = v
  end
  return m
end

---Events that record every call in `log`, in order.
---@return lookout.SubmitViewEvents on
---@return table[] log
local function recorder()
  local log = {}
  return {
    confirm = function(choice, body)
      log[#log + 1] = { "confirm", choice, body }
    end,
    cancel = function()
      log[#log + 1] = { "cancel" }
    end,
  }, log
end

-- Observing the view ------------------------------------------------------------------------------------------

---@class submit_view_spec.View
---@field summary { win: integer, buf: integer }
---@field editor { win: integer, buf: integer }

---The submit view's floats in `tab` (default: the current tab), found as the acceptance tests find
---them: the summary is a lookout-safe float holding an "Event: " line, the editor a lookout-safe acwrite
---buffer.
---@param tab integer?
---@return submit_view_spec.View?
local function find_view(tab)
  local summary, editor
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab or 0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    if vim.b[buf].lookout_safe == true and vim.api.nvim_win_get_config(win).relative ~= "" then
      if vim.bo[buf].buftype == "acwrite" then
        editor = { win = win, buf = buf }
      elseif vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]:find("^Event: ") then
        summary = { win = win, buf = buf }
      end
    end
  end
  return summary and editor and { summary = summary, editor = editor } or nil
end

---@param tab integer?
---@return submit_view_spec.View
local function the_view(tab)
  return assert(find_view(tab), "no submit view is open")
end

---@param buf integer
---@return string[]
local function lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

---@param view submit_view_spec.View
---@return string
local function event_line(view)
  return lines(view.summary.buf)[1]
end

---@param win integer
---@return string
local function title_of(win)
  local title = vim.api.nvim_win_get_config(win).title
  if type(title) == "table" then
    return table.concat(vim.tbl_map(function(c)
      return c[1]
    end, title))
  end
  return title or ""
end

---@param keys string
local function press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

---Types `body` into the editor, replacing what it holds, and leaves normal mode.
---@param view submit_view_spec.View
---@param body string
local function type_body(view, body)
  vim.api.nvim_set_current_win(view.editor.win)
  press('gg"_dGi' .. body .. "<Esc>")
end

---The buffer-local lookout map for `lhs` in `mode`, or nil.
---@param buf integer
---@param mode string
---@param lhs string
---@return table?
local function lookout_map(buf, mode, lhs)
  local want = vim.api.nvim_replace_termcodes(lhs, true, true, true)
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, mode)) do
    local raw = m.lhsraw or vim.api.nvim_replace_termcodes(m.lhs, true, true, true)
    local hit = raw == want or m.lhsrawalt == want
    if hit and type(m.desc) == "string" and m.desc:find("^lookout") then
      return m
    end
  end
  return nil
end

---Runs the event loop until neither float of `view` is open.
---@param view submit_view_spec.View
local function await_closed(view)
  await(function()
    return not vim.api.nvim_win_is_valid(view.summary.win) and not vim.api.nvim_win_is_valid(view.editor.win)
  end, nil, "the submit view closed")
end

---Lets scheduled callbacks (WinClosed handlers, buffer wipes) run.
local function settle()
  vim.wait(30, function()
    return false
  end)
end

---A control character other than `\t`: C0, DEL, or a UTF-8 C1 (U+0080..U+009F).
---@param s string
---@return boolean
local function has_control(s)
  return s:find("[%z\1-\8\10-\31\127]") ~= nil or s:find("\194[\128-\159]") ~= nil
end

-- Opening ---------------------------------------------------------------------------------------------------

describe("submit_view.open", function()
  case("opens a read-only safe summary float above an empty safe acwrite body editor that holds the cursor (AS-047)", function()
    local src = vim.api.nvim_get_current_win()
    submit_view().new(config()).open(this_tab(), model(), recorder())
    local view = the_view()
    eq(view.editor.win, vim.api.nvim_get_current_win(), "the body editor holds the cursor")
    truthy(src ~= view.editor.win)
    eq({ "" }, lines(view.editor.buf), "the body editor starts empty")
    eq("acwrite", vim.bo[view.editor.buf].buftype)
    eq(false, vim.bo[view.editor.buf].modeline)
    eq(false, vim.bo[view.editor.buf].modified)
    eq("nofile", vim.bo[view.summary.buf].buftype, "the summary is not acwrite")
    eq(false, vim.bo[view.summary.buf].modifiable, "the summary is read-only")
    eq(false, vim.bo[view.summary.buf].modeline)
    eq(true, vim.b[view.summary.buf].lookout_safe)
    truthy(vim.fn.win_screenpos(view.summary.win)[1] < vim.fn.win_screenpos(view.editor.win)[1], "the summary sits above the editor")
  end)

  case("labels every offered event in ReviewEvent order: Comment, Approve, Request changes, Comment chosen first (AS-047)", function()
    submit_view().new(config()).open(this_tab(), model(), recorder())
    eq("Event: [Comment]  Approve  Request changes", event_line(the_view()))
  end)

  case("on the viewer's own PR offers Comment alone and names no other event (AS-048)", function()
    submit_view().new(config()).open(this_tab(), model({ events = comment_only() }), recorder())
    local view = the_view()
    eq("Event: [Comment]", event_line(view))
    local all = table.concat(lines(view.summary.buf), "\n")
    truthy(not all:find("Approve", 1, true) and not all:find("Request changes", 1, true), all)
  end)

  case("lists the inline drafts and, per draft going into the body, path:line with its code quoted (AS-049)", function()
    local m = model({
      inline = {
        line_draft("d2", 32, "draft at 32\nmore"),
        range_draft("d3", 45, 47, "range at 45"),
        file_draft("d4", "README.md", "file note"),
        suggestion_draft("d5", 7, 7, "use new"),
      },
      to_body = {
        file_draft("d6", "docs/old.md", "gone file"),
        line_draft("d1", 10, "draft at 10"),
        range_draft("d7", 20, 21, "on the base", { side = "LEFT" }),
      },
    })
    submit_view().new(config()).open(this_tab(), m, recorder())
    eq({
      "Event: [Comment]  Approve  Request changes",
      "Inline  4",
      "  src/auth.lua:32  draft at 32",
      "  src/auth.lua:45-47  range at 45",
      "  README.md  file note",
      "  src/util.lua:7  use new",
      "Into the body  3",
      "  docs/old.md  gone file",
      "  src/auth.lua:10  draft at 10",
      "    > code 10",
      "  src/auth.lua:20-21 (LEFT)  on the base",
      "    > code 20",
      "    > code 21",
    }, lines(the_view().summary.buf))
  end)

  case("shows both section headers with 0 when empty, and a draft with no text by its place alone (FR-056)", function()
    submit_view().new(config()).open(this_tab(), model({ inline = {}, to_body = {} }), recorder())
    eq({ "Event: [Comment]  Approve  Request changes", "Inline  0", "Into the body  0" }, lines(the_view().summary.buf))
    close_floats()
    settle()
    submit_view().new(config()).open(this_tab(), model({ inline = { line_draft("d1", 3, "") }, to_body = {} }), recorder())
    eq("  src/auth.lua:3", lines(the_view().summary.buf)[3])
  end)

  case("names the PR in the summary's title and the keys in the editor's title", function()
    submit_view().new(config()).open(this_tab(), model(), recorder())
    local view = the_view()
    eq("submit review · #142", title_of(view.summary.win))
    eq("review body  <Tab> event · <C-s> submit · q cancel", title_of(view.editor.win))
  end)

  case("refuses a model whose events are empty, built by hand, or copied, opening nothing (FR-055)", function()
    local issued = all_events()
    for name, events in pairs({
      empty = {},
      by_hand = { { event = "COMMENT", permitted = true } },
      copied = { vim.deepcopy(issued[1]) },
    }) do
      local ok, e = pcall(submit_view().new(config()).open, this_tab(), model({ events = events }), recorder())
      eq(false, ok, name .. " was accepted")
      truthy(tostring(e):find("PermittedEvent", 1, true), name .. ": " .. tostring(e))
      eq(nil, find_view(), name .. " opened a view")
    end
  end)

  case("puts hostile paths, bodies and code in the summary without control characters or applied modelines (AD-8)", function()
    local saved = vim.o.modeline
    vim.o.modeline = true
    local hostile = line_draft("d1", 1, "vim: set ts=3:\27[2J\r", {
      path = "src/a\27]8;;x\27\\.lua",
      snapshot = { "# vim: set tw=77:\7nul\0byte\194\155" },
    })
    local ok, e = pcall(function()
      submit_view().new(config()).open(this_tab(), model({ inline = { hostile }, to_body = { hostile } }), recorder())
      local view = the_view()
      for _, l in ipairs(lines(view.summary.buf)) do
        truthy(not has_control(l), "a control character on screen: " .. vim.inspect(l))
      end
      eq(8, vim.bo[view.summary.buf].tabstop, "no modeline applied to the summary")
      eq(0, vim.bo[view.summary.buf].textwidth, "no modeline applied to the summary")
    end)
    vim.o.modeline = saved
    assert(ok, e)
  end)

  case("opens in another tab without taking the cursor from the current one", function()
    local first = this_tab()
    vim.cmd("tabnew")
    local second = this_tab()
    local here = vim.api.nvim_get_current_win()
    submit_view().new(config()).open(first, model(), recorder())
    eq(second, this_tab())
    eq(here, vim.api.nvim_get_current_win())
    eq(nil, find_view(second), "nothing opened in the current tab")
    truthy(find_view(first), "the view is in the review's tab")
    vim.cmd("tabclose")
  end)
end)

-- Keys -------------------------------------------------------------------------------------------------------

describe("submit_view keys", function()
  case("<Tab> walks Comment, Approve and Request changes by their labels and wraps (AS-047)", function()
    submit_view().new(config()).open(this_tab(), model(), recorder())
    local view = the_view()
    local seen = { event_line(view) }
    for _ = 1, 3 do
      press("<Tab>")
      seen[#seen + 1] = event_line(view)
    end
    eq({
      "Event: [Comment]  Approve  Request changes",
      "Event: Comment  [Approve]  Request changes",
      "Event: Comment  Approve  [Request changes]",
      "Event: [Comment]  Approve  Request changes",
    }, seen)
  end)

  case("with one offered event <Tab> keeps it (FR-055)", function()
    submit_view().new(config()).open(this_tab(), model({ events = comment_only() }), recorder())
    press("<Tab><Tab>")
    eq("Event: [Comment]", event_line(the_view()))
  end)

  case("<C-s> confirms the chosen PermittedEvent itself with the body, trailing empty lines dropped, and closes (FR-054)", function()
    local m = model()
    for i, expected in ipairs(m.events) do
      local on, log = recorder()
      submit_view().new(config()).open(this_tab(), m, on)
      local view = the_view()
      type_body(view, "Looks good<CR><CR>second paragraph<CR><CR>")
      for _ = 2, i do
        press("<Tab>")
      end
      press("<C-s>")
      eq(1, #log, "one event")
      eq("confirm", log[1][1])
      truthy(rawequal(expected, log[1][2]), "the confirmed choice is model.events[" .. i .. "] itself")
      truthy(require("lookout.core.submit").is_permitted(log[1][2]))
      eq("Looks good\n\nsecond paragraph", log[1][3])
      await_closed(view)
      settle()
      eq(1, #log, "closing after confirm reports no cancel")
    end
  end)

  case("<C-s> on an untouched editor confirms an empty body", function()
    local on, log = recorder()
    local m = model()
    submit_view().new(config()).open(this_tab(), m, on)
    press("<C-s>")
    eq(1, #log)
    truthy(rawequal(m.events[1], log[1][2]))
    eq("", log[1][3])
  end)

  case("q cancels and closes the view; nothing is confirmed", function()
    local on, log = recorder()
    submit_view().new(config()).open(this_tab(), model(), on)
    local view = the_view()
    type_body(view, "not sent")
    press("q")
    eq({ { "cancel" } }, log)
    await_closed(view)
    settle()
    eq(1, #log, "one cancel")
  end)

  case("closing either float any other way closes the other and reports cancel once", function()
    for _, how in ipairs({ "close", "quit", "quit!", "summary" }) do
      local on, log = recorder()
      submit_view().new(config()).open(this_tab(), model(), on)
      local view = the_view()
      type_body(view, "typed")
      if how == "summary" then
        vim.api.nvim_win_close(view.summary.win, true)
      else
        vim.api.nvim_set_current_win(view.editor.win)
        local cmd, bang = how:match("^(%a+)(!?)$")
        vim.api.nvim_cmd({ cmd = cmd, bang = bang == "!" }, {})
      end
      await_closed(view)
      settle()
      eq({ { "cancel" } }, log, how)
    end
  end)

  case(":w in the body editor sends nothing and keeps the text", function()
    local on, log = recorder()
    submit_view().new(config()).open(this_tab(), model(), on)
    local view = the_view()
    type_body(view, "draft body")
    vim.api.nvim_cmd({ cmd = "write" }, {})
    eq({}, log)
    eq({ "draft body" }, lines(view.editor.buf))
    eq(true, vim.api.nvim_win_is_valid(view.editor.win))
  end)

  case("binds the keys in normal mode in the body editor and in the summary, not in insert mode", function()
    submit_view().new(config()).open(this_tab(), model(), recorder())
    local view = the_view()
    for _, lhs in ipairs({ "<Tab>", "<C-s>", "q" }) do
      truthy(lookout_map(view.editor.buf, "n", lhs), lhs .. " in the editor")
      truthy(lookout_map(view.summary.buf, "n", lhs), lhs .. " in the summary")
      eq(nil, lookout_map(view.editor.buf, "i", lhs), lhs .. " is not an insert-mode map")
    end
  end)

  case("binds keys.views.submit as configured, and none for a key set to false", function()
    local cfg = config({ keys = { views = { submit = { next_event = "<C-n>", confirm = "<leader>s", cancel = false } } } })
    local on, log = recorder()
    local m = model()
    submit_view().new(cfg).open(this_tab(), m, on)
    local view = the_view()
    eq(nil, lookout_map(view.editor.buf, "n", "<Tab>"))
    eq(nil, lookout_map(view.editor.buf, "n", "<C-s>"))
    eq(nil, lookout_map(view.editor.buf, "n", "q"))
    eq("review body  <C-n> event · <leader>s submit", title_of(view.editor.win))
    press("<C-n>")
    eq("Event: Comment  [Approve]  Request changes", event_line(view))
    press("<leader>s")
    eq(1, #log)
    truthy(rawequal(m.events[2], log[1][2]))
  end)
end)

-- Redrawing and closing ----------------------------------------------------------------------------------

describe("submit_view redraw and close", function()
  case("opening again while open redraws in place, keeping the body and the chosen event, and confirms the new model's value", function()
    local sv = submit_view().new(config())
    local first_on, first_log = recorder()
    sv.open(this_tab(), model(), first_on)
    local view = the_view()
    type_body(view, "kept body")
    press("<Tab><Tab>")
    local on, log = recorder()
    local again = model({ inline = {}, to_body = {} })
    sv.open(this_tab(), again, on)
    local now = the_view()
    eq(view.summary.win, now.summary.win, "the same summary float")
    eq(view.editor.win, now.editor.win, "the same editor float")
    eq({ "Event: Comment  Approve  [Request changes]", "Inline  0", "Into the body  0" }, lines(now.summary.buf))
    eq({ "kept body" }, lines(now.editor.buf))
    vim.api.nvim_set_current_win(now.editor.win)
    press("<C-s>")
    eq({}, first_log, "the first open's events are replaced")
    eq(1, #log)
    truthy(rawequal(again.events[3], log[1][2]), "the redrawn model's Request changes itself")
    eq("kept body", log[1][3])
  end)

  case("a redraw whose events no longer offer the chosen one chooses Comment", function()
    local sv = submit_view().new(config())
    sv.open(this_tab(), model(), recorder())
    press("<Tab>")
    eq("Event: Comment  [Approve]  Request changes", event_line(the_view()))
    local on, log = recorder()
    local merged = model({ events = comment_only() })
    sv.open(this_tab(), merged, on)
    eq("Event: [Comment]", event_line(the_view()))
    press("<C-s>")
    truthy(rawequal(merged.events[1], log[1][2]))
  end)

  case("close(tab) closes the view and reports nothing; closing a tab with none open does nothing", function()
    local sv = submit_view().new(config())
    local on, log = recorder()
    sv.open(this_tab(), model(), on)
    local view = the_view()
    sv.close(this_tab())
    await_closed(view)
    settle()
    eq({}, log)
    sv.close(this_tab())
    eq(nil, find_view())
  end)

  case("<C-s> confirms the PermittedEvent the summary shows chosen, even after the caller reorders its events list", function()
    local on, log = recorder()
    local m = model()
    local approve = m.events[2]
    submit_view().new(config()).open(this_tab(), m, on)
    press("<Tab>")
    eq("Event: Comment  [Approve]  Request changes", event_line(the_view()))
    m.events[2], m.events[3] = m.events[3], m.events[2]
    press("<C-s>")
    eq(1, #log)
    truthy(rawequal(approve, log[1][2]), "the chosen Approve itself, not whatever now sits at its index")
  end)

  case("opening in a tab that is no longer valid draws nothing and reports cancel once, on the next tick", function()
    local home = this_tab()
    vim.cmd("tabnew")
    local gone = this_tab()
    vim.cmd("tabclose")
    eq(home, this_tab())
    local wins = #vim.api.nvim_list_wins()
    local on, log = recorder()
    submit_view().new(config()).open(gone, model(), on)
    eq({}, log, "nothing is reported while open is still running")
    eq(wins, #vim.api.nvim_list_wins(), "no float was drawn")
    await(function()
      return #log > 0
    end, nil, "the caller learns the view never opened")
    settle()
    eq({ { "cancel" } }, log, "cancel is reported once")
  end)

  case("opening again in a closed tab whose view is still recorded reports cancel to each open once", function()
    local sv = submit_view().new(config())
    vim.cmd("tabnew")
    local gone = this_tab()
    local first_on, first_log = recorder()
    sv.open(gone, model(), first_on)
    vim.cmd("tabclose")
    local on, log = recorder()
    sv.open(gone, model(), on)
    settle()
    eq({ { "cancel" } }, log, "the second open never drew and hears cancel once")
    eq({ { "cancel" } }, first_log, "the first open's view closed with its tab")
  end)

  case("after the view closed, opening again starts fresh: empty body, Comment chosen", function()
    local sv = submit_view().new(config())
    sv.open(this_tab(), model(), recorder())
    local view = the_view()
    type_body(view, "old")
    press("<Tab>")
    press("q")
    await_closed(view)
    settle()
    sv.open(this_tab(), model(), recorder())
    local fresh = the_view()
    eq({ "" }, lines(fresh.editor.buf))
    eq("Event: [Comment]  Approve  Request changes", event_line(fresh))
  end)
end)
