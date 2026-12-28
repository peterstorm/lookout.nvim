-- Comments (AD-1, AD-5, AD-6, AD-20, AD-24; LC-1; FR-039, FR-050 to FR-058, FR-102, FR-105, FR-107): drafts,
-- threads, refused replies, local notes and the submission. Driven through Comments.new over in-memory
-- collaborators: a fake ObjectStore whose reads answer from tables, a fake CommentsGhPort that keeps
-- GitHub's threads and reviews, recording views, and the real ReviewState over an in-memory StorePort
-- whose claims and settles are core/review_doc's on one shared file, so two sessions (two Comments, each
-- with its own tab) race over one review exactly as two Neovims do. Every fake answers synchronously
-- unless a test holds it, so each call has finished by the time it returns. Where drafts and notes stand is
-- the handle's Placements' to say: a fake that answers what a test sets, or, where the reads are counted
-- (AS-015, AS-016), the real one over the same ObjectStore.

local Comments = require("lookout.orchestrator.comments")
local placements = require("lookout.orchestrator.placements")

local config = require("lookout.core.config")
local repo = require("lookout.core.repo")
local result = require("lookout.core.result")
local review_doc = require("lookout.core.review_doc")
local review_state = require("lookout.orchestrator.review_state")
local store_merge = require("lookout.core.store_merge")
local submit_core = require("lookout.core.submit")
local target_core = require("lookout.core.target")
local text = require("lookout.core.text")

local results = require("support.results")
local ok, err, sha = results.ok, results.err, results.sha

local BASE, MB, OLD, HEAD, COMMIT, GONE = sha(0xb), sha(0xa), sha(0xc), sha(0xd), sha(0xe), sha(0x99)
local NOW = 1700000000
local PR = 142
local PATH = "src/a.lua"
local CONFIG = config.parse({}).value
local WINDOW = math.ceil(CONFIG.timeouts.submit_ms / 1000) + 30 -- settle_until - started_at (AD-5)

---The file at the older head (and the merge base): ten lines.
local OLD_LINES = { "l1", "l2", "l3", "l4", "l5", "l6", "l7", "l8", "l9", "l10" }
---The file at the PR's head: two lines added on top (old 3 is head 5) and old 7 rewritten (head 9).
local HEAD_LINES = { "new1", "new2", "l1", "l2", "l3", "l4", "l5", "l6", "l7 changed", "l8", "l9", "l10" }
---The PR's -U3 diff from the merge base: head lines 1-4 and 7-11 are placeable, 5, 6 and 12 are not.
local DIFF = {
  {
    path = PATH,
    status = "M",
    binary = false,
    hunks = {
      { old_start = 1, old_count = 2, new_start = 1, new_count = 4, old_lines = {}, new_lines = {} },
      { old_start = 5, old_count = 5, new_start = 7, new_count = 5, old_lines = {}, new_lines = {} },
    },
  },
}

local OPEN = { kind = "open" }
local MERGED = { kind = "merged", merged_by = { kind = "user", login = "bob" }, merged_at = NOW - 3600 }

---@param overrides table?
---@return lookout.PrCore
local function core(overrides)
  return vim.tbl_extend("force", {
    number = PR,
    id = "PR_142",
    title = "Refactor auth",
    body = "",
    author = { kind = "user", login = "alice" },
    url = "https://github.com/o/r/pull/142",
    is_draft = false,
    base_ref = "main",
    base_oid = BASE,
    head_ref = "feature/auth",
    head_oid = HEAD,
    viewer_is_author = false,
    checks = "passing",
    updated_at = NOW - 60,
  }, overrides or {})
end

local function pr_target(state, overrides, mode)
  return target_core.of_detail({ core = core(overrides), state = state or OPEN }, mode)
end

local COMMIT_TARGET = { kind = "commit", sha = COMMIT, parent = OLD, subject = "Trim", message = "Trim", author = "alice" }
local BRANCH_TARGET = {
  kind = "branch",
  head = { kind = "branch", name = "feat", oid = HEAD },
  base_branch = "main",
  merge_base = MB,
  root = "/r",
}
local SINCE_TARGET = { kind = "since_last_look", branch = "main", from = OLD, to = HEAD, groups = {} }

---@return lookout.Thread
local function thread(id, line, resolved, login, body)
  return {
    id = id,
    path = PATH,
    anchor = { kind = "lines", side = "RIGHT", range = { first = line, last = line } },
    resolved = resolved,
    comments = {
      {
        id = id .. "_c1",
        database_id = 1,
        author = { kind = "user", login = login },
        body = body,
        created_at = NOW - 100,
        url = "https://github.com/o/r/pull/142#discussion_r1",
      },
    },
  }
end

local function threads()
  return { thread("PRRT_open", 4, false, "alice", "why this?"), thread("PRRT_done", 9, true, "bob", "fine") }
end

---A one-line draft on the RIGHT side of PATH, its snapshot taken from the file at `commit`.
---@return lookout.LineDraftOne
local function line_draft(id, line, body, commit)
  commit = commit or HEAD
  local lines = commit == HEAD and HEAD_LINES or OLD_LINES
  return { kind = "line", id = id, path = PATH, side = "RIGHT", commit = commit, line = line, snapshot = { lines[line] or "?" }, body = body }
end

-- Fakes --------------------------------------------------------------------------------------------------

---Holds a fake's answer while `holding[name]` is set.
local function gate()
  local g = { holding = {}, held = {} }
  function g.run(name, answer, meta)
    if g.holding[name] then
      g.held[#g.held + 1] = { name = name, answer = answer, meta = meta or {} }
    else
      answer()
    end
  end
  ---Answers the held calls `pick` selects (default: all of `name`, or every one), in order.
  function g.release(name, pick)
    local keep, go = {}, {}
    for _, h in ipairs(g.held) do
      if (name == nil or h.name == name) and (pick == nil or pick(h)) then
        go[#go + 1] = h
      else
        keep[#keep + 1] = h
      end
    end
    if pick == nil then
      if name then
        g.holding[name] = nil
      else
        g.holding = {}
      end
    end
    g.held = keep
    for _, h in ipairs(go) do
      h.answer()
    end
  end
  ---Answers the oldest held call; nil when none is held.
  function g.release_one()
    local h = table.remove(g.held, 1)
    if h then
      h.answer()
    end
    return h
  end
  return g
end

local function fake_objects()
  local o = require("orchestrator.support.object_store").new()
  o.files = {
    [OLD] = { [PATH] = OLD_LINES },
    [MB] = { [PATH] = OLD_LINES },
    [HEAD] = { [PATH] = HEAD_LINES },
    [COMMIT] = { [PATH] = OLD_LINES },
  }
  o.bases = { [BASE .. "|" .. HEAD] = MB, [BASE .. "|" .. OLD] = MB }
  o.diffs = { [MB .. "|" .. HEAD] = DIFF }
  o.changes = { [MB .. "|" .. HEAD] = { { path = PATH, status = "M" } } } -- git's changed files, base to head
  o.answers = {
    show = function(rev, path)
      local lines = o.files[rev] and o.files[rev][path]
      return lines and ok(vim.deepcopy(lines)) or err({ kind = "local_failed", op = "show", detail = rev .. ":" .. path })
    end,
    merge_base = function(a, b)
      local m = o.bases[a .. "|" .. b]
      return m and ok(m) or err({ kind = "local_failed", op = "merge_base", detail = a .. " " .. b })
    end,
    diff = function(base, head)
      return ok(vim.deepcopy(o.diffs[base .. "|" .. (head or "worktree")] or {}))
    end,
    diff_files = function(base, head)
      local changes = o.changes[base .. "|" .. head]
      return changes and ok(vim.deepcopy(changes)) or err({ kind = "local_failed", op = "diff_files", detail = base .. " " .. head })
    end,
  }
  return o
end
---One review file per key, shared by every session: saves merge as shell/store does, claims and settles
---run core/review_doc on the file.
local function fake_store(s)
  local st = { files = {} }
  local function stamp()
    s.revs = s.revs + 1
    return { now = s.now, rev_ids = { "r" .. s.revs } }
  end
  local function file(key)
    return st.files[repo.key_string(key)] or review_doc.empty(key)
  end
  function st.load(key, cb)
    cb(ok({ loaded = { kind = "writable", doc = file(key) }, lost = {} }))
  end
  function st.save(key, base, mine, cb)
    local merged = store_merge.merge(base, mine, file(key), s.now)
    st.files[repo.key_string(key)] = merged.doc
    s.g.run("save", function()
      cb(ok({ doc = merged.doc, conflicts = merged.conflicts, lost = {} }))
    end)
  end
  function st.claim_submission(key, c, cb)
    local outcome = review_doc.claim(file(key), c, stamp())
    st.files[repo.key_string(key)] = outcome.doc
    s.g.run("claim", function()
      cb(ok(outcome))
    end)
  end
  function st.settle_submission(key, x, cb)
    local doc = review_doc.settle(file(key), x, stamp())
    st.files[repo.key_string(key)] = doc
    s.g.run("settle", function()
      cb(ok({ doc = doc }))
    end)
  end
  ---Writes `changes` into the file directly, as another session's save would.
  function st.seed(key, changes)
    local rev_ids = {}
    for i = 1, #changes do
      s.revs = s.revs + 1
      rev_ids[i] = "r" .. s.revs
    end
    st.files[repo.key_string(key)] = review_doc.apply(file(key), changes, { now = s.now, rev_ids = rev_ids })
  end
  function st.claim(key, c)
    st.files[repo.key_string(key)] = review_doc.claim(file(key), c, stamp()).doc
  end
  function st.live(key, section)
    local out = {}
    local items = file(key)[section]
    local ids = vim.tbl_keys(items)
    table.sort(ids)
    for _, id in ipairs(ids) do
      if not items[id].deleted then
        out[#out + 1] = items[id].value
      end
    end
    return out
  end
  return st
end

---Why the outcome of a "lost" or "lands" submit is not known, as shell/gh says it of a timeout.
local NO_ANSWER = "timed out after 60000 ms"

local STATE_OF = { COMMENT = "COMMENTED", APPROVE = "APPROVED", REQUEST_CHANGES = "CHANGES_REQUESTED" }

---GitHub: its threads, its reviews (a review lands when a submit answers posted or lands), and every call.
local function fake_gh(s)
  local gh = { calls = {}, list = threads(), unread_threads = 0, reviews = {}, unread = {}, login = "dave", refuse = {}, submits = {} }
  local function log(op, args)
    gh.calls[#gh.calls + 1] = vim.tbl_extend("force", { op = op }, args or {})
  end
  ---The calls after the first `from`, but the reads: of the threads, which every tab attached, every R and every
  ---posted review makes, and of the login, which every send makes (gh.count).
  function gh.ops(from)
    local out = {}
    for i = (from or 0) + 1, #gh.calls do
      if gh.calls[i].op ~= "threads" and gh.calls[i].op ~= "viewer" then
        out[#out + 1] = gh.calls[i].op
      end
    end
    return out
  end
  ---The latest submit call.
  function gh.sent()
    return vim.iter(gh.calls):rev():find(function(c)
      return c.op == "submit"
    end)
  end
  function gh.count(op)
    return #vim.tbl_filter(function(c)
      return c.op == op
    end, gh.calls)
  end
  function gh.viewer(cb)
    log("viewer")
    s.g.run("viewer", function()
      cb(ok(gh.login))
    end)
  end
  function gh.threads(n, cb)
    log("threads", { n = n })
    -- GitHub's state as the query starts
    local seen = gh.threads_error and err(gh.threads_error) or ok({ threads = vim.deepcopy(gh.list), unread = gh.unread_threads })
    s.g.run("threads", function()
      cb(seen)
    end, { ask = gh.count("threads") })
  end
  function gh.reply(id, body, cb)
    log("reply", { id = id, body = body })
    s.g.run("reply", function()
      if gh.refuse.reply then
        return cb(err({ kind = "reply_refused", action = "reply", reason = gh.refuse.reply }))
      end
      local c = {
        id = "C" .. #gh.calls,
        database_id = #gh.calls,
        author = { kind = "user", login = gh.login },
        body = body,
        created_at = s.now,
        url = "https://github.com/o/r/pull/142#discussion_r9",
      }
      for _, t in ipairs(gh.list) do
        if t.id == id then
          t.comments[#t.comments + 1] = vim.deepcopy(c)
        end
      end
      cb(ok(c))
    end)
  end
  function gh.set_resolved(id, want, cb)
    log(want and "resolve" or "unresolve", { id = id })
    s.g.run("resolve", function()
      if gh.refuse.resolve then
        return cb(err({ kind = "reply_refused", action = want and "resolve" or "unresolve", reason = gh.refuse.resolve }))
      end
      for _, t in ipairs(gh.list) do
        if t.id == id then
          t.resolved = want
        end
      end
      cb(ok(want))
    end)
  end
  function gh.my_reviews(n, login, cb)
    log("my_reviews", { n = n, login = login })
    local seen = vim.deepcopy({ reviews = gh.reviews, unread = gh.unread }) -- GitHub's state as the query starts
    s.g.run("my_reviews", function()
      cb(ok(seen))
    end)
  end
  function gh.submit_review(plan, cb)
    log("submit", { plan = plan, records = s.store.live({ kind = "pr", n = plan.pr }, "submissions") })
    s.g.run("submit", function()
      local outcome = table.remove(gh.submits, 1) or (gh.decide and gh.decide()) or "posted"
      if type(outcome) == "table" then -- an error gh answered before or without GitHub's answer
        return cb(err(outcome))
      end
      if outcome == "posted" or outcome == "lands" then
        gh.reviews[#gh.reviews + 1] = {
          id = "PRR_" .. (#gh.reviews + 1),
          author = { kind = "user", login = plan.login },
          commit = plan.commit,
          state = STATE_OF[plan.event.event],
          body = plan.body_final,
          inline_count = #plan.inline,
          comments = vim.tbl_map(function(t)
            return { path = t.path, body = t.body, edited = false }
          end, plan.inline),
          submitted_at = s.now,
          plan = plan,
        }
      end
      if outcome == "posted" then
        return cb(ok(gh.reviews[#gh.reviews]))
      elseif outcome == "rejected" then
        local first = plan.inline[1]
        return cb(err({
          kind = "submit_rejected",
          per_thread = first and { { draft_id = first.draft_id, reason = "line must be part of the diff" } } or {},
          reason = "Unprocessable",
        }))
      end
      cb(err({ kind = "submit_unknown", pr = plan.pr, cause = NO_ANSWER }))
    end, { called_at = s.now })
  end
  return gh
end

---The world one or more sessions share: the clock, the repository, the review files and GitHub.
local function shared()
  local s = { g = gate(), now = NOW, revs = 0, tabs = 0, sessions = 0 }
  s.objects = fake_objects()
  s.store = fake_store(s)
  s.gh = fake_gh(s)
  return s
end

---The events the latest drawing of `tab`'s thread view holds.
---@param shown { tab: integer, on: lookout.ThreadViewEvents }[]
---@param tab integer
---@return lookout.ThreadViewEvents
local function last_on(shown, tab)
  return vim.iter(shown):rev():find(function(s)
    return s.tab == tab
  end).on
end

---One Neovim: its Comments and recording views. `on_notify`, when a test sets it, runs as each message shows.
local function session(s)
  s.sessions = s.sessions + 1
  local me = s.sessions
  local n = { s = s, notified = {}, logged = {}, hovers = 0, work = 0, ids = 0, composers = {}, shown = {}, viewing = {}, peeks = {}, submits = {}, signs = {} }
  n.view = {
    composer = {
      open = function(model, at, on)
        n.composers[#n.composers + 1] = { model = model, at = at, on = on }
      end,
    },
    -- One view per tab, as shell/thread_view keeps it: `n.viewing` is the thread each tab's view shows (a test
    -- closes it by clearing that), and an update of any other thread draws nothing. `n.shown` is every drawing.
    thread = {
      show = function(tab, model, on)
        n.viewing[tab] = model.thread.id
        n.shown[#n.shown + 1] = { tab = tab, model = model, on = on }
      end,
      update = function(tab, model)
        if n.viewing[tab] == model.thread.id then
          n.shown[#n.shown + 1] = { tab = tab, model = model, on = last_on(n.shown, tab) }
        end
      end,
      peek = function(list, at)
        n.peeks[#n.peeks + 1] = { threads = list, at = at }
      end,
    },
    submit = {
      open = function(tab, model, on)
        n.submits[#n.submits + 1] = { tab = tab, model = model, on = on }
      end,
      close = function() end,
    },
    signs = {
      set = function(tab, path, signs)
        n.signs[tab] = n.signs[tab] or {}
        n.signs[tab][path] = signs
      end,
    },
  }
  n.c = Comments.new(s.objects, {
    gh = s.gh,
    view = n.view,
    hover = function()
      n.hovers = n.hovers + 1
    end,
    new_id = function()
      n.ids = n.ids + 1
      return ("s%d-%d"):format(me, n.ids)
    end,
    notify = function(msg)
      n.notified[#n.notified + 1] = msg
      if n.on_notify then
        n.on_notify()
      end
    end,
    log = function(line)
      n.logged[#n.logged + 1] = line
    end,
    now = function()
      return s.now
    end,
    config = CONFIG,
  })
  return n
end

---A tab's Placements: `placed` answers the document's items where `at` says, by item id, else on their own
---lines (held under the gate's "placed"). `at` is read at the ask, the document at the answer. `review_only`
---records calls of the methods that are Review's to call.
---@param g table  the gate
---@param state lookout.ReviewState
---@param at table<string, lookout.Relocation>?
local function fake_placements(g, state, at)
  local p = { at = at or {}, asks = 0, review_only = {} }
  local function placed(section, name, set)
    local ids, out = vim.tbl_keys(section), {}
    table.sort(ids)
    for _, id in ipairs(ids) do
      local item = section[id].value
      if not section[id].deleted then
        local range = item.range or { first = item.line, last = item.line }
        out[#out + 1] = item.kind == "file" and { kind = "file", [name] = item }
          or { kind = "lines", [name] = item, relocation = set[id] or { kind = "anchored", range = range } }
      end
    end
    return out
  end
  function p:placed(cb)
    p.asks = p.asks + 1
    local set = vim.deepcopy(p.at)
    g.run("placed", function()
      local doc = state:loaded().doc
      cb({ drafts = placed(doc.drafts, "draft", set), notes = placed(doc.notes, "note", set) })
    end, { ask = p.asks })
  end
  for _, name in ipairs({ "loaded", "remember", "forget_unreadable" }) do
    p[name] = function()
      p.review_only[#p.review_only + 1] = name
    end
  end
  return p
end

---@param line integer
---@return lookout.Relocation
local function drifted(line)
  return { kind = "drifted", range = { first = line, last = line } }
end

local CHANGED, UNREADABLE = { kind = "outdated", cause = "changed" }, { kind = "outdated", cause = "unreadable" }

---A review tab of `target` in session `n`: the real ReviewState over the shared store, loaded, then
---handed to Comments as Review's on_open does. Its Placements are fake, answering `opts.at`, or the real
---ones of `opts.span`.
---@param opts { at: table<string, lookout.Relocation>?, span: lookout.PlacementSpan? }?
local function open_tab(n, target, opts)
  opts = opts or {}
  local s = n.s
  s.tabs = s.tabs + 1
  local live = true
  local function token()
    return live
  end
  local state = review_state.new(repo.review_key(target), {
    store = s.store,
    rev_id = function()
      s.revs = s.revs + 1
      return "r" .. s.revs
    end,
    now = function()
      return s.now
    end,
  }, token)
  local loaded
  state:load(function(r)
    loaded = r
  end)
  assert(loaded and loaded.ok, "the state loads")
  local tab = { tab = s.tabs, state = state, items = {} }
  if opts.span then
    tab.placements = placements.new({
      objects = s.objects,
      state = state,
      token = token,
      notify = function(msg)
        n.notified[#n.notified + 1] = msg
      end,
      content_of = function() end,
    })
    tab.placements:loaded(opts.span)
  else
    tab.placements = fake_placements(s.g, state, opts.at)
  end
  tab.h = {
    tab = s.tabs,
    target = target,
    state = state,
    placements = tab.placements,
    current = token,
    note_review_work = function()
      n.work = n.work + 1
    end,
    on_panel_item = function(fn)
      tab.items[#tab.items + 1] = fn
      return function() end
    end,
  }
  function tab.close()
    live = false
    state:close()
  end
  function tab.reload()
    state:reload(function() end)
  end
  n.c:attach(tab.h)
  return tab
end

local PR_KEY = { kind = "pr", n = PR }

local function seed_drafts(s, list)
  s.store.seed(PR_KEY, vim.tbl_map(function(d)
    return { kind = "put_draft", draft = d }
  end, list))
end

---A window showing `lines` in a scratch buffer: where a comment key is pressed.
local function pane(lines)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_win_set_buf(0, buf)
  return vim.api.nvim_get_current_win()
end

local function signs_of(n, tab)
  return (n.signs[tab.tab] or {})[PATH]
end

local function last(list)
  return list[#list]
end

---Runs `fn` with vim.schedule collecting instead of scheduling: the errors the scheduled functions raise.
local function surfaced(fn)
  local real, scheduled = vim.schedule, {}
  vim.schedule = function(f)
    scheduled[#scheduled + 1] = f
  end
  local fine, why = xpcall(fn, debug.traceback)
  vim.schedule = real
  truthy(fine, why)
  return vim.tbl_map(function(f)
    local returned, e = pcall(f)
    eq(false, returned, "only a defect is scheduled")
    return tostring(e)
  end, scheduled)
end

-- Attach ---------------------------------------------------------------------------------------------------

describe("attach", function()
  it("FR-050: reads a PR's threads into the tab's state and signs open, resolved and pending lines", function()
    local s = shared()
    seed_drafts(s, { line_draft("d1", 3, "mine") })
    local n = session(s)
    local tab = open_tab(n, pr_target())
    eq({ "PRRT_open", "PRRT_done" }, vim.tbl_map(function(t)
      return t.id
    end, tab.state:threads()))
    eq(1, s.gh.count("threads"))
    eq({ { line = 3, state = "pending" }, { line = 4, state = "open" }, { line = 9, state = "resolved" } }, signs_of(n, tab))
  end)

  it("FR-058: reads no threads for a target without a PR", function()
    local s = shared()
    local n = session(s)
    local tab = open_tab(n, COMMIT_TARGET)
    eq(0, s.gh.count("threads"))
    eq({}, tab.state:threads())
  end)

  it("FR-053: a draft is signed where the tab's Placements stand it: on its lines, on the lines it moved to, nowhere when outdated", function()
    local s = shared()
    seed_drafts(s, {
      line_draft("stays", 2, "here"),
      line_draft("moved", 3, "follows", OLD),
      line_draft("changed", 7, "rewritten", OLD),
      line_draft("unreadable", 8, "lost commit", GONE),
    })
    local n = session(s)
    local tab = open_tab(n, pr_target(), { at = { moved = drifted(5), changed = CHANGED, unreadable = UNREADABLE } })
    eq({
      { line = 2, state = "pending" },
      { line = 4, state = "open" },
      { line = 5, state = "pending" },
      { line = 9, state = "resolved" },
    }, signs_of(n, tab))
    eq({}, n.notified, "the unreadable one is Placements' to say")
    eq({}, s.objects.calls, "Comments reads no file to place them")
  end)

  it("FR-050: R re-reads the threads and signs the drafts where they now stand, leaving what to read again to Review", function()
    local s = shared()
    seed_drafts(s, { line_draft("d1", 3, "mine", OLD) })
    s.gh.list = {}
    local n = session(s)
    local tab = open_tab(n, pr_target())
    eq({ { line = 3, state = "pending" } }, signs_of(n, tab))
    s.gh.list = threads()
    tab.placements.at.d1 = drifted(5)
    tab.reload()
    eq(2, s.gh.count("threads"))
    eq({ { line = 4, state = "open" }, { line = 5, state = "pending" }, { line = 9, state = "resolved" } }, signs_of(n, tab))
    eq({}, tab.placements.review_only)
  end)

  ---Answers the held reads of the threads in the order of `asks`, each the how manieth it was.
  local function answer_reads(s, asks)
    for _, ask in ipairs(asks) do
      s.g.release("threads", function(h)
        return h.meta.ask == ask
      end)
    end
  end

  it("FR-050: of two reads of the threads out at once the one started later stands, whichever is answered last, and an older failure is not told", function()
    for _, older in ipairs({ "read", "failed" }) do
      local s = shared()
      local n = session(s)
      local tab = open_tab(n, pr_target())
      s.g.holding.threads = true
      s.gh.threads_error = older == "failed" and { kind = "fetch_failed", from = "github", op = "threads", detail = "lost" } or nil
      tab.reload()
      s.gh.threads_error, s.gh.list = nil, { thread("PRRT_new", 3, false, "carol", "newer") }
      tab.reload()
      answer_reads(s, { 3, 2 })
      eq({ { "PRRT_new" }, {} }, { vim.tbl_map(function(t)
        return t.id
      end, tab.state:threads()), n.notified }, older)
    end
  end)

  it("FR-050: a read of the threads that GitHub answered a reply or a toggle beside is made again, so neither goes from view", function()
    for act, run in pairs({
      reply = function(n, tab)
        n.c:reply(tab.tab, "PRRT_open", "done")
      end,
      toggle = function(n, tab)
        n.c:toggle_resolved(tab.tab, "PRRT_open")
      end,
    }) do
      local s = shared()
      local n = session(s)
      local tab = open_tab(n, pr_target())
      s.g.holding.threads = true
      tab.reload()
      run(n, tab)
      answer_reads(s, { 2 })
      local function held()
        local t = tab.state:threads()[1]
        return { #t.comments, t.resolved }
      end
      local want = act == "reply" and { 2, false } or { 1, true }
      eq({ want, 3 }, { held(), s.gh.count("threads") }, act .. ": the answer from before it is not taken")
      answer_reads(s, { 3 })
      eq(want, held(), act)
    end
  end)

  it("FR-050: threads that could not be read are counted in one warning, said again only when the count changes", function()
    local s = shared()
    s.gh.unread_threads = 1
    local n = session(s)
    local tab = open_tab(n, pr_target())
    eq({ "lookout: 1 thread on PR #142 could not be read and is not shown; look at the PR on GitHub (:Lookout log says why)" }, n.notified)
    tab.reload()
    eq(1, #n.notified)
    s.gh.unread_threads = 2
    tab.reload()
    eq("lookout: 2 threads on PR #142 could not be read and are not shown; look at the PR on GitHub (:Lookout log says why)", n.notified[2])
    s.gh.unread_threads = 0
    tab.reload()
    eq(2, #n.notified)
  end)

  it("FR-001: a review without a PR signs no draft its document holds", function()
    local s = shared()
    s.store.seed(repo.review_key(COMMIT_TARGET), { { kind = "put_draft", draft = line_draft("d1", 3, "mine", COMMIT) } })
    local n = session(s)
    open_tab(n, COMMIT_TARGET)
    eq({}, n.signs)
  end)

  it("FR-050: of two sign drawings waiting on placements only the later one draws, whichever is answered last", function()
    local s = shared()
    seed_drafts(s, { line_draft("d1", 3, "mine", OLD) })
    s.gh.list = {}
    local n = session(s)
    local tab = open_tab(n, pr_target())
    s.g.holding.placed = true
    local asked = tab.placements.asks
    local function answer(ask)
      s.g.release("placed", function(h)
        return h.meta.ask == ask
      end)
    end
    tab.placements.at.d1 = drifted(5)
    tab.state:set_threads({})
    tab.placements.at.d1 = drifted(8)
    tab.state:set_threads({})
    eq(asked + 2, tab.placements.asks)
    answer(asked + 2)
    eq({ { line = 8, state = "pending" } }, signs_of(n, tab))
    answer(asked + 1)
    eq({ { line = 8, state = "pending" } }, signs_of(n, tab), "the earlier drawing is dropped")
  end)

  it("NFR-006: a tab closed while its placements are awaited draws no sign", function()
    local s = shared()
    seed_drafts(s, { line_draft("d1", 3, "mine", OLD) })
    s.g.holding.placed = true
    local n = session(s)
    local tab = open_tab(n, pr_target())
    truthy(#s.g.held > 0, "the signs wait on the placements")
    tab.close()
    s.g.release("placed")
    eq({}, n.signs)
  end)

  it("FR-050: a signed path left with nothing to sign is cleared", function()
    local s = shared()
    seed_drafts(s, { line_draft("d1", 3, "mine") })
    s.gh.list = {}
    local n = session(s)
    local tab = open_tab(n, pr_target())
    eq({ { line = 3, state = "pending" } }, signs_of(n, tab))
    n.c:discard(tab.tab, "d1")
    eq({}, signs_of(n, tab))
  end)

  it("FR-050: <CR> on a panel thread opens its conversation; on a draft, the composer", function()
    local s = shared()
    seed_drafts(s, { line_draft("d1", 3, "mine") })
    local n = session(s)
    local tab = open_tab(n, pr_target())
    tab.items[1]({ kind = "thread", id = "PRRT_open" })
    eq("PRRT_open", last(n.shown).model.thread.id)
    tab.items[1]({ kind = "draft", id = "d1" })
    eq("d1", last(n.composers).model.draft.id)
    eq({ "mine" }, last(n.composers).model.lines)
  end)
end)

-- Composing ---------------------------------------------------------------------------------------------------

---The texts of the PR's stored drafts.
local function ids_of_bodies(s)
  return vim.tbl_map(function(d)
    return d.body
  end, s.store.live(PR_KEY, "drafts"))
end

describe("composing", function()
  local function comment(n, tab, first, last_line, lines)
    local win = pane(lines or HEAD_LINES)
    n.c:compose(tab.tab, { kind = "comment", path = PATH, side = "RIGHT", range = { first = first, last = last_line or first } }, { win = win, line = first })
    return last(n.composers)
  end

  it("FR-052: c on a line starts a line draft at the PR head with its code; <C-s> stores it and notes review work", function()
    local s = shared()
    local n = session(s)
    local tab = open_tab(n, pr_target())
    local composer = comment(n, tab, 5)
    eq("src/a.lua:5 (RIGHT)", composer.model.title)
    eq({ "l3" }, composer.model.code)
    composer.on.save({ "looks off" })
    local stored = s.store.live(PR_KEY, "drafts")
    eq(1, #stored)
    eq({ kind = "line", path = PATH, side = "RIGHT", commit = HEAD, line = 5, snapshot = { "l3" }, body = "looks off" }, {
      kind = stored[1].kind,
      path = stored[1].path,
      side = stored[1].side,
      commit = stored[1].commit,
      line = stored[1].line,
      snapshot = stored[1].snapshot,
      body = stored[1].body,
    })
    eq(1, n.work, "a saved draft is review work")
    eq({ { line = 4, state = "open" }, { line = 5, state = "pending" }, { line = 9, state = "resolved" } }, signs_of(n, tab))
  end)

  it("AS-043: commenting again on the same range resumes the stored draft", function()
    local s = shared()
    local n = session(s)
    local tab = open_tab(n, pr_target())
    local first = comment(n, tab, 5)
    first.on.save({ "looks off" })
    local again = comment(n, tab, 5)
    eq(first.model.draft.id, again.model.draft.id)
    eq({ "looks off" }, again.model.lines)
    again.on.save({ "looks off", "really" })
    eq({ "looks off\nreally" }, vim.tbl_map(function(d)
      return d.body
    end, s.store.live(PR_KEY, "drafts")))
  end)

  it("AS-043: a composer closed with nothing typed keeps nothing: no new draft, and none of a stored one that was emptied", function()
    local s = shared()
    local n = session(s)
    local tab = open_tab(n, pr_target())
    for _, lines in ipairs({ { "" }, { "", "  ", "" } }) do
      comment(n, tab, 5).on.keep(lines)
      comment(n, tab, 5).on.save(lines)
    end
    eq({ {}, 0 }, { s.store.live(PR_KEY, "drafts"), n.work }, "nothing stored")
    local composer = comment(n, tab, 5)
    composer.on.save({ "looks off" })
    composer.on.save({ "" })
    eq({}, s.store.live(PR_KEY, "drafts"), "emptied, so gone")
    composer.on.save({ "after all" })
    composer.on.keep({ "after all" })
    eq({ "after all" }, ids_of_bodies(s))
  end)

  it("AS-042: a suggestion left as it opened is not kept; one that deletes its lines is", function()
    local s = shared()
    local n = session(s)
    local tab = open_tab(n, pr_target())
    local function suggest()
      n.c:compose(tab.tab, { kind = "suggestion", path = PATH, range = { first = 5, last = 6 } }, { win = pane(HEAD_LINES), line = 5 })
      return last(n.composers)
    end
    local opened = suggest()
    opened.on.keep(opened.model.lines)
    eq({}, s.store.live(PR_KEY, "drafts"), "the code as it is, and no text")
    suggest().on.keep({ "```suggestion", "```" })
    eq({ {} }, vim.tbl_map(function(d)
      return d.replacement
    end, s.store.live(PR_KEY, "drafts")))
  end)

  it("FR-100: a draft whose save fails after its tab closed is said, as one whose tab is open", function()
    local FULL = { kind = "local_failed", op = "store.save", detail = "disk full" }
    for _, closes in ipairs({ false, true }) do
      local s = shared()
      local n = session(s)
      local tab = open_tab(n, pr_target())
      local answer
      s.store.save = function(_, _, _, cb)
        answer = cb
      end
      comment(n, tab, 5).on.keep({ "typed as the tab closed" })
      if closes then
        tab.close()
      end
      answer(err(FULL))
      eq({ result.describe(FULL) }, n.notified, "tab closed: " .. tostring(closes))
    end
  end)

  it("AD-20: a saved draft is review work once it is stored, its tab open or closed since; one not stored is none", function()
    for _, case in ipairs({ { closes = false, stored = true, work = 1 }, { closes = true, stored = true, work = 1 }, { closes = true, stored = false, work = 0 } }) do
      local s = shared()
      local n = session(s)
      local tab = open_tab(n, pr_target())
      local save, answer = s.store.save, nil
      function s.store.save(key, base, mine, cb)
        answer = function()
          if case.stored then
            save(key, base, mine, cb)
          else
            cb(err({ kind = "local_failed", op = "store.save", detail = "disk full" }))
          end
        end
      end
      n.c:save(tab.tab, line_draft("d1", 5))
      eq(0, n.work, "not before it is stored")
      if case.closes then
        tab.close()
      end
      answer()
      eq(case.work, n.work, vim.inspect(case))
    end
  end)

  -- group.resume-by-placement: OLD's line 3 is line 5 of the head the tab shows, and its line 7 was rewritten.
  describe("group.resume-by-placement", function()
    local PR_SPAN = { kind = "pr", base = MB, head = HEAD, pr = { number = PR, base_oid = BASE } }
    local COMMITS_SPAN = { kind = "commits", base = OLD, head = HEAD }

    it("c on the old line number of a draft that moved starts a draft on the code there now; c where the draft stands resumes it, its commit and code kept", function()
      local s = shared()
      local old = line_draft("old3", 3, "about l3", OLD)
      seed_drafts(s, { old })
      local n = session(s)
      local tab = open_tab(n, pr_target(), { span = PR_SPAN })

      local fresh = comment(n, tab, 3)
      truthy(fresh.model.draft.id ~= "old3", "line 3 now holds other code, so another draft")
      eq({ { "" }, { HEAD_LINES[3] } }, { fresh.model.lines, fresh.model.code })
      fresh.on.save({ "about l1" })
      local again = comment(n, tab, 5)
      eq({ "old3", { "about l3" } }, { again.model.draft.id, again.model.lines })
      again.on.save({ "about l3, still" })

      local stored = {}
      for _, d in ipairs(s.store.live(PR_KEY, "drafts")) do
        stored[d.id] = { d.commit, d.line, d.snapshot, d.body }
      end
      eq({
        old3 = { OLD, 3, { "l3" }, "about l3, still" },
        [fresh.model.draft.id] = { HEAD, 3, { "l1" }, "about l1" },
      }, stored)
    end)

    it("c on the line number of an outdated draft starts a new draft, and the outdated one stays as it was", function()
      local s = shared()
      local old = line_draft("old7", 7, "about l7", OLD)
      seed_drafts(s, { old })
      local n = session(s)
      local tab = open_tab(n, pr_target(), { span = PR_SPAN })
      local fresh = comment(n, tab, 7)
      truthy(fresh.model.draft.id ~= "old7", "an outdated draft stands on no line")
      fresh.on.save({ "about l5" })
      eq(2, #s.store.live(PR_KEY, "drafts"))
      eq(old, vim.iter(s.store.live(PR_KEY, "drafts")):find(function(d)
        return d.id == "old7"
      end))
    end)

    it("a note is resumed where it stands, never at the line number it was written at", function()
      local s = shared()
      local key = repo.review_key(SINCE_TARGET)
      local old = { kind = "lines", id = "n3", path = PATH, rev = { kind = "commit", sha = OLD }, range = { first = 3, last = 3 }, snapshot = { "l3" }, body = "about l3" }
      s.store.seed(key, { { kind = "put_note", note = old } })
      local n = session(s)
      local tab = open_tab(n, SINCE_TARGET, { span = COMMITS_SPAN })
      truthy(comment(n, tab, 3).model.draft.id ~= "n3", "line 3 now holds other code")
      local again = comment(n, tab, 5)
      eq({ "n3", { "about l3" } }, { again.model.draft.id, again.model.lines })
      again.on.save({ "still" })
      eq({ vim.tbl_extend("force", old, { body = "still" }) }, s.store.live(key, "notes"))
    end)
  end)

  it("AS-043: q keeps the text; :q! deletes a stored draft and stores nothing for a draft never saved", function()
    local s = shared()
    local n = session(s)
    local tab = open_tab(n, pr_target())
    comment(n, tab, 5).on.discard()
    eq({}, s.store.files[repo.key_string(PR_KEY)] and s.store.files[repo.key_string(PR_KEY)].drafts or {}, "nothing written")
    local kept = comment(n, tab, 7)
    kept.on.keep({ "kept" })
    eq({ "kept" }, vim.tbl_map(function(d)
      return d.body
    end, s.store.live(PR_KEY, "drafts")))
    kept.on.discard()
    eq({}, s.store.live(PR_KEY, "drafts"))
  end)

  it("FR-039: on a checked-out PR whose file differs from the pushed head, the comment is anchored to the head's lines", function()
    local s = shared()
    local n = session(s)
    local mode = { kind = "checked_out", owner = "user", root = "/r", local_only = 1, pr_only = 0 }
    local tab = open_tab(n, pr_target(OPEN, nil, mode))
    local local_lines = vim.list_extend({ "local only" }, vim.deepcopy(HEAD_LINES))
    local composer = comment(n, tab, 6, 6, local_lines) -- local 6 is head 5
    eq("src/a.lua:5 (RIGHT)", composer.model.title)
    composer.on.save({ "on the pushed head" })
    local d = s.store.live(PR_KEY, "drafts")[1]
    eq({ HEAD, 5, { "l3" } }, { d.commit, d.line, d.snapshot })

    local before = #n.composers
    comment(n, tab, 1, 1, local_lines) -- a line only the checkout has
    eq(before, #n.composers, "no composer on a line the pushed head lacks")
    eq(1, #n.notified)
    truthy(n.notified[1]:find("pushed head", 1, true), n.notified[1])
  end)

  it("FR-052: c on lines holding an escape or a form feed anchors: the object buffer shows them sanitized, and the draft keeps git's code", function()
    local s = shared()
    local n = session(s)
    local raw = vim.deepcopy(HEAD_LINES)
    raw[5], raw[6] = "\27[31ml3\27[0m", "l4\fpage"
    s.objects.files[HEAD][PATH] = raw
    local tab = open_tab(n, pr_target())
    local before = #n.composers
    local composer = comment(n, tab, 5, 6, vim.tbl_map(text.sanitize, raw)) -- the object buffer's lines (shell/safe_buf)
    eq({}, n.notified, "nothing refused")
    eq(before + 1, #n.composers, "the composer opens")
    eq("src/a.lua:5-6 (RIGHT)", composer.model.title)
    composer.on.save({ "escaped" })
    local d = s.store.live(PR_KEY, "drafts")[1]
    eq({ HEAD, { first = 5, last = 6 }, { raw[5], raw[6] } }, { d.commit, d.range, d.snapshot })
  end)

  it("FR-039: on a checked-out PR, a working-tree line holding an escape anchors to the pushed head's same line through the drift", function()
    local s = shared()
    local n = session(s)
    local raw = vim.deepcopy(HEAD_LINES)
    raw[5] = "\27[31ml3\27[0m"
    s.objects.files[HEAD][PATH] = raw
    local mode = { kind = "checked_out", owner = "user", root = "/r", local_only = 1, pr_only = 0 }
    local tab = open_tab(n, pr_target(OPEN, nil, mode))
    local composer = comment(n, tab, 6, 6, vim.list_extend({ "local only" }, vim.deepcopy(raw))) -- local 6 is head 5
    eq({}, n.notified, "nothing refused")
    eq("src/a.lua:5 (RIGHT)", composer.model.title)
  end)

  it("AS-058: a note in a commit review anchors on a line holding an escape, its code git's", function()
    local s = shared()
    local n = session(s)
    local raw = vim.deepcopy(OLD_LINES)
    raw[4] = "l4\27]0;title\7"
    s.objects.files[COMMIT][PATH] = raw
    local tab = open_tab(n, COMMIT_TARGET)
    comment(n, tab, 4, 4, vim.tbl_map(text.sanitize, raw)).on.save({ "why 4?" })
    eq({}, n.notified, "nothing refused")
    local note = s.store.live({ kind = "commit", sha = COMMIT }, "notes")[1]
    eq({ { first = 4, last = 4 }, { raw[4] } }, { note.range, note.snapshot })
  end)

  it("FR-031: a tab closed while c reads the lines it anchors to opens no composer and says nothing", function()
    for _, line in ipairs({ 5, 99 }) do -- 99: a line the head lacks, which an open tab is told
      local s = shared()
      local n = session(s)
      local tab = open_tab(n, pr_target())
      s.objects.hold = true
      comment(n, tab, line)
      eq(1, #s.objects.held, "c waits on the head's lines")
      tab.close()
      s.objects.release()
      eq({ {}, {} }, { n.composers, n.notified })
    end
  end)

  it("AS-042: S starts a suggestion prefilled with the selected lines; its block becomes the replacement", function()
    local s = shared()
    local n = session(s)
    local tab = open_tab(n, pr_target())
    pane(HEAD_LINES)
    n.c:compose(tab.tab, { kind = "suggestion", path = PATH, range = { first = 5, last = 6 } }, { win = 0, line = 5 })
    local composer = last(n.composers)
    eq({ "```suggestion", "l3", "l4", "```" }, composer.model.lines)
    composer.on.save({ "tidier", "```suggestion", "l3 tidy", "```" })
    local d = s.store.live(PR_KEY, "drafts")[1]
    eq({ "suggestion", { "l3 tidy" }, "tidier" }, { d.kind, d.replacement, d.body })
  end)

  it("AS-042: C starts a file-level draft", function()
    local s = shared()
    local n = session(s)
    local tab = open_tab(n, pr_target())
    n.c:compose(tab.tab, { kind = "file", path = PATH, side = "RIGHT" }, { win = pane(HEAD_LINES), line = 1 })
    local composer = last(n.composers)
    eq("src/a.lua (file)", composer.model.title)
    composer.on.save({ "whole file" })
    local d = s.store.live(PR_KEY, "drafts")[1]
    eq({ "file", HEAD, "whole file" }, { d.kind, d.commit, d.body })
  end)

  it("AS-058: a comment in a commit review is a local note on that commit, and nothing reaches GitHub", function()
    local s = shared()
    local n = session(s)
    local tab = open_tab(n, COMMIT_TARGET)
    comment(n, tab, 4, 4, OLD_LINES).on.save({ "why 4?" })
    local key = { kind = "commit", sha = COMMIT }
    eq({ { kind = "lines", path = PATH, rev = { kind = "commit", sha = COMMIT }, range = { first = 4, last = 4 }, snapshot = { "l4" }, body = "why 4?" } }, vim.tbl_map(function(note)
      return { kind = note.kind, path = note.path, rev = note.rev, range = note.range, snapshot = note.snapshot, body = note.body }
    end, s.store.live(key, "notes")))
    eq({}, s.store.live(key, "drafts"))
    eq(0, #s.gh.calls)
  end)

  it("FR-039: c on the base's side of a file the PR renamed or copied counts the lines of the base's file, at its old path", function()
    for _, status in ipairs({ "R", "C" }) do
      local s = shared()
      local base_lines = { "b1", "b2", "b3" }
      s.objects.files[MB] = { ["src/old.lua"] = base_lines, [PATH] = status == "C" and { "another", "file" } or nil }
      s.objects.changes[MB .. "|" .. HEAD] = { { path = PATH, status = status, previous_path = "src/old.lua" } }
      local n = session(s)
      local tab = open_tab(n, pr_target())
      n.c:compose(tab.tab, { kind = "comment", path = PATH, side = "LEFT", range = { first = 2, last = 2 } }, { win = pane(base_lines), line = 2 })
      eq({ 1, {} }, { #n.composers, n.notified }, status)
      last(n.composers).on.save({ "why?" })
      local d = s.store.live(PR_KEY, "drafts")[1]
      eq({ PATH, "LEFT", 2, { "b2" }, HEAD }, { d.path, d.side, d.line, d.snapshot, d.commit }, status .. ": GitHub names the file by its new path")
    end
  end)

  it("c on the base's side says why when git cannot name the PR's renamed files, and opens nothing", function()
    local s = shared()
    s.objects.changes = {}
    local n = session(s)
    local tab = open_tab(n, pr_target())
    n.c:compose(tab.tab, { kind = "comment", path = PATH, side = "LEFT", range = { first = 2, last = 2 } }, { win = pane(OLD_LINES), line = 2 })
    eq({ 0, 1 }, { #n.composers, #n.notified })
    truthy(n.notified[1]:find("diff_files", 1, true), n.notified[1])
  end)

  it("AS-068: a comment in a branch review is a local note on the working tree, its code from the buffer", function()
    local s = shared()
    local n = session(s)
    local tab = open_tab(n, BRANCH_TARGET)
    comment(n, tab, 2, 2, { "x", "y", "z" }).on.save({ "why y?" })
    local note = s.store.live(repo.review_key(BRANCH_TARGET), "notes")[1]
    eq({ { kind = "worktree" }, { "y" }, "why y?" }, { note.rev, note.snapshot, note.body })
    eq({}, s.objects.needs, "no object read for the working tree")
  end)

  it("c on the base's side of a branch review says why and opens nothing; C there still notes the whole file", function()
    local s = shared()
    local n = session(s)
    local tab = open_tab(n, BRANCH_TARGET)
    local at = { win = pane(OLD_LINES), line = 2 }
    n.c:compose(tab.tab, { kind = "comment", path = PATH, side = "LEFT", range = { first = 2, last = 2 } }, at)
    eq({ {}, 1 }, { n.composers, #n.notified })
    truthy(n.notified[1]:find("working tree", 1, true), n.notified[1])
    n.c:compose(tab.tab, { kind = "file", path = PATH, side = "LEFT" }, at)
    eq({ 1, 1 }, { #n.composers, #n.notified })
  end)

  it("saving a note keeps the lines Review moved it to while the composer was open, and changes only its text", function()
    local s = shared()
    local key = repo.review_key(BRANCH_TARGET)
    local n = session(s)
    local tab = open_tab(n, BRANCH_TARGET)
    local composer = comment(n, tab, 2, 2, { "x", "y", "z" })
    composer.on.save({ "why y?" })
    local moved = vim.tbl_extend("force", s.store.live(key, "notes")[1], { range = { first = 6, last = 6 } })
    tab.state:apply({ { kind = "put_note", note = moved } }, function() end)
    composer.on.keep({ "why y, really?" })
    eq({ vim.tbl_extend("force", moved, { body = "why y, really?" }) }, s.store.live(key, "notes"))

    n.c:discard(tab.tab, moved.id)
    composer.on.keep({ "typed on" })
    eq({ "typed on" }, vim.tbl_map(function(note)
      return note.body
    end, s.store.live(key, "notes")), "deleted meanwhile: the text is stored all the same")
  end)

  it("a window closed while c reads the lines gets no composer, and one line says so", function()
    local s = shared()
    local n = session(s)
    local tab = open_tab(n, pr_target())
    vim.cmd("split")
    local win = pane(HEAD_LINES)
    s.objects.hold = true
    n.c:compose(tab.tab, { kind = "comment", path = PATH, side = "RIGHT", range = { first = 5, last = 5 } }, { win = win, line = 5 })
    vim.api.nvim_win_close(win, true)
    s.objects.release()
    eq({ {}, 1 }, { n.composers, #n.notified })
    truthy(n.notified[1]:find("window", 1, true) and n.notified[1]:find(PATH, 1, true), n.notified[1])
  end)

  it("AS-046: C on a draft that still stands on its lines, on a comment on the whole file and on a note opens nothing and says why", function()
    local s = shared()
    local file = { kind = "file", id = "whole", path = PATH, side = "RIGHT", commit = HEAD, body = "all of it" }
    seed_drafts(s, { line_draft("stays", 3, "here"), line_draft("moved", 4, "there", OLD), file })
    s.store.seed(PR_KEY, { { kind = "put_note", note = { kind = "file", id = "n1", path = PATH, body = "mine" } } })
    local n = session(s)
    local tab = open_tab(n, pr_target(), { at = { moved = drifted(5) } })
    for id, says in pairs({ stays = "still stands on its lines", moved = "still stands on its lines", whole = "on the whole file already", n1 = "a local note" }) do
      n.notified = {}
      n.c:to_file(tab.tab, id)
      eq({ 0, 1 }, { #n.composers, #n.notified }, id)
      truthy(n.notified[1]:find(says, 1, true), n.notified[1])
    end
    n.notified = {}
    n.c:to_file(tab.tab, "gone")
    eq({ 0, {} }, { #n.composers, n.notified })
  end)

  it("AS-046: <CR> edits an outdated draft; C turns it into a file-level draft with the same id; :q! there keeps it", function()
    local s = shared()
    seed_drafts(s, { line_draft("old7", 7, "was here", OLD) })
    local n = session(s)
    local tab = open_tab(n, pr_target(), { at = { old7 = CHANGED } })
    n.c:edit(tab.tab, "old7")
    eq({ "was here" }, last(n.composers).model.lines)

    n.c:to_file(tab.tab, "old7")
    local composer = last(n.composers)
    eq({ "file", "old7" }, { composer.model.draft.kind, composer.model.draft.id })
    truthy(table.concat(composer.model.lines, "\n"):find("l7", 1, true), "the original code quoted")
    composer.on.discard()
    eq({ "line" }, vim.tbl_map(function(d)
      return d.kind
    end, s.store.live(PR_KEY, "drafts")), "an unsaved conversion keeps the outdated draft")

    n.c:to_file(tab.tab, "old7")
    last(n.composers).on.save(last(n.composers).model.lines)
    local d = s.store.live(PR_KEY, "drafts")
    eq({ { "old7", "file", HEAD } }, vim.tbl_map(function(x)
      return { x.id, x.kind, x.commit }
    end, d))
  end)
end)

-- Threads -------------------------------------------------------------------------------------------------------

describe("threads", function()
  it("AS-039: threads_at answers a line's threads; K peeks them, or calls the hover on a line without", function()
    local s = shared()
    local n = session(s)
    local tab = open_tab(n, pr_target())
    eq({ "PRRT_open" }, vim.tbl_map(function(t)
      return t.id
    end, n.c:threads_at(tab.tab, PATH, 4)))
    eq({}, n.c:threads_at(tab.tab, PATH, 5))
    n.c:peek(tab.tab, PATH, { win = 0, line = 4 })
    eq({ "PRRT_open" }, vim.tbl_map(function(t)
      return t.id
    end, n.peeks[1].threads))
    n.c:peek(tab.tab, PATH, { win = 0, line = 5 })
    eq({ 1, 1 }, { #n.peeks, n.hovers })
  end)

  it("group.moved-signs: K in a real file that moved on finds a thread where its lines are now, and opens there", function()
    local n = session(shared())
    local tab = open_tab(n, pr_target())
    local function one_down(line)
      return line + 1
    end
    n.c:peek(tab.tab, PATH, { win = 0, line = 5 }, one_down)
    eq({ "PRRT_open", 5 }, { n.peeks[1].threads[1].id, n.peeks[1].at.line })
    n.c:peek(tab.tab, PATH, { win = 0, line = 4 }, one_down)
    eq({ 1, 1 }, { #n.peeks, n.hovers })
  end)

  it("AS-040: open_thread shows the conversation as markdown and leaves the reply area as typed", function()
    local s = shared()
    local n = session(s)
    local tab = open_tab(n, pr_target())
    n.c:open_thread(tab.tab, "PRRT_open")
    local model = last(n.shown).model
    eq({ "PRRT_open", { kind = "leave" } }, { model.thread.id, model.reply })
    truthy(table.concat(model.markdown, "\n"):find("why this?", 1, true), "the first comment shown")
  end)

  it("AS-040: a posted reply shows in the conversation, empties the reply area and notes review work", function()
    local s = shared()
    local n = session(s)
    local tab = open_tab(n, pr_target())
    n.c:open_thread(tab.tab, "PRRT_open")
    last(n.shown).on.send("thanks, done")
    eq({ id = "PRRT_open", body = "thanks, done" }, { id = s.gh.calls[#s.gh.calls].id, body = s.gh.calls[#s.gh.calls].body })
    local model = last(n.shown).model
    eq({ kind = "posted", text = "thanks, done" }, model.reply)
    eq(2, #model.thread.comments)
    eq(2, #tab.state:threads()[1].comments, "the state holds the reply")
    eq(1, n.work)
    eq({}, s.store.live(PR_KEY, "drafts"), "a reply is no draft")
  end)

  describe("group.reply-once", function()
    ---The reply calls GitHub got, by body.
    local function replies(s)
      return vim.iter(s.gh.calls):filter(function(c)
        return c.op == "reply"
      end):map(function(c)
        return c.body
      end):totable()
    end

    it("a second send while the first reply is in flight posts nothing and says it is still being sent", function()
      local s = shared()
      local n = session(s)
      local tab = open_tab(n, pr_target())
      n.c:open_thread(tab.tab, "PRRT_open")
      local on = last(n.shown).on
      s.g.holding.reply = true
      on.send("thanks")
      eq({}, n.notified)
      on.send("thanks")
      eq({ "thanks" }, replies(s), "one mutation")
      eq(1, #n.notified)
      truthy(n.notified[1]:find("still being sent", 1, true), n.notified[1])
      s.g.release("reply")
      eq(2, #s.gh.list[1].comments, "GitHub holds one reply beside the opener")
      on.send("and more")
      eq({ "thanks", "and more" }, replies(s), "answered: the next reply goes out")
    end)

    it("another thread's reply goes out while one is in flight", function()
      local s = shared()
      local n = session(s)
      local tab = open_tab(n, pr_target())
      s.g.holding.reply = true
      n.c:reply(tab.tab, "PRRT_open", "one")
      n.c:reply(tab.tab, "PRRT_done", "two")
      eq({ { "one", "two" }, {} }, { replies(s), n.notified })
    end)

    it("a refusal, a lost answer and a defect each end the flight: the next send goes out", function()
      for name, fails in pairs({
        refused = function(cb)
          cb(err({ kind = "reply_refused", action = "reply", reason = "locked" }))
        end,
        lost = function(cb)
          cb(err({ kind = "fetch_failed", from = "github", op = "reply", detail = "timed out" }))
        end,
        raised = function()
          error("gh broke")
        end,
      }) do
        local s = shared()
        local n = session(s)
        local tab = open_tab(n, pr_target())
        local real = s.gh.reply
        s.gh.reply = function(_, _, cb)
          fails(cb)
        end
        surfaced(function()
          n.c:reply(tab.tab, "PRRT_open", "first")
        end)
        s.gh.reply = real
        n.c:reply(tab.tab, "PRRT_open", "second")
        eq({ "second" }, replies(s), name)
      end
    end)

    it("a second resolve toggle while one is in flight sends nothing and says so; the next one goes out", function()
      local s = shared()
      local n = session(s)
      local tab = open_tab(n, pr_target())
      n.c:open_thread(tab.tab, "PRRT_open")
      local on = last(n.shown).on
      s.g.holding.resolve = true
      on.toggle_resolved()
      on.toggle_resolved()
      eq({ 1, 0, 1 }, { s.gh.count("resolve"), s.gh.count("unresolve"), #n.notified })
      s.g.release("resolve")
      on.toggle_resolved()
      eq({ 1, 1, 1 }, { s.gh.count("resolve"), s.gh.count("unresolve"), #n.notified })
    end)

    it("a refused toggle is answered: the next one goes out while the threads are still being read again", function()
      local s = shared()
      s.gh.refuse.resolve = "no permission"
      local n = session(s)
      local tab = open_tab(n, pr_target())
      s.g.holding.threads = true
      n.c:toggle_resolved(tab.tab, "PRRT_open")
      eq(1, #s.g.held, "the threads are being read again")
      n.c:toggle_resolved(tab.tab, "PRRT_open")
      eq({ 2, 2 }, { s.gh.count("resolve"), #n.notified })
      eq(n.notified[1], n.notified[2], "the refusal, not that it is in flight")
    end)
  end)

  it("AS-041: a refused reply shows GitHub's reason once, keeps its text and stores it; reopening restores it; a retry that posts ends it", function()
    local s = shared()
    s.gh.refuse.reply = "Thread is locked"
    local n = session(s)
    local tab = open_tab(n, pr_target())
    n.c:open_thread(tab.tab, "PRRT_open")
    last(n.shown).on.send("please reconsider")
    eq({ result.describe({ kind = "reply_refused", action = "reply", reason = "Thread is locked" }) }, n.notified)
    eq({ kind = "restore", text = "please reconsider" }, last(n.shown).model.reply)
    eq({ { id = "PRRT_open", text = "please reconsider", reason = "Thread is locked" } }, s.store.live(PR_KEY, "refused"))

    local again = session(s) -- a restart: only the file crosses
    local tab2 = open_tab(again, pr_target())
    again.c:open_thread(tab2.tab, "PRRT_open")
    eq({ kind = "restore", text = "please reconsider" }, last(again.shown).model.reply)
    s.gh.refuse.reply = nil
    last(again.shown).on.send("please reconsider")
    eq({ kind = "posted", text = "please reconsider" }, last(again.shown).model.reply)
    eq({}, s.store.live(PR_KEY, "refused"))
    eq(0, n.work, "a refused reply is no review work")
  end)

  it("a late answer to a reply or a toggle opens no view the user closed and replaces no other thread's", function()
    for _, act in ipairs({ "send", "toggle_resolved" }) do
      for _, refuse in ipairs({ false, "locked" }) do
        for _, now in ipairs({ false, "PRRT_done" }) do
          local case = ("%s, %s, then %s"):format(act, refuse or "taken", now or "closed")
          local s = shared()
          local call = act == "send" and "reply" or "resolve"
          s.gh.refuse[call] = refuse or nil
          local n = session(s)
          local tab = open_tab(n, pr_target())
          n.c:open_thread(tab.tab, "PRRT_open")
          s.g.holding[call] = true
          last(n.shown).on[act]("too late?")
          if now then
            n.c:open_thread(tab.tab, now)
          else
            n.viewing[tab.tab] = nil
          end
          local shown = #n.shown
          s.g.release(call)
          eq({ shown, now or nil }, { #n.shown, n.viewing[tab.tab] }, case)
          eq((act == "send" and refuse) and { "too late?" } or {}, vim.tbl_map(function(r)
            return r.text
          end, s.store.live(PR_KEY, "refused")), case .. ": refused text is stored all the same")
        end
      end
    end
  end)

  it("a reply whose call fails keeps its text too: stored, and in the reply area when the thread is opened again", function()
    local s = shared()
    local n = session(s)
    local tab = open_tab(n, pr_target())
    n.c:open_thread(tab.tab, "PRRT_open")
    local FAILED = { kind = "fetch_failed", from = "github", op = "reply", detail = "timed out" }
    local real, answer = s.gh.reply, nil
    s.gh.reply = function(_, _, cb)
      answer = cb
    end
    last(n.shown).on.send("a long reply")
    n.viewing[tab.tab] = nil -- q
    answer(err(FAILED))
    s.gh.reply = real
    eq({ result.describe(FAILED) }, n.notified)
    n.c:open_thread(tab.tab, "PRRT_open")
    eq({ kind = "restore", text = "a long reply" }, last(n.shown).model.reply)
    last(n.shown).on.send("a long reply")
    eq({}, s.store.live(PR_KEY, "refused"), "posted: nothing kept")
  end)

  it("send answers whether the reply went out", function()
    local s = shared()
    local n = session(s)
    local tab = open_tab(n, pr_target())
    s.g.holding.reply = true
    eq({ true, false }, { n.c:reply(tab.tab, "PRRT_open", "one"), n.c:reply(tab.tab, "PRRT_open", "two") })
    tab.close()
    eq(false, n.c:reply(tab.tab, "PRRT_done", "three"))
  end)

  it("AS-041: :q! in the reply area drops a kept refused reply", function()
    local s = shared()
    s.store.seed(PR_KEY, { { kind = "put_refused", refused = { id = "PRRT_open", text = "kept", reason = "locked" } } })
    local n = session(s)
    local tab = open_tab(n, pr_target())
    n.c:open_thread(tab.tab, "PRRT_open")
    last(n.shown).on.discard()
    eq({}, s.store.live(PR_KEY, "refused"))
  end)

  it("AS-040: <C-r> resolves an open thread and unresolves it, showing GitHub's answer", function()
    local s = shared()
    local n = session(s)
    local tab = open_tab(n, pr_target())
    n.c:open_thread(tab.tab, "PRRT_open")
    last(n.shown).on.toggle_resolved()
    eq(true, tab.state:threads()[1].resolved)
    eq({ true, { kind = "leave" } }, { last(n.shown).model.thread.resolved, last(n.shown).model.reply })
    eq({ { line = 4, state = "resolved" }, { line = 9, state = "resolved" } }, signs_of(n, tab))
    last(n.shown).on.toggle_resolved()
    eq(false, tab.state:threads()[1].resolved)
    eq({ "resolve", "unresolve" }, vim.tbl_filter(function(op)
      return op == "resolve" or op == "unresolve"
    end, s.gh.ops()))
  end)

  it("FR-051: a refused resolve shows GitHub's reason once and the state GitHub has, read again", function()
    local s = shared()
    local n = session(s)
    local tab = open_tab(n, pr_target())
    n.c:open_thread(tab.tab, "PRRT_open")
    s.gh.list[1].resolved = true -- someone else resolved it meanwhile
    s.gh.refuse.resolve = "Must have write access"
    last(n.shown).on.toggle_resolved()
    eq({ result.describe({ kind = "reply_refused", action = "resolve", reason = "Must have write access" }) }, n.notified)
    eq(2, s.gh.count("threads"), "the threads read again")
    eq(true, tab.state:threads()[1].resolved)
    eq(true, last(n.shown).model.thread.resolved)
  end)

  it("FR-051, NFR-006: a reply that does not post after its tab closed draws nothing, says why in one line and keeps its text", function()
    local refusal = { kind = "reply_refused", action = "reply", reason = "locked" }
    local FAILED = { kind = "fetch_failed", from = "github", op = "reply", detail = "timed out" }
    for _, e in ipairs({ refusal, FAILED }) do
      local s = shared()
      local n = session(s)
      local tab = open_tab(n, pr_target())
      n.c:open_thread(tab.tab, "PRRT_open")
      local shown, signed = #n.shown, vim.deepcopy(n.signs)
      local real, answer = s.gh.reply, nil
      s.gh.reply = function(_, _, cb)
        answer = cb
      end
      last(n.shown).on.send("a long reply\nin two lines")
      tab.close()
      answer(err(e))
      s.gh.reply = real
      eq({ shown, signed, 0 }, { #n.shown, n.signs, n.work }, e.kind)
      eq(1, #n.notified, e.kind)
      truthy(vim.startswith(n.notified[1], result.describe(e)) and n.notified[1]:find("text is kept", 1, true), n.notified[1])
      local kept = s.store.live(PR_KEY, "refused")
      eq({ { "PRRT_open", "a long reply\nin two lines" } }, vim.tbl_map(function(r)
        return { r.id, r.text }
      end, kept), e.kind)

      local tab2 = open_tab(n, pr_target())
      n.c:open_thread(tab2.tab, "PRRT_open")
      eq({ kind = "restore", text = "a long reply\nin two lines" }, last(n.shown).model.reply, e.kind)
    end
  end)

  it("FR-051: a kept reply sent again and posted after its tab closed is kept no longer, and says nothing", function()
    local s = shared()
    s.store.seed(PR_KEY, { { kind = "put_refused", refused = { id = "PRRT_open", text = "again", reason = "locked" } } })
    local n = session(s)
    local tab = open_tab(n, pr_target())
    n.c:open_thread(tab.tab, "PRRT_open")
    local shown = #n.shown
    s.g.holding.reply = true
    last(n.shown).on.send("again")
    tab.close()
    s.g.release("reply")
    eq({ shown, {}, {} }, { #n.shown, n.notified, s.store.live(PR_KEY, "refused") })
  end)

  it("a reply that neither posted nor could be kept once its tab closed is told with its text", function()
    local s = shared()
    s.gh.refuse.reply = "locked"
    local n = session(s)
    local tab = open_tab(n, pr_target())
    n.c:open_thread(tab.tab, "PRRT_open")
    s.g.holding.reply = true
    last(n.shown).on.send("a long reply\nin two lines")
    tab.close()
    s.store.save = function(_, _, _, cb)
      cb(err({ kind = "local_failed", op = "lock", detail = "held" }))
    end
    s.g.release("reply")
    eq(1, #n.notified)
    for _, part in ipairs({ "locked", "held", "a long reply\nin two lines" }) do
      truthy(n.notified[1]:find(part, 1, true), n.notified[1])
    end
  end)

  it("FR-031: a tab closed while a resolve is in flight, or the threads are read after a refused one, draws nothing more", function()
    for _, case in ipairs({ { held = "resolve" }, { held = "threads", refuse = "locked" } }) do
      local s = shared()
      s.gh.refuse.resolve = case.refuse
      local n = session(s)
      local tab = open_tab(n, pr_target())
      n.c:open_thread(tab.tab, "PRRT_open")
      s.g.holding[case.held] = true
      last(n.shown).on.toggle_resolved()
      local shown, notified, before = #n.shown, #n.notified, tab.state:threads()
      eq(1, #s.g.held, case.held)
      tab.close()
      s.g.release(case.held)
      eq({ shown, notified }, { #n.shown, #n.notified }, case.held)
      eq(before, tab.state:threads(), case.held)
    end
  end)

  -- The answer arrives in time, but what the flow then does closes the tab: set_threads runs the tab's
  -- subscribers and a message the user's vim.notify, and either may close it before the view is drawn.
  for _, case in ipairs({
    { name = "a posted reply's set_threads", act = "send", by = "threads" },
    { name = "a resolve's set_threads", act = "toggle_resolved", by = "threads" },
    { name = "the set_threads after a refused resolve", act = "toggle_resolved", refuse = "resolve", by = "threads" },
    { name = "a refused reply's message", act = "send", refuse = "reply", by = "message" },
    { name = "a refused resolve's message", act = "toggle_resolved", refuse = "resolve", by = "message" },
  }) do
    it("NFR-006: a tab closed by " .. case.name .. " gets no thread view", function()
      local s = shared()
      local n = session(s)
      local tab = open_tab(n, pr_target())
      n.c:open_thread(tab.tab, "PRRT_open")
      if case.refuse then
        s.gh.refuse[case.refuse] = "locked"
      end
      local shown, closed = #n.shown, 0
      local function close()
        closed = closed + 1
        tab.close()
      end
      if case.by == "threads" then
        tab.state:subscribe(close)
      else
        n.on_notify = close
      end
      last(n.shown).on[case.act]("a reply")
      eq({ 1, shown }, { closed, #n.shown })
      eq(case.refuse == "reply" and { "a reply" } or {}, vim.tbl_map(function(r)
        return r.text
      end, s.store.live(PR_KEY, "refused")), "a refused reply's text is kept")
    end)
  end

  it("AS-027: a defect in a flow surfaces once, with its traceback", function()
    local s = shared()
    local n = session(s)
    local tab = open_tab(n, pr_target())
    s.gh.reply = function()
      error("gh broke")
    end
    local raised = surfaced(function()
      n.c:reply(tab.tab, "PRRT_open", "hello")
    end)
    eq(1, #raised)
    truthy(raised[1]:find("gh broke", 1, true) and raised[1]:find("traceback", 1, true), raised[1])
  end)
end)

-- Submission (LC-1) --------------------------------------------------------------------------------------------------

---Three drafts at the head: 3 and 8 go inline, 12 into the body.
local function seed_three(s)
  seed_drafts(s, { line_draft("a", 3, "draft at 3"), line_draft("b", 8, "draft at 8"), line_draft("c", 12, "draft at 12") })
end

---Another session's submission record on PR at the head (dave's Comment, no drafts), started at
---`started_at` and in flight until `settle_until`.
---@param started_at integer
---@param settle_until integer
local function other_record(started_at, settle_until)
  return { id = "rec-other", login = "dave", pr = PR, commit = HEAD, event = "COMMENT", typed = "x", body = "x", inline_count = 0, draft_revs = {}, fingerprint = string.rep("0", 64), started_at = started_at, settle_until = settle_until }
end

---s, then confirms the submit view it opened with its `pick`th event (default Comment) and `body`.
local function submit(n, tab, body, pick)
  local before = #n.submits
  n.c:submit(tab.tab)
  eq(before + 1, #n.submits, "the submit view opened")
  local view = last(n.submits)
  view.on.confirm(view.model.events[pick or 1], body or "Overall fine.")
  return view
end

local function ids(list, field)
  return vim.tbl_map(function(x)
    return x[field or "id"]
  end, list)
end

local function unknown_line(retry_after)
  return result.describe({ kind = "submit_unknown", pr = PR, retry_after = retry_after })
end

---The line of a submit gh got no answer to.
local NO_ANSWER_LINE = unknown_line(nil) .. "; the cause: " .. NO_ANSWER

---Runs `fn` recording every ask of submit.replacement: whether the placeable lines were given, and the answer.
---@param fn fun()
---@return { read: boolean, kind: string }[]
local function replacement_asks(fn)
  local real, asks = submit_core.replacement, {}
  submit_core.replacement = function(input)
    local answer = real(input)
    asks[#asks + 1] = { read = input.placeable ~= nil, kind = answer.kind }
    return answer
  end
  local fine, why = xpcall(fn, debug.traceback)
  submit_core.replacement = real
  truthy(fine, why)
  return asks
end

describe("submission", function()
  it("FR-055: s opens the submit view with the events allowed and the drafts split into inline and body", function()
    local s = shared()
    seed_three(s)
    local n = session(s)
    local tab = open_tab(n, pr_target())
    n.c:submit(tab.tab)
    local model = n.submits[1].model
    eq(PR, model.pr)
    eq({ "COMMENT", "APPROVE", "REQUEST_CHANGES" }, ids(model.events, "event"))
    eq({ "a", "b" }, ids(model.inline))
    eq({ "c" }, ids(model.to_body))
    eq({}, vim.tbl_filter(function(op)
      return op == "submit" or op == "my_reviews"
    end, s.gh.ops()), "opening the view queries and sends nothing")
  end)

  it("FR-102: confirming claims a record before the mutation starts, posts once, then clears the sent drafts and the record", function()
    local s = shared()
    seed_three(s)
    local n = session(s)
    local tab = open_tab(n, pr_target())
    submit(n, tab, "Overall fine.")
    local call = s.gh.sent()
    eq(1, #call.records, "a live record while the mutation runs")
    local r = call.records[1]
    eq({ "dave", PR, HEAD, "COMMENT", call.plan.body_final, 2, NOW, NOW + WINDOW, call.plan.fingerprint }, {
      r.login, r.pr, r.commit, r.event, r.body, r.inline_count, r.started_at, r.settle_until, r.fingerprint,
    })
    eq({ "a", "b", "c" }, vim.fn.sort(vim.tbl_keys(r.draft_revs)))
    eq("PR_142", call.plan.pr_id)
    eq({}, s.store.live(PR_KEY, "drafts"))
    eq({}, s.store.live(PR_KEY, "submissions"))
    eq({ 1, 1, { "lookout: the review on PR #142 was posted" } }, { #s.gh.reviews, n.work, n.notified })
  end)

  it("FR-057: s while the submission is in flight opens nothing and queries nothing", function()
    local s = shared()
    seed_three(s)
    local n = session(s)
    local tab = open_tab(n, pr_target())
    s.g.holding.submit = true
    submit(n, tab)
    local views, calls = #n.submits, #s.gh.calls
    n.c:submit(tab.tab)
    eq({ views, calls }, { #n.submits, #s.gh.calls })
    s.g.release("submit")
    eq({}, s.store.live(PR_KEY, "drafts"))
    eq(1, #s.gh.reviews)
  end)

  it("AS-050: a rejection posts nothing, keeps every draft, ends the record and names each refused thread; s then opens the view without asking GitHub", function()
    local s = shared()
    seed_three(s)
    s.gh.submits = { "rejected" }
    local n = session(s)
    local tab = open_tab(n, pr_target())
    submit(n, tab)
    eq(1, #n.notified)
    truthy(n.notified[1]:find("line must be part of the diff", 1, true), n.notified[1])
    eq({ 3, 0, 0 }, { #s.store.live(PR_KEY, "drafts"), #s.store.live(PR_KEY, "submissions"), #s.gh.reviews })
    local calls = #s.gh.calls
    submit(n, tab)
    eq({ "submit" }, s.gh.ops(calls), "no check before posting again")
    eq({ 0, 1 }, { #s.store.live(PR_KEY, "drafts"), #s.gh.reviews })
  end)

  it("AS-051: an unknown outcome keeps the drafts and the record; s checks my reviews first and settles a match without posting", function()
    local s = shared()
    seed_three(s)
    s.gh.submits = { "lands" }
    local n = session(s)
    local tab = open_tab(n, pr_target())
    submit(n, tab)
    eq({ NO_ANSWER_LINE }, n.notified)
    eq({ 3, 1 }, { #s.store.live(PR_KEY, "drafts"), #s.store.live(PR_KEY, "submissions") })
    s.now = NOW + 2
    local calls, views = #s.gh.calls, #n.submits
    n.c:submit(tab.tab)
    eq({ "my_reviews" }, s.gh.ops(calls))
    eq(views, #n.submits, "no submit view")
    eq({ 0, 0, 1, 1 }, { #s.store.live(PR_KEY, "drafts"), #s.store.live(PR_KEY, "submissions"), #s.gh.reviews, n.work })
  end)

  it("AS-051: a submit whose outcome is not known names and logs the cause, and keeps the drafts and the record", function()
    for _, cause in ipairs({
      { kind = "submit_unknown", pr = PR, cause = "Something went wrong while executing your query." },
      { kind = "gh_missing" },
      { kind = "gh_unauthenticated", host = "github.com" },
      { kind = "local_failed", op = "submit", detail = "spawn failed: ENOENT" },
    }) do
      local s = shared()
      seed_three(s)
      s.gh.submits = { cause }
      local n = session(s)
      local tab = open_tab(n, pr_target())
      submit(n, tab)
      local why = cause.cause or result.reason(cause)
      eq({ unknown_line(nil) .. "; the cause: " .. why }, n.notified, cause.kind)
      eq(1, #n.logged, cause.kind)
      truthy(n.logged[1]:find(("PR #%d"):format(PR), 1, true), n.logged[1])
      truthy(n.logged[1]:find(why, 1, true), n.logged[1])
      eq({ 3, 1 }, { #s.store.live(PR_KEY, "drafts"), #s.store.live(PR_KEY, "submissions") }, "the record stays live: the next s reconciles")
    end
  end)

  it("AS-051: a review alike in all but its comments is not taken for the one that never reached GitHub: s sends that one, no draft lost", function()
    local s = shared()
    seed_drafts(s, { line_draft("a", 3, "nit") })
    local n = session(s)
    local tab = open_tab(n, pr_target())
    submit(n, tab, "")
    seed_drafts(s, { line_draft("b", 3, "typo") })
    tab.reload()
    s.gh.submits = { "lost" }
    s.now = NOW + 60
    submit(n, tab, "")
    eq({ 1, 1 }, { #s.gh.reviews, #s.store.live(PR_KEY, "drafts") }, "premise: one posted, the next one lost")

    s.now = NOW + 60 + WINDOW
    n.c:submit(tab.tab)
    eq({ "nit", "typo" }, vim.tbl_map(function(r)
      return r.plan.inline[1].body
    end, s.gh.reviews))
    eq({ 0, 0 }, { #s.store.live(PR_KEY, "drafts"), #s.store.live(PR_KEY, "submissions") })
  end)

  it("LC-1: a review recorded under another account than gh is logged in as now is not sent as that one: one line names both, and its drafts and text stay", function()
    local s = shared()
    seed_three(s)
    s.gh.submits = { "lost" }
    local n = session(s)
    local tab = open_tab(n, pr_target())
    submit(n, tab, "As dave.")
    s.gh.login, s.now = "erin", NOW + WINDOW
    local again = session(s) -- a restart: the typed text is in the record alone
    tab = open_tab(again, pr_target())
    local calls = #s.gh.calls
    again.c:submit(tab.tab)
    eq({ "my_reviews" }, s.gh.ops(calls), "nothing sent")
    eq({
      "lookout: the review recorded for PR #142 never reached GitHub and it was written as @dave, while gh is now logged in as @erin, so it was not sent; its drafts stay pending",
    }, again.notified)
    eq({ 3, 0, 0 }, { #s.store.live(PR_KEY, "drafts"), #s.store.live(PR_KEY, "submissions"), #s.gh.reviews })
    again.c:submit(tab.tab)
    eq("As dave.", last(again.submits).model.body)
  end)

  it("a confirm sends as the account gh is logged in as then, not the one the view was opened under", function()
    local s = shared()
    seed_three(s)
    local n = session(s)
    local tab = open_tab(n, pr_target())
    n.c:submit(tab.tab)
    s.gh.login = "erin"
    last(n.submits).on.confirm(last(n.submits).model.events[1], "Fine.")
    eq({ "erin", 1 }, { s.gh.sent().plan.login, #s.gh.reviews })
  end)

  it("a submit over drafts a failed save left unsaved saves them first; while it cannot, it says why and claims and sends nothing", function()
    local LOCK = { kind = "local_failed", op = "lock", detail = "held" }
    local s = shared()
    seed_drafts(s, { line_draft("a", 3, "first") })
    local n = session(s)
    local tab = open_tab(n, pr_target())
    local save, fails = s.store.save, true
    s.store.save = function(key, base, mine, cb)
      if fails then
        return cb(err(LOCK))
      end
      save(key, base, mine, cb)
    end
    n.c:save(tab.tab, line_draft("a", 3, "reworded"))
    n.notified = {}
    submit(n, tab)
    eq({ result.describe(LOCK) }, n.notified, "its own reason, not that another session changed the drafts")
    eq({ 0, 0 }, { s.gh.count("submit"), #s.store.live(PR_KEY, "submissions") })
    fails = false
    submit(n, tab)
    eq({ "reworded", 0 }, { s.gh.reviews[1].plan.inline[1].body, #s.store.live(PR_KEY, "drafts") })
  end)

  it("AS-033: an unmatched check a second before the window ends waits: the pending line names settle_until, nothing is sent, and the next s checks again", function()
    local s = shared()
    seed_three(s)
    s.gh.submits = { "lost" }
    local n = session(s)
    local tab = open_tab(n, pr_target())
    submit(n, tab)
    s.now = NOW + WINDOW - 1
    local calls, views = #s.gh.calls, #n.submits
    n.c:submit(tab.tab)
    eq({ "my_reviews" }, s.gh.ops(calls), "one check, nothing sent")
    eq(unknown_line(NOW + WINDOW), last(n.notified))
    eq({ 3, 1, 0, views }, { #s.store.live(PR_KEY, "drafts"), #s.store.live(PR_KEY, "submissions"), #s.gh.reviews, #n.submits })
    calls = #s.gh.calls
    n.c:submit(tab.tab)
    eq({ "my_reviews" }, s.gh.ops(calls), "the wait ended the press, so the next s checks again")
  end)

  it("AS-051: an unmatched check inside the window posts nothing and names settle_until; past it, s checks, then replaces and posts the same review once", function()
    local s = shared()
    seed_three(s)
    s.gh.submits = { "lost" }
    local n = session(s)
    local tab = open_tab(n, pr_target())
    submit(n, tab, "Typed body.")
    local first = s.gh.sent().plan
    s.now = NOW + 2
    local calls = #s.gh.calls
    n.c:submit(tab.tab)
    eq({ "my_reviews" }, s.gh.ops(calls))
    eq(unknown_line(NOW + WINDOW), last(n.notified))
    eq({ 3, 0 }, { #s.store.live(PR_KEY, "drafts"), #s.gh.reviews })

    s.now = NOW + WINDOW
    calls = #s.gh.calls
    n.c:submit(tab.tab)
    eq({ "my_reviews", "submit" }, s.gh.ops(calls))
    local again = s.gh.sent().plan
    eq(first.body_final, again.body_final, "the replacement sends the typed body once, the body drafts once")
    eq(first.fingerprint, again.fingerprint)
    eq({ 0, 0, 1 }, { #s.store.live(PR_KEY, "drafts"), #s.store.live(PR_KEY, "submissions"), #s.gh.reviews })
  end)

  it("FR-050: the comments of a posted review are threads at once: they are read again, found posted or answered", function()
    for _, outcome in ipairs({ "posted", "lands" }) do
      local s = shared()
      seed_three(s)
      s.gh.submits = { outcome }
      local n = session(s)
      local tab = open_tab(n, pr_target())
      submit(n, tab)
      if outcome == "lands" then
        s.gh.list = vim.list_extend(threads(), { thread("PRRT_new", 3, false, "dave", "draft at 3") })
        eq(1, s.gh.count("threads"), "an unknown outcome reads none")
        n.c:submit(tab.tab)
        eq({ line = 3, state = "open" }, signs_of(n, tab)[1])
      end
      eq(2, s.gh.count("threads"), outcome)
    end
  end)

  it("FR-053, FR-056: a draft written before a push goes inline on the line it stands on now; one outdated goes into the body as it was written", function()
    local s = shared()
    seed_drafts(s, { line_draft("moved", 6, "follows", OLD), line_draft("changed", 7, "rewritten", OLD) })
    local n = session(s)
    local tab = open_tab(n, pr_target(), { at = { moved = drifted(8), changed = CHANGED } })
    submit(n, tab, "")
    local plan = s.gh.sent().plan
    eq({ { draft_id = "moved", path = PATH, side = "RIGHT", range = { first = 8, last = 8 }, body = "follows" } }, plan.inline)
    eq({ "changed" }, ids(plan.to_body))
    eq("src/a.lua:7\n```\nl7\n```\nrewritten", plan.body_final)
    eq({}, s.store.live(PR_KEY, "drafts"), "both were sent as they are stored")
  end)

  it("AS-051: while one of the viewer's reviews cannot be read and may be the one sent, s sends nothing, inside the window or past it, and says to look", function()
    local s = shared()
    seed_three(s)
    s.gh.submits = { "lost" }
    local n = session(s)
    local tab = open_tab(n, pr_target())
    submit(n, tab)
    s.gh.unread = { { submitted_at = NOW + 1 }, {} }
    for _, now in ipairs({ NOW + 2, NOW + 10 * WINDOW }) do
      s.now = now
      local calls = #s.gh.calls
      n.c:submit(tab.tab)
      eq({ "my_reviews" }, s.gh.ops(calls))
      truthy(last(n.notified):find("2 of your reviews on PR #142 could not be read", 1, true), last(n.notified))
      eq({ 3, 1 }, { #s.store.live(PR_KEY, "drafts"), #s.store.live(PR_KEY, "submissions") })
    end
    s.gh.unread = { { submitted_at = NOW - 3600 } } -- from before the submission: not it
    n.c:submit(tab.tab)
    eq({ 1, 0 }, { #s.gh.reviews, #s.store.live(PR_KEY, "drafts") })
  end)

  it("FR-057: a record survives two restarts; s then checks my reviews before anything is sent", function()
    local s = shared()
    seed_three(s)
    s.gh.submits = { "lost" }
    local n = session(s)
    local tab = open_tab(n, pr_target())
    submit(n, tab)
    tab.close()
    local tab2
    for _ = 1, 2 do
      n = session(s)
      tab2 = open_tab(n, pr_target())
    end
    s.now = NOW + WINDOW + 10
    local calls = #s.gh.calls
    n.c:submit(tab2.tab)
    eq({ "my_reviews", "submit" }, s.gh.ops(calls))
    eq({ 1, 0 }, { #s.gh.reviews, #s.store.live(PR_KEY, "submissions") })
  end)

  it("FR-057: a confirm that meets another session's live record sends nothing and names when it may retry", function()
    local s = shared()
    seed_three(s)
    local n = session(s)
    local tab = open_tab(n, pr_target())
    n.c:submit(tab.tab)
    local view = last(n.submits)
    local other = other_record(NOW - 5, NOW + 85)
    s.store.claim(PR_KEY, { kind = "new", record = other })
    view.on.confirm(view.model.events[1], "mine")
    eq(0, s.gh.count("submit"))
    eq({ unknown_line(NOW + 85) }, n.notified)
    local calls = #s.gh.calls
    n.c:submit(tab.tab)
    eq({ "my_reviews" }, s.gh.ops(calls), "the next s reconciles the other record")
  end)

  it("FR-057: a tab opened before another session posted the same drafts confirms and sends nothing", function()
    local s = shared()
    seed_three(s)
    local stale = session(s)
    local stale_tab = open_tab(stale, pr_target())
    stale.c:submit(stale_tab.tab)
    local view = last(stale.submits)
    local peer = session(s)
    submit(peer, open_tab(peer, pr_target()), "From the peer.")
    eq(1, #s.gh.reviews)
    view.on.confirm(view.model.events[1], "From a stale tab.")
    eq({ 1, 1 }, { s.gh.count("submit"), #s.gh.reviews })
    truthy(stale_tab.state:loaded().doc.drafts.a.deleted, "the stale tab adopted the posted drafts' end")
    eq({ "lookout: the drafts changed in another session before the review was sent, so nothing was sent; s shows them again" }, stale.notified)
  end)

  it("FR-057: two sessions pressing s past the window on a record with no review post one review", function()
    local s = shared()
    seed_three(s)
    s.gh.submits = { "lost" }
    local n = session(s)
    submit(n, open_tab(n, pr_target()))
    local a, b = session(s), session(s)
    local ta, tb = open_tab(a, pr_target()), open_tab(b, pr_target())
    s.now = NOW + WINDOW
    s.g.holding.my_reviews, s.g.holding.submit = true, true
    a.c:submit(ta.tab)
    b.c:submit(tb.tab)
    s.g.release("my_reviews") -- a replaces the record and sends; b's replace meets a's record
    eq({}, a.notified)
    eq({ unknown_line(NOW + 2 * WINDOW) }, b.notified, "the loser names when the winner's window ends")
    s.g.release("submit")
    eq({ 2, 1 }, { s.gh.count("submit"), #s.gh.reviews })
    eq({}, s.store.live(PR_KEY, "submissions"))
    eq({}, s.store.live(PR_KEY, "drafts"))
  end)

  it("FR-055: an Approve record unmatched past the window on a PR since merged settles rejected: nothing posts, the drafts stay", function()
    local s = shared()
    seed_three(s)
    s.gh.submits = { "lost" }
    local n = session(s)
    local view = submit(n, open_tab(n, pr_target()), "LGTM", 2)
    eq("APPROVE", view.model.events[2].event)
    local merged = session(s)
    local tab = open_tab(merged, pr_target(MERGED))
    s.now = NOW + WINDOW
    local calls = #s.gh.calls
    merged.c:submit(tab.tab)
    eq({ "my_reviews" }, s.gh.ops(calls), "checked, nothing posted")
    eq({ 3, 0, 0 }, { #s.store.live(PR_KEY, "drafts"), #s.store.live(PR_KEY, "submissions"), #s.gh.reviews })
    eq(1, #merged.notified)
    merged.c:submit(tab.tab)
    eq({ "COMMENT" }, ids(last(merged.submits).model.events, "event"), "the next s offers Comment alone")
  end)

  it("FR-055: an Approve or Request changes confirmed on a PR re-read as merged or closed since the view opened claims and sends nothing, and the next s offers Comment with the text", function()
    local CLOSED = { kind = "closed", closed_by = { kind = "user", login = "bob" }, closed_at = NOW - 3600 }
    for name, case in pairs({
      ["merged before the confirm"] = { state = MERGED, pick = 2 },
      ["closed before the confirm"] = { state = CLOSED, pick = 3 },
      ["merged while the diff is read"] = { state = MERGED, pick = 2, held = true },
    }) do
      local s = shared()
      seed_three(s)
      local n = session(s)
      local tab = open_tab(n, pr_target())
      n.c:submit(tab.tab)
      local view = last(n.submits)
      if case.held then
        s.objects.hold = true
        view.on.confirm(view.model.events[case.pick], "LGTM")
        tab.h.target = pr_target(case.state)
        s.objects.release()
        s.objects.hold = false
      else
        tab.h.target = pr_target(case.state)
        view.on.confirm(view.model.events[case.pick], "LGTM")
      end
      eq({ 0, 0, 0 }, { s.gh.count("submit"), #s.store.live(PR_KEY, "submissions"), #s.gh.reviews }, name)
      eq(3, #s.store.live(PR_KEY, "drafts"), name .. ": the drafts stay")
      eq(1, #n.notified, name)
      truthy(last(n.notified):find("PR #142 no longer takes", 1, true), last(n.notified))
      n.c:submit(tab.tab)
      local model = last(n.submits).model
      eq({ { "COMMENT" }, "LGTM" }, { ids(model.events, "event"), model.body }, name)
      submit(n, tab, "LGTM")
      eq({ 1, 0 }, { #s.gh.reviews, #s.store.live(PR_KEY, "drafts") }, name .. ": the Comment then posts")
    end
  end)

  it("NFR-006: a tab closed while the submission is in flight says nothing and keeps the record live", function()
    local s = shared()
    seed_three(s)
    local n = session(s)
    local tab = open_tab(n, pr_target())
    s.g.holding.submit = true
    submit(n, tab)
    tab.close()
    s.g.release("submit")
    eq({ {}, 1, 1 }, { n.notified, #s.store.live(PR_KEY, "submissions"), #s.gh.reviews })
  end)

  it("AS-026: a tab closed while its claimed review is being posted: the post completes, the record stays live, nothing is said or stored, one that did not post is in the log, and the next s settles it", function()
    for _, outcome in ipairs({ "posted", "lands", "lost", "rejected" }) do
      local s = shared()
      seed_three(s)
      s.gh.submits = { outcome }
      local n = session(s)
      local tab = open_tab(n, pr_target())
      s.g.holding.submit = true
      submit(n, tab)
      local file = vim.deepcopy(s.store.files[repo.key_string(PR_KEY)])
      eq(1, #s.store.live(PR_KEY, "submissions"), "claimed before the post")
      tab.close()
      s.g.release("submit")
      local posted = (outcome == "posted" or outcome == "lands") and 1 or 0
      eq({ posted, {}, 0 }, { #s.gh.reviews, n.notified, n.work }, outcome)
      eq(outcome == "posted" and 0 or 1, #n.logged, outcome)
      for _, line in ipairs(n.logged) do
        truthy(line:find("PR #142", 1, true) and line:find(outcome == "rejected" and "Unprocessable" or NO_ANSWER, 1, true), line)
      end
      eq(file, s.store.files[repo.key_string(PR_KEY)], outcome .. ": the stored file is as the claim left it")

      s.now = NOW + WINDOW
      local again = session(s)
      again.c:submit(open_tab(again, pr_target()).tab)
      eq({ 1, 0, 0 }, { #s.gh.reviews, #s.store.live(PR_KEY, "drafts"), #s.store.live(PR_KEY, "submissions") }, outcome)
    end
  end)

  -- Each await of a submission but the post (AS-026). `held`: the call left unanswered as the tab closes.
  -- `first`: how the post of an earlier review ended (its `pick`th event), its record live, so the press is an
  -- s past its window, in a tab of `target` when given. `answer`: how the press's own post ends (default
  -- posted). Before the close the press has sent `sends` reviews and said nothing, its one line being its end's;
  -- after it the file holds `drafts` and `records`.
  for _, case in ipairs({
    { name = "the login read of s", held = "viewer", press = "s", drafts = 3, records = 0 },
    { name = "the merge base read of s", held = "merge_base", press = "s", drafts = 3, records = 0 },
    { name = "the diff read of s", held = "diff", press = "s", drafts = 3, records = 0 },
    { name = "the login read of a confirm", held = "viewer", press = "confirm", drafts = 3, records = 0 },
    { name = "the merge base read of a confirm", held = "merge_base", press = "confirm", drafts = 3, records = 0 },
    { name = "the diff read of a confirm", held = "diff", press = "confirm", drafts = 3, records = 0 },
    { name = "its claim", held = "claim", press = "confirm", drafts = 3, records = 1 },
    { name = "its settle", held = "settle", press = "confirm", sends = 1, drafts = 0, records = 0 },
    { name = "the settle of a rejection", held = "settle", press = "confirm", answer = "rejected", sends = 1, drafts = 3, records = 0 },
    { name = "the check of my reviews", held = "my_reviews", press = "s", first = "lost", drafts = 3, records = 1 },
    { name = "the settle of a match", held = "settle", press = "s", first = "lands", drafts = 0, records = 0 },
    { name = "the login read of a replace", held = "viewer", press = "s", first = "lost", drafts = 3, records = 1 },
    { name = "the merge base read of a replace", held = "merge_base", press = "s", first = "lost", drafts = 3, records = 1 },
    { name = "the diff read of a replace", held = "diff", press = "s", first = "lost", drafts = 3, records = 1 },
    { name = "the claim of a replace", held = "claim", press = "s", first = "lost", drafts = 3, records = 1 },
    { name = "the settle of a replace", held = "settle", press = "s", first = "lost", sends = 1, drafts = 0, records = 0 },
    { name = "the settle of a rejected replace", held = "settle", press = "s", first = "lost", answer = "rejected", sends = 1, drafts = 3, records = 0 },
    { name = "the settle of an unofferable replace", held = "settle", press = "s", first = "lost", pick = 2, target = pr_target(MERGED), drafts = 3, records = 0 },
  }) do
    it("FR-034: a submission whose tab closes at " .. case.name .. " ends there: nothing is said, shown or sent, and one review is posted in the end", function()
      local s = shared()
      seed_three(s)
      local n = session(s)
      local tab = open_tab(n, pr_target())
      if case.first then
        s.gh.submits = { case.first }
        submit(n, tab, nil, case.pick)
        s.now = NOW + WINDOW
      end
      if case.target then
        tab = open_tab(n, case.target)
      end
      s.gh.submits = { case.answer }
      local choice = submit_core.allowed_events(tab.h.target, s.gh.login)[1]
      local views, notified, sends = #n.submits, #n.notified, s.gh.count("submit")
      s.g.holding[case.held] = true
      function s.objects.defer(name, deliver)
        if name == case.held then
          s.objects.held[#s.objects.held + 1] = deliver
        else
          deliver()
        end
      end
      if case.press == "s" then
        n.c:submit(tab.tab)
      else
        n.c:confirm(tab.tab, choice, "Overall fine.")
      end
      eq(1, #s.g.held + #s.objects.held, "the submission waits")
      tab.close()
      s.objects.defer = nil
      s.objects.release()
      s.g.release()
      eq({ views, notified, sends + (case.sends or 0) }, { #n.submits, #n.notified, s.gh.count("submit") })
      eq({ case.drafts, case.records }, { #s.store.live(PR_KEY, "drafts"), #s.store.live(PR_KEY, "submissions") })

      s.now = s.now + WINDOW
      local again = session(s)
      local tab2 = open_tab(again, pr_target())
      if case.records == 1 then
        again.c:submit(tab2.tab)
      elseif case.drafts > 0 then
        submit(again, tab2)
      end
      eq({ 1, 0, 0 }, { #s.gh.reviews, #s.store.live(PR_KEY, "drafts"), #s.store.live(PR_KEY, "submissions") }, "FR-042")
    end)
  end

  it("AS-027: a defect in a submission surfaces once and leaves the tab at rest, so the next s reconciles", function()
    local s = shared()
    seed_three(s)
    local n = session(s)
    local tab = open_tab(n, pr_target())
    local send = s.gh.submit_review
    s.gh.submit_review = function()
      error("gh broke")
    end
    local raised = surfaced(function()
      submit(n, tab)
    end)
    eq(1, #raised)
    truthy(raised[1]:find("gh broke", 1, true), raised[1])
    s.gh.submit_review = send
    s.now = NOW + WINDOW
    local calls = #s.gh.calls
    n.c:submit(tab.tab)
    eq({ "my_reviews", "submit" }, s.gh.ops(calls))
    eq({ 1, 0 }, { #s.gh.reviews, #s.store.live(PR_KEY, "submissions") })
  end)

  ---A review confirmed with the `pick`th event and never answered, its record live, and a tab of `target` at
  ---the end of its window, ready for a press of s.
  ---@param pick integer
  ---@param target lookout.ReviewTarget
  ---@param outcome "lost"|"lands"?  whether GitHub holds the review (default lost: it does not)
  local function past_window(pick, target, outcome)
    local s = shared()
    seed_three(s)
    s.gh.submits = { outcome or "lost" }
    local sender = session(s)
    submit(sender, open_tab(sender, pr_target()), "Typed body.", pick)
    local n = session(s)
    local tab = open_tab(n, target)
    s.now = NOW + WINDOW
    s.objects.calls = {}
    return { s = s, n = n, tab = tab, old = s.store.live(PR_KEY, "submissions")[1], from = #s.gh.calls }
  end

  it("AS-030: a replace asks submit.replacement before and after reading the diff, and claims and sends its answer for the document and clock as the read ended", function()
    local w = past_window(2, pr_target())
    local s, doc = w.s, nil
    local asks = replacement_asks(function()
      s.objects.hold = true
      w.n.c:submit(w.tab.tab)
      local a = w.tab.state:loaded().doc.drafts.a.value
      w.n.c:save(w.tab.tab, vim.tbl_extend("force", a, { body = "edited during the read" }))
      s.now = s.now + 7
      doc = w.tab.state:loaded().doc
      s.objects.release()
    end)
    eq({ { read = false, kind = "needs_placeable" }, { read = true, kind = "replace" } }, asks)
    local call = s.gh.sent()
    eq({ "my_reviews", "submit" }, s.gh.ops(w.from))
    local want = submit_core.replacement({
      target = w.tab.h.target,
      old = w.old,
      viewer = "dave",
      doc = doc,
      placeable = ok(submit_core.placeable(DIFF)),
      id = call.records[1].id,
      now = NOW + WINDOW + 7,
      submit_ms = CONFIG.timeouts.submit_ms,
    })
    eq({ want.record }, call.records, "the claimed record")
    eq(want.plan, call.plan, "the plan sent")
    eq({ "APPROVE", "edited during the read" }, { call.plan.event.event, call.plan.inline[1].body })
    eq({ 1, 0, 0 }, { #s.gh.reviews, #s.store.live(PR_KEY, "drafts"), #s.store.live(PR_KEY, "submissions") })
  end)

  it("AS-031: a record whose event the PR no longer takes is settled rejected with one warning: no diff is read, nothing posts, every draft stays", function()
    local CLOSED = { kind = "closed", closed_by = { kind = "user", login = "bob" }, closed_at = NOW - 3600 }
    for name, case in pairs({
      ["an Approve on a merged PR"] = { pick = 2, target = pr_target(MERGED) },
      ["a Request changes on a closed PR"] = { pick = 3, target = pr_target(CLOSED) },
    }) do
      local w = past_window(case.pick, case.target)
      local asks = replacement_asks(function()
        w.n.c:submit(w.tab.tab)
      end)
      eq({ { read = false, kind = "unofferable" } }, asks, name)
      eq({}, w.s.objects.calls, name)
      eq({ "my_reviews" }, w.s.gh.ops(w.from), name)
      eq({
        "lookout: the review recorded for PR #142 never reached GitHub and this PR no longer takes its event, so it was not sent; its drafts stay pending",
      }, w.n.notified, name)
      eq({ 3, 0, 0 }, { #w.s.store.live(PR_KEY, "drafts"), #w.s.store.live(PR_KEY, "submissions"), #w.s.gh.reviews }, name)
    end
  end)

  it("AS-032: a replace whose diff cannot be read reports that error once and keeps the record and the drafts; the next s replaces", function()
    local FAILED = { kind = "local_failed", op = "diff", detail = "bad object" }
    for _, case in ipairs({
      { read = "merge_base", error = FAILED },
      { read = "diff", error = FAILED },
      { read = "diff", error = { kind = "object_missing", sha = HEAD } },
    }) do
      local w = past_window(1, pr_target())
      local answer = w.s.objects.answers[case.read]
      w.s.objects.answers[case.read] = err(case.error)
      local asks = replacement_asks(function()
        w.n.c:submit(w.tab.tab)
      end)
      eq({ { read = false, kind = "needs_placeable" }, { read = true, kind = "unplaceable" } }, asks)
      eq({ "my_reviews" }, w.s.gh.ops(w.from))
      eq({ result.describe(case.error) }, w.n.notified)
      eq({ w.old }, w.s.store.live(PR_KEY, "submissions"), "the record stays live")
      eq(3, #w.s.store.live(PR_KEY, "drafts"))

      w.s.objects.answers[case.read] = answer
      w.n.c:submit(w.tab.tab)
      eq({ 1, 0 }, { #w.s.gh.reviews, #w.s.store.live(PR_KEY, "drafts") })
    end
  end)

  ---Makes `port[name]` answer `error`, reaching neither GitHub nor the file, until the function it returns is
  ---called.
  ---@param port table<string, function>
  ---@param name string
  ---@param error lookout.Error
  ---@return fun() restore
  local function failing(port, name, error)
    local real = port[name]
    port[name] = function(...)
      select(select("#", ...), ...)(err(error))
    end
    return function()
      port[name] = real
    end
  end

  ---How many drafts and submission records are live in the file, and how many reviews GitHub holds.
  local function held_in(s)
    return { drafts = #s.store.live(PR_KEY, "drafts"), records = #s.store.live(PR_KEY, "submissions"), reviews = #s.gh.reviews }
  end

  it("LC-1: an s past the window whose check of my reviews fails says so once and sends nothing; the next s posts the review once, or finds it posted", function()
    local FAILED = { kind = "fetch_failed", from = "github", op = "my_reviews", detail = "timed out" }
    for _, case in ipairs({
      { outcome = "lost", reviews = 0, next_ops = { "my_reviews", "submit" } },
      { outcome = "lands", reviews = 1, next_ops = { "my_reviews" } },
    }) do
      local w = past_window(1, pr_target(), case.outcome)
      local restore = failing(w.s.gh, "my_reviews", FAILED)
      w.n.c:submit(w.tab.tab)
      eq({ result.describe(FAILED) }, w.n.notified, case.outcome)
      eq({}, w.s.gh.ops(w.from), case.outcome .. ": a failed check is not an unmatched one")
      eq({ w.old }, w.s.store.live(PR_KEY, "submissions"), case.outcome)
      eq({ drafts = 3, records = 1, reviews = case.reviews }, held_in(w.s), case.outcome)

      restore()
      w.n.c:submit(w.tab.tab)
      eq(case.next_ops, w.s.gh.ops(w.from), case.outcome)
      eq({ drafts = 0, records = 0, reviews = 1 }, held_in(w.s), case.outcome)
    end
  end)

  it("LC-1: a replace that cannot read whom gh is logged in as says so once and keeps the record and the drafts; the next s replaces", function()
    local FAILED = { kind = "gh_unauthenticated", host = "github.com" }
    local w = past_window(1, pr_target())
    local restore = failing(w.s.gh, "viewer", FAILED)
    w.n.c:submit(w.tab.tab)
    eq({ result.describe(FAILED) }, w.n.notified)
    eq({ drafts = 3, records = 1, reviews = 0 }, held_in(w.s))
    restore()
    w.n.c:submit(w.tab.tab)
    eq({ drafts = 0, records = 0, reviews = 1 }, held_in(w.s))
  end)

  it("LC-1: a confirm whose claim fails says so once, sends nothing and keeps the drafts; the next confirm posts once", function()
    local FAILED = { kind = "local_failed", op = "store.claim", detail = "disk full" }
    local s = shared()
    seed_three(s)
    local n = session(s)
    local tab = open_tab(n, pr_target())
    local restore = failing(s.store, "claim_submission", FAILED)
    submit(n, tab)
    eq({ result.describe(FAILED) }, n.notified)
    eq(0, s.gh.count("submit"))
    eq({ drafts = 3, records = 0, reviews = 0 }, held_in(s))

    restore()
    local calls = #s.gh.calls
    submit(n, tab)
    eq({ "submit" }, s.gh.ops(calls), "no record, so nothing to check first")
    eq({ drafts = 0, records = 0, reviews = 1 }, held_in(s))
  end)

  it("LC-1: a replace whose claim fails says so once, sends nothing and keeps the old record and the drafts; the next s replaces and posts once", function()
    local FAILED = { kind = "local_failed", op = "store.claim", detail = "disk full" }
    local w = past_window(1, pr_target())
    local restore = failing(w.s.store, "claim_submission", FAILED)
    w.n.c:submit(w.tab.tab)
    eq({ result.describe(FAILED) }, w.n.notified)
    eq({ "my_reviews" }, w.s.gh.ops(w.from), "checked, nothing sent")
    eq({ w.old }, w.s.store.live(PR_KEY, "submissions"))
    eq({ drafts = 3, records = 1, reviews = 0 }, held_in(w.s))

    restore()
    local calls = #w.s.gh.calls
    w.n.c:submit(w.tab.tab)
    eq({ "my_reviews", "submit" }, w.s.gh.ops(calls))
    eq({ drafts = 0, records = 0, reviews = 1 }, held_in(w.s))
  end)

  ---Runs `other` just before `store`'s next claim, as another session writing the file first would.
  local function beaten(store, other)
    local claim = store.claim_submission
    store.claim_submission = function(...)
      store.claim_submission = claim
      other()
      return claim(...)
    end
  end

  it("LC-1: a replace beaten by another session's edit of a draft says that the drafts changed and nothing was sent; the next s sends them as they are now", function()
    local w = past_window(1, pr_target())
    beaten(w.s.store, function()
      w.s.store.seed(PR_KEY, { { kind = "put_draft", draft = line_draft("a", 3, "edited elsewhere") } })
    end)
    w.n.c:submit(w.tab.tab)
    eq({ "lookout: the drafts changed in another session before the review was sent, so nothing was sent; s asks GitHub about it again, then sends them as they are now" }, w.n.notified)
    eq({ "my_reviews" }, w.s.gh.ops(w.from))
    eq({ drafts = 3, records = 1, reviews = 0 }, held_in(w.s))
    w.n.c:submit(w.tab.tab)
    eq({ drafts = 0, records = 0, reviews = 1 }, held_in(w.s))
    eq("edited elsewhere", w.s.gh.reviews[1].plan.inline[1].body)
  end)

  it("LC-1: a replace that finds its record settled by another session says so and sends nothing; the next s opens the view", function()
    local w = past_window(1, pr_target())
    beaten(w.s.store, function()
      w.s.store.settle_submission(PR_KEY, { kind = "rejected", record_id = w.old.id }, function() end)
    end)
    w.n.c:submit(w.tab.tab)
    eq({ "lookout: another session settled the recorded review meanwhile, so nothing was sent; s shows the drafts still pending" }, w.n.notified)
    eq({ "my_reviews" }, w.s.gh.ops(w.from))
    w.n.c:submit(w.tab.tab)
    eq({ 1, 1 }, { #w.n.submits, #w.n.notified })
  end)

  it("LC-1: a replace beaten by another session's replace names that one's window", function()
    local w = past_window(1, pr_target())
    local other = other_record(NOW + WINDOW, NOW + 2 * WINDOW)
    beaten(w.s.store, function()
      w.s.store.claim(PR_KEY, { kind = "replace", expected_id = w.old.id, record = other })
    end)
    w.n.c:submit(w.tab.tab)
    eq({ unknown_line(NOW + 2 * WINDOW) }, w.n.notified)
    eq({ { "my_reviews" }, { other } }, { w.s.gh.ops(w.from), w.s.store.live(PR_KEY, "submissions") })
  end)

  it("LC-1: a rejection whose settle fails says both in one line and keeps the record; the next s asks GitHub before anything else", function()
    local FAILED = { kind = "local_failed", op = "store.settle", detail = "disk full" }
    local s = shared()
    seed_three(s)
    s.gh.submits = { "rejected" }
    local n = session(s)
    local tab = open_tab(n, pr_target())
    local restore = failing(s.store, "settle_submission", FAILED)
    submit(n, tab)
    eq(1, #n.notified)
    for _, part in ipairs({ "line must be part of the diff", result.reason(FAILED), "s asks GitHub about it again first" }) do
      truthy(n.notified[1]:find(part, 1, true), n.notified[1])
    end
    eq({ drafts = 3, records = 1, reviews = 0 }, held_in(s))
    restore()
    local calls = #s.gh.calls
    n.c:submit(tab.tab)
    eq({ "my_reviews" }, s.gh.ops(calls))
  end)

  it("LC-1: an unofferable replace whose settle fails says both in one line and keeps the record and the drafts", function()
    local FAILED = { kind = "local_failed", op = "store.settle", detail = "disk full" }
    local w = past_window(2, pr_target(MERGED))
    local restore = failing(w.s.store, "settle_submission", FAILED)
    w.n.c:submit(w.tab.tab)
    eq(1, #w.n.notified)
    for _, part in ipairs({ "never reached GitHub", result.reason(FAILED) }) do
      truthy(w.n.notified[1]:find(part, 1, true), w.n.notified[1])
    end
    eq({ drafts = 3, records = 1, reviews = 0 }, held_in(w.s))
    restore()
    w.n.c:submit(w.tab.tab)
    eq({ drafts = 3, records = 0, reviews = 0 }, held_in(w.s))
  end)

  describe("the typed review body", function()
    local FAILED = { kind = "local_failed", op = "any", detail = "disk full" }

    ---The body the next s opens its view with.
    local function offered(n, tab)
      local before = #n.submits
      n.c:submit(tab.tab)
      eq(before + 1, #n.submits, "the submit view opened")
      return last(n.submits).model.body
    end

    it("is offered again after a confirm that sent nothing: a failed login, diff or claim, a lost claim, a rejection", function()
      for name, case in pairs({
        login = { port = function(s) return s.gh, "viewer" end, fresh = true },
        diff = { port = function(s) return s.objects.answers, "diff" end },
        claim = { port = function(s) return s.store, "claim_submission" end },
        ["lost claim"] = { beat = true },
        rejection = { outcome = "rejected" },
      }) do
        local s = shared()
        seed_three(s)
        s.gh.submits = { case.outcome }
        local n = session(s)
        local tab = open_tab(n, pr_target())
        local restore = function() end
        if case.port then
          local port, call = case.port(s)
          if call == "diff" then
            local real = port.diff
            port.diff = function()
              return err(FAILED)
            end
            restore = function()
              port.diff = real
            end
          else
            restore = failing(port, call, FAILED)
          end
        elseif case.beat then
          beaten(s.store, function()
            s.store.seed(PR_KEY, { { kind = "put_draft", draft = line_draft("a", 3, "edited elsewhere") } })
          end)
        end
        n.c:confirm(tab.tab, submit_core.allowed_events(pr_target(), "dave")[1], "Long typed body.")
        restore()
        eq(0, #s.gh.reviews, name)
        eq("Long typed body.", offered(n, tab), name)
      end
    end)

    it("is offered again after a cancel, as the view reported it, and is empty at first", function()
      local s = shared()
      local n = session(s)
      local tab = open_tab(n, pr_target())
      eq("", offered(n, tab))
      last(n.submits).on.cancel("half a thought")
      eq("half a thought", offered(n, tab))
      last(n.submits).on.cancel("")
      eq("", offered(n, tab), "discarded")
    end)

    it("is dropped once a review holding it is posted, answered at once or found by the next s", function()
      for _, outcome in ipairs({ "posted", "lands" }) do
        local s = shared()
        seed_three(s) -- one draft goes into the body, after the typed text
        s.gh.submits = { outcome }
        local n = session(s)
        local tab = open_tab(n, pr_target())
        submit(n, tab, "Typed body.")
        if outcome == "lands" then
          n.c:submit(tab.tab)
        end
        eq({ 1, "" }, { #s.gh.reviews, offered(n, tab) }, outcome)
      end
    end)

    it("outlives another session's review: posting that one does not drop it", function()
      local s = shared()
      seed_three(s)
      local n = session(s)
      local tab = open_tab(n, pr_target())
      n.c:submit(tab.tab)
      local view = last(n.submits)
      local peer = session(s)
      s.gh.submits = { "lands" }
      submit(peer, open_tab(peer, pr_target()), "From the peer.")
      view.on.confirm(view.model.events[1], "Mine, unsent.")
      eq(1, s.gh.count("submit"))
      n.c:submit(tab.tab) -- finds and settles the peer's
      eq({ 1, {} }, { #s.gh.reviews, s.store.live(PR_KEY, "submissions") })
      eq("Mine, unsent.", offered(n, tab))
    end)
  end)

  it("an s whose diff is read only after an earlier s's view was confirmed opens no second view", function()
    local s = shared()
    seed_three(s)
    local n = session(s)
    local tab = open_tab(n, pr_target())
    n.c:submit(tab.tab)
    local view = last(n.submits)
    s.objects.hold = true
    n.c:submit(tab.tab)
    s.g.holding.submit = true
    view.on.confirm(view.model.events[1], "Once.")
    s.objects.release()
    eq({ 1, 1 }, { #n.submits, s.gh.count("submit") })
    s.g.release("submit")
    eq(1, #s.gh.reviews)
  end)

  it("LC-1: a posted review whose settle fails says that it was posted and that s finishes it, and keeps the record and the drafts; the next s, inside the window or past it, settles it without a second submit", function()
    local FAILED = { kind = "local_failed", op = "store.settle", detail = "disk full" }
    for _, later in ipairs({ 2, WINDOW }) do
      local s = shared()
      seed_three(s)
      local n = session(s)
      local tab = open_tab(n, pr_target())
      local restore = failing(s.store, "settle_submission", FAILED)
      submit(n, tab)
      eq({ ("lookout: the review on PR #142 was posted, but its record could not be settled (%s); s finishes it, posting nothing"):format(result.reason(FAILED)) }, n.notified)
      eq({ drafts = 3, records = 1, reviews = 1 }, held_in(s))

      restore()
      s.now = NOW + later
      local calls, views = #s.gh.calls, #n.submits
      n.c:submit(tab.tab)
      eq({ "my_reviews" }, s.gh.ops(calls), "no second submit")
      eq({ 2, "lookout: the review on PR #142 was posted", views }, { #n.notified, last(n.notified), #n.submits }, "no submit view opens")
      eq({ drafts = 0, records = 0, reviews = 1 }, held_in(s))
    end
  end)

  it("FR-057: a reload that brings another session's live record makes s reconcile instead of opening the view", function()
    local s = shared()
    seed_three(s)
    local n = session(s)
    local tab = open_tab(n, pr_target())
    local other = other_record(NOW, NOW + WINDOW)
    s.store.claim(PR_KEY, { kind = "new", record = other })
    tab.reload()
    local views, calls = #n.submits, #s.gh.calls
    n.c:submit(tab.tab)
    eq(views, #n.submits)
    eq({ "my_reviews" }, s.gh.ops(calls))
  end)

  it("LC-1: a confirm while the tab holds another session's live record claims and sends nothing and names when it may retry", function()
    local s = shared()
    seed_three(s)
    local n = session(s)
    local tab = open_tab(n, pr_target())
    n.c:submit(tab.tab)
    local view = last(n.submits)
    local other = other_record(NOW, NOW + WINDOW)
    s.store.claim(PR_KEY, { kind = "new", record = other })
    tab.reload()
    local claims = 0
    local claim = s.store.claim_submission
    function s.store.claim_submission(...)
      claims = claims + 1
      return claim(...)
    end
    local calls = #s.gh.calls
    view.on.confirm(view.model.events[1], "mine")
    eq({ 0, {} }, { claims, s.gh.ops(calls) }, "no claim, no query, no send")
    eq({ unknown_line(NOW + WINDOW) }, n.notified)
    n.c:submit(tab.tab)
    eq({ "my_reviews" }, s.gh.ops(calls), "the next s reconciles the other record")
  end)

  it("FR-054: a PR with no node id is refused locally on s, on confirm and on a replace past the window: nothing is claimed or sent", function()
    ---The PR target with its node id gone, as a PrCore GitHub answered without one.
    local function idless()
      local target = pr_target()
      target.pr.id = nil
      return target
    end
    local refused = result.describe(submit_core.review_at(idless().pr, "dave").error)
    truthy(refused:find("no GitHub node id", 1, true), refused)

    local s = shared()
    seed_three(s)
    local n = session(s)
    local target = idless()
    local tab = open_tab(n, target)
    local claims = 0
    local claim = s.store.claim_submission
    function s.store.claim_submission(...)
      claims = claims + 1
      return claim(...)
    end
    local calls = #s.gh.calls
    n.c:submit(tab.tab)
    eq({ 0, { refused } }, { #n.submits, n.notified }, "s opens no submit view and says why")
    n.c:confirm(tab.tab, submit_core.allowed_events(target, "dave")[1], "Overall fine.")
    eq({ refused, refused }, n.notified, "confirm says why too")
    eq({ 0, {} }, { claims, vim.tbl_filter(function(op)
      return op ~= "viewer"
    end, s.gh.ops(calls)) }, "no claim and no GitHub call past the viewer's login")
    eq({ 3, 0 }, { #s.store.live(PR_KEY, "drafts"), #s.store.live(PR_KEY, "submissions") })

    -- A record whose outcome was lost, found unmatched past its window by a session whose PR has no id.
    s.gh.submits = { "lost" }
    local sender = session(s)
    submit(sender, open_tab(sender, pr_target()))
    local late = session(s)
    local late_tab = open_tab(late, idless())
    s.now = NOW + WINDOW
    calls = #s.gh.calls
    late.c:submit(late_tab.tab)
    eq({ "my_reviews" }, vim.tbl_filter(function(op)
      return op ~= "viewer"
    end, s.gh.ops(calls)), "checked, nothing sent")
    eq({ refused }, late.notified)
    eq({ 3, 1 }, { #s.store.live(PR_KEY, "drafts"), #s.store.live(PR_KEY, "submissions") }, "the record stays live")
    calls = #s.gh.calls
    late.c:submit(late_tab.tab)
    eq({ "my_reviews" }, s.gh.ops(calls), "the refused replace left the submission idle: s checks again")
  end)

  it("FR-054: random interleavings of two sessions' presses, answers, clock steps, restarts and edits land each draft version at most once and lose none", function()
    local OPS = { "s", "confirm", "release", "clock", "restart", "edit", "reload" }
    local OUTCOMES = { "posted", "lost", "lands", "rejected" }
    property(30, function(rand)
      local steps = {}
      for i = 1, 30 do
        steps[i] = { op = OPS[rand(#OPS)], who = rand(2), x = rand(), y = rand() }
      end
      -- The outcomes picked for timed-out and finally drained submits come from the case too, so a printed
      -- failing case replays on its own.
      local draws = {}
      for i = 1, 60 do
        draws[i] = rand()
      end
      return { steps = steps, draws = draws }
    end, function(case)
      local steps, drawn = case.steps, 0
      ---The case's next draw in [0, 1), cycling.
      local function draw()
        drawn = drawn % #case.draws + 1
        return case.draws[drawn]
      end
      local s = shared()
      seed_three(s)
      local versions = { a = "draft at 3", b = "draft at 8", c = "draft at 12" }
      s.g.holding.submit, s.g.holding.my_reviews = true, true
      local pick
      s.gh.decide = function()
        return OUTCOMES[pick]
      end
      local ns, tabs, views = {}, {}, {}
      for i = 1, 2 do
        ns[i] = session(s)
        tabs[i] = open_tab(ns[i], pr_target())
      end
      local edits, bodies = 0, 0
      ---A held submit is answered by its client's timeout (submit_ms) at the latest, before time moves on.
      local function time_out_sends(until_now)
        s.g.release("submit", function(h)
          if h.meta.called_at + CONFIG.timeouts.submit_ms / 1000 < until_now then
            pick = 2 + math.floor(draw() * 2) -- lost or lands
            return true
          end
          return false
        end)
      end
      for _, st in ipairs(steps) do
        local n, tab = ns[st.who], tabs[st.who]
        if st.op == "s" then
          local before = #n.submits
          n.c:submit(tab.tab)
          if #n.submits > before then
            views[st.who] = last(n.submits)
          end
        elseif st.op == "confirm" and views[st.who] then
          local view = views[st.who]
          views[st.who] = nil
          bodies = bodies + 1
          view.on.confirm(view.model.events[1], "body " .. bodies)
        elseif st.op == "release" then
          pick = 1 + math.floor(st.x * #OUTCOMES)
          s.g.release_one()
        elseif st.op == "clock" then
          local to = s.now + math.floor(st.x * 60)
          time_out_sends(to)
          s.now = to
        elseif st.op == "restart" then
          tab.close()
          ns[st.who] = session(s)
          tabs[st.who] = open_tab(ns[st.who], pr_target())
          views[st.who] = nil
        elseif st.op == "edit" then
          local items, live = tab.state:loaded().doc.drafts, {}
          for id, item in pairs(items) do
            if not item.deleted then
              live[#live + 1] = id
            end
          end
          table.sort(live)
          local id = live[1 + math.floor(st.y * #live)]
          if id then
            edits = edits + 1
            versions[id] = "edit " .. edits
            n.c:save(tab.tab, vim.tbl_extend("force", items[id].value, { body = versions[id] }))
          end
        elseif st.op == "reload" then
          tab.reload()
        end
      end
      for _ = 1, 50 do
        pick = 1 + math.floor(draw() * #OUTCOMES)
        if not s.g.release_one() then
          break
        end
      end
      eq({}, s.g.held, "everything answered")

      local landed = {} ---@type table<string, integer>
      for _, review in ipairs(s.gh.reviews) do
        local plan = review.plan
        for _, t in ipairs(plan.inline) do
          local d = s.store.files[repo.key_string(PR_KEY)].drafts[t.draft_id]
          local key = t.draft_id .. "=" .. t.body
          landed[key] = (landed[key] or 0) + 1
          truthy(d ~= nil, "a sent draft was stored")
        end
        for _, d in ipairs(plan.to_body) do
          local key = d.id .. "=" .. d.body
          landed[key] = (landed[key] or 0) + 1
        end
      end
      for key, count in pairs(landed) do
        eq(1, count, "landed more than once: " .. key)
      end
      local live = {}
      for _, d in ipairs(s.store.live(PR_KEY, "drafts")) do
        live[d.id] = d.body
      end
      for id, body in pairs(versions) do
        truthy(live[id] == body or landed[id .. "=" .. body], ("draft %s's last version %q is neither pending nor posted"):format(id, body))
      end
    end)
  end)
end)

-- Local notes ---------------------------------------------------------------------------------------------------

---The live notes the store holds for `key`, by id.
local function notes_by_id(s, key)
  local out = {}
  for _, note in ipairs(s.store.live(key, "notes")) do
    out[note.id] = note
  end
  return out
end

---A one-line note on PATH, written at the commit `at`, or on the working tree when nil.
local function line_note(id, line, body, at)
  local rev = at and { kind = "commit", sha = at } or { kind = "worktree" }
  return { kind = "lines", id = id, path = PATH, rev = rev, range = { first = line, last = line }, snapshot = { OLD_LINES[line] }, body = body }
end

local function seed_notes(s, key, list)
  s.store.seed(key, vim.tbl_map(function(note)
    return { kind = "put_note", note = note }
  end, list))
end

---y in `tab`: what the unnamed register then holds.
local function copy(n, tab)
  vim.fn.setreg('"', "")
  n.c:copy_notes(tab.tab)
  return vim.fn.getreg('"')
end

describe("copy_notes", function()
  local KEY = repo.review_key(SINCE_TARGET)

  it("FR-107: y copies every note as markdown; a note on moved lines is copied and stored at its new line, an outdated one quotes its original code", function()
    local s = shared()
    seed_notes(s, KEY, {
      line_note("n1", 3, "moved note", OLD),
      line_note("n2", 7, "gone note", OLD),
      { kind = "file", id = "n3", path = PATH, rev = { kind = "commit", sha = HEAD }, body = "file note" },
    })
    local n = session(s)
    local tab = open_tab(n, SINCE_TARGET, { at = { n1 = drifted(5), n2 = CHANGED } })
    eq("src/a.lua\nfile note\n\nsrc/a.lua:5\n```\nl3\n```\nmoved note\n\nsrc/a.lua:7\n```\nl7\n```\ngone note", copy(n, tab))
    local stored = notes_by_id(s, KEY)
    eq({ { first = 5, last = 5 }, { kind = "commit", sha = HEAD } }, { stored.n1.range, stored.n1.rev }, "the move written back")
    eq(line_note("n2", 7, "gone note", OLD), stored.n2, "an outdated note keeps its range")
    eq({ "lookout: copied 3 local notes as markdown" }, n.notified, "a note outdated because its code changed is not counted as unreadable")
    eq({}, s.objects.calls, "Comments reads no file to place them")
  end)

  it("FR-107: y copies a note whose drift cannot be read as outdated, at the lines it was written on, writes nothing back and says how many could not be placed", function()
    local s = shared()
    seed_notes(s, KEY, { line_note("n1", 3, "moved note", OLD), line_note("n2", 2, "lost note", GONE) })
    local n = session(s)
    local tab = open_tab(n, SINCE_TARGET, { at = { n1 = drifted(5), n2 = UNREADABLE } })
    eq("src/a.lua:2\n```\nl2\n```\nlost note\n\nsrc/a.lua:5\n```\nl3\n```\nmoved note", copy(n, tab))
    local stored = notes_by_id(s, KEY)
    eq(line_note("n2", 2, "lost note", GONE), stored.n2, "nothing written back for it")
    eq({ first = 5, last = 5 }, stored.n1.range, "the readable move still written back")
    eq({
      ("lookout: copied 2 local notes as markdown; 1 could not be placed on commit %s (its code could not be read), so it is copied as outdated, at the lines it was written on"):format(HEAD:sub(1, 7)),
    }, n.notified)
  end)

  it("FR-107: y counts every note whose drift cannot be read in one warning, and writes none of them back", function()
    local s = shared()
    seed_notes(s, KEY, { line_note("n1", 2, "lost", GONE), line_note("n2", 3, "lost too", GONE), line_note("n3", 7, "rewritten", OLD) })
    local n = session(s)
    local tab = open_tab(n, SINCE_TARGET, { at = { n1 = UNREADABLE, n2 = UNREADABLE, n3 = CHANGED } })
    local file = vim.deepcopy(s.store.files[repo.key_string(KEY)])
    s.g.holding.save = true
    eq("src/a.lua:2\n```\nl2\n```\nlost\n\nsrc/a.lua:3\n```\nl3\n```\nlost too\n\nsrc/a.lua:7\n```\nl7\n```\nrewritten", copy(n, tab))
    eq({
      ("lookout: copied 3 local notes as markdown; 2 could not be placed on commit %s (their code could not be read), so they are copied as outdated, at the lines they were written on"):format(HEAD:sub(1, 7)),
    }, n.notified)
    eq({ 0, file }, { #s.g.held, s.store.files[repo.key_string(KEY)] }, "no save")
  end)

  it("FR-107: y in a branch review copies its notes at their stored lines, which follow the working tree, and writes nothing back", function()
    local s = shared()
    local key = repo.review_key(BRANCH_TARGET)
    seed_notes(s, key, { line_note("n1", 3, "on the tree") })
    local n = session(s)
    local tab = open_tab(n, BRANCH_TARGET, { at = { n1 = drifted(3) } })
    eq("src/a.lua:3\n```\nl3\n```\non the tree", copy(n, tab))
    eq(line_note("n1", 3, "on the tree"), notes_by_id(s, key).n1)
    eq({ "lookout: copied 1 local note as markdown" }, n.notified)
  end)

  it("FR-107: y copies the notes the document holds once they are placed: one deleted meanwhile is neither copied nor stored again", function()
    local s = shared()
    seed_notes(s, KEY, { line_note("n1", 3, "deleted", OLD), line_note("n2", 4, "kept", OLD) })
    local n = session(s)
    local tab = open_tab(n, SINCE_TARGET, { at = { n1 = drifted(5), n2 = drifted(6) } })
    s.g.holding.placed = true
    eq("", copy(n, tab), "nothing copied before the notes are placed")
    n.c:discard(tab.tab, "n1")
    s.g.release("placed")
    eq("src/a.lua:6\n```\nl4\n```\nkept", vim.fn.getreg('"'))
    eq({ "n2" }, vim.tbl_keys(notes_by_id(s, KEY)))
  end)

  it("NFR-006: a tab closed while y waits on its placements copies and says nothing", function()
    local s = shared()
    seed_notes(s, KEY, { line_note("n1", 3, "moved note", OLD) })
    local n = session(s)
    local tab = open_tab(n, SINCE_TARGET, { at = { n1 = drifted(5) } })
    s.g.holding.placed = true
    copy(n, tab)
    truthy(#s.g.held > 0, "y waits on the placements")
    tab.close()
    s.g.release("placed")
    eq("", vim.fn.getreg('"'))
    eq({}, n.notified)
    eq(line_note("n1", 3, "moved note", OLD), notes_by_id(s, KEY).n1)
  end)

  it("FR-058: y with no notes says so and leaves the register as it is", function()
    local s = shared()
    local n = session(s)
    local tab = open_tab(n, COMMIT_TARGET)
    vim.fn.setreg('"', "stale")
    n.c:copy_notes(tab.tab)
    eq({ "stale", { "lookout: no local notes to copy" } }, { vim.fn.getreg('"'), n.notified })
  end)
end)

-- One owner of where items stand (over the real Placements) -----------------------------------------------------

describe("the tab's Placements", function()
  local PR_SPAN = { kind = "pr", base = MB, head = HEAD, pr = { number = PR, base_oid = BASE } }
  local COMMITS_SPAN = { kind = "commits", base = OLD, head = HEAD }

  ---Asks as Review's panel does: the first line of each item placed on lines, once answered.
  local function panel(tab)
    local lines = {}
    tab.placements:placed(function(p)
      for _, item in ipairs(vim.list_extend(vim.list_slice(p.drafts), p.notes)) do
        lines[(item.draft or item.note).id] = item.relocation.range and item.relocation.range.first or "outdated"
      end
    end)
    return lines
  end

  ---How many times PATH was read at OLD, where the items were written.
  local function reads(s)
    return #vim.tbl_filter(function(c)
      return c.args[1] == OLD
    end, s.objects.named("show"))
  end

  ---Three drafts and two notes written at OLD, in the review of `key`.
  local function seed_five(s, key)
    s.store.seed(key, vim.tbl_map(function(d)
      return { kind = "put_draft", draft = d }
    end, { line_draft("d1", 3, "moves", OLD), line_draft("d2", 8, "moves too", OLD), line_draft("d3", 7, "rewritten", OLD) }))
    seed_notes(s, key, { line_note("n1", 4, "moves", OLD), line_note("n2", 7, "rewritten", OLD) })
  end

  local PLACED = { d1 = 5, d2 = 10, d3 = "outdated", n1 = 6, n2 = "outdated" }

  it("AS-015: 3 drafts and 2 notes written at one commit stand alike in the panel, the signs and y, from one read of how the file changed", function()
    local s = shared()
    seed_five(s, PR_KEY)
    s.gh.list = {}
    local n = session(s)
    local tab = open_tab(n, pr_target(), { span = PR_SPAN })
    eq(PLACED, panel(tab))
    eq({ { line = 5, state = "pending" }, { line = 10, state = "pending" } }, signs_of(n, tab))
    eq(1, reads(s), "one read for the panel and the signs")

    -- No one review shows both: a PR's draws signs but its y places nothing, and a catch-up's y places its
    -- notes but it draws no signs. So the same five are stored again, in a catch-up, for y.
    s = shared()
    seed_five(s, repo.review_key(SINCE_TARGET))
    n = session(s)
    tab = open_tab(n, SINCE_TARGET, { span = COMMITS_SPAN })
    eq(PLACED, panel(tab))
    eq("src/a.lua:6\n```\nl4\n```\nmoves\n\nsrc/a.lua:7\n```\nl7\n```\nrewritten", copy(n, tab))
    eq(1, reads(s), "one read for the panel and y")
  end)

  it("AS-016: the panel and y asking while the item drift's read is still out both get its one answer", function()
    local s = shared()
    seed_notes(s, repo.review_key(SINCE_TARGET), { line_note("n1", 3, "moves", OLD) })
    s.objects.hold = true
    local n = session(s)
    local tab = open_tab(n, SINCE_TARGET, { span = COMMITS_SPAN })
    local lines = panel(tab)
    eq("", copy(n, tab))
    eq({}, lines)
    eq(1, reads(s), "y joined the panel's read")
    s.objects.release()
    eq({ n1 = 5 }, lines)
    eq("src/a.lua:5\n```\nl3\n```\nmoves", vim.fn.getreg('"'))
    eq(1, reads(s), "no second read")
  end)
end)
