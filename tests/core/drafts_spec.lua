-- core/drafts: durable drafts per kind (line, range, suggestion, file), the composer's text and model,
-- resuming a draft, and placement through drift, computed and never stored (FR-052, FR-053, FR-105,
-- AD-6, AD-27). Pure: lines, drifts and ids arrive as parameters.

local COMMIT = ("a"):rep(40)
local HEAD = ("b"):rep(40)
local PATH = "src/auth.lua"
local FILE = { "local M = {}", "local secure = true", "local v = 1", "", "return M", "-- end", "-- tail" }

local function R(first, last)
  return { first = first, last = last }
end

local function comment(range, side)
  return { kind = "comment", path = PATH, side = side or "RIGHT", range = range }
end

local function suggestion(range)
  return { kind = "suggestion", path = PATH, range = range }
end

local function file_req(side)
  return { kind = "file", path = PATH, side = side or "RIGHT" }
end

local function drafts()
  return require("lookout.core.drafts")
end

---Asserts fn(...) raises a precondition message naming `name` (not a Lua runtime error).
local function raises_precondition(name, fn, ...)
  local ok, e = pcall(fn, ...)
  truthy(not ok, "expected " .. name .. " to raise")
  local message = tostring(e)
  truthy(not message:find("attempt to", 1, true), "a Lua runtime error, not the precondition: " .. message)
  truthy(message:find(name, 1, true), "the message names " .. name .. ": " .. message)
end

-- Generators ----------------------------------------------------------------------------------------------

local WORDS = { "a", "b", "end", "", "}", "local x = 1", "`tick`", "  indented" }

local function random_lines(rand, min, max)
  local lines = {}
  for i = 1, rand(min, max) do
    lines[i] = WORDS[rand(1, #WORDS)]
  end
  return lines
end

---A random edit of lines: kept, rewritten, deleted, with lines inserted between them.
local function random_edit(rand, lines)
  local out = {}
  for _, line in ipairs(lines) do
    local roll = rand(1, 10)
    if roll <= 6 then
      out[#out + 1] = line
    elseif roll <= 8 then
      out[#out + 1] = "rewritten " .. rand(1, 3)
    end
    if rand(1, 6) == 1 then
      out[#out + 1] = "inserted"
    end
  end
  return out
end

---A body as the composer would keep it: no trailing blank line, no suggestion fence.
local function random_body(rand)
  local lines = random_lines(rand, 0, 3)
  while #lines > 0 and lines[#lines]:match("^%s*$") do
    lines[#lines] = nil
  end
  return table.concat(lines, "\n")
end

---Code a suggestion may propose: any line, markdown fences and suggestion openers among them.
local CODE = vim.list_extend({ "```", "````", "```suggestion", "````suggestion" }, WORDS)

local function random_code(rand)
  local lines = {}
  for i = 1, rand(0, 4) do
    lines[i] = CODE[rand(1, #CODE)]
  end
  return lines
end

---Any draft kind, built through drafts.start and given a body (and replacement) like the composer does.
local function random_draft(rand)
  local file_lines = random_lines(rand, 1, 12)
  local first = rand(1, #file_lines)
  local range = R(first, rand(first, math.min(#file_lines, first + 4)))
  local side = rand(1, 2) == 1 and "LEFT" or "RIGHT"
  local req = ({ comment(range, side), suggestion(range), file_req(side) })[rand(1, 3)]
  local d = drafts().start("id-" .. rand(1, 1000), req, COMMIT, file_lines)
  local edited = vim.deepcopy(d)
  edited.body = random_body(rand)
  if d.kind == "suggestion" then
    edited.replacement = random_code(rand)
  end
  return { draft = edited, file_lines = file_lines }
end

-- start ---------------------------------------------------------------------------------------------------

describe("start", function()
  it("c on one line is a line draft holding that line's code (FR-052)", function()
    eq({
      kind = "line",
      id = "d1",
      path = PATH,
      side = "RIGHT",
      commit = COMMIT,
      line = 2,
      snapshot = { "local secure = true" },
      body = "",
    }, drafts().start("d1", comment(R(2, 2)), COMMIT, FILE))
  end)

  it("c on two or more lines is a range draft holding the code of the range, on the side shown (FR-052)", function()
    eq({
      kind = "range",
      id = "d1",
      path = PATH,
      side = "LEFT",
      commit = COMMIT,
      range = R(2, 4),
      snapshot = { "local secure = true", "local v = 1", "" },
      body = "",
    }, drafts().start("d1", comment(R(2, 4), "LEFT"), COMMIT, FILE))
  end)

  it("S is a RIGHT suggestion whose replacement starts as the selected code (FR-052)", function()
    eq({
      kind = "suggestion",
      id = "d1",
      path = PATH,
      side = "RIGHT",
      commit = COMMIT,
      range = R(2, 3),
      snapshot = { "local secure = true", "local v = 1" },
      replacement = { "local secure = true", "local v = 1" },
      body = "",
    }, drafts().start("d1", suggestion(R(2, 3)), COMMIT, FILE))
  end)

  it("C is a file draft with no lines (FR-052)", function()
    eq(
      { kind = "file", id = "d1", path = PATH, side = "LEFT", commit = COMMIT, body = "" },
      drafts().start("d1", file_req("LEFT"), COMMIT, FILE)
    )
  end)

  it("copies what it is given: editing the file lines, the range or the replacement later changes no other value", function()
    local lines, range = vim.deepcopy(FILE), R(2, 3)
    local d = drafts().start("d1", suggestion(range), COMMIT, lines)
    lines[2], range.first = "changed", 1
    d.replacement[1] = "edited"
    eq(R(2, 3), d.range)
    eq({ "local secure = true", "local v = 1" }, d.snapshot, "the snapshot is not the replacement")
  end)

  it("raises for a range outside the file lines", function()
    raises_precondition("capture", drafts().start, "d1", comment(R(7, 9)), COMMIT, FILE)
  end)
end)

-- composer_model ------------------------------------------------------------------------------------------

describe("composer_model", function()
  it("titles a draft path:line (side), path:first-last (side), or path (file) (AS-042)", function()
    local d = drafts()
    eq("src/auth.lua:2 (RIGHT)", d.composer_model(d.start("x", comment(R(2, 2)), COMMIT, FILE)).title)
    eq("src/auth.lua:2-5 (LEFT)", d.composer_model(d.start("x", comment(R(2, 5), "LEFT"), COMMIT, FILE)).title)
    eq("src/auth.lua:3 (RIGHT)", d.composer_model(d.start("x", suggestion(R(3, 3)), COMMIT, FILE)).title)
    eq("src/auth.lua:3-4 (RIGHT)", d.composer_model(d.start("x", suggestion(R(3, 4)), COMMIT, FILE)).title)
    eq("src/auth.lua (file)", d.composer_model(d.start("x", file_req(), COMMIT, FILE)).title)
  end)

  it("shows at most CODE_MAX (5) lines of the code, and none for a file draft (AS-042)", function()
    local d = drafts()
    eq(5, d.CODE_MAX)
    eq({ "local secure = true" }, d.composer_model(d.start("x", comment(R(2, 2)), COMMIT, FILE)).code)
    eq(vim.list_slice(FILE, 1, 5), d.composer_model(d.start("x", comment(R(1, 7)), COMMIT, FILE)).code)
    eq({}, d.composer_model(d.start("x", file_req(), COMMIT, FILE)).code)
  end)

  it("a fresh comment's text is empty: the buffer holds only what the user writes (AS-042)", function()
    local d = drafts()
    local m = d.composer_model(d.start("x", comment(R(2, 2)), COMMIT, FILE))
    eq({ "" }, m.lines)
    eq("x", m.draft.id)
  end)

  it("a fresh suggestion is prefilled with a suggestion block of the selected lines (AS-042)", function()
    local d = drafts()
    eq(
      { "```suggestion", "local secure = true", "local v = 1", "```" },
      d.composer_model(d.start("x", suggestion(R(2, 3)), COMMIT, FILE)).lines
    )
  end)

  it("a resumed draft shows its body's lines, a suggestion's body before its block (AS-043)", function()
    local d = drafts()
    local line = d.with_text(d.start("x", comment(R(2, 2)), COMMIT, FILE), { "first", "second" })
    eq({ "first", "second" }, d.composer_model(line).lines)
    local s = vim.deepcopy(d.start("x", suggestion(R(2, 2)), COMMIT, FILE))
    s.body, s.replacement = "use a constant", { "local SECURE = true" }
    eq({ "use a constant", "```suggestion", "local SECURE = true", "```" }, d.composer_model(s).lines)
  end)

  it("fences a replacement holding a backtick run with a longer fence", function()
    local d = drafts()
    local s = vim.deepcopy(d.start("x", suggestion(R(2, 2)), COMMIT, FILE))
    s.replacement = { "```lua", "x", "```" }
    eq({ "````suggestion", "```lua", "x", "```", "````" }, d.composer_model(s).lines)
  end)
end)

-- with_text -----------------------------------------------------------------------------------------------

describe("with_text", function()
  it("joins the composer's lines into the body, dropping trailing blank lines (FR-052)", function()
    local d = drafts()
    local base = d.start("x", comment(R(2, 3)), COMMIT, FILE)
    local got = d.with_text(base, { "first", "", "second", "", "  " })
    eq("first\n\nsecond", got.body)
    eq(base.range, got.range)
    eq(base.snapshot, got.snapshot)
    eq("", d.with_text(base, { "" }).body)
    eq("", d.with_text(base, {}).body)
    eq("", base.body, "the draft given is not changed")
  end)

  it("a file draft takes the text as its body (FR-052)", function()
    local d = drafts()
    eq("needs a header", d.with_text(d.start("x", file_req(), COMMIT, FILE), { "needs a header" }).body)
  end)

  it("a suggestion's block lines become its replacement and the text outside it its body (AS-042)", function()
    local d = drafts()
    local s = d.start("x", suggestion(R(2, 3)), COMMIT, FILE)
    local got = d.with_text(s, { "use a constant", "```suggestion", "local v39 = 390", "local v = 1", "```", "", "thanks", "" })
    eq("suggestion", got.kind)
    eq({ "local v39 = 390", "local v = 1" }, got.replacement)
    eq("use a constant\n\nthanks", got.body, "the text before and after the block, its blank line kept")
    eq(s.snapshot, got.snapshot, "the snapshot is still the code it was written on")
  end)

  it("a suggestion block emptied proposes deleting the range", function()
    local d = drafts()
    local got = d.with_text(d.start("x", suggestion(R(2, 3)), COMMIT, FILE), { "```suggestion", "```" })
    eq({}, got.replacement)
    eq("", got.body)
  end)

  it("an unclosed suggestion block runs to the end of the text", function()
    local d = drafts()
    local got = d.with_text(d.start("x", suggestion(R(2, 2)), COMMIT, FILE), { "why", "```suggestion", "local a = 1", "local b = 2" })
    eq({ "local a = 1", "local b = 2" }, got.replacement)
    eq("why", got.body)
  end)

  it("a suggestion whose block was deleted becomes a comment on the same lines, never a suggestion of old text", function()
    local d = drafts()
    eq({
      kind = "line",
      id = "x",
      path = PATH,
      side = "RIGHT",
      commit = COMMIT,
      line = 2,
      snapshot = { "local secure = true" },
      body = "just a comment",
    }, d.with_text(d.start("x", suggestion(R(2, 2)), COMMIT, FILE), { "just a comment" }))
    eq({
      kind = "range",
      id = "x",
      path = PATH,
      side = "RIGHT",
      commit = COMMIT,
      range = R(2, 3),
      snapshot = { "local secure = true", "local v = 1" },
      body = "two lines",
    }, d.with_text(d.start("x", suggestion(R(2, 3)), COMMIT, FILE), { "two lines" }))
  end)

  it("a suggestion opener inside the block is code, not the block (AS-043)", function()
    local d = drafts()
    local s = vim.deepcopy(d.start("x", suggestion(R(2, 3)), COMMIT, FILE))
    s.body, s.replacement = "document it", { "```suggestion", "local v = 2", "```" }
    local lines = d.composer_model(s).lines
    eq({ "document it", "````suggestion", "```suggestion", "local v = 2", "```", "````" }, lines)
    eq(s, d.with_text(s, lines))
  end)

  it("an earlier closed suggestion block stays in the body; the last one is the replacement", function()
    local d = drafts()
    local got = d.with_text(
      d.start("x", suggestion(R(2, 2)), COMMIT, FILE),
      { "was", "```suggestion", "old", "```", "now", "```suggestion", "new", "```" }
    )
    eq("was\n```suggestion\nold\n```\nnow", got.body)
    eq({ "new" }, got.replacement)
  end)

  it("the composer's text of a draft gives back the same draft (round trip) (AS-043)", function()
    local d = drafts()
    property(random_draft, function(c)
      eq(c.draft, d.with_text(c.draft, d.composer_model(c.draft).lines))
    end)
  end)

  it("is idempotent: saving the same text twice gives the same draft", function()
    local d = drafts()
    property(function(rand)
      local c = random_draft(rand)
      local lines = random_lines(rand, 0, 6)
      if rand(1, 2) == 1 then
        table.insert(lines, rand(1, #lines + 1), "```suggestion")
      end
      return { draft = c.draft, lines = lines }
    end, function(c)
      local once = d.with_text(c.draft, c.lines)
      eq(once, d.with_text(once, d.composer_model(once).lines))
    end)
  end)
end)

-- resume --------------------------------------------------------------------------------------------------

describe("resume", function()
  local function stored()
    local d = drafts()
    return {
      d.start("line", comment(R(2, 2)), COMMIT, FILE),
      d.start("range", comment(R(2, 4)), COMMIT, FILE),
      d.start("left", comment(R(2, 2), "LEFT"), COMMIT, FILE),
      d.start("sugg", suggestion(R(3, 4)), COMMIT, FILE),
      d.start("file", file_req(), COMMIT, FILE),
    }
  end

  local function id_of(d)
    return d and d.id
  end

  it("commenting again on the same path, side and lines resumes that draft (AS-043)", function()
    local d, all = drafts(), stored()
    eq("line", id_of(d.resume(all, comment(R(2, 2)))))
    eq("range", id_of(d.resume(all, comment(R(2, 4)))))
    eq("left", id_of(d.resume(all, comment(R(2, 2), "LEFT"))))
    eq("sugg", id_of(d.resume(all, suggestion(R(3, 4)))))
  end)

  it("C resumes the path's file draft (AS-043)", function()
    local d, all = drafts(), stored()
    eq("file", id_of(d.resume(all, file_req())))
    eq("file", id_of(d.resume(all, file_req("LEFT"))), "one file draft per path, whichever side C was pressed on")
  end)

  it("other lines, another path, or another kind of request start afresh", function()
    local d, all = drafts(), stored()
    eq(nil, d.resume(all, comment(R(2, 3))))
    eq(nil, d.resume(all, comment(R(3, 3))))
    eq(nil, d.resume(all, comment(R(3, 4))), "a comment does not resume a suggestion")
    eq(nil, d.resume(all, suggestion(R(2, 2))), "a suggestion does not resume a comment")
    eq(nil, d.resume(all, { kind = "comment", path = "other.lua", side = "RIGHT", range = R(2, 2) }))
    eq(nil, d.resume(all, { kind = "file", path = "other.lua", side = "RIGHT" }))
    eq(nil, d.resume({}, comment(R(2, 2))))
  end)

  it("raises for a request of no known kind, even with no drafts to search", function()
    local d = drafts()
    raises_precondition("resume", d.resume, {}, { kind = "reply", path = PATH })
    raises_precondition("resume", d.resume, stored(), { kind = "reply", path = PATH })
  end)
end)

-- place ---------------------------------------------------------------------------------------------------

---The DraftDrift of a draft written at the loaded head, of a drift, and of a drift that could not be read.
local AT_HEAD, UNREADABLE = { kind = "head" }, { kind = "unreadable" }
local function through(dr)
  return { kind = "drift", drift = dr }
end

describe("place", function()
  local NEW_ABOVE = { "-- header", "-- more", unpack(FILE) }

  it("a file draft is placed as a file draft whatever `at` says (FR-053)", function()
    local d = drafts()
    local f = d.start("f", file_req(), COMMIT, FILE)
    for _, at in ipairs({ AT_HEAD, UNREADABLE, through(require("lookout.core.drift").compute(FILE, {})) }) do
      eq({ kind = "file", draft = f }, d.place(f, at), vim.inspect(at))
    end
  end)

  it("FR-053: written at the loaded head, a line draft is anchored on its own lines", function()
    local d = drafts()
    local line = d.start("l", comment(R(2, 2)), COMMIT, FILE)
    local range = d.start("r", comment(R(2, 4)), COMMIT, FILE)
    local sugg = d.start("s", suggestion(R(3, 4)), COMMIT, FILE)
    eq({ kind = "lines", draft = line, relocation = { kind = "anchored", range = R(2, 2) } }, d.place(line, AT_HEAD))
    eq({ kind = "lines", draft = range, relocation = { kind = "anchored", range = R(2, 4) } }, d.place(range, AT_HEAD))
    eq({ kind = "lines", draft = sugg, relocation = { kind = "anchored", range = R(3, 4) } }, d.place(sugg, AT_HEAD))
  end)

  it("FR-053: a line draft whose drift could not be read is outdated, never anchored at its stored lines", function()
    local d = drafts()
    for _, draft in ipairs({
      d.start("l", comment(R(2, 2)), COMMIT, FILE),
      d.start("r", comment(R(2, 4), "LEFT"), COMMIT, FILE),
      d.start("s", suggestion(R(3, 4)), COMMIT, FILE),
    }) do
      eq({ kind = "lines", draft = draft, relocation = { kind = "outdated" } }, d.place(draft, UNREADABLE), draft.id)
    end
  end)

  it("unchanged lines stay anchored, moved lines drift with them (FR-053)", function()
    local d, drift = drafts(), require("lookout.core.drift")
    local line = d.start("l", comment(R(2, 2)), COMMIT, FILE)
    eq({ kind = "anchored", range = R(2, 2) }, d.place(line, through(drift.compute(FILE, FILE))).relocation)
    eq({ kind = "drifted", range = R(4, 4) }, d.place(line, through(drift.compute(FILE, NEW_ABOVE))).relocation)
    local range = d.start("r", comment(R(2, 3)), COMMIT, FILE)
    eq({ kind = "drifted", range = R(4, 5) }, d.place(range, through(drift.compute(FILE, NEW_ABOVE))).relocation)
  end)

  it("a draft whose lines were rewritten or deleted is outdated, never placed on different code (FR-053)", function()
    local d, drift = drafts(), require("lookout.core.drift")
    local range = d.start("r", comment(R(2, 3)), COMMIT, FILE)
    local rewritten = vim.deepcopy(FILE)
    rewritten[3] = "local v = 2"
    eq({ kind = "outdated" }, d.place(range, through(drift.compute(FILE, rewritten))).relocation)
    local deleted = { FILE[1], FILE[4], FILE[5], FILE[6], FILE[7] }
    eq({ kind = "outdated" }, d.place(range, through(drift.compute(FILE, deleted))).relocation)
    eq({ kind = "lines", draft = range, relocation = { kind = "outdated" } }, d.place(range, through(drift.compute(FILE, deleted))))
  end)

  it("FR-053: a draft whose lines lie past the drift's old side is outdated: the file its numbers count lacks them", function()
    local d, drift = drafts(), require("lookout.core.drift")
    local draft = d.start("r", comment(R(6, 7)), COMMIT, FILE)
    eq({ kind = "lines", draft = draft, relocation = { kind = "outdated" } }, d.place(draft, through(drift.identity(3))))
    eq({ kind = "outdated" }, d.place(draft, through(drift.identity(6))).relocation, "one line past is past")
    eq({ kind = "anchored", range = R(6, 7) }, d.place(draft, through(drift.identity(7))).relocation)
  end)

  it("raises for a line draft placed without a DraftDrift, or with one outside the closed set", function()
    local d = drafts()
    local line = d.start("l", comment(R(2, 2)), COMMIT, FILE)
    raises_precondition("place", d.place, line, nil)
    raises_precondition("place", d.place, line, { kind = "readable" })
  end)

  it("agrees with drift.translate_range, and a placed draft's lines hold its snapshot (FR-053)", function()
    local d, drift = drafts(), require("lookout.core.drift")
    local PLACED = { same = "anchored", moved = "drifted" }
    local seen = {}
    property(function(rand)
      local old = random_lines(rand, 1, 14)
      local first = rand(1, #old)
      local range = R(first, rand(first, math.min(#old, first + 4)))
      local req = rand(1, 2) == 1 and comment(range) or suggestion(range)
      return { old = old, new = random_edit(rand, old), req = req }
    end, function(c)
      local draft = d.start("p", c.req, COMMIT, c.old)
      local dr = drift.compute(c.old, c.new)
      local placed = d.place(draft, through(dr))
      local t = drift.translate_range(dr, c.req.range)
      seen[placed.relocation.kind] = true
      eq("lines", placed.kind)
      eq(PLACED[t.kind] or "outdated", placed.relocation.kind, vim.inspect(t))
      if placed.relocation.kind ~= "outdated" then
        eq(t.range, placed.relocation.range)
        eq(draft.snapshot, vim.list_slice(c.new, placed.relocation.range.first, placed.relocation.range.last))
      end
    end)
    eq({ anchored = true, drifted = true, outdated = true }, seen)
  end)

  it("FR-053: whatever `at` says, a line draft is placed only on lines that hold its snapshot, and an unreadable one never", function()
    local d, drift = drafts(), require("lookout.core.drift")
    property(function(rand)
      local old = random_lines(rand, 1, 10)
      local first = rand(1, #old)
      local range = R(first, rand(first, math.min(#old, first + 3)))
      local new = random_edit(rand, old)
      local roll = rand(1, 3)
      return { old = old, new = new, range = range, roll = roll, cut = rand(0, #old) }
    end, function(c)
      local draft = d.start("p", comment(c.range), COMMIT, c.old)
      -- head: the loaded file is the one written on; drift: maybe one whose old side is cut short
      local at, loaded = AT_HEAD, c.old
      if c.roll == 2 then
        at, loaded = UNREADABLE, c.new
      elseif c.roll == 3 then
        local old = vim.list_slice(c.old, 1, c.cut)
        at, loaded = through(drift.compute(old, c.new)), c.new
      end
      local placed = d.place(draft, at)
      if at == UNREADABLE then
        eq({ kind = "outdated" }, placed.relocation)
      elseif placed.relocation.kind ~= "outdated" then
        local r = placed.relocation.range
        eq(draft.snapshot, vim.list_slice(loaded, r.first, r.last), vim.inspect(c))
      end
    end)
  end)
end)

-- place_all -----------------------------------------------------------------------------------------------

describe("place_all", function()
  it("places each line draft through the DraftDrift of its own side, commit and path, in order (FR-053)", function()
    local d, drift = drafts(), require("lookout.core.drift")
    local base = { "old 1", "old 2", "old 3" }
    local other, lost = ("c"):rep(40), ("e"):rep(40)
    local right = d.start("right", comment(R(2, 2)), COMMIT, FILE)
    local left = d.start("left", comment(R(2, 2), "LEFT"), other, base)
    local f = d.start("file", file_req(), COMMIT, FILE)
    local sugg = d.start("sugg", suggestion(R(1, 1)), HEAD, FILE)
    local gone = d.start("gone", comment(R(3, 3)), lost, FILE)
    local asked = {}
    local placed = d.place_all({ right, left, f, sugg, gone }, function(side, commit, path)
      asked[#asked + 1] = { side, commit, path }
      if side == "LEFT" then
        return through(drift.compute(base, { "new 0", "old 1", "old 2", "old 3" }))
      elseif commit == COMMIT then
        return through(drift.compute(FILE, { "x", unpack(FILE) }))
      end
      return commit == HEAD and AT_HEAD or UNREADABLE
    end)
    eq({ { "RIGHT", COMMIT, PATH }, { "LEFT", other, PATH }, { "RIGHT", HEAD, PATH }, { "RIGHT", lost, PATH } }, asked, "a file draft asks for no drift")
    eq({
      { kind = "lines", draft = right, relocation = { kind = "drifted", range = R(3, 3) } },
      { kind = "lines", draft = left, relocation = { kind = "drifted", range = R(3, 3) } },
      { kind = "file", draft = f },
      { kind = "lines", draft = sugg, relocation = { kind = "anchored", range = R(1, 1) } },
      { kind = "lines", draft = gone, relocation = { kind = "outdated" } },
    }, placed)
  end)

  it("places nothing for no drafts", function()
    eq({}, drafts().place_all({}, function()
      error("no drift is asked for")
    end))
  end)
end)

-- to_file -------------------------------------------------------------------------------------------------

describe("to_file", function()
  it("an outdated draft becomes a RIGHT file draft at the head: its body, a blank line, its code fenced (AS-046)", function()
    local d = drafts()
    local range = d.with_text(d.start("r", comment(R(2, 3), "LEFT"), COMMIT, FILE), { "v44 changes" })
    eq({
      kind = "file",
      id = "r",
      path = PATH,
      side = "RIGHT",
      commit = HEAD,
      body = "v44 changes\n\n```\nlocal secure = true\nlocal v = 1\n```",
    }, d.to_file(range, HEAD))
  end)

  it("fences code holding a backtick run with a longer fence, and quotes a suggestion's original code (FR-105)", function()
    local d = drafts()
    local s = d.with_text(d.start("s", suggestion(R(1, 1)), COMMIT, { "x = ```" }), { "why", "```suggestion", "y", "```" })
    eq("why\n\n````\nx = ```\n````", d.to_file(s, HEAD).body)
  end)

  it("an outdated draft without a body becomes its fenced code alone", function()
    local d = drafts()
    eq("```\nlocal secure = true\n```", d.to_file(d.start("l", comment(R(2, 2)), COMMIT, FILE), HEAD).body)
  end)
end)
