-- Driving a review tab the way a user does, over review_world's PR #142 (AD-9, AD-15): start a world and
-- set lookout up, `:Review` it and wait for the panel, open a file in the pane, write a comment in the
-- composer. Every step goes through the production path (support.driver's press and review) and every
-- wait is bounded (WAIT_MS).
--
--   local rd = require("acceptance.support.review_driver")
--   local w = rd.start({ threads = true })
--   local tab = rd.open_review("142")
--   local win, buf = rd.open_file("src/auth.lua", "head")
--   rd.draft_at(40, "nit: name this")
--
-- One contract replaces the review-tab driver copied across review_keys, review_panel, review_tab, store,
-- submit, setup_health, target, integrations, comments and history specs and the comments, history and
-- review wiring specs (round-2 review, SUP rows of s10-s13 and s26). The copies drifted; the reconciled
-- contract and how each copy maps to it:
--   start(opts?)     review_keys/review_panel/review_tab/review_wiring start(opts): the same options
--                    (checkout, threads, before, serve, setup). comments_spec/store_spec/
--                    comments_wiring start: start({ comments = true, serve = ... }) (comments_world's
--                    world and serve); store_spec's setup(w, at) is start({ comments = true,
--                    setup = { repos = { [at] = content.SLUG } } }). history_wiring start(setup) is
--                    start({ setup = setup }). target_spec start(o): o.serve(w) is accepted as is (a
--                    function of the world), and o.deps maps to `deps` plus a `before_setup` hook for
--                    its telescope configuration. history_spec's and submit_spec's starts build their own
--                    cases and stay local.
--   panel_ready(opts?)
--                    the copies agreeing on "#142 Refactor auth" and a Files section are panel_ready();
--                    submit_spec and store_writes (no title check) are panel_ready({ title = false });
--                    review_wiring (src/auth.lua listed instead of the Files section) is
--                    panel_ready({ file = "src/auth.lua" }). Safe to poll right after `:Review`, before
--                    the tab exists.
--   open_review(...) every `open_review(...)` copy that runs `:Review ...` and waits for panel_ready():
--                    the wait is 2 * WAIT_MS everywhere (the wiring and setup_health copies' bound; the
--                    others' WAIT_MS only failed sooner). Answers the review's tabpage (the copies that
--                    answered nothing had callers ignoring it). store_spec/submit_spec/comments_spec's
--                    open_review() with no arguments ran `:Review 142`: call open_review("142").
--                    review_wiring's open_review also waited for the pane: follow it with
--                    wait_pane("src/auth.lua", lines).
--   open_file(path, lines?, opts?)
--                    every `open_file` copy: focuses the panel row, presses the open key, waits for the
--                    pane to show `path` (and `lines` when given), answers win, buf. `lines` is a list
--                    of the lines expected, or a revision name of review_world ("base", "c1", "head")
--                    read through content.lines(rev, path). opts.key is setup_health's open_lhs (default "<CR>");
--                    opts.ms its 2 * WAIT; opts.focus(path) replaces screen.focus_file (integrations'
--                    panel_row focus, history's focus_path). target_spec's open_file answered only the
--                    buffer: `local _, buf = rd.open_file(path)`. The copies that answered nothing
--                    (submit, store_writes) ignore the answers.
--   wait_pane(path, lines?, ms?)
--                    review_wiring's shown(path, lines); pane_shows(path, lines?) is review_keys'
--                    predicate of the same name.
--   composer()       comments/store/store_writes/comments_wiring's composer(): waits for the current
--                    window to be a lookout float holding an editable buffer; answers win, buf (store
--                    answered the buffer first: `local _, buf = rd.composer()`).
--   type_text(text, opts?)
--                    comments/store/submit/store_writes' type_text(text) presses <Esc>ggcG<text><Esc>;
--                    history/safety's type_text(win, text) is type_text(text, { win = win }), which
--                    focuses `win` and presses gg"_dGi<text><Esc> (as before: the two key sequences
--                    differ where the first line is indented, so each keeps its own).
--   write(), close_composer(), save()
--                    comments/store's write and close_composer; save() is the two in order.
--   compose(text)    history/review_panel/review_keys/review_tab's compose(text): waits for a lookout
--                    float (not for its editability, as those copies did), types, writes, closes.
--   draft_at(line, text, opts?)
--                    comments_spec's draft_at(line, text); store_spec's draft_at(line, text) and
--                    compose(line, keys, text) are draft_at(line, text) and
--                    draft_at(line, text, { keys = keys }), and it answers their `at` (the monotonic
--                    clock in ms just before the write). submit_spec's draft_at(d) is
--                    draft_at(d.line, d.body, { last = d.last }) (a visual line range, folds opened).

local driver = require("support.driver")
local world = require("support.world")
local content = require("acceptance.support.review_content")
local screen = require("acceptance.support.review_screen")
local rw = require("acceptance.support.review_world")

local M = {}

-- support.driver's triggers and waits, re-exported so a review-tab spec needs one require.
M.WAIT_MS = driver.WAIT_MS
M.press, M.review, M.wait_for, M.wait_eq, M.settle = driver.press, driver.review, driver.wait_for, driver.wait_eq, driver.settle

---The panel title of review_world's PR.
M.TITLE = ("#%d Refactor auth"):format(content.PR)

---@class review_driver.StartOpts
---@field comments boolean?                    comments_world's world and serve (threads, replies, store)
---@field checkout table?                      World:checkout's options (the PR's branch checked out)
---@field threads boolean?                     the PR carries review_world's THREADS
---@field before fun(w: review_world.World)?   runs before serve: change the model
---@field serve table|(fun(w: review_world.World): table?)|nil  the serve options, or a function of the world
---@field deps string[]?                       world.use_deps after enter
---@field before_setup fun(w: review_world.World)?  runs after enter and deps, before setup
---@field setup table?                         extra setup options, merged over World:setup_opts

---A fresh world for PR #142 served by the stand-in gh, cwd in its working tree, lookout set up.
---@param opts review_driver.StartOpts?
---@return review_world.World
function M.start(opts)
  opts = opts or {}
  local cw = opts.comments and require("acceptance.support.comments_world") or nil
  local w = cw and cw.new() or rw.new()
  if opts.checkout then
    w:checkout(opts.checkout)
  end
  if opts.threads then
    w:with_threads()
  end
  if opts.before then
    opts.before(w)
  end
  local serve = opts.serve
  if type(serve) == "function" then
    serve = serve(w)
  end
  if cw then
    cw.serve(w, serve)
  else
    w:serve(serve)
  end
  w:enter()
  if opts.deps then
    world.use_deps(opts.deps)
  end
  if opts.before_setup then
    opts.before_setup(w)
  end
  require("lookout").setup(w:setup_opts(opts.setup))
  return w
end

---@class review_driver.PanelOpts
---@field title string|false|nil  the panel's first line (default TITLE; false: not checked)
---@field file string?            a path the panel must list (in place of the Files section)

---Whether the current tab shows a review panel that has drawn: its title, and its Files section (or
---`opts.file`'s row).
---@param opts review_driver.PanelOpts?
---@return boolean
function M.panel_ready(opts)
  opts = opts or {}
  if screen.panel() == nil then
    return false -- polled from right after `:Review`, before the tab exists
  end
  local lines = screen.panel_lines()
  local title = opts.title == nil and M.TITLE or opts.title
  if title and lines[1] ~= title then
    return false
  end
  if opts.file then
    return screen.file(lines, opts.file) ~= nil
  end
  return screen.section(lines, "Files") ~= nil
end

---Runs `:Review ...` and waits (2 * WAIT_MS) for the panel; answers the review's tabpage.
---@param ... string
---@return integer tab
function M.open_review(...)
  driver.review(...)
  driver.wait_for(("the review panel of #%d"):format(content.PR), M.panel_ready, 2 * driver.WAIT_MS, function()
    return screen.panel() and screen.panel_lines() or "no review panel"
  end)
  return vim.api.nvim_get_current_tabpage()
end

---@param path string
---@param lines string[]|string|nil
---@return string[]?
local function expected_lines(path, lines)
  if type(lines) == "string" then
    return (assert(content.lines(lines, path), ("%s has no %s"):format(lines, path)))
  end
  return lines
end

---Whether the pane shows `path` (its buffer named …/path), and exactly `lines` when given (a list, or a
---revision name read through content.lines(rev, path)).
---@param path string
---@param lines string[]|string|nil
---@return boolean
function M.pane_shows(path, lines)
  local want = expected_lines(path, lines)
  local _, buf = screen.pane()
  return buf ~= nil
    and vim.endswith(vim.api.nvim_buf_get_name(buf), "/" .. path)
    and (want == nil or vim.deep_equal(want, screen.buf_lines(buf)))
end

---Waits (default WAIT_MS) for the pane to show `path` (and `lines`); answers its window and buffer.
---@param path string
---@param lines string[]|string|nil
---@param ms integer?
---@return integer win
---@return integer buf
function M.wait_pane(path, lines, ms)
  driver.wait_for("the pane to show " .. path, function()
    return M.pane_shows(path, lines)
  end, ms, function()
    local _, buf = screen.pane()
    return buf and { name = vim.api.nvim_buf_get_name(buf), lines = screen.buf_lines(buf) } or "no pane"
  end)
  local win, buf = screen.pane()
  return assert(win), assert(buf)
end

---@class review_driver.OpenFileOpts
---@field key string?                      the open key (default "<CR>")
---@field ms integer?                      the wait (default WAIT_MS)
---@field focus fun(path: string)?         puts the panel cursor on `path`'s row (default screen.focus_file)

---Opens `path` from the panel (focus its row, press the open key) and waits for the pane to show it
---(and `lines`); answers the pane's window and buffer.
---@param path string
---@param lines string[]|string|nil
---@param opts review_driver.OpenFileOpts?
---@return integer win
---@return integer buf
function M.open_file(path, lines, opts)
  opts = opts or {}
  local focus = opts.focus or screen.focus_file
  focus(path)
  driver.press(opts.key or "<CR>")
  return M.wait_pane(path, lines, opts.ms)
end

---Unfolds the panel's commit list (the Commits section starts folded) and waits for review_world's commits.
function M.expand_commits()
  screen.focus_panel("^▸ Commits")
  driver.press("<CR>")
  driver.wait_for("the commit list", function()
    return screen.find(screen.panel_lines(), "Harden session cookie", 1) ~= nil
  end)
end

---Waits for the composer: the current window a lookout float holding an editable buffer (buftype
---acwrite). Answers its window and buffer.
---@return integer win
---@return integer buf
function M.composer()
  local editing = require("acceptance.support.comments_world").editing
  driver.wait_for("the composer float", function()
    return screen.in_float() and editing() ~= nil
  end)
  local win = vim.api.nvim_get_current_win()
  return win, vim.api.nvim_win_get_buf(win)
end

---@class review_driver.TypeOpts
---@field win integer?  focus this window first, and replace its text without touching a register

---Replaces the current buffer's text with `text` (typed, so maps and the buffer's autocommands run).
---@param text string
---@param opts review_driver.TypeOpts?
function M.type_text(text, opts)
  if opts and opts.win then
    vim.api.nvim_set_current_win(opts.win)
    driver.press('gg"_dGi' .. text .. "<Esc>")
  else
    driver.press("<Esc>ggcG" .. text .. "<Esc>")
  end
end

---`:write` in the current window.
function M.write()
  vim.api.nvim_cmd({ cmd = "write" }, {})
end

---Closes the current window when it is a lookout float (a composer that stayed open).
function M.close_composer()
  if screen.in_float() then
    vim.api.nvim_cmd({ cmd = "close" }, {})
  end
end

---write(), then close_composer().
function M.save()
  M.write()
  M.close_composer()
end

---Types `text` into the composer float the last key opened, writes it and closes it.
---@param text string
function M.compose(text)
  driver.wait_for("the composer float", screen.in_float)
  M.type_text(text)
  M.save()
end

---@class review_driver.DraftOpts
---@field keys string?   the key that opens the composer (default "c"; ignored with `last`)
---@field last integer?  the draft covers `line`..`last` (a visual line selection, folds opened)

---Writes a draft on the pane's line `line`: focus it, open the composer, type `text`, write, close.
---Answers the monotonic clock (ms) just before the write.
---@param line integer
---@param text string
---@param opts review_driver.DraftOpts?
---@return number at_ms
function M.draft_at(line, text, opts)
  opts = opts or {}
  screen.focus(assert((screen.pane()), "no file pane"), line)
  if opts.last then
    vim.cmd("normal! zR") -- the unchanged runs' folds (FR-033) open, so each j moves one line
    driver.press("V" .. ("j"):rep(opts.last - line) .. "c")
  else
    driver.press(opts.keys or "c")
  end
  M.composer()
  M.type_text(text)
  local at = vim.uv.hrtime() / 1e6
  M.save()
  return at
end

return M
