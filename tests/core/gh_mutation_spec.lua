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
-- pr_id that is not a non-empty string raises here, as submit.plan refuses one. It checks the
-- rest of the plan too, and raises unless the commit is a full object id, the final body a string and each
-- inline thread's kind, path, body, side and line range well formed (the module's header lists each rule).
-- The module also classifies what a mutation's gh run answered (FR-005): how it ended, GitHub's refusal,
-- the review or comment it posted, and what a reply or resolve answers its caller (thread_outcome), where
-- an unknown outcome always says GitHub may have done it.
-- INV-2: the module requires only gh_query, submit, path, gh_parse, result and time, all pure core, so no
-- relay or agent input can reach it.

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
  local snapshot = {}
  for i = 1, last - first + 1 do
    snapshot[i] = "x"
  end
  return {
    kind = "range", id = id, path = FILE, side = side, commit = HEAD, range = { first = first, last = last },
    snapshot = snapshot, body = body,
  }
end

local function file_draft(id, body)
  return { kind = "file", id = id, path = FILE, side = "RIGHT", commit = HEAD, body = body }
end

---Every line 1-100 of FILE is placeable on both sides, the base side's all "x" as the drafts quote them, so every
---line draft goes inline.
local function placeable_all()
  local sides = { LEFT = {}, RIGHT = {} }
  for l = 1, 100 do
    sides.LEFT[l], sides.RIGHT[l] = "x", true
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

  it("sends each inline thread in plan order: a line, a range with its start, a suggestion", function()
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
    }, threads)
    truthy(plan.inline[3].body:find("```suggestion", 1, true), "the suggestion block rides in its body")
  end)

  it("ADR-0033: sends a comment on a whole file in the body, for GitHub's review takes none as a thread", function()
    local vars = body_of(m().submit_review(HOST, plan_of({ file_draft("d4", "whole file") }, nil, "Summary"))).variables
    eq({ {}, ("Summary\n\n%s\nwhole file"):format(FILE) }, { vars.threads, vars.body })
  end)

  -- GitHub refuses the whole review for one field it does not know, and a stand-in for gh takes any: these are
  -- the input fields of its public GraphQL schema (docs.github.com/graphql/reference/input-objects).
  it("names only fields GitHub's AddPullRequestReviewInput and DraftPullRequestReviewThread have", function()
    local REVIEW = { "clientMutationId", "pullRequestId", "commitOID", "body", "event", "comments", "threads" }
    local THREAD = { "path", "line", "side", "startLine", "startSide", "body" }
    local plan = plan_of({
      line_draft("d1", 7, "LEFT", "a line"),
      range_draft("d2", 20, 23, "RIGHT", "a range"),
      file_draft("d3", "a file"),
      { kind = "suggestion", id = "d4", path = FILE, commit = HEAD, range = { first = 40, last = 41 }, snapshot = { "a", "b" }, replacement = { "c" }, body = "" },
    })
    local sent = body_of(m().submit_review(HOST, plan))
    local input = assert(sent.query:match("addPullRequestReview%(input: (%b{})%)"), sent.query)
    for field in input:gmatch("([%w_]+):") do
      truthy(vim.tbl_contains(REVIEW, field), "AddPullRequestReviewInput has no " .. field)
    end
    eq(3, #sent.variables.threads)
    for _, t in ipairs(sent.variables.threads) do
      for field in pairs(t) do
        truthy(vim.tbl_contains(THREAD, field), "DraftPullRequestReviewThread has no " .. field)
      end
    end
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

  it("raises on an inline thread whose path is not a repository path", function()
    local plan = plan_of({ line_draft("d1", 3, "RIGHT", "x") })
    for _, bad in ipairs({ "", "/etc/passwd", "../up", "a//b", "-flag", "a\nb", 7 }) do
      raises(function(mod)
        mod.submit_review(HOST, forged_thread(plan, { path = bad }))
      end, "path")
    end
  end)

  it("raises on an inline thread whose range is not 1 <= first <= last", function()
    local plan = plan_of({ range_draft("d1", 2, 4, "RIGHT", "x") })
    for _, bad in ipairs({ { first = 0, last = 1 }, { first = 5, last = 4 }, { first = 1.5, last = 2 }, { first = 1 }, "1-2" }) do
      raises(function(mod)
        mod.submit_review(HOST, forged_thread(plan, { range = bad }))
      end, "range")
    end
  end)

  it("raises on an inline thread whose side is not LEFT or RIGHT, and on a thread body that is not a string", function()
    local plan = plan_of({ line_draft("d1", 3, "RIGHT", "x") })
    for _, bad in ipairs({ "right", "BOTH", 1 }) do
      raises(function(mod)
        mod.submit_review(HOST, forged_thread(plan, { side = bad }))
      end, "side")
    end
    raises(function(mod)
      mod.submit_review(HOST, forged_thread(plan, { body = 42 }))
    end, "body")
  end)

  it("blames submit_review's caller for every malformed field of a plan", function()
    local lines = plan_of({ range_draft("d1", 2, 4, "RIGHT", "x") })
    local plans = {
      ["event"] = forged(lines, { event = { event = "COMMENT" } }),
      ["pull request id"] = forged(lines, { pr_id = "" }),
      ["commit"] = forged(lines, { commit = "main" }),
      ["final body"] = forged(lines, { body_final = 42 }),
      ["side"] = forged_thread(lines, { side = "BOTH" }),
      ["range"] = forged_thread(lines, { range = { first = 5, last = 4 } }),
      ["thread's path"] = forged_thread(lines, { path = "../up" }),
      ["thread's body"] = forged_thread(lines, { body = 42 }),
    }
    local misblamed = {}
    for what, plan in pairs(plans) do
      local here
      local ok, e = pcall(function()
        here = debug.getinfo(1, "Sl")
        local req = m().submit_review(HOST, plan) -- the line after `here`; not a tail call, which would drop this frame
        return req
      end)
      eq(false, ok, what)
      truthy(e:find(what, 1, true), what .. ": " .. e)
      local caller = ("%s:%d: "):format(here.short_src, here.currentline + 1)
      if e:sub(1, #caller) ~= caller then
        misblamed[what] = e
      end
    end
    eq({}, misblamed)
  end)

  it("sends the commit and every thread exactly as submit.plan built them", function()
    local plan = plan_of({ range_draft("d1", 2, 4, "LEFT", "r"), line_draft("d2", 6, "RIGHT", "l") })
    local vars = body_of(m().submit_review(HOST, plan)).variables
    eq(HEAD, vars.commitOID)
    eq({
      { path = FILE, body = "r", line = 4, side = "LEFT", startLine = 2, startSide = "LEFT" },
      { path = FILE, body = "l", line = 6, side = "RIGHT" },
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
        path = any_repo_path(rand),
        resolved = rand(1, 2) == 1,
      }
    end, function(c)
      local reply = mod.reply(c.host, c.thread, c.reply)
      local toggle = mod.set_resolved(c.host, c.thread, c.resolved)
      local drafts = {
        { kind = "line", id = "d1", path = c.path, side = "RIGHT", commit = HEAD, line = 5, snapshot = {}, body = c.line_body },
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

-- How a mutation ended, and what GitHub posted (FR-005, AS-002; moved from shell/gh.lua, AD-2) -------------------

---A gh run as shell/process.lua answers it: `stdout` a table is the JSON gh printed.
local function run(stdout, code, timed_out)
  return { stdout = type(stdout) == "table" and vim.json.encode(stdout) or stdout or "", stderr = "", code = code or 0, timed_out = timed_out or false }
end

---GitHub's answer holding `errors`, as gh prints it with its non-zero exit (`code`, default 1).
local function errors_run(errors, code)
  return run({ data = { addPullRequestReview = vim.NIL }, errors = errors }, code or 1)
end

local SOMETHING_WRONG = "Something went wrong while executing your query."

---The plan of two inline line drafts, d1 then d2, on PR 142 at HEAD.
local function two_thread_plan()
  return plan_of({ line_draft("d1", 2, "RIGHT", "first"), line_draft("d2", 3, "RIGHT", "second") }, permitted("COMMENT"), "Looks good")
end

describe("gh_mutation.ending", function()
  it("AS-002: a run past its timeout is timed_out, whatever it printed", function()
    eq({ kind = "timed_out" }, m().ending(run({ data = {} }, 0, true)))
    eq({ kind = "timed_out" }, m().ending(run({ errors = { { type = "UNPROCESSABLE" } } }, 1, true)))
    eq({ kind = "timed_out" }, m().ending(run("", 1, true)))
  end)

  it("an exit 0 without GitHub's errors is answered with the decoded JSON, a JSON null field absent", function()
    eq({ kind = "answered", decoded = { data = { x = 1 } } }, m().ending(run('{"data":{"x":1,"y":null}}')))
    eq({ kind = "answered", decoded = nil }, m().ending(run("not json")))
    eq({ kind = "answered", decoded = { data = {}, errors = { a = 1 } } }, m().ending(run('{"data":{},"errors":{"a":1}}')))
  end)

  it("a non-zero exit without GitHub's errors is failed: a lost connection, an answer that is no JSON", function()
    local lost = fixture("graphql/submit/my_reviews.json").lost
    local out = { stdout = lost.stdout, stderr = lost.stderr, code = lost.exit, timed_out = false }
    eq({ kind = "failed", out = out }, m().ending(out))
    local empty = errors_run({}, 1)
    eq({ kind = "failed", out = empty }, m().ending(empty))
  end)

  it("GitHub's errors, none transient, are refused with those of them that are records, whatever the exit", function()
    local refusal = { type = "UNPROCESSABLE", path = { "addPullRequestReview" }, message = "Can not approve your own pull request" }
    for _, code in ipairs({ 1, 0 }) do
      eq({ kind = "refused", errors = { refusal } }, m().ending(errors_run({ "noise", refusal, 7 }, code)), code)
    end
    eq({ kind = "refused", errors = { { message = "no type" } } }, m().ending(errors_run({ { message = "no type" } })))
  end)

  it("GitHub's RATE_LIMITED alone among its transient errors is rate_limited: GitHub did not take it", function()
    local out = errors_run({ { type = "UNPROCESSABLE" }, { type = "RATE_LIMITED", message = "API rate limit exceeded" } })
    eq({ kind = "rate_limited", out = out }, m().ending(out))
  end)

  it("INTERNAL, SERVICE_UNAVAILABLE or TIMEOUT is undecided at any exit, and outranks RATE_LIMITED: a retry could post twice", function()
    for _, error_type in ipairs({ "INTERNAL", "SERVICE_UNAVAILABLE", "TIMEOUT" }) do
      for _, code in ipairs({ 1, 0 }) do
        local undecided = { type = error_type, message = SOMETHING_WRONG }
        eq({ kind = "undecided", errors = { undecided } }, m().ending(errors_run({ undecided }, code)), error_type .. " exit " .. code)
      end
      local both = errors_run({ { type = "RATE_LIMITED" }, { type = error_type } })
      eq({ kind = "undecided", errors = { { type = error_type } } }, m().ending(both), error_type .. " beside RATE_LIMITED")
    end
  end)

  it("GitHub's untyped \"Something went wrong\" is undecided at any exit and outranks RATE_LIMITED; any other untyped error is a refusal", function()
    local timeout = { message = SOMETHING_WRONG .. " This may be the result of a timeout, or it could be a GitHub bug." }
    for _, code in ipairs({ 1, 0 }) do
      eq({ kind = "undecided", errors = { timeout } }, m().ending(errors_run({ timeout }, code)), code)
    end
    eq({ kind = "undecided", errors = { timeout } }, m().ending(errors_run({ { type = "RATE_LIMITED" }, timeout })))
    for _, refusal in ipairs({
      { message = "Body can't be blank. Something went wrong" },
      { message = "" },
      { message = 7 },
      { path = { "addPullRequestReview" } },
      { type = "UNPROCESSABLE", message = SOMETHING_WRONG },
    }) do
      eq("refused", m().ending(errors_run({ refusal })).kind, vim.inspect(refusal))
    end
  end)

  it("TRANSIENT names the error types GitHub did not decide on", function()
    eq({ RATE_LIMITED = "rate_limited", INTERNAL = "undecided", SERVICE_UNAVAILABLE = "undecided", TIMEOUT = "undecided" }, m().TRANSIENT)
  end)
end)

describe("gh_mutation.rejection", function()
  it("AS-002, FR-056: an error naming threads[i] refuses the plan's i-th inline draft with GitHub's message", function()
    local errors = fixture("graphql/submit/my_reviews.json").rejected.stdout.errors
    eq({
      ok = false,
      error = {
        kind = "submit_rejected",
        per_thread = {
          { draft_id = "d1", reason = "Pull request review thread line must be part of the diff" },
          { draft_id = "d2", reason = "Pull request review thread diff hunk can't be blank" },
        },
      },
    }, m().rejection(errors, two_thread_plan()))
  end)

  it("an error naming no thread is the review's reason, the first such message winning", function()
    eq({ ok = false, error = { kind = "submit_rejected", per_thread = {}, reason = "Can not approve your own pull request" } }, m().rejection({
      { type = "UNPROCESSABLE", path = { "addPullRequestReview" }, message = "Can not approve your own pull request" },
      { type = "UNPROCESSABLE", message = "a second reason" },
    }, two_thread_plan()))
  end)

  it("FR-056: threads and the review refused together carry both, a thread without a message GitHub's default", function()
    eq({
      ok = false,
      error = {
        kind = "submit_rejected",
        per_thread = { { draft_id = "d2", reason = "Line is outside the diff" }, { draft_id = "d1", reason = "GitHub refused this comment" } },
        reason = "Review body is too long",
      },
    }, m().rejection({
      { type = "UNPROCESSABLE", path = { "addPullRequestReview", "threads", 1 }, message = "Line is outside the diff" },
      { type = "UNPROCESSABLE", path = { "addPullRequestReview" }, message = "Review body is too long" },
      { type = "UNPROCESSABLE", path = { "addPullRequestReview", "threads", 0 }, message = "" },
    }, two_thread_plan()))
  end)

  it("FR-056: a thread index the plan does not hold is the review's reason, not a thread's", function()
    for _, step in ipairs({ 2, -1, 0.5, "0", vim.NIL }) do
      eq({ ok = false, error = { kind = "submit_rejected", per_thread = {}, reason = "No such thread" } },
        m().rejection({ { path = { "addPullRequestReview", "threads", step }, message = "No such thread" } }, two_thread_plan()), vim.inspect(step))
    end
    eq({ ok = false, error = { kind = "submit_rejected", per_thread = {}, reason = "No such thread" } },
      m().rejection({ { path = "threads.0", message = "No such thread" } }, two_thread_plan()))
  end)

  it("a refusal with no message is GitHub's default reason; a message is one clean line", function()
    eq({ ok = false, error = { kind = "submit_rejected", per_thread = {}, reason = "GitHub refused the review" } }, m().rejection({ { type = "FORBIDDEN" } }, two_thread_plan()))
    eq({ ok = false, error = { kind = "submit_rejected", per_thread = {}, reason = "body [2J too long" } }, m().rejection({ { message = "body\n\27[2J too long\r\n" } }, two_thread_plan()))
  end)
end)

describe("gh_mutation.refusal", function()
  it("AS-002: GitHub's refusal of a reply or resolve is reply_refused naming the action, with GitHub's first message", function()
    local f = fixture("graphql/comments/threads.json").refusals
    eq({ ok = false, error = { kind = "reply_refused", action = "reply", reason = "Unable to create comment because issue is locked." } },
      m().refusal(f.locked.stdout.errors, "reply"))
    eq({ ok = false, error = { kind = "reply_refused", action = "resolve", reason = "Resource not accessible by integration" } },
      m().refusal(f.forbidden.stdout.errors, "resolve"))
  end)

  it("a refusal with no message names the action GitHub refused; a message is one clean line", function()
    eq({ ok = false, error = { kind = "reply_refused", action = "unresolve", reason = "GitHub refused to unresolve the thread" } },
      m().refusal({ { type = "FORBIDDEN", message = "" } }, "unresolve"))
    eq({ ok = false, error = { kind = "reply_refused", action = "reply", reason = "locked now" } }, m().refusal({ { message = "locked\r\nnow\7" } }, "reply"))
  end)
end)

describe("gh_mutation.posted_review", function()
  it("AS-002: GitHub's posted review is the plan's review with GitHub's id, state and submission time", function()
    local plan = two_thread_plan()
    eq({
      id = "PRR_ct_1",
      author = { kind = "user", login = VIEWER },
      commit = HEAD,
      state = "COMMENTED",
      body = plan.body_final,
      inline_count = 2,
      comments = {
        { path = plan.inline[1].path, body = plan.inline[1].body, edited = false },
        { path = plan.inline[2].path, body = plan.inline[2].body, edited = false },
      },
      submitted_at = 1765414800,
    }, m().posted_review({ id = "PRR_ct_1", state = "COMMENTED", submittedAt = "2025-12-11T01:00:00Z" }, plan))
  end)

  it("only a PENDING review may lack its submission time: any other state without a readable one is nil", function()
    local pending = m().posted_review({ id = "PRR_1", state = "PENDING" }, two_thread_plan())
    eq({ "PRR_1", "PENDING" }, { pending.id, pending.state })
    eq(nil, pending.submitted_at)
    for _, state in ipairs({ "COMMENTED", "APPROVED", "CHANGES_REQUESTED", "DISMISSED" }) do
      for _, at in ipairs({ "absent", "yesterday", "2025-02-29T01:00:00Z", 0, vim.NIL }) do
        local review = { id = "PRR_1", state = state, submittedAt = at ~= "absent" and at or nil }
        eq(nil, m().posted_review(review, two_thread_plan()), state .. " " .. vim.inspect(at))
      end
    end
  end)

  it("reads the submission time as the former shell read it, a fraction with no digits included", function()
    eq(1765414800, m().posted_review({ id = "PRR_1", state = "COMMENTED", submittedAt = "2025-12-11T01:00:00.Z" }, two_thread_plan()).submitted_at)
  end)

  it("accepts exactly the review states gh_parse reads", function()
    for _, state in ipairs({ "PENDING", "COMMENTED", "APPROVED", "CHANGES_REQUESTED", "DISMISSED", "SUBMITTED", "approved", "" }) do
      local review = m().posted_review({ id = "PRR_1", state = state, submittedAt = "2025-12-11T01:00:00Z" }, two_thread_plan())
      eq(require("lookout.core.gh_parse").REVIEW_STATES[state] == true, review ~= nil, state)
    end
  end)

  it("LC-1: an answer without the posted review's id and state proves nothing: nil", function()
    for _, created in ipairs({ vim.empty_dict(), { id = "PRR_1" }, { id = "PRR_1", state = "SUBMITTED" }, { id = "", state = "COMMENTED" }, { id = 7, state = "COMMENTED" }, vim.NIL, "PRR_1" }) do
      eq(nil, m().posted_review(created, two_thread_plan()), vim.inspect(created))
    end
    eq(nil, m().posted_review(nil, two_thread_plan()))
  end)
end)

describe("gh_mutation.posted_comment", function()
  ---The fixture's posted comment with `edit` applied.
  local function comment(edit)
    local c = vim.deepcopy(fixture("graphql/comments/threads.json").LookoutAddPullRequestReviewThreadReply.data.addPullRequestReviewThreadReply.comment)
    if edit then
      edit(c)
    end
    return c
  end

  it("AS-002: GitHub's posted comment is a ThreadComment", function()
    eq({
      id = "PRRC_1100",
      database_id = 1100,
      author = { kind = "user", login = "octocat" },
      body = "thanks, done",
      created_at = 1765414800,
      url = "https://github.com/lookout/demo/pull/142#discussion_r1100",
    }, m().posted_comment(comment()))
  end)

  it("FR-152: its author is parsed by gh_parse: control characters stripped, a login still invalid a malformed answer", function()
    eq({ kind = "user", login = "mallory[2J" }, m().posted_comment(comment(function(c)
      c.author = { login = "mallory\27[2J" }
    end)).author)
    eq({ kind = "user", login = "octo-cat" }, m().posted_comment(comment(function(c)
      c.author = { login = "\tocto\r-cat\127\n" }
    end)).author)
    for _, bad in ipairs({ { login = "\27[2J" }, { login = "" }, { login = 42 }, {} }) do
      eq(nil, m().posted_comment(comment(function(c)
        c.author = bad
      end)), vim.inspect(bad))
    end
  end)

  it("FR-152: a just-posted comment is the viewer's, so a null or absent author is a malformed answer, never an unknown Actor", function()
    for name, author in pairs({ null = vim.NIL, absent = false }) do
      eq(nil, m().posted_comment(comment(function(c)
        c.author = author or nil
      end)), name)
    end
  end)

  it("is nil when any other field is malformed: id, databaseId, body, createdAt or url", function()
    local bad = {
      id = { "", 5, vim.NIL },
      databaseId = { 0, -1, 1.5, "1100", math.huge, vim.NIL },
      body = { 7, vim.NIL },
      createdAt = { "2025-12-11", "2025-12-11T01:00:00+00:00", 0, vim.NIL },
      url = { "", 1, vim.NIL },
    }
    for field, values in pairs(bad) do
      for _, v in ipairs(values) do
        eq(nil, m().posted_comment(comment(function(c)
          c[field] = v
        end)), field .. " = " .. vim.inspect(v))
      end
      eq(nil, m().posted_comment(comment(function(c)
        c[field] = nil
      end)), field .. " absent")
    end
    for _, c in ipairs({ vim.NIL, "PRRC_1", 1 }) do
      eq(nil, m().posted_comment(c), vim.inspect(c))
    end
    eq(nil, m().posted_comment(nil))
  end)

  it("reads a comment exactly as gh_parse.thread_comment does, so a posted reply is one the next threads read keeps", function()
    local gh_parse = require("lookout.core.gh_parse")
    for _, at in ipairs({ "2025-12-11T01:00:00Z", "2025-12-11T01:00:00.5Z", "2025-12-11T01:00:00.Z", "2025-12-11T01:00:00123Z" }) do
      local c = comment(function(c)
        c.createdAt = at
      end)
      eq((gh_parse.thread_comment(c)), m().posted_comment(c), at)
    end
    eq(nil, m().posted_comment(comment(function(c)
      c.createdAt = "2025-12-11T01:00:00.Z"
    end)))
  end)
end)

-- What a reply or resolve answers ----------------------------------------------------------------------------------

describe("gh_mutation.thread_outcome", function()
  local CTX = { host = HOST, timeout_ms = 4321 }
  local MAY = {
    reply = "the reply may have been posted: check the thread before sending it again",
    resolve = "the thread may have been resolved",
    unresolve = "the thread may have been unresolved",
  }
  local OPS = { reply = "LookoutAddPullRequestReviewThreadReply", resolve = "LookoutResolveReviewThread", unresolve = "LookoutUnresolveReviewThread" }

  local function outcome(action, out)
    return m().thread_outcome(m().THREAD[action], out, CTX)
  end

  ---The unknown outcome of `action`, its cause being `detail`.
  local function unknown(action, detail)
    return { kind = "unknown", error = { kind = "fetch_failed", from = "github", op = OPS[action], detail = detail .. "; " .. MAY[action] } }
  end

  local function recorded(response)
    local out = run(response.stdout, response.exit)
    out.stderr = response.stderr or ""
    return out
  end

  it("THREAD names each mutation as its document and its refusal do", function()
    local actions = {}
    for action, mutation in pairs(m().THREAD) do
      actions[#actions + 1] = action
      eq({ action, OPS[action] }, { mutation.action, mutation.op })
    end
    table.sort(actions)
    eq({ "reply", "resolve", "unresolve" }, actions)
  end)

  it("an answer holding what GitHub did is answered with it: the comment, or the thread's state", function()
    local f = fixture("graphql/comments/threads.json")
    local replied = outcome("reply", run(f[OPS.reply]))
    eq({ "answered", "PRRC_1100" }, { replied.kind, replied.value.id })
    eq({ kind = "answered", value = true }, outcome("resolve", run(f[OPS.resolve])))
    eq({ kind = "answered", value = false }, outcome("unresolve", run(f[OPS.unresolve])))
  end)

  it("an exit 0 that does not show what GitHub did is unknown, naming what the answer lacks", function()
    eq(unknown("reply", "the answer holds no well-formed data.addPullRequestReviewThreadReply.comment"), outcome("reply", run({ data = { addPullRequestReviewThreadReply = { comment = { id = "PRRC_1" } } } })))
    eq(unknown("resolve", "the answer holds no data.resolveReviewThread.thread.isResolved"), outcome("resolve", run("not json")))
    eq(unknown("unresolve", "the answer holds no data.unresolveReviewThread.thread.isResolved"), outcome("unresolve", run({ data = { unresolveReviewThread = { thread = { isResolved = "no" } } } })))
  end)

  it("GitHub's refusal is refused with its reply_refused", function()
    local locked = fixture("graphql/comments/threads.json").refusals.locked
    eq({ kind = "refused", error = { kind = "reply_refused", action = "reply", reason = "Unable to create comment because issue is locked." } }, outcome("reply", recorded(locked)))
  end)

  it("a rate limit or a logged-out gh is not done, as gh_parse.failure classifies it", function()
    local errors = fixture("gh/errors.json")
    for _, name in ipairs({ "rate_limited_graphql", "rate_limited_rest" }) do
      eq({ kind = "not_done", failure = { kind = "rate_limited" } }, outcome("reply", recorded(errors[name])), name)
    end
    for _, name in ipairs({ "unauthenticated_no_token", "unauthenticated_bad_credentials" }) do
      eq({ kind = "not_done", failure = { kind = "error", error = { kind = "gh_unauthenticated", host = HOST } } }, outcome("resolve", recorded(errors[name])), name)
    end
  end)

  it("a timeout and a run that failed without GitHub's errors are unknown", function()
    local errors = fixture("gh/errors.json")
    for action in pairs(MAY) do
      eq(unknown(action, "timed out after 4321 ms"), outcome(action, run("", 143, true)))
      eq(unknown(action, "error connecting to api.github.com"), outcome(action, recorded(errors.network)))
    end
    eq("unknown", outcome("reply", recorded(errors.secondary_rate_limited)).kind)
    eq("unknown", outcome("reply", recorded(errors.server_error)).kind)
  end)

  it("an undecided error is unknown with its own message, whatever else the errors hold: a rate limit, a refusal, a login", function()
    local undecided = { { type = "INTERNAL", message = SOMETHING_WRONG }, { type = "SERVICE_UNAVAILABLE", message = SOMETHING_WRONG }, { type = "TIMEOUT", message = SOMETHING_WRONG }, { message = SOMETHING_WRONG } }
    local beside = { { type = "RATE_LIMITED", message = "API rate limit exceeded" }, { type = "FORBIDDEN", message = "Bad credentials (HTTP 401)" }, { type = "UNPROCESSABLE", message = "locked" } }
    for _, e in ipairs(undecided) do
      eq(unknown("reply", SOMETHING_WRONG), outcome("reply", errors_run({ e })))
      for _, other in ipairs(beside) do
        eq(unknown("reply", SOMETHING_WRONG), outcome("reply", errors_run({ other, e })), vim.inspect({ other, e }))
        eq(unknown("resolve", SOMETHING_WRONG), outcome("resolve", errors_run({ e, other })), vim.inspect({ e, other }))
      end
    end
    eq(unknown("reply", "GitHub did not say whether it was done"), outcome("reply", errors_run({ { type = "INTERNAL" } })))
  end)
end)

-- AS-002: the classification equals the former shell/gh classifiers ------------------------------------------------

-- shell/gh.lua's classifiers as they stood before the move (add7b10), kept ONLY here as the oracle (AD-2:
-- production has one copy). Verbatim but for the `former` table, the reply/resolve refusal, which the
-- shell built inline in thread_mutation, and the two rules changed on purpose since: an untyped "Something
-- went wrong" is undecided (an undecided ending carries those errors), and a review that is not PENDING
-- needs its submission time. posted_comment is no longer here: gh_parse.thread_comment reads it.
local former = (function()
  local result = require("lookout.core.result")
  local text = require("lookout.core.text")

  local TRANSIENT = { RATE_LIMITED = "rate_limited", INTERNAL = "undecided", SERVICE_UNAVAILABLE = "undecided", TIMEOUT = "undecided" }
  local REVIEW_STATES = { PENDING = true, COMMENTED = true, APPROVED = true, CHANGES_REQUESTED = true, DISMISSED = true }

  local function decode(stdout)
    local ok, v = pcall(vim.json.decode, stdout, { luanil = { object = true } })
    return ok and v or nil
  end

  local function at(v, ...)
    for i = 1, select("#", ...) do
      if type(v) ~= "table" then
        return nil
      end
      v = v[(select(i, ...))]
    end
    return v
  end

  local function is_name(v)
    return type(v) == "string" and v ~= ""
  end

  local function is_integer(v)
    return type(v) == "number" and v == math.floor(v) and v > -math.huge and v < math.huge
  end

  local function clean(s)
    return text.single_line(text.sanitize(s))
  end

  local DAYS_IN_MONTH = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }

  local function epoch(v)
    local y, mo, d, h, mi, s = (type(v) == "string" and v or ""):match("^(%d%d%d%d)-(%d%d)-(%d%d)T(%d%d):(%d%d):(%d%d)%.?%d*Z$")
    if not y then
      return nil
    end
    y, mo, d, h, mi, s = tonumber(y), tonumber(mo), tonumber(d), tonumber(h), tonumber(mi), tonumber(s)
    local leap = (y % 4 == 0 and y % 100 ~= 0) or y % 400 == 0
    if mo < 1 or mo > 12 or d < 1 or d > DAYS_IN_MONTH[mo] + ((mo == 2 and leap) and 1 or 0) or h > 23 or mi > 59 or s > 60 then
      return nil
    end
    local yy = mo <= 2 and y - 1 or y
    local era = math.floor(yy / 400)
    local yoe = yy - era * 400
    local doy = math.floor((153 * ((mo + 9) % 12) + 2) / 5) + d - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    return (era * 146097 + doe - 719468) * 86400 + h * 3600 + mi * 60 + s
  end

  local function mutation_ending(out)
    if out.timed_out then
      return { kind = "timed_out" }
    end
    local decoded = decode(out.stdout)
    local errors = vim.tbl_filter(function(e)
      return type(e) == "table"
    end, vim.islist(at(decoded, "errors")) and decoded.errors or {})
    local function any(transient)
      return vim.iter(errors):any(function(e)
        return TRANSIENT[e.type] == transient
      end)
    end
    local undecided = {}
    for _, e in ipairs(errors) do
      local untyped = e.type == nil and type(e.message) == "string" and e.message:match("^Something went wrong") ~= nil
      if untyped or TRANSIENT[e.type] == "undecided" then
        undecided[#undecided + 1] = e
      end
    end
    if #undecided > 0 then
      return { kind = "undecided", errors = undecided }
    elseif any("rate_limited") then
      return { kind = "rate_limited", out = out }
    elseif #errors > 0 then
      return { kind = "refused", errors = errors }
    elseif out.code ~= 0 then
      return { kind = "failed", out = out }
    end
    return { kind = "answered", decoded = decoded }
  end

  local function message_of(e)
    return is_name(e.message) and clean(e.message) or nil
  end

  local function thread_index(path)
    for k, step in ipairs(vim.islist(path) and path or {}) do
      local i = path[k + 1]
      if step == "threads" and is_integer(i) and i >= 0 then
        return i
      end
    end
    return nil
  end

  local function rejection(errors, plan)
    local per_thread, reason = {}, nil
    for _, e in ipairs(errors) do
      local i = thread_index(e.path)
      local thread = i and plan.inline[i + 1]
      if thread then
        per_thread[#per_thread + 1] = { draft_id = thread.draft_id, reason = message_of(e) or "GitHub refused this comment" }
      else
        reason = reason or message_of(e)
      end
    end
    if #per_thread == 0 then
      reason = reason or "GitHub refused the review"
    end
    return result.err({ kind = "submit_rejected", per_thread = per_thread, reason = reason })
  end

  local function posted_review(review, plan)
    if not (is_name(at(review, "id")) and REVIEW_STATES[at(review, "state")]) then
      return nil
    end
    if review.state ~= "PENDING" and not epoch(review.submittedAt) then
      return nil
    end
    return {
      id = review.id,
      author = { kind = "user", login = plan.login },
      commit = plan.commit,
      state = review.state,
      body = plan.body_final,
      inline_count = #plan.inline,
      comments = vim.tbl_map(function(t)
        return { path = t.path, body = t.body, edited = false }
      end, plan.inline),
      submitted_at = epoch(review.submittedAt),
    }
  end

  -- shell/gh.lua's thread_mutation, its refused branch.
  local function refusal(errors, action)
    local reason = message_of(errors[1]) or ("GitHub refused to " .. action .. " the thread")
    return result.err({ kind = "reply_refused", action = action, reason = reason })
  end

  return {
    decode = decode,
    at = at,
    ending = mutation_ending,
    rejection = rejection,
    refusal = refusal,
    posted_review = posted_review,
  }
end)()

---Picks one of `xs` (nil entries allowed: `n` is the count).
local function pick(rand, xs, n)
  return xs[rand(1, n or #xs)]
end

---A field's value: one of `good` three times in four, else one of `bad` or absent.
local function field(rand, good, bad)
  if rand(1, 4) <= 3 then
    return pick(rand, good)
  end
  return pick(rand, bad, #bad + 1)
end

local REFUSALS = { "UNPROCESSABLE", "FORBIDDEN", "NOT_FOUND", 42 }
local TRANSIENTS = { "RATE_LIMITED", "INTERNAL", "SERVICE_UNAVAILABLE", "TIMEOUT" }
local MESSAGES = { "Line is outside the diff", "Review body is too long", "two\nlines\27[2J", SOMETHING_WRONG }
local NO_MESSAGES = { "", 7 }
local THREAD_STEPS = { 0, 0, 1, 1, 2, -1, 0.5, "0" }
-- time.parse_utc_lenient, which gh_mutation reads submittedAt with, reads all four; time.parse_utc
-- refuses the last two (a fraction with no digits, and one with no point)
local GOOD_STAMPS = { "2025-12-11T01:00:00Z", "2025-12-11T01:00:00.5Z", "2025-12-11T01:00:00.Z", "2025-12-11T01:00:00123Z" }
local BAD_STAMPS = { "2025-02-29T01:00:00Z", "yesterday", 0 }
local STATES = { "PENDING", "COMMENTED", "APPROVED", "CHANGES_REQUESTED", "DISMISSED" }

---One of GitHub's errors: a record of a type (transient one time in six), a message and a path, each
---sometimes missing or malformed; sometimes noise.
local function any_error(rand)
  if rand(1, 10) == 1 then
    return pick(rand, { "noise", 3, vim.NIL })
  end
  local path = field(rand, {
    { "addPullRequestReview", "threads", pick(rand, THREAD_STEPS) },
    { "threads", pick(rand, THREAD_STEPS), "body" },
    { "addPullRequestReview" },
  }, { "threads.0" })
  local error_type = rand(1, 6) == 1 and pick(rand, TRANSIENTS) or field(rand, REFUSALS, {})
  return { type = error_type, message = field(rand, MESSAGES, NO_MESSAGES), path = path }
end

---A posted review GitHub may answer: each field valid, malformed or missing.
local function any_review(rand)
  return {
    id = field(rand, { "PRR_1" }, { "", 5 }),
    state = field(rand, STATES, { "SUBMITTED", "" }),
    submittedAt = field(rand, GOOD_STAMPS, BAD_STAMPS),
  }
end

describe("gh_mutation: the classification moved from shell/gh", function()
  it("AS-002: property: every classification of a generated answer equals the former shell/gh classifier's", function()
    -- Built once: a plan of 0 to 3 inline threads (d1..d3) on PR 142.
    local plans = {}
    for n = 0, 3 do
      local drafts = {}
      for i = 1, n do
        drafts[i] = line_draft("d" .. i, i, "RIGHT", "body " .. i)
      end
      plans[n + 1] = plan_of(drafts, permitted("COMMENT"), "b")
    end
    property(300, function(rand) -- each case is a JSON round trip: 300 keep every ending and rejection shape common
      local stdout
      local shape = rand(1, 10)
      if shape == 1 then
        stdout = pick(rand, { "", "not json", "{", "null", "[]" })
      else
        local answer = {}
        if rand(1, 3) > 1 then
          answer.data = {
            addPullRequestReview = { pullRequestReview = rand(1, 5) > 1 and any_review(rand) or vim.NIL },
          }
        end
        if shape <= 8 then
          local errors = {}
          for i = 1, rand(1, 8) == 1 and 0 or rand(1, 3) do
            errors[i] = any_error(rand)
          end
          answer.errors = rand(1, 10) == 1 and { type = "INTERNAL" } or errors
        end
        stdout = vim.json.encode(answer)
      end
      return {
        out = { stdout = stdout, stderr = "", code = pick(rand, { 0, 1, 4 }), timed_out = rand(1, 12) == 1 },
        plan = rand(1, 4),
        action = pick(rand, { "reply", "resolve", "unresolve" }),
      }
    end, function(case)
      local gm, plan = m(), plans[case.plan]
      local ending = former.ending(case.out)
      eq(ending, gm.ending(case.out), "ending")
      if ending.kind == "refused" then
        eq(former.rejection(ending.errors, plan), gm.rejection(ending.errors, plan), "rejection")
        eq(former.refusal(ending.errors, case.action), gm.refusal(ending.errors, case.action), "refusal")
      end
      local decoded = former.decode(case.out.stdout)
      local review = former.at(decoded, "data", "addPullRequestReview", "pullRequestReview")
      eq(former.posted_review(review, plan), gm.posted_review(review, plan), "posted_review")
    end)
  end)
end)

-- INV-2: nothing from agents ---------------------------------------------------------------------------------

describe("INV-2: gh_mutation reaches nothing but the pure core it builds and classifies with", function()
  it("requires only lookout.core.gh_parse, gh_query, path, result, submit and time, each by a literal name", function()
    m() -- the module loads
    -- every spelling of require (require "x", pcall(require, "x") too), read from the tokens
    local source = require("architecture.source")
    local names = {}
    for _, r in ipairs(source.requires(source.tokenize(source.read("lua/lookout/core/gh_mutation.lua")))) do
      truthy(r.name, ("a require by a computed name on line %d"):format(r.line))
      names[#names + 1] = r.name
    end
    table.sort(names)
    eq({ "lookout.core.gh_parse", "lookout.core.gh_query", "lookout.core.path", "lookout.core.result", "lookout.core.submit", "lookout.core.time" }, names)
  end)
end)
