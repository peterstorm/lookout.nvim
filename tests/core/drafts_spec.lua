-- core/drafts: durable drafts per kind (line, range, suggestion, file), the composer's text and model,
-- resuming a draft, and an outdated draft as a file draft (FR-052, FR-053, FR-105, AD-27). Pure: lines and
-- ids arrive as parameters. Where a draft stands is core/placement's (placement_spec).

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

local raises_precondition = require("core.support.contract").raises_precondition

-- Generators ----------------------------------------------------------------------------------------------

---Lines drawn from WORDS, and random edits of them (kept, rewritten, deleted, inserted): support.gen.
local gen = require("support.gen")
local WORDS = gen.ALPHABETS.words

---A body as the composer would keep it: no trailing blank line, no suggestion fence.
local function random_body(rand)
  local lines = gen.random_lines(rand, { min = 0, max = 3, alphabet = WORDS })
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
  local file_lines = gen.random_lines(rand, { min = 1, max = 12, alphabet = WORDS })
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
      local lines = gen.random_lines(rand, { min = 0, max = 6, alphabet = WORDS })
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
  ---`d` where it was written, or at `relocation`; a file draft has none.
  local function placed(d, relocation)
    if d.kind == "file" then
      return { kind = "file", draft = d }
    end
    return { kind = "lines", draft = d, relocation = relocation or { kind = "anchored", range = d.range or R(d.line, d.line) } }
  end

  local function stored()
    local d = drafts()
    return vim.tbl_map(placed, {
      d.start("line", comment(R(2, 2)), COMMIT, FILE),
      d.start("range", comment(R(2, 4)), COMMIT, FILE),
      d.start("left", comment(R(2, 2), "LEFT"), COMMIT, FILE),
      d.start("sugg", suggestion(R(3, 4)), COMMIT, FILE),
      d.start("file", file_req(), COMMIT, FILE),
    })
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

  it("a draft that moved is resumed on the lines it stands on, never at the numbers it was written with, and comes back as stored", function()
    local d = drafts()
    for name, req in pairs({ line = comment, sugg = suggestion }) do
      local draft = d.start(name, req(R(2, 2)), COMMIT, FILE)
      local all = { placed(draft, { kind = "drifted", range = R(5, 5) }) }
      eq(nil, d.resume(all, req(R(2, 2))), name)
      eq(draft, d.resume(all, req(R(5, 5))), name .. ": its own commit, lines and code")
      eq(nil, d.resume(all, req(R(5, 6))), name)
    end
  end)

  it("an outdated draft is resumed by no request on lines, whatever outdated it", function()
    local d = drafts()
    for _, cause in ipairs({ "changed", "unreadable" }) do
      for name, req in pairs({ line = comment, sugg = suggestion }) do
        local all = { placed(d.start(name, req(R(2, 2)), COMMIT, FILE), { kind = "outdated", cause = cause }) }
        eq(nil, d.resume(all, req(R(2, 2))), name .. ", " .. cause)
      end
    end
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

-- is_blank, follow ------------------------------------------------------------------------------------------

describe("is_blank", function()
  it("a comment without text is blank, whatever its kind; one with text is not", function()
    local d = drafts()
    for _, req in ipairs({ comment(R(2, 2)), comment(R(2, 3)), file_req() }) do
      local fresh = d.start("x", req, COMMIT, FILE)
      eq(true, d.is_blank(fresh), req.kind)
      eq(true, d.is_blank(d.with_text(fresh, { " ", "" })), req.kind)
      eq(false, d.is_blank(d.with_text(fresh, { "why?" })), req.kind)
    end
  end)

  it("a suggestion is blank only while it has no text and proposes the code as it is", function()
    local d = drafts()
    local fresh = d.start("s", suggestion(R(2, 3)), COMMIT, FILE)
    eq(true, d.is_blank(fresh))
    for _, lines in ipairs({
      { "why", "```suggestion", FILE[2], FILE[3], "```" },
      { "```suggestion", "local secure = false", FILE[3], "```" },
      { "```suggestion", "```" },
    }) do
      eq(false, d.is_blank(d.with_text(fresh, lines)), vim.inspect(lines))
    end
  end)
end)

describe("follow", function()
  ---A document holding `list` live, each at rev "r-<id>".
  local function doc_with(list)
    local items = {}
    for _, d in ipairs(list) do
      items[d.id] = { rev = "r-" .. d.id, at = 1, deleted = false, value = d }
    end
    return { schema = 1, key = { kind = "pr", n = 1 }, drafts = items, notes = {} }
  end

  ---`d` placed as `kind` at `first`, as long as it is.
  local function placed(d, kind, first)
    local range = d.range or R(d.line, d.line)
    local at = kind == "outdated" and { kind = kind, cause = "changed" } or { kind = kind, range = R(first, first + range.last - range.first) }
    return { kind = "lines", draft = d, relocation = at }
  end

  it("counts a line draft that stands on the head there: its lines and commit, its revision, code and text kept", function()
    local d = drafts()
    local line = d.with_text(d.start("l", comment(R(2, 2)), COMMIT, FILE), { "one" })
    local range = d.with_text(d.start("r", comment(R(2, 3), "LEFT"), COMMIT, FILE), { "two" })
    local change = d.start("s", suggestion(R(5, 6)), COMMIT, FILE)
    local doc = doc_with({ line, range, change })
    local got = d.follow(doc, { placed(line, "drifted", 9), placed(range, "anchored", 2), placed(change, "drifted", 1) }, HEAD)
    local function moved(of, fields)
      return { rev = "r-" .. of.id, at = 1, deleted = false, value = vim.tbl_extend("force", of, { commit = HEAD }, fields) }
    end
    eq({ l = moved(line, { line = 9 }), r = moved(range, {}), s = moved(change, { range = R(1, 2) }) }, got.drafts)
    eq(doc_with({ line, range, change }), doc, "the document it was given is as it was")
    eq({ doc.key, doc.notes }, { got.key, got.notes })
  end)

  it("leaves an outdated draft, a file draft, and one edited or deleted since it was placed as they are", function()
    local d = drafts()
    local out = d.with_text(d.start("o", comment(R(2, 2)), COMMIT, FILE), { "outdated" })
    local whole = d.with_text(d.start("f", file_req(), COMMIT, FILE), { "file" })
    local edited = d.with_text(d.start("e", comment(R(3, 3)), COMMIT, FILE), { "before" })
    local gone = d.with_text(d.start("g", comment(R(5, 5)), COMMIT, FILE), { "gone" })
    local doc = doc_with({ out, whole, d.with_text(edited, { "after" }), gone })
    doc.drafts.g = { rev = "r-gone", at = 2, deleted = true }
    local list = { placed(out, "outdated"), { kind = "file", draft = whole }, placed(edited, "drifted", 8), placed(gone, "drifted", 9) }
    eq(doc, d.follow(doc, list, HEAD))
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

  it("fences code holding a backtick run with a longer fence, and keeps a suggestion's original code and the lines it proposed (FR-105)", function()
    local d = drafts()
    local s = d.with_text(d.start("s", suggestion(R(1, 1)), COMMIT, { "x = ```" }), { "why", "```suggestion", "y", "```" })
    eq("why\n\n````\nx = ```\n````\n\nsuggested change:\n```\ny\n```", d.to_file(s, HEAD).body)
    local bare = d.with_text(d.start("s", suggestion(R(1, 1)), COMMIT, { "x" }), { "```suggestion", "y", "```" })
    eq("```\nx\n```\n\nsuggested change:\n```\ny\n```", d.to_file(bare, HEAD).body)
  end)

  it("an outdated draft without a body becomes its fenced code alone", function()
    local d = drafts()
    eq("```\nlocal secure = true\n```", d.to_file(d.start("l", comment(R(2, 2)), COMMIT, FILE), HEAD).body)
  end)
end)
