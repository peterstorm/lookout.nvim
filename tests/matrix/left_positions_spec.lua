-- Two owned rules about a LEFT draft in a PR's review, whatever view the tab shows (FR-024):
--   1. Where it is POSTED (the lines GitHub can comment on, and a LEFT comment's file lines) is read from
--      the PR's merge base. Owner: lua/lookout/orchestrator/comments_reads.lua (placeable_of, file_lines).
--   2. Where it is SHOWN is the base of the span the tab loaded, the whole target's: narrowing, widening
--      and the interdiff change the view, never the panel's draft lines.
-- Siblings: orchestrator/review.lua (the narrowed and interdiff views; a describe each) and
-- orchestrator/placements.lua, which must have no way to position a submission (the catch-all).
--
--
-- A file the PR renamed has another path at the merge base: both owners read it there, which its own
-- describe pins (core/renames).
--
-- Production path only (AD-15): the real setup, `:Review`, keys through Neovim's input, real git on a
-- temporary repository with a bare origin, the stand-in gh. Observed on the panel, the composer's title,
-- the stand-in gh's call log (LOOKOUT_FAKE_GH_LOG) and the git shim's (LOOKOUT_FAKE_GIT_LOG).
--
-- The PR here is #142 rebuilt as two commits on main's "base" commit B, main itself having moved on to
-- TIP, so that every wrong base gives other line numbers for src/auth.lua's `local v<n> = <n>` lines:
--
--              v3-v5 at   the file
--   B          3-5        v1 ... v60 (review_world's base)              the merge base
--   TIP        4-6        one line on top of B's                        the PR's recorded base OID
--   C1         5-7        two lines on top of B's; src/util.lua changed the second commit's parent
--   C2         5-7        C1 with v5 (its line 7) changed               the PR's head
--
-- A LEFT draft is written at C1 while it is the head, then C2 is pushed and the review opened again, so C1
-- is both the narrowed view's base (C1..C2) and the last-reviewed head the interdiff runs from. The LEFT
-- draft on B's 3-5 and the RIGHT control on C2's line 7 are written at C2. The merge base's -U3 diff can
-- hold a comment on LEFT 1-8 (B's lines); C1..C2's only on LEFT 4-10 (C1's lines), so a submission
-- positioned from the view would lose the draft's LEFT 3 (B's line), and the whole draft with it, to the
-- review body.
--
-- The expected panel lines and posted variables are literals written from this table and observed green
-- before orchestrator/placements.lua existed: a change that needs one edited breaks FR-024. One was edited:
-- the draft written at C1 was posted in the body, and since 2026-12-27 goes on the line it stands on (FR-053).

local world = require("support.world")
local gh = require("support.gh")
local patch = require("support.patch")
local scan = require("support.source_scan")
local source = require("architecture.source")
local content = require("acceptance.support.review_content")
local screen = require("acceptance.support.review_screen")
local cw = require("acceptance.support.comments_world")
local rd = require("acceptance.support.review_driver")
local rw = require("acceptance.support.review_world")
local sv = require("acceptance.support.submit_view")

local press, wait_for, wait_eq, settle = rd.press, rd.wait_for, rd.wait_eq, rd.settle

local AUTH, UTIL = "src/auth.lua", "src/util.lua"
local SUBMIT = "LookoutAddPullRequestReview"

local B_AUTH = assert(content.lines("base", AUTH))
local TIP_AUTH = vim.list_extend({ "-- main moved on" }, B_AUTH)
local C1_AUTH = vim.list_extend({ "-- session handling", "local M = {}" }, B_AUTH)
local C2_AUTH = vim.list_extend({}, C1_AUTH)
C2_AUTH[7] = 'local v5 = "five"'
local C1_UTIL = assert(content.lines("base", UTIL))
C1_UTIL[2] = "local t2 = 22"

---The panel's Pending section, in every view.
local PENDING = {
  "Pending  3 drafts",
  "  src/auth.lua:2  left at the first commit",
  "  src/auth.lua:3-5  left on the merge base",
  "  src/auth.lua:7  right control",
}

---The posted mutation's `variables` with each object's keys sorted; <C2> stands for the head's SHA. The
---draft written at C1 stands on the same line of the merge base, so it is posted on it (FR-053).
local POSTED = table.concat({
  [[{"body":"Overall","commitOID":"<C2>","event":"COMMENT","pullRequestId":"PR_kwDO142","threads":[]],
  [[{"body":"left at the first commit","line":2,"path":"src/auth.lua","side":"LEFT"},]],
  [[{"body":"left on the merge base","line":5,"path":"src/auth.lua","side":"LEFT","startLine":3,"startSide":"LEFT"},]],
  [[{"body":"right control","line":7,"path":"src/auth.lua","side":"RIGHT"}]}]],
})

---JSON with every object's keys sorted. Lua's table order decides the key order lookout sends and varies
---between runs; everything else in the string is what was sent.
---@param v any  a decoded JSON value
---@return string
local function canonical(v)
  if type(v) ~= "table" then
    return (vim.json.encode(v):gsub("\\/", "/")) -- older Neovims escape "/"
  elseif vim.islist(v) then
    return "[" .. table.concat(vim.tbl_map(canonical, v), ",") .. "]"
  end
  local keys = vim.tbl_keys(v)
  table.sort(keys)
  return "{" .. table.concat(vim.tbl_map(function(k)
    return canonical(k) .. ":" .. canonical(v[k])
  end, keys), ",") .. "}"
end

-- The world ------------------------------------------------------------------------------------------------

---lookout's random ids count up for this testcase: a review's threads go out in draft id order, so the
---order the drafts were written in is the order posted.
local function ids_in_order()
  local n = 0
  require("support.cleanup").after_this_testcase(patch.field(vim.uv, "random", function(bytes)
    n = n + 1
    return ("%0" .. bytes .. "d"):format(n)
  end)())
end

---Points the stand-in at the model, accepting a posted review.
---@param w review_world.World
local function serve(w)
  local review = fixture("graphql/submit/my_reviews.json").review
  local created = { data = { addPullRequestReview = { pullRequestReview = review } } }
  cw.serve(w, {
    review = { responses = { [SUBMIT] = { { stdout_state = { list = "reviews", template = created }, append = { to = "reviews", value = review } } } } },
  })
end

---Runs `show`, a key that draws src/auth.lua in the pane, and answers the side-by-side pair once drawn:
---`base` on its left, `head` on its right. It waits for the drawing itself (the "file" event), as the
---pane may hold the same lines before it, in windows the drawing replaces.
---@param base string[]
---@param head string[]
---@param show fun()
---@return { base: integer, head: integer }
local function split_after(base, head, show)
  local events = screen.record_events()
  show()
  wait_for("the pane drawn", function()
    return vim.iter(events.changes):any(function(c)
      return c.what == "file"
    end)
  end)
  local s = assert(screen.split(), "src/auth.lua is not shown side by side")
  eq(base, screen.buf_lines(vim.api.nvim_win_get_buf(s.base)), "the base side")
  eq(head, screen.buf_lines(vim.api.nvim_win_get_buf(s.head)), "the head side")
  return s
end

---The review just opened, its first file (src/auth.lua) switched to side by side.
---@param head string[]
---@return { base: integer, head: integer }
local function split_whole(head)
  local win = rd.wait_pane(AUTH, head)
  return split_after(B_AUTH, head, function()
    screen.focus(win, 1)
    press("t")
  end)
end

---c on lines first..last of `win` (folds opened, so each j moves one line); answers the composer's window
---and buffer.
---@param win integer
---@param first integer
---@param last integer
---@return integer win
---@return integer buf
local function comment_on(win, first, last)
  screen.focus(win, first)
  vim.cmd("normal! zR")
  press(first == last and "c" or ("V" .. ("j"):rep(last - first) .. "c"))
  return rd.composer()
end

---@param win integer
---@param first integer
---@param last integer
---@param body string
local function draft_on(win, first, last, body)
  comment_on(win, first, last)
  rd.type_text(body)
  rd.save()
end

---@class left_positions.Pr
---@field merge_base string   B
---@field tip string          TIP, the PR's base OID
---@field first string        C1
---@field head string         C2

---#142 reviewed at C1, C2 pushed, the review open again on the whole PR with the three drafts pending.
---@return left_positions.Pr
local function open_with_drafts()
  ids_in_order()
  local w = cw.new()
  local pr = w:pr()
  local b = pr.base
  local tip = w.repo:commit_on(b, content.texts({ [AUTH] = TIP_AUTH }), "Move main on")
  w.repo:origin_git({ "update-ref", "refs/heads/main", tip })
  pr.head, pr.commits = b, {}
  ---A commit on the PR's head; GitHub's file counts run from the merge base, its base OID is main's tip.
  local function commit(files, message)
    pr.base = b
    local sha = w:push(files, message)
    pr.base = tip
    serve(w)
    return sha
  end

  local first = commit({ [AUTH] = C1_AUTH, [UTIL] = C1_UTIL }, "Add a header")
  w:enter()
  require("lookout").setup(w:setup_opts())
  rd.open_review("142")
  draft_on(split_whole(C1_AUTH).base, 2, 2, "left at the first commit")
  wait_eq("the draft at the first commit", "Pending  1 draft", sv.pending_header)
  wait_eq("the first commit recorded as reviewed", first, function()
    return vim.trim(w.repo:query({ "rev-parse", "--verify", "-q", rw.REFS.reviewed(142) }, { allow_failure = true }))
  end)
  screen.focus(assert(screen.panel()), 1)
  press("q")
  wait_for("the review tab closed", function()
    return #vim.api.nvim_list_tabpages() == 1
  end)

  local head = commit({ [AUTH] = C2_AUTH }, "Change v5")
  rd.open_review("142")
  local s = split_whole(C2_AUTH)
  draft_on(s.base, 3, 5, "left on the merge base")
  draft_on(s.head, 7, 7, "right control")
  wait_eq("the drafts in the whole view", PENDING, sv.pending)
  return { merge_base = b, tip = tip, first = first, head = head }
end

-- The views ------------------------------------------------------------------------------------------------

---Waits until the panel lists exactly `paths`: the view is drawn.
local function wait_files(what, paths)
  wait_eq(what, paths, function()
    return screen.paths(screen.panel_lines())
  end)
end

---Each view showing C1..C2, and the key that enters it from the whole PR.
local VIEWS = {
  {
    name = "the view narrowed to the second commit",
    enter = function()
      if not screen.find(screen.panel_lines(), "Change v5") then
        screen.focus_panel("^▸ Commits")
        press("<CR>")
      end
      screen.focus_panel("Change v5")
      press("<CR>")
    end,
  },
  {
    name = "the interdiff since the last-reviewed head",
    enter = function()
      screen.focus_panel("^↻ 1 commit since your last look %[i%]$")
      press("i")
    end,
  },
}

local function enter(view)
  view.enter()
  wait_files(view.name, { AUTH }) -- the whole PR lists src/util.lua too
end

local function widen()
  screen.focus(assert(screen.panel()), 1)
  press("<BS>")
  wait_files("the whole PR again", { AUTH, UTIL })
end

---The panel's drafts are PENDING, none outdated: checked once, after settle().
local function assert_drafts_stand(where)
  settle()
  eq(PENDING, sv.pending(), where)
  local lines = screen.panel_lines()
  eq("Outdated  0", lines[screen.section(lines, "Outdated")], where)
end

-- What was read and sent -----------------------------------------------------------------------------------

---The distinct "<from> <to>" (diffs, merge bases) or "<rev>:<path>" (files) read from git since the log
---started: the merge bases, the files and the -U3 diffs a submission is positioned from.
---@return { merge_bases: string[], files: string[], placeable: string[] }
local function reads()
  local found = { merge_bases = {}, files = {}, placeable = {} }
  local function add(list, what)
    if not vim.tbl_contains(list, what) then
      list[#list + 1] = what
    end
  end
  for _, c in ipairs(world.git_calls()) do
    local argv = c.argv
    if c.sub == "merge-base" then
      add(found.merge_bases, argv[#argv - 1] .. " " .. argv[#argv])
    elseif c.sub == "show" then
      add(found.files, argv[#argv])
    elseif c.sub == "diff" and vim.tbl_contains(argv, "-U3") then
      local ends = vim.tbl_filter(function(a)
        return a:match("^%x+$") ~= nil and #a == 40
      end, argv)
      add(found.placeable, table.concat(ends, " "))
    end
  end
  return found
end

for _, view in ipairs(VIEWS) do
  describe("sibling: orchestrator/review (" .. view.name .. ")", function()
    it("FR-024: the panel's LEFT and RIGHT draft lines are the same before " .. view.name .. ", in it and after widening back", function()
      open_with_drafts()
      assert_drafts_stand("the whole PR")
      enter(view)
      assert_drafts_stand(view.name)
      widen()
      assert_drafts_stand("widened back")
    end)

    it("FR-024: in " .. view.name .. ", c on the base side and s position and post LEFT drafts from the merge base", function()
      local pr = open_with_drafts()
      local s = split_after(C1_AUTH, C2_AUTH, function() -- the pane follows: the view's own base side is C1's file
        enter(view)
      end)
      settle()

      -- file_lines: C1's 5-7 are the merge base's 3-5, so c resumes the draft written there.
      world.git_log()
      local win, buf = comment_on(s.base, 5, 7)
      truthy(cw.title(win):find("src/auth.lua:3-5 (LEFT)", 1, true), "the composer's title: " .. cw.title(win))
      eq({ "left on the merge base" }, screen.buf_lines(buf), "the draft resumed")
      local composing = reads()
      rd.save()
      truthy(vim.tbl_contains(composing.merge_bases, pr.tip .. " " .. pr.head), "c read the PR's merge base: " .. vim.inspect(composing))
      truthy(vim.tbl_contains(composing.files, pr.merge_base .. ":" .. AUTH), "c read the merge base's file: " .. vim.inspect(composing))
      eq(false, vim.tbl_contains(composing.files, pr.first .. ":" .. AUTH), "c read the view's base")
      assert_drafts_stand("after the resumed draft was saved")

      -- placeable_of: s and its confirm.
      world.git_log()
      eq({ AUTH }, screen.paths(screen.panel_lines()), "still " .. view.name)
      local submit = sv.open_submit()
      sv.type_body(submit, "Overall")
      sv.confirm(submit)
      wait_for("the review posted", function()
        return gh.count(SUBMIT) > 0
      end)
      wait_eq("the drafts cleared once posted", { sv.drafts_header(0) }, sv.pending)
      local posting = reads()
      truthy(vim.tbl_contains(posting.merge_bases, pr.tip .. " " .. pr.head), "s read the PR's merge base: " .. vim.inspect(posting))
      eq({ pr.merge_base .. " " .. pr.head }, posting.placeable, "the lines GitHub can comment on: the merge base's diff")
      eq(false, vim.tbl_contains(posting.files, pr.first .. ":" .. AUTH), "s read the view's base")

      local sent = cw.calls(SUBMIT)
      eq(1, #sent, "one review posted")
      local want = POSTED:gsub("<C2>", pr.head)
      eq(want, canonical(sent[1].variables))
    end)
  end)
end

-- A renamed file --------------------------------------------------------------------------------------------

describe("a file the PR renamed", function()
  it("c on its base side writes the draft on the merge base's lines, which stand after the next push", function()
    ids_in_order()
    local MOVED = "src/session.lua"
    local w = cw.new()
    local pr = w:pr()
    pr.head, pr.commits = pr.base, {}
    w:push({ [AUTH] = false, [MOVED] = C1_AUTH }, "Rename auth to session")
    serve(w)
    w:enter()
    require("lookout").setup(w:setup_opts())
    rd.open_review("142")
    local win = rd.wait_pane(MOVED, C1_AUTH)
    local s = split_after(B_AUTH, C1_AUTH, function()
      screen.focus(win, 1)
      press("t")
    end)
    local composer = comment_on(s.base, 3, 5)
    truthy(cw.title(composer):find("src/session.lua:3-5 (LEFT)", 1, true), "the composer's title: " .. cw.title(composer))
    rd.type_text("left on the old path")
    rd.save()
    local pending = { "Pending  1 draft", "  src/session.lua:3-5  left on the old path" }
    wait_eq("the draft pending", pending, sv.pending)
    screen.focus(assert(screen.panel()), 1)
    press("q")
    wait_for("the review tab closed", function()
      return #vim.api.nvim_list_tabpages() == 1
    end)

    w:push({ [MOVED] = C2_AUTH }, "Change v5")
    serve(w)
    rd.open_review("142")
    rd.wait_pane(MOVED, C2_AUTH)
    settle()
    eq(pending, sv.pending(), "after the push")
    local lines = screen.panel_lines()
    eq("Outdated  0", lines[screen.section(lines, "Outdated")])
  end)
end)

describe("catch-all", function()
  local OWNER = "lua/lookout/orchestrator/comments_reads.lua"
  local CALLERS = { ["lua/lookout/orchestrator/comments.lua"] = true, ["lua/lookout/orchestrator/comments_submission.lua"] = true }
  local PLACEMENTS = "lookout.orchestrator.placements"

  ---`placeable_of` anywhere; `file_lines` called, defined as a function, or read as a member, called or not
  ---(an alias). Not the bare name: core/drafts.lua has a parameter of that name, a list of lines. The
  ---frontier before the member's dot leaves out a concatenation (`.. file_lines`).
  local POSITIONING = {
    "%f[%w_]placeable_of%f[^%w_]",
    "%f[%w_]file_lines%s*%(",
    "%f[%w_]file_lines%s*=%s*function%f[^%w_]",
    "%f[.:][.:]%s*file_lines%f[^%w_]",
  }

  local function positions(src)
    return scan.code_hits(src, POSITIONING)
  end

  ---The submission modules `placements.lua` reaches through the module graph; none in a graph without that module.
  ---@param graph table<string, string[]>
  ---@return string[]
  local function submission_reached(graph)
    local reached = source.reachable(graph, PLACEMENTS)
    return vim.tbl_filter(function(name)
      return reached[name] ~= nil
    end, { "lookout.core.submit", "lookout.orchestrator.comments", "lookout.orchestrator.comments_submission" })
  end

  it("recognises each way of defining or calling a positioning function, and not a parameter of that name", function()
    for _, hit in ipairs({
      "local function placeable_of(pr, live)",
      "local p = placeable_of(pr, h.current)",
      "M.placeable_of = other",
      "local function file_lines(origin, side, path, cb)",
      "self.file_lines(origin, side)",
      "file_lines = function(origin) end",
      "local lines_of = self.file_lines",
      "local lines_of = comments . file_lines",
    }) do
      truthy(#positions(hit) > 0, "missed: " .. hit)
    end
    for _, miss in ipairs({
      "function M.start(id, req, commit, file_lines)",
      "placement.capture(file_lines, req.range)",
      "local text = prefix .. file_lines",
      "local n = self.file_lines_count",
      "submit.placeable(files.value)",
      "-- placeable_of(pr) and file_lines(origin)",
    }) do
      eq({}, positions(miss), "false alarm: " .. miss)
    end
  end)

  it("FR-024: placeable_of and file_lines are comments_reads', and only Comments and its submission call them", function()
    local owned = table.concat(positions(scan.read(OWNER)), "\n")
    for _, name in ipairs({ "placeable_of", "file_lines" }) do
      truthy(owned:find(name, 1, true), OWNER .. " no longer holds " .. name)
    end
    eq({}, scan.offenders(scan.shipped_lua(), vim.tbl_extend("error", { [OWNER] = true }, CALLERS), positions))
  end)

  it("recognises placements.lua reaching a submission module, directly or through another", function()
    eq({ "lookout.core.submit" }, submission_reached({ [PLACEMENTS] = { "lookout.core.submit" } }))
    eq({ "lookout.orchestrator.comments" }, submission_reached({ [PLACEMENTS] = { "x" }, x = { "lookout.orchestrator.comments" } }))
    eq({}, submission_reached({ [PLACEMENTS] = { "lookout.core.placement" }, x = { "lookout.core.submit" } }))
    eq({}, submission_reached({}), "a graph without placements.lua")
  end)

  it("FR-024: orchestrator/placements.lua, once it exists, reaches neither core/submit nor orchestrator/comments", function()
    eq({}, submission_reached(source.graph()))
  end)
end)
