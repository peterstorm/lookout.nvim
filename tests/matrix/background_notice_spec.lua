-- Owned rule (FR-072, AS-016, AD-13): a background failure notifies once per kind per Neovim session.
-- Owner: lua/lookout/shell/notify.lua (`background`, deciding with lua/lookout/core/notice.lua over the
-- one process-wide seen set). core/notice.lua also words the outdated-items warning (FR-021) for
-- lua/lookout/orchestrator/placements.lua, which uses that wording alone and decides no background failure.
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
--                rate limited shows its line every time, after an automatic one noticed the kind. So does
--                one whose changed heads cannot be fetched (sync_heads fails), while automatic ones,
--                failing at the index and at the heads alike (fetch_failed), give one line in all.
--                ObjectStore: a prune failing twice (a ref's lock held) gives one line; a failed sync_heads
--                and an object_missing (its refetch failed) none, however often: they are answered to a
--                refresh and to a read, whose asker shows them.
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
--                after the kind was noticed. A default branch no remote HEAD names, guessed anew by each
--                refresh, gives one line in all.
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
--                twice, fails the catch-up's log read: each run shows the object_missing in one line
--                (FR-074) and no tab opens. The user's own actions show their line on every press,
--                after their kind was noticed too: <leader>rb and
--                :Review since while GitHub fails the commit→PR lookup (fetch_failed; a failed lookup
--                is asked again each time), and :Review done while the last-look ref cannot move (its
--                lock held: local_failed from update_ref; the point stays unset).
--   comments     through the real setup (wiring/comments, CT-6's world): in #142's thread view, a reply
--                GitHub refuses (<C-s>) and a resolve it refuses (<C-r>), each pressed twice, show their
--                reply_refused line with GitHub's reason every time, after the kind was noticed; each
--                press reaches GitHub and the refused text stays in the reply area.
--   placements   through the same setup (orchestrator/placements): a draft written with the composer and a
--                note, both at a commit neither the repository nor origin holds (put in the review file, the
--                draft's rev kept): two R presses in the panel each read their one item drift once and
--                refetch that commit once, and the items' one outdated line, counting both and naming their
--                path, commit and why (the object_missing), shows once on each R (FR-021), nothing else
--                saying the miss (FR-074).
--   overlay      not here: a PR whose hunks cannot be read shows one line over two loads
--                (tests/wiring/overlay_wiring_spec.lua), a missing commit's one line and the other PRs'
--                marks are AS-019's (tests/acceptance/overlay_spec.lua).
--   not covered History's commit-prs cache failures are warned at most once per blame or catch-up, a
--                per-flow rule (tests/orchestrator/history_spec.lua), never a background notice.
--   catch-all   static: lookout.core.notice is required only by shell/notify.lua, and by
--                orchestrator/placements.lua for unreadable_items alone (never family, key, empty or
--                decide); no shipped file words the drafts-only or notes-only outdated line it replaced;
--                notify.background is bound only by its owner shell/notify.lua, shell/ports.lua
--                and init.lua; every `background` field declared in lua/lookout/types/ is
--                lookout.BackgroundFn.

local cw = require("acceptance.support.comments_world")
local driver = require("support.driver")
local fixtures = require("matrix.support.fixtures")
local gh = require("support.gh")
local health = require("support.health")
local repo = require("support.repo")
local results = require("support.results")
local rw = require("acceptance.support.review_world")
local scan = require("support.source_scan")
local world = require("support.world")
local result = require("lookout.core.result")

local OWNER = "lua/lookout/shell/notify.lua"
local PLACEMENTS = "lua/lookout/orchestrator/placements.lua"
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

---Each require of lookout.core.notice in `src`'s code.
---@param src string
---@return string[]
local function notice_requires(src)
  return scan.find_all(scan.mask(src), scan.require_patterns("lookout.core.notice"))
end

---What follows a value whose `unreadable_items` is read.
local WORDING = "^%s*%.%s*unreadable_items%f[^%w_]"

---Each use `src`'s code makes of lookout.core.notice other than its `unreadable_items`, as "line N: text".
---The module may only be bound whole by `local <alias> = require(...)`, and it or an alias only read as
---`.unreadable_items`: any other mention is reported (another field, an index, the module handed on).
---@param src string
---@return string[]
local function beyond_wording(src)
  local code, found, aliases = scan.mask(src), {}, {}

  ---Reports each match of `pattern` in `masked` that `allowed`, given the text around it, refuses.
  ---@param masked string
  ---@param pattern string
  ---@param allowed fun(before: string, after: string): boolean
  local function check(masked, pattern, allowed)
    local s, e = masked:find(pattern)
    while s do
      if not allowed(masked:sub(1, s - 1), masked:sub(e + 1)) then
        found[#found + 1] = ("line %d: %s"):format(scan.line_of(code, s), code:match("^[^\n]*", s))
      end
      s, e = masked:find(pattern, e + 1)
    end
  end

  for _, req in ipairs(scan.require_patterns("lookout.core.notice")) do
    check(code, req .. "%s*%)?", function(before, after)
      local alias = before:match("%f[%w_]local%s+([%a_][%w_]*)%s*=%s*$")
      if alias and not after:find("^%s*[%.:%[%({\"']") then
        aliases[alias] = true
        return true
      end
      return after:find(WORDING) ~= nil
    end)
  end
  local bare = scan.mask(src, { strings = true })
  for alias in pairs(aliases) do
    check(bare, "%f[%w_]" .. alias .. "%f[^%w_]", function(before, after)
      local bound = before:find("%f[%w_]local%s+$") ~= nil and after:find("^%s*=%s*require%f[^%w_]") ~= nil
      return bound or after:find(WORDING) ~= nil
    end)
  end
  return found
end

---The uses of lookout.core.notice that shipped file `rel`, holding `src`, may not make: none is barred to
---its owner, all but the wording to placements, and every require to any other file.
---@param rel string
---@param src string
---@return string[]
local function notice_offences(rel, src)
  if rel == OWNER then
    return {}
  elseif rel == PLACEMENTS then
    return beyond_wording(src)
  end
  return notice_requires(src)
end

---Each reference to the notify module's `background` in `src`'s code: `<alias>.background` or
---`<alias>["background"]` for every local bound to require("lookout.shell.notify"), and
---`require("lookout.shell.notify").background`.
---@param src string
---@return string[]
local function background_bindings(src)
  local code = scan.mask(src)
  local patterns = {}
  for _, req in ipairs(scan.require_patterns("lookout.shell.notify")) do
    patterns[#patterns + 1] = req .. "%s*%)?%s*%.%s*background%f[^%w_]"
    for alias in code:gmatch("local%s+([%a_][%w_]*)%s*=%s*" .. req) do
      patterns[#patterns + 1] = "%f[%w_]" .. alias .. "%s*%.%s*background%f[^%w_]"
      patterns[#patterns + 1] = "%f[%w_]" .. alias .. "%s*%[%s*[\"']background[\"']%s*%]"
    end
  end
  return scan.find_all(code, patterns)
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
  local built = fixtures.answer_of(function(cb)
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
  return fixtures.answer_of(function(cb)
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
      first = results.error_of(refresh(session, "focus"), "the first refresh", "fetch_failed")
      results.error_of(refresh(session, "focus"), "the second refresh", "fetch_failed")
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
      eq(limited, results.error_of(refresh(session, "focus"), "the automatic refresh", "rate_limited"))
      queries = gh.count(INDEX_OP)
      eq(limited, results.error_of(refresh(session, "manual"), "the first manual refresh", "rate_limited"))
      eq(limited, results.error_of(refresh(session, "manual"), "the second manual refresh", "rate_limited"))
      truthy(refresh(session, "focus").ok, "an automatic refresh while gated answers the state")
    end)
    local line = result.describe(limited)
    eq({ line, line, line }, msgs, "the automatic refresh's notice, then each manual refresh's line")
    eq(queries, gh.count(INDEX_OP), "no index query while gated")
  end)
end)

describe("row: orchestrator/session.lua, changed heads", function()
  it("automatic refreshes failing at the index, then at a changed head, show one line in all; a manual one its line every time", function()
    fresh_lookout()
    local session = open_session()
    serve_failing_index()
    local want = {} -- each line from its own failure: git's two stderr lines come in either order
    local msgs = shown(function()
      local first = results.error_of(refresh(session, "focus"), "the automatic refresh", "fetch_failed")
      eq("github", first.from)
      want[1] = result.describe(first)
      local pr = {
        number = 1, title = "Gone", state = "OPEN", author = "alice", viewer_did_author = false, is_draft = false,
        head = absent(1), head_ref = "gone", base = absent(2), base_ref = "main", updated_at = T0, files = {},
      }
      gh.scenario({ responses = { [INDEX_OP] = { stdout = rw.index_page({ rw.index_node(pr) }), repeats = true } } })
      for _, reason in ipairs({ "focus", "manual", "manual" }) do
        local failed = results.error_of(refresh(session, reason), "a refresh whose changed head origin lacks", "fetch_failed")
        eq("remote", failed.from)
        want[#want + 1] = reason == "manual" and result.describe(failed) or nil
      end
    end)
    eq(want, msgs)
  end)
end)

describe("row: orchestrator/object_store.lua", function()
  it("a prune failing twice shows one line; a failed sync_heads and an object_missing none: their askers show them", function()
    fresh_lookout()
    local session, _, r = open_session()
    local objects = session:objects()
    local need = require("lookout.core.object_need")
    local ref = require("support.refs").of(SLUG).pr(9)
    r:query({ "update-ref", ref, "HEAD" })
    local lock = ("%s/.git/%s.lock"):format(r.dir, ref)
    vim.fn.writefile({}, lock)
    local failed
    local msgs = shown(function()
      local miss = results.error_of(fixtures.answer_of(function(cb)
        objects:reads(need.oids({ absent(1) }).value).show(absent(1), "README.md", cb)
      end, "a read origin cannot serve"), "the read", "object_missing")
      eq(absent(1), miss.sha)
      for n = 1, 2 do
        local sync = results.error_of(fixtures.answer_of(function(cb)
          objects:sync_heads({ { pr = n, head = absent(n) } }, cb)
        end, "sync_heads of a head origin lacks"), "sync_heads", "fetch_failed")
        eq("remote", sync.from)
      end
      for _ = 1, 2 do
        local pruned = results.error_of(fixtures.answer_of(function(cb)
          objects:prune({ prs = {}, total_open = 0, shown = 0 }, cb)
        end, "prune of a locked ref"), "prune", "local_failed")
        failed = failed or pruned
      end
    end)
    eq({ result.describe(failed) }, msgs)
    eq({}, world.notifications(), "no line outside the watched calls")
    vim.fn.delete(lock)
    r:query({ "update-ref", "-d", ref })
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
    local reviewed = require("lookout.orchestrator.reviewed").new(session:objects(), vim.tbl_extend("error", local_ports(ports), { repo = session:facts().github.repo }))
    local first
    local msgs = shown(function()
      for n = 1, 2 do
        local failed = results.error_of(fixtures.answer_of(function(cb)
          reviewed:record(n, absent(n), nil, cb)
        end, "record of a head the repository lacks"), "record", "local_failed")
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
    local checkouts = require("lookout.orchestrator.checkouts").new(session, vim.tbl_extend("error", local_ports(ports), {
      turns = ports.shared.checkouts,
      log = ports.log,
      unsaved_under = require("lookout.shell.buffers").unsaved_under,
    }))
    local created = fixtures.answer_of(function(cb)
      checkouts:create(1, r:rev("HEAD"), cb)
    end, "checkouts:create(1)")
    truthy(created.ok, "checkouts:create: " .. vim.inspect(created.error))
    r:query({ "worktree", "lock", "--reason", "matrix: git refuses to remove it", created.value.root })
    local state = refresh(session, "manual")
    truthy(state.ok and state.value.kind == "fresh", "precondition: a fresh index without PR #1: " .. vim.inspect(state))

    local first
    local msgs = shown(function()
      for _ = 1, 2 do
        local failed = results.error_of(fixtures.answer_of(function(cb)
          checkouts:cleanup_closed({}, cb)
        end, "checkouts:cleanup_closed"), "cleanup_closed", "worktree_failed")
        first = first or failed
      end
      results.error_of(fixtures.answer_of(function(cb)
        checkouts:release(1, cb)
      end, "checkouts:release(1)"), "release", "worktree_failed")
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
  driver.fire("FocusGained")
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
  driver.fire("BufEnter", vim.api.nvim_get_current_buf())
  driver.fire("FocusGained")
  driver.review("refresh")
  local off = await(function()
    local s = session:index_state()
    return s.kind == "off" and s
  end, 2 * world.WAIT_MS, "the Session switched off")
  driver.settle(QUIET_MS)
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
      driver.review("refresh")
      await_lines(msgs, 2, "the first :Review refresh's line")
      driver.review("refresh")
      await_lines(msgs, 3, "the second :Review refresh's line")
      driver.fire("FocusGained")
      driver.settle(SETTLE_MS)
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
      driver.review("999")
      await_lines(msgs, 2, "the first :Review 999's line")
      driver.review("999")
      await_lines(msgs, 3, "the second :Review 999's line")
      driver.settle(SETTLE_MS)
    end)
    eq({ line, line, line }, msgs, "the noticed kind, then each :Review 999's line")
  end)

  it("a default branch no remote HEAD names (a remote added by hand) is guessed as main, said in one line and one log note in all, whatever the refreshes", function()
    gh.scenario({ responses = { [INDEX_OP] = { stdout = EMPTY_INDEX, repeats = true } } })
    local r = github_repo()
    r:git({ "remote", "set-head", "origin", "--delete" })
    local seen = count_refreshes()
    local session, notes
    local msgs = shown(function()
      session = set_up_in(r)
      focus(seen)
      focus(seen)
      local _, ports = require("lookout").health_deps().session_for(r.dir)
      notes = vim.tbl_map(function(n)
        return n.line
      end, assert(ports).log.notes())
      driver.settle(SETTLE_MS)
    end)
    eq("main", session:facts().default_branch)
    eq(1, #msgs, vim.inspect(msgs))
    truthy(msgs[1]:find("no remote HEAD names it, so lookout takes main", 1, true), msgs[1])
    eq(msgs, notes, "the log says the same")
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
    driver.review(tostring(rw.PR))
    await(function()
      return rw.panel() ~= nil and rw.file(rw.panel_lines(), "src/auth.lua") ~= nil
    end, 4 * world.WAIT_MS, "#142's review panel")
    driver.review("worktree")
    local wt = await(function()
      return rw.panel() ~= nil and vim.endswith(rw.panel_lines()[2] or "", "checked out · private") and private_checkout()
    end, 4 * world.WAIT_MS, "#142's review in its private checkout")
    driver.review("close")
    await(function()
      return rw.panel() == nil
    end, 2 * world.WAIT_MS, "the review tab closed")
    w.repo:query({ "worktree", "lock", "--reason", "matrix: git refuses to remove it", wt.path })
    world.settle_processes(nil, 4 * world.WAIT_MS) -- a refresh still running would answer the case's own: #142 open
    local pr = w:pr()
    pr.state, pr.closed_by, pr.updated_at = "CLOSED", "alice", pr.updated_at + 60
    w:serve()

    local msgs = shown(function(msgs)
      for _ = 1, 2 do
        local before = seen.n
        driver.review("refresh")
        await(function()
          return seen.n > before
        end, 2 * world.WAIT_MS, "the outcome of :Review refresh")
        await_lines(msgs, 1, "the cleanup's line")
      end
      focus(seen)
      driver.settle(SETTLE_MS)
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
  it(":Review since <a commit no repository holds>, twice: the catch-up's log read fails, and each run shows the object_missing in one line", function()
    review_world()
    world.git_log()
    local gone = absent(42)
    local msgs = shown(function(msgs)
      driver.review("since", gone)
      await_lines(msgs, 1, "the first catch-up's object_missing")
      local fetches = #world.git_calls("fetch")
      truthy(fetches > 0, "the first catch-up refetched " .. gone)
      driver.review("since", gone)
      await_lines(msgs, 2, "the second catch-up's object_missing")
      truthy(#world.git_calls("fetch") > fetches, "the second catch-up refetched it again")
      driver.settle(SETTLE_MS)
    end)
    local line = result.describe({ kind = "object_missing", sha = gone })
    eq({ line, line }, vim.tbl_map(results.uncaused, msgs), "one line per run, from the review alone (FR-074)")
    eq(1, #vim.api.nvim_list_tabpages(), "no catch-up tab opened")
  end)

  it("<leader>rb shows its fetch_failed line on every press while GitHub fails the commit→PR lookup, after the kind was noticed", function()
    local w = review_world(nil, { responses = FAILING_COMMIT_PRS })
    local notify = require(MODULE) -- the instance setup bound
    local noticed = LOUD[3] -- fetch_failed, github, pr list, HTTP 502
    vim.cmd.edit(vim.fn.fnameescape(w:path("src/auth.lua")))
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    local msgs = shown(function(msgs)
      notify.background(noticed)
      for n = 2, 3 do
        driver.press("<leader>rb")
        await_lines(msgs, n, "blame press " .. (n - 1) .. "'s line")
      end
      driver.settle(SETTLE_MS)
    end)
    eq(result.describe(noticed), msgs[1])
    eq(3, #msgs, vim.inspect(msgs))
    each_action_shows(msgs, 2, 3, { "lookout: fetching ", " from GitHub failed", "HTTP 502" })
    eq(2, gh.count(rw.OPS.commit_prs), "each press asked GitHub: a failed lookup is never cached")
  end)

  it(":Review since <rev> shows its fetch_failed line every time while GitHub fails the commit→PR lookup, after the kind was noticed", function()
    local w = review_world(nil, { responses = FAILING_COMMIT_PRS })
    local notify = require(MODULE)
    local noticed = LOUD[3] -- fetch_failed, github, pr list, HTTP 502
    local msgs = shown(function(msgs)
      notify.background(noticed)
      for n = 2, 3 do
        driver.review("since", w.initial)
        await_lines(msgs, n, ":Review since " .. (n - 1) .. "'s line")
      end
      driver.settle(SETTLE_MS)
    end)
    eq(result.describe(noticed), msgs[1])
    eq(3, #msgs, vim.inspect(msgs))
    each_action_shows(msgs, 2, 3, { "lookout: fetching ", " from GitHub failed", "HTTP 502" })
    eq(1, #vim.api.nvim_list_tabpages(), "no catch-up tab opened")
  end)

  it(":Review done shows its local_failed line every time while the last-look point cannot move, after the kind was noticed", function()
    local w = review_world()
    driver.review("since", w.initial)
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
        driver.review("done")
        await_lines(msgs, n, ":Review done " .. (n - 1) .. "'s line")
      end
      driver.settle(SETTLE_MS)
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
    driver.review(tostring(rw.PR))
    await(function()
      return rw.panel() ~= nil and rw.find(rw.panel_lines(), "should this be httpOnly%?$") ~= nil
    end, 4 * world.WAIT_MS, "#142's review panel with its open thread")
    rw.focus_panel("should this be httpOnly%?$")
    driver.press("<CR>")
    local reply = await(function()
      return cw.conversation("should this be httpOnly?") ~= nil and cw.editing()
    end, 2 * world.WAIT_MS, "the thread view")
    driver.press("<Esc>ggcGplease reconsider<Esc>")
    local notify = require(MODULE)
    local noticed = { kind = "reply_refused", action = "resolve", reason = "no permission" }
    local msgs = shown(function(msgs)
      notify.background(noticed)
      for n = 2, 3 do
        driver.press("<C-s>")
        await_lines(msgs, n, "<C-s> " .. (n - 1) .. "'s refusal")
      end
      for n = 4, 5 do
        driver.press("<C-r>")
        await_lines(msgs, n, "<C-r> " .. (n - 3) .. "'s refusal")
      end
      driver.settle(SETTLE_MS)
    end)
    eq(result.describe(noticed), msgs[1])
    eq(5, #msgs, vim.inspect(msgs))
    each_action_shows(msgs, 2, 3, { "lookout: GitHub refused the reply", cw.REASONS.locked })
    each_action_shows(msgs, 4, 5, { "lookout: GitHub refused to resolve the thread", cw.REASONS.forbidden })
    eq({ "please reconsider" }, rw.buf_lines(reply), "the refused text stays in the reply area")
    eq(2, #cw.calls(cw.OPS.reply), "each <C-s> sent the reply")
    eq(2, #cw.calls(cw.OPS.resolve), "each <C-r> sent the resolve")
  end)

end)

describe("row: orchestrator/placements (through setup)", function()
  it("an item drift from a commit no repository holds, read by two R presses, shows one outdated line for its draft and note each time, and no other line of the miss", function()
    local w = cw.new()
    cw.serve(w, {})
    review_world(w, false)
    world.git_log()
    driver.review(tostring(rw.PR))
    await(function()
      return rw.panel() ~= nil and rw.file(rw.panel_lines(), "src/auth.lua") ~= nil
    end, 4 * world.WAIT_MS, "#142's review panel listing src/auth.lua")
    rw.focus_file("src/auth.lua")
    driver.press("<CR>")
    local pane = await(function()
      local win, buf = rw.pane()
      return buf and vim.endswith(vim.api.nvim_buf_get_name(buf), "/src/auth.lua") and win
    end, 2 * world.WAIT_MS, "the pane to show src/auth.lua")
    rw.focus(pane, 32)
    driver.press("c")
    await(function()
      return rw.in_float() and cw.editing() ~= nil
    end, 2 * world.WAIT_MS, "the composer on src/auth.lua:32")
    local body = "written at a head that vanished"
    driver.press("<Esc>ggcG" .. body .. "<Esc>")
    vim.api.nvim_cmd({ cmd = "write" }, {})
    vim.api.nvim_cmd({ cmd = "close" }, {})
    local drafted = await(function()
      return cw.draft(w, body)
    end, 2 * world.WAIT_MS, "the draft stored")
    eq(w:pr().head, drafted.commit, "precondition: the composer drafts at #142's pushed head")

    -- The draft now names a commit neither the repository nor origin holds (a head a force-push dropped
    -- and gc pruned). Only its commit changes: its rev stays, so the reload reads no lost edit. A note on
    -- the same file, written at that commit, is stored beside it.
    local gone = absent(43)
    local file = cw.review_file(w)
    local doc = assert(cw.document(file, { raw = true }))
    local _, item = cw.live_item(doc, "drafts", function(d)
      return d.body == body
    end)
    eq(drafted.commit, item.value.commit, "precondition: the stored draft's commit")
    item.value.commit = gone
    doc.notes.n1 = {
      rev = "seed-n1",
      at = item.at,
      deleted = false,
      value = {
        id = "n1",
        kind = "lines",
        path = "src/auth.lua",
        rev = { kind = "commit", sha = gone },
        range = { first = 40, last = 40 },
        snapshot = { "gone" },
        body = "noted there too",
      },
    }
    local fd = assert(io.open(file, "wb"))
    fd:write(vim.json.encode(doc))
    fd:close()

    ---The git fetches that asked for `gone` by name: each is an item drift read's refetch.
    local function refetches()
      return #vim.tbl_filter(function(c)
        return vim.iter(c.argv):any(function(a)
          return a:find(gone, 1, true) ~= nil
        end)
      end, world.git_calls("fetch"))
    end
    ---The reads of a file at `gone` the shim logged: each is one item drift read's first try.
    local function reads()
      return #vim.tbl_filter(function(c)
        return vim.iter(c.argv):any(function(a)
          return vim.startswith(a, gone .. ":")
        end)
      end, world.git_calls("show"))
    end
    eq(0, refetches(), "precondition: nothing asked for " .. gone .. " yet")

    -- The panel and the pane's signs both place the two items on each R, from the tab's one Placements, so
    -- the item drift is read once. The reads are counted as well as the fetches: the ObjectStore joins a
    -- refetch to one of the same commit in flight, which would hide a second read.
    rw.focus_panel("^#142")
    local msgs = shown(function(msgs)
      driver.press("R")
      await_lines(msgs, 1, "the first R's outdated line")
      driver.settle(SETTLE_MS)
      eq(1, refetches(), "the first R refetched " .. gone .. " once")
      eq(1, reads(), "the first R: one read of " .. gone .. " for the panel and the signs")
      driver.press("R")
      await_lines(msgs, 2, "the second R's outdated line")
      driver.settle(SETTLE_MS)
      eq(2, refetches(), "the second R refetched " .. gone .. " once more")
      eq(2, reads(), "the second R: one more read of " .. gone)
    end)
    local outdated = ("lookout: 1 draft and 1 note on src/auth.lua written at %s are outdated, as how that file changed since could not be read (%s); R reads it again"):format(
      gone:sub(1, 7),
      result.reason({ kind = "object_missing", sha = gone, pr = rw.PR })
    )
    eq({ outdated, outdated }, vim.tbl_map(results.uncaused, msgs), "one line per R")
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

  it("recognises each use of lookout.core.notice beyond unreadable_items in placements, and any require of it in a third file", function()
    local bound = 'local notice = require("lookout.core.notice")\n'
    for _, src in ipairs({
      bound .. "deps.notify(notice.unreadable_items(w), WARN)",
      bound .. 'local s = "notice.decide" -- notice.key(e)\nreturn notice.unreadable_items',
      "local n = require 'lookout.core.notice'\nn.unreadable_items(w)",
      'local words = require("lookout.core.notice").unreadable_items',
    }) do
      eq({}, notice_offences(PLACEMENTS, src), "false alarm: " .. src)
      eq(1, #notice_offences("lua/lookout/orchestrator/comments.lua", src), "a third file passed: " .. src)
    end
    for _, src in ipairs({
      bound .. "notice.decide(seen, k)",
      bound .. "notice.key(e)",
      bound .. "notice.family(op)",
      bound .. "notice.empty()",
      bound .. 'notice["decide"](seen, k)',
      bound .. "notice.unreadable_items_of(w)",
      bound .. "local n = notice",
      bound .. "hand_on(notice)",
      'local decide = require("lookout.core.notice").decide',
      "local key = require([[lookout.core.notice]]).key",
      'local key = require("lookout.core.notice")["key"]',
      'require("lookout.core.notice").decide(seen, k)',
      'local a, notice = 1, require("lookout.core.notice")',
      'return { notice = require("lookout.core.notice") }',
    }) do
      eq(1, #notice_offences(PLACEMENTS, src), "missed: " .. src)
    end
  end)

  it("lookout.core.notice is required only by " .. OWNER .. ", and by " .. PLACEMENTS .. " for unreadable_items alone", function()
    local files = scan.shipped_lua()
    for _, rel in ipairs({ OWNER, PLACEMENTS }) do
      truthy(vim.tbl_contains(files, rel), "the scan did not find " .. rel)
      truthy(#notice_requires(scan.read(rel)) > 0, rel .. " no longer requires lookout.core.notice")
    end
    local offenders = {}
    for _, rel in ipairs(files) do
      for _, hit in ipairs(notice_offences(rel, scan.read(rel))) do
        offenders[#offenders + 1] = rel .. " " .. hit
      end
    end
    eq({}, offenders)
  end)

  it("FR-021: no shipped file words the drafts-only or notes-only outdated line the combined one replaced", function()
    local offenders = {}
    for _, rel in ipairs(scan.shipped_lua()) do
      local src = scan.read(rel)
      for _, old in ipairs({ "lookout: drafts on ", "lookout: notes on " }) do
        if src:find(old, 1, true) then
          offenders[#offenders + 1] = rel .. ": " .. old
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
    for _, rel in ipairs(scan.shipped_lua()) do
      if not allowed[rel] then
        for _, hit in ipairs(background_bindings(scan.read(rel))) do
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
    for _, rel in ipairs(scan.shipped_lua()) do
      if vim.startswith(rel, "lua/lookout/types/") then
        for _, f in ipairs(background_fields(scan.read(rel))) do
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
