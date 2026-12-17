-- core/gh_mutation: the GraphQL mutations lookout sends (AD-8, FR-055, NFR-013, INV-2).
--
-- Each builder returns the one gh process gh_query.graphql encodes: `gh api graphql --hostname <host>
-- --input -` with { query, variables, operationName } on stdin. Every input travels in `variables`, so
-- any string (`@x`, `true`, `123`, `null` included) decodes from the stdin JSON byte-equal and nothing
-- is spliced into a document. The operation names and variables are the contract the stand-in gh keys
-- on (types/submit.lua, the CT-9, CT-10 and CT-12 headers):
--   LookoutAddPullRequestReview             { pullRequestId, commitOID, event, body, threads }
--   LookoutAddPullRequestReviewThreadReply  { threadId, body }
--   LookoutResolveReviewThread              { threadId }
--   LookoutUnresolveReviewThread            { threadId }
-- submit_review(host, plan) takes only the plan's PermittedEvent (the owned rule of core/submit.lua): a
-- value built by hand, copied or edited after issue raises. It sends the plan's `pr_id` as pullRequestId;
-- a PR without a node id is refused locally by submit.review_at before any plan or request exists, so a
-- pr_id that is not a non-empty string raises here, as submit.plan refuses one. The plan's commit, final
-- body and inline threads are trusted as
-- submit.plan built them. INV-2: the module reaches nothing but gh_query and submit, so no relay or
-- agent input can reach it.

local function m()
  return require("lookout.core.gh_mutation")
end

local function submit()
  return require("lookout.core.submit")
end

local HOST = "github.com"
local GHE = "ghe.example.com"
local ARGV = { "api", "graphql", "--hostname", HOST, "--input", "-" }
local HEAD = "23889e29b8536efb736f5f379d085dbb9c8cc6ae"
local PR_ID = "PR_kwDOAbCd1M5xYz"
local VIEWER = "octocat"
local FILE = "src/auth.lua"

---An open PR alice wrote, so the viewer may submit every event.
local OPEN_PR = { kind = "open_pr", pr = { author = { kind = "user", login = "alice" }, viewer_is_author = false } }
---The viewer's own PR: Comment only.
local OWN_PR = { kind = "open_pr", pr = { author = { kind = "user", login = VIEWER }, viewer_is_author = true } }

local gq = require("core.support.graphql")
local ENCODING_CASES = gq.ENCODING_CASES
local body_of, has_word, assert_fields, declared = gq.body_of, gq.has_word, gq.assert_fields, gq.declared
local balanced, sorted_keys, any_string, any_host = gq.balanced, gq.sorted_keys, gq.any_string, gq.host
local raises = gq.raiser(m)

---The PermittedEvent allowed_events issues for `event` on `target`.
local function permitted(event, target)
  for _, p in ipairs(submit().allowed_events(target or OPEN_PR, VIEWER)) do
    if p.event == event then
      return p
    end
  end
  error("not offered: " .. event)
end

-- Drafts and plans ---------------------------------------------------------------------------------------

local function line_draft(id, line, side, body)
  return { kind = "line", id = id, path = FILE, side = side, commit = HEAD, line = line, snapshot = { "x" }, body = body }
end

local function range_draft(id, first, last, side, body)
  return {
    kind = "range", id = id, path = FILE, side = side, commit = HEAD, range = { first = first, last = last },
    snapshot = { "x" }, body = body,
  }
end

local function file_draft(id, body)
  return { kind = "file", id = id, path = FILE, side = "RIGHT", commit = HEAD, body = body }
end

---Every line 1-100 of FILE is placeable on both sides, so every line draft goes inline.
local function placeable_all()
  local sides = { LEFT = {}, RIGHT = {} }
  for l = 1, 100 do
    sides.LEFT[l], sides.RIGHT[l] = true, true
  end
  return { [FILE] = sides }
end

---`plan` with its PR node id set to `pr_id` (nil: none, which only a defect can give), as a new table
---holding the same PermittedEvent.
local function with_pr_id(plan, pr_id)
  local copy = vim.tbl_extend("force", {}, plan)
  copy.pr_id = pr_id
  return copy
end

---The plan of `drafts` on PR 142 at HEAD, whose node id is PR_ID.
local function plan_of(drafts, event, body)
  local at = { login = VIEWER, pr = 142, commit = HEAD, pr_id = PR_ID }
  return submit().plan(drafts, placeable_all(), event or permitted("COMMENT"), body or "", at)
end

-- Random inputs ------------------------------------------------------------------------------------------

---Any PR node id a plan can carry: a non-empty byte string (submit.review_at refuses a PR without one).
local function any_pr_id(rand)
  local id = any_string(rand)
  return id ~= "" and id or "@"
end

---Any repository path a draft can carry (path.repo_path accepts it): one to three segments of any bytes
---but a control or `/`, none of them `.` or `..` or starting with `-`; often an encoding case that is one.
local function any_repo_path(rand)
  if rand(1, 3) == 1 then
    local cases = vim.tbl_filter(function(s)
      return require("lookout.core.path").repo_path(s).ok
    end, ENCODING_CASES)
    return cases[rand(1, #cases)]
  end
  local segments = {}
  for s = 1, rand(1, 3) do
    local out = {}
    for i = 1, rand(1, 12) do
      local b = rand(32, 255)
      out[i] = (b == 47 or b == 127 or (b >= 128 and b <= 159)) and "x" or string.char(b)
    end
    local seg = table.concat(out)
    segments[s] = (seg == "." or seg == ".." or seg:sub(1, 1) == "-") and ("_" .. seg) or seg
  end
  return table.concat(segments, "/")
end

-- Thread replies and resolution ----------------------------------------------------------------------------

describe("gh_mutation.reply", function()
  it("is LookoutAddPullRequestReviewThreadReply { threadId, body } on gh api graphql --input -", function()
    local req = m().reply(HOST, "PRRT_open", "thanks, done")
    eq(ARGV, req.argv)
    local body = body_of(req)
    eq("LookoutAddPullRequestReviewThreadReply", body.operationName)
    eq({ threadId = "PRRT_open", body = "thanks, done" }, body.variables)
    truthy(body.query:find("^mutation LookoutAddPullRequestReviewThreadReply"), "a named mutation: " .. body.query)
    truthy(
      body.query:find("addPullRequestReviewThreadReply%(input:%s*{%s*pullRequestReviewThreadId:%s*%$threadId,%s*body:%s*%$body%s*}%)"),
      "the reply input from variables: " .. body.query
    )
    assert_fields(body.query, { "comment", "id", "databaseId", "author", "login", "body", "createdAt", "url" }, "the reply")
  end)

  it("runs on the host it is given (GitHub Enterprise)", function()
    eq({ "api", "graphql", "--hostname", GHE, "--input", "-" }, m().reply(GHE, "PRRT_x", "y").argv)
  end)

  it("raises on a thread id or body that is not a string (caller defects)", function()
    raises(function(mod)
      mod.reply(HOST, nil, "body")
    end, "thread id")
    raises(function(mod)
      mod.reply(HOST, 7, "body")
    end, "thread id")
    raises(function(mod)
      mod.reply(HOST, "PRRT_x", nil)
    end, "body")
  end)
end)

describe("gh_mutation.set_resolved", function()
  it("resolving is LookoutResolveReviewThread { threadId }, answering the thread's GitHub state", function()
    local req = m().set_resolved(HOST, "PRRT_open", true)
    eq(ARGV, req.argv)
    local body = body_of(req)
    eq("LookoutResolveReviewThread", body.operationName)
    eq({ threadId = "PRRT_open" }, body.variables)
    truthy(body.query:find("resolveReviewThread%(input:%s*{%s*threadId:%s*%$threadId%s*}%)"), "resolve input: " .. body.query)
    truthy(not has_word(body.query, "unresolveReviewThread"), "resolves, not unresolves: " .. body.query)
    truthy(body.query:find("thread%s*{%s*id%s+isResolved%s*}"), "thread { id isResolved }: " .. body.query)
  end)

  it("unresolving is LookoutUnresolveReviewThread { threadId }, answering the thread's GitHub state", function()
    local body = body_of(m().set_resolved(HOST, "PRRT_resolved", false))
    eq("LookoutUnresolveReviewThread", body.operationName)
    eq({ threadId = "PRRT_resolved" }, body.variables)
    truthy(body.query:find("unresolveReviewThread%(input:%s*{%s*threadId:%s*%$threadId%s*}%)"), "unresolve input: " .. body.query)
    truthy(body.query:find("thread%s*{%s*id%s+isResolved%s*}"), "thread { id isResolved }: " .. body.query)
  end)

  it("raises on a thread id that is not a string, or a resolved flag that is not a boolean", function()
    raises(function(mod)
      mod.set_resolved(HOST, 1, true)
    end, "thread id")
    for _, bad in ipairs({ "true", 1, vim.NIL }) do
      raises(function(mod)
        mod.set_resolved(HOST, "PRRT_x", bad)
      end, "resolved")
    end
  end)
end)

-- Submitting a review ---------------------------------------------------------------------------------------

describe("gh_mutation.submit_review", function()
  it("is LookoutAddPullRequestReview { pullRequestId, commitOID, event, body, threads } from the plan", function()
    local plan = plan_of({ line_draft("d1", 12, "RIGHT", "nit") }, permitted("COMMENT"), "Looks good")
    local req = m().submit_review(HOST, plan)
    eq(ARGV, req.argv)
    local body = body_of(req)
    eq("LookoutAddPullRequestReview", body.operationName)
    eq({ "body", "commitOID", "event", "pullRequestId", "threads" }, sorted_keys(body.variables))
    eq(PR_ID, body.variables.pullRequestId)
    eq(HEAD, body.variables.commitOID)
    eq("COMMENT", body.variables.event)
    eq("Looks good", body.variables.body)
    eq({ { path = FILE, body = "nit", line = 12, side = "RIGHT" } }, body.variables.threads)
    truthy(body.query:find("^mutation LookoutAddPullRequestReview%("), "a named mutation: " .. body.query)
    local input = body.query:match("addPullRequestReview%(input:%s*(%b{})%)")
    truthy(input, "addPullRequestReview(input: { ... }): " .. body.query)
    for _, field in ipairs({ "pullRequestId", "commitOID", "event", "body", "threads" }) do
      truthy(input:find(field .. ":%s*%$" .. field), ("%s from $%s: %s"):format(field, field, input))
    end
    assert_fields(body.query, {
      "pullRequestReview", "id", "author", "login", "state", "body", "submittedAt", "commit", "oid", "comments",
      "totalCount",
    }, "the posted review")
  end)

  it("sends the event the PermittedEvent carries: an Approve where allowed_events offered one", function()
    local approve = permitted("APPROVE")
    eq("APPROVE", body_of(m().submit_review(HOST, plan_of({}, approve))).variables.event)
    local changes = permitted("REQUEST_CHANGES")
    eq("REQUEST_CHANGES", body_of(m().submit_review(HOST, plan_of({}, changes, "fix it"))).variables.event)
  end)

  it("sends each inline thread in plan order: a line, a range with its start, a suggestion, a file", function()
    local suggestion = {
      kind = "suggestion", id = "d3", path = FILE, commit = HEAD, range = { first = 40, last = 41 },
      snapshot = { "a", "b" }, replacement = { "c" }, body = "try this",
    }
    local plan = plan_of({
      file_draft("d4", "whole file"),
      line_draft("d1", 7, "LEFT", "old side"),
      suggestion,
      range_draft("d2", 20, 23, "RIGHT", "this block"),
    })
    local threads = body_of(m().submit_review(HOST, plan)).variables.threads
    eq({
      { path = FILE, body = "old side", line = 7, side = "LEFT" },
      { path = FILE, body = "this block", line = 23, side = "RIGHT", startLine = 20, startSide = "RIGHT" },
      { path = FILE, body = plan.inline[3].body, line = 41, side = "RIGHT", startLine = 40, startSide = "RIGHT" },
      { path = FILE, body = "whole file", subjectType = "FILE" },
    }, threads)
    truthy(plan.inline[3].body:find("```suggestion", 1, true), "the suggestion block rides in its body")
  end)

  it("a range of one line is sent as a line, with no start", function()
    local threads = body_of(m().submit_review(HOST, plan_of({ range_draft("d1", 9, 9, "RIGHT", "here") }))).variables.threads
    eq({ { path = FILE, body = "here", line = 9, side = "RIGHT" } }, threads)
  end)

  it("sends the plan's final body, drafts that cannot go inline included, and threads as a JSON array", function()
    local outside = { kind = "line", id = "d9", path = "elsewhere.lua", side = "RIGHT", commit = HEAD, line = 3, snapshot = { "q" }, body = "off diff" }
    local plan = plan_of({ outside }, permitted("COMMENT"), "Summary")
    local req = m().submit_review(HOST, plan)
    local vars = body_of(req).variables
    eq(plan.body_final, vars.body)
    truthy(vars.body:find("elsewhere.lua:3", 1, true), "the body-bound draft: " .. vars.body)
    truthy(req.stdin:find('"threads":[]', 1, true), "threads is an empty array: " .. req.stdin)
  end)

  it("refuses an event not issued by allowed_events: by hand, copied, or changed after issue", function()
    local plan = plan_of({ line_draft("d1", 1, "RIGHT", "x") }, permitted("COMMENT", OWN_PR))
    local changed = permitted("COMMENT", OWN_PR)
    changed.event = "APPROVE"
    for name, forged in pairs({
      by_hand = { event = "APPROVE", permitted = true },
      copied = vim.deepcopy(permitted("COMMENT")),
      changed = changed,
      missing = vim.NIL,
      text = "COMMENT",
    }) do
      local forged_plan = vim.tbl_extend("force", {}, plan, { event = forged })
      local ok, e = pcall(m().submit_review, HOST, forged_plan)
      eq(false, ok, name .. ": submit_review accepted it")
      truthy(tostring(e):find("PermittedEvent", 1, true), name .. ": " .. tostring(e))
    end
    eq("COMMENT", body_of(m().submit_review(HOST, plan)).variables.event)
  end)

  it("raises on an inline thread kind outside the closed set (no plan builds one)", function()
    local plan = plan_of({ line_draft("d1", 1, "RIGHT", "x") })
    local odd = vim.tbl_extend("force", {}, plan, { inline = { vim.tbl_extend("force", {}, plan.inline[1], { kind = "hunk" }) } })
    raises(function(mod)
      mod.submit_review(HOST, odd)
    end, "InlineThread kind")
  end)

  it("sends the plan's pr_id as pullRequestId, and nothing else names the PR", function()
    local plan = with_pr_id(plan_of({}), "PR_other")
    local vars = body_of(m().submit_review(HOST, plan)).variables
    eq("PR_other", vars.pullRequestId)
    eq({ "body", "commitOID", "event", "pullRequestId", "threads" }, sorted_keys(vars))
  end)

  it("raises on a plan without a pr_id, never sending a review that omits the required pullRequestId", function()
    local plan = with_pr_id(plan_of({ line_draft("d1", 3, "RIGHT", "x") }), nil)
    raises(function(mod)
      mod.submit_review(HOST, plan)
    end, "pull request id")
  end)

  it("raises on a pr_id that is not a non-empty string (caller defect)", function()
    for _, bad in ipairs({ 142, true, vim.NIL, {}, "" }) do
      local plan = with_pr_id(plan_of({}), bad)
      raises(function(mod)
        mod.submit_review(HOST, plan)
      end, "pull request id")
    end
  end)

  ---`plan` with `fields` replaced: a hand-built or stale plan, never one submit.plan makes.
  local function forged(plan, fields)
    return vim.tbl_extend("force", {}, plan, fields)
  end

  ---`plan` whose first inline thread has `fields` replaced.
  local function forged_thread(plan, fields)
    return forged(plan, { inline = { vim.tbl_extend("force", {}, plan.inline[1], fields) } })
  end

  it("raises on a plan whose commit is not a full object id, never sending it as commitOID", function()
    for _, bad in ipairs({ "main", HEAD:sub(1, 12), "", 42, vim.NIL }) do
      raises(function(mod)
        mod.submit_review(HOST, forged(plan_of({}), { commit = bad }))
      end, "commit")
    end
  end)

  it("raises on a plan whose final body is not a string", function()
    for _, bad in ipairs({ 42, true, vim.NIL, {} }) do
      raises(function(mod)
        mod.submit_review(HOST, forged(plan_of({}), { body_final = bad }))
      end, "body")
    end
  end)

  it("raises on an inline thread whose path is not a repository path, for either kind", function()
    for _, plan in ipairs({ plan_of({ line_draft("d1", 3, "RIGHT", "x") }), plan_of({ file_draft("d1", "x") }) }) do
      for _, bad in ipairs({ "", "/etc/passwd", "../up", "a//b", "-flag", "a\nb", 7 }) do
        raises(function(mod)
          mod.submit_review(HOST, forged_thread(plan, { path = bad }))
        end, "path")
      end
    end
  end)

  it("raises on a lines thread whose range is not 1 <= first <= last", function()
    local plan = plan_of({ range_draft("d1", 2, 4, "RIGHT", "x") })
    for _, bad in ipairs({ { first = 0, last = 1 }, { first = 5, last = 4 }, { first = 1.5, last = 2 }, { first = 1 }, "1-2" }) do
      raises(function(mod)
        mod.submit_review(HOST, forged_thread(plan, { range = bad }))
      end, "range")
    end
  end)

  it("raises on a lines thread whose side is not LEFT or RIGHT, and on a thread body that is not a string", function()
    local plan = plan_of({ line_draft("d1", 3, "RIGHT", "x") })
    for _, bad in ipairs({ "right", "BOTH", 1 }) do
      raises(function(mod)
        mod.submit_review(HOST, forged_thread(plan, { side = bad }))
      end, "side")
    end
    raises(function(mod)
      mod.submit_review(HOST, forged_thread(plan, { body = 42 }))
    end, "body")
    raises(function(mod)
      mod.submit_review(HOST, forged_thread(plan_of({ file_draft("d1", "x") }), { body = false }))
    end, "body")
  end)

  it("sends the commit and every thread exactly as submit.plan built them", function()
    local plan = plan_of({ range_draft("d1", 2, 4, "LEFT", "r"), file_draft("d2", "f") })
    local vars = body_of(m().submit_review(HOST, plan)).variables
    eq(HEAD, vars.commitOID)
    eq({
      { path = FILE, body = "r", line = 4, side = "LEFT", startLine = 2, startSide = "LEFT" },
      { path = FILE, body = "f", subjectType = "FILE" },
    }, vars.threads)
  end)
end)

-- The encoding, reused (OWN-2) --------------------------------------------------------------------------------

describe("gh_mutation: every mutation through gh_query's one encoding", function()
  local function every(mod)
    return {
      mod.reply(HOST, "PRRT_a", "b"),
      mod.set_resolved(HOST, "PRRT_a", true),
      mod.set_resolved(HOST, "PRRT_a", false),
      mod.submit_review(HOST, plan_of({ range_draft("d1", 2, 4, "LEFT", "r"), file_draft("d2", "f") })),
    }
  end

  it("every document is a well formed named mutation that declares exactly the variables it is sent", function()
    for _, req in ipairs(every(m())) do
      local body = body_of(req)
      truthy(balanced(body.query), "balanced braces: " .. body.query)
      truthy(body.query:find("^mutation Lookout"), "a named mutation: " .. body.query)
      eq(sorted_keys(body.variables), declared(body.query), body.operationName .. " declares its variables")
    end
  end)

  it("raises on a host that could read as an option", function()
    raises(function(mod)
      mod.reply("-x", "PRRT_a", "b")
    end, "host")
    raises(function(mod)
      mod.set_resolved("--hostname", "PRRT_a", true)
    end, "host")
    raises(function(mod)
      mod.submit_review("a b", plan_of({}))
    end, "host")
  end)

  it("property: any string decodes from the stdin JSON byte-equal, and no input reaches a document", function()
    local mod = m()
    local base = {}
    for _, req in ipairs(every(mod)) do
      local body = body_of(req)
      base[body.operationName] = body.query
    end
    property(function(rand)
      return {
        host = any_host(rand),
        thread = any_string(rand),
        pr_id = any_pr_id(rand),
        reply = any_string(rand),
        review = any_string(rand),
        line_body = any_string(rand),
        file_body = any_string(rand),
        path = any_repo_path(rand),
        resolved = rand(1, 2) == 1,
      }
    end, function(c)
      local reply = mod.reply(c.host, c.thread, c.reply)
      local toggle = mod.set_resolved(c.host, c.thread, c.resolved)
      local drafts = {
        { kind = "line", id = "d1", path = c.path, side = "RIGHT", commit = HEAD, line = 5, snapshot = {}, body = c.line_body },
        { kind = "file", id = "d2", path = c.path, side = "RIGHT", commit = HEAD, body = c.file_body },
      }
      local placeable = { [c.path] = { LEFT = {}, RIGHT = { [5] = true } } }
      local at = { login = VIEWER, pr = 1, commit = HEAD, pr_id = c.pr_id }
      local plan = submit().plan(drafts, placeable, permitted("COMMENT"), c.review, at)
      local review = mod.submit_review(c.host, plan)
      for _, req in ipairs({ reply, toggle, review }) do
        local body = body_of(req)
        eq({ "api", "graphql", "--hostname", c.host, "--input", "-" }, req.argv)
        eq(base[body.operationName], body.query, body.operationName .. " is the same constant")
      end
      eq({ threadId = c.thread, body = c.reply }, body_of(reply).variables)
      eq({ threadId = c.thread }, body_of(toggle).variables)
      local vars = body_of(review).variables
      eq(c.pr_id, vars.pullRequestId)
      eq(c.review, vars.body)
      eq({
        { path = c.path, body = c.line_body, line = 5, side = "RIGHT" },
        { path = c.path, body = c.file_body, subjectType = "FILE" },
      }, vars.threads)
    end)
  end)

  it("property: the builders leave the plan as they found it", function()
    local mod = m()
    property(function(rand)
      local first = rand(1, 50)
      return { first = first, last = first + rand(0, 5), body = any_string(rand), review = any_string(rand) }
    end, function(c)
      local plan = plan_of({ range_draft("d1", c.first, c.last, "LEFT", c.body), file_draft("d2", c.body) }, permitted("COMMENT"), c.review)
      local event = plan.event
      local before = vim.deepcopy(plan)
      mod.submit_review(HOST, plan)
      eq(before, vim.deepcopy(plan), "the plan is unchanged")
      truthy(rawequal(event, plan.event) and submit().is_permitted(plan.event), "the PermittedEvent is untouched")
    end)
  end)
end)

-- INV-2: nothing from agents ---------------------------------------------------------------------------------

describe("INV-2: gh_mutation reaches nothing but gh_query, submit and the path parsers", function()
  it("requires only lookout.core.gh_query, lookout.core.path and lookout.core.submit, each by a literal name", function()
    m() -- the module loads
    -- every spelling of require (require "x", pcall(require, "x") too), read from the tokens
    local source = require("architecture.source")
    local names = {}
    for _, r in ipairs(source.requires(source.tokenize(source.read("lua/lookout/core/gh_mutation.lua")))) do
      truthy(r.name, ("a require by a computed name on line %d"):format(r.line))
      names[#names + 1] = r.name
    end
    table.sort(names)
    eq({ "lookout.core.gh_query", "lookout.core.path", "lookout.core.submit" }, names)
  end)
end)
