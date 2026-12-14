-- core/gh_query: the GraphQL read documents and the one GraphQL call encoding (AD-8; OWN-2).
--
-- Every GraphQL call lookout makes is `gh api graphql --hostname <host> --input -` with one JSON body
-- { query, variables, operationName } on stdin (vim.json.encode). No value reaches gh through -F (which
-- coerces `true`, `123`, `null` and reads `@file`) or -f, and nothing is spliced into a query: a
-- document is a constant, and every input travels in `variables`. The encoding has one owner,
-- gh_query.graphql, which core/gh_mutation.lua reuses; the last describe block scans lua/lookout for a
-- second copy.
--
-- The read documents and their variables are the contract the stand-in gh keys on (types/overlay.lua,
-- types/target.lua, types/comments.lua, the CT-9 and CT-10 headers): LookoutOpenPrs { owner, name,
-- after? }, LookoutPrDetail { owner, name, number }, LookoutReviewThreads { owner, name, number,
-- after? }, LookoutMyReviews { owner, name, number, login }, LookoutCommitPrs { owner, name, oid },
-- LookoutViewer {}.

local function q()
  return require("lookout.core.gh_query")
end

local REPO = { host = "github.com", owner = "lookout", name = "demo" }
local GHE = { host = "ghe.example.com", owner = "acme", name = "widgets" }
local SHA = "0123456789abcdef0123456789abcdef01234567"
local ENCODING_CASES = { "@/etc/hostname", "@x", "true", "123", "null", "-F", "--input", "" }

---The stdin body, decoded with JSON null as nil.
---@param req { argv: string[], stdin: string }
---@return { query: string, variables: table, operationName: string }
local function body_of(req)
  truthy(type(req.stdin) == "string", "stdin is a string: " .. vim.inspect(req))
  return vim.json.decode(req.stdin, { luanil = { object = true, array = true } })
end

---Raises, with `needle` in the message; the module loads outside the guarded call, so a missing
---module fails the test instead of passing it.
local function raises(fn, needle)
  local m = q()
  local ok, e = pcall(fn, m)
  truthy(not ok, "expected a raise containing " .. needle)
  truthy(tostring(e):find(needle, 1, true), ("expected %q in: %s"):format(needle, tostring(e)))
end

---The query has `name` as a whole word (a field, an argument or a type).
local function has_word(query, name)
  return query:find("%f[%w_]" .. vim.pesc(name) .. "%f[^%w_]") ~= nil
end

local function assert_fields(query, fields, what)
  for _, f in ipairs(fields) do
    truthy(has_word(query, f), ("%s asks for %s:\n%s"):format(what, f, query))
  end
end

---The `$variables` a document declares in its operation header, sorted.
local function declared(query)
  local header = query:match("^%s*%a+%s+[%w_]+%s*(%b())") or "()"
  local names = {}
  for v in header:gmatch("%$([%w_]+)") do
    names[#names + 1] = v
  end
  table.sort(names)
  return names
end

local function balanced(query)
  local depth = 0
  for c in query:gmatch("[{}()]") do
    depth = depth + ((c == "{" or c == "(") and 1 or -1)
    if depth < 0 then
      return false
    end
  end
  return depth == 0
end

local function sorted_keys(t)
  local keys = vim.tbl_keys(t)
  table.sort(keys)
  return keys
end

-- Random inputs -----------------------------------------------------------------------------------------

---Any byte string, often one of the encoding cases.
local function any_string(rand)
  if rand(1, 3) == 1 then
    return ENCODING_CASES[rand(1, #ENCODING_CASES)]
  end
  local out = {}
  for i = 1, rand(0, 24) do
    out[i] = string.char(rand(0, 255))
  end
  return table.concat(out)
end

local HOST_CHARS = "abcdefghijklmnopqrstuvwxyz0123456789.-"
local function host(rand)
  local out = { string.char(rand(97, 122)) }
  for i = 2, rand(1, 20) do
    local k = rand(1, #HOST_CHARS)
    out[i] = HOST_CHARS:sub(k, k)
  end
  return table.concat(out)
end

-- The one encoding (OWN-2) ------------------------------------------------------------------------------

describe("gh_query.graphql: the one GraphQL call encoding", function()
  local DOC = "query LookoutProbe($text: String!) { viewer { login } }"

  it("is gh api graphql --hostname <host> --input -, with { query, variables, operationName } on stdin", function()
    local req = q().graphql("github.com", DOC, { text = "hi" })
    eq({ "api", "graphql", "--hostname", "github.com", "--input", "-" }, req.argv)
    eq({ query = DOC, variables = { text = "hi" }, operationName = "LookoutProbe" }, body_of(req))
  end)

  it("names the operation from the document, so the name and the query cannot disagree", function()
    local req = q().graphql("github.com", "  mutation LookoutDoIt($id: ID!) { x(id: $id) { y } }", { id = "1" })
    eq("LookoutDoIt", body_of(req).operationName)
  end)

  it("encodes empty variables as a JSON object, never an array", function()
    local req = q().graphql("github.com", "query LookoutNone { viewer { login } }", {})
    truthy(req.stdin:find('"variables":{}', 1, true), "variables is {}: " .. req.stdin)
  end)

  it("keeps integers as JSON numbers and leaves an absent variable out", function()
    local req = q().graphql("github.com", DOC, { number = 142, after = nil })
    truthy(req.stdin:find('"number":142', 1, true), "number is a JSON integer: " .. req.stdin)
    eq({ "number" }, sorted_keys(body_of(req).variables))
  end)

  it("never passes a value through -F, -f or a field flag", function()
    local req = q().graphql("ghe.example.com", DOC, { text = "@/etc/hostname" })
    for _, a in ipairs(req.argv) do
      truthy(not vim.tbl_contains({ "-F", "-f", "--field", "--raw-field" }, a), "field flag in argv: " .. a)
      truthy(not a:find("^%-%-field=") and not a:find("^%-%-raw%-field="), "field flag in argv: " .. a)
    end
  end)

  it("raises on a document without an operation name (documents are constants: a caller defect)", function()
    raises(function(m)
      m.graphql("github.com", "{ viewer { login } }", {})
    end, "operation name")
    raises(function(m)
      m.graphql("github.com", "query { viewer { login } }", {})
    end, "operation name")
  end)

  it("raises on a host that could read as an option or carries a space or control character", function()
    for _, bad in ipairs({ "-x", "--hostname", "", "a b", "gh\n.com", 7 }) do
      raises(function(m)
        m.graphql(bad, DOC, {})
      end, "host")
    end
  end)

  it("property: any string variable decodes from the stdin JSON byte-equal, never spliced into the query", function()
    local m = q()
    property(function(rand)
      return { text = any_string(rand), other = any_string(rand) }
    end, function(vars)
      local req = m.graphql("github.com", DOC, vars)
      local body = body_of(req)
      eq(vars.text, body.variables.text)
      eq(vars.other, body.variables.other)
      eq(DOC, body.query)
      eq("LookoutProbe", body.operationName)
    end)
  end)

  it("property: the argv is the fixed flags plus the host, and no element from input starts with -", function()
    local m = q()
    property(function(rand)
      return host(rand)
    end, function(h)
      local argv = m.graphql(h, DOC, {}).argv
      eq({ "api", "graphql", "--hostname", h, "--input", "-" }, argv)
      truthy(argv[4]:sub(1, 1) ~= "-", "host starts with -: " .. argv[4])
    end)
  end)
end)

-- The read documents ------------------------------------------------------------------------------------

describe("gh_query reads", function()
  it("open_prs: LookoutOpenPrs, first page without a cursor, the next one after it", function()
    local first = q().open_prs(REPO)
    eq({ "api", "graphql", "--hostname", "github.com", "--input", "-" }, first.argv)
    local b1 = body_of(first)
    eq("LookoutOpenPrs", b1.operationName)
    eq({ owner = "lookout", name = "demo" }, b1.variables)
    local b2 = body_of(q().open_prs(REPO, "Y3Vyc29yOjEwMA=="))
    eq({ owner = "lookout", name = "demo", after = "Y3Vyc29yOjEwMA==" }, b2.variables)
    eq(b1.query, b2.query)
  end)

  it("open_prs: pages of 100 open PRs, newest update first, each with its files and review requests", function()
    eq(100, q().INDEX_PAGE_SIZE)
    local query = body_of(q().open_prs(REPO)).query
    truthy(query:find("pullRequests%(([^)]*)%)"), "pullRequests connection: " .. query)
    local args = query:match("pullRequests(%b())")
    truthy(has_word(args, "OPEN") and args:find("first:%s*100") and args:find("after:%s*%$after"), "page args: " .. args)
    truthy(args:find("UPDATED_AT") and args:find("DESC"), "ordered by updatedAt desc: " .. args)
    truthy(query:find("files%(first:%s*100%)"), "files capped at one page of 100: " .. query)
    truthy(query:find("reviewRequests%(first:%s*100%)"), "review requests: " .. query)
    assert_fields(query, {
      "totalCount", "pageInfo", "hasNextPage", "endCursor", "nodes", "number", "title", "url", "isDraft",
      "author", "login", "headRefName", "headRefOid", "baseRefName", "baseRefOid", "updatedAt",
      "viewerDidAuthor", "path", "additions", "deletions", "changeType", "requestedReviewer", "__typename",
      "User",
    }, "LookoutOpenPrs")
  end)

  it("pr_detail: LookoutPrDetail { owner, name, number } asks for every PrCore field and the PR's state", function()
    local req = q().pr_detail(GHE, 142)
    eq({ "api", "graphql", "--hostname", "ghe.example.com", "--input", "-" }, req.argv)
    local body = body_of(req)
    eq("LookoutPrDetail", body.operationName)
    eq({ owner = "acme", name = "widgets", number = 142 }, body.variables)
    assert_fields(body.query, {
      -- PrCore
      "number", "title", "body", "author", "login", "url", "isDraft", "baseRefName", "baseRefOid",
      "headRefName", "headRefOid", "viewerDidAuthor", "updatedAt",
      -- checks (AD-19): the rollup with the commit it belongs to
      "statusCheckRollup", "state", "oid",
      -- PrState
      "merged", "mergedAt", "mergedBy", "closed", "closedAt", "ClosedEvent", "actor", "createdAt",
    }, "LookoutPrDetail")
    truthy(body.query:find("commits%(last:%s*1%)"), "the head commit's rollup: " .. body.query)
    truthy(body.query:find("timelineItems%(last:%s*1,%s*itemTypes:%s*%[?CLOSED_EVENT%]?%)"), "the last ClosedEvent: " .. body.query)
  end)

  it("CT-4: open_prs and pr_detail ask for the PR's node id (PrCore.id), never sending it as a variable", function()
    ---The fields a selection set asks for directly: its nested selections and arguments removed.
    local function top_level(selection)
      return (selection:sub(2, -2):gsub("%b{}", ""):gsub("%b()", ""))
    end
    local index = body_of(q().open_prs(REPO))
    local connection = index.query:match("pullRequests%b()%s*(%b{})")
    local pr_node = connection and connection:sub(2, -2):match("nodes%s*(%b{})")
    truthy(pr_node, "LookoutOpenPrs lists PR nodes: " .. index.query)
    truthy(has_word(top_level(pr_node), "id"), "each open PR's id: " .. pr_node)
    local detail = body_of(q().pr_detail(REPO, 142))
    local pr = detail.query:match("pullRequest%b()%s*(%b{})")
    truthy(pr and has_word(top_level(pr), "id"), "the PR's id: " .. detail.query)
    eq({ "name", "owner" }, sorted_keys(index.variables))
    eq({ "name", "number", "owner" }, sorted_keys(detail.variables))
  end)

  it("threads: LookoutReviewThreads { owner, name, number, after? } with every field Comments reads", function()
    local body = body_of(q().threads(REPO, 142))
    eq("LookoutReviewThreads", body.operationName)
    eq({ owner = "lookout", name = "demo", number = 142 }, body.variables)
    eq({ owner = "lookout", name = "demo", number = 142, after = "c2" }, body_of(q().threads(REPO, 142, "c2")).variables)
    truthy(body.query:find("reviewThreads%(first:%s*100,%s*after:%s*%$after%)"), "paged threads: " .. body.query)
    assert_fields(body.query, {
      "totalCount", "pageInfo", "hasNextPage", "endCursor", "id", "isResolved", "isOutdated", "subjectType",
      "path", "diffSide", "line", "startLine", "originalLine", "originalStartLine", "comments", "databaseId",
      "author", "login", "body", "createdAt", "url",
    }, "LookoutReviewThreads")
  end)

  it("my_reviews: LookoutMyReviews { owner, name, number, login } reads the login's reviews of the PR", function()
    local body = body_of(q().my_reviews(REPO, 142, "octocat"))
    eq("LookoutMyReviews", body.operationName)
    eq({ owner = "lookout", name = "demo", number = 142, login = "octocat" }, body.variables)
    truthy(body.query:find("reviews%(last:%s*100,%s*author:%s*%$login%)"), "the login's latest reviews: " .. body.query)
    assert_fields(body.query, {
      "id", "author", "login", "state", "body", "submittedAt", "commit", "oid", "comments", "totalCount",
    }, "LookoutMyReviews")
  end)

  it("commit_prs: LookoutCommitPrs { owner, name, oid } reads the commit's associated PRs", function()
    local body = body_of(q().commit_prs(REPO, SHA:upper()))
    eq("LookoutCommitPrs", body.operationName)
    eq({ owner = "lookout", name = "demo", oid = SHA }, body.variables)
    truthy(body.query:find("object%(oid:%s*%$oid%)"), "the commit object: " .. body.query)
    assert_fields(body.query, {
      "Commit", "associatedPullRequests", "number", "title", "url", "state", "merged", "mergedAt",
      "baseRefName", "author", "login",
    }, "LookoutCommitPrs")
  end)

  it("viewer: LookoutViewer {} on the host, data.viewer.login", function()
    local req = q().viewer("ghe.example.com")
    eq({ "api", "graphql", "--hostname", "ghe.example.com", "--input", "-" }, req.argv)
    local body = body_of(req)
    eq("LookoutViewer", body.operationName)
    eq({}, body.variables)
    truthy(req.stdin:find('"variables":{}', 1, true), "variables is an object: " .. req.stdin)
    truthy(body.query:find("viewer%s*{%s*login%s*}"), "viewer { login }: " .. body.query)
  end)

  it("every document is well formed and declares exactly the variables it is sent", function()
    local m = q()
    local reqs = {
      m.open_prs(REPO, "c"), m.pr_detail(REPO, 1), m.threads(REPO, 1, "c"), m.my_reviews(REPO, 1, "me"),
      m.commit_prs(REPO, SHA), m.viewer("github.com"),
    }
    for _, req in ipairs(reqs) do
      local body = body_of(req)
      truthy(balanced(body.query), "balanced braces: " .. body.query)
      truthy(body.query:find("^query Lookout"), "a named query: " .. body.query)
      eq(sorted_keys(body.variables), declared(body.query), body.operationName .. " declares its variables")
    end
  end)

  it("property: no input reaches a query: each document is the same constant whatever it is asked", function()
    local m = q()
    local base = {
      open_prs = body_of(m.open_prs(REPO)).query,
      pr_detail = body_of(m.pr_detail(REPO, 1)).query,
      threads = body_of(m.threads(REPO, 1)).query,
      my_reviews = body_of(m.my_reviews(REPO, 1, "x")).query,
      commit_prs = body_of(m.commit_prs(REPO, SHA)).query,
    }
    property(function(rand)
      return {
        repo = { host = host(rand), owner = any_string(rand), name = any_string(rand) },
        number = rand(1, 2147483647),
        after = rand(1, 2) == 1 and any_string(rand) or nil,
        login = any_string(rand),
      }
    end, function(c)
      local reads = {
        open_prs = m.open_prs(c.repo, c.after),
        pr_detail = m.pr_detail(c.repo, c.number),
        threads = m.threads(c.repo, c.number, c.after),
        my_reviews = m.my_reviews(c.repo, c.number, c.login),
        commit_prs = m.commit_prs(c.repo, SHA),
      }
      for name, req in pairs(reads) do
        local body = body_of(req)
        eq(base[name], body.query, name .. " query")
        eq(c.repo.owner, body.variables.owner, name .. " owner byte-equal")
        eq(c.repo.name, body.variables.name, name .. " name byte-equal")
        eq(c.repo.host, req.argv[4], name .. " host")
      end
      eq(c.number, body_of(reads.pr_detail).variables.number)
      eq(c.after, body_of(reads.threads).variables.after)
      eq(c.after, body_of(reads.open_prs).variables.after)
      eq(c.login, body_of(reads.my_reviews).variables.login)
    end)
  end)

  it("on_repo: owner and name join a new variables table; the caller's table is left as it was", function()
    local m = q()
    local doc = "query LookoutProbe($owner: String!, $name: String!, $number: Int!) { viewer { login } }"
    local vars = { number = 142 }
    local first = m.on_repo(REPO, doc, vars)
    eq({ number = 142 }, vars, "the caller's table is unchanged")
    eq({ "api", "graphql", "--hostname", "github.com", "--input", "-" }, first.argv)
    eq({ owner = "lookout", name = "demo", number = 142 }, body_of(first).variables)
    local second = m.on_repo(GHE, doc, vars)
    eq({ number = 142 }, vars, "the caller's table is unchanged")
    eq({ owner = "acme", name = "widgets", number = 142 }, body_of(second).variables, "nothing carries between calls")
  end)

  it("property: neither graphql nor on_repo writes into the caller's variables table", function()
    local m = q()
    local doc = "query LookoutProbe($owner: String!, $name: String!, $text: String!) { viewer { login } }"
    property(function(rand)
      return {
        repo = { host = host(rand), owner = any_string(rand), name = any_string(rand) },
        vars = { text = any_string(rand), owner = rand(1, 2) == 1 and any_string(rand) or nil },
      }
    end, function(c)
      local before = vim.deepcopy(c.vars)
      m.graphql(c.repo.host, doc, c.vars)
      eq(before, c.vars, "graphql left the caller's table as it was")
      local body = body_of(m.on_repo(c.repo, doc, c.vars))
      eq(before, c.vars, "on_repo left the caller's table as it was")
      eq(c.repo.owner, body.variables.owner, "the repository's owner wins")
      eq(c.repo.name, body.variables.name)
      eq(c.vars.text, body.variables.text)
    end)
  end)

  it("raises on a PR number that is not a PrNumber, and on an oid that is not a Sha (caller defects)", function()
    for _, bad in ipairs({ 0, -1, 1.5, "142", 2147483648 }) do
      raises(function(m)
        m.pr_detail(REPO, bad)
      end, "PR number")
      raises(function(m)
        m.threads(REPO, bad)
      end, "PR number")
      raises(function(m)
        m.my_reviews(REPO, bad, "me")
      end, "PR number")
    end
    for _, bad in ipairs({ "abc", "-" .. SHA:sub(2), "HEAD", 7 }) do
      raises(function(m)
        m.commit_prs(REPO, bad)
      end, "sha")
    end
  end)

  it("raises on a repository, login or cursor that is not a string", function()
    raises(function(m)
      m.open_prs({ host = "github.com", owner = 1, name = "demo" })
    end, "owner")
    raises(function(m)
      m.pr_detail({ host = "github.com", owner = "lookout" }, 1)
    end, "name")
    raises(function(m)
      m.my_reviews(REPO, 1, nil)
    end, "login")
    raises(function(m)
      m.threads(REPO, 1, 5)
    end, "cursor")
  end)
end)

-- OWN-2: one owner ---------------------------------------------------------------------------------------

---The string literals and table-constructor braces of a Lua source, in order, comments dropped:
---{ kind = "string", value = s } | { kind = "{" } | { kind = "}" }.
---@param src string
---@return { kind: "string"|"{"|"}", value: string? }[]
local function lua_tokens(src)
  local out, i, n = {}, 1, #src
  local function long_close(at)
    local eqs = src:match("^%[(=*)%[", at)
    if not eqs then
      return nil
    end
    local close = "]" .. eqs .. "]"
    local from = at + #eqs + 2
    local stop = src:find(close, from, true)
    return src:sub(from, (stop or n + 1) - 1), stop and stop + #close or n + 1
  end
  while i <= n do
    local c = src:sub(i, i)
    if src:sub(i, i + 1) == "--" then
      local _, after = long_close(i + 2)
      i = after or (src:find("\n", i, true) or n) + 1
    elseif c == "[" and src:match("^%[=*%[", i) then
      local body, after = long_close(i)
      out[#out + 1] = { kind = "string", value = body }
      i = after
    elseif c == '"' or c == "'" then
      local j, parts = i + 1, {}
      while j <= n and src:sub(j, j) ~= c do
        local step = src:sub(j, j) == "\\" and 2 or 1
        parts[#parts + 1] = src:sub(j, j + step - 1)
        j = j + step
      end
      out[#out + 1] = { kind = "string", value = table.concat(parts) }
      i = j + 1
    elseif c == "{" or c == "}" then
      out[#out + 1] = { kind = c }
      i = i + 1
    else
      i = i + 1
    end
  end
  return out
end

---The string literals of a Lua source, comments dropped.
---@param src string
---@return string[]
local function string_literals(src)
  local out = {}
  for _, t in ipairs(lua_tokens(src)) do
    if t.kind == "string" then
      out[#out + 1] = t.value
    end
  end
  return out
end

---The string literals each table constructor of a Lua source holds directly (a nested constructor's
---literals belong to it, not to its parent), one list per constructor, comments dropped.
---@param src string
---@return string[][]
local function table_literals(src)
  local out, open = {}, {}
  for _, t in ipairs(lua_tokens(src)) do
    if t.kind == "{" then
      open[#open + 1] = {}
    elseif t.kind == "}" then
      out[#out + 1] = table.remove(open)
    elseif #open > 0 then
      table.insert(open[#open], t.value)
    end
  end
  return out
end

---Whether a Lua source builds gh's GraphQL argv: a table constructor holding both "api" and "graphql".
---@param src string
---@return boolean
local function builds_graphql_argv(src)
  for _, lits in ipairs(table_literals(src)) do
    if vim.tbl_contains(lits, "api") and vim.tbl_contains(lits, "graphql") then
      return true
    end
  end
  return false
end

describe("OWN-2: the GraphQL encoding has one owner", function()
  local here = debug.getinfo(1, "S").source:sub(2)
  local root = vim.fs.normalize(vim.fn.fnamemodify(here, ":p:h:h:h"))
  local files = vim.fn.globpath(root .. "/lua/lookout", "**/*.lua", false, true)
  table.sort(files)

  local function source_of(file)
    local fd = assert(io.open(file, "rb"))
    local src = fd:read("*a")
    fd:close()
    return src
  end

  local function literals_of(file)
    return string_literals(source_of(file))
  end

  it("the literal scan reads strings and skips comments", function()
    eq({ "a", "graphql", "x]]y" }, string_literals("-- \"graphql\" in a comment\n--[[ 'graphql' ]]\nlocal s = 'a' .. \"graphql\" .. [=[x]]y]=]"))
  end)

  it("the table scan groups each constructor's direct literals, ignoring braces in strings and comments", function()
    eq(
      { { "c" }, { "a", "b", "{" }, { "d" } },
      table_literals("-- { 'x' }\nlocal t = { 'a', { 'c' }, 'b' .. '{' }\nf({ [ [[d]] ] = 1 })")
    )
  end)

  it("flags gh's GraphQL argv however it is spelled", function()
    truthy(builds_graphql_argv('local argv = { "api", "graphql", "--input", "-" }'))
    truthy(builds_graphql_argv("return {\n  'api',\n  [[graphql]],\n}"))
    truthy(builds_graphql_argv('local a = { "api", "graphql", "--hostname", host_arg(h), "--input", "-" }'))
  end)

  it("does not flag a JSON-path use of graphql, a comment, or api and graphql in separate tables", function()
    eq(false, builds_graphql_argv('local reset = at(decode(stdout), "resources", "graphql", "reset")'))
    eq(false, builds_graphql_argv("local reset = at(x,'resources','graphql','reset')"))
    eq(false, builds_graphql_argv('local m = { msg = "resources.graphql.reset is missing" }'))
    eq(false, builds_graphql_argv('-- { "api", "graphql" }\nlocal s = "gh api graphql"'))
    eq(false, builds_graphql_argv('local a, b = { "api" }, { "graphql" }'))
    eq(false, builds_graphql_argv('local a = { "api", { "graphql" } }'))
  end)

  it("gh's GraphQL argv { api, graphql, ... } is built in core/gh_query.lua and in no other lookout file", function()
    local owners = {}
    for _, file in ipairs(files) do
      if builds_graphql_argv(source_of(file)) then
        owners[#owners + 1] = vim.fs.normalize(file):sub(#root + 2)
      end
    end
    eq({ "lua/lookout/core/gh_query.lua" }, owners)
  end)

  -- git's argv owner may hold "-f" (git's force flag), never gh's field flags.
  local GIT_ARGV_OWNER = "lua/lookout/core/gitcmd.lua"

  it("no lookout file holds gh's -F, -f, --field or --raw-field literal", function()
    for _, file in ipairs(files) do
      local rel = vim.fs.normalize(file):sub(#root + 2)
      for _, s in ipairs(literals_of(file)) do
        local field = vim.tbl_contains({ "-F", "--field", "--raw-field" }, s) or s:find("^%-%-field=") or s:find("^%-%-raw%-field=")
        local raw = s == "-f" and rel ~= GIT_ARGV_OWNER
        truthy(not (field or raw), ("%s holds the gh field flag %q"):format(rel, s))
      end
    end
  end)
end)
