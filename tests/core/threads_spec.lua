-- core/threads: a GitHub review thread as markdown, the gutter signs of threads and placed drafts, the
-- line a ]t / [t visit, the threads on a line, and the open and resolved counts (FR-050, FR-051, AS-038
-- to AS-040). For relay (FR-152, AS-072): the threads a float's lines show (shown_threads), the one a
-- selection starts in (thread_at) and what is sent of it (thread_selection). Pure: threads and placed
-- drafts arrive as parameters.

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

  it("ends with how many of its comments are not shown and where to read them, so a cut thread never looks whole", function()
    local cut = thread("t", on_lines(40), { comments = { comment("c1", "alice", "why?") } })
    local whole = threads().markdown(cut)
    for n, says in pairs({ [1] = "1 more comment is not shown here", [138] = "138 more comments are not shown here" }) do
      local lines = threads().markdown(vim.tbl_extend("force", cut, { unread = n }))
      eq(whole, vim.list_slice(lines, 1, #whole))
      eq({ "", "---", "", says .. "; read the thread on GitHub: https://github.com/o/r/pull/7#discussion_r1" }, vim.list_slice(lines, #whole + 1))
    end
  end)

  it("with_reply puts the posted reply at the end, once: a read of the threads may have brought it already", function()
    local t = thread("t", on_lines(40), { comments = { comment("c1", "alice", "why?") } })
    local reply = comment("c2", "bob", "because")
    local other = thread("u", on_lines(50))
    local once = threads().with_reply({ other, t }, "t", reply)
    eq({ "c1", "c2" }, vim.tbl_map(function(c)
      return c.id
    end, once[2].comments))
    eq({ other, 1 }, { once[1], #t.comments }, "no other thread, and not the list it was given")
    eq(once, threads().with_reply(once, "t", reply))
    eq(once, threads().with_reply(once, "gone", reply))
  end)

  it("with_resolved takes the state GitHub answered; find answers the thread, or nil for one that is gone", function()
    local list = { thread("t", on_lines(40)), thread("u", on_lines(50)) }
    local after = threads().with_resolved(list, "u", true)
    eq({ false, true }, { after[1].resolved, after[2].resolved })
    eq(false, list[2].resolved, "not the list it was given")
    eq(after[2], threads().find(after, "u"))
    eq(nil, threads().find(after, "gone"))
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

describe("what the thread's floats say", function()
  it("heading: its place, by kind of anchor, and its state", function()
    for want, t in pairs({
      ["src/auth.lua:40 ● open"] = thread("t", on_lines(40)),
      ["src/auth.lua:3-7 ● open"] = thread("t", on_lines(3, 7, "LEFT")),
      ["src/auth.lua (file) ● open"] = thread("t", { kind = "file" }),
      ["src/auth.lua:12 (outdated) ● open"] = thread("t", { kind = "outdated", original = R(12) }),
      ["src/auth.lua:40 ✓ resolved"] = thread("t", on_lines(40), { resolved = true }),
      ["src/a[2J.lua:40 ● open"] = thread("t", on_lines(40), { path = "src/a\27[2J.lua" }),
    }) do
      eq(want, threads().heading(t))
    end
  end)

  it("reply_title: the configured keys, the resolve key by what it would do", function()
    local keys = { send = "<C-s>", toggle_resolved = "<C-r>", close = "q" }
    eq("reply  <C-s> send · <C-r> resolve · q close", threads().reply_title(keys, false))
    eq("reply  <C-s> send · <C-r> unresolve · q close", threads().reply_title(keys, true))
    eq("reply  q close", threads().reply_title({ close = "q" }, true))
  end)

  it("peek: one thread under its heading, several under the first's and their count, a separator between two", function()
    local function said(t)
      return { "about " .. t.id }
    end
    local a, b, c = thread("a", on_lines(4)), thread("b", on_lines(9)), thread("c", { kind = "file" })
    eq({ "src/auth.lua:4 ● open", { "about a" } }, { threads().peek({ a }, said) })
    eq({ "src/auth.lua:4 ● open · 3 threads", { "about a", "", "---", "", "about b", "", "---", "", "about c" } }, { threads().peek({ a, b, c }, said) })
  end)

  it("reply_area: never overwrites what was typed there", function()
    local posted, restore = { kind = "posted", text = "sent" }, { kind = "restore", text = "kept" }
    eq("", threads().reply_area("sent", posted), "the posted reply is cleared")
    eq("kept", threads().reply_area(" \n", restore), "an unsent one is put back in a blank area")
    for _, area in ipairs({ posted, restore, { kind = "leave" } }) do
      eq(nil, threads().reply_area("sent, and more", area), area.kind)
    end
    eq(nil, threads().reply_area("", { kind = "leave" }))
  end)
end)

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

  it("group.moved-signs: with where the buffer has each head line, a thread is on the lines its own are at now", function()
    local function two_down(line)
      return line + 2
    end
    eq({ "one", "range" }, ids(threads().at_line(ALL, PATH, 42, two_down)))
    eq({ "range" }, ids(threads().at_line(ALL, PATH, 40, two_down)))
    eq({}, threads().at_line(ALL, PATH, 38, two_down))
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

-- shown_threads, thread_at, thread_selection ---------------------------------------------------------------

---What the peek puts between two threads.
local SEPARATOR = { "", "---", "" }

---The lines a float shows for `ts`: each thread's markdown as put on screen (each line sanitized),
---joined by the separator.
local function float_lines(ts)
  local text = require("lookout.core.text")
  local out = {}
  for i, t in ipairs(ts) do
    if i > 1 then
      vim.list_extend(out, SEPARATOR)
    end
    vim.list_extend(out, vim.tbl_map(text.sanitize, threads().markdown(t)))
  end
  return out
end

local function shown_ids(shown)
  return vim.tbl_map(function(s)
    return { s.thread.id, s.first, s.last }
  end, shown)
end

describe("shown_threads", function()
  local A = thread("a", on_lines(40), { comments = { comment("c1", "alice", "Should this be httpOnly?"), comment("c2", "bob", "Agreed") } })
  local B = thread("b", on_lines(52))
  local C = thread("c", { kind = "file" })

  it("AS-072: a float showing one thread's conversation shows that thread, over all its lines", function()
    local lines = float_lines({ A })
    eq({ { "a", 1, #lines } }, shown_ids(threads().shown_threads(lines, { B, A, C })))
  end)

  it("AS-072: a peek of several threads shows each, in order, the separator between them in none", function()
    local a, b = #float_lines({ A }), #float_lines({ B })
    eq(
      { { "b", 1, b }, { "a", b + 4, b + 3 + a } },
      shown_ids(threads().shown_threads(float_lines({ B, A }), { A, B, C }))
    )
  end)

  it("AS-072: a thread whose bodies hold control characters is found by its lines as the screen shows them", function()
    local hostile = thread("h", on_lines(40), {
      comments = { comment("c1", "carol", "Looks \27[31mfine\27[0m\r\nto me\7"), comment("c2", "bob", "Second \27]0;title\7look") },
    })
    local lines = float_lines({ hostile })
    truthy(vim.list_contains(lines, "Second ]0;titlelook"), "precondition: the screen shows the body sanitized")
    eq({ { "h", 1, #lines } }, shown_ids(threads().shown_threads(lines, { A, hostile })))
  end)

  it("AS-072: a float with a line no thread holds, or a wrong separator, shows no thread", function()
    local lines = float_lines({ A, B })
    eq({}, threads().shown_threads(vim.list_extend(vim.deepcopy(lines), { "mine" }), { A, B }), "a trailing foreign line")
    eq({}, threads().shown_threads(vim.list_extend({ "mine" }, lines), { A, B }), "a leading foreign line")
    local joined = vim.list_extend(vim.list_extend(float_lines({ A }), { "", "===", "" }), float_lines({ B }))
    eq({}, threads().shown_threads(joined, { A, B }), "another separator")
    eq({}, threads().shown_threads(float_lines({ C }), { A, B }), "a thread not among the candidates")
    eq({}, threads().shown_threads({ "" }, { A, B }), "an empty float")
  end)

  it("AS-072: of two threads holding the same lines, the first given is the one shown", function()
    local same = { comments = { comment("c", "alice", "nit") } }
    local one, two = thread("one", on_lines(40), same), thread("two", on_lines(40), same)
    local lines = float_lines({ one })
    eq(lines, float_lines({ two }), "precondition: both threads read the same on screen")
    eq({ { "one", 1, #lines } }, shown_ids(threads().shown_threads(lines, { one, two })), "one given first")
    eq({ { "two", 1, #lines } }, shown_ids(threads().shown_threads(lines, { two, one })), "two given first")
  end)

  it("a candidate whose lines start another's is taken where it is given first, and the float then shows none", function()
    local short = thread("short", on_lines(40), { comments = { comment("c1", "alice", "nit") } })
    local long = thread("long", on_lines(40), { comments = { comment("c1", "alice", "nit\nand more") } })
    local lines = float_lines({ long })
    eq({ { "long", 1, #lines } }, shown_ids(threads().shown_threads(lines, { long, short })))
    eq({}, threads().shown_threads(lines, { short, long }), "no candidate is tried again")
  end)

  it("property: any run of the candidates, as a float shows it, reads back as that run and its lines", function()
    local text = require("lookout.core.text")
    local BODIES = { "ok", "a\r\nb", "x\27[1my", "```js\nz\n```", "\7bell" }
    property(function(rand)
      local candidates = {}
      for i = 1, rand(1, 3) do
        local comments = {}
        for j = 1, rand(1, 3) do
          comments[j] = comment(("c%d%d"):format(i, j), rand(1, 4) > 1 and "u" .. j or nil, BODIES[rand(1, #BODIES)])
        end
        -- each candidate on its own line: no thread's lines start another's
        candidates[i] = thread("t" .. i, on_lines(i * 10), { comments = comments, resolved = rand(1, 2) == 1 })
      end
      local run = {}
      for k = 1, rand(1, 4) do
        run[k] = candidates[rand(1, #candidates)]
      end
      return { candidates = candidates, run = run }
    end, function(c)
      local lines = float_lines(c.run)
      local shown = threads().shown_threads(lines, c.candidates)
      eq(#c.run, #shown, "one shown thread per thread of the run")
      for k, s in ipairs(shown) do
        eq(c.run[k].id, s.thread.id, "the run's thread, in order")
        eq(vim.tbl_map(text.sanitize, threads().markdown(s.thread)), vim.list_slice(lines, s.first, s.last), "its lines")
      end
    end)
  end)
end)

describe("thread_at", function()
  local A, B = thread("a", on_lines(40)), thread("b", on_lines(52))
  local SHOWN = { { thread = A, first = 1, last = 6 }, { thread = B, first = 10, last = 15 } }

  it("AS-072: a selection starting in a thread's lines is in that thread", function()
    eq("a", threads().thread_at(SHOWN, 1).id)
    eq("a", threads().thread_at(SHOWN, 6).id)
    eq("b", threads().thread_at(SHOWN, 10).id)
    eq("b", threads().thread_at(SHOWN, 15).id)
  end)

  it("a selection starting on the separator is in the thread above it", function()
    eq("a", threads().thread_at(SHOWN, 7).id)
    eq("a", threads().thread_at(SHOWN, 9).id)
  end)

  it("a float of one thread has that thread at every line", function()
    eq("a", threads().thread_at({ SHOWN[1] }, 3).id)
  end)

  it("a float that shows no thread has none at any line", function()
    eq(nil, threads().thread_at({}, 1))
  end)
end)

describe("thread_selection", function()
  it("AS-072: a thread's opener and every reply, author and body as GitHub returned them, under its anchor", function()
    local t = thread("a", on_lines(40), {
      comments = { comment("c1", "alice", "Should this be httpOnly?"), comment("c2", nil, "ghost here"), comment("c3", "bob", "Agreed") },
    })
    eq({
      kind = "thread",
      anchor = on_lines(40),
      opener = { author = { kind = "user", login = "alice" }, body = "Should this be httpOnly?" },
      replies = {
        { author = { kind = "unknown" }, body = "ghost here" },
        { author = { kind = "user", login = "bob" }, body = "Agreed" },
      },
    }, threads().thread_selection(t))
  end)

  it("a thread of its opener alone has no reply; a file and an outdated thread keep their anchors", function()
    local file = threads().thread_selection(thread("f", { kind = "file" }))
    eq({}, file.replies)
    eq({ author = { kind = "user", login = "alice" }, body = "text of f" }, file.opener)
    eq({ kind = "file" }, file.anchor)
    local outdated = { kind = "outdated", original = R(3, 5) }
    eq(outdated, threads().thread_selection(thread("o", outdated)).anchor)
  end)
end)

describe("what the document keeps of a reply's text (FR-051)", function()
  local review_doc = require("lookout.core.review_doc")
  local fx = require("core.support.review_doc")
  local results = require("support.results")
  local EMPTY = review_doc.empty(fx.KEY)

  it("a reply that did not post is kept with why: GitHub's reason, or what the call failed with", function()
    for reason, e in pairs({
      ["the thread is locked"] = { kind = "reply_refused", action = "reply", reason = "the thread is locked" },
      ["timeout"] = { kind = "fetch_failed", from = "github", op = "reply", detail = "timeout" },
    }) do
      local changes = threads().after_reply(nil, "t", "my text", results.err(e))
      eq(1, #changes)
      eq({ "put_refused", "t", "my text" }, { changes[1].kind, changes[1].refused.id, changes[1].refused.text })
      truthy(changes[1].refused.reason:find(reason, 1, true), changes[1].refused.reason)
    end
  end)

  it("one that posted, and :q!, drop the text kept earlier, and edit nothing when none is", function()
    local refused = threads().after_reply(EMPTY, "t", "my text", results.err({ kind = "reply_refused", action = "reply", reason = "no" }))
    local kept = review_doc.apply(EMPTY, refused, fx.stamp(1, "r1"))
    local drop = { { kind = "delete_refused", id = "t" } }
    local posted = results.ok(comment("c", "bob", "my text"))
    eq(drop, threads().after_reply(kept, "t", "my text", posted))
    eq(drop, threads().forget_refused(kept, "t"))
    for _, doc in ipairs({ EMPTY, review_doc.apply(kept, drop, fx.stamp(2, "r2")) }) do
      eq({}, threads().after_reply(doc, "t", "my text", posted))
      eq({}, threads().forget_refused(doc, "t"))
    end
    eq({}, threads().forget_refused(kept, "another"))
    eq({}, threads().forget_refused(nil, "t"), "no document is loaded")
  end)
end)
