-- Comments (AD-1, AD-5, AD-6, AD-20, AD-24; LC-1; FR-039, FR-050 to FR-058, FR-102, FR-105, FR-107): drafts,
-- threads, refused replies, local notes and the submission. Driven through Comments.new over in-memory
-- collaborators: a fake ObjectStore whose reads answer from tables, a fake CommentsGhPort that keeps
-- GitHub's threads and reviews, recording views, and the real ReviewState over an in-memory StorePort
-- whose claims and settles are core/review_doc's on one shared file, so two sessions (two Comments, each
-- with its own tab) race over one review exactly as two Neovims do. Every fake answers synchronously
-- unless a test holds it, so each call has finished by the time it returns.

local Comments = require("lookout.orchestrator.comments")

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
    cb(ok(outcome))
  end
  function st.settle_submission(key, x, cb)
    local doc = review_doc.settle(file(key), x, stamp())
    st.files[repo.key_string(key)] = doc
    cb(ok({ doc = doc }))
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

local STATE_OF = { COMMENT = "COMMENTED", APPROVE = "APPROVED", REQUEST_CHANGES = "CHANGES_REQUESTED" }

---GitHub: its threads, its reviews (a review lands when a submit answers posted or lands), and every call.
local function fake_gh(s)
  local gh = { calls = {}, list = threads(), reviews = {}, login = "dave", refuse = {}, submits = {} }
  local function log(op, args)
    gh.calls[#gh.calls + 1] = vim.tbl_extend("force", { op = op }, args or {})
  end
  function gh.ops(from)
    local out = {}
    for i = (from or 0) + 1, #gh.calls do
      out[#out + 1] = gh.calls[i].op
    end
    return out
  end
  function gh.count(op)
    return #vim.tbl_filter(function(c)
      return c.op == op
    end, gh.calls)
  end
  function gh.viewer(cb)
    log("viewer")
    cb(ok(gh.login))
  end
  function gh.threads(n, cb)
    log("threads", { n = n })
    s.g.run("threads", function()
      cb(ok(vim.deepcopy(gh.list)))
    end)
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
    local seen = vim.deepcopy(gh.reviews) -- GitHub's state as the query starts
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
      cb(err({ kind = "submit_unknown", pr = plan.pr }))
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

---One Neovim: its Comments and recording views.
local function session(s)
  s.sessions = s.sessions + 1
  local me = s.sessions
  local n = { s = s, notified = {}, logged = {}, hovers = 0, work = 0, ids = 0, composers = {}, shown = {}, peeks = {}, submits = {}, signs = {} }
  n.view = {
    composer = {
      open = function(model, at, on)
        n.composers[#n.composers + 1] = { model = model, at = at, on = on }
      end,
    },
    thread = {
      show = function(tab, model, on)
        n.shown[#n.shown + 1] = { tab = tab, model = model, on = on }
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

---A review tab of `target` in session `n`: the real ReviewState over the shared store, loaded, then
---handed to Comments as Review's on_open does.
local function open_tab(n, target)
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
  tab.h = {
    tab = s.tabs,
    target = target,
    state = state,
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

  it("FR-053: a draft written at an older head follows moved lines; changed lines and an unreadable drift leave it outdated, never anchored at its stored lines", function()
    local s = shared()
    seed_drafts(s, {
      line_draft("moved", 3, "follows", OLD), -- old 3 is head 5
      line_draft("changed", 7, "rewritten", OLD), -- old 7 was rewritten
      line_draft("unreadable", 2, "lost commit", GONE), -- its commit cannot be read: no drift
    })
    local n = session(s)
    local tab = open_tab(n, pr_target())
    eq({ { line = 4, state = "open" }, { line = 5, state = "pending" }, { line = 9, state = "resolved" } }, signs_of(n, tab))
  end)

  it("FR-053: an unreadable drift is reported once, kept outdated until R, then read again and the draft placed", function()
    local s = shared()
    seed_drafts(s, { line_draft("lost", 3, "lost commit", GONE) })
    local n = session(s)
    local tab = open_tab(n, pr_target())
    eq({ { line = 4, state = "open" }, { line = 9, state = "resolved" } }, signs_of(n, tab), "outdated: no pending sign")
    eq(1, #n.notified, vim.inspect(n.notified))
    truthy(n.notified[1]:find(PATH, 1, true) and n.notified[1]:find(GONE:sub(1, 7), 1, true), n.notified[1])
    truthy(n.notified[1]:find("outdated", 1, true), n.notified[1])
    local needs = #s.objects.needs
    n.c:save(tab.tab, line_draft("other", 10, "a save fans out"))
    eq(1, #n.notified, "a fan-out before R neither reads it again nor says it again")
    eq(needs, #s.objects.needs, "nothing read for it before R")
    tab.reload()
    eq(2, #n.notified, "R read it again, and it failed again")
    s.objects.files[GONE] = { [PATH] = OLD_LINES }
    tab.reload()
    eq(2, #n.notified, "read at last: nothing to say")
    eq({ { line = 4, state = "open" }, { line = 5, state = "pending" }, { line = 9, state = "resolved" }, { line = 10, state = "pending" } }, signs_of(n, tab))
  end)

  it("FR-053: a LEFT draft written at an older head follows the drift between the two merge bases, and is outdated when a merge base cannot be read", function()
    local s = shared()
    local OLD_MB = sha(0x5)
    -- The base the draft's head was diffed against lacked the loaded merge base's first two lines.
    s.objects.files[OLD_MB] = { [PATH] = vim.list_slice(OLD_LINES, 3) }
    s.objects.bases[BASE .. "|" .. OLD] = OLD_MB
    local asked = {}
    local reads = s.objects.reads
    function s.objects:reads(want)
      local r = reads(self, want)
      return {
        show = function(rev, path, cb)
          asked[#asked + 1] = "show " .. rev
          r.show(rev, path, cb)
        end,
        merge_base = function(a, b, cb)
          asked[#asked + 1] = "merge_base " .. b
          r.merge_base(a, b, cb)
        end,
        diff = r.diff,
      }
    end
    local left = { kind = "line", id = "left", path = PATH, side = "LEFT", commit = OLD, line = 1, snapshot = { "l3" }, body = "on the base" }
    seed_drafts(s, { left })
    local n = session(s)
    open_tab(n, pr_target())
    eq({ "merge_base " .. OLD, "merge_base " .. HEAD, "show " .. OLD_MB, "show " .. MB }, asked, "both merge bases, never a head file")
    eq({}, n.notified, "the drift read: nothing to say")

    local s2 = shared()
    s2.objects.bases[BASE .. "|" .. OLD] = nil -- the draft's merge base cannot be read
    seed_drafts(s2, { left })
    local n2 = session(s2)
    open_tab(n2, pr_target())
    eq(1, #n2.notified, vim.inspect(n2.notified))
    truthy(n2.notified[1]:find("outdated", 1, true), n2.notified[1])
  end)

  it("FR-050: R re-reads the threads and places the drafts on the new head", function()
    local s = shared()
    seed_drafts(s, { line_draft("d1", 3, "mine", OLD) })
    s.gh.list = {}
    local n = session(s)
    local tab = open_tab(n, pr_target(OPEN, { head_oid = OLD }))
    eq({ { line = 3, state = "pending" } }, signs_of(n, tab))
    s.gh.list = threads()
    tab.h.target = pr_target()
    tab.reload()
    eq(2, s.gh.count("threads"))
    eq({ { line = 4, state = "open" }, { line = 5, state = "pending" }, { line = 9, state = "resolved" } }, signs_of(n, tab))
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

  it("AS-068: a comment in a branch review is a local note on the working tree, its code from the buffer", function()
    local s = shared()
    local n = session(s)
    local tab = open_tab(n, BRANCH_TARGET)
    comment(n, tab, 2, 2, { "x", "y", "z" }).on.save({ "why y?" })
    local note = s.store.live(repo.review_key(BRANCH_TARGET), "notes")[1]
    eq({ { kind = "worktree" }, { "y" }, "why y?" }, { note.rev, note.snapshot, note.body })
    eq({}, s.objects.needs, "no object read for the working tree")
  end)

  it("AS-046: <CR> edits an outdated draft; C turns it into a file-level draft with the same id; :q! there keeps it", function()
    local s = shared()
    seed_drafts(s, { line_draft("old7", 7, "was here", OLD) })
    local n = session(s)
    local tab = open_tab(n, pr_target())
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
    eq({ kind = "empty" }, model.reply)
    eq(2, #model.thread.comments)
    eq(2, #tab.state:threads()[1].comments, "the state holds the reply")
    eq(1, n.work)
    eq({}, s.store.live(PR_KEY, "drafts"), "a reply is no draft")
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
    eq({ kind = "empty" }, last(again.shown).model.reply)
    eq({}, s.store.live(PR_KEY, "refused"))
    eq(0, n.work, "a refused reply is no review work")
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

  it("NFR-006: a tab closed while a reply is in flight draws and says nothing", function()
    local s = shared()
    s.gh.refuse.reply = "locked"
    local n = session(s)
    local tab = open_tab(n, pr_target())
    n.c:open_thread(tab.tab, "PRRT_open")
    local shown = #n.shown
    s.g.holding.reply = true
    last(n.shown).on.send("late")
    tab.close()
    s.g.release("reply")
    eq({ shown, {} }, { #n.shown, n.notified })
    eq({}, s.store.live(PR_KEY, "refused"))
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
  return { id = "rec-other", login = "dave", pr = PR, commit = HEAD, event = "COMMENT", body = "x", inline_count = 0, draft_revs = {}, fingerprint = string.rep("0", 64), started_at = started_at, settle_until = settle_until }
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
    local call = s.gh.calls[#s.gh.calls]
    eq("submit", call.op)
    eq(1, #call.records, "a live record while the mutation runs")
    local r = call.records[1]
    eq({ "dave", PR, HEAD, "COMMENT", call.plan.body_final, 2, NOW, NOW + WINDOW, call.plan.fingerprint }, {
      r.login, r.pr, r.commit, r.event, r.body, r.inline_count, r.started_at, r.settle_until, r.fingerprint,
    })
    eq({ "a", "b", "c" }, vim.fn.sort(vim.tbl_keys(r.draft_revs)))
    eq("PR_142", call.plan.pr_id)
    eq({}, s.store.live(PR_KEY, "drafts"))
    eq({}, s.store.live(PR_KEY, "submissions"))
    eq({ 1, 1, {} }, { #s.gh.reviews, n.work, n.notified })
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
    eq({ unknown_line(nil) }, n.notified)
    eq({ 3, 1 }, { #s.store.live(PR_KEY, "drafts"), #s.store.live(PR_KEY, "submissions") })
    s.now = NOW + 2
    local calls, views = #s.gh.calls, #n.submits
    n.c:submit(tab.tab)
    eq({ "my_reviews" }, s.gh.ops(calls))
    eq(views, #n.submits, "no submit view")
    eq({ 0, 0, 1, 1 }, { #s.store.live(PR_KEY, "drafts"), #s.store.live(PR_KEY, "submissions"), #s.gh.reviews, n.work })
  end)

  it("AS-051: a submit failing for another cause than an unknown outcome names and logs that cause, and keeps the drafts and the record", function()
    for _, cause in ipairs({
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
      eq({ unknown_line(nil) .. "; the cause: " .. result.reason(cause) }, n.notified, cause.kind)
      eq(1, #n.logged, cause.kind)
      truthy(n.logged[1]:find(("PR #%d"):format(PR), 1, true), n.logged[1])
      truthy(n.logged[1]:find(result.reason(cause), 1, true), n.logged[1])
      eq({ 3, 1 }, { #s.store.live(PR_KEY, "drafts"), #s.store.live(PR_KEY, "submissions") }, "the record stays live: the next s reconciles")
    end
  end)

  it("AS-051: an unknown outcome gh answered as such shows the unknown line alone and logs nothing", function()
    local s = shared()
    seed_three(s)
    s.gh.submits = { "lost" }
    local n = session(s)
    submit(n, open_tab(n, pr_target()))
    eq({ unknown_line(nil) }, n.notified)
    eq({}, n.logged)
  end)

  it("AS-051: an unmatched check inside the window posts nothing and names settle_until; past it, s checks, then replaces and posts the same review once", function()
    local s = shared()
    seed_three(s)
    s.gh.submits = { "lost" }
    local n = session(s)
    local tab = open_tab(n, pr_target())
    submit(n, tab, "Typed body.")
    local first = s.gh.calls[#s.gh.calls].plan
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
    local again = s.gh.calls[#s.gh.calls].plan
    eq(first.body_final, again.body_final, "the replacement sends the typed body once, the body drafts once")
    eq(first.fingerprint, again.fingerprint)
    eq({ 0, 0, 1 }, { #s.store.live(PR_KEY, "drafts"), #s.store.live(PR_KEY, "submissions"), #s.gh.reviews })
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
    eq({ "my_reviews", "submit" }, vim.tbl_filter(function(op)
      return op ~= "threads"
    end, s.gh.ops(calls)))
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
    eq(1, #stale.notified)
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

describe("copy_notes", function()
  it("FR-107: y copies every note as markdown; a note on moved lines is copied and stored at its new line, an outdated one quotes its original code", function()
    local s = shared()
    local key = repo.review_key(SINCE_TARGET)
    local old = { kind = "commit", sha = OLD }
    s.store.seed(key, {
      { kind = "put_note", note = { kind = "lines", id = "n1", path = PATH, rev = old, range = { first = 3, last = 3 }, snapshot = { "l3" }, body = "moved note" } },
      { kind = "put_note", note = { kind = "lines", id = "n2", path = PATH, rev = old, range = { first = 7, last = 7 }, snapshot = { "l7" }, body = "gone note" } },
      { kind = "put_note", note = { kind = "file", id = "n3", path = PATH, rev = { kind = "commit", sha = HEAD }, body = "file note" } },
    })
    local n = session(s)
    local tab = open_tab(n, SINCE_TARGET)
    vim.fn.setreg('"', "")
    n.c:copy_notes(tab.tab)
    local copied = vim.fn.getreg('"')
    for _, want in ipairs({ "src/a.lua:5", "moved note", "src/a.lua:7", "l7", "gone note", "file note" }) do
      truthy(copied:find(want, 1, true), ("%q in the copy:\n%s"):format(want, copied))
    end
    local stored = notes_by_id(s, key)
    eq({ { first = 5, last = 5 }, { kind = "commit", sha = HEAD } }, { stored.n1.range, stored.n1.rev }, "the move written back")
    eq({ first = 7, last = 7 }, stored.n2.range, "an outdated note keeps its range")
  end)

  it("FR-107: y copies a note whose drift cannot be read as outdated, at the lines it was written on, writes nothing back and says how many could not be placed", function()
    local s = shared()
    local key = repo.review_key(SINCE_TARGET)
    s.store.seed(key, {
      { kind = "put_note", note = { kind = "lines", id = "n1", path = PATH, rev = { kind = "commit", sha = OLD }, range = { first = 3, last = 3 }, snapshot = { "l3" }, body = "moved note" } },
      { kind = "put_note", note = { kind = "lines", id = "n2", path = PATH, rev = { kind = "commit", sha = GONE }, range = { first = 2, last = 2 }, snapshot = { "l2" }, body = "lost note" } },
    })
    local n = session(s)
    local tab = open_tab(n, SINCE_TARGET)
    vim.fn.setreg('"', "")
    n.c:copy_notes(tab.tab)
    local copied = vim.fn.getreg('"')
    for _, want in ipairs({ "src/a.lua:5", "moved note", "src/a.lua:2", "l2", "lost note" }) do
      truthy(copied:find(want, 1, true), ("%q in the copy:\n%s"):format(want, copied))
    end
    local stored = notes_by_id(s, key)
    eq({ { first = 2, last = 2 }, { kind = "commit", sha = GONE } }, { stored.n2.range, stored.n2.rev }, "nothing written back for it")
    eq({ first = 5, last = 5 }, stored.n1.range, "the readable move still written back")
    local said = last(n.notified)
    truthy(said:find("copied 2 local notes", 1, true), said)
    truthy(said:find("1 could not be placed", 1, true), said)
  end)

  it("FR-107: y says nothing of placement when every note could be placed", function()
    local s = shared()
    local key = repo.review_key(SINCE_TARGET)
    s.store.seed(key, {
      { kind = "put_note", note = { kind = "lines", id = "n1", path = PATH, rev = { kind = "commit", sha = OLD }, range = { first = 3, last = 3 }, snapshot = { "l3" }, body = "moved note" } },
    })
    local n = session(s)
    local tab = open_tab(n, SINCE_TARGET)
    n.c:copy_notes(tab.tab)
    eq({ "lookout: copied 1 local note as markdown" }, n.notified)
  end)

  it("FR-058: y with no notes copies nothing", function()
    local s = shared()
    local n = session(s)
    local tab = open_tab(n, COMMIT_TARGET)
    vim.fn.setreg('"', "stale")
    n.c:copy_notes(tab.tab)
    eq("", vim.fn.getreg('"'))
  end)
end)
