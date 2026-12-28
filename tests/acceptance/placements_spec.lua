-- CT-1 acceptance: one owner of where a review tab's drafts and notes stand (AS-015, AS-017 to AS-022;
-- FR-021 to FR-023, FR-026). Production path only (AD-15): the real `setup`, `:Review` through Neovim's
-- command dispatcher, keys through its input queue, FocusGained through its autocommands, the real event
-- loop, real git over a temp repository with a bare origin; observed on the panel, the signs, the unnamed
-- register, the captured vim.notify and the git shim's log, which counts item drift reads.
--
-- An item drift is how a file changed from the commit an item was written at to the loaded content. Items
-- are seeded in the review file before the tab opens, written at commits made for the case: each holds its
-- own version of its files, and nothing else in the review shows that version, so each `git show
-- <commit>:<path>` belongs to a read of that item drift. One read logs one, or two when the commit is
-- fetched first: the try that misses it, and the one after the fetch.
--   readable    the commit is in the working repository
--   unreadable  its file's blob is deleted there (the origin never had it): only that file cannot be read;
--               or the whole commit is taken out of the origin, which alone held it (vanish)
--
-- Most waits are for what a right and a wrong placement both do (the panel drawn, the processes ended), so a
-- regression fails the assertion after them. Some are for the placements or the reads themselves (the items
-- placed after R, an item drift read again): a regression there shows as a wait_for timeout, which names
-- what it waited for and the panel's lines.

local world = require("support.world")
local results = require("support.results")
local result = require("lookout.core.result")
local repo_core = require("lookout.core.repo")
local content = require("acceptance.support.review_content")
local github = require("acceptance.support.review_github")
local screen = require("acceptance.support.review_screen")
local rw = require("acceptance.support.review_world")
local cw = require("acceptance.support.comments_world")
local rd = require("acceptance.support.review_driver")

local AUTH, USER, UTIL = "src/auth.lua", "src/user.lua", "src/util.lua"
local LONG = 4 * world.WAIT_MS
-- How long a held read stays out: longer than the close or the reload made meanwhile, so more on a loaded
-- host, and well under the 10 s after which lookout stops a git command.
local HOLD_MS = math.min(math.max(world.WAIT_MS, 1500), 5000)

-- The seams (AD-15) ------------------------------------------------------------------------------------------

---@param keys string
local function press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

local function focus_gained()
  vim.api.nvim_exec_autocmds("FocusGained", { modeline = false })
end

---@param what string
---@param pred fun(): any
local function wait_for(what, pred)
  if not vim.wait(LONG, pred, 5) then
    error("timed out waiting for " .. what .. "; the panel: " .. vim.inspect(screen.panel() and screen.panel_lines()), 2)
  end
end

---Until lookout's processes have ended and what they answered is drawn.
local function quiet()
  world.settle_processes(150, LONG)
end

---`:Review <what>`, its panel drawn and src/auth.lua, its first file, in the pane.
---@param what string
local function open_review(what)
  vim.api.nvim_cmd({ cmd = "Review", args = { what } }, {})
  wait_for("the review panel", function()
    return rd.panel_ready({ title = false }) and rd.pane_shows(AUTH)
  end)
  quiet()
end

local function press_in_panel(keys)
  screen.focus(assert(screen.panel(), "no review panel"), 1)
  press(keys)
end

-- Commits items were written at --------------------------------------------------------------------------------

---src/auth.lua as the older commit had it, against the PR's head: the head's line 40 not yet there, and the
---head's line 60 (this file's 59) different. So lines 1-39 stand where they were, 40-58 moved down one, and
---59 was rewritten since.
---@param mark string  makes this commit's version its own
---@return string[]
local function auth_at(mark)
  local lines = content.lines("head", AUTH)
  lines[60] = "local rewritten = " .. mark
  table.remove(lines, 40)
  return lines
end

---src/user.lua and src/util.lua as the older commit had them: the head's without its first line, and the
---last line different, so line n is the head's n + 1.
---@param path string
---@param mark string
---@return string[]
local function short_at(path, mark)
  local lines = assert(content.lines("head", path))
  lines[#lines] = "local rewritten = " .. mark
  table.remove(lines, 1)
  return lines
end

---@class placements_spec.Commit
---@field sha string
---@field files table<string, string[]>   its lines of each path

---A commit with its own version of the three files, on the PR's base.
---@param w review_world.World
---@param mark string
---@param where "work"|"origin"
---@return placements_spec.Commit
local function older_commit(w, mark, where)
  local files = { [AUTH] = auth_at(mark), [USER] = short_at(USER, mark), [UTIL] = short_at(UTIL, mark) }
  return { sha = w.repo:commit_on(w:pr().base, content.texts(files), "older " .. mark, { where = where }), files = files }
end

---Takes the loose object `oid` out of the repository at `git_dir`; answers what puts it back.
---@param git_dir string
---@param oid string
---@return fun() restore
local function take_out(git_dir, oid)
  local at = ("%s/objects/%s/%s"):format(git_dir, oid:sub(1, 2), oid:sub(3))
  assert(vim.uv.fs_rename(at, at .. ".gone"))
  return function()
    assert(vim.uv.fs_rename(at .. ".gone", at))
  end
end

---Deletes `path`'s content at `c` from the working repository, the only one that has it.
---@param w review_world.World
---@param c placements_spec.Commit  made in "work"
---@param path string
---@return fun() restore
local function lose_file(w, c, path)
  return take_out(w.git_dir, vim.trim((w.repo:query({ "rev-parse", c.sha .. ":" .. path }))))
end

---Deletes the commit `c` from the origin, the only one that has it.
---@param w review_world.World
---@param c placements_spec.Commit  made in "origin"
---@return fun() restore
local function vanish(w, c)
  return take_out(w.repo.origin, c.sha)
end

-- Items ----------------------------------------------------------------------------------------------------------

---@param c placements_spec.Commit
---@param path string
---@param first integer
---@param last integer
---@return string[]
local function code(c, path, first, last)
  return vim.list_slice(c.files[path], first, last)
end

---A RIGHT-side draft on lines first..last (default: first alone), written at `c`; its body is its id.
local function draft(id, c, path, first, last)
  local d = { id = id, path = path, side = "RIGHT", commit = c.sha, body = id, snapshot = code(c, path, first, last or first) }
  return vim.tbl_extend("error", d, last and { kind = "range", range = { first = first, last = last } } or { kind = "line", line = first })
end

---A LEFT-side draft on `line` of the base's src/auth.lua, written at `c`; its body is its id.
local function left_draft(id, c, line)
  return vim.tbl_extend("force", draft(id, c, AUTH, line), { side = "LEFT", snapshot = { content.lines("base", AUTH)[line] } })
end

---A local note on lines first..last (default: first alone), written at `c`; its body is its id.
local function note(id, c, path, first, last)
  local range = { first = first, last = last or first }
  return { id = id, kind = "lines", path = path, rev = { kind = "commit", sha = c.sha }, range = range, snapshot = code(c, path, range.first, range.last), body = id }
end

---@param values table[]
---@return table  a review document's section
local function section_of(values)
  local out = vim.empty_dict()
  for _, v in ipairs(values) do
    out[v.id] = { rev = "seed-" .. v.id, at = 1765411200, deleted = false, value = v }
  end
  return out
end

---Writes the review file of `key` holding `drafts` and `notes`, as an earlier session left it.
---@param w review_world.World
---@param key lookout.ReviewKey
---@param drafts table[]
---@param notes table[]
local function seed(w, key, drafts, notes)
  local repo_key = repo_core.repo_key({ host = "github.com", owner = "lookout", name = "demo" })
  local dir = ("%s/lookout/reviews/%s"):format(w.git_dir, repo_key)
  vim.fn.mkdir(dir, "p")
  local fd = assert(io.open(("%s/%s.json"):format(dir, repo_core.key_string(key)), "wb"))
  fd:write(vim.json.encode({
    schema = 1,
    key = key,
    drafts = section_of(drafts),
    notes = section_of(notes),
    viewed = vim.empty_dict(),
    refused = vim.empty_dict(),
    submissions = vim.empty_dict(),
  }))
  fd:close()
end

-- The tab ------------------------------------------------------------------------------------------------------

---A Neovim in `w` with lookout set up and the git shim logging.
---@param w review_world.World
local function start(w)
  w:serve()
  w:enter()
  world.git_log()
  require("lookout").setup(w:setup_opts())
end

---PR #142's review, opened over `drafts` and `notes`.
---@param w review_world.World
---@param drafts table[]
---@param notes table[]
local function open_pr(w, drafts, notes)
  seed(w, { kind = "pr", n = content.PR }, drafts, notes)
  start(w)
  open_review(tostring(content.PR))
end

---How many times lookout started reading `path` at `c`, reads still out included. An item drift read whose
---commit has to be fetched first starts twice: the try that misses it, and the one after the fetch.
---@param c placements_spec.Commit
---@param path string
---@return integer
local function reads(c, path)
  return #vim.tbl_filter(function(s)
    return vim.tbl_contains(s.args, c.sha .. ":" .. path)
  end, world.spawned("show"))
end

---Those reads once ended, as the shim logged them: how many failed, how many answered.
---@param c placements_spec.Commit
---@param path string
---@return { failed: integer, answered: integer }
local function logged_reads(c, path)
  local n = { failed = 0, answered = 0 }
  for _, call in ipairs(world.git_calls("show")) do
    if vim.tbl_contains(call.argv, c.sha .. ":" .. path) then
      local how = call.exit == 0 and "answered" or "failed"
      n[how] = n[how] + 1
    end
  end
  return n
end

---Every warning said so far that items are outdated because an item drift could not be read.
---@return { msg: string, level: integer? }[]
local function warnings()
  local out = {}
  for _, n in ipairs(world.notifications()) do
    if n.msg:find("outdated, as how that file changed since could not be read", 1, true) then
      out[#out + 1] = { msg = n.msg, level = n.level }
    end
  end
  return out
end

---A warning with "<why>" in its reason's place.
---@param line string
---@return string
local function without_reason(line)
  return (line:gsub("could not be read %(.+%); R reads it again$", "could not be read (<why>); R reads it again"))
end

---FR-021's line, its reason as "<why>".
---@param counted string   "2 drafts and 1 note"
---@param verb "is"|"are"
---@param c placements_spec.Commit
---@param path string
---@return string
local function warning(counted, verb, c, path)
  return ("lookout: %s on %s written at %s %s outdated, as how that file changed since could not be read (<why>); R reads it again"):format(counted, path, rw.short(c.sha), verb)
end

---The lines of warnings(), each reason as "<why>".
---@return string[]
local function said()
  return vim.tbl_map(function(n)
    return without_reason(n.msg)
  end, warnings())
end

---The panel's lines under the section `name`, its header left out.
---@param name string
---@return string[]
local function listed(name)
  local lines, out = screen.panel_lines(), {}
  for i = assert(screen.section(lines, name), "no section " .. name) + 1, #lines do
    if not vim.startswith(lines[i], "  ") then
      break
    end
    out[#out + 1] = lines[i]
  end
  return out
end

---@return integer[]  the pane's lines signed as a draft's
local function draft_signs()
  local _, buf = screen.pane()
  return cw.sign_lines(assert(buf, "no file pane"), "LookoutThreadPending")
end

---What the tab shows of its items: the panel's pending and outdated ones, and the pane's draft signs.
---@return { pending: string[], outdated: string[], signs: integer[] }
local function placed()
  return { pending = listed("Pending"), outdated = listed("Outdated"), signs = draft_signs() }
end

-- One read, one answer (AS-015, FR-022) -----------------------------------------------------------------------

describe("one read, one answer", function()
  local function five_items(c)
    return { draft("stays", c, AUTH, 20), draft("moves", c, AUTH, 45, 46), draft("rewritten", c, AUTH, 59) },
      { note("note moves", c, AUTH, 50, 51), note("note rewritten", c, AUTH, 58, 59) }
  end

  ---What five_items look like placed on the PR's head.
  local function expected(c)
    return {
      pending = { "  src/auth.lua:20  stays", "  src/auth.lua:46-47 ↷  moves", "  src/auth.lua:51-52 ↷  note moves" },
      outdated = {
        "  src/auth.lua:58-59  note rewritten",
        "    > " .. c.files[AUTH][58],
        "    > " .. c.files[AUTH][59],
        "  src/auth.lua:59  rewritten",
        "    > " .. c.files[AUTH][59],
      },
      signs = { 20, 46 },
    }
  end

  it("AS-015: in a commit's review, 3 drafts and 2 notes written at one commit are placed alike by the panel and y, from one read of how the file changed", function()
    -- y copies notes where the target takes local notes, so this is the review of the PR's head commit. Without
    -- a PR no draft signs are drawn (FR-001): the pull request's case below compares the signs.
    local w = rw.new()
    w:checkout()
    local c = older_commit(w, "c", "work")
    local drafts, notes = five_items(c)
    seed(w, { kind = "commit", sha = w:pr().head }, drafts, notes)
    start(w)
    open_review(w:pr().head)
    local want = expected(c)
    eq({ pending = want.pending, outdated = want.outdated }, { pending = listed("Pending"), outdated = listed("Outdated") }, "the panel")

    vim.fn.setreg('"', "")
    press_in_panel("y")
    wait_for("the notes copied", function()
      return vim.fn.getreg('"') ~= ""
    end)
    quiet()
    local moved, rewritten = code(c, AUTH, 50, 51), code(c, AUTH, 58, 59)
    eq(table.concat({
      "src/auth.lua:51-52", "```", moved[1], moved[2], "```", "note moves",
      "",
      "src/auth.lua:58-59", "```", rewritten[1], rewritten[2], "```", "note rewritten",
    }, "\n"), vim.fn.getreg('"'), "y copies each note where the panel lists it")
    eq({ failed = 0, answered = 1 }, logged_reads(c, AUTH), "one read of the file at that commit for both")
    eq({}, said())
  end)

  it("AS-015: a pull request's panel and signs place its drafts and notes from one read", function()
    local w = rw.new()
    local c = older_commit(w, "c", "work")
    open_pr(w, five_items(c))
    eq(expected(c), placed())
    eq({ failed = 0, answered = 1 }, logged_reads(c, AUTH))
  end)

  it("FR-022: each side, commit and path is read once for the span, however many items and views want it", function()
    local w = rw.new()
    local a, b = older_commit(w, "a", "work"), older_commit(w, "b", "work")
    open_pr(w, {
      draft("a1", a, AUTH, 45), draft("a2", a, AUTH, 46), draft("a user", a, USER, 3), draft("b1", b, AUTH, 47),
      left_draft("left", a, 5), left_draft("left too", a, 8),
    },{ note("a note", a, AUTH, 48), note("b note", b, AUTH, 49), note("b util", b, UTIL, 4) })
    eq({
      "  src/auth.lua:5  left",
      "  src/auth.lua:8  left too",
      "  src/auth.lua:46 ↷  a1",
      "  src/auth.lua:47 ↷  a2",
      "  src/auth.lua:48 ↷  b1",
      "  src/auth.lua:49 ↷  a note",
      "  src/auth.lua:50 ↷  b note",
      "  src/user.lua:4 ↷  a user",
      "  src/util.lua:5 ↷  b util",
    }, listed("Pending"))
    local bases = #vim.tbl_filter(function(call)
      return vim.tbl_contains(call.argv, a.sha)
    end, world.git_calls("merge-base"))
    eq({ a = 1, a_user = 1, b = 1, b_util = 1, left = 1 }, {
      a = reads(a, AUTH),
      a_user = reads(a, USER),
      b = reads(b, AUTH),
      b_util = reads(b, UTIL),
      left = bases, -- one for both LEFT drafts: a LEFT line's file is the base its commit was diffed against
    })
  end)

  it("FR-022: placements asked for while an item drift is being read share that read", function()
    local w = rw.new()
    local c = older_commit(w, "c", "work")
    seed(w, { kind = "pr", n = content.PR }, { draft("moves", c, AUTH, 45) }, { note("note moves", c, AUTH, 50) })
    start(w)
    world.slow_git({ show = 250 })
    vim.api.nvim_cmd({ cmd = "Review", args = { tostring(content.PR) } }, {})
    wait_for("the item drift's read to start", function()
      return reads(c, AUTH) > 0
    end)
    focus_gained() -- the panel and the signs both place again
    wait_for("the review panel", function()
      return rd.panel_ready({ title = false }) and rd.pane_shows(AUTH)
    end)
    quiet()
    eq({
      pending = { "  src/auth.lua:46 ↷  moves", "  src/auth.lua:51 ↷  note moves" },
      outdated = {},
      signs = { 46 },
    }, placed())
    eq(1, reads(c, AUTH))
  end)
end)

-- The combined warning (AS-017, AS-018, AS-022, FR-021, FR-023) ----------------------------------------------------

describe("an item drift that cannot be read", function()
  it("AS-017: 2 drafts and 1 note at a commit nobody has are outdated, and one line says so and why; a file draft there is not", function()
    local w = rw.new()
    local c = older_commit(w, "c", "origin")
    vanish(w, c)
    local file_draft = { id = "on the file", kind = "file", path = AUTH, side = "RIGHT", commit = c.sha, body = "on the file" }
    open_pr(w, { draft("one", c, AUTH, 20), draft("two", c, AUTH, 45), file_draft }, { note("three", c, AUTH, 50) })
    eq({
      pending = { "  src/auth.lua  on the file" },
      outdated = {
        "  src/auth.lua:20  one",
        "    > " .. c.files[AUTH][20],
        "  src/auth.lua:45  two",
        "    > " .. c.files[AUTH][45],
        "  src/auth.lua:50  three",
        "    > " .. c.files[AUTH][50],
      },
      signs = {},
    }, placed())
    local why = result.describe({ kind = "object_missing", sha = c.sha, pr = content.PR }):gsub("^lookout: ", "")
    eq({
      {
        msg = ("lookout: 2 drafts and 1 note on src/auth.lua written at %s are outdated, as how that file changed since could not be read (%s); R reads it again"):format(rw.short(c.sha), why),
        level = vim.log.levels.WARN,
      },
    }, vim.tbl_map(function(w)
      return { msg = results.uncaused(w.msg), level = w.level }
    end, warnings()))
  end)

  it("FR-021: the line names only the kinds affected, in the singular for one item", function()
    local w = rw.new()
    local commits, drafts, notes = {}, {}, {}
    ---Seeds n_drafts and n_notes at a commit of their own whose src/auth.lua cannot be read.
    local function lost(name, n_drafts, n_notes)
      local c = older_commit(w, name, "work")
      lose_file(w, c, AUTH)
      commits[name] = c
      for i = 1, n_drafts do
        drafts[#drafts + 1] = draft(("%s draft %d"):format(name, i), c, AUTH, 10 + i)
      end
      for i = 1, n_notes do
        notes[#notes + 1] = note(("%s note %d"):format(name, i), c, AUTH, 20 + i)
      end
    end
    lost("a", 1, 0)
    lost("b", 0, 1)
    lost("c", 2, 0)
    lost("d", 0, 3)
    lost("e", 1, 2)
    lost("f", 1, 1)
    open_pr(w, drafts, notes)
    local want = {
      warning("1 draft", "is", commits.a, AUTH),
      warning("1 note", "is", commits.b, AUTH),
      warning("2 drafts", "are", commits.c, AUTH),
      warning("3 notes", "are", commits.d, AUTH),
      warning("1 draft and 2 notes", "are", commits.e, AUTH),
      warning("1 draft and 1 note", "are", commits.f, AUTH),
    }
    local got = said() -- six reads, answered in no order
    table.sort(want)
    table.sort(got)
    eq(want, got)
  end)

  it("FR-021: drafts on both sides of a file at one commit are counted in one line", function()
    local w = rw.new()
    local c = older_commit(w, "c", "origin")
    vanish(w, c)
    open_pr(w, { left_draft("left", c, 5), draft("right", c, AUTH, 20) }, {})
    eq({ warning("2 drafts", "are", c, AUTH) }, said())
  end)

  it("AS-018: placing the items again in the same span, for the signs and the panel, says and reads nothing more", function()
    local w = rw.new()
    local c = older_commit(w, "c", "work")
    lose_file(w, c, AUTH)
    open_pr(w, { draft("one", c, AUTH, 20), draft("two", c, AUTH, 45) }, { note("three", c, AUTH, 50) })
    local line = { warning("2 drafts and 1 note", "are", c, AUTH) }
    eq(line, said(), "as the review opens")

    rd.draft_at(30, "redraws both")
    wait_for("the new draft in the panel and on its line", function()
      return vim.deep_equal({ "  src/auth.lua:30  redraws both" }, listed("Pending")) and vim.deep_equal({ 30 }, draft_signs())
    end)
    quiet()
    eq(line, said(), "no second line")
    eq({ failed = 1, answered = 0 }, logged_reads(c, AUTH), "no second read")
  end)

  it("FR-023: it stays unreadable until R asks again, even once the file could be read", function()
    local w = rw.new()
    local c = older_commit(w, "c", "work")
    local restore = lose_file(w, c, AUTH)
    open_pr(w, { draft("one", c, AUTH, 45) }, { note("two", c, AUTH, 50) })
    local outdated = {
      "  src/auth.lua:45  one",
      "    > " .. c.files[AUTH][45],
      "  src/auth.lua:50  two",
      "    > " .. c.files[AUTH][50],
    }
    eq(outdated, listed("Outdated"), "every line item that depends on it")
    eq({ failed = 1, answered = 0 }, logged_reads(c, AUTH))

    restore()
    rd.draft_at(30, "redraws both")
    wait_for("the new draft in the panel", function()
      return vim.deep_equal({ "  src/auth.lua:30  redraws both" }, listed("Pending"))
    end)
    quiet()
    eq(outdated, listed("Outdated"), "still outdated: nobody asked")
    eq({ failed = 1, answered = 0 }, logged_reads(c, AUTH), "and not read")

    press_in_panel("R")
    wait_for("the items placed", function()
      return #listed("Outdated") == 0
    end)
    quiet()
    eq({
      pending = { "  src/auth.lua:30  redraws both", "  src/auth.lua:46 ↷  one", "  src/auth.lua:51 ↷  two" },
      outdated = {},
      signs = { 30, 46 },
    }, placed())
    eq({ failed = 1, answered = 1 }, logged_reads(c, AUTH), "R read it once")
  end)

  it("AS-022: of two files at one commit only the one that cannot be read has its items outdated, and one line names it", function()
    local w = rw.new()
    local c = older_commit(w, "c", "work")
    lose_file(w, c, UTIL)
    open_pr(
      w,
      { draft("auth draft", c, AUTH, 45), draft("util draft", c, UTIL, 3) },
      { note("auth note", c, AUTH, 50), note("util note", c, UTIL, 4) }
    )
    eq({
      pending = { "  src/auth.lua:46 ↷  auth draft", "  src/auth.lua:51 ↷  auth note" },
      outdated = {
        "  src/util.lua:3  util draft",
        "    > " .. c.files[UTIL][3],
        "  src/util.lua:4  util note",
        "    > " .. c.files[UTIL][4],
      },
      signs = { 46 },
    }, placed())
    eq({ warning("1 draft and 1 note", "are", c, UTIL) }, said())
  end)
end)

-- Read again (AS-019) ----------------------------------------------------------------------------------------------

describe("reading an unreadable item drift again", function()
  local function press_R()
    press_in_panel("R")
  end

  for _, asked in ipairs({ { by = "R", ask = press_R }, { by = "FocusGained", ask = focus_gained } }) do
    it(("AS-019: %s reads it again: still gone, the line shows again; back in the origin, the items are placed by it"):format(asked.by), function()
      local w = rw.new()
      local c = older_commit(w, "c", "origin")
      local restore = vanish(w, c)
      open_pr(w, { draft("one", c, AUTH, 45) }, { note("two", c, AUTH, 50) })
      local line = warning("1 draft and 1 note", "are", c, AUTH)
      eq({ line }, said(), "as the review opens")

      asked.ask()
      wait_for("it to be read again", function()
        return reads(c, AUTH) > 1
      end)
      quiet()
      eq({ line, line }, said(), "still gone")
      eq({ failed = 2, answered = 0 }, logged_reads(c, AUTH), "read once more")

      restore()
      asked.ask()
      wait_for("the items placed", function()
        return #listed("Outdated") == 0
      end)
      quiet()
      eq({
        pending = { "  src/auth.lua:46 ↷  one", "  src/auth.lua:51 ↷  two" },
        outdated = {},
        signs = { 46 },
      }, placed())
      eq({ line, line }, said(), "nothing more to say")
      -- the first try misses the commit, which is fetched, then read
      eq({ failed = 3, answered = 1 }, logged_reads(c, AUTH), "read once more")
    end)
  end

  it("FR-023: FocusGained reads the unreadable item drift again, and not the one already read in the span", function()
    local w = rw.new()
    local c = older_commit(w, "c", "work")
    local restore = lose_file(w, c, UTIL)
    open_pr(w, { draft("readable", c, AUTH, 45), draft("unreadable", c, UTIL, 3) }, {})
    local function counted()
      return { auth = reads(c, AUTH), util = reads(c, UTIL) }
    end
    eq({ auth = 1, util = 1 }, counted(), "as the review opens")

    restore()
    focus_gained()
    wait_for("the items placed", function()
      return #listed("Outdated") == 0
    end)
    quiet()
    eq({
      pending = { "  src/auth.lua:46 ↷  readable", "  src/util.lua:4 ↷  unreadable" },
      outdated = {},
      signs = { 46 },
    }, placed())
    eq({ auth = 1, util = 2 }, counted(), "only the unreadable one read again")
  end)
end)

-- Spans (AS-020, AS-021, FR-026) -------------------------------------------------------------------------------------

---Pushes a line on top of src/auth.lua, so R loads another span.
---@param w review_world.World
local function push_on_top(w)
  local pushed = content.lines("head", AUTH)
  table.insert(pushed, 1, "-- pushed on top")
  w:push({ [AUTH] = pushed }, "Push on top")
  w:serve()
end

describe("the span the tab loaded", function()
  it("AS-020: R on a pushed head reads every item drift afresh; narrowing to a commit and widening back read none and move nothing", function()
    local w = rw.new()
    local c = older_commit(w, "c", "work")
    open_pr(w, { draft("one", c, AUTH, 45), draft("other", c, USER, 3) }, { note("two", c, AUTH, 50) })
    local pending = { "  src/auth.lua:46 ↷  one", "  src/auth.lua:51 ↷  two", "  src/user.lua:4 ↷  other" }
    local once = { auth = 1, user = 1 }
    local function counted()
      return { auth = reads(c, AUTH), user = reads(c, USER) }
    end
    eq(pending, listed("Pending"))
    eq(once, counted(), "as the review opens")

    local all = screen.paths(screen.panel_lines())
    screen.focus_panel("^▸ Commits")
    press("<CR>")
    screen.focus_panel("Harden session cookie")
    press("<CR>")
    wait_for("the narrowed files", function()
      return vim.deep_equal({ AUTH }, screen.paths(screen.panel_lines()))
    end)
    quiet()
    eq(pending, listed("Pending"), "narrowed")
    eq(once, counted(), "narrowed")
    press_in_panel("<BS>")
    wait_for("the widened files", function()
      return vim.deep_equal(all, screen.paths(screen.panel_lines()))
    end)
    quiet()
    eq(pending, listed("Pending"), "widened")
    eq(once, counted(), "widened")

    push_on_top(w)
    press_in_panel("R")
    wait_for("the items on the pushed head", function()
      return listed("Pending")[1] == "  src/auth.lua:47 ↷  one"
    end)
    quiet()
    eq({ "  src/auth.lua:47 ↷  one", "  src/auth.lua:52 ↷  two", "  src/user.lua:4 ↷  other" }, listed("Pending"), "the new span")
    eq({ auth = 2, user = 2 }, counted(), "each read once more for the new span")
  end)

  ---A review whose item drift could not be read, now being read again and held for HOLD_MS.
  ---@return review_world.World w
  ---@return placements_spec.Commit c
  ---@return fun() restore      puts the file's content back
  ---@return string[] opening   what was said as the review opened
  local function held_read()
    local w = rw.new()
    local c = older_commit(w, "c", "work")
    local restore = lose_file(w, c, AUTH)
    open_pr(w, { draft("one", c, AUTH, 45) }, { note("two", c, AUTH, 50) })
    local opening = { warning("1 draft and 1 note", "are", c, AUTH) }
    eq(opening, said(), "as the review opens")
    local before = reads(c, AUTH)
    world.slow_git({ show = HOLD_MS })
    focus_gained()
    wait_for("the held read", function()
      return reads(c, AUTH) > before
    end)
    world.slow_git(nil) -- the calls already out keep their delay
    return w, c, restore, opening
  end

  ---Until the held read has answered.
  local function let_go()
    world.settle_processes(150, HOLD_MS + LONG)
  end

  it("AS-021: a read that fails after its tab closed draws nothing and says nothing", function()
    local _, c, _, opening = held_read()
    press_in_panel("q")
    wait_for("the review tab closed", function()
      return screen.panel() == nil
    end)
    local seen, count = screen.observe(), #world.notifications()
    let_go()
    eq({ failed = 2, answered = 0 }, logged_reads(c, AUTH), "the held read did fail")
    eq(opening, said())
    eq(count, #world.notifications(), "no message of any kind")
    eq(seen, screen.observe(), "nothing drawn")
  end)

  it("FR-026: a read that fails after R loaded another span neither warns nor touches the new span's placements", function()
    local w, c, restore, opening = held_read()
    restore()
    push_on_top(w)
    press_in_panel("R")
    wait_for("the items on the pushed head", function()
      return vim.deep_equal({ "  src/auth.lua:47 ↷  one", "  src/auth.lua:52 ↷  two" }, listed("Pending"))
        and vim.deep_equal({ 47 }, draft_signs())
    end)
    lose_file(w, c, AUTH) -- what the held read is about to find
    let_go()
    eq({ failed = 2, answered = 1 }, logged_reads(c, AUTH), "the new span's read answered, the held one failed after it")
    eq({
      pending = { "  src/auth.lua:47 ↷  one", "  src/auth.lua:52 ↷  two" },
      outdated = {},
      signs = { 47 },
    }, placed())
    eq(opening, said(), "the earlier span's failure is not said")
  end)
end)
