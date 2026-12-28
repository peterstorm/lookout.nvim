-- core/overlay: the overlay model (FR-003, FR-004, FR-012). Pure: per-PR placed hunks, the viewer and
-- the buffer's length in; marks, one label per region and the regions out; the statusline text from the
-- LC-2 state.

local SHA = string.rep("a", 40)

---A PrSummary with the fields the overlay reads; `over` replaces any of them.
local function pr(number, over)
  local p = {
    number = number,
    title = "title " .. number,
    author = { kind = "user", login = "alice" },
    is_draft = false,
    head_ref = "feature/" .. number,
    head_oid = SHA,
    base_ref = "main",
    updated_at = 0,
    review_requested = false,
    viewer_is_author = false,
    files = {},
    files_truncated = false,
  }
  for k, v in pairs(over or {}) do
    p[k] = v
  end
  return p
end

local function exact(first, last)
  return { mapping = { kind = "exact", range = { first = first, last = last } }, added = 1 }
end

local function nearby(first, last)
  return { mapping = { kind = "nearby", range = { first = first, last = last } }, added = 1 }
end

local function insert(after, added)
  return { mapping = { kind = "insert", after = after }, added = added }
end

---Marks as { [line] = { "kind:style:pr", ... } }, in the order build returned them.
local function marks_by_line(ov)
  local out = {}
  for _, m in ipairs(ov.marks) do
    out[m.line] = out[m.line] or {}
    table.insert(out[m.line], ("%s:%s:%d"):format(m.kind, m.style, m.pr))
  end
  return out
end

local function labels_by_line(ov)
  local out = {}
  for _, l in ipairs(ov.labels) do
    out[l.line] = l.text
  end
  return out
end

describe("overlay build: marks", function()
  it("an exact mapping marks every line of its range in the PR's style, once per line", function()
    local overlay = require("lookout.core.overlay")
    local ov = overlay.build({ { pr = pr(142), hunks = { exact(40, 41) } } }, "viewer", 100)
    eq({ [40] = { "exact:open:142" }, [41] = { "exact:open:142" } }, marks_by_line(ov))
  end)

  it("a nearby mapping marks its replacement lines as nearby", function()
    local overlay = require("lookout.core.overlay")
    local ov = overlay.build({ { pr = pr(142), hunks = { nearby(40, 42) } } }, "viewer", 100)
    eq({ [40] = { "nearby:open:142" }, [41] = { "nearby:open:142" }, [42] = { "nearby:open:142" } }, marks_by_line(ov))
  end)

  it("an insert marks the line the addition follows, and line 1 for an addition above the first line", function()
    local overlay = require("lookout.core.overlay")
    eq({ [63] = { "insert:open:160" } }, marks_by_line(overlay.build({ { pr = pr(160), hunks = { insert(63, 12) } } }, "v", 100)))
    eq({ [1] = { "insert:open:160" } }, marks_by_line(overlay.build({ { pr = pr(160), hunks = { insert(0, 2) } } }, "v", 100)))
  end)

  it("ranges reaching past the buffer are clamped onto its lines", function()
    local overlay = require("lookout.core.overlay")
    local ov = overlay.build({ { pr = pr(7), hunks = { exact(9, 12), insert(30, 1) } } }, "v", 10)
    eq({ [9] = { "exact:open:7" }, [10] = { "exact:open:7" } }, marks_by_line(ov))
  end)

  it("a line one PR marks twice carries one mark, exact over nearby over insert", function()
    local overlay = require("lookout.core.overlay")
    local ov = overlay.build({ { pr = pr(5), hunks = { insert(20, 3), nearby(20, 21), exact(21, 22) } } }, "v", 100)
    eq({ [20] = { "nearby:open:5" }, [21] = { "exact:open:5" }, [22] = { "exact:open:5" } }, marks_by_line(ov))
  end)

  it("two PRs on one line give two marks there, in the order the PRs came", function()
    local overlay = require("lookout.core.overlay")
    local ov = overlay.build({
      { pr = pr(170), hunks = { exact(41, 41) } },
      { pr = pr(171), hunks = { exact(41, 41) } },
    }, "v", 100)
    eq({ [41] = { "exact:open:170", "exact:open:171" } }, marks_by_line(ov))
  end)

  it("no PRs, or PRs without hunks, build an empty overlay", function()
    local overlay = require("lookout.core.overlay")
    eq({ marks = {}, labels = {}, regions = {} }, overlay.build({}, "v", 1))
    eq({ marks = {}, labels = {}, regions = {} }, overlay.build({ { pr = pr(1), hunks = {} } }, "v", 1))
  end)

  it("a buffer length below one is a caller bug, raised naming build", function()
    local overlay = require("lookout.core.overlay")
    local ok, e = pcall(overlay.build, {}, "v", 0)
    truthy(not ok, "expected build to raise")
    truthy(tostring(e):find("build", 1, true), "the message names build: " .. tostring(e))
  end)

  it("leaves its input untouched", function()
    local overlay = require("lookout.core.overlay")
    local input = { { pr = pr(3), hunks = { exact(4, 5), insert(9, 2) } } }
    local copy = vim.deepcopy(input)
    overlay.build(input, "v", 6)
    eq(copy, input)
  end)
end)

describe("overlay build: styles (FR-003)", function()
  it("a ready PR by someone else is open, a draft is draft", function()
    local overlay = require("lookout.core.overlay")
    local ov = overlay.build({
      { pr = pr(1), hunks = { exact(1, 1) } },
      { pr = pr(2, { is_draft = true }), hunks = { exact(3, 3) } },
    }, "viewer", 10)
    eq({ [1] = { "exact:open:1" }, [3] = { "exact:draft:2" } }, marks_by_line(ov))
  end)

  it("a PR the viewer authored is mine, whether GitHub says so or the login matches the viewer", function()
    local overlay = require("lookout.core.overlay")
    local ov = overlay.build({
      { pr = pr(1, { viewer_is_author = true }), hunks = { exact(1, 1) } },
      { pr = pr(2, { author = { kind = "user", login = "octocat" } }), hunks = { exact(3, 3) } },
    }, "octocat", 10)
    eq({ [1] = { "exact:mine:1" }, [3] = { "exact:mine:2" } }, marks_by_line(ov))
  end)

  it("a draft the viewer authored is mine: authorship wins over draft", function()
    local overlay = require("lookout.core.overlay")
    local ov = overlay.build({ { pr = pr(9, { is_draft = true, viewer_is_author = true }), hunks = { exact(2, 2) } } }, "v", 10)
    eq({ [2] = { "exact:mine:9" } }, marks_by_line(ov))
  end)

  it("a draft whose author login matches the viewer is mine, though GitHub does not say so", function()
    local overlay = require("lookout.core.overlay")
    local ov = overlay.build({
      {
        pr = pr(9, { is_draft = true, viewer_is_author = false, author = { kind = "user", login = "octocat" } }),
        hunks = { exact(2, 2) },
      },
      {
        pr = pr(10, { is_draft = true, viewer_is_author = false, author = { kind = "user", login = "hubot" } }),
        hunks = { exact(4, 4) },
      },
    }, "octocat", 10)
    eq({ [2] = { "exact:mine:9" }, [4] = { "exact:draft:10" } }, marks_by_line(ov))
  end)

  it("an unknown author never matches the viewer", function()
    local overlay = require("lookout.core.overlay")
    local ov = overlay.build({ { pr = pr(9, { author = { kind = "unknown" } }), hunks = { exact(2, 2) } } }, "unknown", 10)
    eq({ [2] = { "exact:open:9" } }, marks_by_line(ov))
  end)

  it("sign_hl names each (kind, style) pair's highlight group, the nine setup defines", function()
    local overlay = require("lookout.core.overlay")
    local groups = {}
    for _, kind in ipairs({ "exact", "nearby", "insert" }) do
      for _, style in ipairs({ "open", "draft", "mine" }) do
        groups[#groups + 1] = overlay.sign_hl(kind, style)
      end
    end
    eq({
      "LookoutOverlayExactOpen",
      "LookoutOverlayExactDraft",
      "LookoutOverlayExactMine",
      "LookoutOverlayNearbyOpen",
      "LookoutOverlayNearbyDraft",
      "LookoutOverlayNearbyMine",
      "LookoutOverlayInsertOpen",
      "LookoutOverlayInsertDraft",
      "LookoutOverlayInsertMine",
    }, groups)
  end)

  it("sign_hl raises naming sign_hl for an unknown kind or an unknown style", function()
    local overlay = require("lookout.core.overlay")
    for _, case in ipairs({ { "deleted", "open" }, { "exact", "closed" }, { nil, "mine" }, { "insert", nil } }) do
      local ok, e = pcall(overlay.sign_hl, case[1], case[2])
      local pair = ("(%s, %s)"):format(tostring(case[1]), tostring(case[2]))
      truthy(not ok, "expected sign_hl to raise for " .. pair)
      truthy(tostring(e):find("sign_hl", 1, true), "the message names sign_hl for " .. pair .. ": " .. tostring(e))
    end
  end)
end)

describe("overlay build: labels and regions (FR-004)", function()
  it("a PR's changed lines form one region, labelled on its first line with author and title", function()
    local overlay = require("lookout.core.overlay")
    local p = pr(142, { title = "refactor auth" })
    local ov = overlay.build({ { pr = p, hunks = { exact(40, 41) } } }, "v", 100)
    eq({ { line = 40, text = "#142 alice · refactor auth", pr = 142 } }, ov.labels)
    eq({ { first = 40, last = 41, prs = { 142 } } }, ov.regions)
  end)

  it("an insert-only region is labelled with the count of added lines", function()
    local overlay = require("lookout.core.overlay")
    eq({ [63] = "#160 adds 12 lines" }, labels_by_line(overlay.build({ { pr = pr(160), hunks = { insert(63, 12) } } }, "v", 100)))
    eq({ [63] = "#160 adds 1 line" }, labels_by_line(overlay.build({ { pr = pr(160), hunks = { insert(63, 1) } } }, "v", 100)))
  end)

  it("two additions landing on one line count every added line", function()
    local overlay = require("lookout.core.overlay")
    local ov = overlay.build({ { pr = pr(160), hunks = { insert(5, 2), insert(5, 3) } } }, "v", 100)
    eq({ [5] = "#160 adds 5 lines" }, labels_by_line(ov))
  end)

  it("a region with a changed line names author and title even when it also holds an addition", function()
    local overlay = require("lookout.core.overlay")
    local ov = overlay.build({ { pr = pr(4, { title = "t" }), hunks = { exact(5, 6), insert(6, 9) } } }, "v", 100)
    eq({ [5] = "#4 alice · t" }, labels_by_line(ov))
  end)

  it("an unknown author is named unknown", function()
    local overlay = require("lookout.core.overlay")
    local ov = overlay.build({ { pr = pr(8, { title = "x", author = { kind = "unknown" } }), hunks = { exact(1, 1) } } }, "v", 5)
    eq({ [1] = "#8 unknown · x" }, labels_by_line(ov))
  end)

  it("separate ranges of one PR are separate regions, each with its own label", function()
    local overlay = require("lookout.core.overlay")
    local ov = overlay.build({ { pr = pr(145, { title = "split change" }), hunks = { exact(30, 30), exact(70, 72) } } }, "v", 100)
    eq({ [30] = "#145 alice · split change", [70] = "#145 alice · split change" }, labels_by_line(ov))
    eq({ { first = 30, last = 30, prs = { 145 } }, { first = 70, last = 72, prs = { 145 } } }, ov.regions)
  end)

  it("touching ranges of one PR are one region", function()
    local overlay = require("lookout.core.overlay")
    local ov = overlay.build({ { pr = pr(3), hunks = { exact(40, 41), nearby(42, 42) } } }, "v", 100)
    eq({ { first = 40, last = 42, prs = { 3 } } }, ov.regions)
    eq(1, #ov.labels)
  end)

  it("two PRs sharing a line give one label naming the first PR followed by +1", function()
    local overlay = require("lookout.core.overlay")
    local ov = overlay.build({
      { pr = pr(170, { title = "a", author = { kind = "user", login = "dan" } }), hunks = { exact(41, 41) } },
      { pr = pr(171, { title = "b" }), hunks = { exact(41, 41) } },
    }, "v", 100)
    eq({ { line = 41, text = "#170 dan · a +1", pr = 170 } }, ov.labels)
    eq({ { first = 41, last = 41, prs = { 170, 171 } } }, ov.regions)
  end)

  it("overlapping PR ranges merge into one region labelled by the PR that starts it", function()
    local overlay = require("lookout.core.overlay")
    local ov = overlay.build({
      { pr = pr(2, { title = "late" }), hunks = { exact(41, 45) } },
      { pr = pr(1, { title = "early" }), hunks = { exact(40, 41) } },
      { pr = pr(3, { title = "third" }), hunks = { insert(44, 2) } },
    }, "v", 100)
    eq({ { first = 40, last = 45, prs = { 1, 2, 3 } } }, ov.regions)
    eq({ { line = 40, text = "#1 alice · early +2", pr = 1 } }, ov.labels)
  end)

  it("PR ranges that only touch end to end stay separate regions", function()
    local overlay = require("lookout.core.overlay")
    local ov = overlay.build({
      { pr = pr(1), hunks = { exact(40, 41) } },
      { pr = pr(2), hunks = { exact(42, 43) } },
    }, "v", 100)
    eq({ { first = 40, last = 41, prs = { 1 } }, { first = 42, last = 43, prs = { 2 } } }, ov.regions)
    eq({ [40] = "#1 alice · title 1", [42] = "#2 alice · title 2" }, labels_by_line(ov))
  end)

  it("regions and labels come in line order", function()
    local overlay = require("lookout.core.overlay")
    local ov = overlay.build({
      { pr = pr(1), hunks = { exact(80, 80), exact(10, 10) } },
      { pr = pr(2), hunks = { exact(40, 40) } },
    }, "v", 100)
    eq(
      { 10, 40, 80 },
      vim.tbl_map(function(l)
        return l.line
      end, ov.labels)
    )
  end)
end)

---Random overlay input: up to 6 PRs with up to 5 hunks each. Exact and nearby ranges start on lines
---1..buf_len+3 and run up to 6 lines on; inserts follow lines 0..buf_len+3, so both reach past the end.
local function random_input(rand)
  local buf_len = rand(1, 30)
  local per_pr = {}
  for i = 1, rand(0, 6) do
    local hunks = {}
    for j = 1, rand(0, 5) do
      local roll = rand(1, 3)
      if roll == 3 then
        hunks[j] = insert(rand(0, buf_len + 3), rand(1, 20))
      else
        local first = rand(1, buf_len + 3)
        local make = roll == 1 and exact or nearby
        hunks[j] = make(first, first + rand(0, 6))
      end
    end
    per_pr[i] = {
      pr = pr(100 + i, { is_draft = rand(1, 2) == 1, viewer_is_author = rand(1, 4) == 1 }),
      hunks = hunks,
    }
  end
  return { per_pr = per_pr, buf_len = buf_len }
end

describe("overlay build laws", function()
  it("every mark lies inside the buffer, and each (line, PR) is marked at most once", function()
    local overlay = require("lookout.core.overlay")
    property(random_input, function(c)
      local ov = overlay.build(c.per_pr, "viewer", c.buf_len)
      local seen = {}
      for _, m in ipairs(ov.marks) do
        truthy(m.line >= 1 and m.line <= c.buf_len, ("mark on line %d of a %d-line buffer"):format(m.line, c.buf_len))
        local key = m.line .. ":" .. m.pr
        truthy(not seen[key], "a second mark for " .. key)
        seen[key] = true
      end
    end)
  end)

  it("every PR with a hunk is marked, and nothing marks a PR without one", function()
    local overlay = require("lookout.core.overlay")
    property(random_input, function(c)
      local ov = overlay.build(c.per_pr, "viewer", c.buf_len)
      local marked = {}
      for _, m in ipairs(ov.marks) do
        marked[m.pr] = true
      end
      for _, entry in ipairs(c.per_pr) do
        eq(#entry.hunks > 0, marked[entry.pr.number] == true, "PR #" .. entry.pr.number)
      end
    end)
  end)

  it("regions are disjoint and in order, each with one label on its first line naming its first PR", function()
    local overlay = require("lookout.core.overlay")
    property(random_input, function(c)
      local ov = overlay.build(c.per_pr, "viewer", c.buf_len)
      eq(#ov.regions, #ov.labels, "one label per region")
      for i, r in ipairs(ov.regions) do
        truthy(r.first <= r.last, "a region is a range")
        if i > 1 then
          truthy(ov.regions[i - 1].last < r.first, "regions are disjoint and ordered")
        end
        local label = ov.labels[i]
        eq(r.first, label.line, "the label sits on its region's first line")
        eq(r.prs[1], label.pr, "the label names the region's first PR")
        local others = #r.prs - 1
        eq(others > 0, label.text:find(" %+" .. others .. "$") ~= nil, "+N counts the other PRs: " .. label.text)
      end
    end)
  end)

  it("every mark lies in the one region that lists its PR, and every region line is marked", function()
    local overlay = require("lookout.core.overlay")
    property(random_input, function(c)
      local ov = overlay.build(c.per_pr, "viewer", c.buf_len)
      local marked_lines = {}
      for _, m in ipairs(ov.marks) do
        marked_lines[m.line] = true
        local holding = vim.tbl_filter(function(r)
          return r.first <= m.line and m.line <= r.last
        end, ov.regions)
        eq(1, #holding, "line " .. m.line .. " lies in exactly one region")
        truthy(vim.tbl_contains(holding[1].prs, m.pr), "its region lists PR #" .. m.pr)
      end
      for _, r in ipairs(ov.regions) do
        for line = r.first, r.last do
          truthy(marked_lines[line], ("region %d-%d has an unmarked line %d"):format(r.first, r.last, line))
        end
      end
    end)
  end)

  it("the order PRs arrive in changes no mark and no region span", function()
    local overlay = require("lookout.core.overlay")
    local function mark_set(ov)
      local set = {}
      for _, m in ipairs(ov.marks) do
        set[#set + 1] = ("%d:%d:%s:%s"):format(m.line, m.pr, m.kind, m.style)
      end
      table.sort(set)
      return set
    end
    local function spans(ov)
      return vim.tbl_map(function(r)
        return { r.first, r.last }
      end, ov.regions)
    end
    property(random_input, function(c)
      local reversed = {}
      for i = #c.per_pr, 1, -1 do
        reversed[#reversed + 1] = c.per_pr[i]
      end
      local a, b = overlay.build(c.per_pr, "viewer", c.buf_len), overlay.build(reversed, "viewer", c.buf_len)
      eq(mark_set(a), mark_set(b))
      eq(spans(a), spans(b))
    end)
  end)
end)

describe("overlay marked_lines: the lines a mapping marks", function()
  local function lines_of(m, buf_len)
    return { require("lookout.core.overlay").marked_lines(m, buf_len) }
  end

  it("an exact or nearby mapping marks its range; an insert the line it follows, line 1 above the first", function()
    eq({ 40, 41 }, lines_of({ kind = "exact", range = { first = 40, last = 41 } }, 100))
    eq({ 3, 5 }, lines_of({ kind = "nearby", range = { first = 3, last = 5 } }, 100))
    eq({ 63, 63 }, lines_of({ kind = "insert", after = 63 }, 100))
    eq({ 1, 1 }, lines_of({ kind = "insert", after = 0 }, 100))
  end)

  it("ranges and inserts reaching past the buffer are clamped onto its lines", function()
    eq({ 9, 10 }, lines_of({ kind = "exact", range = { first = 9, last = 12 } }, 10))
    eq({ 10, 10 }, lines_of({ kind = "nearby", range = { first = 12, last = 14 } }, 10))
    eq({ 10, 10 }, lines_of({ kind = "insert", after = 30 }, 10))
    eq({ 1, 1 }, lines_of({ kind = "insert", after = 0 }, 1))
  end)

  it("law: build marks each PR on exactly the lines its hunks' marked_lines give", function()
    local overlay = require("lookout.core.overlay")
    property(random_input, function(c)
      local ov = overlay.build(c.per_pr, "viewer", c.buf_len)
      for _, entry in ipairs(c.per_pr) do
        local want, got = {}, {}
        for _, h in ipairs(entry.hunks) do
          local first, last = overlay.marked_lines(h.mapping, c.buf_len)
          for line = first, last do
            want[line] = true
          end
        end
        for _, m in ipairs(ov.marks) do
          if m.pr == entry.pr.number then
            got[m.line] = true
          end
        end
        eq(want, got, "PR #" .. entry.pr.number)
      end
    end)
  end)
end)

describe("overlay status (FR-012)", function()
  local ERR = { kind = "fetch_failed", from = "github", op = "open_prs", detail = "timeout" }
  local INDEX = { prs = {}, total_open = 0, shown = 0 }

  it("counts the touching PRs while the index is fresh", function()
    local overlay = require("lookout.core.overlay")
    local fresh = { kind = "fresh", index = INDEX, at = 1000, tried_at = 1000 }
    eq("⎇ 3 PRs", overlay.status(fresh, 3, 5000))
    eq("⎇ 1 PR", overlay.status(fresh, 1, 5000))
  end)

  it("adds the shown data's age in whole minutes while the index is stale", function()
    local overlay = require("lookout.core.overlay")
    local stale = { kind = "stale", index = INDEX, at = 1000, tried_at = 1540, error = ERR }
    eq("⎇ 3 PRs · stale 9m", overlay.status(stale, 3, 1000 + 9 * 60 + 59))
    eq("⎇ 2 PRs · stale 0m", overlay.status(stale, 2, 1030))
  end)

  it("is empty when no PR touches the file", function()
    local overlay = require("lookout.core.overlay")
    eq("", overlay.status({ kind = "fresh", index = INDEX, at = 1, tried_at = 1 }, 0, 5))
    eq("", overlay.status({ kind = "stale", index = INDEX, at = 1, tried_at = 1, error = ERR }, 0, 600))
  end)

  it("is empty without an index: before the first answer, while failing, and when off", function()
    local overlay = require("lookout.core.overlay")
    eq("", overlay.status({ kind = "empty" }, 3, 5))
    eq("", overlay.status({ kind = "failing", tried_at = 1, error = ERR }, 3, 5))
    eq("", overlay.status({ kind = "off", reason = { kind = "gh_missing" } }, 3, 5))
  end)

  it("shows an index exactly when index_machine.good_index says the state holds one", function()
    local overlay = require("lookout.core.overlay")
    local index_machine = require("lookout.core.index_machine")
    -- states carrying an index field whatever their kind: only good_index decides whether it is shown
    for _, state in ipairs({
      { kind = "fresh", index = INDEX, at = 1, tried_at = 1 },
      { kind = "stale", index = INDEX, at = 1, tried_at = 1, error = ERR },
      { kind = "failing", index = INDEX, tried_at = 1, error = ERR },
      { kind = "off", index = INDEX, reason = { kind = "gh_missing" } },
    }) do
      eq(index_machine.good_index(state) ~= nil, overlay.status(state, 3, 600) ~= "", state.kind)
    end
  end)
end)

describe("overlay nothing_found: a look that found no PR", function()
  local FETCH = { kind = "fetch_failed", from = "github", op = "open_prs", detail = "timeout" }
  local MISSING = { kind = "local_failed", op = "diff", detail = "git exited 128" }
  local AT = 1000

  local function index(shown, total)
    return { prs = {}, shown = shown, total_open = total }
  end
  local function fresh(shown, total)
    return { kind = "fresh", index = index(shown or 3, total or shown or 3), at = AT, tried_at = AT }
  end
  local function stale(shown, total)
    return { kind = "stale", index = index(shown or 3, total or shown or 3), at = AT, tried_at = AT + 500, error = FETCH }
  end
  local function read(state, unread)
    return { kind = "read", index = state, unread = unread or {} }
  end
  local function said(known, now)
    return require("lookout.core.overlay").nothing_found("line 45", known, now or AT)
  end

  it("says no open PR changes it once every open PR was read", function()
    eq("lookout: no open PR changes line 45", said(read(fresh())))
  end)

  it("says it is not known, and why, when the open PRs or a PR's changes could not be read", function()
    eq("lookout: whether an open PR changes line 45 is not known: fetching open_prs from GitHub failed: timeout", said({ kind = "no_index", error = FETCH }))
    eq(
      "lookout: whether an open PR changes line 45 is not known: the changes of #142 in this file could not be read: local operation diff failed: git exited 128",
      said(read(fresh(), { { pr = 142, error = MISSING } }))
    )
    truthy(said(read(fresh(), { { pr = 142, error = MISSING }, { pr = 150, error = FETCH } })):find("the changes of #142 and #150 in", 1, true))
    truthy(
      said(read(fresh(), { { pr = 142, error = MISSING }, { pr = 150, error = FETCH }, { pr = 7, error = FETCH } })):find("#142, #150 and #7", 1, true)
    )
  end)

  it("says it is not known yet while the open PRs are still to be read", function()
    eq("lookout: whether an open PR changes line 45 is not known yet: the open PRs' changes here are still to be read", said({ kind = "not_read" }))
  end)

  it("names the age of a stale index and the PRs max_prs hides", function()
    eq(
      "lookout: no open PR changes line 45, as of 9 min ago: fetching open_prs from GitHub failed: timeout",
      said(read(stale()), AT + 9 * 60 + 59)
    )
    eq("lookout: no open PR changes line 45 (showing 200 of 240 open PRs)", said(read(fresh(200, 240))))
    eq(
      "lookout: no open PR changes line 45 (showing 200 of 240 open PRs), as of 0 min ago: fetching open_prs from GitHub failed: timeout",
      said(read(stale(200, 240)))
    )
  end)

  it("says the overlay is off and why, and that a buffer is no file of the repository", function()
    eq("lookout: the overlay is off here: the GitHub CLI (gh) was not found on PATH", said({ kind = "off", reason = { kind = "gh_missing" } }))
    eq("lookout: no open PR changes this buffer: it is no file of this repository", said({ kind = "no_file" }))
  end)

  it("invariant: claims `no open PR` without a reservation only from a fresh, whole index with every PR read", function()
    for _, state in ipairs({ fresh(), stale(), fresh(2, 3), stale(2, 3) }) do
      for _, unread in ipairs({ {}, { { pr = 1, error = MISSING } } }) do
        local line = said(read(state, unread))
        local whole = state.kind == "fresh" and state.index.shown == state.index.total_open and #unread == 0
        eq(whole, line == "lookout: no open PR changes line 45", line)
        eq(#unread == 0, line:find("no open PR changes", 1, true) ~= nil, line)
      end
    end
  end)
end)
