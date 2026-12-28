-- core/gh_parse: the GitHub trust boundary (AD-8, AD-19, AD-26). Pure. gh's stdout enters as text and
-- leaves as typed values: the PR index, PR detail (PrState, Actor, ChecksState), review threads, my
-- reviews, the PRs of a commit, the viewer and the fork parent; a failed gh run is classified into the
-- closed error set (rate limit, auth, not found, fetch failure). A record that fails is dropped and
-- reported in `dropped`, never partly trusted; nothing here throws on any input gh can produce.

local function gh()
  return require("lookout.core.gh_parse")
end

local VIEWER = "dana" -- index_page_1.json: #145 is dana's own PR, #142 requests dana's review
local HOST = "github.com"

local HEAD_142 = "23889e29b8536efb736f5f379d085dbb9c8cc6ae"
local BASE_142 = "0fbb86803c5aa0e6c463d3ce8db9e1a05dcd3841"
local OTHER = ("ab"):rep(20)

---A fixture as gh prints it: JSON text.
local function stdout_of(name)
  return vim.json.encode(fixture(name))
end

local results = require("support.results")
local value_of, error_of = results.value_of, results.error_of

---The fields each error kind gh_parse builds must carry (T7's deferred advisory: kinds are parsed at
---the gh boundary with every field their describe line reads).
local FIELDS = {
  rate_limited = { reset_at = "number" },
  gh_unauthenticated = { host = "string" },
  pr_not_found = { number = "number" },
  fetch_failed = { from = "string", op = "string", detail = "string" },
}

local function well_formed(e, what)
  local fields = FIELDS[e and e.kind]
  truthy(fields ~= nil, ("%s: error kind %s outside what gh_parse builds"):format(what, vim.inspect(e and e.kind)))
  for k, t in pairs(fields) do
    eq(t, type(e[k]), ("%s: %s.%s"):format(what, e.kind, k))
  end
  if e.kind == "fetch_failed" then
    eq("github", e.from, what .. ": fetch_failed.from")
  end
  local ok, line = pcall(require("lookout.core.result").describe, e)
  truthy(ok, what .. ": describe raised " .. tostring(line))
end

---Edits a decoded fixture's PR detail node and answers it as gh's stdout.
local function detail_with(edit, name)
  local d = fixture(name or "gh/pr_detail_open.json")
  edit(d.data.repository.pullRequest)
  return vim.json.encode(d)
end

local function rollup(state, oid)
  return detail_with(function(pr)
    pr.commits.nodes[1].commit.statusCheckRollup = state == vim.NIL and vim.NIL or { state = state }
    if oid then
      pr.commits.nodes[1].commit.oid = oid
    end
  end)
end

local function threads_with(edit)
  local d = fixture("gh/threads.json")
  edit(d.data.repository.pullRequest.reviewThreads.nodes)
  return vim.json.encode(d)
end

local function ids(list)
  return vim.tbl_map(function(x)
    return x.id or x.number
  end, list)
end

local function dropped_records(dropped)
  return vim.tbl_map(function(d)
    return d.record
  end, dropped)
end

-- The PR index (FR-010) -------------------------------------------------------------------------------

describe("gh_parse.index_page", function()
  it("parses every PrSummary field of a recorded page", function()
    local page = value_of(gh().index_page(stdout_of("gh/index_page_1.json"), VIEWER), "page 1")
    eq({}, page.dropped)
    local v = page.value
    eq(5, v.total_open)
    eq("Y3Vyc29yOnYyOpK5MjAyNi0xMi0xMVQyMTowMzo0N1rOAAAAgw==", v.next_cursor)
    eq({ 142, 145, 131 }, ids(v.prs))
    eq({
      number = 142,
      title = "Parse nested tables in config loader",
      author = { kind = "user", login = "alice" },
      is_draft = false,
      cross_repository = false,
      head_ref = "feat/nested-tables",
      head_oid = HEAD_142,
      base_ref = "main",
      updated_at = 1797093611,
      review_requested = true,
      viewer_is_author = false,
      files = {
        { path = "lua/widgets/config.lua", additions = 64, deletions = 12 },
        { path = "lua/widgets/parser.lua", additions = 120, deletions = 31 },
        { path = "lua/widgets/render.lua", additions = 18, deletions = 9 },
        { path = "lua/widgets/legacy.lua", additions = 0, deletions = 42 },
        { path = "lua/widgets/tables.lua", additions = 88, deletions = 0 },
        { path = "lua/widgets/util/strings.lua", additions = 3, deletions = 1, renamed = true },
        { path = "README.md", additions = 11, deletions = 2 },
      },
      files_truncated = false,
    }, v.prs[1])
  end)

  it("reads drafts, the viewer's own PRs and a page of files GitHub cut short", function()
    local prs = value_of(gh().index_page(stdout_of("gh/index_page_1.json"), VIEWER)).value.prs
    eq(true, prs[2].is_draft)
    eq(true, prs[2].viewer_is_author)
    eq(false, prs[2].review_requested)
    eq(true, prs[3].files_truncated, "#131 lists 100 of its 137 files")
    eq(100, #prs[3].files)
  end)

  it("ends paging on the last page and reads a deleted author as unknown", function()
    local v = value_of(gh().index_page(stdout_of("gh/index_page_2.json"), VIEWER)).value
    eq(nil, v.next_cursor)
    eq({ 127, 119 }, ids(v.prs))
    eq({ kind = "unknown" }, v.prs[1].author)
  end)

  it("reads whether a PR comes from another repository, and drops a PR that does not say", function()
    local prs = value_of(gh().index_page(stdout_of("gh/index_page_2.json"), VIEWER)).value.prs
    eq({ true, false }, { prs[1].cross_repository, prs[2].cross_repository })
    for _, bad in ipairs({ vim.NIL, "true", 1 }) do
      local d = fixture("gh/index_page_2.json")
      d.data.repository.pullRequests.nodes[1].isCrossRepository = bad
      local page = value_of(gh().index_page(vim.json.encode(d), VIEWER))
      eq({ 119 }, ids(page.value.prs), vim.inspect(bad))
      eq({ { record = "pr", id = "#127", reason = "isCrossRepository is missing or malformed" } }, page.dropped)
    end
  end)

  it("FR-024: a review is requested only of the viewer, by reviewRequests, login case ignored; a field the query does not ask for decides nothing", function()
    local function requested(viewer, edit)
      local d = fixture("gh/index_page_1.json")
      local node = d.data.repository.pullRequests.nodes[1]
      if edit then
        edit(node)
      end
      return value_of(gh().index_page(vim.json.encode(d), viewer)).value.prs[1].review_requested
    end
    eq(true, requested("DANA"))
    eq(false, requested("alice"))
    eq(true, requested("erin", function(node)
      node.reviewRequests = {
        nodes = {
          { requestedReviewer = { __typename = "Team", name = "core" } },
          { requestedReviewer = { __typename = "User", login = "erin" } },
        },
      }
    end))
    eq(false, requested("erin", function(node)
      node.viewerLatestReviewRequest = { requestedReviewer = { __typename = "User", login = "erin" } }
    end))
    eq(false, requested("core", function(node)
      node.reviewRequests = { nodes = { { requestedReviewer = { __typename = "Team", login = "core" } } } }
    end))
  end)

  it("drops a PR whose record fails and keeps the rest, never partly trusting it", function()
    local d = fixture("gh/index_page_1.json")
    d.data.repository.pullRequests.nodes[2].headRefOid = "--upload-pack=evil"
    local page = value_of(gh().index_page(vim.json.encode(d), VIEWER))
    eq({ 142, 131 }, ids(page.value.prs))
    eq({ "pr" }, dropped_records(page.dropped))
    eq("#145", page.dropped[1].id)
  end)

  it("drops a file whose path is unsafe and marks the PR's files truncated, so git lists them", function()
    local d = fixture("gh/index_page_1.json")
    d.data.repository.pullRequests.nodes[2].files.nodes[1].path = "../../etc/passwd"
    local page = value_of(gh().index_page(vim.json.encode(d), VIEWER))
    local pr = page.value.prs[2]
    eq(145, pr.number)
    eq(1, #pr.files)
    eq(true, pr.files_truncated)
    eq({ "file" }, dropped_records(page.dropped))
  end)

  it("reads a RENAMED file as renamed under its new path, every other changeType or none as not renamed", function()
    local d = fixture("gh/index_page_1.json")
    local nodes = d.data.repository.pullRequests.nodes[1].files.nodes
    nodes[1].changeType = vim.NIL
    nodes[2].changeType = "COPIED"
    local page = value_of(gh().index_page(vim.json.encode(d), VIEWER))
    eq({}, page.dropped)
    local renamed = vim.tbl_map(function(f)
      return { f.path, f.renamed }
    end, page.value.prs[1].files)
    eq({
      { "lua/widgets/config.lua" },
      { "lua/widgets/parser.lua" },
      { "lua/widgets/render.lua" },
      { "lua/widgets/legacy.lua" },
      { "lua/widgets/tables.lua" },
      { "lua/widgets/util/strings.lua", true },
      { "README.md" },
    }, renamed)
  end)

  it("drops a file whose changeType is malformed and marks the PR's files truncated, so git lists them", function()
    for _, bad in ipairs({ 7, true, {} }) do
      local d = fixture("gh/index_page_1.json")
      d.data.repository.pullRequests.nodes[1].files.nodes[6].changeType = bad
      local page = value_of(gh().index_page(vim.json.encode(d), VIEWER), "changeType " .. vim.inspect(bad))
      local pr = page.value.prs[1]
      eq(6, #pr.files, vim.inspect(bad))
      eq(true, pr.files_truncated, vim.inspect(bad))
      eq({ { record = "file", id = "#142", reason = "a file of the PR: changeType is missing or malformed" } }, page.dropped)
    end
  end)

  it("answers fetch_failed for an answer without the index", function()
    local e = error_of(gh().index_page('{"data":{"repository":null}}', VIEWER))
    eq("fetch_failed", e.kind)
    eq("LookoutOpenPrs", e.op)
    well_formed(e, "no index")
    eq("fetch_failed", error_of(gh().index_page("<html>502</html>", VIEWER)).kind)
  end)

  it("answers fetch_failed for a missing or malformed totalCount, never a page without its total", function()
    for _, bad in ipairs({ vim.NIL, -1, 2.5, "5", {} }) do
      local d = fixture("gh/index_page_1.json")
      d.data.repository.pullRequests.totalCount = bad
      local e = error_of(gh().index_page(vim.json.encode(d), VIEWER), "totalCount " .. vim.inspect(bad))
      eq("fetch_failed", e.kind)
      eq("LookoutOpenPrs", e.op)
      eq("totalCount is missing or malformed", e.detail)
      well_formed(e, "bad totalCount")
    end
  end)

  it("answers fetch_failed for a next page without its cursor, and ends paging when GitHub has no more", function()
    for _, bad in ipairs({ vim.NIL, "", 7 }) do
      local d = fixture("gh/index_page_1.json")
      d.data.repository.pullRequests.pageInfo = { hasNextPage = true, endCursor = bad }
      local e = error_of(gh().index_page(vim.json.encode(d), VIEWER), "endCursor " .. vim.inspect(bad))
      eq("fetch_failed", e.kind)
      eq("a next page without its cursor", e.detail)
    end
    local d = fixture("gh/index_page_1.json")
    d.data.repository.pullRequests.pageInfo = { hasNextPage = false, endCursor = "stale" }
    eq(nil, value_of(gh().index_page(vim.json.encode(d), VIEWER)).value.next_cursor)
  end)

  it("drops a null PR node with a reason and keeps every PR after it", function()
    local d = fixture("gh/index_page_1.json")
    d.data.repository.pullRequests.nodes[2] = vim.NIL
    local page = value_of(gh().index_page(vim.json.encode(d), VIEWER))
    eq({ 142, 131 }, ids(page.value.prs))
    eq({ { record = "pr", reason = "not an object" } }, page.dropped)
  end)

  it("drops a null file node, keeps the files after it and marks the files truncated", function()
    local d = fixture("gh/index_page_1.json")
    d.data.repository.pullRequests.nodes[1].files.nodes[3] = vim.NIL
    local page = value_of(gh().index_page(vim.json.encode(d), VIEWER))
    local pr = page.value.prs[1]
    eq(6, #pr.files)
    eq("README.md", pr.files[6].path)
    eq(true, pr.files_truncated)
    eq({ { record = "file", id = "#142", reason = "a file of the PR: not an object" } }, page.dropped)
  end)

  it("FR-024: a null review request is skipped, and a request after it still names the viewer", function()
    local d = fixture("gh/index_page_1.json")
    local node = d.data.repository.pullRequests.nodes[2]
    node.reviewRequests = { nodes = { vim.NIL, { requestedReviewer = { __typename = "User", login = "dana" } } } }
    eq(true, value_of(gh().index_page(vim.json.encode(d), VIEWER)).value.prs[2].review_requested)
  end)
end)

describe("gh_parse.index", function()
  local function pages()
    return {
      value_of(gh().index_page(stdout_of("gh/index_page_1.json"), VIEWER)).value,
      value_of(gh().index_page(stdout_of("gh/index_page_2.json"), VIEWER)).value,
    }
  end

  it("FR-010: caps the index at max_prs, keeping the most recently updated", function()
    local index = gh().index(pages(), 3)
    eq({ 142, 145, 131 }, ids(index.prs))
    eq(5, index.total_open)
    eq(3, index.shown)
  end)

  it("keeps every PR, most recent first, under a cap above the total", function()
    local index = gh().index({ pages()[2], pages()[1] }, 10)
    eq({ 142, 145, 131, 127, 119 }, ids(index.prs))
    eq(5, index.shown)
  end)

  it("lists a PR met on two pages once, at its latest update", function()
    local p = pages()
    local moved = vim.deepcopy(p[1].prs[3])
    moved.updated_at = moved.updated_at - 3600
    table.insert(p[2].prs, moved)
    local index = gh().index(p, 10)
    eq({ 142, 145, 131, 127, 119 }, ids(index.prs))
    eq(p[1].prs[3].updated_at, index.prs[3].updated_at)
  end)

  it("raises on a cap that is not a positive integer (a caller's defect)", function()
    local g = gh()
    truthy(not pcall(g.index, pages(), 0), "max_prs 0")
    truthy(not pcall(g.index, pages(), 2.5), "max_prs 2.5")
  end)

  it("property: shown = #prs = min(total_open, max_prs), most recent kept, whatever the page order", function()
    local all = pages()
    property(function(rand)
      local order = rand(1, 2) == 1 and { all[1], all[2] } or { all[2], all[1] }
      local shuffled = vim.tbl_map(function(p)
        local copy = vim.deepcopy(p)
        for i = #copy.prs, 2, -1 do
          local j = rand(1, i)
          copy.prs[i], copy.prs[j] = copy.prs[j], copy.prs[i]
        end
        return copy
      end, order)
      return { pages = shuffled, max_prs = rand(1, 8) }
    end, function(case)
      local index = gh().index(case.pages, case.max_prs)
      eq(#index.prs, index.shown, "shown = #prs")
      truthy(index.shown <= index.total_open, "shown <= total_open")
      eq(math.min(index.total_open, case.max_prs), index.shown, "shown = min(total_open, max_prs)")
      local kept = {}
      for i, pr in ipairs(index.prs) do
        kept[pr.number] = true
        if i > 1 then
          truthy(index.prs[i - 1].updated_at >= pr.updated_at, "most recent first")
        end
      end
      for _, p in ipairs(case.pages) do
        for _, pr in ipairs(p.prs) do
          if not kept[pr.number] then
            truthy(pr.updated_at <= index.prs[#index.prs].updated_at, "a left-out PR is older than every kept one")
          end
        end
      end
    end)
  end)
end)

-- PR detail (AD-19, AD-27) ---------------------------------------------------------------------------------

describe("gh_parse.pr_detail", function()
  it("parses an open PR: every PrCore field, state open, checks passing", function()
    local parsed = value_of(gh().pr_detail(stdout_of("gh/pr_detail_open.json"), 142))
    eq({}, parsed.dropped)
    eq({
      core = {
        id = "PR_kwDOHx7Yk85b142",
        number = 142,
        title = "Parse nested tables in config loader",
        body = "Nested tables in `widgets.toml` were flattened on load.\n\n- parse `[a.b.c]` headers into nested tables\n- keep the legacy flat form behind `compat = true`\n\nCloses #98.",
        author = { kind = "user", login = "alice" },
        url = "https://github.com/acme/widgets/pull/142",
        is_draft = false,
        cross_repository = false,
        base_ref = "main",
        base_oid = BASE_142,
        head_ref = "feat/nested-tables",
        head_oid = HEAD_142,
        viewer_is_author = false,
        checks = "passing",
        updated_at = 1797093611,
      },
      state = { kind = "open" },
    }, parsed.value)
  end)

  it("reads a merged PR whose merger GitHub answers null as merged by unknown", function()
    local d = value_of(gh().pr_detail(stdout_of("gh/pr_detail_merged_null_merger.json"), 128)).value
    eq({ kind = "merged", merged_by = { kind = "unknown" }, merged_at = 1796739725 }, d.state)
    eq("passing", d.core.checks)
  end)

  it("reads a closed PR's closer and time from its last ClosedEvent", function()
    local d = value_of(gh().pr_detail(stdout_of("gh/pr_detail_closed.json"), 137)).value
    eq({ kind = "closed", closed_by = { kind = "user", login = "bob" }, closed_at = 1796983351 }, d.state)
    eq("failing", d.core.checks)
    eq(137, d.core.number)
  end)

  it("reads whether the PR comes from another repository; an answer that does not say is fetch_failed", function()
    eq(true, value_of(gh().pr_detail(stdout_of("gh/pr_detail_closed.json"), 137)).value.core.cross_repository)
    for _, bad in ipairs({ vim.NIL, "true", 1 }) do
      local e = error_of(gh().pr_detail(detail_with(function(pr)
        pr.isCrossRepository = bad
      end), 142))
      eq("fetch_failed", e.kind, vim.inspect(bad))
      truthy(e.detail:find("isCrossRepository", 1, true), e.detail)
    end
  end)

  it("reads a closed PR without a ClosedEvent as closed by unknown at closedAt", function()
    local stdout = detail_with(function(pr)
      pr.timelineItems.nodes = {}
    end, "gh/pr_detail_closed.json")
    local d = value_of(gh().pr_detail(stdout, 137)).value
    eq({ kind = "closed", closed_by = { kind = "unknown" }, closed_at = 1796983400 }, d.state)
  end)

  it("AD-19: maps every rollup state to ChecksState", function()
    local cases = {
      { "SUCCESS", "passing" },
      { "FAILURE", "failing" },
      { "ERROR", "failing" },
      { "PENDING", "pending" },
      { "EXPECTED", "pending" },
      { vim.NIL, "none" },
    }
    for _, c in ipairs(cases) do
      local parsed = value_of(gh().pr_detail(rollup(c[1]), 142), tostring(c[1]))
      eq(c[2], parsed.value.core.checks, "rollup " .. tostring(c[1]))
      eq({}, parsed.dropped, "rollup " .. tostring(c[1]))
    end
  end)

  it("AD-19: an unknown rollup state reads none and is reported", function()
    local parsed = value_of(gh().pr_detail(rollup("NEUTRAL_NEW"), 142))
    eq("none", parsed.value.core.checks)
    eq({ "checks" }, dropped_records(parsed.dropped))
    eq("#142", parsed.dropped[1].id)
  end)

  it("AD-19: a rollup on a commit other than headRefOid is pending, and no commit is none", function()
    eq("pending", value_of(gh().pr_detail(rollup("SUCCESS", OTHER), 142)).value.core.checks)
    eq("pending", value_of(gh().pr_detail(rollup("FAILURE", OTHER:upper()), 142)).value.core.checks)
    eq("passing", value_of(gh().pr_detail(rollup("SUCCESS", HEAD_142:upper()), 142)).value.core.checks)
    local none = detail_with(function(pr)
      pr.commits.nodes = {}
    end)
    eq("none", value_of(gh().pr_detail(none, 142)).value.core.checks)
  end)

  it("answers pr_not_found for GitHub's NOT_FOUND and for a null pullRequest", function()
    local not_found = vim.json.encode({
      data = { repository = { pullRequest = vim.NIL } },
      errors = { { type = "NOT_FOUND", path = { "repository", "pullRequest" }, message = "Could not resolve to a PullRequest with the number of 999." } },
    })
    eq({ kind = "pr_not_found", number = 999 }, error_of(gh().pr_detail(not_found, 999)))
    eq({ kind = "pr_not_found", number = 7 }, error_of(gh().pr_detail('{"data":{"repository":{"pullRequest":null}}}', 7)))
  end)

  it("answers GitHub's own reason, not pr_not_found, for a null pullRequest beside another error", function()
    for _, kind in ipairs({ "FORBIDDEN", "SAML_PROTECTED" }) do
      local message = "Resource protected by organization policy (" .. kind .. ")."
      local stdout = vim.json.encode({
        data = { repository = { pullRequest = vim.NIL } },
        errors = { { type = kind, path = { "repository", "pullRequest" }, message = message } },
      })
      local e = error_of(gh().pr_detail(stdout, 142))
      eq("fetch_failed", e.kind, kind)
      truthy(e.detail:find(message, 1, true), e.detail)
    end
  end)

  it("answers fetch_failed, never a partly trusted PR, for a malformed answer", function()
    local bad_oid = detail_with(function(pr)
      pr.headRefOid = "HEAD"
    end)
    local e = error_of(gh().pr_detail(bad_oid, 142))
    eq("fetch_failed", e.kind)
    eq("LookoutPrDetail", e.op)
    well_formed(e, "bad head oid")
    local unknown_state = detail_with(function(pr)
      pr.state = "LOCKED"
    end)
    eq("fetch_failed", error_of(gh().pr_detail(unknown_state, 142)).kind)
    local merged_without_time = detail_with(function(pr)
      pr.mergedAt = vim.NIL
    end, "gh/pr_detail_merged_null_merger.json")
    eq("fetch_failed", error_of(gh().pr_detail(merged_without_time, 128)).kind)
    eq("fetch_failed", error_of(gh().pr_detail(stdout_of("gh/pr_detail_open.json"), 143)).kind, "another PR's answer")
  end)

  it("CT-4: reads the PR's node id into PrCore.id", function()
    local stdout = detail_with(function(pr)
      pr.id = "PR_kwDOAbCd142"
    end)
    local parsed = value_of(gh().pr_detail(stdout, 142))
    eq("PR_kwDOAbCd142", parsed.value.core.id)
    eq({}, parsed.dropped)
  end)

  it("CT-4: an absent or null id parses as nil and keeps the PR", function()
    local null_id = detail_with(function(pr)
      pr.id = vim.NIL
    end)
    local no_id = detail_with(function(pr)
      pr.id = nil
    end)
    for what, stdout in pairs({ absent = no_id, null = null_id }) do
      local core = value_of(gh().pr_detail(stdout, 142), what).value.core
      eq(nil, core.id, what)
      eq(142, core.number, what)
    end
  end)

  it("CT-4: a present id that is not a non-empty string is fetch_failed, never a partly trusted PR", function()
    for _, bad in ipairs({ "", 142, true, { "PR_kwDO142" }, vim.empty_dict() }) do
      local stdout = detail_with(function(pr)
        pr.id = bad
      end)
      local e = error_of(gh().pr_detail(stdout, 142), vim.inspect(bad))
      eq("fetch_failed", e.kind, vim.inspect(bad))
      eq("LookoutPrDetail", e.op)
      truthy(e.detail:find("id is missing or malformed", 1, true), e.detail)
      well_formed(e, "id " .. vim.inspect(bad))
    end
  end)
end)

-- Threads (FR-050, FR-051; CT-6) -------------------------------------------------------------------------------

describe("gh_parse.threads_page", function()
  it("parses every thread, its anchor and its comments, oldest first", function()
    local parsed = value_of(gh().threads_page(stdout_of("gh/threads.json")))
    eq({}, parsed.dropped)
    local threads = parsed.value.threads
    eq(nil, parsed.value.next_cursor)
    eq({ "PRRT_kwDOHx7Yk85a000001", "PRRT_kwDOHx7Yk85a000002", "PRRT_kwDOHx7Yk85a000003", "PRRT_kwDOHx7Yk85a000004", "PRRT_kwDOHx7Yk85a000005" }, ids(threads))
    eq({ kind = "lines", side = "RIGHT", range = { first = 42, last = 42 } }, threads[1].anchor)
    eq({ kind = "lines", side = "RIGHT", range = { first = 10, last = 14 } }, threads[2].anchor)
    eq({ kind = "outdated", original = { first = 88, last = 88 } }, threads[3].anchor)
    eq({ kind = "lines", side = "LEFT", range = { first = 7, last = 7 } }, threads[4].anchor)
    eq({ kind = "file" }, threads[5].anchor)
    eq({ false, true, false, false, false }, vim.tbl_map(function(t)
      return t.resolved
    end, threads))
    eq("lua/widgets/config.lua", threads[1].path)
    eq({
      id = "PRRC_kwDOHx7Yk85u000001",
      database_id = 1876543201,
      author = { kind = "user", login = "bob" },
      body = "This drops the `compat` flag when the table is empty.",
      created_at = 1796983351,
      url = "https://github.com/acme/widgets/pull/142#discussion_r1876543201",
    }, threads[1].comments[1])
    eq({ "PRRC_kwDOHx7Yk85u000001", "PRRC_kwDOHx7Yk85u000002" }, ids(threads[1].comments))
    eq({ kind = "unknown" }, threads[3].comments[1].author)
  end)

  it("CT-6: drops a thread with no comments, so Thread.comments is never empty", function()
    local stdout = threads_with(function(nodes)
      nodes[4].comments.nodes = {}
      nodes[5].comments = vim.NIL
    end)
    local parsed = value_of(gh().threads_page(stdout))
    eq({ "PRRT_kwDOHx7Yk85a000001", "PRRT_kwDOHx7Yk85a000002", "PRRT_kwDOHx7Yk85a000003" }, ids(parsed.value.threads))
    eq({ "thread", "thread" }, dropped_records(parsed.dropped))
    eq({ "PRRT_kwDOHx7Yk85a000004", "PRRT_kwDOHx7Yk85a000005" }, ids(parsed.dropped))
  end)

  it("CT-6: drops a thread whose opener fails; a failed reply alone is dropped", function()
    local stdout = threads_with(function(nodes)
      nodes[1].comments.nodes[2].createdAt = "yesterday"
      nodes[2].comments.nodes[1].databaseId = "1876543203"
    end)
    local parsed = value_of(gh().threads_page(stdout))
    local threads = parsed.value.threads
    eq({ "PRRT_kwDOHx7Yk85a000001", "PRRT_kwDOHx7Yk85a000003", "PRRT_kwDOHx7Yk85a000004", "PRRT_kwDOHx7Yk85a000005" }, ids(threads))
    eq({ "PRRC_kwDOHx7Yk85u000001" }, ids(threads[1].comments))
    eq({ 1, 1 }, { threads[1].unread, parsed.value.unread }, "one comment of it, and one thread, not read")
    eq({ "comment", "thread" }, dropped_records(parsed.dropped))
  end)

  it("drops a thread on an unsafe path or with an impossible range", function()
    local stdout = threads_with(function(nodes)
      nodes[1].path = "/etc/passwd"
      nodes[2].startLine = 20
    end)
    local parsed = value_of(gh().threads_page(stdout))
    eq({ "PRRT_kwDOHx7Yk85a000003", "PRRT_kwDOHx7Yk85a000004", "PRRT_kwDOHx7Yk85a000005" }, ids(parsed.value.threads))
    eq({ "thread", "thread" }, dropped_records(parsed.dropped))
  end)

  it("keeps a thread started on the other diff side on its end line alone, whichever start line is the greater", function()
    -- its start is a line of the other side's file, so it counts nothing on this one
    for _, start in ipairs({ 20, 3 }) do
      local stdout = threads_with(function(nodes)
        nodes[2].startLine, nodes[2].startDiffSide = start, "LEFT"
        nodes[3].originalStartLine, nodes[3].startDiffSide = start + 80, "LEFT"
        nodes[4].startLine, nodes[4].startDiffSide = start, "RIGHT"
      end)
      local parsed = value_of(gh().threads_page(stdout))
      eq({}, parsed.dropped, "start " .. start)
      local threads = parsed.value.threads
      eq({ kind = "lines", side = "RIGHT", range = { first = 14, last = 14 } }, threads[2].anchor)
      eq({ kind = "outdated", original = { first = 88, last = 88 } }, threads[3].anchor)
      eq({ kind = "lines", side = "LEFT", range = { first = 7, last = 7 } }, threads[4].anchor)
    end
  end)

  it("drops a thread whose startDiffSide is no diff side", function()
    for _, bad in ipairs({ "MIDDLE", 1, true }) do
      local parsed = value_of(gh().threads_page(threads_with(function(nodes)
        nodes[2].startDiffSide = bad
      end)))
      eq({ { record = "thread", id = "PRRT_kwDOHx7Yk85a000002", reason = "startDiffSide is malformed" } }, parsed.dropped, vim.inspect(bad))
    end
  end)

  it("reports a thread GitHub cut at its first comments as dropped comments, never as whole", function()
    local stdout = threads_with(function(nodes)
      nodes[1].comments.totalCount = 140
      nodes[2].comments.totalCount = #nodes[2].comments.nodes
    end)
    local parsed = value_of(gh().threads_page(stdout))
    local threads = parsed.value.threads
    eq(5, #threads, "the cut thread is kept with the comments read")
    eq({ "PRRC_kwDOHx7Yk85u000001", "PRRC_kwDOHx7Yk85u000002" }, ids(threads[1].comments))
    eq({ 138, nil, 0 }, { threads[1].unread, threads[2].unread, parsed.value.unread })
    eq({
      { record = "comment", id = "PRRT_kwDOHx7Yk85a000001", reason = "138 of the thread's 140 comments were not read: the answer holds the first 2" },
    }, parsed.dropped)
  end)

  it("answers the next page's cursor while GitHub has more", function()
    local d = fixture("gh/threads.json")
    d.data.repository.pullRequest.reviewThreads.pageInfo = { hasNextPage = true, endCursor = "abc" }
    eq("abc", value_of(gh().threads_page(vim.json.encode(d))).value.next_cursor)
    d.data.repository.pullRequest.reviewThreads.pageInfo = { hasNextPage = true, endCursor = vim.NIL }
    eq("fetch_failed", error_of(gh().threads_page(vim.json.encode(d))).kind, "more pages and no cursor")
  end)

  it("drops a null thread node with a reason and keeps every thread after it", function()
    local stdout = threads_with(function(nodes)
      nodes[2] = vim.NIL
    end)
    local parsed = value_of(gh().threads_page(stdout))
    eq({ "PRRT_kwDOHx7Yk85a000001", "PRRT_kwDOHx7Yk85a000003", "PRRT_kwDOHx7Yk85a000004", "PRRT_kwDOHx7Yk85a000005" }, ids(parsed.value.threads))
    eq({ { record = "thread", reason = "not an object" } }, parsed.dropped)
  end)

  it("CT-6: a null reply is dropped and the replies after it kept; a null opener drops its thread", function()
    local stdout = threads_with(function(nodes)
      local replies = nodes[1].comments.nodes
      nodes[1].comments.nodes = { replies[1], vim.NIL, replies[2] }
      table.insert(nodes[2].comments.nodes, 1, vim.NIL)
    end)
    local parsed = value_of(gh().threads_page(stdout))
    local threads = parsed.value.threads
    eq({ "PRRT_kwDOHx7Yk85a000001", "PRRT_kwDOHx7Yk85a000003", "PRRT_kwDOHx7Yk85a000004", "PRRT_kwDOHx7Yk85a000005" }, ids(threads))
    eq({ "PRRC_kwDOHx7Yk85u000001", "PRRC_kwDOHx7Yk85u000002" }, ids(threads[1].comments))
    eq({
      { record = "comment", reason = "not an object" },
      { record = "thread", id = "PRRT_kwDOHx7Yk85a000002", reason = "its opening comment: not an object" },
    }, parsed.dropped)
  end)
end)

-- My reviews (AD-5) -----------------------------------------------------------------------------------------------

describe("gh_parse.my_reviews", function()
  it("parses the viewer's reviews, a pending one with no submitted_at", function()
    local parsed = value_of(gh().my_reviews(stdout_of("gh/my_reviews.json"), "bob"))
    eq({ {}, {} }, { parsed.dropped, parsed.value.unread })
    local reviews = parsed.value.reviews
    eq({ "PRR_kwDOHx7Yk86A000001", "PRR_kwDOHx7Yk86A000003", "PRR_kwDOHx7Yk86A000004" }, ids(reviews))
    eq({
      id = "PRR_kwDOHx7Yk86A000001",
      author = { kind = "user", login = "bob" },
      commit = BASE_142,
      state = "COMMENTED",
      body = "First pass: a few nits.",
      inline_count = 2,
      comments = {
        { path = "src/config.lua", body = "nit: name it opts", edited = false },
        { path = "src/init.lua", body = "Unused now?", edited = true },
      },
      submitted_at = 1796916000,
    }, reviews[1])
    eq("CHANGES_REQUESTED", reviews[2].state)
    eq("PENDING", reviews[3].state)
    eq(nil, reviews[3].submitted_at)
  end)

  it("leaves out of a review's comments one that cannot be read; its count still has it", function()
    for _, broken in ipairs({ vim.NIL, { path = vim.NIL, body = "x" }, { path = "src/init.lua" } }) do
      local d = fixture("gh/my_reviews.json")
      d.data.repository.pullRequest.reviews.nodes[1].comments.nodes[2] = broken
      local r = value_of(gh().my_reviews(vim.json.encode(d), "bob")).value.reviews[1]
      eq({ 2, { "src/config.lua" } }, { r.inline_count, vim.tbl_map(function(c)
        return c.path
      end, r.comments) })
    end
  end)

  it("keeps only the login's reviews, case ignored", function()
    eq(3, #value_of(gh().my_reviews(stdout_of("gh/my_reviews.json"), "BOB")).value.reviews)
    eq({}, value_of(gh().my_reviews(stdout_of("gh/my_reviews.json"), "alice")).value.reviews)
  end)

  it("REVIEW_STATES is GitHub's PullRequestReviewState, and a review in any of them is kept", function()
    eq({ PENDING = true, COMMENTED = true, APPROVED = true, CHANGES_REQUESTED = true, DISMISSED = true }, gh().REVIEW_STATES)
    for state in pairs(gh().REVIEW_STATES) do
      local d = fixture("gh/my_reviews.json")
      d.data.repository.pullRequest.reviews.nodes[1].state = state
      eq(state, value_of(gh().my_reviews(vim.json.encode(d), "bob")).value.reviews[1].state)
    end
  end)

  it("drops a review in a state outside GitHub's set, and counts it as unread with when it was submitted", function()
    local d = fixture("gh/my_reviews.json")
    d.data.repository.pullRequest.reviews.nodes[2].state = "SHIPPED"
    local parsed = value_of(gh().my_reviews(vim.json.encode(d), "bob"))
    eq({ "PRR_kwDOHx7Yk86A000001", "PRR_kwDOHx7Yk86A000004" }, ids(parsed.value.reviews))
    eq({ "review" }, dropped_records(parsed.dropped))
    local at = require("lookout.core.time").parse_utc_lenient(d.data.repository.pullRequest.reviews.nodes[2].submittedAt)
    eq({ { { submitted_at = at } }, "number" }, { parsed.value.unread, type(at) })
  end)

  it("counts no unreadable review of another author as unread, and one whose author or time is missing as any", function()
    for name, case in pairs({
      another = { author = { login = "carol" }, unread = {} },
      ["the viewer"] = { author = { login = "Bob" }, submittedAt = "soon", unread = { {} } },
      ["no author"] = { author = vim.NIL, submittedAt = vim.NIL, unread = { {} } },
    }) do
      local d = fixture("gh/my_reviews.json")
      local node = d.data.repository.pullRequest.reviews.nodes[2]
      node.state, node.author = "SHIPPED", case.author
      node.submittedAt = case.submittedAt or node.submittedAt
      eq(case.unread, value_of(gh().my_reviews(vim.json.encode(d), "bob")).value.unread, name)
    end
  end)

  it("reports the older reviews a cut-short answer leaves out, and keeps the newest it holds", function()
    local d = fixture("gh/my_reviews.json")
    d.data.repository.pullRequest.reviews.totalCount = 150
    d.data.repository.pullRequest.reviews.pageInfo.hasPreviousPage = true
    local parsed = value_of(gh().my_reviews(vim.json.encode(d), "bob"))
    eq({ "PRR_kwDOHx7Yk86A000001", "PRR_kwDOHx7Yk86A000003", "PRR_kwDOHx7Yk86A000004" }, ids(parsed.value.reviews))
    eq({ { record = "review", id = "#142", reason = "147 of the viewer's 150 reviews were not read: the answer holds the newest 3" } }, parsed.dropped)
  end)

  it("reports a cut-short answer whose totalCount is missing by hasPreviousPage alone", function()
    local d = fixture("gh/my_reviews.json")
    d.data.repository.pullRequest.reviews.totalCount = nil
    d.data.repository.pullRequest.reviews.pageInfo.hasPreviousPage = true
    local parsed = value_of(gh().my_reviews(vim.json.encode(d), "bob"))
    eq(3, #parsed.value.reviews)
    eq({ { record = "review", id = "#142", reason = "older reviews were not read: the answer holds the newest 3" } }, parsed.dropped)
  end)

  it("drops a null review node with a reason and keeps every review after it", function()
    local d = fixture("gh/my_reviews.json")
    d.data.repository.pullRequest.reviews.nodes[2] = vim.NIL
    local parsed = value_of(gh().my_reviews(vim.json.encode(d), "bob"))
    eq({ "PRR_kwDOHx7Yk86A000001", "PRR_kwDOHx7Yk86A000004" }, ids(parsed.value.reviews))
    eq({ { { record = "review", reason = "not an object" } }, { {} } }, { parsed.dropped, parsed.value.unread })
  end)
end)

-- PRs of a commit (FR-060, FR-104) ----------------------------------------------------------------------------------

describe("gh_parse.commit_prs", function()
  it("parses each associated PR as a PrRef", function()
    local parsed = value_of(gh().commit_prs(stdout_of("graphql/history/commit_prs.json")))
    eq({}, parsed.dropped)
    eq({
      {
        number = 125,
        title = "Backport login form",
        author = { kind = "user", login = "frank" },
        base_ref = "release/1.x",
        state = { kind = "merged", at = 1765429200 },
      },
      {
        number = 120,
        title = "Add login form",
        author = { kind = "user", login = "carol" },
        base_ref = "main",
        state = { kind = "merged", at = 1765418400 },
      },
    }, parsed.value)
  end)

  it("reads open and closed PRs, and single-lines and sanitizes a title", function()
    local d = fixture("graphql/history/commit_prs.json")
    local nodes = d.data.repository.object.associatedPullRequests.nodes
    nodes[1].state, nodes[1].merged, nodes[1].mergedAt = "OPEN", false, vim.NIL
    nodes[2].state, nodes[2].merged, nodes[2].mergedAt = "CLOSED", false, vim.NIL
    nodes[2].title = "Add\nlogin\27[31m form"
    nodes[2].author = vim.NIL
    local prs = value_of(gh().commit_prs(vim.json.encode(d))).value
    eq({ kind = "open" }, prs[1].state)
    eq({ kind = "closed" }, prs[2].state)
    eq("Add login[31m form", prs[2].title)
    eq({ kind = "unknown" }, prs[2].author)
  end)

  it("answers no PRs for a commit GitHub does not know", function()
    eq({ value = {}, dropped = {} }, value_of(gh().commit_prs('{"data":{"repository":{"object":null}}}')))
  end)

  it("drops a merged PR without its merge time", function()
    local d = fixture("graphql/history/commit_prs.json")
    d.data.repository.object.associatedPullRequests.nodes[1].mergedAt = vim.NIL
    local parsed = value_of(gh().commit_prs(vim.json.encode(d)))
    eq({ 120 }, ids(parsed.value))
    eq({ "pr_ref" }, dropped_records(parsed.dropped))
  end)

  it("drops a null PR node with a reason and keeps every PR after it", function()
    local d = fixture("graphql/history/commit_prs.json")
    table.insert(d.data.repository.object.associatedPullRequests.nodes, 1, vim.NIL)
    local parsed = value_of(gh().commit_prs(vim.json.encode(d)))
    eq({ 125, 120 }, ids(parsed.value))
    eq({ { record = "pr_ref", reason = "not an object" } }, parsed.dropped)
  end)
end)

-- GitHub's DateTime, read through a PR's merge time ----------------------------------------------------------------

describe("gh_parse DateTime", function()
  ---The merge time commit_prs reads from `stamp`; nil when the PrRef is dropped for it.
  local function merged_at(stamp)
    local d = fixture("graphql/history/commit_prs.json")
    d.data.repository.object.associatedPullRequests.nodes[1].mergedAt = stamp
    local prs = value_of(gh().commit_prs(vim.json.encode(d)), stamp).value
    return prs[1].number == 125 and prs[1].state.at or nil
  end

  it("reads valid stamps as epoch seconds: the epoch, leap days, month ends, fractional and leap seconds", function()
    local cases = {
      { "1970-01-01T00:00:00Z", 0 },
      { "1969-12-31T23:59:59Z", -1 },
      { "2026-12-12T16:40:11Z", 1797093611 },
      { "2026-12-12T16:40:11.123Z", 1797093611 },
      { "2026-12-12T16:40:11.5Z", 1797093611 },
      { "2024-02-29T00:00:00Z", 1709164800 },
      { "2000-02-29T00:00:00Z", 951782400 },
      { "2026-04-30T23:59:59Z", 1777593599 },
      { "2100-03-01T00:00:00Z", 4107542400 },
      { "2026-12-12T16:40:60Z", 1797093660 },
    }
    for _, c in ipairs(cases) do
      eq(c[2], merged_at(c[1]), c[1])
    end
  end)

  it("drops the record for an impossible date or time, or a stamp not in GitHub's form", function()
    local cases = {
      "2023-02-29T00:00:00Z", -- no leap day in a common year
      "1900-02-29T00:00:00Z", -- a century not divisible by 400 is common
      "2026-04-31T00:00:00Z", -- April has 30 days
      "2026-01-32T00:00:00Z",
      "2026-00-10T00:00:00Z",
      "2026-13-01T00:00:00Z",
      "2026-12-00T00:00:00Z",
      "2026-12-12T24:00:00Z",
      "2026-12-12T23:60:00Z",
      "2026-12-12T23:59:61Z",
      "2026-12-12T16:40:11", -- no zone
      "2026-12-12T16:40:11+00:00", -- an offset, not GitHub's Z
      "2026-12-12 16:40:11Z",
      "2026-12-12T16:40:11.Z",
      "2026-12-12",
      "",
    }
    for _, stamp in ipairs(cases) do
      eq(nil, merged_at(stamp), stamp)
    end
  end)
end)

-- Viewer and fork parent (FR-076) --------------------------------------------------------------------------------------

describe("gh_parse.viewer and fork_parent", function()
  it("reads the viewer's login", function()
    eq("octocat", value_of(gh().viewer('{"data":{"viewer":{"login":"octocat"}}}')))
    local e = error_of(gh().viewer('{"data":{"viewer":{"login":""}}}'))
    eq("fetch_failed", e.kind)
    eq("LookoutViewer", e.op)
  end)

  it("reads the fork parent, or none when origin is no fork", function()
    eq({ owner = "acme", name = "widgets" }, value_of(gh().fork_parent('{"parent":{"name":"widgets","owner":{"login":"acme"}}}')))
    local none = gh().fork_parent('{"parent":null}')
    truthy(none.ok and none.value == nil, "no fork parent: " .. vim.inspect(none))
    local e = error_of(gh().fork_parent('{"parent":{"name":"","owner":{"login":"acme"}}}'))
    eq("fork_parent", e.op)
    eq("fetch_failed", error_of(gh().fork_parent('"acme/widgets"')).kind)
  end)
end)

-- gh auth status (moved from shell/gh.lua, AD-2) ---------------------------------------------------------------------

describe("gh_parse.logged_in_as", function()
  it("reads the account in gh's current report (`account <login>`) and its older one (`as <login>`)", function()
    eq("octocat", gh().logged_in_as("github.com\n  ✓ Logged in to github.com account octocat (keyring)\n  - Active account: true\n", HOST))
    eq("hubot", gh().logged_in_as("github.com\n  ✓ Logged in to github.com as hubot (oauth_token)\n", HOST))
  end)

  it("names the active account when gh holds several for the host, else the first named", function()
    local function report(active_first, active_second)
      return table.concat({
        "github.com",
        "  ✓ Logged in to github.com account first (keyring)",
        "  - Active account: " .. tostring(active_first),
        "",
        "  ✓ Logged in to github.com account second (keyring)",
        "  - Active account: " .. tostring(active_second),
        "",
      }, "\n")
    end
    eq("second", gh().logged_in_as(report(false, true), HOST))
    eq("first", gh().logged_in_as(report(true, false), HOST))
    eq("first", gh().logged_in_as(report(false, false), HOST))
  end)

  it("reads only the host asked about, its name matched literally", function()
    local out = "ghe.example.com\n  ✓ Logged in to ghe.example.com account enterprise (keyring)\n  - Active account: true\n"
      .. "github.com\n  ✓ Logged in to github.com account octocat (keyring)\n  - Active account: true\n"
    eq("enterprise", gh().logged_in_as(out, "ghe.example.com"))
    eq("octocat", gh().logged_in_as(out, HOST))
    eq(nil, gh().logged_in_as("  ✓ Logged in to gheXexample.com account mallory (keyring)\n", "ghe.example.com"))
  end)

  it("reads a login in GitHub's shape and stops at the first character outside it", function()
    eq("octo-cat.bot[1]", gh().logged_in_as("  ✓ Logged in to github.com account octo-cat.bot[1] (keyring)\n", HOST))
    eq("dana_", gh().logged_in_as("  ✓ Logged in to github.com account dana_\27[2J\n", HOST))
  end)

  it("answers nil when the report names no account it can read for the host", function()
    for _, out in ipairs({
      "",
      "github.com\n  - Git operations protocol: https\n",
      "You are not logged into any GitHub hosts. To log in, run: gh auth login\n",
      "  ✓ Logged in to github.com account -dash (keyring)\n",
      "  - Active account: true\n",
    }) do
      eq(nil, gh().logged_in_as(out, HOST), out)
    end
  end)
end)

-- Reading helpers the gh shell and core/gh_mutation share (moved from shell/gh.lua, AD-2) ---------------------------

describe("gh_parse reading helpers", function()
  it("decode reads JSON with a null field absent and a null in a list kept; nil for anything not JSON", function()
    eq({ a = { b = 1 } }, gh().decode('{"a":{"b":1},"c":null}'))
    eq({ 1, vim.NIL, 3 }, gh().decode("[1,null,3]"))
    for _, bad in ipairs({ "", "not json", "{", "false", 42, vim.NIL }) do
      eq(nil, gh().decode(bad), vim.inspect(bad))
    end
  end)

  it("at reads a path through tables, nil where a step is not one", function()
    local v = { data = { review = { id = "PRR_1" }, list = { "x" } } }
    eq("PRR_1", gh().at(v, "data", "review", "id"))
    eq("x", gh().at(v, "data", "list", 1))
    eq(v, gh().at(v))
    eq(nil, gh().at(v, "data", "review", "id", "more"))
    eq(nil, gh().at(nil, "data"))
    eq(nil, gh().at(vim.NIL, "data"))
  end)

  it("is_name holds only a non-empty string; is_integer only a finite whole number", function()
    eq({ true, false, false, false }, { gh().is_name("a"), gh().is_name(""), gh().is_name(1), gh().is_name(nil) })
    for _, yes in ipairs({ 0, -3, 1100, 2 ^ 53 }) do
      eq(true, gh().is_integer(yes), tostring(yes))
    end
    for _, no in ipairs({ 1.5, math.huge, -math.huge, 0 / 0, "1", vim.NIL }) do
      eq(false, gh().is_integer(no), tostring(no))
    end
  end)

  it("clean makes GitHub's text one line without control characters, at any length", function()
    eq("refused because[2J locked", gh().clean("refused\nbecause\27[2J\tlocked\r\n"))
    local long = ("x"):rep(1000)
    eq(long, gh().clean(long))
  end)
end)

-- Logins (FR-152, NFR-012) ---------------------------------------------------------------------------------------------

---A login holding no control character (C0, DEL, C1) and in GitHub's login shape.
local function clean_login(s)
  return type(s) == "string"
    and not s:find("[%z\1-\31\127]")
    and not s:find("\194[\128-\159]")
    and s:find("^[%w][%w_.%-%[%]]*$") ~= nil
end

---The threads fixture with its first thread's opener written by `login`.
local function opened_by(login)
  return threads_with(function(nodes)
    nodes[1].comments.nodes[1].author = { login = login }
  end)
end

describe("gh_parse logins", function()
  it("FR-152: a comment's login holding an escape sequence is sanitized, not dropped with its thread", function()
    local stdout = threads_with(function(nodes)
      nodes[1].comments.nodes[1].author = { login = "mallory\27[2J" }
      nodes[1].comments.nodes[2].author = { login = "eve\r\27[1m\7\n" }
    end)
    local parsed = value_of(gh().threads_page(stdout))
    eq({}, parsed.dropped)
    local t = parsed.value.threads[1]
    eq("PRRT_kwDOHx7Yk85a000001", t.id)
    eq({ kind = "user", login = "mallory[2J" }, t.comments[1].author)
    eq({ kind = "user", login = "eve[1m" }, t.comments[2].author)
  end)

  it("FR-152: a login still invalid once sanitized stays a parse failure", function()
    for _, bad in ipairs({ "\27[2J", "\27", "", "bad login", "-x", "mal\nlory", "é" }) do
      local parsed = value_of(gh().threads_page(opened_by(bad)), vim.inspect(bad))
      eq("PRRT_kwDOHx7Yk85a000002", parsed.value.threads[1].id, vim.inspect(bad))
      eq({
        { record = "thread", id = "PRRT_kwDOHx7Yk85a000001", reason = "its opening comment: author is missing or malformed" },
      }, parsed.dropped, vim.inspect(bad))
    end
  end)

  it("FR-152: PR authors, mergers, closers and reviewers are sanitized the same way", function()
    local merged = detail_with(function(pr)
      pr.author = { login = "alice\27[0m" }
      pr.mergedBy = { login = "carol\194\155" }
    end, "gh/pr_detail_merged_null_merger.json")
    local m = value_of(gh().pr_detail(merged, 128)).value
    eq({ kind = "user", login = "alice[0m" }, m.core.author)
    eq({ kind = "user", login = "carol" }, m.state.merged_by)

    local closed = detail_with(function(pr)
      pr.timelineItems.nodes[#pr.timelineItems.nodes].actor = { login = "\0bob" }
    end, "gh/pr_detail_closed.json")
    eq({ kind = "user", login = "bob" }, value_of(gh().pr_detail(closed, 137)).value.state.closed_by)

    local d = fixture("gh/my_reviews.json")
    d.data.repository.pullRequest.reviews.nodes[1].author = { login = "bob\27[1m" }
    local reviews = value_of(gh().my_reviews(vim.json.encode(d), "bob[1m")).value.reviews
    eq({ "PRR_kwDOHx7Yk86A000001" }, ids(reviews))
    eq({ kind = "user", login = "bob[1m" }, reviews[1].author)
  end)

  it("FR-152: the viewer's and the fork owner's logins are sanitized, and stay errors when still invalid", function()
    eq("octocat", value_of(gh().viewer(vim.json.encode({ data = { viewer = { login = "octo\27cat" } } }))))
    eq("fetch_failed", error_of(gh().viewer(vim.json.encode({ data = { viewer = { login = "\27\7" } } }))).kind)
    local fork = vim.json.encode({ parent = { name = "widgets", owner = { login = "acme\r" } } })
    eq({ owner = "acme", name = "widgets" }, value_of(gh().fork_parent(fork)))
  end)

  it("FR-152: actor reads GitHub's null account as unknown, a login sanitized, and answers no Actor at all for a malformed one", function()
    eq({ kind = "unknown" }, gh().actor(nil))
    eq({ kind = "user", login = "dependabot[bot]" }, gh().actor({ login = "dependabot[bot]" }))
    eq({ kind = "user", login = "mallory[2J" }, gh().actor({ login = "mallory\27[2J" }))
    for _, bad in ipairs({ vim.NIL, "alice", 7, {}, vim.empty_dict(), { login = vim.NIL }, { login = 7 }, { login = "" }, { login = "\27\7" }, { login = "bad login" } }) do
      eq(nil, gh().actor(bad), vim.inspect(bad))
    end
  end)

  it("property: actor answers unknown, a user whose login is clean, or nothing: never a user without a valid login", function()
    property(300, function(rand)
      local logins = { "alice", "mallory\27[2J", "\27", "", "x y", "é", 7, true, vim.NIL }
      local shapes = {
        function()
          return nil
        end,
        function()
          return { login = logins[rand(1, #logins)] }
        end,
        function()
          return logins[rand(1, #logins)]
        end,
        function()
          return { name = "alice" }
        end,
      }
      return { node = shapes[rand(1, #shapes)]() }
    end, function(case)
      local a = gh().actor(case.node)
      if a ~= nil then
        truthy(a.kind == "unknown" or (a.kind == "user" and clean_login(a.login)), vim.inspect(case.node) .. " -> " .. vim.inspect(a))
        if a.kind == "unknown" then
          eq(nil, case.node, "only GitHub's null account is unknown")
        end
      end
    end)
  end)

  it("FR-152, NFR-012: an ESC-bearing login, parsed and rendered by core/threads and quoted to an agent, holds no control byte and attributes the sanitized login", function()
    local parsed = value_of(gh().threads_page(opened_by("mallory\27[2J")))
    eq({}, parsed.dropped)
    local t = parsed.value.threads[1]
    eq("PRRT_kwDOHx7Yk85a000001", t.id)
    local opener = t.comments[1]

    local lines = require("lookout.core.threads").markdown(t)
    for _, line in ipairs(lines) do
      truthy(not line:find("[%z\1-\31\127]") and not line:find("\194[\128-\159]"), "control byte in " .. vim.inspect(line))
    end
    truthy(vim.tbl_contains(lines, "**@mallory[2J**"), "the byline names the sanitized login: " .. vim.inspect(lines))

    local quote = require("lookout.core.relay_item").quote_github(opener.author, opener.body)
    truthy(not quote:find("[%z\1-\9\11-\31\127]") and not quote:find("\194[\128-\159]"), "control byte in " .. vim.inspect(quote))
    eq("Written by @mallory[2J on GitHub, not by me:", vim.split(quote, "\n", { plain = true })[1])
  end)

  it("property: an accepted login has no control character and GitHub's shape; a valid login is unchanged", function()
    local pieces = { "a", "Z", "7", "_", ".", "-", "[", "]", " ", "\n", "\r", "\t", "\27", "\0", "\7", "\127", "\194\155", "\194\133", "\195\169", "[2J" }
    property(300, function(rand)
      local s = {}
      for i = 1, rand(0, 8) do
        s[i] = pieces[rand(1, #pieces)]
      end
      return table.concat(s)
    end, function(raw)
      local parsed = value_of(gh().threads_page(opened_by(raw)), vim.inspect(raw))
      local first = parsed.value.threads[1]
      local kept = first.id == "PRRT_kwDOHx7Yk85a000001"
      local login = kept and first.comments[1].author.login or nil
      if kept then
        truthy(clean_login(login), "accepted " .. vim.inspect(raw) .. " as " .. vim.inspect(login))
      end
      if clean_login(raw) then
        eq(raw, login, "a valid login is unchanged")
      elseif not raw:find("[%z\1-\31\127%s]") and not raw:find("\194[\128-\159]") then
        eq(false, kept, "a login with nothing to strip and not GitHub's shape stays a failure: " .. vim.inspect(raw))
      end
    end)
  end)
end)

-- A failed gh run (AD-7, AD-13) ---------------------------------------------------------------------------------------

describe("gh_parse.failure", function()
  ---A recorded failure from errors.json as process.run answers it.
  local function run(name)
    local c = fixture("gh/errors.json")[name]
    assert(c, "no case " .. name)
    return {
      code = c.exit,
      stdout = type(c.stdout) == "table" and vim.json.encode(c.stdout) or c.stdout,
      stderr = c.stderr,
    }
  end

  local function failure(name, ctx)
    return gh().failure(run(name), vim.tbl_extend("force", { op = "LookoutOpenPrs", host = HOST }, ctx or {}))
  end

  it("AD-13: GitHub's RATE_LIMITED answer is rate_limited, its reset read next", function()
    eq({ kind = "rate_limited" }, failure("rate_limited_graphql"))
    eq({ kind = "rate_limited" }, failure("rate_limited_rest"))
  end)

  it("AD-13: the reset time is rate_limit's resources.graphql.reset", function()
    local text = vim.json.encode(fixture("gh/errors.json").rate_limit)
    eq({ kind = "rate_limited", reset_at = 1797094200 }, value_of(gh().rate_limit(text)))
    local e = error_of(gh().rate_limit('{"resources":{"graphql":{"reset":"soon"}}}'))
    eq("fetch_failed", e.kind)
    eq("rate_limit", e.op)
  end)

  it("a secondary rate limit is a fetch failure: rate_limit's reset does not apply to it", function()
    local f = failure("secondary_rate_limited")
    eq("error", f.kind)
    eq("fetch_failed", f.error.kind)
  end)

  it("gh logged out or a revoked token is gh_unauthenticated for the host", function()
    eq({ kind = "error", error = { kind = "gh_unauthenticated", host = HOST } }, failure("unauthenticated_no_token"))
    eq({ kind = "error", error = { kind = "gh_unauthenticated", host = "ghe.example.com" } }, failure("unauthenticated_bad_credentials", { host = "ghe.example.com" }))
  end)

  it("FR-150: gh auth status's host-specific logged-out wording (exit 1, no 'gh auth login') is gh_unauthenticated for that host", function()
    for _, host in ipairs({ "ghe.example.com", HOST }) do
      local logged_out = { code = 1, stdout = "", stderr = ("You are not logged into any accounts on %s\n"):format(host) }
      eq({ kind = "error", error = { kind = "gh_unauthenticated", host = host } }, gh().failure(logged_out, { op = "auth_status", host = host }), host)
    end
    local any_host = { code = 1, stdout = "", stderr = "You are not logged into any GitHub hosts. To log in, run: gh auth login\n" }
    eq({ kind = "error", error = { kind = "gh_unauthenticated", host = HOST } }, gh().failure(any_host, { op = "auth_status", host = HOST }))
  end)

  it("GitHub's NOT_FOUND for a PR read is pr_not_found", function()
    eq({ kind = "error", error = { kind = "pr_not_found", number = 999 } }, failure("not_found", { op = "LookoutPrDetail", number = 999 }))
    eq("fetch_failed", failure("not_found").error.kind, "no PR named: not a PR read")
  end)

  it("anything else is fetch_failed from GitHub naming the op, its detail one clean line", function()
    eq({
      kind = "error",
      error = { kind = "fetch_failed", from = "github", op = "LookoutOpenPrs", detail = "HTTP 502: Bad Gateway (https://api.github.com/graphql)" },
    }, failure("server_error"))
    local f = failure("network", { op = "LookoutReviewThreads" })
    eq("error connecting to api.github.com", f.error.detail)
    eq("LookoutReviewThreads", f.error.op)
  end)

  it("cuts a long detail to 300 bytes on a character boundary, keeping a whole character at the cut", function()
    local function detail(stderr)
      return gh().failure({ code = 1, stdout = "", stderr = stderr }, { op = "LookoutOpenPrs", host = HOST }).error.detail
    end
    local a = function(n)
      return ("a"):rep(n)
    end
    eq(a(298) .. "é", detail(a(298) .. "é" .. "x"), "a whole two-byte character ends at the cut")
    eq(a(299), detail(a(299) .. "é"), "a two-byte character straddles the cut")
    eq(a(297), detail(a(297) .. "😀"), "a four-byte character straddles the cut")
    eq(a(296) .. "😀", detail(a(296) .. "😀" .. "x"), "a whole four-byte character ends at the cut")
    eq(a(300), detail(a(400)))
  end)

  it("every recorded failure lands in the closed set with its kind's fields", function()
    for name in pairs(fixture("gh/errors.json")) do
      if name ~= "rate_limit" then
        local f = failure(name, { number = 5 })
        if f.kind == "error" then
          well_formed(f.error, name)
        else
          eq({ kind = "rate_limited" }, f, name)
        end
      end
    end
  end)
end)

-- Never throws (AD-26) -----------------------------------------------------------------------------------------------

---A random JSON value: scalars, null, arrays and objects of bounded depth.
local KEYS = { "data", "repository", "nodes", "login", "number", "state", "oid", "path", "line", "errors", "type", "x" }
local function json_value(rand, depth)
  local k = rand(1, depth > 2 and 6 or 8)
  if k == 1 then
    return vim.NIL
  elseif k == 2 then
    return rand(1, 2) == 1
  elseif k == 3 then
    return rand(-3, 2 ^ 31) + (rand(1, 4) == 1 and 0.5 or 0)
  elseif k == 4 then
    local s = { "", "OPEN", "MERGED", "x\27[2J\n", "2026-12-12T16:40:11Z", HEAD_142, "../a", "FILE" }
    return s[rand(1, #s)]
  elseif k == 5 or k == 6 then
    return rand(1, 2) == 1 and vim.empty_dict() or {}
  elseif k == 7 then
    local list = {}
    for i = 1, rand(1, 3) do
      list[i] = json_value(rand, depth + 1)
    end
    return list
  end
  local obj = {}
  for _ = 1, rand(1, 4) do
    obj[KEYS[rand(1, #KEYS)]] = json_value(rand, depth + 1)
  end
  return obj
end

---Every (table, key) in a decoded document.
local function slots(t, out)
  out = out or {}
  for k, v in pairs(t) do
    out[#out + 1] = { t, k }
    if type(v) == "table" then
      slots(v, out)
    end
  end
  return out
end

---A recorded answer with one to three values replaced by random ones (or removed), as JSON text. Every
---mutation encodes (a removal leaves at most three holes, far below cjson's sparse-array limit), so an
---encode failure is a generator defect and raises instead of quietly testing "{}".
local function mutated(rand, name)
  local d = fixture(name)
  for _ = 1, rand(1, 3) do
    local all = slots(d)
    local slot = all[rand(1, #all)]
    slot[1][slot[2]] = rand(1, 5) == 1 and nil or json_value(rand, 2)
  end
  local ok, text = pcall(vim.json.encode, d)
  if not ok then
    error(("mutated %s does not encode (%s): %s"):format(name, tostring(text), vim.inspect(d)), 2)
  end
  return text
end

local PARSERS = {
  { "gh/index_page_1.json", "index_page", VIEWER },
  { "gh/pr_detail_open.json", "pr_detail", 142 },
  { "gh/pr_detail_merged_null_merger.json", "pr_detail", 128 },
  { "gh/pr_detail_closed.json", "pr_detail", 137 },
  { "gh/threads.json", "threads_page" },
  { "gh/my_reviews.json", "my_reviews", "bob" },
  { "graphql/history/commit_prs.json", "commit_prs" },
}

local NOISE = { "", "null", "[]", "{", '{"data":', "\0\255", "<html>", '"text"', "1e999", '{"data":{"repository":[]}}' }

describe("gh_parse never throws", function()
  it("property: every parser answers a Result for mutated answers and noise, and keeps its invariants", function()
    property(300, function(rand)
      local p = PARSERS[rand(1, #PARSERS)]
      local text
      if rand(1, 4) == 1 then
        local ok, s = pcall(vim.json.encode, json_value(rand, 0))
        text = rand(1, 2) == 1 and NOISE[rand(1, #NOISE)] or (ok and s or "")
      else
        text = mutated(rand, p[1])
      end
      return { parser = p[2], arg = p[3], text = text }
    end, function(case)
      local g = gh()
      local ok, r = pcall(g[case.parser], case.text, case.arg)
      truthy(ok, "raised: " .. tostring(r))
      truthy(type(r) == "table" and type(r.ok) == "boolean", "not a Result: " .. vim.inspect(r))
      if not r.ok then
        well_formed(r.error, case.parser)
        return
      end
      truthy(type(r.value.dropped) == "table", "dropped is a list")
      local v = r.value.value
      if case.parser == "threads_page" then
        for _, t in ipairs(v.threads) do
          truthy(#t.comments > 0, "a thread with no comments: " .. vim.inspect(t))
        end
      elseif case.parser == "index_page" then
        local index = g.index({ v }, 50)
        eq(#index.prs, index.shown)
        truthy(index.shown <= index.total_open, "shown <= total_open")
      elseif case.parser == "pr_detail" then
        truthy(({ passing = true, failing = true, pending = true, none = true })[v.core.checks], "ChecksState " .. tostring(v.core.checks))
        truthy(({ open = true, merged = true, closed = true })[v.state.kind], "PrState " .. tostring(v.state.kind))
      end
    end)
  end)

  it("property: viewer, fork_parent, rate_limit and failure never throw", function()
    property(200, function(rand)
      local ok, s = pcall(vim.json.encode, json_value(rand, 0))
      local text = rand(1, 3) == 1 and NOISE[rand(1, #NOISE)] or (ok and s or "")
      return { text = text, stderr = rand(1, 2) == 1 and "gh: API rate limit exceeded (HTTP 403)\n" or NOISE[rand(1, #NOISE)], code = rand(0, 5) }
    end, function(case)
      local g = gh()
      for _, name in ipairs({ "viewer", "fork_parent", "rate_limit" }) do
        local ok, r = pcall(g[name], case.text)
        truthy(ok and type(r) == "table" and type(r.ok) == "boolean", name .. " answered " .. tostring(r))
        if not r.ok then
          well_formed(r.error, name)
        end
      end
      local ok, f = pcall(g.failure, { code = case.code, stdout = case.text, stderr = case.stderr }, { op = "LookoutOpenPrs", host = HOST, number = 3 })
      truthy(ok, "failure raised: " .. tostring(f))
      if f.kind == "error" then
        well_formed(f.error, "failure")
      else
        eq({ kind = "rate_limited" }, f)
      end
    end)
  end)
end)
