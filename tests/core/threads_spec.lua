-- core/threads: a GitHub review thread as markdown, the gutter signs of threads and placed drafts, the
-- line a ]t / [t visit, the threads on a line, and the open and resolved counts (FR-050, FR-051, AS-038
-- to AS-040). Pure: threads and placed drafts arrive as parameters.

local PATH = "src/auth.lua"
local COMMIT = ("a"):rep(40)

local function R(first, last)
  return { first = first, last = last }
end

local function threads()
  return require("lookout.core.threads")
end

local function comment(id, login, body)
  return {
    id = id,
    database_id = 1,
    author = login and { kind = "user", login = login } or { kind = "unknown" },
    body = body,
    created_at = 1765400000,
    url = "https://github.com/o/r/pull/7#discussion_r1",
  }
end

local function thread(id, anchor, opts)
  opts = opts or {}
  return {
    id = id,
    path = opts.path or PATH,
    anchor = anchor,
    resolved = opts.resolved or false,
    comments = opts.comments or { comment("c-" .. id, "alice", "text of " .. id) },
  }
end

local function on_lines(first, last, side)
  return { kind = "lines", side = side or "RIGHT", range = R(first, last or first) }
end

local function placed(id, relocation, opts)
  opts = opts or {}
  return {
    kind = "lines",
    draft = {
      kind = "line",
      id = id,
      path = opts.path or PATH,
      side = opts.side or "RIGHT",
      commit = COMMIT,
      line = 1,
      snapshot = { "x" },
      body = "b",
    },
    relocation = relocation,
  }
end

local function placed_file(id)
  return { kind = "file", draft = { kind = "file", id = id, path = PATH, side = "RIGHT", commit = COMMIT, body = "b" } }
end

-- markdown ------------------------------------------------------------------------------------------------

describe("markdown", function()
  it("renders the conversation oldest first, each comment under its author (AS-040)", function()
    local t = thread("PRRT_1", on_lines(40), {
      comments = {
        comment("c1", "alice", "should this be httpOnly?"),
        comment("c2", "bob", "yes, and SameSite too"),
      },
    })
    eq({
      "# src/auth.lua:40 (RIGHT) · open",
      "",
      "**@alice**",
      "",
      "should this be httpOnly?",
      "",
      "---",
      "",
      "**@bob**",
      "",
      "yes, and SameSite too",
    }, threads().markdown(t))
  end)

  it("headers a resolved, a range, a LEFT, a file-level and an outdated thread (AS-040)", function()
    local md = threads().markdown
    eq("# src/auth.lua:52 (RIGHT) · resolved", md(thread("t", on_lines(52), { resolved = true }))[1])
    eq("# src/auth.lua:3-9 (LEFT) · open", md(thread("t", on_lines(3, 9, "LEFT")))[1])
    eq("# src/auth.lua (file) · open", md(thread("t", { kind = "file" }))[1])
    eq("# src/auth.lua:12 (outdated) · open", md(thread("t", { kind = "outdated", original = R(12, 12) }))[1])
    eq("# src/auth.lua:12-14 (outdated) · resolved", md(thread("t", { kind = "outdated", original = R(12, 14) }, { resolved = true }))[1])
  end)

  it("keeps a body's lines, CRLF or LF, and names a deleted account unknown (AS-040)", function()
    local t = thread("t", on_lines(1), { comments = { comment("c", nil, "one\r\ntwo\n\nfour") } })
    eq({ "# src/auth.lua:1 (RIGHT) · open", "", "**unknown**", "", "one", "two", "", "four" }, threads().markdown(t))
  end)
end)

-- signs ---------------------------------------------------------------------------------------------------

describe("signs", function()
  it("an open thread, a resolved thread and a placed draft each get a sign on their first line, by line (AS-038)", function()
    local all = {
      thread("resolved", on_lines(52, 54), { resolved = true }),
      thread("open", on_lines(40)),
    }
    eq({
      { line = 40, state = "open" },
      { line = 45, state = "pending" },
      { line = 52, state = "resolved" },
    }, threads().signs(all, { placed("d", { kind = "drifted", range = R(45, 46) }) }, PATH))
  end)

  it("a draft is signed where it is placed, anchored or drifted; an outdated or file draft has no sign (AS-038)", function()
    local drafts = {
      placed("a", { kind = "anchored", range = R(3, 3) }),
      placed("b", { kind = "drifted", range = R(9, 10) }),
      placed("c", { kind = "outdated" }),
      placed_file("f"),
    }
    eq({ { line = 3, state = "pending" }, { line = 9, state = "pending" } }, threads().signs({}, drafts, PATH))
  end)

  it("only the path's threads and drafts on the head's lines are signed (AS-038)", function()
    local all = {
      thread("file", { kind = "file" }),
      thread("outdated", { kind = "outdated", original = R(5, 5) }),
      thread("other", on_lines(5), { path = "other.lua" }),
      thread("left", on_lines(5, 5, "LEFT")),
    }
    local drafts = {
      placed("other", { kind = "anchored", range = R(5, 5) }, { path = "other.lua" }),
      placed("left", { kind = "anchored", range = R(5, 5) }, { side = "LEFT" }),
    }
    eq({}, threads().signs(all, drafts, PATH))
  end)

  it("two marks on one line each keep a sign, threads before drafts (AS-038)", function()
    eq(
      { { line = 7, state = "open" }, { line = 7, state = "resolved" }, { line = 7, state = "pending" } },
      threads().signs(
        { thread("a", on_lines(7)), thread("b", on_lines(7), { resolved = true }) },
        { placed("d", { kind = "anchored", range = R(7, 7) }) },
        PATH
      )
    )
  end)

  it("signs are always ascending by line, one per signed thread and draft (AS-038)", function()
    property(function(rand)
      local all, drafts = {}, {}
      for i = 1, rand(0, 8) do
        local first = rand(1, 30)
        all[i] = thread("t" .. i, on_lines(first, first + rand(0, 3)), { resolved = rand(1, 2) == 1 })
      end
      for i = 1, rand(0, 8) do
        local first = rand(1, 30)
        drafts[i] = placed("d" .. i, { kind = rand(1, 2) == 1 and "anchored" or "drifted", range = R(first, first) })
      end
      return { threads = all, drafts = drafts }
    end, function(c)
      local signs = threads().signs(c.threads, c.drafts, PATH)
      eq(#c.threads + #c.drafts, #signs)
      for i = 2, #signs do
        truthy(signs[i - 1].line <= signs[i].line, vim.inspect(signs))
      end
    end)
  end)
end)

-- next_sign -----------------------------------------------------------------------------------------------

describe("next_sign", function()
  local SIGNS = {
    { line = 3, state = "open" },
    { line = 9, state = "pending" },
    { line = 9, state = "resolved" },
    { line = 20, state = "resolved" },
  }

  it("]t moves to the next sign's line after the cursor, resolved threads included (AS-038)", function()
    local next_sign = threads().next_sign
    eq(3, next_sign(SIGNS, 1, 1))
    eq(9, next_sign(SIGNS, 3, 1))
    eq(20, next_sign(SIGNS, 9, 1))
    eq(20, next_sign(SIGNS, 12, 1))
    eq(nil, next_sign(SIGNS, 20, 1))
  end)

  it("[t moves to the previous sign's line before the cursor (AS-038)", function()
    local next_sign = threads().next_sign
    eq(9, next_sign(SIGNS, 20, -1))
    eq(3, next_sign(SIGNS, 9, -1))
    eq(nil, next_sign(SIGNS, 3, -1))
    eq(20, next_sign(SIGNS, 100, -1))
  end)

  it("without signs there is nowhere to go", function()
    eq(nil, threads().next_sign({}, 5, 1))
    eq(nil, threads().next_sign({}, 5, -1))
  end)

  it("moves strictly past the cursor to the nearest signed line", function()
    property(function(rand)
      local lines = {}
      for i = 1, rand(0, 10) do
        lines[i] = rand(1, 40)
      end
      table.sort(lines)
      local signs = vim.tbl_map(function(l)
        return { line = l, state = "open" }
      end, lines)
      return { signs = signs, lines = lines, from = rand(0, 41), dir = rand(1, 2) == 1 and 1 or -1 }
    end, function(c)
      local got = threads().next_sign(c.signs, c.from, c.dir)
      local want
      for _, l in ipairs(c.lines) do
        if (l - c.from) * c.dir > 0 and (want == nil or math.abs(l - c.from) < math.abs(want - c.from)) then
          want = l
        end
      end
      eq(want, got)
    end)
  end)
end)

-- at_line -------------------------------------------------------------------------------------------------

describe("at_line", function()
  local ALL = {
    thread("one", on_lines(40)),
    thread("range", on_lines(38, 42), { resolved = true }),
    thread("left", on_lines(40, 40, "LEFT")),
    thread("file", { kind = "file" }),
    thread("outdated", { kind = "outdated", original = R(40, 40) }),
    thread("other", on_lines(40), { path = "other.lua" }),
  }

  local function ids(ts)
    return vim.tbl_map(function(t)
      return t.id
    end, ts)
  end

  it("the path's threads whose head lines hold the line, in thread order (AS-039)", function()
    eq({ "one", "range" }, ids(threads().at_line(ALL, PATH, 40)))
    eq({ "range" }, ids(threads().at_line(ALL, PATH, 38)))
    eq({ "range" }, ids(threads().at_line(ALL, PATH, 42)))
  end)

  it("a line without a thread has none (AS-039)", function()
    eq({}, threads().at_line(ALL, PATH, 43))
    eq({}, threads().at_line(ALL, PATH, 1))
    eq({}, threads().at_line(ALL, "missing.lua", 40))
  end)
end)

-- counts --------------------------------------------------------------------------------------------------

describe("counts", function()
  it("counts every thread as open or resolved (AS-040)", function()
    local all = {
      thread("a", on_lines(1)),
      thread("b", { kind = "file" }, { resolved = true }),
      thread("c", { kind = "outdated", original = R(2, 2) }),
      thread("d", on_lines(4), { path = "other.lua", resolved = true }),
      thread("e", on_lines(5), { resolved = true }),
    }
    eq({ open = 2, resolved = 3 }, threads().counts(all))
    eq({ open = 0, resolved = 0 }, threads().counts({}))
  end)
end)
