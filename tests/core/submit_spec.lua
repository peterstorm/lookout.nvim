-- core/submit: the permitted events, placeable lines, the submission plan, its fingerprint, matching
-- a recorded submission against GitHub's reviews, the settle window, and what replaces an unmatched
-- submission past it (AD-5, AD-6, FR-035, FR-055, FR-056, FR-057, NFR-013). Pure: every input is a
-- parameter.

local HEAD = "23889e29b8536efb736f5f379d085dbb9c8cc6ae"
local OLDER = "0fbb86803c5aa0e6c463d3ce8db9e1a05dcd3841"

local function R(first, last)
  return { first = first, last = last }
end

---A PrCore with the fields allowed_events reads; the rest as gh_parse would give them.
local function pr_core(author, viewer_is_author)
  return {
    number = 142,
    title = "Parse nested tables",
    body = "",
    author = author,
    url = "https://github.com/acme/widgets/pull/142",
    is_draft = false,
    base_ref = "main",
    base_oid = OLDER,
    head_ref = "feat/nested",
    head_oid = HEAD,
    viewer_is_author = viewer_is_author,
    checks = "passing",
    updated_at = 1765447351,
  }
end

local function user(login)
  return { kind = "user", login = login }
end

local function open_pr(author, viewer_is_author)
  return { kind = "open_pr", pr = pr_core(author, viewer_is_author), mode = { kind = "snapshot" } }
end

local function merged_pr(author)
  return { kind = "merged_pr", pr = pr_core(author, false), merged_by = user("alice"), merged_at = 1765447351 }
end

local function closed_pr(author)
  return { kind = "closed_pr", pr = pr_core(author, false), closed_by = { kind = "unknown" }, closed_at = 1765447351 }
end

local NON_PR_TARGETS = {
  { kind = "commit", sha = HEAD, parent = OLDER, subject = "s", message = "m", author = "alice" },
  { kind = "since_last_look", branch = "main", from = OLDER, to = HEAD, groups = {} },
  { kind = "branch", branch = "feat", base_branch = "main", merge_base = OLDER, root = "/repo" },
}

local function events_of(permitted)
  return vim.tbl_map(function(p)
    return p.event
  end, permitted)
end

---The PermittedEvent for `event` on an open PR someone else wrote.
local function choice(event)
  local submit = require("lookout.core.submit")
  for _, p in ipairs(submit.allowed_events(open_pr(user("alice"), false), "bob")) do
    if p.event == event then
      return p
    end
  end
  error("not offered: " .. event)
end

-- Drafts ------------------------------------------------------------------------------------------

---The base side's code in DIFF, by path and line.
local BASE_CODE = {
  ["src/a.lua"] = { "l1", "l2", "l3", "l4", "l5", "l6", [19] = "l19", [20] = "l20", [21] = "l21", [22] = "old22", [23] = "l23", [24] = "l24", [25] = "l25" },
  ["old.txt"] = { "x", "y", "z" },
}

---What a draft on `line` quotes: on the LEFT side the code DIFF has there, which submit.plan compares.
local function code_at(path, side, line)
  return side == "LEFT" and (BASE_CODE[path] or {})[line] or "code at " .. line
end

local function line_draft(id, path, line, opts)
  opts = opts or {}
  return {
    kind = "line",
    id = id,
    path = path,
    side = opts.side or "RIGHT",
    commit = opts.commit or HEAD,
    line = line,
    snapshot = opts.snapshot or { code_at(path, opts.side, line) },
    body = opts.body or ("comment " .. id),
  }
end

local function range_draft(id, path, range, opts)
  opts = opts or {}
  local snapshot = {}
  for l = range.first, range.last do
    snapshot[#snapshot + 1] = code_at(path, opts.side, l)
  end
  return {
    kind = "range",
    id = id,
    path = path,
    side = opts.side or "RIGHT",
    commit = opts.commit or HEAD,
    range = range,
    snapshot = opts.snapshot or snapshot,
    body = opts.body or ("comment " .. id),
  }
end

---A suggestion draft (always RIGHT), written at `commit` (default HEAD).
local function suggestion_draft(id, path, range, replacement, body, commit)
  return {
    kind = "suggestion",
    id = id,
    path = path,
    side = "RIGHT",
    commit = commit or HEAD,
    range = range,
    snapshot = { "old code" },
    replacement = replacement,
    body = body,
  }
end

local function file_draft(id, path, body)
  return { kind = "file", id = id, path = path, side = "RIGHT", commit = HEAD, body = body or ("file comment " .. id) }
end

---Who reviews which PR at which head, as submit.review_at builds it from PR #142.
local AT = { login = "bob", pr = 142, pr_id = "PR_kwDO142", commit = HEAD }

---`at` for PR `pr` by `login` at `commit`, with PR #142's node id unless `pr_id` is given.
local function at_of(login, pr, commit, pr_id)
  return { login = login, pr = pr, pr_id = pr_id or "PR_kwDO142", commit = commit }
end

---Asserts that `call` raises an error holding `needle` and blaming the line `call` is written on, the
---caller of the function under test. `call` must be written on one line, and must not end in a tail
---call (`local v = f(...) return v`), so the blamed frame is its own.
---@param call fun()
---@param needle string
local function raises_blaming_caller(call, needle)
  local info = debug.getinfo(call, "S")
  eq(info.linedefined, info.lastlinedefined, "raises_blaming_caller needs a one-line call")
  local ok, e = pcall(call)
  eq(false, ok, "did not raise")
  truthy(tostring(e):find(needle, 1, true), tostring(e))
  local blamed = "submit_spec.lua:" .. info.linedefined .. ":"
  truthy(tostring(e):find(blamed, 1, true), "expected the caller at line " .. info.linedefined .. ": " .. tostring(e))
end

---A -U3 diff: src/a.lua changes lines in two hunks (new 1-7 and 20-27, old 1-6 and 19-25); docs/new.md
---is added (new 1-2); old.txt is deleted (old 1-3); img.png is binary.
local DIFF = table.concat({
  "diff --git a/src/a.lua b/src/a.lua",
  "index 1111111..2222222 100644",
  "--- a/src/a.lua",
  "+++ b/src/a.lua",
  "@@ -1,6 +1,7 @@",
  " l1",
  " l2",
  " l3",
  "+added4",
  " l4",
  " l5",
  " l6",
  "@@ -19,7 +20,8 @@ local function f()",
  " l19",
  " l20",
  " l21",
  "-old22",
  "+new23",
  "+new24",
  " l23",
  " l24",
  " l25",
  "diff --git a/docs/new.md b/docs/new.md",
  "new file mode 100644",
  "index 0000000..3333333",
  "--- /dev/null",
  "+++ b/docs/new.md",
  "@@ -0,0 +1,2 @@",
  "+# New",
  "+text",
  "diff --git a/old.txt b/old.txt",
  "deleted file mode 100644",
  "index 4444444..0000000",
  "--- a/old.txt",
  "+++ /dev/null",
  "@@ -1,3 +0,0 @@",
  "-x",
  "-y",
  "-z",
  "diff --git a/img.png b/img.png",
  "index 5555555..6666666 100644",
  "Binary files a/img.png and b/img.png differ",
  "",
}, "\n")

local function placeable()
  local submit = require("lookout.core.submit")
  return submit.placeable(require("lookout.core.hunks").parse(DIFF))
end

local function set(first, last)
  local s = {}
  for l = first, last do
    s[l] = true
  end
  return s
end

local function union(a, b)
  local s = {}
  for k in pairs(a) do
    s[k] = true
  end
  for k in pairs(b) do
    s[k] = true
  end
  return s
end

local function ids_of(list, field)
  return vim.tbl_map(function(x)
    return x[field]
  end, list)
end

-- GitHub's reviews ---------------------------------------------------------------------------------

---`YYYY-MM-DDTHH:MM:SSZ` → epoch seconds (Howard Hinnant's days_from_civil).
local function epoch(iso)
  local y, mo, d, h, mi, s = iso:match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)Z$")
  y, mo, d = tonumber(y), tonumber(mo), tonumber(d)
  y = mo <= 2 and y - 1 or y
  local era = math.floor(y / 400)
  local yoe = y - era * 400
  local doy = math.floor((153 * ((mo + 9) % 12) + 2) / 5) + d - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  return (era * 146097 + doe - 719468) * 86400 + tonumber(h) * 3600 + tonumber(mi) * 60 + tonumber(s)
end

---The my_reviews fixture's nodes as the ReviewSummary values core/submit.match reads. This is the
---translation core/gh_parse.my_reviews owns, written out by hand on purpose: the match goldens below
---then pin submit.match alone, independent of the parser, which has its own goldens over the same
---fixture (tests/core/gh_parse_spec.lua). A change to how gh_parse maps a null commit, a null
---submittedAt or an unknown author is caught there, not here.
local function summaries_of(response)
  return vim.tbl_map(function(node)
    return {
      id = node.id,
      author = node.author ~= vim.NIL and user(node.author.login) or { kind = "unknown" },
      commit = node.commit ~= vim.NIL and node.commit.oid or nil,
      state = node.state,
      body = node.body,
      inline_count = node.comments.totalCount,
      comments = vim.tbl_map(function(c)
        return { path = c.path, body = c.body, edited = c.lastEditedAt ~= vim.NIL }
      end, node.comments.nodes),
      submitted_at = node.submittedAt ~= vim.NIL and epoch(node.submittedAt) or nil,
    }
  end, response.data.repository.pullRequest.reviews.nodes)
end

local GH_STATE = { COMMENT = "COMMENTED", APPROVE = "APPROVED", REQUEST_CHANGES = "CHANGES_REQUESTED" }

local function record(fields)
  local r = {
    id = "rec-1",
    login = "bob",
    pr = 142,
    commit = HEAD,
    event = "COMMENT",
    typed = "Looks good overall.",
    body = "Looks good overall.",
    inline_count = 2,
    draft_revs = { d1 = "r1", d2 = "r2" },
    fingerprint = "fp",
    started_at = 1765447200,
    settle_until = 1765447200 + 60 + 30,
  }
  return vim.tbl_extend("force", r, fields or {})
end

---The review GitHub holds for `r` had it posted: same login, commit, state, body and comment count.
---A field given as vim.NIL is absent, as gh_parse leaves a JSON null.
local function summary_of(r, fields)
  local s = {
    id = "PRR_1",
    author = user(r.login),
    commit = r.commit,
    state = GH_STATE[r.event],
    body = r.body,
    inline_count = r.inline_count,
    comments = vim.tbl_map(function(c)
      return { path = c.path, body = c.body, edited = false }
    end, r.comments or {}),
    submitted_at = r.started_at + 2,
  }
  for k, v in pairs(fields or {}) do
    if v == vim.NIL then
      s[k] = nil
    else
      s[k] = v
    end
  end
  return s
end

-- settle_until -------------------------------------------------------------------------------------

describe("submit.settle_until", function()
  it("is started_at + ceil(submit_ms / 1000) + 30", function()
    local submit = require("lookout.core.submit")
    eq(1000 + 60 + 30, submit.settle_until(1000, 60000))
    eq(1000 + 1 + 30, submit.settle_until(1000, 500))
    eq(1000 + 2 + 30, submit.settle_until(1000, 1001))
    eq(1000 + 30, submit.settle_until(1000, 0))
  end)

  it("property: an integer never earlier than started_at + submit_ms / 1000 + 30, by less than a second", function()
    local submit = require("lookout.core.submit")
    property(function(rand)
      return { started_at = rand(0, 2 ^ 31), submit_ms = rand(0, 600000) }
    end, function(c)
      local got = submit.settle_until(c.started_at, c.submit_ms)
      local exact = c.started_at + c.submit_ms / 1000 + 30
      truthy(got == math.floor(got), "not an integer: " .. got)
      truthy(got >= exact, ("%d is earlier than %s"):format(got, exact))
      truthy(got < exact + 1, ("%d is a second or more past %s"):format(got, exact))
    end)
  end)
end)

-- allowed_events -----------------------------------------------------------------------------------

describe("submit.EVENTS", function()
  it("is GitHub's three review events, in the order the submit view offers them", function()
    eq({ "COMMENT", "APPROVE", "REQUEST_CHANGES" }, require("lookout.core.submit").EVENTS)
  end)
end)

describe("submit.allowed_events", function()
  it("offers all three events on an open PR someone else wrote", function()
    local submit = require("lookout.core.submit")
    local got = submit.allowed_events(open_pr(user("alice"), false), "bob")
    eq({ "COMMENT", "APPROVE", "REQUEST_CHANGES" }, events_of(got))
    for _, p in ipairs(got) do
      eq(true, p.permitted)
      truthy(submit.is_permitted(p), p.event)
    end
  end)

  it("offers Comment only on one's own open PR, by viewer_is_author or by login (any case)", function()
    local submit = require("lookout.core.submit")
    eq({ "COMMENT" }, events_of(submit.allowed_events(open_pr(user("alice"), true), "bob")))
    eq({ "COMMENT" }, events_of(submit.allowed_events(open_pr(user("Bob"), false), "bob")))
    eq({ "COMMENT" }, events_of(submit.allowed_events(open_pr(user("bob"), false), "BOB")))
  end)

  it("offers Comment only on merged and closed PRs", function()
    local submit = require("lookout.core.submit")
    eq({ "COMMENT" }, events_of(submit.allowed_events(merged_pr(user("alice")), "bob")))
    eq({ "COMMENT" }, events_of(submit.allowed_events(closed_pr(user("alice")), "bob")))
    eq({ "COMMENT" }, events_of(submit.allowed_events(merged_pr({ kind = "unknown" }), "bob")))
  end)

  it("offers nothing on a target that is no PR", function()
    local submit = require("lookout.core.submit")
    for _, target in ipairs(NON_PR_TARGETS) do
      eq({}, submit.allowed_events(target, "bob"), target.kind)
    end
  end)

  it("raises on a target outside the closed set", function()
    local submit = require("lookout.core.submit")
    local ok, e = pcall(submit.allowed_events, { kind = "draft_pr" }, "bob")
    eq(false, ok)
    truthy(tostring(e):find("draft_pr", 1, true), tostring(e))
  end)

  it("issues only GitHub's three events, whatever a caller does to submit.EVENTS", function()
    local patch = require("support.patch")
    local submit = require("lookout.core.submit")
    local widened = { "DISMISS", "APPROVE", "REQUEST_CHANGES", "MERGE" }
    local got = patch.with_patched(patch.list_contents(submit.EVENTS, widened), function()
      return submit.allowed_events(open_pr(user("alice"), false), "bob")
    end)
    eq({ "COMMENT", "APPROVE", "REQUEST_CHANGES" }, events_of(got))
  end)

  it("builds fresh values on every call", function()
    local submit = require("lookout.core.submit")
    local a = submit.allowed_events(open_pr(user("alice"), false), "bob")
    local b = submit.allowed_events(open_pr(user("alice"), false), "bob")
    truthy(a[1] ~= b[1], "the same table twice")
    eq(a, b)
  end)

  it("property: Approve and Request changes never on own, merged or closed PRs; Comment on every PR", function()
    local submit = require("lookout.core.submit")
    local logins = { "alice", "bob", "Bob", "carol" }
    property(function(rand)
      local author = rand(0, 4) == 0 and { kind = "unknown" } or user(logins[rand(1, #logins)])
      local own_flag = rand(0, 1) == 1
      local make = ({ open_pr, merged_pr, closed_pr })[rand(1, 3)]
      return { target = make(author, own_flag), viewer = logins[rand(1, #logins)] }
    end, function(c)
      local events = events_of(submit.allowed_events(c.target, c.viewer))
      local author = c.target.pr.author
      local own = c.target.pr.viewer_is_author or (author.kind == "user" and author.login:lower() == c.viewer:lower())
      if c.target.kind ~= "open_pr" or own then
        eq({ "COMMENT" }, events)
      else
        eq({ "COMMENT", "APPROVE", "REQUEST_CHANGES" }, events)
      end
    end)
  end)
end)

describe("submit.is_permitted", function()
  it("accepts only values allowed_events built, unchanged", function()
    local submit = require("lookout.core.submit")
    local issued = submit.allowed_events(open_pr(user("alice"), false), "bob")
    truthy(submit.is_permitted(issued[2]))
    eq(false, submit.is_permitted({ event = "APPROVE", permitted = true }), "built by hand")
    eq(false, submit.is_permitted(vim.deepcopy(issued[2])), "a copy")
    eq(false, submit.is_permitted(setmetatable({}, { __index = issued[2] })), "a proxy")
    eq(false, submit.is_permitted(nil))
    eq(false, submit.is_permitted("APPROVE"))
  end)

  it("refuses an issued value whose event was changed afterwards", function()
    local submit = require("lookout.core.submit")
    local comment = submit.allowed_events(merged_pr(user("alice")), "bob")[1]
    comment.event = "APPROVE"
    eq(false, submit.is_permitted(comment))
    local approve = submit.allowed_events(open_pr(user("alice"), false), "bob")[2]
    approve.permitted = false
    eq(false, submit.is_permitted(approve))
  end)
end)

-- placeable ----------------------------------------------------------------------------------------

describe("submit.placeable", function()
  it("is every line of every -U3 hunk, context included, per side", function()
    local got = placeable()
    eq({ LEFT = BASE_CODE["src/a.lua"], RIGHT = union(set(1, 7), set(20, 27)) }, got["src/a.lua"], "the base side with its code")
    eq({ LEFT = {}, RIGHT = set(1, 2) }, got["docs/new.md"])
    eq({ LEFT = BASE_CODE["old.txt"], RIGHT = {} }, got["old.txt"])
  end)

  it("names a binary file, with no placeable line", function()
    eq({ LEFT = {}, RIGHT = {} }, placeable()["img.png"])
  end)

  it("names no file outside the diff", function()
    eq(nil, placeable()["src/b.lua"])
    eq({}, require("lookout.core.submit").placeable({}))
  end)

  it("keys a renamed file by its new path", function()
    local submit = require("lookout.core.submit")
    local files = require("lookout.core.hunks").parse(table.concat({
      "diff --git a/a.lua b/b.lua",
      "similarity index 90%",
      "rename from a.lua",
      "rename to b.lua",
      "--- a/a.lua",
      "+++ b/b.lua",
      "@@ -4,1 +4,1 @@",
      "-x",
      "+y",
    }, "\n"))
    eq({ ["b.lua"] = { LEFT = { [4] = "x" }, RIGHT = set(4, 4) } }, submit.placeable(files))
  end)
end)

-- review_at ----------------------------------------------------------------------------------------

describe("submit.review_at", function()
  it("CT-7: is who reviews which PR, by number and node id, at its head", function()
    local submit = require("lookout.core.submit")
    local pr = vim.tbl_extend("force", pr_core(user("alice"), false), { id = "PR_kwDO142" })
    eq({ ok = true, value = AT }, submit.review_at(pr, "bob"))
  end)

  it("CT-7: refuses a PR without a node id as local_failed naming the missing id and the PR", function()
    local submit = require("lookout.core.submit")
    local result = require("lookout.core.result")
    for _, id in ipairs({ vim.NIL, "", 142 }) do
      local pr = pr_core(user("alice"), false)
      pr.id = id ~= vim.NIL and id or nil
      local r = submit.review_at(pr, "bob")
      eq(false, r.ok, vim.inspect(id))
      eq({ "local_failed", "submit" }, { r.error.kind, r.error.op })
      local line = result.describe(r.error)
      truthy(line:find("node id", 1, true) and line:find("PR #142", 1, true), line)
    end
  end)
end)

-- plan ---------------------------------------------------------------------------------------------

describe("submit.plan", function()
  it("sends drafts on placeable lines inline, sorted by draft id", function()
    local submit = require("lookout.core.submit")
    local drafts = {
      line_draft("d3", "src/a.lua", 23),
      range_draft("d1", "src/a.lua", R(20, 22), { side = "LEFT" }),
    }
    local p = submit.plan(drafts, placeable(), choice("COMMENT"), "Overall fine.", AT)
    eq({
      { draft_id = "d1", path = "src/a.lua", side = "LEFT", range = R(20, 22), body = "comment d1" },
      { draft_id = "d3", path = "src/a.lua", side = "RIGHT", range = R(23, 23), body = "comment d3" },
    }, p.inline)
    eq({}, p.to_body)
    eq({ "Overall fine.", "Overall fine." }, { p.typed, p.body_final })
    eq("bob", p.login)
    eq(142, p.pr)
    eq(HEAD, p.commit)
    truthy(submit.is_permitted(p.event))
    eq("COMMENT", p.event.event)
  end)

  it("CT-7: carries at.pr_id, the PR's node id, as the plan's pr_id", function()
    local submit = require("lookout.core.submit")
    eq("PR_kwDO142", submit.plan({}, placeable(), choice("COMMENT"), "", AT).pr_id)
    eq("PR_other", submit.plan({}, placeable(), choice("COMMENT"), "", at_of("bob", 142, HEAD, "PR_other")).pr_id)
  end)

  it("CT-7: raises on an at.pr_id that is not a non-empty string, blaming plan's caller", function()
    local submit = require("lookout.core.submit")
    -- review_at is the one way to an `at` and refuses a PR without a node id, so only a defect reaches here
    for _, bad in ipairs({ 142, true, false, { "PR_kwDO142" }, "" }) do
      local at = vim.tbl_extend("force", AT, { pr_id = bad })
      raises_blaming_caller(function() local p = submit.plan({}, placeable(), choice("COMMENT"), "", at) return p end, "pr_id")
    end
    local no_id = { login = "bob", pr = 142, commit = HEAD }
    raises_blaming_caller(function() local p = submit.plan({}, placeable(), choice("COMMENT"), "", no_id) return p end, "pr_id")
  end)

  it("CT-4, CT-7: the id round trip: GitHub's PR id parsed into PrCore.id reaches the plan unchanged", function()
    local submit = require("lookout.core.submit")
    local answer = fixture("graphql/review/pr_detail.json")
    local parsed = require("lookout.core.gh_parse").pr_detail(vim.json.encode(answer), 142)
    truthy(parsed.ok, vim.inspect(parsed.error))
    local core = parsed.value.value.core
    eq(answer.data.repository.pullRequest.id, core.id)
    local at = submit.review_at(core, "bob")
    truthy(at.ok, vim.inspect(at.error))
    eq("PR_kwDO142", submit.plan({}, placeable(), choice("COMMENT"), "", at.value).pr_id)
  end)

  it("keeps the PermittedEvent it was given", function()
    local submit = require("lookout.core.submit")
    local approve = choice("APPROVE")
    local p = submit.plan({}, placeable(), approve, "", AT)
    truthy(p.event == approve, "a different value")
  end)

  it("sends to the body a draft GitHub cannot place inline", function()
    local submit = require("lookout.core.submit")
    local cases = {
      { "a line outside every hunk", line_draft("d1", "src/a.lua", 12) },
      { "a range spanning the gap between hunks", range_draft("d1", "src/a.lua", R(6, 21)) },
      { "a range leaving the hunk", range_draft("d1", "src/a.lua", R(26, 28)) },
      { "the wrong side", line_draft("d1", "docs/new.md", 1, { side = "LEFT" }) },
      { "a file outside the diff", line_draft("d1", "src/b.lua", 1) },
      { "a LEFT line that holds other code since the PR's base changed", line_draft("d1", "src/a.lua", 4, { side = "LEFT", snapshot = { "older base" } }) },
      { "a LEFT range one line of which does", range_draft("d1", "src/a.lua", R(20, 22), { side = "LEFT", snapshot = { "l20", "l21", "older base" } }) },
      { "a draft written at another commit", line_draft("d1", "src/a.lua", 4, { commit = OLDER }) },
      -- the same suggestion at HEAD goes inline ("gives an inline suggestion GitHub's suggestion block")
      { "a suggestion written at another commit", suggestion_draft("d1", "src/a.lua", R(4, 4), { "new4()" }, "", OLDER) },
      { "a file draft on a file outside the diff", file_draft("d1", "src/b.lua") },
      { "a file draft on a file in the diff: a review takes no file-level thread", file_draft("d1", "src/a.lua") },
    }
    for _, case in ipairs(cases) do
      local p = submit.plan({ case[2] }, placeable(), choice("COMMENT"), "", AT)
      eq({}, p.inline, case[1])
      eq({ "d1" }, ids_of(p.to_body, "id"), case[1])
    end
  end)

  it("writes a body-bound draft as path:line, the quoted code from its snapshot, then its text", function()
    local submit = require("lookout.core.submit")
    local drafts = {
      line_draft("d1", "src/a.lua", 12, { snapshot = { "local t = {}" }, body = "This drops compat." }),
      range_draft("d2", "old.txt", R(5, 6), { side = "LEFT", snapshot = { "p", "q" }, body = "Why?" }),
      file_draft("d3", "src/b.lua", "Missing tests."),
    }
    local p = submit.plan(drafts, placeable(), choice("COMMENT"), "Two blockers.", AT)
    eq(table.concat({
      "Two blockers.",
      "",
      "old.txt:5-6 (LEFT)",
      "```",
      "p",
      "q",
      "```",
      "Why?",
      "",
      "src/a.lua:12",
      "```",
      "local t = {}",
      "```",
      "This drops compat.",
      "",
      "src/b.lua",
      "Missing tests.",
    }, "\n"), p.body_final)
    eq({ "d2", "d1", "d3" }, ids_of(p.to_body, "id"))
  end)

  it("orders body-bound drafts by path, then line, then id; a file draft first in its path", function()
    local submit = require("lookout.core.submit")
    local drafts = {
      line_draft("z", "src/b.lua", 9),
      line_draft("y", "src/b.lua", 2),
      line_draft("x", "src/b.lua", 2),
      file_draft("w", "src/b.lua"),
      line_draft("v", "lib/c.lua", 40),
    }
    local p = submit.plan(drafts, placeable(), choice("COMMENT"), "", AT)
    eq({ "v", "w", "x", "y", "z" }, ids_of(p.to_body, "id"))
  end)

  it("fences quoted code longer than any backtick run in it", function()
    local submit = require("lookout.core.submit")
    local d = line_draft("d1", "src/b.lua", 3, { snapshot = { "s = '```'" }, body = "" })
    local p = submit.plan({ d }, placeable(), choice("COMMENT"), "", AT)
    eq("src/b.lua:3\n````\ns = '```'\n````", p.body_final)
  end)

  it("gives an inline suggestion GitHub's suggestion block after its text", function()
    local submit = require("lookout.core.submit")
    local drafts = {
      suggestion_draft("s1", "src/a.lua", R(23, 24), { "new23()", "new24()" }, "Call them."),
      suggestion_draft("s2", "src/a.lua", R(4, 4), {}, ""),
    }
    local p = submit.plan(drafts, placeable(), choice("COMMENT"), "", AT)
    eq({
      { draft_id = "s1", path = "src/a.lua", side = "RIGHT", range = R(23, 24), body = "Call them.\n\n```suggestion\nnew23()\nnew24()\n```" },
      { draft_id = "s2", path = "src/a.lua", side = "RIGHT", range = R(4, 4), body = "```suggestion\n```" },
    }, p.inline)
  end)

  it("writes a body-bound suggestion with its code, text and suggested lines", function()
    local submit = require("lookout.core.submit")
    local d = suggestion_draft("s1", "src/b.lua", R(7, 7), { "better()" }, "Use this.")
    local p = submit.plan({ d }, placeable(), choice("COMMENT"), "", AT)
    eq("src/b.lua:7\n```\nold code\n```\nUse this.\nsuggested change:\n```\nbetter()\n```", p.body_final)
  end)

  it("raises on an event that is not a PermittedEvent", function()
    local submit = require("lookout.core.submit")
    local forged = { event = "APPROVE", permitted = true }
    local ok, e = pcall(submit.plan, {}, placeable(), forged, "", AT)
    eq(false, ok)
    truthy(tostring(e):find("PermittedEvent", 1, true), tostring(e))
  end)

  it("raises on a draft kind outside the closed set, blaming plan's caller", function()
    local submit = require("lookout.core.submit")
    local unknown = { kind = "note", id = "d9", path = "src/a.lua", side = "RIGHT", commit = HEAD, line = 4, body = "x" }
    -- placeable and not: the unknown draft fails alike whether it would have gone inline or to the body
    for _, drafts in ipairs({ { unknown }, { line_draft("d1", "src/b.lua", 3), unknown, file_draft("d2", "src/b.lua") } }) do
      raises_blaming_caller(function() local p = submit.plan(drafts, placeable(), choice("COMMENT"), "", AT) return p end, "note")
    end
  end)

  it("property: no draft is lost, and every inline thread is on placeable lines of its draft's commit", function()
    local submit = require("lookout.core.submit")
    local lines = placeable()
    local paths = { "src/a.lua", "docs/new.md", "old.txt", "img.png", "src/b.lua" }
    property(function(rand)
      local drafts = {}
      for i = 1, rand(0, 8) do
        local id = ("d%02d"):format(rand(1, 99)) .. "-" .. i
        local path = paths[rand(1, #paths)]
        local first = rand(1, 30)
        local opts = { side = rand(0, 1) == 1 and "LEFT" or "RIGHT", commit = rand(0, 5) == 0 and OLDER or HEAD }
        local kind = rand(1, 3)
        drafts[i] = kind == 1 and line_draft(id, path, first, opts)
          or kind == 2 and range_draft(id, path, R(first, first + rand(0, 4)), opts)
          or file_draft(id, path)
      end
      return drafts
    end, function(drafts)
      local p = submit.plan(drafts, lines, choice("COMMENT"), "", AT)
      local seen = {}
      for _, t in ipairs(p.inline) do
        seen[#seen + 1] = t.draft_id
        for l = t.range.first, t.range.last do
          truthy(lines[t.path][t.side][l], ("%s:%d %s is not placeable"):format(t.path, l, t.side))
        end
      end
      for _, d in ipairs(p.to_body) do
        seen[#seen + 1] = d.id
      end
      table.sort(seen)
      local want = ids_of(drafts, "id")
      table.sort(want)
      eq(want, seen)
      for _, d in ipairs(drafts) do
        if d.kind == "file" or d.commit ~= HEAD then
          truthy(vim.tbl_contains(ids_of(p.to_body, "id"), d.id), d.id .. ", on a file or from another commit, went inline")
        end
      end
    end)
  end)
end)

describe("submit.plan fingerprint", function()
  local function fingerprint(drafts, event, body, at)
    local submit = require("lookout.core.submit")
    return submit.plan(drafts, placeable(), choice(event or "COMMENT"), body or "b", at or AT).fingerprint
  end

  local DRAFTS = { line_draft("d1", "src/a.lua", 4), line_draft("d2", "src/a.lua", 23), line_draft("d3", "src/b.lua", 1) }

  it("is 64 hex digits", function()
    truthy(fingerprint(DRAFTS):match("^%x+$") and #fingerprint(DRAFTS) == 64, fingerprint(DRAFTS))
  end)

  it("is canonical: the drafts' order does not matter", function()
    eq(fingerprint(DRAFTS), fingerprint({ DRAFTS[3], DRAFTS[1], DRAFTS[2] }))
  end)

  it("changes with the login, PR, commit, event, body and every inline thread", function()
    local base = fingerprint(DRAFTS)
    local variants = {
      login = fingerprint(DRAFTS, nil, nil, at_of("carol", 142, HEAD)),
      pr = fingerprint(DRAFTS, nil, nil, at_of("bob", 143, HEAD)),
      commit = fingerprint(DRAFTS, nil, nil, at_of("bob", 142, OLDER)),
      event = fingerprint(DRAFTS, "APPROVE"),
      body = fingerprint(DRAFTS, nil, "b "),
      thread_body = fingerprint({ DRAFTS[1], line_draft("d2", "src/a.lua", 23, { body = "other" }), DRAFTS[3] }),
      thread_line = fingerprint({ DRAFTS[1], line_draft("d2", "src/a.lua", 24), DRAFTS[3] }),
      thread_side = fingerprint({ DRAFTS[1], line_draft("d2", "src/a.lua", 23, { side = "LEFT" }), DRAFTS[3] }),
      thread_id = fingerprint({ DRAFTS[1], line_draft("d9", "src/a.lua", 23), DRAFTS[3] }),
      thread_range_end = fingerprint({ DRAFTS[1], range_draft("d2", "src/a.lua", R(23, 24)), DRAFTS[3] }),
      thread_kind = fingerprint({ DRAFTS[1], file_draft("d2", "src/a.lua", "comment d2"), DRAFTS[3] }),
      fewer = fingerprint({ DRAFTS[1], DRAFTS[3] }),
    }
    for name, fp in pairs(variants) do
      truthy(fp ~= base, name .. " left the fingerprint unchanged")
    end
    -- the path alone: the same draft id, side, line and text on another file
    truthy(
      fingerprint({ line_draft("d1", "src/a.lua", 1) }) ~= fingerprint({ line_draft("d1", "docs/new.md", 1) }),
      "thread path left the fingerprint unchanged"
    )
  end)

  it("changes with a suggestion's replacement lines alone", function()
    local function suggesting(replacement)
      return fingerprint({ suggestion_draft("s1", "src/a.lua", R(23, 24), replacement, "Call them.") })
    end
    local base = suggesting({ "new23()", "new24()" })
    for name, replacement in pairs({
      one_line_changed = { "new23()", "other24()" },
      a_line_fewer = { "new23()" },
      a_line_more = { "new23()", "new24()", "new25()" },
      none = {},
    }) do
      truthy(suggesting(replacement) ~= base, name .. " left the fingerprint unchanged")
    end
    eq(base, suggesting({ "new23()", "new24()" }), "the same replacement fingerprints alike")
  end)

  it("property: two plans fingerprint alike iff their login, PR, commit, event, body and inline threads are equal", function()
    local submit = require("lookout.core.submit")
    local lines = placeable()
    local function draft(rand)
      local path = ({ "src/a.lua", "docs/new.md" })[rand(1, 2)]
      local first = rand(1, 2)
      local kind = rand(1, 3)
      local id = "d" .. rand(1, 2)
      local body = ({ "x", "y" })[rand(1, 2)]
      return kind == 1 and line_draft(id, path, first, { body = body })
        or kind == 2 and range_draft(id, path, R(first, rand(first, 2)), { body = body })
        or file_draft(id, path, body)
    end
    local function side(rand)
      local drafts = {}
      for i = 1, rand(0, 1) do
        drafts[i] = draft(rand)
      end
      local event = ({ "COMMENT", "APPROVE" })[rand(1, 2)]
      local at = at_of(({ "bob", "carol" })[rand(1, 2)], rand(1, 2), HEAD)
      return { drafts = drafts, event = event, body = ({ "b", "c" })[rand(1, 2)], at = at }
    end
    property(function(rand)
      return { side(rand), side(rand) }
    end, function(c)
      local a, b = c[1], c[2]
      local pa = submit.plan(a.drafts, lines, choice(a.event), a.body, a.at)
      local pb = submit.plan(b.drafts, lines, choice(b.event), b.body, b.at)
      local function sent(p)
        return { p.login, p.pr, p.commit, p.event.event, p.body_final, p.inline }
      end
      eq(vim.deep_equal(sent(pa), sent(pb)), pa.fingerprint == pb.fingerprint, vim.inspect({ sent(pa), sent(pb) }))
    end)
  end)

  it("CT-7: leaves pr_id out: it names the same PR as pr", function()
    local base = fingerprint(DRAFTS, nil, nil, at_of("bob", 142, HEAD, "PR_kwDO142"))
    eq(base, fingerprint(DRAFTS, nil, nil, at_of("bob", 142, HEAD, "PR_kwDO999")))
  end)

  it("tells field boundaries apart", function()
    local a = fingerprint({}, nil, "x", at_of("ab", 1, HEAD))
    local b = fingerprint({}, nil, "x", at_of("a", 1, HEAD))
    truthy(a ~= b)
    eq(fingerprint({ file_draft("d1", "src/a.lua", "ab") }), fingerprint({ file_draft("d1", "src/a.lua", "ab") }))
    truthy(fingerprint({ file_draft("d1", "src/a.lua", "ab") }) ~= fingerprint({ file_draft("d1", "src/a.lu", "aab") }))
  end)
end)

-- match --------------------------------------------------------------------------------------------

describe("submit.match", function()
  ---The review of `reviews`, all the viewer has, that `r` posted; nil: match answers that none is.
  local function matched(r, reviews)
    local found = require("lookout.core.submit").match(r, { reviews = reviews, unread = {} })
    if found.kind == "posted" then
      return found.review
    end
    eq({ kind = "absent" }, found)
  end

  it("golden: finds the review lookout posted in a recorded my_reviews answer", function()
    local reviews = summaries_of(fixture("gh/my_reviews.json"))
    local r = record({
      event = "REQUEST_CHANGES",
      body = "Two blockers before this can merge.  \n\nsrc/config.lua:57\n```\nlocal t = {}\n```\nThis drops the compat flag.\n",
      inline_count = 3,
      started_at = epoch("2026-12-11T10:04:50Z"),
    })
    local got = matched(r, reviews)
    eq("PRR_kwDOHx7Yk86A000003", got and got.id)
  end)

  it("golden: matches nothing in the recorded answer for an attempt that never reached GitHub", function()
    local reviews = summaries_of(fixture("gh/my_reviews.json"))
    local r = record({ body = "First pass: a few nits.", inline_count = 2, started_at = epoch("2026-12-11T10:04:50Z") })
    eq(nil, matched(r, reviews), "an earlier review with the same text, on an older commit and before the window")
    eq(nil, matched(record({ event = "APPROVE", body = "", inline_count = 1, started_at = epoch("2026-12-11T10:04:50Z") }), reviews), "the pending review")
  end)

  it("maps each event to GitHub's review state", function()
    for event, state in pairs(GH_STATE) do
      local r = record({ event = event })
      eq("PRR_1", matched(r, { summary_of(r, { state = state }) }).id, event)
      local others = vim.tbl_filter(function(s)
        return s ~= state
      end, vim.tbl_values(GH_STATE))
      for _, other in ipairs(others) do
        eq(nil, matched(r, { summary_of(r, { state = other }) }), event .. " vs " .. other)
      end
      eq(nil, matched(r, { summary_of(r, { state = event }) }), "the event name itself is no state")
      eq(nil, matched(r, { summary_of(r, { state = "PENDING" }) }), "a pending review was not submitted")
    end
  end)

  it("counts a dismissed review as posted for Approve and Request changes", function()
    for _, event in ipairs({ "APPROVE", "REQUEST_CHANGES" }) do
      local r = record({ event = event })
      eq("PRR_1", matched(r, { summary_of(r, { state = "DISMISSED" }) }).id, event)
    end
    local comment = record({ event = "COMMENT" })
    eq(nil, matched(comment, { summary_of(comment, { state = "DISMISSED" }) }))
  end)

  it("needs the recorded login (any case), commit and inline count", function()
    local r = record()
    eq("PRR_1", matched(r, { summary_of(r, { author = user("BOB") }) }).id)
    eq(nil, matched(r, { summary_of(r, { author = user("carol") }) }))
    eq(nil, matched(r, { summary_of(r, { author = { kind = "unknown" } }) }))
    eq(nil, matched(r, { summary_of(r, { commit = OLDER }) }))
    eq(nil, matched(r, { summary_of(r, { commit = vim.NIL }) }))
    eq(nil, matched(r, { summary_of(r, { inline_count = 1 }) }))
  end)

  it("needs submission at or after started_at - 5 min", function()
    local r = record()
    eq("PRR_1", matched(r, { summary_of(r, { submitted_at = r.started_at - 300 }) }).id)
    eq(nil, matched(r, { summary_of(r, { submitted_at = r.started_at - 301 }) }))
    eq("PRR_1", matched(r, { summary_of(r, { submitted_at = r.started_at + 3600 }) }).id)
    eq(nil, matched(r, { summary_of(r, { submitted_at = vim.NIL }) }), "not submitted")
  end)

  it("compares bodies after normalizing line endings and trailing whitespace only", function()
    local r = record({ body = "First line  \nsecond\t\n\n" })
    for _, same in ipairs({ "First line\r\nsecond\r\n", "First line\rsecond", "First line \nsecond   \n \n" }) do
      eq("PRR_1", matched(r, { summary_of(r, { body = same }) }).id, vim.inspect(same))
    end
    for _, other in ipairs({ "First line\n\nsecond", " First line\nsecond", "First  line\nsecond", "first line\nsecond", "First line\nsecond\nthird" }) do
      eq(nil, matched(r, { summary_of(r, { body = other }) }), vim.inspect(other))
    end
  end)

  ---A record that sent `comments`, each `{ path, body }`.
  local function sent(comments)
    return record({
      body = "",
      inline_count = #comments,
      comments = vim.tbl_map(function(c)
        return { path = c[1], body = c[2] }
      end, comments),
    })
  end

  it("tells two reviews alike in all but their comments apart, whatever order GitHub lists them in", function()
    local r = sent({ { "a.lua", "nit" }, { "b.lua", "typo" } })
    local function with(...)
      return { summary_of(r, { comments = { ... } }) }
    end
    local function c(path, body, edited)
      return { path = path, body = body, edited = edited or false }
    end
    eq("PRR_1", matched(r, with(c("b.lua", "typo\r\n"), c("a.lua", "nit"))).id)
    eq(nil, matched(r, with(c("a.lua", "nit"), c("b.lua", "another"))), "another text")
    eq(nil, matched(r, with(c("a.lua", "nit"), c("c.lua", "typo"))), "another file")
    eq(nil, matched(r, with(c("a.lua", "nit"), c("a.lua", "nit"))), "one of them twice")
    eq("PRR_1", matched(r, with(c("b.lua", "typo, reworded on GitHub", true), c("a.lua", "nit"))).id, "edited since")
    eq(nil, matched(r, with(c("c.lua", "typo", true), c("a.lua", "nit"))), "edited, on another file")
    eq("PRR_1", matched(r, with(c("a.lua", "nit"))).id, "the other was not read")
  end)

  it("goes by the count alone for a record stored before it held its comments", function()
    local r = record()
    eq("PRR_1", matched(r, { summary_of(r, { comments = { { path = "a.lua", body = "any", edited = false } } }) }).id)
  end)

  it("property: a review holding what was sent is found, in any order, edited or partly unread; one text never sent loses it", function()
    property(function(rand)
      local comments = {}
      for i = 1, rand(1, 6) do
        comments[i] = { ({ "a.lua", "b.lua" })[rand(1, 2)], ({ "nit", "typo", "why?" })[rand(1, 3)] }
      end
      local r = sent(comments)
      local read = {}
      for _, c in ipairs(r.comments) do
        if rand(0, 5) > 0 then
          local edited = rand(0, 3) == 0
          table.insert(read, rand(1, #read + 1), { path = c.path, body = edited and "reworded" or c.body, edited = edited })
        end
      end
      return { record = r, read = read, spoil = rand(1, math.max(#read, 1)) }
    end, function(c)
      local s = summary_of(c.record, { comments = c.read })
      eq(s, matched(c.record, { s }))
      if c.read[c.spoil] then
        s.comments[c.spoil] = { path = "a.lua", body = "never sent", edited = false }
        eq(nil, matched(c.record, { s }))
      end
    end)
  end)

  it("returns the first match, or nil for no reviews", function()
    local r = record()
    eq(nil, matched(r, {}))
    local reviews = { summary_of(r, { id = "A", body = "x" }), summary_of(r, { id = "B" }), summary_of(r, { id = "C" }) }
    eq("B", matched(r, reviews).id)
  end)

  it("property: finds the review a record describes; changing any compared field loses it", function()
    local submit = require("lookout.core.submit")
    local breakers = {
      function(s) s.author = user(s.author.login .. "x") end,
      function(s) s.commit = OLDER end,
      function(s) s.state = s.state == "COMMENTED" and "APPROVED" or "COMMENTED" end,
      function(s) s.body = s.body .. "!" end,
      function(s) s.inline_count = s.inline_count + 1 end,
      function(s) s.submitted_at = s.submitted_at - 10000 end,
    }
    property(function(rand)
      local words = { "fix", "this", "  ", "\n", "`x`", "ok" }
      local body = {}
      for i = 1, rand(0, 6) do
        body[i] = words[rand(1, #words)]
      end
      local r = record({
        event = submit.EVENTS[rand(1, 3)],
        body = table.concat(body, " "),
        inline_count = rand(0, 9),
        started_at = rand(1700000000, 1900000000),
      })
      return { record = r, lag = rand(-300, 3600), breaker = rand(1, #breakers) }
    end, function(c)
      local s = summary_of(c.record, { submitted_at = c.record.started_at + c.lag })
      eq(s, matched(c.record, { s }))
      breakers[c.breaker](s)
      eq(nil, matched(c.record, { s }))
    end)
  end)

  it("is unsure while a review that could not be read may be it, and says how many; one read as posted decides", function()
    local submit = require("lookout.core.submit")
    local r = record()
    local before, at = { submitted_at = r.started_at - 301 }, { submitted_at = r.started_at - 300 }
    local other = summary_of(r, { body = "another" })
    eq({ kind = "unsure", unread = 2 }, submit.match(r, { reviews = { other }, unread = { before, at, {} } }))
    eq({ kind = "absent" }, submit.match(r, { reviews = { other }, unread = { before } }), "submitted before it")
    local mine = summary_of(r)
    eq({ kind = "posted", review = mine }, submit.match(r, { reviews = { mine }, unread = { at, {} } }))
  end)
end)

-- record_of and replacement ------------------------------------------------------------------------

local ID, NOW, SUBMIT_MS = "rec-2", 1765450000, 60000

---`target` with PR #142's node id, as gh_parse gives it.
local function with_id(target)
  return vim.tbl_extend("force", target, { pr = vim.tbl_extend("force", target.pr, { id = AT.pr_id }) })
end

local OPEN = with_id(open_pr(user("alice"), false))

---A head pushed after the recorded submission: no draft is written at it.
local MOVED = "5d1f0c7be2a94836f07b1ce59a3d8264c0e9ab17"

---`target` with its PR's head at `sha`.
local function with_head(target, sha)
  return vim.tbl_extend("force", target, { pr = vim.tbl_extend("force", target.pr, { head_oid = sha }) })
end

---A review document holding `drafts` live, each at rev "r-<id>".
local function doc_with(drafts)
  local items = {}
  for _, d in ipairs(drafts) do
    items[d.id] = { rev = "r-" .. d.id, at = 1765447100, deleted = false, value = d }
  end
  return { schema = 1, key = { kind = "pr", n = 142 }, drafts = items, viewed = {}, notes = {}, refused = {}, submissions = {} }
end

---The comments a record of `plan` holds.
local function sent_of(plan)
  local out = {}
  for i, t in ipairs(plan.inline) do
    out[i] = { path = t.path, body = t.body }
  end
  return out
end

---The record a first submission of `drafts` from `doc` stored: planned with `event` and `body`.
local function submitted(drafts, doc, event, body)
  local submit = require("lookout.core.submit")
  local plan = submit.plan(drafts, placeable(), choice(event), body, AT)
  local revs = {}
  for _, d in ipairs(drafts) do
    revs[d.id] = doc.drafts[d.id].rev
  end
  return record({
    event = event,
    typed = body,
    body = plan.body_final,
    inline_count = #plan.inline,
    comments = sent_of(plan),
    draft_revs = revs,
    fingerprint = plan.fingerprint,
  })
end

---A ReplacementInput with the placeable lines read, `fields` over it (vim.NIL: absent).
local function input_of(old, doc, fields)
  local input = {
    target = OPEN,
    old = old,
    viewer = old.login,
    doc = doc,
    placeable = { ok = true, value = placeable() },
    id = ID,
    now = NOW,
    submit_ms = SUBMIT_MS,
  }
  for k, v in pairs(fields or {}) do
    if v == vim.NIL then
      input[k] = nil
    else
      input[k] = v
    end
  end
  return input
end

---A reference model for AS-030: the replace steps as orchestrator/comments.lua performed them inline
---(its live_values, permitted_for, record_of and the end of its replace), restated as a
---function answering lookout.Replacement. Never derived from submit.replacement, so the two can disagree.
local oracle = {}

function oracle.live_values(section)
  local ids = vim.tbl_keys(section)
  table.sort(ids)
  local out = {}
  for _, id in ipairs(ids) do
    if not section[id].deleted then
      out[#out + 1] = section[id].value
    end
  end
  return out
end

function oracle.permitted_for(target, old)
  for _, p in ipairs(require("lookout.core.submit").allowed_events(target, old.login)) do
    if p.event == old.event then
      return p
    end
  end
  return nil
end

function oracle.record_of(id, plan, doc, started_at, submit_ms)
  local revs = {}
  for _, t in ipairs(plan.inline) do
    revs[t.draft_id] = doc.drafts[t.draft_id].rev
  end
  for _, d in ipairs(plan.to_body) do
    revs[d.id] = doc.drafts[d.id].rev
  end
  return {
    id = id,
    login = plan.login,
    pr = plan.pr,
    commit = plan.commit,
    event = plan.event.event,
    typed = plan.typed,
    body = plan.body_final,
    inline_count = #plan.inline,
    comments = sent_of(plan),
    draft_revs = revs,
    fingerprint = plan.fingerprint,
    started_at = started_at,
    settle_until = require("lookout.core.submit").settle_until(started_at, submit_ms),
  }
end

function oracle.replacement(input)
  local submit = require("lookout.core.submit")
  local old, doc = input.old, input.doc
  if input.viewer:upper() ~= old.login:upper() then
    return { kind = "other_account" }
  end
  local event = oracle.permitted_for(input.target, old)
  if not event then
    return { kind = "unofferable" }
  end
  local at = submit.review_at(input.target.pr, old.login)
  if not at.ok then
    return { kind = "unplaceable", error = at.error }
  end
  local lines = input.placeable
  if lines == nil then
    return { kind = "needs_placeable" }
  elseif not lines.ok then
    return { kind = "unplaceable", error = lines.error }
  end
  local sent = vim.tbl_filter(function(d)
    return old.draft_revs[d.id] ~= nil
  end, oracle.live_values(doc.drafts))
  local plan = submit.plan(sent, lines.value, event, old.typed, at.value)
  local new = oracle.record_of(input.id, plan, doc, input.now, input.submit_ms)
  return { kind = "replace", plan = plan, record = new, claim = { kind = "replace", expected_id = old.id, record = new } }
end

describe("submit.record_of", function()
  it("records what the plan sends, each sent draft's revision and the settle window", function()
    local submit = require("lookout.core.submit")
    local inline, to_body, unsent = line_draft("d1", "src/a.lua", 4), line_draft("d2", "src/b.lua", 9), file_draft("d3", "src/a.lua")
    local doc = doc_with({ inline, to_body, unsent })
    local plan = submit.plan({ inline, to_body }, placeable(), choice("APPROVE"), "Fine.", AT)
    eq({
      id = ID,
      login = "bob",
      pr = 142,
      commit = HEAD,
      event = "APPROVE",
      typed = "Fine.",
      body = plan.body_final,
      inline_count = 1,
      comments = { { path = "src/a.lua", body = "comment d1" } },
      draft_revs = { d1 = "r-d1", d2 = "r-d2" },
      fingerprint = plan.fingerprint,
      started_at = NOW,
      settle_until = NOW + 60 + 30,
    }, submit.record_of(ID, plan, doc, NOW, SUBMIT_MS))
  end)

  it("raises on a plan sending a draft the document lacks, inline or in the body, blaming record_of's caller", function()
    local submit = require("lookout.core.submit")
    local inline, to_body = line_draft("d1", "src/a.lua", 4), line_draft("d2", "src/b.lua", 9)
    local plan = submit.plan({ inline, to_body }, placeable(), choice("COMMENT"), "", AT)
    for missing, doc in pairs({ d1 = doc_with({ to_body }), d2 = doc_with({ inline }) }) do
      local needle = ('submit.record_of needs every draft the plan sends in doc.drafts, which lacks "%s"'):format(missing)
      raises_blaming_caller(function() local r = submit.record_of(ID, plan, doc, NOW, SUBMIT_MS) return r end, needle)
    end
  end)
end)

describe("submit.replacement", function()
  local INLINE, TO_BODY = line_draft("d1", "src/a.lua", 4), line_draft("d2", "src/b.lua", 9)
  local READ_FAILED = { kind = "local_failed", op = "merge_base", detail = "bad object" }

  it("AS-030: replaces with the sent drafts, the typed body once and the recorded event", function()
    local submit = require("lookout.core.submit")
    local later = line_draft("d3", "src/a.lua", 5)
    local doc = doc_with({ INLINE, TO_BODY, later })
    local old = submitted({ INLINE, TO_BODY }, doc, "APPROVE", "Two notes.")
    local got = submit.replacement(input_of(old, doc))
    eq("replace", got.kind)
    eq({ "d1" }, ids_of(got.plan.inline, "draft_id"))
    eq({ "d2" }, ids_of(got.plan.to_body, "id"))
    eq("Two notes.\n\nsrc/b.lua:9\n```\ncode at 9\n```\ncomment d2", got.plan.body_final)
    truthy(submit.is_permitted(got.plan.event), "the plan's event was not issued by allowed_events")
    eq(vim.tbl_extend("force", old, { id = ID, started_at = NOW, settle_until = NOW + 90 }), got.record)
    eq({ kind = "replace", expected_id = "rec-1", record = got.record }, got.claim)
  end)

  it("AS-030: sends an edited draft's new text in place of the one recorded", function()
    local submit = require("lookout.core.submit")
    local old = submitted({ INLINE, TO_BODY }, doc_with({ INLINE, TO_BODY }), "COMMENT", "Two notes.")
    local doc = doc_with({ INLINE, line_draft("d2", "src/b.lua", 9, { body = "reworded" }) })
    doc.drafts.d2.rev = "r-new"
    local got = submit.replacement(input_of(old, doc))
    eq("Two notes.\n\nsrc/b.lua:9\n```\ncode at 9\n```\nreworded", got.plan.body_final)
    eq({ d1 = "r-d1", d2 = "r-new" }, got.record.draft_revs)
  end)

  it("AS-030: leaves out a sent draft deleted since, as a tombstone or altogether, its section of the body too", function()
    local submit = require("lookout.core.submit")
    local tombstoned = doc_with({ INLINE, TO_BODY })
    local old = submitted({ INLINE, TO_BODY }, tombstoned, "COMMENT", "Two notes.")
    tombstoned.drafts.d2 = { rev = "r-gone", at = 1765447200, deleted = true }
    for _, doc in ipairs({ tombstoned, doc_with({ INLINE }) }) do
      local got = submit.replacement(input_of(old, doc))
      eq({ d1 = "r-d1" }, got.record.draft_revs)
      eq({}, got.plan.to_body)
      eq("Two notes.", got.plan.body_final)
    end
  end)

  it("AS-030: replaces on the PR's new head when it moved, with the line drafts written at the old one in the body", function()
    local submit = require("lookout.core.submit")
    local range = range_draft("d2", "src/a.lua", R(5, 6))
    local doc = doc_with({ INLINE, range })
    local old = submitted({ INLINE, range }, doc, "APPROVE", "Two notes.")
    eq({ HEAD, 2, "Two notes." }, { old.commit, old.inline_count, old.body }, "recorded at the old head, both inline")
    local got = submit.replacement(input_of(old, doc, { target = with_head(OPEN, MOVED) }))
    eq("replace", got.kind)
    eq({ MOVED, MOVED }, { got.plan.commit, got.record.commit })
    eq({}, got.plan.inline)
    eq({ "d1", "d2" }, ids_of(got.plan.to_body, "id"))
    eq(
      "Two notes.\n\nsrc/a.lua:4\n```\ncode at 4\n```\ncomment d1\n\nsrc/a.lua:5-6\n```\ncode at 5\ncode at 6\n```\ncomment d2",
      got.plan.body_final
    )
    eq({ got.plan.body_final, 0 }, { got.record.body, got.record.inline_count })
    eq(old.draft_revs, got.record.draft_revs)
  end)

  it("AS-030: the replacing record wins its claim on the document it was planned from", function()
    local submit = require("lookout.core.submit")
    local doc = doc_with({ INLINE, TO_BODY })
    local old = submitted({ INLINE, TO_BODY }, doc, "COMMENT", "x")
    doc.submissions[old.id] = { rev = "r-sub", at = NOW - 500, deleted = false, value = old }
    local got = submit.replacement(input_of(old, doc))
    local outcome = require("lookout.core.review_doc").claim(doc, got.claim, { now = NOW, rev_ids = { "r-claim" } })
    eq("claimed", outcome.kind)
    eq(got.record, outcome.doc.submissions[ID].value)
    eq(true, outcome.doc.submissions[old.id].deleted)
  end)

  it("AS-031: is unofferable when the target no longer offers the recorded event, whatever else is wrong", function()
    local submit = require("lookout.core.submit")
    local doc = doc_with({ INLINE })
    -- the PRs carry no node id either: the event is decided first
    for name, target in pairs({
      merged = merged_pr(user("alice")),
      closed = closed_pr(user("alice")),
      own = open_pr(user("bob"), true),
    }) do
      for _, event in ipairs({ "APPROVE", "REQUEST_CHANGES" }) do
        local old = submitted({ INLINE }, doc, event, "x")
        for _, read in ipairs({ vim.NIL, { ok = false, error = READ_FAILED }, { ok = true, value = placeable() } }) do
          eq({ kind = "unofferable" }, submit.replacement(input_of(old, doc, { target = target, placeable = read })), name .. " " .. event)
        end
      end
    end
  end)

  it("AS-031: is other_account when gh is logged in as someone else than the review was written as, whatever else is wrong; the login's case does not matter", function()
    local submit = require("lookout.core.submit")
    local doc = doc_with({ INLINE })
    local old = submitted({ INLINE }, doc, "APPROVE", "x")
    for _, target in ipairs({ OPEN, merged_pr(user("alice")) }) do
      for _, read in ipairs({ vim.NIL, { ok = false, error = READ_FAILED }, { ok = true, value = placeable() } }) do
        eq({ kind = "other_account" }, submit.replacement(input_of(old, doc, { viewer = "carol", target = target, placeable = read })))
      end
    end
    eq("replace", submit.replacement(input_of(old, doc, { viewer = "BOB" })).kind)
  end)

  it("still replaces a Comment on a merged or closed PR", function()
    local submit = require("lookout.core.submit")
    local doc = doc_with({ INLINE })
    local old = submitted({ INLINE }, doc, "COMMENT", "x")
    for _, target in ipairs({ merged_pr(user("alice")), closed_pr(user("alice")) }) do
      eq("replace", submit.replacement(input_of(old, doc, { target = with_id(target) })).kind, target.kind)
    end
  end)

  it("AS-032: is unplaceable with the error of the failed read", function()
    local submit = require("lookout.core.submit")
    local doc = doc_with({ INLINE })
    local old = submitted({ INLINE }, doc, "COMMENT", "x")
    local got = submit.replacement(input_of(old, doc, { placeable = { ok = false, error = READ_FAILED } }))
    eq({ kind = "unplaceable", error = READ_FAILED }, got)
  end)

  it("AS-032: is unplaceable with review_at's error on a PR without a node id, read or not", function()
    local submit = require("lookout.core.submit")
    local doc = doc_with({ INLINE })
    local old = submitted({ INLINE }, doc, "COMMENT", "x")
    local target = open_pr(user("alice"), false)
    local want = { kind = "unplaceable", error = submit.review_at(target.pr, "bob").error }
    for _, read in ipairs({ vim.NIL, { ok = false, error = READ_FAILED }, { ok = true, value = placeable() } }) do
      eq(want, submit.replacement(input_of(old, doc, { target = target, placeable = read })))
    end
  end)

  it("asks for the placeable lines when the event is still offered and they were not read", function()
    local submit = require("lookout.core.submit")
    local doc = doc_with({ INLINE })
    local old = submitted({ INLINE }, doc, "APPROVE", "x")
    eq({ kind = "needs_placeable" }, submit.replacement(input_of(old, doc, { placeable = vim.NIL })))
  end)

  ---A document of up to 6 drafts, a record of some of them, and the document as it may stand since: a
  ---sent draft edited, tombstoned or gone.
  local function random_case(rand)
    local submit = require("lookout.core.submit")
    local paths = { "src/a.lua", "docs/new.md", "img.png", "src/b.lua" }
    local all, sent = {}, {}
    for i = 1, rand(0, 6) do
      local id, path, first = "d" .. i, paths[rand(1, #paths)], rand(1, 30)
      local opts = { side = rand(0, 1) == 1 and "LEFT" or "RIGHT", commit = rand(0, 5) == 0 and OLDER or HEAD }
      local kind = rand(1, 4)
      all[i] = kind == 1 and line_draft(id, path, first, opts)
        or kind == 2 and range_draft(id, path, R(first, first + rand(0, 3)), opts)
        or kind == 3 and suggestion_draft(id, path, R(first, first), { "better" }, "", opts.commit)
        or file_draft(id, path)
      if rand(0, 3) > 0 then
        sent[#sent + 1] = all[i]
      end
    end
    local doc = doc_with(all)
    local body = ({ "", "Overall fine.", "a\n\nb", "ends\n\n" })[rand(1, 4)]
    local old = submitted(sent, doc, submit.EVENTS[rand(1, 3)], body)
    local since = vim.deepcopy(doc)
    for _, d in ipairs(sent) do
      local fate = rand(1, 10)
      if fate == 1 then
        since.drafts[d.id] = { rev = "r-gone", at = NOW, deleted = true }
      elseif fate == 2 then
        since.drafts[d.id] = nil
      elseif fate == 3 then
        since.drafts[d.id].rev, since.drafts[d.id].value.body = "r-new", "reworded"
      end
    end
    return { old = old, doc = doc, since = since }
  end

  it("AS-030: property: every answer, record and plan is the reference model's, and no input changes", function()
    local submit = require("lookout.core.submit")
    local targets = {
      OPEN,
      with_id(open_pr(user("bob"), true)),
      with_id(merged_pr(user("alice"))),
      with_id(closed_pr(user("alice"))),
      open_pr(user("alice"), false),
    }
    -- unmoved, pushed to, or force-pushed back to the commit some drafts were written at
    local heads = { HEAD, MOVED, OLDER }
    local reads = { vim.NIL, { ok = false, error = READ_FAILED }, { ok = true, value = placeable() }, { ok = true, value = {} } }
    property(function(rand)
      local case = random_case(rand)
      local target = with_head(rand(0, 1) == 1 and OPEN or targets[rand(1, #targets)], heads[rand(1, #heads)])
      local viewer = ({ "bob", "Bob", "bob", "bob", "carol" })[rand(1, 5)]
      return input_of(case.old, case.since, { viewer = viewer, target = target, placeable = reads[rand(1, #reads)], submit_ms = rand(0, 90000) })
    end, function(input)
      local before = vim.deepcopy(input)
      local got = submit.replacement(input)
      eq(oracle.replacement(input), got)
      eq(before, input, "the input changed")
    end)
  end)

  it("property: with the drafts unchanged, a replacement sends what was recorded, however often it is taken", function()
    local submit = require("lookout.core.submit")
    property(random_case, function(case)
      local first = submit.replacement(input_of(case.old, case.doc))
      eq(case.old.fingerprint, first.record.fingerprint)
      eq(case.old.draft_revs, first.record.draft_revs)
      local second = submit.replacement(input_of(first.record, case.doc, { id = "rec-3" }))
      eq(first.plan, second.plan)
      eq(ID, second.claim.expected_id)
    end)
  end)
end)
