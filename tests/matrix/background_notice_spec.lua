-- Owned rule (FR-072, AS-016, AD-13): a background failure notifies once per kind per Neovim session.
-- Owner: lua/lookout/shell/notify.lua (`background`, deciding with lua/lookout/core/notice.lua over the
-- one process-wide seen set).
--
-- Rows:
--   owner        notify.background: each of the 10 loud kinds raised twice gives one line each; a second
--                failure of a kind with other fields gives none; a new session shows the kind again; a
--                user action's notify.line still shows its line every time, after its kind was noticed;
--                a quiet kind raises and shows nothing (FR-073).
--   ports       shell/ports.session_ports(config).background is notify.background itself: a kind raised
--                twice through it gives one line.
--   siblings     in a temp repository whose origin reads as GitHub (the stand-in gh answers GitHub), the
--                Session built as setup builds it, Session.for_dir over session_ports(config); Reviewed and
--                Checkouts over that Session and its ports, git narrowed by ports.local_git:
--                Session: an automatic refresh failing twice gives one line; a manual refresh while
--                rate limited shows its line every time, after an automatic one noticed the kind.
--                ObjectStore: object_missing (its refetch failed) and a failed sync_heads, each raised
--                twice, give one line each. Session's then ObjectStore's fetch_failed give one line in
--                all.
--                Reviewed: a failed record (update-ref to a commit the repository lacks), raised twice,
--                gives one line.
--                Checkouts: cleanup_closed failing twice, then release failing (git refuses to remove a
--                locked checkout of a PR the fresh index holds closed), give one line in all.
--   init         through the real setup (init.lua attaching every installed wiring module; wiring/
--                overlay fills FocusGained's session_refresh slot and registers :Review refresh), in a
--                temp repository whose origin reads as GitHub, made the current directory:
--                FocusGained's automatic refresh failing twice gives one line; :Review refresh while rate
--                limited shows its line every time, after FocusGained's refresh noticed the kind, and
--                FocusGained while gated shows none; :Review 999 shows pr_not_found's line every time
--                after the kind was noticed.
--                Checkouts through wiring/review (CT-5's review world): the private checkout of #142,
--                made by :Review worktree and locked once its tab closed, cannot be removed by the
--                cleanup_closed each refresh runs once #142 closed: two :Review refresh and a FocusGained
--                give one line in all.
--                Quiet degradation (AS-017, FR-073): with gh missing or without a GitHub remote, opening
--                a file, FocusGained and :Review refresh switch the Session off for that quiet kind and
--                notify nothing (without a remote, no gh call at all); :checkhealth lookout names the
--                problem with an error and its fix, still notifying nothing (AS-077); a correct setup
--                notifies nothing and its report is OK for gh, the account, the repository and Neovim,
--                with no error or warning (AS-078).
--   history      through the real setup in CT-5's review world (wiring/history over the Session's
--                review parts): :Review since <a commit neither the repository nor origin holds>, run
--                twice, fails the catch-up's log read: the ObjectStore's object_missing is one line in
--                all, History and the review add none (FR-074) and no tab opens. The user's own
--                actions show their line on every press, after their kind was noticed: <leader>rb and
--                :Review since while GitHub fails the commit→PR lookup (fetch_failed; a failed lookup
--                is asked again each time), and :Review done while the last-look ref cannot move (its
--                lock held: local_failed from update_ref; the point stays unset).
--   comments     through the real setup (wiring/comments, CT-6's world): in #142's thread view, a reply
--                GitHub refuses (<C-s>) and a resolve it refuses (<C-r>), each pressed twice, show their
--                reply_refused line with GitHub's reason every time, after the kind was noticed; each
--                press reaches GitHub and the refused text stays in the reply area. A draft written
--                with the composer whose commit then names one neither the repository nor origin holds
--                (the review file's commit rewritten, its rev kept): two R presses in the panel each
--                read its drift and refetch that commit, and the ObjectStore's object_missing is one
--                line in all, Comments adding none (FR-074); the draft's own outdated line, naming its
--                path, commit and why, shows on each R.
--   not covered  History's commit-prs cache failures are warned at most once per blame or catch-up, a
--                per-flow rule (tests/orchestrator/history_spec.lua), never a background notice.
--   catch-all   static: lookout.core.notice is required only by shell/notify.lua; notify.background
--                is bound only by its owner shell/notify.lua, shell/ports.lua and init.lua; every
--                `background` field declared in lua/lookout/types/ is lookout.BackgroundFn.

local cw = require("acceptance.support.comments_world")
local gh = require("support.gh")
local health = require("support.health")
local repo = require("support.repo")
local rw = require("acceptance.support.review_world")
local world = require("support.world")
local result = require("lookout.core.result")

local ROOT = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h"))
local OWNER = "lua/lookout/shell/notify.lua"
local MODULE = "lookout.shell.notify"

---The module as a new Neovim session loads it: nothing seen yet.
---@return table
local function fresh_notify()
  package.loaded[MODULE] = nil
  return require(MODULE)
end

---Runs `fn` with vim.notify replaced by a stand-in; returns the messages it was handed, in order. `fn`
---gets that list as it grows.
---@param fn fun(msgs: string[])
---@return string[]
local function shown(fn)
  local real, msgs = vim.notify, {}
  vim.notify = function(msg)
    msgs[#msgs + 1] = msg
  end
  local ok, e = xpcall(fn, debug.traceback, msgs)
  vim.notify = real
  if not ok then
    error(e, 0)
  end
  return msgs
end

---One error of each of the 10 loud kinds.
local LOUD = {
  { kind = "gh_unauthenticated", host = "github.com" },
  { kind = "rate_limited", reset_at = 1765411200 },
  { kind = "fetch_failed", from = "github", op = "pr list", detail = "HTTP 502" },
  { kind = "pr_not_found", number = 999 },
  { kind = "object_missing", sha = "0123abcd", pr = 7 },
  { kind = "submit_rejected", per_thread = {}, reason = "stale head" },
  { kind = "submit_unknown", pr = 7 },
  { kind = "worktree_failed", detail = "disk full" },
  { kind = "reply_refused", action = "resolve", reason = "no permission" },
  { kind = "local_failed", op = "store save", detail = "EACCES" },
}

-- The static catch-all -------------------------------------------------------------------------------------

---Lua files lookout ships, repo-relative.
---@return string[]
local function shipped_lua()
  local files = {}
  for _, dir in ipairs({ "lua", "plugin", "ftplugin", "after" }) do
    for _, f in ipairs(vim.fn.globpath(ROOT .. "/" .. dir, "**/*.lua", false, true)) do
      files[#files + 1] = vim.fs.normalize(f):sub(#ROOT + 2)
    end
  end
  table.sort(files)
  return files
end

local function read(rel)
  local fd = assert(io.open(ROOT .. "/" .. rel, "rb"), "cannot read " .. rel)
  local src = fd:read("*a")
  fd:close()
  return src
end

---The source with its comments blanked to spaces (same length and line breaks); strings are kept, so
---`require("lookout.core.notice")` still counts.
---@param src string
---@return string
local function strip_comments(src)
  local out, i, n = {}, 1, #src
  while i <= n do
    local j = src:find("[-\"'%[]", i)
    if not j then
      out[#out + 1] = src:sub(i)
      break
    end
    out[#out + 1] = src:sub(i, j - 1)
    local c = src:sub(j, j)
    local long = src:match("^%[(=*)%[", c == "[" and j or j + 2)
    if c == "-" and src:sub(j + 1, j + 1) == "-" then
      local stop
      if long then
        local _, e = src:find("]" .. long .. "]", j + 4 + #long, true)
        stop = e or n
      else
        stop = (src:find("\n", j, true) or n + 1) - 1
      end
      out[#out + 1] = (src:sub(j, stop):gsub("[^\n]", " "))
      i = stop + 1
    elseif c == "[" and long then
      local _, e = src:find("]" .. long .. "]", j + 2 + #long, true)
      e = e or n
      out[#out + 1] = src:sub(j, e)
      i = e + 1
    elseif c == '"' or c == "'" then
      local k = j + 1
      while k <= n do
        local d = src:sub(k, k)
        if d == "\\" then
          k = k + 2
        elseif d == c or d == "\n" then
          break
        else
          k = k + 1
        end
      end
      out[#out + 1] = src:sub(j, k)
      i = k + 1
    else
      out[#out + 1] = c
      i = j + 1
    end
  end
  return table.concat(out)
end

local function line_of(src, pos)
  local _, breaks = src:sub(1, pos - 1):gsub("\n", "")
  return breaks + 1
end

---Each match of any of `patterns` in `code`, as "line N: text".
---@param code string   source with comments already blanked
---@param patterns string[]
---@return string[]
local function hits_in(code, patterns)
  local hits = {}
  for _, pattern in ipairs(patterns) do
    local from = 1
    while true do
      local s, e = code:find(pattern, from)
      if not s then
        break
      end
      hits[#hits + 1] = ("line %d: %s"):format(line_of(code, s), code:sub(s, e))
      from = e + 1
    end
  end
  return hits
end

---The `require(` of module `name` (dots literal) in any call form, as a pattern prefix.
---@param name string
---@return string[]
local function require_patterns(name)
  local quoted = vim.pesc(name)
  return {
    "%f[%w_]require%s*%(?%s*[\"']" .. quoted .. "[\"']",
    "%f[%w_]require%s*%(?%s*%[%[" .. quoted .. "%]%]",
  }
end

---Each require of lookout.core.notice in `src`'s code.
---@param src string
---@return string[]
local function notice_requires(src)
  return hits_in(strip_comments(src), require_patterns("lookout.core.notice"))
end

---Each reference to the notify module's `background` in `src`'s code: `<alias>.background` or
---`<alias>["background"]` for every local bound to require("lookout.shell.notify"), and
---`require("lookout.shell.notify").background`.
---@param src string
---@return string[]
local function background_bindings(src)
  local code = strip_comments(src)
  local patterns = {}
  for _, req in ipairs(require_patterns("lookout.shell.notify")) do
    patterns[#patterns + 1] = req .. "%s*%)?%s*%.%s*background%f[^%w_]"
    for alias in code:gmatch("local%s+([%a_][%w_]*)%s*=%s*" .. req) do
      patterns[#patterns + 1] = "%f[%w_]" .. alias .. "%s*%.%s*background%f[^%w_]"
      patterns[#patterns + 1] = "%f[%w_]" .. alias .. "%s*%[%s*[\"']background[\"']%s*%]"
    end
  end
  return hits_in(code, patterns)
end

---Every `background` field the LuaCATS annotations in `src` declare, as { line, type }:
---`---@field background T` (also `background?`) and `background: T` inside a `---@class` or `---@alias`
---table literal.
---@param src string
---@return { line: integer, type: string }[]
local function background_fields(src)
  local found, n = {}, 0
  for line in (src .. "\n"):gmatch("([^\n]*)\n") do
    n = n + 1
    local t = line:match("^%s*%-%-%-%s*@field%s+background%??%s+([^%s]+)")
    if t then
      found[#found + 1] = { line = n, type = t }
    elseif line:match("^%s*%-%-%-%s*@") or line:match("^%s*%-%-%-%s*|") then
      for typ in line:gmatch("%f[%w_]background%??%s*:%s*([%w_.]+)") do
        found[#found + 1] = { line = n, type = typ }
      end
    end
  end
  return found
end

-- Rows --------------------------------------------------------------------------------------------------------

describe("owner: shell/notify.background", function()
  it("each loud kind raised twice notifies once: 10 kinds, 10 lines", function()
    local notify = fresh_notify()
    local msgs = shown(function()
      for _ = 1, 2 do
        for _, e in ipairs(LOUD) do
          notify.background(e)
        end
      end
    end)
    eq(vim.tbl_map(result.describe, LOUD), msgs)
  end)

  it("a second failure of a kind with other fields notifies nothing", function()
    local notify = fresh_notify()
    local msgs = shown(function()
      notify.background({ kind = "fetch_failed", from = "github", op = "pr list", detail = "HTTP 502" })
      notify.background({ kind = "fetch_failed", from = "remote", op = "fetch", detail = "connection reset" })
    end)
    eq(1, #msgs)
  end)

  it("a new Neovim session notifies the kind again", function()
    local e = LOUD[3]
    eq(1, #shown(function()
      fresh_notify().background(e)
    end))
    eq(1, #shown(function()
      fresh_notify().background(e)
    end))
  end)

  it("a user action's line still shows every time, after its kind was noticed", function()
    local notify = fresh_notify()
    local e = LOUD[2]
    local msgs = shown(function()
      notify.background(e)
      notify.line(result.describe(e), vim.log.levels.ERROR)
      notify.line(result.describe(e), vim.log.levels.ERROR)
      notify.background(e)
    end)
    eq({ result.describe(e), result.describe(e), result.describe(e) }, msgs)
  end)

  it("local_failed is noticed once per op family: a refused setting does not hide a later store failure, and each repeats silently", function()
    local notify = fresh_notify()
    local config = { kind = "local_failed", op = "config", detail = "max_prs: expected a positive integer, got -1" }
    local store = { kind = "local_failed", op = "store.save", detail = "EACCES: permission denied" }
    local msgs = shown(function()
      notify.background(config)
      notify.background(store)
      notify.background({ kind = "local_failed", op = "repo.override", detail = "not owner/name" }) -- input again
      notify.background({ kind = "local_failed", op = "store.load", detail = "unparseable" }) -- store again
    end)
    eq({ result.describe(config), result.describe(store) }, msgs, "one line for the input family, one for the store family")
  end)

  it("FR-073: a quiet kind never notifies: background raises on each, and a loud kind after them still shows", function()
    local notify = fresh_notify()
    local msgs = shown(function()
      for _, e in ipairs({
        { kind = "not_git_repo", cwd = "/tmp/x" },
        { kind = "no_github_remote", remotes = { "origin" } },
        { kind = "gh_missing" },
      }) do
        local ok, err = pcall(notify.background, e)
        eq(false, ok, e.kind)
        truthy(tostring(err):find("quiet error never notifies", 1, true), tostring(err))
      end
      notify.background(LOUD[1])
    end)
    eq({ result.describe(LOUD[1]) }, msgs)
  end)
end)

-- The siblings, built as setup builds them -----------------------------------------------------------------

local SLUG = "lookout/notice"
local INDEX_OP = "LookoutOpenPrs"
local T0 = 1765411200

---Every lookout module unloaded, so what a row requires next loads as a new Neovim session would:
---nothing noticed yet.
local function fresh_lookout()
  for name in pairs(package.loaded) do
    if name == "lookout" or vim.startswith(name, "lookout.") then
      package.loaded[name] = nil
    end
  end
end

---@param overrides table?  config options
---@return lookout.Config
local function config_of(overrides)
  local parsed = require("lookout.core.config").parse(overrides or {})
  truthy(parsed.ok, "config.parse: " .. vim.inspect(parsed.error))
  return parsed.value
end

---Runs `start(cb)` and waits on the event loop for its one answer.
---@param start fun(cb: fun(r: lookout.Result))
---@param what string
---@return lookout.Result
local function answer_of(start, what)
  local got
  start(function(r)
    got = r
  end)
  return await(function()
    return got
  end, world.WAIT_MS, what)
end

---An error answer's error; fails naming the answer otherwise.
---@param r lookout.Result
---@param kind string
---@param what string
---@return lookout.Error
local function error_of(r, kind, what)
  truthy(not r.ok, what .. " answers an error: " .. vim.inspect(r))
  eq(kind, r.error.kind, what)
  return r.error
end

---A temp repository whose origin reads as github.com/<SLUG> while fetches reach its bare origin.
---@return lookout.test.Repo
local function github_repo()
  local r = repo.new()
  local url = ("https://github.com/%s.git"):format(SLUG)
  r:query({ "config", "remote.origin.url", url })
  r:query({ "config", ("url.%s.insteadOf"):format(r.origin), url })
  return r
end

---A github_repo and the Session over it, built as setup builds it: Session.for_dir(dir,
---session_ports(config), cb), with the repos override naming SLUG. Also answers the ports it was built
---over and the repository.
---@return lookout.Session session, lookout.LateSessionPorts ports, lookout.test.Repo r
local function open_session()
  local r = github_repo()
  local ports = require("lookout.shell.ports")
  local session_ports = ports.session_ports(config_of({ repos = { [vim.uv.fs_realpath(r.dir)] = SLUG } }))
  local session
  local built = answer_of(function(cb)
    session = require("lookout.orchestrator.session").for_dir(r.dir, session_ports, cb)
  end, "Session.for_dir")
  truthy(built.ok, "Session.for_dir: " .. vim.inspect(built.error))
  return session, session_ports, r
end

---A refresh for `reason`, answered.
---@param session lookout.Session
---@param reason lookout.RefreshReason
---@return lookout.Result
local function refresh(session, reason)
  return answer_of(function(cb)
    session:refresh(reason, cb)
  end, "session:refresh(" .. reason .. ")")
end

---A commit no repository holds.
local function absent(n)
  return ("%040x"):format(0xdead00 + n)
end

---Points the stand-in gh at an index query GitHub answers with HTTP 502 every time.
local function serve_failing_index()
  gh.scenario({
    responses = { [INDEX_OP] = { stderr = "HTTP 502: Bad Gateway (https://api.github.com/graphql)\n", exit = 1, repeats = true } },
  })
end

---Points the stand-in gh at an index query GitHub answers RATE_LIMITED every time, the GraphQL limit
---resetting at T0 + 600; answers the rate_limited error that limit is.
---@return lookout.LoudError
local function serve_rate_limit()
  local reset = T0 + 600
  local core = { limit = 5000, remaining = 4999, reset = reset, used = 1 }
  gh.scenario({
    responses = {
      [INDEX_OP] = {
        stdout = { data = vim.NIL, errors = { { type = "RATE_LIMITED", code = "graphql_rate_limit", message = "API rate limit already exceeded for user ID 4242." } } },
        stderr = "GraphQL: API rate limit already exceeded for user ID 4242.\n",
        exit = 1,
        repeats = true,
      },
      ["rate_limit"] = {
        stdout = { resources = { core = core, graphql = { limit = 5000, remaining = 0, reset = reset, used = 5000 } }, rate = core },
        repeats = true,
      },
    },
  })
  return { kind = "rate_limited", reset_at = reset }
end

describe("row: shell/ports.session_ports", function()
  it("binds notify.background itself: a kind raised twice through it shows one line", function()
    fresh_lookout()
    local ports = require("lookout.shell.ports")
    local notify = require(MODULE) -- the instance ports bound
    local bound = ports.session_ports(config_of()).background
    truthy(rawequal(notify.background, bound), "session_ports(config).background is not notify.background")
    local e = LOUD[5]
    local msgs = shown(function()
      bound(e)
      bound(e)
    end)
    eq({ result.describe(e) }, msgs)
  end)
end)

describe("row: orchestrator/session.lua", function()
  it("an automatic refresh failing twice shows one line", function()
    fresh_lookout()
    local session = open_session()
    serve_failing_index()
    local first
    local msgs = shown(function()
      first = error_of(refresh(session, "focus"), "fetch_failed", "the first refresh")
      error_of(refresh(session, "focus"), "fetch_failed", "the second refresh")
    end)
    eq({ result.describe(first) }, msgs)
    eq({}, world.notifications(), "no line outside the watched refreshes")
  end)

  it("a manual refresh while rate limited shows its line every time, after an automatic one noticed the kind", function()
    fresh_lookout()
    world.set_time(T0)
    local session = open_session()
    local limited = serve_rate_limit()
    local queries
    local msgs = shown(function()
      eq(limited, error_of(refresh(session, "focus"), "rate_limited", "the automatic refresh"))
      queries = gh.count(INDEX_OP)
      eq(limited, error_of(refresh(session, "manual"), "rate_limited", "the first manual refresh"))
      eq(limited, error_of(refresh(session, "manual"), "rate_limited", "the second manual refresh"))
      truthy(refresh(session, "focus").ok, "an automatic refresh while gated answers the state")
    end)
    local line = result.describe(limited)
    eq({ line, line, line }, msgs, "the automatic refresh's notice, then each manual refresh's line")
    eq(queries, gh.count(INDEX_OP), "no index query while gated")
  end)
end)

describe("row: orchestrator/object_store.lua", function()
  it("object_missing and a failed sync_heads, each raised twice, show one line each", function()
    fresh_lookout()
    local objects = open_session():objects()
    local need = require("lookout.core.object_need")
    local missing, failed
    local msgs = shown(function()
      for n = 1, 2 do
        local miss = error_of(answer_of(function(cb)
          objects:reads(need.oids({ absent(n) }).value).show(absent(n), "README.md", cb)
        end, "a read origin cannot serve"), "object_missing", "the read")
        eq(absent(n), miss.sha)
        missing = missing or miss
      end
      for n = 1, 2 do
        local sync = error_of(answer_of(function(cb)
          objects:sync_heads({ { pr = n, head = absent(n) } }, cb)
        end, "sync_heads of a head origin lacks"), "fetch_failed", "sync_heads")
        eq("remote", sync.from)
        failed = failed or sync
      end
    end)
    eq({ result.describe(missing), result.describe(failed) }, msgs)
    eq({}, world.notifications(), "no line outside the watched calls")
  end)

  it("Session's then ObjectStore's fetch_failed show one line in all", function()
    fresh_lookout()
    local session = open_session()
    serve_failing_index()
    local first
    local msgs = shown(function()
      first = error_of(refresh(session, "focus"), "fetch_failed", "the automatic refresh")
      eq("github", first.from)
      local sync = error_of(answer_of(function(cb)
        session:objects():sync_heads({ { pr = 1, head = absent(1) } }, cb)
      end, "sync_heads"), "fetch_failed", "sync_heads")
      eq("remote", sync.from)
    end)
    eq({ result.describe(first) }, msgs)
  end)
end)

---The CheckoutsPorts over a Session's ports, git narrowed by ports.local_git; Reviewed takes the
---git and background of the same table.
---@param ports lookout.LateSessionPorts
---@return lookout.CheckoutsPorts
local function local_ports(ports)
  return {
    git = require("lookout.shell.ports").local_git(ports.git),
    notify = ports.notify,
    background = ports.background,
    config = ports.config,
  }
end

describe("row: orchestrator/reviewed.lua", function()
  it("a failed record, raised twice, shows one line", function()
    fresh_lookout()
    local session, ports = open_session()
    local reviewed = require("lookout.orchestrator.reviewed").new(session:objects(), local_ports(ports))
    local first
    local msgs = shown(function()
      for n = 1, 2 do
        local failed = error_of(answer_of(function(cb)
          reviewed:record(n, absent(n), nil, cb)
        end, "record of a head the repository lacks"), "local_failed", "record")
        eq("update_ref", failed.op)
        first = first or failed
      end
    end)
    eq({ result.describe(first) }, msgs)
    eq({}, world.notifications(), "no line outside the watched records")
  end)
end)

---An index GitHub answers with no open PR.
local EMPTY_INDEX = '{"data":{"repository":{"pullRequests":{"totalCount":0,'
  .. '"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}\n'

describe("row: orchestrator/checkouts.lua", function()
  it("cleanup_closed failing twice, then release failing, show one line in all", function()
    fresh_lookout()
    local session, ports, r = open_session()
    gh.scenario({ responses = { [INDEX_OP] = { stdout = EMPTY_INDEX, repeats = true } } })
    local checkouts = require("lookout.orchestrator.checkouts").new(session, local_ports(ports))
    local created = answer_of(function(cb)
      checkouts:create(1, r:rev("HEAD"), cb)
    end, "checkouts:create(1)")
    truthy(created.ok, "checkouts:create: " .. vim.inspect(created.error))
    r:query({ "worktree", "lock", "--reason", "matrix: git refuses to remove it", created.value.root })
    local state = refresh(session, "manual")
    truthy(state.ok and state.value.kind == "fresh", "precondition: a fresh index without PR #1: " .. vim.inspect(state))

    local first
    local msgs = shown(function()
      for _ = 1, 2 do
        local failed = error_of(answer_of(function(cb)
          checkouts:cleanup_closed({}, cb)
        end, "checkouts:cleanup_closed"), "worktree_failed", "cleanup_closed")
        first = first or failed
      end
      error_of(answer_of(function(cb)
        checkouts:release(1, cb)
      end, "checkouts:release(1)"), "worktree_failed", "release")
    end)
    eq({ result.describe(first) }, msgs)
    eq({}, world.notifications(), "no line outside the watched calls")
    r:query({ "worktree", "unlock", created.value.root })
  end)
end)

-- Through setup ------------------------------------------------------------------------------------------------

local START_DIR, START_PATH = vim.fn.getcwd(), vim.env.PATH
local QUIET_MS = 500 -- a quiet outcome has nothing to wait for: the time it gets to break silence
local SETTLE_MS = 300 -- after an outcome: long enough for a further line to show up
local GH_VERSION = { stdout = "gh version 2.63.0 (2024-11-27)\nhttps://github.com/cli/cli/releases/tag/v2.63.0\n", repeats = true }

after_each_check(function()
  vim.env.PATH = START_PATH
  vim.api.nvim_set_current_dir(START_DIR)
end)

---@param event string
---@param bufnr integer?
local function fire(event, bufnr)
  vim.api.nvim_exec_autocmds(event, bufnr and { buffer = bufnr, modeline = false } or { modeline = false })
end

---`:Review <args>` through Neovim's command dispatcher.
local function review(...)
  vim.api.nvim_cmd({ cmd = "Review", args = { ... } }, {})
end

---Runs the event loop for `ms` with nothing to wait for (an absence is checked after it).
local function settle(ms)
  vim.wait(ms, function()
    return false
  end, 10)
end

---Waits until `msgs` holds `n` lines.
local function await_lines(msgs, n, what)
  await(function()
    return #msgs >= n
  end, 2 * world.WAIT_MS, what)
end

---Counts User LookoutRefreshed (wiring/overlay fires it after every refresh that ran) from now on.
---@return { n: integer }
local function count_refreshes()
  local seen = { n = 0 }
  vim.api.nvim_create_autocmd("User", {
    group = vim.api.nvim_create_augroup("LookoutTestNoticeRefreshes", { clear = true }),
    pattern = "LookoutRefreshed",
    callback = function()
      seen.n = seen.n + 1
    end,
  })
  return seen
end

---FocusGained, then waits for the refresh it runs to finish.
---@param seen { n: integer }
local function focus(seen)
  local before = seen.n
  fire("FocusGained")
  await(function()
    return seen.n > before
  end, 2 * world.WAIT_MS, "the outcome of FocusGained's refresh")
end

---Makes `r` the current directory and sets lookout up there with the real `setup` and no options.
---@param r lookout.test.Repo
---@return lookout.Session  the current directory's Session
local function set_up_in(r)
  vim.api.nvim_set_current_dir(r.dir)
  local lookout = require("lookout")
  lookout.setup({})
  return truthy(lookout.health_deps().session_for(r.dir), "the current directory's Session")
end

---PATH without gh for this testcase: only the git shim and bash (the shim's interpreter).
local function remove_gh()
  local bin = world.tmpdir("notice-no-gh")
  assert(vim.uv.fs_symlink(world.BIN .. "/git", bin .. "/git"))
  assert(vim.uv.fs_symlink(vim.fn.exepath("bash"), bin .. "/bash"))
  vim.env.PATH = bin
  eq("", vim.fn.exepath("gh"), "gh on the test PATH")
end

---A user opening a file of `r` and coming back to Neovim, then pressing :Review refresh: answers the
---state the Session is left in once it switched off.
---@param session lookout.Session
---@param r lookout.test.Repo
---@return lookout.IndexState
local function open_quietly(session, r)
  vim.cmd.edit(vim.fn.fnameescape(r:path("README.md")))
  fire("BufEnter", vim.api.nvim_get_current_buf())
  fire("FocusGained")
  review("refresh")
  local off = await(function()
    local s = session:index_state()
    return s.kind == "off" and s
  end, 2 * world.WAIT_MS, "the Session switched off")
  settle(QUIET_MS)
  return off
end

---`:checkhealth lookout` through Neovim's command dispatcher: the report's vim.health entries.
---@return lookout.test.HealthEntry[]
local function health_report()
  return health.entries(health.run(3 * world.WAIT_MS))
end

---The entries at `level` whose text holds `text` and whose advice, when `advice` is given, holds it too.
---@param report lookout.test.HealthEntry[]
---@param level string
---@param text string
---@param advice string?
---@return lookout.test.HealthEntry[]
local function entries(report, level, text, advice)
  return vim.tbl_filter(function(e)
    return e.level == level
      and e.text:find(text, 1, true) ~= nil
      and (advice == nil or vim.iter(e.advice):any(function(a)
        return a:find(advice, 1, true) ~= nil
      end))
  end, report)
end

describe("row: init.lua (through setup)", function()
  it("FocusGained's automatic refresh failing twice shows one line", function()
    serve_failing_index()
    set_up_in(github_repo())
    local seen = count_refreshes()
    local msgs = shown(function()
      focus(seen)
      focus(seen)
    end)
    eq(2, gh.count(INDEX_OP), "both refreshes queried the index")
    eq(1, #msgs, vim.inspect(msgs))
    truthy(msgs[1]:find("HTTP 502", 1, true), msgs[1])
  end)

  it(":Review refresh while rate limited shows its line every time, after FocusGained's refresh noticed the kind", function()
    world.set_time(T0)
    local limited = serve_rate_limit()
    set_up_in(github_repo())
    local seen = count_refreshes()
    local queries
    local msgs = shown(function(msgs)
      focus(seen)
      queries = gh.count(INDEX_OP)
      review("refresh")
      await_lines(msgs, 2, "the first :Review refresh's line")
      review("refresh")
      await_lines(msgs, 3, "the second :Review refresh's line")
      fire("FocusGained")
      settle(SETTLE_MS)
    end)
    local line = result.describe(limited)
    eq({ line, line, line }, msgs, "FocusGained's notice, then each :Review refresh's line; FocusGained while gated none")
    eq(queries, gh.count(INDEX_OP), "no index query while gated")
  end)

  it(":Review 999 shows its line every time, after pr_not_found was noticed", function()
    gh.scenario({
      responses = {
        LookoutPrDetail = {
          stdout = { data = vim.NIL, errors = { { type = "NOT_FOUND", path = { "repository", "pullRequest" }, message = "Could not resolve to a PullRequest with the number of 999." } } },
          stderr = "GraphQL: Could not resolve to a PullRequest with the number of 999. (repository.pullRequest)\n",
          exit = 1,
          repeats = true,
        },
      },
    })
    set_up_in(github_repo())
    local notify = require(MODULE) -- the instance setup bound
    local not_found = { kind = "pr_not_found", number = 999 }
    local line = result.describe(not_found)
    local msgs = shown(function(msgs)
      notify.background(not_found)
      review("999")
      await_lines(msgs, 2, "the first :Review 999's line")
      review("999")
      await_lines(msgs, 3, "the second :Review 999's line")
      settle(SETTLE_MS)
    end)
    eq({ line, line, line }, msgs, "the noticed kind, then each :Review 999's line")
  end)

  it("Checkouts through wiring/review: each refresh's cleanup failing to remove a closed PR's locked private checkout shows one line in all", function()
    local w = rw.new()
    w:serve()
    w:enter()
    require("lookout").setup(w:setup_opts())
    local seen = count_refreshes()
    local root = w.git_dir .. "/lookout/worktrees/"
    local function private_checkout()
      return vim.iter(rw.worktrees(w.repo)):find(function(wt)
        return vim.startswith(wt.path, root)
      end)
    end
    review(tostring(rw.PR))
    await(function()
      return rw.panel() ~= nil and rw.file(rw.panel_lines(), "src/auth.lua") ~= nil
    end, 4 * world.WAIT_MS, "#142's review panel")
    review("worktree")
    local wt = await(function()
      return rw.panel() ~= nil and vim.endswith(rw.panel_lines()[2] or "", "checked out · private") and private_checkout()
    end, 4 * world.WAIT_MS, "#142's review in its private checkout")
    review("close")
    await(function()
      return rw.panel() == nil
    end, 2 * world.WAIT_MS, "the review tab closed")
    w.repo:query({ "worktree", "lock", "--reason", "matrix: git refuses to remove it", wt.path })
    local pr = w:pr()
    pr.state, pr.closed_by, pr.updated_at = "CLOSED", "alice", pr.updated_at + 60
    w:serve()

    local msgs = shown(function(msgs)
      for _ = 1, 2 do
        local before = seen.n
        review("refresh")
        await(function()
          return seen.n > before
        end, 2 * world.WAIT_MS, "the outcome of :Review refresh")
        await_lines(msgs, 1, "the cleanup's line")
      end
      focus(seen)
      settle(SETTLE_MS)
    end)
    local prefix = result.describe({ kind = "worktree_failed", detail = "DETAIL" }):match("^(.-)DETAIL")
    eq(1, #msgs, vim.inspect(msgs))
    truthy(vim.startswith(msgs[1], prefix), msgs[1])
    truthy(private_checkout(), "the locked checkout is still there")
    eq({}, world.notifications(), "no line outside the watched refreshes")
    w.repo:query({ "worktree", "unlock", wt.path })
  end)

  it("AS-017: with gh missing, opening files and :Review refresh switch the overlay off for the repository and notify nothing", function()
    local r = github_repo()
    remove_gh()
    local session = set_up_in(r)
    local off
    local msgs = shown(function()
      off = open_quietly(session, r)
    end)
    eq("gh_missing", off.reason.kind)
    eq({}, msgs, "notifications")
    eq("", require("lookout").overlay_status(), "the overlay status while off")
  end)

  it("AS-017: without a GitHub remote, opening files and :Review refresh switch the overlay off for the repository, notify nothing and query no GitHub", function()
    local r = repo.new()
    gh.scenario({ responses = {} })
    local session = set_up_in(r)
    local off
    local msgs = shown(function()
      off = open_quietly(session, r)
    end)
    eq("no_github_remote", off.reason.kind)
    eq({}, msgs, "notifications")
    eq({}, gh.calls(), "GitHub queries")
  end)

  it("AS-077: with gh missing, :checkhealth lookout names the missing GitHub CLI with an error and how to install it, and nothing notifies", function()
    local r = github_repo()
    remove_gh()
    set_up_in(r)
    local report
    local msgs = shown(function()
      report = health_report()
    end)
    truthy(#entries(report, "error", "(gh)", "https://cli.github.com") > 0, vim.inspect(report))
    eq({}, msgs, "notifications")
  end)

  it("AS-077: without a GitHub remote, :checkhealth lookout names the missing GitHub remote with an error and git remote, and nothing notifies", function()
    gh.scenario({ responses = { [""] = GH_VERSION, version = GH_VERSION } })
    set_up_in(repo.new())
    local report
    local msgs = shown(function()
      report = health_report()
    end)
    truthy(#entries(report, "error", "GitHub remote", "git remote") > 0, vim.inspect(report))
    eq({}, msgs, "notifications")
  end)

  it("AS-078: a correct setup notifies nothing, and the health check reports OK for gh, its account, the repository and Neovim with no error or warning", function()
    gh.scenario({ responses = { [""] = GH_VERSION, version = GH_VERSION, [INDEX_OP] = { stdout = EMPTY_INDEX, repeats = true } } })
    local r = github_repo()
    set_up_in(r)
    local seen = count_refreshes()
    local report
    local msgs = shown(function()
      vim.cmd.edit(vim.fn.fnameescape(r:path("README.md")))
      focus(seen)
      report = health_report()
    end)
    eq({}, msgs, "notifications")
    local v = vim.version()
    for _, needle in ipairs({ "2.63.0", "octocat", SLUG, ("%d.%d.%d"):format(v.major, v.minor, v.patch) }) do
      truthy(#entries(report, "ok", needle) > 0, ("an OK entry naming %s: %s"):format(needle, vim.inspect(report)))
    end
    eq({}, vim.tbl_filter(function(e)
      return e.level == "error" or e.level == "warn"
    end, report), "no error or warning")
  end)
end)

-- History and Comments through setup (CT-5's review world) ------------------------------------------------

---Keys through Neovim's input queue, mappings applied ("mx": remap, execute now).
local function press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

---GitHub failing the commit→PR lookup (History's gh.commit_prs) with HTTP 502 every time.
local FAILING_COMMIT_PRS = {
  [rw.OPS.commit_prs] = { { stderr = "HTTP 502: Bad Gateway (https://api.github.com/graphql)\n", exit = 1, repeats = true } },
}

---A review world entered and set up with the real `setup`; `serve` is World:serve's options, false when
---the caller already pointed the stand-in gh at it.
---@param w review_world.World?
---@param serve review_world.ServeOpts|false|nil
---@return review_world.World
local function review_world(w, serve)
  w = w or rw.new()
  if serve ~= false then
    w:serve(serve)
  end
  w:enter()
  require("lookout").setup(w:setup_opts())
  return w
end

---Lines `from` to `to` of `msgs` are each a user action's own line: each holds every one of `needles`.
---@param msgs string[]
---@param from integer
---@param to integer
---@param needles string[]
local function each_action_shows(msgs, from, to, needles)
  for i = from, to do
    local line = msgs[i] or ""
    for _, needle in ipairs(needles) do
      truthy(line:find(needle, 1, true), ("line %d lacks %q: %s"):format(i, needle, vim.inspect(msgs)))
    end
  end
end

describe("row: wiring/history and orchestrator/history (through setup)", function()
  it(":Review since <a commit no repository holds>, twice: the catch-up's log read fails, and the ObjectStore's object_missing shows one line in all", function()
    review_world()
    world.git_log()
    local gone = absent(42)
    local msgs = shown(function(msgs)
      review("since", gone)
      await_lines(msgs, 1, "the first catch-up's object_missing")
      local fetches = #world.git_calls("fetch")
      truthy(fetches > 0, "the first catch-up refetched " .. gone)
      review("since", gone)
      await(function()
        return #world.git_calls("fetch") > fetches
      end, 2 * world.WAIT_MS, "the second catch-up's refetch")
      settle(SETTLE_MS)
    end)
    eq({ result.describe({ kind = "object_missing", sha = gone }) }, msgs, "the ObjectStore's notice; History and the review add none (FR-074)")
    eq(1, #vim.api.nvim_list_tabpages(), "no catch-up tab opened")
  end)

  it("<leader>rb shows its fetch_failed line on every press while GitHub fails the commit→PR lookup, after the kind was noticed", function()
    local w = review_world(nil, { responses = FAILING_COMMIT_PRS })
    local notify = require(MODULE) -- the instance setup bound
    local noticed = { kind = "fetch_failed", from = "github", op = "pr list", detail = "HTTP 502" }
    vim.cmd.edit(vim.fn.fnameescape(w:path("src/auth.lua")))
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    local msgs = shown(function(msgs)
      notify.background(noticed)
      for n = 2, 3 do
        press("<leader>rb")
        await_lines(msgs, n, "blame press " .. (n - 1) .. "'s line")
      end
      settle(SETTLE_MS)
    end)
    eq(result.describe(noticed), msgs[1])
    eq(3, #msgs, vim.inspect(msgs))
    each_action_shows(msgs, 2, 3, { "lookout: fetching ", " from GitHub failed", "HTTP 502" })
    eq(2, gh.count(rw.OPS.commit_prs), "each press asked GitHub: a failed lookup is never cached")
  end)

  it(":Review since <rev> shows its fetch_failed line every time while GitHub fails the commit→PR lookup, after the kind was noticed", function()
    local w = review_world(nil, { responses = FAILING_COMMIT_PRS })
    local notify = require(MODULE)
    local noticed = { kind = "fetch_failed", from = "github", op = "pr list", detail = "HTTP 502" }
    local msgs = shown(function(msgs)
      notify.background(noticed)
      for n = 2, 3 do
        review("since", w.initial)
        await_lines(msgs, n, ":Review since " .. (n - 1) .. "'s line")
      end
      settle(SETTLE_MS)
    end)
    eq(result.describe(noticed), msgs[1])
    eq(3, #msgs, vim.inspect(msgs))
    each_action_shows(msgs, 2, 3, { "lookout: fetching ", " from GitHub failed", "HTTP 502" })
    eq(1, #vim.api.nvim_list_tabpages(), "no catch-up tab opened")
  end)

  it(":Review done shows its local_failed line every time while the last-look point cannot move, after the kind was noticed", function()
    local w = review_world()
    review("since", w.initial)
    local header = ("main · %s..%s"):format(rw.short(w.initial), rw.short(w.repo:rev("main")))
    await(function()
      return rw.panel() ~= nil and vim.iter(rw.panel_lines()):any(function(l)
        return l:find(header, 1, true) ~= nil
      end)
    end, 4 * world.WAIT_MS, "the catch-up panel " .. header)
    local lock = w.git_dir .. "/refs/lookout/last-look/main.lock"
    vim.fn.mkdir(vim.fs.dirname(lock), "p")
    local fd = assert(io.open(lock, "wb"), "cannot hold " .. lock)
    fd:close()
    local notify = require(MODULE)
    local noticed = { kind = "local_failed", op = "store save", detail = "EACCES" }
    local msgs = shown(function(msgs)
      notify.background(noticed)
      for n = 2, 3 do
        review("done")
        await_lines(msgs, n, ":Review done " .. (n - 1) .. "'s line")
      end
      settle(SETTLE_MS)
    end)
    os.remove(lock)
    eq(result.describe(noticed), msgs[1])
    eq(3, #msgs, vim.inspect(msgs))
    each_action_shows(msgs, 2, 3, { "lookout: local operation update_ref failed" })
    eq("", vim.trim(w.repo:query({ "for-each-ref", "refs/lookout/last-look/" })), "the last-look point did not move")
  end)
end)

describe("row: wiring/comments and orchestrator/comments (through setup)", function()
  it("a refused reply and a refused resolve each show their line on every press, after reply_refused was noticed", function()
    local w = cw.new()
    cw.serve(w, { reply = "locked", resolve = "forbidden" })
    review_world(w, false)
    review(tostring(rw.PR))
    await(function()
      return rw.panel() ~= nil and rw.find(rw.panel_lines(), "should this be httpOnly%?$") ~= nil
    end, 4 * world.WAIT_MS, "#142's review panel with its open thread")
    rw.focus_panel("should this be httpOnly%?$")
    press("<CR>")
    local reply = await(function()
      return cw.conversation("should this be httpOnly?") ~= nil and cw.editing()
    end, 2 * world.WAIT_MS, "the thread view")
    press("<Esc>ggcGplease reconsider<Esc>")
    local notify = require(MODULE)
    local noticed = { kind = "reply_refused", action = "resolve", reason = "no permission" }
    local msgs = shown(function(msgs)
      notify.background(noticed)
      for n = 2, 3 do
        press("<C-s>")
        await_lines(msgs, n, "<C-s> " .. (n - 1) .. "'s refusal")
      end
      for n = 4, 5 do
        press("<C-r>")
        await_lines(msgs, n, "<C-r> " .. (n - 3) .. "'s refusal")
      end
      settle(SETTLE_MS)
    end)
    eq(result.describe(noticed), msgs[1])
    eq(5, #msgs, vim.inspect(msgs))
    each_action_shows(msgs, 2, 3, { "lookout: GitHub refused the reply", cw.REASONS.locked })
    each_action_shows(msgs, 4, 5, { "lookout: GitHub refused to resolve the thread", cw.REASONS.forbidden })
    eq({ "please reconsider" }, rw.buf_lines(reply), "the refused text stays in the reply area")
    eq(2, #cw.calls(cw.OPS.reply), "each <C-s> sent the reply")
    eq(2, #cw.calls(cw.OPS.resolve), "each <C-r> sent the resolve")
  end)

  it("a draft's drift read of a commit no repository holds, raised by two R presses, shows the ObjectStore's object_missing once and the draft's outdated line each time", function()
    local w = cw.new()
    cw.serve(w, {})
    review_world(w, false)
    world.git_log()
    review(tostring(rw.PR))
    await(function()
      return rw.panel() ~= nil and rw.file(rw.panel_lines(), "src/auth.lua") ~= nil
    end, 4 * world.WAIT_MS, "#142's review panel listing src/auth.lua")
    rw.focus_file("src/auth.lua")
    press("<CR>")
    local pane = await(function()
      local win, buf = rw.pane()
      return buf and vim.endswith(vim.api.nvim_buf_get_name(buf), "/src/auth.lua") and win
    end, 2 * world.WAIT_MS, "the pane to show src/auth.lua")
    rw.focus(pane, 32)
    press("c")
    await(function()
      return rw.in_float() and cw.editing() ~= nil
    end, 2 * world.WAIT_MS, "the composer on src/auth.lua:32")
    local body = "written at a head that vanished"
    press("<Esc>ggcG" .. body .. "<Esc>")
    vim.api.nvim_cmd({ cmd = "write" }, {})
    vim.api.nvim_cmd({ cmd = "close" }, {})
    local drafted = await(function()
      return cw.draft(w, body)
    end, 2 * world.WAIT_MS, "the draft stored")
    eq(w:pr().head, drafted.commit, "precondition: the composer drafts at #142's pushed head")

    -- The draft now names a commit neither the repository nor origin holds (a head a force-push dropped
    -- and gc pruned). Only its commit changes: its rev stays, so the reload reads no lost edit.
    local gone = absent(43)
    local file = cw.review_file(w)
    local fd = assert(io.open(file, "rb"))
    local text, n = fd:read("*a"):gsub('("commit"%s*:%s*")' .. drafted.commit .. '"', "%1" .. gone .. '"')
    fd:close()
    eq(1, n, "the draft's commit, the review file's only one at #142's head")
    fd = assert(io.open(file, "wb"))
    fd:write(text)
    fd:close()

    ---The git fetches that asked for `gone` by name: each is a drift read's refetch.
    local function refetches()
      return #vim.tbl_filter(function(c)
        return vim.iter(c.argv):any(function(a)
          return a:find(gone, 1, true) ~= nil
        end)
      end, world.git_calls("fetch"))
    end
    ---The reads of a file at `gone` the shim logged: each is one drift read's first try.
    local function reads()
      return #vim.tbl_filter(function(c)
        return vim.iter(c.argv):any(function(a)
          return vim.startswith(a, gone .. ":")
        end)
      end, world.git_calls("show"))
    end
    eq(0, refetches(), "precondition: nothing asked for " .. gone .. " yet")

    -- One R starts several reads of `gone` (the review panel's placement and the pane's signs), and
    -- the ObjectStore joins each one's refetch to the fetch of the same set in flight. A fetch that
    -- lands in a few milliseconds can finish before the last of them misses, which then refetches on
    -- its own: held for half a bounded wait, the one fetch is still in flight when every read of the
    -- same R asks for it, so each R refetches exactly once. A fetch joined that way would hide a reader
    -- reading twice, so the reads are counted too: each reader reads `gone` once per R.
    world.slow_git({ fetch = math.floor(world.WAIT_MS / 2) })
    rw.focus_panel("^#142")
    local msgs = shown(function(msgs)
      press("R")
      await_lines(msgs, 2, "the first R's object_missing and outdated lines")
      settle(SETTLE_MS)
      eq(1, refetches(), "the first R's drift reads refetched " .. gone .. " in one fetch")
      eq(2, reads(), "the first R: one read of " .. gone .. " by the panel's placement, one by the pane's signs")
      press("R")
      await_lines(msgs, 3, "the second R's outdated line")
      settle(SETTLE_MS)
      eq(2, refetches(), "the second R's drift reads refetched " .. gone .. " again, in one fetch")
      eq(4, reads(), "the second R: one read of " .. gone .. " by each reader again")
    end)
    local missing = result.describe({ kind = "object_missing", sha = gone, pr = rw.PR })
    eq(missing, msgs[1], "the ObjectStore's notice of the first read")
    eq(3, #msgs, vim.inspect(msgs))
    each_action_shows(msgs, 2, 3, {
      ("lookout: drafts on src/auth.lua written at %s are outdated"):format(gone:sub(1, 7)),
      (missing:gsub("^lookout: ", "")),
      "R reads it again",
    })
    eq(gone, cw.draft(w, body).commit, "the draft stays, outdated")
  end)
end)

describe("catch-all: static", function()
  it("recognises each require of lookout.core.notice, and nothing else", function()
    for _, hit in ipairs({
      'local notice = require("lookout.core.notice")',
      "local n = require 'lookout.core.notice'",
      "require([[lookout.core.notice]]).decide(s, k)",
    }) do
      eq(1, #notice_requires(hit), "missed: " .. hit)
    end
    for _, miss in ipairs({
      '-- require("lookout.core.notice")',
      'require("lookout.core.notice_view")',
      'require("lookout.shell.notify")',
    }) do
      eq({}, notice_requires(miss), "false alarm: " .. miss)
    end
  end)

  it("lookout.core.notice is required only by " .. OWNER, function()
    local files = shipped_lua()
    truthy(vim.tbl_contains(files, OWNER), "the scan did not find " .. OWNER)
    truthy(#notice_requires(read(OWNER)) > 0, OWNER .. " no longer requires lookout.core.notice")
    local offenders = {}
    for _, rel in ipairs(files) do
      if rel ~= OWNER then
        for _, hit in ipairs(notice_requires(read(rel))) do
          offenders[#offenders + 1] = rel .. " " .. hit
        end
      end
    end
    eq({}, offenders)
  end)

  it("recognises each binding of notify.background, and nothing else", function()
    for _, hit in ipairs({
      'local notify = require("lookout.shell.notify")\nreturn { background = notify.background }',
      "local n = require 'lookout.shell.notify'\nn.background(e)",
      'local notify = require("lookout.shell.notify")\nlocal b = notify["background"]',
      'local bg = require("lookout.shell.notify").background',
    }) do
      eq(1, #background_bindings(hit), "missed: " .. hit)
    end
    for _, miss in ipairs({
      'local notify = require("lookout.shell.notify")\nreturn { line = notify.line }',
      "ports.background(e)",
      "local notify = other\nnotify.background(e)",
      '-- require("lookout.shell.notify").background',
      'local notify = require("lookout.shell.notify")\nlocal x = notify.background_count',
    }) do
      eq({}, background_bindings(miss), "false alarm: " .. miss)
    end
  end)

  it("notify.background is bound only by its owner shell/notify.lua, shell/ports.lua and init.lua", function()
    local allowed = { [OWNER] = true, ["lua/lookout/shell/ports.lua"] = true, ["lua/lookout/init.lua"] = true }
    local offenders = {}
    for _, rel in ipairs(shipped_lua()) do
      if not allowed[rel] then
        for _, hit in ipairs(background_bindings(read(rel))) do
          offenders[#offenders + 1] = rel .. " " .. hit
        end
      end
    end
    eq({}, offenders)
  end)

  it("recognises each background field declaration, and nothing else", function()
    eq({ { line = 1, type = "lookout.BackgroundFn" } }, background_fields("---@field background lookout.BackgroundFn"))
    eq({ { line = 2, type = "BackgroundFn" } }, background_fields("x\n---@class lookout.P { git: G, background?: BackgroundFn }"))
    eq({}, background_fields("---@field background_ms integer\n---@alias lookout.BackgroundFn fun(e: lookout.LoudError)"))
  end)

  it("every background field declared in lua/lookout/types/ is lookout.BackgroundFn", function()
    local declared, offenders = 0, {}
    for _, rel in ipairs(shipped_lua()) do
      if vim.startswith(rel, "lua/lookout/types/") then
        for _, f in ipairs(background_fields(read(rel))) do
          declared = declared + 1
          if f.type ~= "lookout.BackgroundFn" then
            offenders[#offenders + 1] = ("%s line %d: background is %s"):format(rel, f.line, f.type)
          end
        end
      end
    end
    truthy(declared > 0, "the scan found no background field in lua/lookout/types/")
    eq({}, offenders)
  end)
end)
