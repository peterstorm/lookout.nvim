-- The CT-2/CT-3 overlay world: a template repository whose bare origin carries the PR heads, stand-in gh
-- scenarios answering the open-PR index from tests/fixtures/graphql/overlay/index.json, and readers of
-- what the overlay put on screen. It never calls setup or dispatches, and injects no port (AD-9, AD-15):
-- the specs do that themselves. Its one kind of wait is wait_marks' and wait_labels': they run the event
-- loop until the buffer shows what the spec expects, so a timeout shows what is drawn in one place.
--
--   local ow = require("acceptance.support.overlay_world")
--   local r = ow.repo()                                      -- a fresh registered copy (SC-002)
--   ow.scenario({ { prs = { 142, 151 } }, { fail = "network" } })
--   ow.marks(bufnr)   --> { [40] = { "exact:open" }, ... }   ow.labels(bufnr) --> { [40] = { "#142 alice · refactor auth" } }
--   ow.wait_marks(bufnr, { [40] = { "exact:open" } })         ow.wait_labels(bufnr, {})  -- no labels
--
-- The repository looks like GitHub to lookout: origin's URL is git@github.com:lookout/overlay.git, and the
-- repository's core.sshCommand (ssh.variant simple) is a script beside it that runs the real
-- `git upload-pack` on the bare origin. Remote reads (raw or with insteadOf expanded) show the GitHub URL;
-- every fetch is served by the local origin, which allows any reachable SHA in a want.
--
-- The template (main, then one head per PR in the origin, refs/pull/<n>/head and refs/heads/<branch>):
--   src/auth.lua      100 lines "local auth_NNN = N"   src/old_name.lua 30 lines "local util_NN = N"
--   src/other.lua      30 lines "local other_NN = N"   src/third.lua    20 lines "local third_NN = N"
--   #142 alice  "refactor auth"  feature/auth   auth.lua lines 40-41 rewritten
--   #145 alice  "split change"   alice/split    auth.lua line 30 and lines 70-72 rewritten
--   #151 bob    "tidy auth"      bob/tidy       auth.lua line 50 rewritten
--   #160 carol  "add helpers"    carol/helpers  auth.lua: 12 lines added after line 63
--   #170 dave   "fix check"      dave/check     auth.lua line 41 rewritten
--   #171 erin   "guard check"    erin/guard     auth.lua line 41 rewritten (differently)
--   #180 frank  "wip cache"      frank/wip      auth.lua line 10 rewritten; a draft
--   #190 octocat "my change"     octocat/mine   auth.lua line 20 rewritten; the viewer's own
--   #200 grace  "rename util"    grace/rename   src/old_name.lua renamed to src/new_name.lua, line 5 rewritten
--   #210 heidi  "force pushed"   heidi/force    other.lua line 8, third.lua line 3 rewritten
--   #211 ivan   "other tweak"    ivan/other     other.lua line 15 rewritten
-- The working repository has main checked out (pushed, tracking origin/main), a local branch
-- feature/auth at #142's head, and none of the other PRs' objects.

local world = require("support.world")
local gh = require("support.gh")

local M = {}

M.T0 = 1765497600 -- 2025-12-12T00:00:00Z: the stand-in clock the fixture's updatedAt values count back from
M.VIEWER = "octocat"
M.REMOTE_URL = "git@github.com:lookout/overlay.git"
M.OP = { index = "LookoutOpenPrs", viewer = "LookoutViewer" } -- lookout.OverlayGhOperation
M.AUTH, M.OLD_NAME, M.NEW_NAME, M.OTHER, M.THIRD = "src/auth.lua", "src/old_name.lua", "src/new_name.lua", "src/other.lua", "src/third.lua"
M.FIXTURE = "graphql/overlay/index.json"

-- Pure: the model ----------------------------------------------------------------------------------------------

local function numbered(prefix, n, width)
  local lines = {}
  for i = 1, n do
    lines[i] = ("local %s_%0" .. width .. "d = %d"):format(prefix, i, i)
  end
  return lines
end

local BASE = {
  [M.AUTH] = numbered("auth", 100, 3),
  [M.OLD_NAME] = numbered("util", 30, 2),
  [M.OTHER] = numbered("other", 30, 2),
  [M.THIRD] = numbered("third", 20, 2),
}

---A file's lines on main (a fresh copy).
---@param path string
---@return string[]
function M.base_lines(path)
  local lines = assert(BASE[path], "no base file " .. path)
  return vim.list_slice(lines, 1)
end

local function join(lines)
  return table.concat(lines, "\n") .. "\n"
end

---@param edits table<integer, string>  line → its new text
local function rewrite(edits)
  return function(lines)
    for at, text in pairs(edits) do
      lines[at] = text
    end
    return lines
  end
end

local function insert_after(at, new)
  return function(lines)
    for i = #new, 1, -1 do
      table.insert(lines, at + 1, new[i])
    end
    return lines
  end
end

local HELPERS = {}
for i = 1, 12 do
  HELPERS[i] = ("local helper_%02d = true"):format(i)
end

---@class lookout.test.OverlayPr
---@field branch string
---@field title string
---@field edits table<string, fun(lines: string[]): string[]>  path on main → its lines on the PR head
---@field renames table<string, string>?                         path on main → path on the PR head

---@type table<integer, lookout.test.OverlayPr>
M.PRS = {
  [142] = { branch = "feature/auth", title = "refactor auth", edits = {
    [M.AUTH] = rewrite({ [40] = 'local auth_040 = "refactored"', [41] = 'local auth_041 = "refactored"' }),
  } },
  [145] = { branch = "alice/split", title = "split change", edits = {
    [M.AUTH] = rewrite({
      [30] = 'local auth_030 = "split"',
      [70] = 'local auth_070 = "split"',
      [71] = 'local auth_071 = "split"',
      [72] = 'local auth_072 = "split"',
    }),
  } },
  [151] = { branch = "bob/tidy", title = "tidy auth", edits = { [M.AUTH] = rewrite({ [50] = 'local auth_050 = "tidy"' }) } },
  [160] = { branch = "carol/helpers", title = "add helpers", edits = { [M.AUTH] = insert_after(63, HELPERS) } },
  [170] = { branch = "dave/check", title = "fix check", edits = { [M.AUTH] = rewrite({ [41] = 'local auth_041 = "fixed"' }) } },
  [171] = { branch = "erin/guard", title = "guard check", edits = { [M.AUTH] = rewrite({ [41] = 'local auth_041 = "guarded"' }) } },
  [180] = { branch = "frank/wip", title = "wip cache", edits = { [M.AUTH] = rewrite({ [10] = 'local auth_010 = "cached"' }) } },
  [190] = { branch = "octocat/mine", title = "my change", edits = { [M.AUTH] = rewrite({ [20] = 'local auth_020 = "mine"' }) } },
  [200] = {
    branch = "grace/rename",
    title = "rename util",
    edits = { [M.OLD_NAME] = rewrite({ [5] = 'local util_05 = "renamed"' }) },
    renames = { [M.OLD_NAME] = M.NEW_NAME },
  },
  [210] = { branch = "heidi/force", title = "force pushed", edits = {
    [M.OTHER] = rewrite({ [8] = 'local other_08 = "forced"' }),
    [M.THIRD] = rewrite({ [3] = 'local third_03 = "forced"' }),
  } },
  [211] = { branch = "ivan/other", title = "other tweak", edits = { [M.OTHER] = rewrite({ [15] = 'local other_15 = "tweaked"' }) } },
}

---A PR head's file changes, as repo.pr_head takes them (content, or false for a path the PR removed).
---@param pr lookout.test.OverlayPr
---@return table<string, string|false>
local function head_files(pr)
  local files = {}
  for path, edit in pairs(pr.edits) do
    local to = pr.renames and pr.renames[path] or path
    if to ~= path then
      files[path] = false
    end
    files[to] = join(edit(M.base_lines(path)))
  end
  return files
end

-- Shell: the template ---------------------------------------------------------------------------------------------

local built ---@type { base: string, heads: table<integer, string> }?

local function sorted_numbers()
  local ns = vim.tbl_keys(M.PRS)
  table.sort(ns)
  return ns
end

---@param r lookout.test.Repo
local function build(r)
  local files = {}
  for path, lines in pairs(BASE) do
    files[path] = join(lines)
  end
  r:commit(files, "overlay base")
  r:push("main")
  local heads = {}
  for _, n in ipairs(sorted_numbers()) do
    local pr = M.PRS[n]
    heads[n] = r:pr_head(n, { files = head_files(pr), message = pr.title, branch = pr.branch })
  end
  r:query({ "fetch", "-q", "origin", "refs/pull/142/head:refs/heads/feature/auth" })
  local ssh = r.root .. "/github-ssh"
  local fd = assert(io.open(ssh, "wb"))
  fd:write(table.concat({
    "#!/bin/sh",
    "# Stand-in ssh for " .. M.REMOTE_URL .. ": serves the bare origin beside this script.",
    ("exec %s upload-pack \"$(dirname \"$0\")/origin.git\""):format(vim.fn.shellescape(vim.env.LOOKOUT_REAL_GIT)),
    "",
  }, "\n"))
  fd:close()
  assert(vim.uv.fs_chmod(ssh, 493)) -- 0755
  r:query({ "config", "core.sshCommand", ssh })
  r:query({ "config", "ssh.variant", "simple" })
  r:query({ "remote", "set-url", "origin", M.REMOTE_URL })
  built = { base = vim.trim(r:origin_git({ "rev-parse", "refs/heads/main" })), heads = heads }
end

---A fresh registered copy of the overlay template (built on first use in a run).
---@return lookout.test.Repo
function M.repo()
  return world.template("overlay", build)
end

---The PR head's SHA (the template's; copies share it).
---@param n integer
---@return string
function M.head(n)
  return assert(assert(built, "call ow.repo() first").heads[n], "no PR " .. n)
end

---main's SHA in the origin, the base of every PR.
---@return string
function M.base()
  return assert(built, "call ow.repo() first").base
end

-- Shell: the stand-in gh ------------------------------------------------------------------------------------------

---The fixture's page listing exactly `prs`, in that order, with their real OIDs.
---@param prs integer[]
---@param total integer?  totalCount (default #prs)
---@return table
function M.index(prs, total)
  local page = fixture(M.FIXTURE)
  local by_number = {}
  for _, node in ipairs(page.data.repository.pullRequests.nodes) do
    by_number[node.number] = node
  end
  local nodes = {}
  for i, n in ipairs(prs) do
    local node = assert(by_number[n], "the fixture has no PR " .. n)
    node.headRefOid = M.head(n)
    node.baseRefOid = M.base()
    nodes[i] = node
  end
  local connection = page.data.repository.pullRequests
  connection.nodes = nodes
  connection.totalCount = total or #prs
  return page
end

---@class lookout.test.OverlayAnswer
---@field prs integer[]?       the open PRs the index lists, in this order
---@field total integer?       totalCount (default #prs)
---@field fail ("network"|"rate_limit"|"auth"|"malformed")?
---@field reset_at integer?    rate_limit: when the limit resets (default T0 + 600)
---@field delay_ms integer?

-- How each failure reaches lookout: "network" gh's lost-connection exit; "rate_limit" GitHub's
-- RATE_LIMITED; "auth" gh's logged-out exit 4 (its "gh auth login" hint, gh_unauthenticated); "malformed"
-- a successful exit whose body lacks data.repository.pullRequests (a partial answer, fetch_failed).

local RATE_LIMITED = { type = "RATE_LIMITED", code = "graphql_rate_limit", message = "API rate limit already exceeded for user ID 1." }

---@param a lookout.test.OverlayAnswer
local function index_response(a)
  if a.fail == "network" then
    return { exit = 1, stderr = "error connecting to api.github.com\ncheck your internet connection or https://githubstatus.com\n", delay_ms = a.delay_ms }
  elseif a.fail == "auth" then
    return { exit = 4, stderr = "To get started with GitHub CLI, please run:  gh auth login\nAlternatively, populate the GH_TOKEN environment variable with a GitHub API authentication token.\n", delay_ms = a.delay_ms }
  elseif a.fail == "malformed" then
    return { stdout = { data = { repository = { pullRequests = { totalCount = 3, nodes = vim.NIL } } } }, delay_ms = a.delay_ms }
  elseif a.fail == "rate_limit" then
    return {
      exit = 1,
      stdout = { data = vim.NIL, errors = { RATE_LIMITED } },
      stderr = "GraphQL: " .. RATE_LIMITED.message .. "\n",
      delay_ms = a.delay_ms,
    }
  end
  assert(a.fail == nil, "unknown failure " .. tostring(a.fail))
  return { stdout = M.index(a.prs or {}, a.total), delay_ms = a.delay_ms }
end

---Points the stand-in gh at a scenario: the index answers `answers` in order (the last one repeats), the
---viewer is octocat, and `gh api rate_limit` names the first rate-limit answer's reset time.
---@param answers lookout.test.OverlayAnswer[]
---@return { path: string, log: string, state: string }
function M.scenario(answers)
  assert(#answers > 0, "a scenario needs at least one index answer")
  local index, reset_at = {}, nil
  for i, a in ipairs(answers) do
    local response = index_response(a)
    response.repeats = i == #answers or nil
    index[i] = response
    if a.fail == "rate_limit" and reset_at == nil then
      reset_at = a.reset_at or (M.T0 + 600)
    end
  end
  local responses = {
    [M.OP.index] = index,
    [M.OP.viewer] = { stdout = { data = { viewer = { login = M.VIEWER } } }, repeats = true },
  }
  if reset_at then
    local graphql = { limit = 5000, remaining = 0, reset = reset_at, used = 5000 }
    local core = { limit = 5000, remaining = 4999, reset = reset_at, used = 1 }
    responses.rate_limit = { stdout = { resources = { core = core, graphql = graphql }, rate = core }, repeats = true }
  end
  return gh.scenario({ responses = responses })
end

---How many index queries the stand-in answered (or refused) so far.
---@return integer
function M.index_queries()
  return gh.count(M.OP.index)
end

-- Shell: what the overlay put on screen ---------------------------------------------------------------------------

local function lookout_namespaces()
  local ids = {}
  for name, id in pairs(vim.api.nvim_get_namespaces()) do
    if name:lower():find("^lookout") then
      ids[#ids + 1] = id
    end
  end
  return ids
end

---Every lookout extmark in `bufnr`. A buffer that no longer exists raises: an absence check
---(eq({}, ow.marks(buf))) must look at a buffer that is there, never pass because it is gone. No lookout
---namespace yet is a real answer (lookout drew nothing anywhere) and reads as no marks.
local function lookout_extmarks(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    error(("buffer %s does not exist: no marks to read"):format(tostring(bufnr)), 3)
  end
  local all = {}
  for _, ns in ipairs(lookout_namespaces()) do
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })) do
      all[#all + 1] = { line = m[2] + 1, details = m[4] }
    end
  end
  return all
end

local function add(t, line, v)
  t[line] = t[line] or {}
  table.insert(t[line], v)
end

local function sort_lists(t)
  for _, list in pairs(t) do
    table.sort(list)
  end
  return t
end

---The overlay's marks per buffer line: "kind:style" for each sign whose group is
---"LookoutOverlay" .. Kind .. Style (lookout.OverlaySignHl), "?:<group or text>" for any other lookout sign.
---@param bufnr integer
---@return table<integer, string[]>
function M.marks(bufnr)
  local out = {}
  for _, m in ipairs(lookout_extmarks(bufnr)) do
    local d = m.details
    if d.sign_hl_group or d.sign_text then
      local kind, style = (d.sign_hl_group or ""):match("^LookoutOverlay(%u%l+)(%u%l+)$")
      add(out, m.line, kind and (kind:lower() .. ":" .. style:lower()) or ("?:" .. (d.sign_hl_group or vim.trim(d.sign_text))))
    end
  end
  return sort_lists(out)
end

---The overlay's labels per buffer line: each lookout extmark's virt_text chunks joined, trimmed.
---@param bufnr integer
---@return table<integer, string[]>
function M.labels(bufnr)
  local out = {}
  for _, m in ipairs(lookout_extmarks(bufnr)) do
    local chunks = m.details.virt_text
    if chunks then
      local text = vim.trim(table.concat(vim.tbl_map(function(c)
        return c[1]
      end, chunks)))
      if text ~= "" then
        add(out, m.line, text)
      end
    end
  end
  return sort_lists(out)
end

---Marks and labels together (for comparing what stayed on screen).
---@param bufnr integer
---@return { marks: table<integer, string[]>, labels: table<integer, string[]> }
function M.view(bufnr)
  return { marks = M.marks(bufnr), labels = M.labels(bufnr) }
end

---Runs the event loop until read(bufnr) equals `expected`, for `ms` (default world.WAIT_MS); on timeout
---raises at the spec's call, naming `what` and showing the buffer's view.
---@param what string
---@param read fun(bufnr: integer): table<integer, string[]>
---@param bufnr integer
---@param expected table<integer, string[]>
---@param ms integer?
local function wait_view(what, read, bufnr, expected, ms)
  local ok = vim.wait(ms or world.WAIT_MS, function()
    return vim.deep_equal(expected, read(bufnr))
  end, 10)
  if not ok then
    error(("timed out waiting for %s %s; now: %s"):format(what, vim.inspect(expected), vim.inspect(M.view(bufnr))), 3)
  end
end

---Waits until the buffer's marks are exactly `marks` (M.marks' shape).
---@param bufnr integer
---@param marks table<integer, string[]>
---@param ms integer?
function M.wait_marks(bufnr, marks, ms)
  wait_view("marks", M.marks, bufnr, marks, ms)
end

---Waits until the buffer's labels are exactly `labels` (M.labels' shape; {} waits for none).
---@param bufnr integer
---@param labels table<integer, string[]>
---@param ms integer?
function M.wait_labels(bufnr, labels, ms)
  wait_view("labels", M.labels, bufnr, labels, ms)
end

---The definitions of the three styles of one mark kind ("Exact", "Nearby", "Insert").
---@param kind string
---@return { open: table, draft: table, mine: table }
function M.style_highlights(kind)
  local function hl(style)
    return vim.api.nvim_get_hl(0, { name = "LookoutOverlay" .. kind .. style })
  end
  return { open = hl("Open"), draft = hl("Draft"), mine = hl("Mine") }
end

---Every floating window of every tab: its title (chunks joined) and its buffer's lines. review_world's
---float reader across all tabs, in this world's shape.
---@return { win: integer, title: string, lines: string[] }[]
function M.floats()
  return vim.tbl_map(function(f)
    return { win = f.win, title = f.title, lines = f.lines }
  end, require("acceptance.support.review_world").floats({ all_tabs = true }))
end

---@class lookout.test.OverlayEvents
---@field events { name: string, bufnr: integer?, at_ms: number }[]
---@field count fun(name: string, bufnr: integer?): integer
---@field last fun(name: string, bufnr: integer?): { name: string, bufnr: integer?, at_ms: number }?

---Records LookoutRefreshed and LookoutOverlayChanged (with data.bufnr) from now on. The augroup is a
---"Lookout…" one, so world.restart() removes it after the testcase.
---@return lookout.test.OverlayEvents
function M.record_events()
  local rec = { events = {} }
  local group = vim.api.nvim_create_augroup("LookoutTestOverlayEvents", { clear = true })
  for _, name in ipairs({ "LookoutRefreshed", "LookoutOverlayChanged" }) do
    vim.api.nvim_create_autocmd("User", {
      group = group,
      pattern = name,
      callback = function(ev)
        local bufnr = type(ev.data) == "table" and ev.data.bufnr or nil
        rec.events[#rec.events + 1] = { name = name, bufnr = bufnr, at_ms = vim.uv.hrtime() / 1e6 }
      end,
    })
  end
  local function matching(name, bufnr)
    return vim.tbl_filter(function(e)
      return e.name == name and (bufnr == nil or e.bufnr == bufnr)
    end, rec.events)
  end
  function rec.count(name, bufnr)
    return #matching(name, bufnr)
  end
  function rec.last(name, bufnr)
    local list = matching(name, bufnr)
    return list[#list]
  end
  return rec
end

-- Shell: git state ------------------------------------------------------------------------------------------------

---How many `git fetch` calls the shim logged (world.git_log()) with an argument naming `oid`.
---@param oid string
---@return integer
function M.fetches_naming(oid)
  local n = 0
  for _, c in ipairs(world.git_calls("fetch")) do
    for _, a in ipairs(c.argv) do
      if a:find(oid, 1, true) then
        n = n + 1
        break
      end
    end
  end
  return n
end

---AS-019's force-push: PR n's head commit is gone everywhere. The origin's refs/pull/<n>/head and the
---PR's branch move off it and the origin is pruned; in the working repository the refs/lookout refs
---holding it are deleted and the repository pruned. Returns the lost SHA.
---@param r lookout.test.Repo
---@param n integer
---@return string
function M.lose_head(r, n)
  local oid = M.head(n)
  r:origin_git({ "update-ref", ("refs/pull/%d/head"):format(n), M.base() })
  r:origin_git({ "update-ref", "-d", "refs/heads/" .. M.PRS[n].branch })
  r:origin_git({ "reflog", "expire", "--expire=now", "--all" })
  r:origin_git({ "gc", "-q", "--prune=now" })
  for line in r:query({ "for-each-ref", "--format=%(refname) %(objectname)", "refs/lookout/" }):gmatch("[^\n]+") do
    local ref, at = line:match("^(%S+) (%x+)$")
    if at == oid then
      r:git({ "update-ref", "-d", ref })
    end
  end
  r:git({ "reflog", "expire", "--expire=now", "--all" })
  r:git({ "gc", "-q", "--prune=now" })
  local _, code = r:query({ "cat-file", "-e", oid .. "^{commit}" }, { allow_failure = true })
  assert(code ~= 0, "lose_head: " .. oid .. " is still in the working repository")
  local _, origin_code = r:query({ "--git-dir=" .. r.origin, "cat-file", "-e", oid .. "^{commit}" }, { allow_failure = true })
  assert(origin_code ~= 0, "lose_head: " .. oid .. " is still in the origin")
  return oid
end

---The PR number the peek float shows: the first "#n" of its title, else of its lines.
---@return integer?
function M.peeked_pr()
  local f = M.floats()[1]
  if not f then
    return nil
  end
  local n = f.title:match("#(%d+)")
  for _, line in ipairs(f.lines) do
    n = n or line:match("#(%d+)")
  end
  return tonumber(n)
end

---Opens a repository file in the current window without running autocmds: the specs dispatch them.
---@param r lookout.test.Repo
---@param path string
---@return integer bufnr
function M.open(r, path)
  vim.cmd("noautocmd edit " .. vim.fn.fnameescape(r:path(path)))
  return vim.api.nvim_get_current_buf()
end

return M
