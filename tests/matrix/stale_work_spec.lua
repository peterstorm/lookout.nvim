-- Owned rule: work for a left buffer or a closed review is discarded, never drawn (NFR-006, AS-020).
-- Owner: lua/lookout/async.lua (Generations, lookout.Token, and async.view, which ends a flow at its first
-- stale answer: AD-5, its rules in tests/async_spec.lua).
--
-- Owned rule: an effect flow answers its caller exactly once, even on a defect (INV-13; FR-032, NFR-021).
-- Owner: async.effect, which answers what the flow returns, or local_failed{op} on a defect, which it surfaces.
--
-- Rows:
--   owner        async.lua: a view flow whose key is bumped or dropped mid-await is never resumed; one whose
--                token is live resumes once, with its port's answer; and a port answering twice raises in the
--                port, never resuming the flow again.
--   siblings     orchestrator/overlay.lua (per bufnr): Overlay over a Session built as setup builds it
--                (Session.for_dir over session_ports(config), refreshed once), the real HunkCache and the
--                real overlay_view behind a recorder that announces each draw and clear with
--                `User LookoutOverlayChanged { bufnr }`, as setup's wiring does (types/overlay.lua), in a
--                copy of the CT-2 overlay world (real git behind the shim). With `git diff`
--                held (hold_git), a buffer entered and left while its diff runs gets no draw and no
--                clear: nothing on screen, and a listener on LookoutOverlayChanged never runs for it; the
--                buffer entered next, still entered when its held diff answers, is drawn exactly once.
--                orchestrator/review.lua (per tab): through setup in a copy of the CT-5 review world, the
--                review tab's view (shell/tab, which the file pane's shows also reach) recorded per tab.
--                Each awaited step is held (its git command, the stand-in gh's answer, or the
--                review file's lock, as another Neovim's save would hold it) while `:Review
--                close` closes the tab: once the answer comes, nothing reaches the closed tab's view, no
--                LookoutReviewChanged fires, nothing is said and no tab opens. The steps: reviewed:read
--                (the first load), targets:resolve (R), and the awaited effects open_file (<CR>),
--                goto_worktree (gF), browse (gx in a branch review, which opens no page then), load_files (a
--                commit narrowed to), follow_view (that commit's file in the pane), record_reviewed and apply
--                (<Space>) with the reload fan-out (FocusGained) queued behind it, whose edit is still
--                stored; `:Review worktree`'s reopen after Checkouts:create; the interdiff's read (i, a tab
--                whose reviewed ref is behind the head); and branch:on_change (an edit of a branch review's
--                file, once the debounce ran). Each has a control: the same step for a tab left open does
--                reach the screen.
--                orchestrator/comments.lua (per tab: handle.current): through setup in a copy of the CT-6
--                comments world, with Comments' views recorded as well (shell/composer, shell/thread_view,
--                shell/submit_view and the pane's signs, file_pane:set_signs). The tab is closed while
--                Comments awaits the threads read as the tab opens (the stand-in gh's answer held),
--                the placements of a draft written before a push (R; `git show` held), a reply (<C-s> in
--                the thread view, GitHub's refusal held) and a submission (confirm, GitHub's rejection
--                held): no float, no sign, no notification, no LookoutReviewChanged, no tab. The reply
--                alone is owed one line, and its text is stored (FR-051).
--                The controls get the threads' signs, the draft's sign, GitHub's reason in the thread view
--                and the rejection's reasons.
--                orchestrator/placements.lua (per tab): through setup in a copy of the CT-5 review world,
--                with a draft whose file at its commit cannot be read. FocusGained reads that item drift
--                again (that `git show` held), and it fails after the tab was closed, or after R
--                loaded a pushed head whose own read of it answered: nothing is drawn and no outdated line
--                is said (AS-021, FR-026). The control, a tab left on its span, says the line again.
--                orchestrator/history.lua (per bufnr): through setup in a copy of the CT-5 review world,
--                with shell/peek recorded. A blame (<leader>rb, `git blame` held) of a buffer left before it
--                answers (BufLeave: history:buf_leave) shows nothing; one blamed again before it answers
--                shows only the newer blame's float. A catch-up itself is never stale (it always answers,
--                NFR-022), so its row is the review tab it opens: `:Review since <rev>` closed while its
--                files are read gets nothing.
--                orchestrator/review_state.lua (per tab): over the real shell/store, an apply and a reload
--                held by the review file's lock while the tab's token goes stale: no subscriber is called,
--                both callers are answered and the edit is stored; the control, live, fans out both.
--   effect flows session (for_dir, refresh), object_store (each operation, and the fetch queue), hunk_cache
--                (its own read and the shared ones), checkouts, targets, reviewed, shell/git, shell/gh and
--                review_state's save queue (each operation), each over fakes with one port under test. That
--                port raises: the caller is answered local_failed{op} once, and then the defect surfaces, once.
--                The control: the port answers, and so does the flow, with its result. And a caller that
--                raises on its answer is told nothing more, its defect surfacing once. What each module
--                must release on a defect (a queue, an entry in flight, a pin) is in its own spec.
--   not covered  Comments' other awaits: the composer's read of the lines it anchors to (c, S), the
--                resolve toggle (<C-r>), copy_notes' placements (y) and the claim, settle and my-reviews
--                query of a submission retried with s. No row here drives them. What protects them is
--                AS-027 (tests/acceptance/flow_kinds_spec.lua), which holds comments.lua to async.view, and
--                the runtime, which ends a view flow at its first stale answer (tests/async_spec.lua).
--                FR-031's scan there does not: it only forbids a token call after an await.
--                The overlay's path through setup's wiring (its BufEnter and BufLeave handlers) is
--                AS-020's, in tests/acceptance/overlay_spec.lua.
--   catch-all    no orchestrator whose flows are effect flows (session, object_store, hunk_cache, checkouts,
--                targets, reviewed), nor branch_review, review_reads, review_checkout or comments_reads, names view, safe_buf, nvim_buf_,
--                nvim_win_ or nvim_exec_autocmds, or requires a lookout.shell. module: none has a path to
--                the screen.

local driver = require("support.driver")
local fixtures = require("matrix.support.fixtures")
local scan = require("support.source_scan")
local open = require("acceptance.support.overlay_world").open

local ROOT = scan.ROOT

---The orchestrators with no path to the screen: the effect-flow ones, each handing its result to a caller
---that drops it when stale, and branch_review, review_reads, review_checkout and
---comments_reads, which start no flow.
local SCREENLESS = {
  ["session.lua"] = true,
  ["object_store.lua"] = true,
  ["hunk_cache.lua"] = true,
  ["checkouts.lua"] = true,
  ["targets.lua"] = true,
  ["reviewed.lua"] = true,
  ["branch_review.lua"] = true,
  ["review_reads.lua"] = true,
  ["comments_reads.lua"] = true,
  ["review_checkout.lua"] = true,
}

-- Static analysis of Lua source --------------------------------------------------------------------

---The catch-all over one screenless module's source: each way it names the screen.
---@param src string
---@return string[]
local function screen_violations(src)
  local text = scan.mask(src, { annotations = true })
  local violations = {}
  local function flag(at, what)
    if at then
      violations[#violations + 1] = ("line %d: names %s"):format(scan.line_of(text, at), what)
    end
  end
  flag(text:find("%f[%w]view%f[^%l]"), "a view")
  flag(text:find("View%f[^%l]"), "a View")
  for _, literal in ipairs({ "safe_buf", "nvim_buf_", "nvim_win_", "nvim_exec_autocmds", "lookout.shell." }) do
    flag(text:find(literal, 1, true), literal)
  end
  return violations
end

local function orchestrators()
  local files = vim.fn.globpath(ROOT .. "/lua/lookout/orchestrator", "*.lua", false, true)
  table.sort(files)
  return files
end

-- Rows ---------------------------------------------------------------------------------------------

describe("stale work", function()
  ---A flow shaped like an orchestrator's: a view flow on the key's new token, which awaits a port the
  ---event loop answers and draws. `ended` gets the key once that answer did its work.
  local function flow(async, gens, key, drawn, ended, delay)
    async.view(gens:bump(key), function()
      local r = async.await(function(cb)
        vim.defer_fn(function()
          cb({ ok = true, value = key })
          ended[#ended + 1] = key
        end, delay)
      end)
      drawn[#drawn + 1] = r.value
    end, { log = function() end })
  end

  it("owner: work for a buffer left mid-await is dropped before drawing", function()
    local async = require("lookout.async")
    local gens, drawn, ended = async.Generations.new(), {}, {}
    flow(async, gens, 1, drawn, ended, 20)
    gens:drop(1) -- BufLeave
    await(function()
      return #ended == 1
    end, nil, "the port to answer")
    eq({}, drawn)
  end)

  it("owner: work for a review closed mid-await is dropped before drawing", function()
    local async = require("lookout.async")
    local gens, drawn, ended = async.Generations.new(), {}, {}
    flow(async, gens, "tab:3", drawn, ended, 20)
    gens:drop("tab:3") -- the tab closed
    await(function()
      return #ended == 1
    end, nil, "the port to answer")
    eq({}, drawn)
  end)

  it("owner: a re-edited buffer draws only its latest flow's work", function()
    local async = require("lookout.async")
    local gens, drawn, ended = async.Generations.new(), {}, {}
    flow(async, gens, 5, drawn, ended, 40) -- the first edit's flow answers last
    flow(async, gens, 5, drawn, ended, 5) -- the second edit bumps the key
    await(function()
      return #ended == 1
    end, nil, "the latest flow's port to answer")
    eq({ 5 }, drawn, "the latest flow's work")
    await(function()
      return #ended == 2
    end, nil, "both ports to answer")
    eq({ 5 }, drawn, "and nothing more")
  end)

  it("owner: work for a buffer still current is drawn", function()
    local async = require("lookout.async")
    local gens, drawn, ended = async.Generations.new(), {}, {}
    flow(async, gens, 2, drawn, ended, 5)
    flow(async, gens, 9, drawn, ended, 5)
    gens:drop(9) -- another buffer's leave does not touch buffer 2's work
    await(function()
      return #ended == 2
    end, nil, "both ports to answer")
    eq({ 2 }, drawn)
  end)

  it("owner: through async.view and async.await, a flow with a live token resumes once, with its port's answer", function()
    local async = require("lookout.async")
    local gens = async.Generations.new()
    local resumed = {}
    async.view(gens:bump(4), function()
      local r = async.await(function(cb)
        vim.defer_fn(function()
          cb({ ok = true, value = "hunks" })
        end, 10)
      end)
      resumed[#resumed + 1] = r
    end, { log = function() end })
    eq({}, resumed, "the flow waits for its port")
    await(function()
      return #resumed > 0
    end, nil, "the flow to resume")
    vim.wait(50, function()
      return false
    end, 10)
    eq({ { ok = true, value = "hunks" } }, resumed)
  end)

  it("owner: a port answering twice raises in the port and never resumes the flow again", function()
    local async = require("lookout.async")
    local resumed, second = 0, nil
    async.effect("test", function()
      local r = async.await(function(cb)
        vim.defer_fn(function()
          cb({ ok = true, value = 1 })
          second = { pcall(cb, { ok = true, value = 2 }) }
        end, 10)
      end)
      resumed = resumed + 1
      return r
    end, function() end, { log = function() end })
    await(function()
      return second ~= nil
    end, nil, "both answers")
    eq(false, second[1], "the second answer raised")
    truthy(tostring(second[2]):find("answered twice", 1, true), tostring(second[2]))
    eq(1, resumed)
  end)

  it("catch-all: no effect-flow orchestrator, nor a part of Review's or Comments' that only reads, has a path to the screen", function()
    local failures = {}
    for _, path in ipairs(orchestrators()) do
      local name = vim.fs.basename(path)
      if SCREENLESS[name] then
        for _, v in ipairs(screen_violations(scan.read(path))) do
          failures[#failures + 1] = ("orchestrator/%s %s"):format(name, v)
        end
      end
    end
    eq({}, failures)
  end)
end)

-- The rows ----------------------------------------------------------------------------------------------

local fake_git = require("support.fake_git")
local gh = require("support.gh")
local patch = require("support.patch")
local world = require("support.world")
local content = require("acceptance.support.review_content")
local github = require("acceptance.support.review_github")
local screen = require("acceptance.support.review_screen")
local rw = require("acceptance.support.review_world")

-- Answers held by this test, and the quiet that follows them ----------------------------------------
--
-- A row needs its step's answer to come after the work went stale, not after some time: the answer is held,
-- and release_all lets it come. Then `settled` waits for what lookout does with it.

local releases = {} ---@type fun()[]

---Lets every held answer come.
local function release_all()
  while #releases > 0 do
    table.remove(releases)()
  end
end

---Runs `body`; whatever it still holds when it ends or raises is let go.
---@param body fun(): ...
---@return ...
local function holding(body)
  return patch.restoring(release_all, body)
end

local write_file = require("support.files").write

---Writes `file`, whose presence holds an answer; releasing removes it.
---@param file string
---@param content string
local function hold_file(file, content)
  write_file(file, content)
  releases[#releases + 1] = function()
    assert(os.remove(file))
  end
end

---The completed git calls of subcommand `sub` whose argv holds `arg` (any, without it).
local function completed(sub, arg)
  return vim.tbl_filter(function(c)
    return arg == nil or vim.tbl_contains(c.argv, arg)
  end, world.git_calls(sub))
end

-- The git the shim runs while a hold is on: a command with both arguments waits while the file is there.
local HELD_GIT = [=[
sub= arg=
for a in "$@"; do
  if [ "$a" = %s ]; then sub=1; fi
  if [ "$a" = %s ]; then arg=1; fi
done
if [ -n "$sub$arg" ] && [ "$sub" = "$arg" ]; then
  while [ -e %s ]; do sleep 0.01; done
fi
exec %s "$@"]=]

---Holds every git command of subcommand `sub` naming `arg` (any, without it) that starts from now on, and
---logs every git call. Answers `under_way`: it waits until such a command runs, holds no further one, and
---answers whether one of them completed, which none does before release_all.
---@param sub string
---@param arg string?
---@return fun(): (fun(): boolean) under_way
local function hold_git(sub, arg)
  local before = #world.spawned(sub)
  world.git_log()
  local file = world.tmpdir("held-git") .. "/held"
  hold_file(file, "")
  local quoted = vim.tbl_map(vim.fn.shellescape, { sub, arg or sub, file, vim.env.LOOKOUT_REAL_GIT })
  local real_git = fake_git.env({ LOOKOUT_REAL_GIT = fake_git.stand_in(HELD_GIT:format(unpack(quoted))) })()
  releases[#releases + 1] = real_git
  return function()
    await(function()
      return vim.iter(vim.list_slice(world.spawned(sub), before + 1)):any(function(s)
        return arg == nil or vim.tbl_contains(s.args, arg)
      end)
    end, 4 * world.WAIT_MS, ("the held git %s to start"):format(sub))
    real_git()
    eq({}, completed(sub, arg), ("precondition: the held git %s has not answered"):format(sub))
    return function()
      return #completed(sub, arg) > 0
    end
  end
end

-- The gh every case through setup runs (`start`): the stand-in gh, whose answer to the operation the file
-- GH_HELD names is held back while that file is there. The stand-in has logged the call by then.
local GH_DIR = world.tmpdir("held-gh")
local GH_HELD = GH_DIR .. "/held"
write_file(
  GH_DIR .. "/gh",
  ([=[
#!/usr/bin/env bash
held=$(cat %s 2>/dev/null)
body=$(cat)
out=$0.$$
printf '%%s' "$body" | %s "$@" >"$out.stdout" 2>"$out.stderr"
code=$?
if [ -n "$held" ] && [[ $body == *"$held"* ]]; then
  while [ -e %s ]; do sleep 0.01; done
fi
cat "$out.stdout"
cat "$out.stderr" >&2
exit "$code"
]=]):format(vim.fn.shellescape(GH_HELD), vim.fn.shellescape(world.BIN .. "/gh"), vim.fn.shellescape(GH_HELD))
)
assert(vim.uv.fs_chmod(GH_DIR .. "/gh", tonumber("755", 8)))

---Holds the stand-in gh's answer to every call of operation `op` from now on. Answers `under_way`, which
---waits until GitHub got one.
---@param op string
---@return fun() under_way
local function hold_gh(op)
  local before = gh.count(op)
  hold_file(GH_HELD, op)
  return function()
    await(function()
      return gh.count(op) > before
    end, 4 * world.WAIT_MS, ("the held gh %s to start"):format(op))
  end
end

---Waits until lookout has nothing left to do: a late draw, even one held by the 150 ms debounce or the store's
---lock retry, has then landed. Each control waits the same way, so it shows that what its step draws lands
---within it.
local function settled()
  world.settle(4 * world.WAIT_MS)
end

-- The overlay row: Overlay over a Session built as setup builds it ----------------------------------

describe("sibling: orchestrator/overlay.lua (per bufnr)", function()
  local ow = require("acceptance.support.overlay_world")

  ---Answers what `start(cb)` called back with, running the event loop (up to 4 * WAIT_MS) until it did.
  local function answer_of(start, what)
    return fixtures.answer_of(start, what, 4 * world.WAIT_MS)
  end

  ---A copy of the CT-2 overlay world whose index lists #142 (src/auth.lua lines 40-41) and #210
  ---(src/third.lua line 3): the Session built as setup builds it and refreshed once (heads synced), and
  ---an Overlay over it, the real HunkCache and the real overlay_view behind a recorder of every draw
  ---and clear, which fires `User LookoutOverlayChanged { bufnr }` after each as setup's wiring does.
  ---`w.events` listens for that User event from before the first load.
  local function overlay_world()
    require("support.fresh").lookout()
    local r = ow.repo()
    ow.scenario({ { prs = { 142, 210 } } })
    world.git_log()
    world.set_time(ow.T0)
    local parsed = require("lookout.core.config").parse({ repos = { [vim.uv.fs_realpath(r.dir)] = "lookout/overlay" } })
    truthy(parsed.ok, vim.inspect(parsed.error))
    local config = parsed.value
    local ports = require("lookout.shell.ports").session_ports(config)
    local session
    local built = answer_of(function(cb)
      session = require("lookout.orchestrator.session").for_dir(r.dir, ports, cb)
    end, "Session.for_dir")
    truthy(built.ok, "Session.for_dir: " .. vim.inspect(built.error))
    local refreshed = answer_of(function(cb)
      session:refresh("manual", cb)
    end, "the first refresh")
    truthy(refreshed.ok, "refresh: " .. vim.inspect(refreshed.error))
    eq("fresh", session:index_state().kind)

    local view = require("lookout.shell.overlay_view")
    local w = { repo = r, calls = {}, events = ow.record_events() }
    local function record(kind)
      return function(bufnr, ...)
        w.calls[#w.calls + 1] = { kind = kind, bufnr = bufnr }
        view[kind](bufnr, ...)
        vim.api.nvim_exec_autocmds("User", { pattern = "LookoutOverlayChanged", data = { bufnr = bufnr }, modeline = false })
      end
    end
    local toplevel = session:facts().toplevel
    w.overlay = require("lookout.orchestrator.overlay").new(session, require("lookout.orchestrator.hunk_cache").new(session, function() end), {
      view = { draw = record("draw"), clear = record("clear") },
      snapshot = function(bufnr)
        return require("lookout.shell.buffers").snapshot(toplevel, bufnr)
      end,
      config = config,
      now = os.time,
      labels = function()
        return config.virt_text
      end,
      log = function() end,
    })
    function w.calls_for(bufnr)
      return vim.tbl_map(function(c)
        return c.kind
      end, vim.tbl_filter(function(c)
        return c.bufnr == bufnr
      end, w.calls))
    end
    return w
  end

  it("a buffer left while its git diff runs gets no draw and no clear; the buffer entered next is drawn once", function()
    local w = overlay_world()
    local auth, third = holding(function()
      local left_diff = hold_git("diff", ow.AUTH)
      local left = open(w.repo, ow.AUTH)
      w.overlay:buf_enter(left)
      left_diff()
      w.overlay:buf_leave(left) -- BufLeave mid-await

      local entered_diff = hold_git("diff", ow.THIRD)
      local entered = open(w.repo, ow.THIRD)
      w.overlay:buf_enter(entered)
      entered_diff()
      return left, entered
    end)
    await(function()
      return #w.calls_for(third) > 0
    end, 4 * world.WAIT_MS, "the entered buffer's draw")
    settled() -- the left buffer's diff, let go with the other, has answered too

    eq({}, w.calls_for(auth), "the left buffer's work reached the view")
    eq({ marks = {}, labels = {} }, ow.view(auth), "nothing drawn into the left buffer")
    eq(0, w.events.count("LookoutOverlayChanged", auth), "a LookoutOverlayChanged ran for the left buffer")
    eq({ "draw" }, w.calls_for(third), "the entered buffer is drawn once")
    eq(1, w.events.count("LookoutOverlayChanged", third), "one LookoutOverlayChanged for the entered buffer")
    eq({ marks = { [3] = { "exact:open" } }, labels = { [3] = { "#210 heidi · force pushed" } } }, ow.view(third))
  end)

  it("a buffer entered again after leaving draws only the latest load's work", function()
    local w = overlay_world()
    local auth = open(w.repo, ow.AUTH)
    holding(function()
      local first_diff = hold_git("diff", ow.AUTH)
      w.overlay:buf_enter(auth)
      first_diff()
      w.overlay:buf_leave(auth)
      w.overlay:buf_enter(auth) -- a new load, whose token is the only live one
    end)
    await(function()
      return #w.calls_for(auth) > 0
    end, 4 * world.WAIT_MS, "the latest load's draw")
    settled()
    eq({ "draw" }, w.calls_for(auth), "one draw: the first load's late answer is dropped")
    eq(1, w.events.count("LookoutOverlayChanged", auth), "one LookoutOverlayChanged: the latest load's")
    eq({ [40] = { "exact:open" }, [41] = { "exact:open" } }, ow.marks(auth))
  end)
end)

-- A review file's lock held by this test -----------------------------------------------------------------

---Holds the exclusive flock shell/store takes on `lock` (its own descriptor, so the store's attempts find
---it busy and retry every 20 ms, for up to 2 s), as another Neovim mid-save would, until release_all.
---@param lock string
local function hold_lock(lock)
  vim.fn.mkdir(vim.fs.dirname(lock), "p")
  releases[#releases + 1] = assert(require("support.flock").try(lock), "the review file's lock is not free: " .. lock)
end

---Waits until a save is waiting for the held lock: no process of lookout's runs, and its retry is armed.
local function save_waits()
  await(function()
    return world.timer_armed() and vim.iter(world.spawned()):all(function(s)
      return s.exited
    end)
  end, 4 * world.WAIT_MS, "the save to wait for the lock")
end

---The lock file shell/store takes for a review document (shell/store.lua: reviews/<repo key>/<key>.json).
---@param common_dir string
---@param gh_repo lookout.GitHubRepo
---@param key lookout.ReviewKey
---@return string
local function review_lock(common_dir, gh_repo, key)
  local repo = require("lookout.core.repo")
  return ("%s/lookout/reviews/%s/%s.json.lock"):format(common_dir, repo.repo_key(gh_repo), repo.key_string(key))
end

-- Through setup: the review, comments and history rows ------------------------------------------------------
--
-- Each row runs lookout as a user does (the real setup, :Review through nvim_cmd, keys through
-- nvim_feedkeys) in a copy of a CT-5 world, with the screen recorded: the review tab's view (shell/tab)
-- for the watched tab, and every call of the views the wiring modules build for Comments and History
-- (shell/composer, shell/thread_view, shell/submit_view, the pane's signs, shell/peek). A step is held
-- (its git command, the stand-in gh's answer, or the review file's lock, as another Neovim's save would hold
-- it) while its work goes stale; once its answer comes, nothing it would show
-- reaches the screen. Each step has a control: the same step left current does reach it.

local cw = require("acceptance.support.comments_world")

local DEMO = { host = "github.com", owner = "lookout", name = "demo" }
local KEY = { kind = "pr", n = content.PR }
local REVIEWED_REF = rw.REFS.reviewed(content.PR)
local SUBMIT_OP = "LookoutAddPullRequestReview"

---@class stale_work.ViewRecord
---@field calls string[]          each call that reached the screen since arm, as "<view>.<function>"
---@field arm fun(tab: integer)   starts recording: shell/tab's calls naming `tab` (and every tab it opens),
---                               and every call of Comments' and History's views

---Records the screen's calls. Installed before setup, so the wiring holds the recording functions: shell/tab
---wrapped in place; each view a wiring module builds at attach (composer, thread view, submit view, peek)
---wrapped as its constructor answers it; and the file pane's set_signs, Comments' signs port.
---@return stale_work.ViewRecord
local function record_view()
  local rec, armed, watched = { calls = {} }, false, nil
  local function note(name)
    if armed then
      rec.calls[#rec.calls + 1] = name
    end
  end
  local tab_view = require("lookout.shell.tab")
  for name, fn in pairs(tab_view) do
    if type(fn) == "function" then
      tab_view[name] = function(page, ...)
        if page == watched or name == "open" then
          note("tab." .. name)
        end
        return fn(page, ...)
      end
    end
  end
  for _, short in ipairs({ "composer", "thread_view", "submit_view", "peek" }) do
    local mod = require("lookout.shell." .. short)
    local new = mod.new
    mod.new = function(...)
      local built = new(...)
      for name, fn in pairs(built) do
        if type(fn) == "function" then
          built[name] = function(...)
            note(short .. "." .. name)
            return fn(...)
          end
        end
      end
      return built
    end
  end
  local file_pane = require("lookout.shell.file_pane")
  local new_pane = file_pane.new
  file_pane.new = function(...)
    local pane = new_pane(...)
    local set_signs = pane.set_signs
    pane.set_signs = function(self, ...)
      note("file_pane.set_signs")
      return set_signs(self, ...)
    end
    return pane
  end
  function rec.arm(tab)
    armed, watched = true, tab
  end
  return rec
end

---The CT-5 review world with #142 served, entered.
---@return review_world.World
local function review_world()
  local w = rw.new()
  w:serve()
  w:enter()
  return w
end

---The world `make` builds, serves and enters (default: review_world), the screen recorded, lookout set up.
---@param make (fun(): review_world.World)?
---@return review_world.World w
---@return stale_work.ViewRecord view
local function start(make)
  local w = (make or review_world)()
  local view = record_view()
  require("support.cleanup").after_this_testcase(fake_git.env({ PATH = GH_DIR .. ":" .. vim.env.PATH })())
  require("lookout").setup(w:setup_opts())
  return w, view
end

---`:Review 142`, its panel and its first file; answers the review tab.
---@return integer
local function open_review()
  driver.review(tostring(content.PR))
  await(function()
    return screen.panel() ~= nil and screen.file(screen.panel_lines(), "src/auth.lua") ~= nil
  end, 2 * world.WAIT_MS, "the review panel of #142")
  await(function()
    local _, buf = screen.pane()
    return buf ~= nil and vim.deep_equal(content.lines("head", "src/auth.lua"), screen.buf_lines(buf))
  end, nil, "the pane to show src/auth.lua")
  return vim.api.nvim_get_current_tabpage()
end

---The review tab that `:Review` opened, once it exists (its panel may still be empty).
---@param ms integer
---@return integer
local function review_tab(ms)
  return await(function()
    return vim.iter(vim.api.nvim_list_tabpages()):find(function(t)
      return vim.t[t].lookout_panel ~= nil
    end)
  end, ms, "the review tab to open")
end

---A review world on a branch without a PR that changes src/util.lua.
---@return review_world.World
local function branch_world()
  local w = review_world()
  w.repo:checkout("feature/notes", { create = true })
  local util = content.lines("base", "src/util.lua")
  util[2] = 'local t2 = "two"'
  w.repo:commit({ ["src/util.lua"] = content.text(util) }, "Tune util")
  return w
end

---`:Review` there and src/util.lua in its pane; answers the review tab and the real file's buffer.
---@return integer tab
---@return integer buf
local function open_branch_review()
  driver.review()
  await(function()
    return screen.panel() ~= nil and screen.file(screen.panel_lines(), "src/util.lua") ~= nil
  end, 2 * world.WAIT_MS, "the branch review's panel")
  screen.focus_file("src/util.lua")
  driver.press("<CR>")
  local buf = await(function()
    local _, b = screen.pane()
    return b and vim.endswith(vim.api.nvim_buf_get_name(b), "/src/util.lua") and b
  end, nil, "the working file in the pane")
  settled() -- <CR> reads what a case holds next, and the pane showed the file already
  return vim.api.nvim_get_current_tabpage(), buf
end

---@class stale_work.Seen
---@field view string[]       the screen's calls (stale_work.ViewRecord)
---@field events table[]      LookoutReviewChanged data
---@field messages string[]   vim.notify lines
---@field new_tabs integer
---@field pages integer       pages opened in the browser

---The view armed on `tab`, and the User events, messages and tabs counted from now on; the returned
---function answers what reached the screen since.
---@param tab integer
---@param view stale_work.ViewRecord
---@return fun(): stale_work.Seen
local function watch(tab, view)
  view.arm(tab)
  local events, messages, tabs, pages = {}, #world.notifications(), #vim.api.nvim_list_tabpages(), #world.opened()
  local group = vim.api.nvim_create_augroup("stale_work_review_events", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "LookoutReviewChanged",
    callback = function(ev)
      events[#events + 1] = ev.data
    end,
  })
  return function()
    vim.api.nvim_del_augroup_by_id(group)
    return {
      view = vim.list_slice(view.calls),
      events = events,
      messages = vim.tbl_map(function(n)
        return tostring(n.msg)
      end, vim.list_slice(world.notifications(), messages + 1)),
      new_tabs = #vim.api.nvim_list_tabpages() - tabs,
      pages = #world.opened() - pages,
    }
  end
end

---`:Review close` of a review tab.
---@param tab integer
local function close(tab)
  vim.api.nvim_set_current_tabpage(tab)
  driver.review("close")
  await(function()
    return not vim.api.nvim_tabpage_is_valid(tab)
  end, nil, "the review tab to close")
end

---@class stale_work.ReviewCase
---@field step string    the awaited step
---@field shows string   what its answer puts on screen for work still current
---@field world (fun(): review_world.World)?  builds, serves and enters the world (default: review_world)
---@field begin fun(w: review_world.World): integer, (fun(): boolean)?
---  holds the step's answer, starts the step and answers once it is under way: the tab, and whether the held
---  git command completed (nil: a gh answer or a save, whose end `settled` waits for)
---@field stale (fun(tab: integer, w: review_world.World))?  what makes the work stale (default: close(tab))
---@field when string?   the stale case's name for that (default: "a tab closed while it is awaited")
---@field reached (fun(seen: stale_work.Seen): boolean)?  the control's proof (default: any call, event, tab or page)
---@field stored fun(w: review_world.World)?  checked after the stale case: what it kept
---@field says (fun(message: string): boolean)?  the one line the stale case is owed all the same (default: none)

---Runs `c` with its work made stale mid-step (`stales`) or left current (the control), and answers what
---reached the screen once the step's answer came.
---@param c stale_work.ReviewCase
---@param stales boolean
---@return stale_work.Seen seen
---@return review_world.World w
local function run_case(c, stales)
  local tab, seen, w = holding(function()
    local w, view = start(c.world)
    local tab, answered = c.begin(w)
    if stales then
      (c.stale or close)(tab, w)
    end
    local since = watch(tab, view)
    release_all()
    if answered then
      await(answered, 4 * world.WAIT_MS, "the held answer")
    end
    settled()
    return tab, since(), w
  end)
  if vim.api.nvim_tabpage_is_valid(tab) and vim.t[tab].lookout_panel ~= nil then
    close(tab) -- the control's tab, closed while lookout is loaded
  end
  return seen, w
end

---The stale case and the control of every case.
---@param cases stale_work.ReviewCase[]
local function rows(cases)
  for _, c in ipairs(cases) do
    it(("%s: %s gets no draw, no LookoutReviewChanged, %s, no tab"):format(c.step, c.when or "a tab closed while it is awaited", c.says and "one message" or "no message"), function()
      local seen, w = run_case(c, true)
      if c.says then
        truthy(#seen.messages == 1 and c.says(seen.messages[1]), vim.inspect(seen.messages))
        seen.messages = {}
      end
      eq({ view = {}, events = {}, messages = {}, new_tabs = 0, pages = 0 }, seen)
      if c.stored then
        c.stored(w)
      end
    end)

    it(("%s, control: %s gets %s"):format(c.step, c.when and "work left current" or "a tab left open", c.shows), function()
      local seen = run_case(c, false)
      local reached = c.reached and c.reached(seen) or (#seen.view + #seen.events + seen.new_tabs + seen.pages > 0)
      truthy(reached, "nothing reached the screen: " .. vim.inspect(seen))
    end)
  end
end

-- The review row: Review through setup, in the CT-5 review world -----------------------------------------

describe("sibling: orchestrator/review.lua (per tab), through setup", function()
  ---Opens the review and narrows it to a commit, `git <sub>` held from then on; answers the tab and hold_git's function.
  ---@param sub string
  local function narrow_holding(sub)
    local tab = open_review()
    screen.focus_panel("^▸ Commits")
    driver.press("<CR>") -- the section unfolds: a redraw, no read
    await(function()
      return screen.find(screen.panel_lines(), "Harden session cookie") ~= nil
    end, nil, "the commit list")
    local reading = hold_git(sub)
    screen.focus_panel("Harden session cookie")
    driver.press("<CR>")
    return tab, reading
  end

  rows({
    {
      step = "reviewed:read (the tab's first load)",
      shows = "the panel and the first file",
      begin = function()
        local reading = hold_git("for-each-ref", REVIEWED_REF)
        driver.review(tostring(content.PR))
        local tab = review_tab(4 * world.WAIT_MS)
        eq({ "" }, screen.panel_lines(tab), "precondition: the panel is not drawn yet")
        return tab, reading()
      end,
    },
    {
      step = "targets:resolve (R re-reads the PR)",
      shows = "the redrawn panel",
      begin = function(w)
        local tab = open_review()
        w:serve()
        local reading = hold_gh(github.OPS.detail)
        screen.focus_panel("^#142")
        driver.press("R")
        reading()
        return tab
      end,
    },
    {
      step = "open_file (<CR> on a file)",
      shows = "the file",
      begin = function()
        local tab = open_review()
        local reading = hold_git("show")
        screen.focus_file("src/user.lua")
        driver.press("<CR>")
        return tab, reading()
      end,
    },
    {
      step = "goto_worktree (gF)",
      shows = "the working tree's file in a new tab",
      begin = function()
        local tab = open_review()
        local reading = hold_git("diff")
        screen.focus(assert(screen.pane()), 40)
        driver.press("gF")
        return tab, reading()
      end,
    },
    {
      step = "browse (gx in a branch review's file)",
      shows = "the page of the last commit's file",
      world = branch_world,
      begin = function()
        local tab = open_branch_review()
        local reading = hold_git("diff")
        screen.focus(assert(screen.pane()), 2)
        driver.press("gx")
        return tab, reading()
      end,
    },
    {
      step = "load_files (<CR> on a commit narrows to it)",
      shows = "the narrowed panel",
      begin = function()
        local tab, reading = narrow_holding("diff")
        return tab, reading()
      end,
    },
    {
      step = "follow_view (the pane's file, as the commit narrowed to has it)",
      shows = "the commit's file",
      begin = function()
        local tab, reading = narrow_holding("show")
        await(function()
          return screen.find(screen.panel_lines(), "^Narrowed to") ~= nil
        end, nil, "the narrowed panel")
        return tab, reading()
      end,
    },
    {
      step = "record_reviewed (<Space>, the head's first review work)",
      shows = "the panel and the next unviewed file",
      begin = function()
        local tab = open_review()
        local recording = hold_git("update-ref", REVIEWED_REF)
        screen.focus_file("src/auth.lua")
        driver.press("<Space>")
        return tab, recording()
      end,
    },
    {
      step = "apply (<Space>'s save) and the reload fan-out (FocusGained) behind it",
      shows = "the panel with the viewed mark",
      begin = function(w)
        local tab = open_review()
        hold_lock(review_lock(w.git_dir, DEMO, KEY))
        screen.focus_file("src/user.lua")
        driver.press("<Space>") -- the viewed mark's save waits for the lock
        vim.api.nvim_exec_autocmds("FocusGained", { modeline = false }) -- the reload queues behind it
        save_waits()
        return tab
      end,
      stored = function(w)
        local store = require("lookout.shell.store").new({
          common_dir = w.git_dir,
          repo = DEMO,
          writer = "/stale/work/reader",
          rev_id = function()
            return "reader"
          end,
          now = os.time,
          on_lost = function() end,
          on_notice = function() end,
          on_dropped = function() end,
          log = function() end,
        })
        local loaded
        store.load(KEY, function(r)
          loaded = r
        end)
        loaded = await(function()
          return loaded
        end, nil, "the stored document")
        truthy(loaded.ok, vim.inspect(loaded))
        eq({ "src/user.lua" }, vim.tbl_keys(loaded.value.loaded.doc.viewed), "the edit made before the close is stored")
      end,
    },
    {
      step = ":Review worktree (the reopen after Checkouts:create)",
      shows = "the panel reopened checked out · private",
      begin = function()
        local tab = open_review()
        local adding = hold_git("worktree", "add")
        driver.review("worktree")
        return tab, adding()
      end,
    },
    {
      step = "review_reads.since (i: the changes since the last-reviewed head)",
      shows = "the interdiff's panel",
      world = function()
        local w = review_world()
        local c1 = w:pr().commits[1]
        w.repo:query({ "fetch", "-q", "origin", "refs/pull/142/head" })
        w.repo:query({ "update-ref", REVIEWED_REF, c1 }) -- reviewed at the PR's first commit: a ↻ line
        return w
      end,
      begin = function()
        local tab = open_review()
        await(function()
          return screen.find(screen.panel_lines(), "^↻ 1 commits? since your last look") ~= nil
        end, nil, "the ↻ line")
        local reading = hold_git("diff")
        screen.focus(assert(screen.panel()), 1)
        driver.press("i")
        return tab, reading()
      end,
    },
    {
      step = "branch:on_change (an edit of a branch review's file, after the debounce)",
      shows = "the file's redrawn diff",
      world = branch_world,
      begin = function(w)
        local tab, buf = open_branch_review()
        local reading = hold_git("show", w.repo:rev("main") .. ":src/util.lua")
        vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "-- edited" })
        vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf, modeline = false })
        return tab, reading()
      end,
    },
  })
end)

-- The comments row: Comments' awaited work, dropped once handle.current() answers false ---------------------------

---<CR> on the open thread's panel entry; answers once its reply area is the current window.
local function open_thread()
  screen.focus_panel("should this be httpOnly%?$")
  driver.press("<CR>")
  return await(function()
    return cw.editing()
  end, nil, "the thread view's reply area")
end

---The comments world (CT-6: #142 with its threads), served with `opts` (comments_world.ServeOpts) and
---addPullRequestReview answered by `submit` when given; entered.
---@param opts { serve: comments_world.ServeOpts?, submit: table? }
---@return fun(): review_world.World
local function comments_world(opts)
  return function()
    local w = cw.new()
    local serve = vim.deepcopy(opts.serve or {})
    serve.review = { responses = { [SUBMIT_OP] = opts.submit and { opts.submit } or nil } }
    cw.serve(w, serve)
    w:enter()
    return w
  end
end

---GitHub's recorded rejection of a review (tests/fixtures/graphql/submit/my_reviews.json).
local function rejected()
  local f = fixture("graphql/submit/my_reviews.json").rejected
  return { stdout = f.stdout, stderr = f.stderr, exit = f.exit, repeats = true }
end

---Whether a recorded call `name` reached the screen.
local function called(name)
  return function(seen)
    return vim.tbl_contains(seen.view, name)
  end
end

describe("sibling: orchestrator/comments.lua (per tab: handle.current), through setup", function()
  rows({
    {
      step = "Comments: the threads read as the tab opens (attach)",
      shows = "the threads' signs",
      world = comments_world({}),
      begin = function()
        local reading = hold_gh(cw.OPS.threads)
        driver.review(tostring(content.PR))
        local tab = review_tab(4 * world.WAIT_MS)
        reading()
        return tab
      end,
      reached = called("file_pane.set_signs"),
    },
    {
      step = "Comments: the placements of a draft written before a push (R)",
      shows = "the draft's sign on its moved line",
      world = comments_world({}),
      begin = function(w)
        local tab = open_review()
        local head = w:pr().head
        screen.focus(assert(screen.pane()), 40)
        driver.press("c")
        await(cw.editing, nil, "the composer")
        driver.press("<Esc>ggcGfollow me<Esc>")
        vim.api.nvim_cmd({ cmd = "write" }, {})
        if screen.in_float() then
          vim.api.nvim_cmd({ cmd = "close" }, {})
        end
        await(function()
          return #cw.drafts(w) == 1
        end, nil, "the draft stored")
        local pushed = content.lines("head", "src/auth.lua")
        table.insert(pushed, 1, "-- pushed on top")
        w:push({ ["src/auth.lua"] = pushed }, "Push on top")
        cw.serve(w)
        local reading = hold_git("show", w:pr().head .. ":src/auth.lua")
        screen.focus_panel("^#142")
        driver.press("R")
        -- the drift reads the draft's file at its commit, then at the pushed head: the second is held
        await(function()
          return #completed("show", head .. ":src/auth.lua") > 0
        end, 4 * world.WAIT_MS, "the drift's read of the draft's commit")
        return tab, reading()
      end,
      reached = called("file_pane.set_signs"),
    },
    {
      step = "Comments: a reply (<C-s> in the thread view), GitHub's refusal on its way",
      shows = "GitHub's reason",
      world = comments_world({ serve = { reply = "locked" } }),
      begin = function()
        local tab = open_review()
        open_thread()
        driver.press("<Esc>ggcGplease reconsider<Esc>")
        local sending = hold_gh(cw.OPS.reply)
        driver.press("<C-s>")
        sending()
        return tab
      end,
      reached = function(seen)
        return #seen.messages > 0 and vim.tbl_contains(seen.view, "thread_view.update")
      end,
      says = function(message)
        return message:find("GitHub refused the reply", 1, true) and message:find("text is kept", 1, true) and true or false
      end,
      stored = function(w)
        eq({ "please reconsider" }, vim.tbl_map(function(refused)
          return refused.text
        end, cw.live(w, "refused")))
      end,
    },
    {
      step = "Comments: a submission (confirm in the submit view), GitHub's rejection on its way",
      shows = "the rejection's reasons",
      world = comments_world({ submit = rejected() }),
      begin = function()
        local tab = open_review()
        screen.focus(assert(screen.panel()), 1)
        driver.press("s")
        local editor = await(function()
          for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
            local buf = vim.api.nvim_win_get_buf(win)
            if screen.is_safe(buf) and vim.bo[buf].buftype == "acwrite" then
              return win
            end
          end
        end, nil, "the submit view's body editor")
        vim.api.nvim_set_current_win(editor)
        driver.press('gg"_dGiOverall this reads well.<Esc>')
        local sending = hold_gh(SUBMIT_OP)
        driver.press("<C-s>")
        sending()
        return tab
      end,
      reached = function(seen)
        return #seen.messages > 0
      end,
    },
  })
end)

-- The placements row: an item drift read that fails once its tab closed or loaded another span -----------------------

describe("sibling: orchestrator/placements.lua (per tab), through setup", function()
  local AUTH = "src/auth.lua"

  ---The commit the draft was written at, and its src/auth.lua's object in the repository.
  local older ---@type { sha: string, blob: string }

  local function lose()
    assert(vim.uv.fs_rename(older.blob, older.blob .. ".gone"))
  end

  local function restore()
    assert(vim.uv.fs_rename(older.blob .. ".gone", older.blob))
  end

  ---#142's review world with a draft stored on line 40 of src/auth.lua, written at a commit whose version of
  ---that file (its line 60 its own) the repository lost.
  ---@return review_world.World
  local function lost_file_world()
    local w = rw.new()
    local lines = content.lines("head", AUTH)
    local code = lines[40]
    lines[60] = "local only_here = true"
    local commit = w.repo:commit_on(w:pr().base, content.texts({ [AUTH] = lines }), "older", { where = "work" })
    local oid = vim.trim((w.repo:query({ "rev-parse", commit .. ":" .. AUTH })))
    older = { sha = commit, blob = ("%s/objects/%s/%s"):format(w.git_dir, oid:sub(1, 2), oid:sub(3)) }
    lose()

    local none = vim.empty_dict()
    local draft = { id = "d", kind = "line", path = AUTH, side = "RIGHT", line = 40, commit = commit, body = "follow me", snapshot = { code } }
    local file = review_lock(w.git_dir, DEMO, KEY):gsub("%.lock$", "")
    vim.fn.mkdir(vim.fs.dirname(file), "p")
    local fd = assert(io.open(file, "wb"))
    fd:write(vim.json.encode({
      schema = 1,
      key = KEY,
      drafts = { d = { rev = "seed", at = 1765411200, deleted = false, value = draft } },
      notes = none,
      viewed = none,
      refused = none,
      submissions = none,
    }))
    fd:close()
    w:serve()
    w:enter()
    return w
  end

  ---How many reads of the draft's file at its commit failed since the read was held.
  local function failed()
    return #vim.tbl_filter(function(c)
      return c.exit ~= 0
    end, completed("show", older.sha .. ":" .. AUTH))
  end

  ---@param seen stale_work.Seen
  local function said_outdated(seen)
    return vim.iter(seen.messages):any(function(m)
      return vim.startswith(m, ("lookout: 1 draft on %s written at %s is outdated"):format(AUTH, rw.short(older.sha)))
    end)
  end

  ---The tab open, its draft outdated and said so, and its item drift being read again, that read held.
  ---@return integer, fun(): boolean
  local function read_again()
    local tab = open_review()
    settled()
    truthy(said_outdated({ messages = driver.messages() }), "precondition: the line as the review opened")
    local reading = hold_git("show", older.sha .. ":" .. AUTH)
    driver.fire("FocusGained")
    reading()
    return tab, function()
      return failed() > 0
    end
  end

  local case = {
    step = "AS-021: Placements: an item drift read again (FocusGained), failing",
    shows = "the outdated line again",
    world = lost_file_world,
    begin = read_again,
    reached = said_outdated,
  }

  rows({ case })

  it("AS-021, FR-026: Placements: that read failing after R loaded another span gets no draw, no LookoutReviewChanged, no message, no tab", function()
    local reloaded = vim.tbl_extend("force", case, {
      stale = function(_, w)
        restore()
        local pushed = content.lines("head", AUTH)
        table.insert(pushed, 1, "-- pushed on top")
        w:push({ [AUTH] = pushed }, "Push on top")
        w:serve()
        screen.focus_panel("^#142")
        driver.press("R")
        await(function()
          local _, buf = screen.pane()
          return screen.find(screen.panel_lines(), "^  src/auth%.lua:41 ↷  follow me$") ~= nil
            and buf ~= nil
            and vim.deep_equal({ 41 }, cw.sign_lines(buf, "LookoutThreadPending"))
        end, 4 * world.WAIT_MS, "the draft placed on the pushed head")
        -- The rest of R's work, its threads read included. `settled` cannot end here, for the held read still
        -- runs; the quiet outlasts the 150 ms debounce.
        world.settle_processes(300, 4 * world.WAIT_MS, function(args)
          return vim.tbl_contains(args, older.sha .. ":" .. AUTH)
        end)
        eq(0, failed(), "precondition: the held read is still out")
        lose() -- what the held read is about to find
      end,
    })
    local seen = run_case(reloaded, true)
    eq({ view = {}, events = {}, messages = {}, new_tabs = 0, pages = 0 }, seen)
  end)
end)

-- The history row: History's blame dropped with its buffer; a catch-up's tab closed while it loads --------------------

local edit = require("acceptance.support.review_world").edit

---<leader>rb (keys.blame_pr) on `line` of `rel`, `git blame` held; answers the tab it was pressed in.
local function held_blame(w, rel, line)
  edit(w, rel)
  vim.api.nvim_win_set_cursor(0, { line, 0 })
  local blaming = hold_git("blame")
  driver.press("<leader>rb")
  -- the blame first resolves HEAD; until its git blame is running, a second press or a buffer change
  -- would make it stale before it ever spawned, and the row would test nothing
  return vim.api.nvim_get_current_tabpage(), blaming()
end

describe("sibling: orchestrator/history.lua (per bufnr; a catch-up's tab), through setup", function()
  rows({
    {
      step = "History: blame (<leader>rb)",
      shows = "the blame's float",
      when = "a buffer left while its blame runs (BufLeave)",
      begin = function(w)
        return held_blame(w, "src/user.lua", 3)
      end,
      stale = function(_, w)
        edit(w, "README.md")
      end,
      reached = called("peek.blame"),
    },
    {
      step = "Review of a catch-up (:Review since <rev>): its files read as the tab opens",
      shows = "the catch-up's panel",
      begin = function(w)
        -- History's catch-up reads the commits' diffs first, and the tab opens after those: they are let go
        -- once they run, and the files' diff, which may name the same commits, is held in its turn
        local commits = hold_git("diff")
        driver.review("since", w.initial)
        commits()
        release_all()
        local files = hold_git("diff")
        local tab = review_tab(4 * world.WAIT_MS)
        eq({ "" }, screen.panel_lines(tab), "precondition: the panel is not drawn yet")
        return tab, files()
      end,
    },
  })

  it("History: blame (<leader>rb) blamed again before it answers shows only the newer blame", function()
    local w, view = start(function()
      local w0 = review_world()
      local user = content.lines("base", "src/user.lua")
      user[3] = "local u3 = 33"
      w0.repo:commit({ ["src/user.lua"] = content.text(user) }, "Tune u3")
      return w0
    end)
    local since = holding(function()
      local tab = held_blame(w, "src/user.lua", 3) -- line 3 last changed by "Tune u3"
      local since = watch(tab, view)
      vim.api.nvim_win_set_cursor(0, { 1, 0 }) -- line 1 last changed by the base commit
      driver.press("<leader>rb")
      await(function()
        return #view.calls > 0
      end, 4 * world.WAIT_MS, "the newer blame's float")
      return since
    end) -- the overtaken blame answers last
    local both = vim.wait(4 * world.WAIT_MS, function()
      return #completed("blame") >= 2
    end, 10)
    truthy(both, "timed out waiting for both blames to answer; git calls: " .. vim.inspect(world.git_calls()) .. "; messages: " .. vim.inspect(world.notifications()))
    settled()
    local seen = since()
    eq({ "peek.blame" }, seen.view, "one float: the newer blame's")
    eq({}, seen.messages)
    local shown = table.concat(vim.tbl_map(function(f)
      return cw.title(f.win) .. "\n" .. table.concat(f.lines, "\n")
    end, screen.floats()), "\n")
    truthy(shown:find(rw.short(w:pr().base), 1, true), "the newer blame's commit is shown:\n" .. shown)
    eq(nil, shown:find("Tune u3", 1, true), "the overtaken blame's commit is not:\n" .. shown)
  end)
end)

-- The review_state row: ReviewState over the real shell/store, its answers held by the review file's lock -----

describe("sibling: orchestrator/review_state.lua (per tab)", function()
  local async = require("lookout.async")
  local GH_REPO = { host = "github.com", owner = "lookout", name = "stale" }
  local STATE_KEY = { kind = "pr", n = 7 } -- this row's own PR, not the CT-5 world's KEY
  local VIEWED = { kind = "put_viewed", viewed = { path = "src/a.lua", blob = ("a"):rep(40) } }

  ---A ReviewState over a fresh shell/store under `common`, its token from `gens` under `key`, loaded,
  ---and a recorder of every fan-out.
  local function loaded_state(common, gens, key)
    local seq = 0
    local store = require("lookout.shell.store").new({
      common_dir = common,
      repo = GH_REPO,
      writer = common .. "/writer",
      rev_id = function()
        seq = seq + 1
        return "rev-" .. seq
      end,
      now = os.time,
      on_lost = function() end,
      on_notice = function() end,
      on_dropped = function() end,
      log = function() end,
    })
    local state = require("lookout.orchestrator.review_state").new(STATE_KEY, {
      store = store,
      rev_id = function()
        seq = seq + 1
        return "tab-" .. seq
      end,
      now = os.time,
      log = function() end,
    }, gens:bump(key))
    local fanned = {}
    state:subscribe(function(_, why)
      fanned[#fanned + 1] = why
    end)
    local first
    state:load(function(r)
      first = r
    end)
    first = await(function()
      return first
    end, nil, "the first load")
    truthy(first.ok, vim.inspect(first))
    eq({ "loaded" }, fanned, "a live tab's load fans out")
    return state, fanned
  end

  ---An apply (its save held by the lock) and a reload queued behind it; `between()` runs while the
  ---store holds both; answers the two callers' Results once the lock is released.
  local function held(common, state, between)
    local answers = {}
    holding(function()
      hold_lock(review_lock(common, GH_REPO, STATE_KEY))
      state:apply({ VIEWED }, function(r)
        answers.apply = r
      end)
      state:reload(function(r)
        answers.reload = r
      end)
      save_waits()
      eq({}, answers, "precondition: the save waits for the lock")
      between()
    end)
    await(function()
      return answers.apply and answers.reload
    end, 4 * world.WAIT_MS, "both store answers")
    settled()
    return answers
  end

  it("a store answer that comes after the tab's token went stale calls no subscriber; each caller is answered", function()
    local common = world.tmpdir("stale-review-state")
    local gens, key = async.Generations.new(), {}
    local state, fanned = loaded_state(common, gens, key)
    local answers = held(common, state, function()
      gens:drop(key) -- the tab closed while the store held its answers
    end)
    eq({ "loaded", "edited" }, fanned, "a fan-out after the token went stale")
    truthy(answers.apply.ok, vim.inspect(answers.apply))
    truthy(answers.reload.ok, vim.inspect(answers.reload))
    eq({ "src/a.lua" }, vim.tbl_keys(answers.reload.value.doc.viewed), "the edit is stored all the same")
  end)

  it("control: the edit fans out at once, and the reload's answer for a live tab does", function()
    local common = world.tmpdir("live-review-state")
    local gens, key = async.Generations.new(), {}
    local state, fanned = loaded_state(common, gens, key)
    local answers = held(common, state, function() end)
    truthy(answers.apply.ok and answers.reload.ok, vim.inspect(answers))
    eq({ "loaded", "edited", "reloaded" }, fanned)
  end)
end)

-- The effect flows (INV-13): each over fakes, one port of it under test ----------------------------------------------

describe("effect flow", function()
  local fake_objects = require("orchestrator.support.object_store")
  local results = require("support.results")
  local review_doc = require("lookout.core.review_doc")
  local ok, sha = results.ok, results.sha

  local FACTS = fake_objects.facts("/repo")
  local HEAD, BASE, OLDER = sha(1), sha(2), sha(3)
  local REVIEW_KEY = { kind = "pr", n = 7 }
  local TIMEOUTS = { fetch_ms = 1000, git_ms = 1000, gh_ms = 1000 }
  local ORIGIN = { name = "origin", url = "https://github.com/o/r.git" }
  local GIT_FACTS = { toplevel = "/repo", common_dir = "/repo/.git", head = { kind = "branch", name = "main", oid = HEAD }, remotes = { ORIGIN }, remote_heads = {} }
  local NO_PRS = { prs = {}, total_open = 0, shown = 0 }

  local function nothing() end

  local logged = {} ---@type string[]  the defects the row running now logged

  ---The log every flow here is given. A Session writes other lines to it too: only a defect has a traceback.
  ---@param line string
  local function log(line)
    if line:find("stack traceback", 1, true) then
      logged[#logged + 1] = line
    end
  end

  ---A port method: answers its callback, its last argument, with `r` at once.
  ---@param r lookout.Result
  local function answering(r)
    return function(...)
      select(select("#", ...), ...)(r)
    end
  end

  ---A Session built over fakes that work, `overrides` ({ facts?, open_prs? }) in the place of its ports.
  local function for_dir(overrides, cb)
    local config = results.value_of(require("lookout.core.config").parse({}), "config")
    return require("lookout.orchestrator.session").for_dir("/repo", {
      git = { facts = overrides.facts or answering(ok(GIT_FACTS)), list_refs = answering(ok({})) },
      shared = require("lookout.shell.ports").repo_share(),
      gh = { open_prs = overrides.open_prs or answering(ok(NO_PRS)) },
      gh_for = function()
        return { fork_parent = answering(ok(nil)) }
      end,
      now = os.time,
      notify = nothing,
      background = nothing,
      log = setmetatable({}, { -- a callable table, as the LogPort is
        __call = function(_, line)
          log(line)
        end,
      }),
      config = config,
      bind_dir = nothing,
      bind_repo = nothing,
    }, cb)
  end

  ---The ObjectStore over `git`.
  local function objects_over(git)
    return require("lookout.orchestrator.object_store").new(FACTS, { git = git, shared = require("lookout.shell.ports").repo_share(), background = nothing, log = log })
  end

  ---An ObjectStore answering `reads` and holding no pin.
  local function objects_with(reads)
    return {
      reads = function()
        return reads
      end,
      pinned = function()
        return false
      end,
    }
  end

  ---The chosen repository's Session over `objects`, its last index holding no PR open.
  local function session_with(objects)
    return {
      facts = function()
        return vim.tbl_extend("force", FACTS, { head = GIT_FACTS.head })
      end,
      objects = function()
        return objects
      end,
      index_state = function()
        return { kind = "fresh", index = NO_PRS, at = 1, tried_at = 1 }
      end,
    }
  end

  ---HunkCache's hunks of #7 in a.lua, which the PR's list does not name; `overrides` in the place of reads.
  local function hunks(overrides, cb)
    local reads = vim.tbl_extend("force", {
      merge_base = answering(ok(BASE)),
      diff_files = answering(ok({})),
      diff = answering(ok({})),
      show = answering(ok({ "a" })),
    }, overrides)
    require("lookout.orchestrator.hunk_cache").new(session_with(objects_with(reads)), log):hunks({ number = 7, head_oid = HEAD, files = {} }, "a.lua", cb)
  end

  local HUNKS = { merge_base = BASE, diff = { path = "a.lua", status = "M", binary = false, hunks = {} }, base_lines = { "a" } }

  ---Checkouts whose worktree_list is `port`, for a repository without private checkouts.
  local function checkouts(port)
    return require("lookout.orchestrator.checkouts").new(session_with(objects_with({})), {
      git = {
        worktree_list = port,
        worktree_add = answering(ok(nil)),
        read_ref = answering(ok(nil)),
        update_ref = answering(ok({ moved = true })),
      },
      turns = require("lookout.async").lane(),
      notify = nothing,
      background = nothing,
      log = log,
      unsaved_under = require("lookout.shell.buffers").unsaved_under,
      config = {},
    })
  end

  ---@param resolved lookout.ResolvedTarget
  ---@return lookout.ReviewTarget
  local function target_of(resolved)
    return resolved.target
  end

  ---Targets over `ports` ({ log?, catch_up? }).
  local function targets(ports)
    return require("lookout.orchestrator.targets").new(objects_with({ log = ports.log }), {
      gh = {},
      git = { facts = answering(ok(GIT_FACTS)) },
      session = {},
      catch_up = ports.catch_up,
      log = log,
      config = {},
    })
  end

  ---Reviewed over `git`, its object reads answering a PR two commits past OLDER.
  local function reviewed(git, reads)
    local objects = objects_with(vim.tbl_extend("force", { rev_list_count = answering(ok(2)), is_ancestor = answering(ok(true)) }, reads or {}))
    return require("lookout.orchestrator.reviewed").new(objects, { git = git, repo = FACTS.github.repo, background = nothing, log = log })
  end

  ---Runs `call` with every process lookout starts handed to `port`.
  local function over_process(port, call)
    patch.with_patched(patch.field(require("lookout.shell.process"), "run", port), call)
  end

  local DOC = review_doc.empty(REVIEW_KEY)
  local LOADED = { kind = "writable", doc = DOC }

  ---A live tab's ReviewState, loaded, whose store's `method` is `port`.
  local function review_state(method, port)
    local store = { load = answering(ok({ loaded = LOADED, lost = {} })) }
    local function rev_id()
      return "tab-1"
    end
    local state = require("lookout.orchestrator.review_state").new(REVIEW_KEY, { store = store, rev_id = rev_id, now = os.time, log = log }, function()
      return true
    end)
    state:load(nothing)
    store[method] = port
    return state
  end

  local COMMIT = { sha = HEAD, parents = { OLDER }, subject = "Split util", body = "", author = "Ada", at = 1 }

  ---@class stale_work.EffectRow
  ---@field flow string    the module and what is asked of it
  ---@field port string    the port under test
  ---@field op string      the op a defect is answered with
  ---@field answers any    what that port answers in the control
  ---@field value any      what the caller then gets (after `seen`)
  ---@field seen (fun(value: any): any)?  the part of the caller's value compared (default: all of it)
  ---@field start fun(port: function, cb: fun(r: lookout.Result))

  ---@type stale_work.EffectRow[]
  local ROWS = {
    {
      flow = "session.lua, for_dir",
      port = "git.facts",
      op = "for_dir",
      answers = GIT_FACTS,
      value = "chosen",
      seen = function(session)
        return session:choice().kind
      end,
      start = function(port, cb)
        for_dir({ facts = port }, cb)
      end,
    },
    {
      flow = "session.lua, refresh",
      port = "gh.open_prs",
      op = "refresh",
      answers = NO_PRS,
      value = "fresh",
      seen = function(state)
        return state.kind
      end,
      start = function(port, cb)
        for_dir({ open_prs = port }, function(session)
          results.value_of(session, "for_dir"):refresh("manual", cb)
        end)
      end,
    },
    {
      flow = "object_store.lua, fetch_pr",
      port = "git.read_ref",
      op = "objects.fetch_pr",
      answers = HEAD, -- the ref is at the head already: nothing to fetch
      start = function(port, cb)
        objects_over({ read_ref = port }):fetch_pr(7, { head = HEAD }, cb)
      end,
    },
    {
      flow = "object_store.lua, the fetch queue",
      port = "git.fetch",
      op = "objects.fetch",
      start = function(port, cb)
        objects_over({ read_ref = answering(ok(nil)), fetch = port }):fetch_pr(7, { head = HEAD }, cb)
      end,
    },
    {
      flow = "object_store.lua, sync_heads",
      port = "git.list_refs",
      op = "objects.sync_heads",
      answers = { { ref = require("support.refs").of("o/r").pr(7), oid = HEAD } },
      start = function(port, cb)
        objects_over({ list_refs = port }):sync_heads({ { pr = 7, head = HEAD } }, cb)
      end,
    },
    {
      flow = "object_store.lua, a read",
      port = "git.show",
      op = "objects.read",
      answers = { "a" },
      value = { "a" },
      start = function(port, cb)
        objects_over({ show = port }):reads({ kind = "pr", pr = 7 }).show(HEAD, "a.lua", cb)
      end,
    },
    {
      flow = "object_store.lua, prune",
      port = "git.list_refs",
      op = "objects.prune",
      answers = {},
      start = function(port, cb)
        objects_over({ list_refs = port }):prune(NO_PRS, cb)
      end,
    },
    {
      flow = "object_store.lua, drop_reviewed",
      port = "git.read_ref",
      op = "objects.drop_reviewed",
      start = function(port, cb)
        objects_over({ read_ref = port }):drop_reviewed(7, cb)
      end,
    },
    {
      flow = "hunk_cache.lua, hunks",
      port = "reads.merge_base",
      op = "hunks",
      answers = BASE,
      value = HUNKS,
      start = function(port, cb)
        hunks({ merge_base = port }, cb)
      end,
    },
    {
      flow = "hunk_cache.lua, the shared rename detection",
      port = "reads.diff_files",
      op = "hunks",
      answers = {},
      value = HUNKS,
      start = function(port, cb)
        hunks({ diff_files = port }, cb)
      end,
    },
    {
      flow = "hunk_cache.lua, the shared base lines",
      port = "reads.show",
      op = "hunks",
      answers = { "a" },
      value = HUNKS,
      start = function(port, cb)
        hunks({ show = port }, cb)
      end,
    },
    {
      flow = "checkouts.lua, create",
      port = "git.worktree_list",
      op = "checkouts.create",
      answers = {},
      value = { root = ("/repo/.git/lookout/worktrees/%s-7"):format(require("lookout.core.repo").repo_key(FACTS.github.repo)) },
      start = function(port, cb)
        checkouts(port):create(7, HEAD, cb)
      end,
    },
    {
      flow = "checkouts.lua, cleanup_closed",
      port = "git.worktree_list",
      op = "checkouts.cleanup_closed",
      answers = {},
      start = function(port, cb)
        checkouts(port):cleanup_closed(cb)
      end,
    },
    {
      flow = "checkouts.lua, release",
      port = "git.worktree_list",
      op = "checkouts.release",
      answers = {},
      start = function(port, cb)
        checkouts(port):release(7, cb)
      end,
    },
    {
      flow = "targets.lua, a commit",
      port = "reads.log",
      op = "targets.resolve",
      answers = { COMMIT },
      value = { kind = "commit", sha = HEAD, parent = OLDER, subject = "Split util", message = "Split util", author = "Ada" },
      seen = target_of,
      start = function(port, cb)
        targets({ log = port }):resolve({ kind = "commit", rev = { kind = "full", sha = HEAD } }, cb)
      end,
    },
    {
      flow = "targets.lua, a catch-up",
      port = "catch_up",
      op = "targets.resolve",
      answers = { kind = "since_last_look", branch = "main", from = OLDER, to = HEAD, groups = {} },
      value = { kind = "since_last_look", branch = "main", from = OLDER, to = HEAD, groups = {} },
      seen = target_of,
      start = function(port, cb)
        targets({ catch_up = port }):resolve({ kind = "since" }, cb)
      end,
    },
    {
      flow = "reviewed.lua, read",
      port = "git.read_ref",
      op = "reviewed.read",
      answers = HEAD,
      value = { kind = "at_head" },
      start = function(port, cb)
        reviewed({ read_ref = port }):read(7, HEAD, cb)
      end,
    },
    {
      flow = "reviewed.lua, read's baseline",
      port = "reads.is_ancestor",
      op = "reviewed.read",
      answers = false,
      value = { kind = "behind", baseline = { reviewed = OLDER, commits = 2, rebased = true } },
      start = function(port, cb)
        reviewed({ read_ref = answering(ok(OLDER)) }, { is_ancestor = port }):read(7, HEAD, cb)
      end,
    },
    {
      flow = "reviewed.lua, record",
      port = "git.update_ref",
      op = "reviewed.record",
      answers = { moved = true },
      value = { moved = true },
      start = function(port, cb)
        reviewed({ update_ref = port }):record(7, HEAD, nil, cb)
      end,
    },
    {
      flow = "shell/git.lua",
      port = "process.run",
      op = "resolve_rev",
      answers = { stdout = HEAD .. "\n", stderr = "", code = 0, timed_out = false },
      value = HEAD,
      start = function(port, cb)
        over_process(port, function()
          require("lookout.shell.git").new("/repo", TIMEOUTS, nothing, log).resolve_rev("main", cb)
        end)
      end,
    },
    {
      flow = "shell/gh.lua",
      port = "process.run",
      op = "LookoutViewer",
      answers = { stdout = '{"data":{"viewer":{"login":"octocat"}}}', stderr = "", code = 0, timed_out = false },
      value = "octocat",
      start = function(port, cb)
        over_process(port, function()
          local binding = { cwd = "/repo", repo = FACTS.github.repo, on_dropped = nothing, log = log }
          require("lookout.shell.gh").new(binding, { gh_ms = 1000, submit_ms = 1000 }).viewer(cb)
        end)
      end,
    },
    {
      flow = "review_state.lua's save queue, load",
      port = "store.load",
      op = "store.load",
      answers = { loaded = LOADED, lost = {} },
      value = LOADED,
      start = function(port, cb)
        review_state("load", port):load(cb)
      end,
    },
    {
      flow = "review_state.lua's save queue, apply",
      port = "store.save",
      op = "store.save",
      answers = { doc = DOC, conflicts = {}, lost = {} },
      value = DOC,
      start = function(port, cb)
        review_state("save", port):apply({ { kind = "put_viewed", viewed = { path = "src/a.lua", blob = HEAD } } }, cb)
      end,
    },
    {
      flow = "review_state.lua's save queue, claim_submission",
      port = "store.claim_submission",
      op = "store.claim",
      answers = { kind = "claimed", doc = DOC },
      value = { kind = "claimed", doc = DOC },
      start = function(port, cb)
        review_state("claim_submission", port):claim_submission({}, cb)
      end,
    },
    {
      flow = "review_state.lua's save queue, settle_submission",
      port = "store.settle_submission",
      op = "store.settle",
      answers = { doc = DOC },
      value = DOC,
      start = function(port, cb)
        review_state("settle_submission", port):settle_submission({}, cb)
      end,
    },
  }

  ---@class stale_work.Outcome
  ---@field answers lookout.Result[]
  ---@field surfaced string[]
  ---@field order string[]   "answer" and "surface", as they came

  ---Starts `row` with its port under test being `port`; answers all that came of it once the caller was
  ---answered and what was scheduled by then ran.
  ---@param row stale_work.EffectRow
  ---@param port function
  ---@param on_answer fun()?  what the caller does with an answer
  ---@return stale_work.Outcome
  local function outcome(row, port, on_answer)
    local seen = { answers = {}, surfaced = {}, order = {} }
    logged = {}
    patch.with_patched(patch.field(require("lookout.async"), "surface", function(msg)
      vim.schedule(function() -- on the next tick, as the real one raises it
        seen.surfaced[#seen.surfaced + 1] = msg
        seen.order[#seen.order + 1] = "surface"
      end)
    end), function()
      row.start(port, function(r)
        seen.answers[#seen.answers + 1] = r
        seen.order[#seen.order + 1] = "answer"
        if on_answer then
          on_answer()
        end
      end)
      await(function()
        return #seen.answers > 0
      end, nil, row.flow .. " to answer")
      local drained = false
      vim.schedule(function()
        vim.schedule(function() -- after what the first tick scheduled
          drained = true
        end)
      end)
      await(function()
        return drained
      end, nil, "what was scheduled to run")
    end)
    return seen
  end

  ---@param seen stale_work.Outcome
  ---@param defect string
  local function surfaced_after_the_answer(seen, defect)
    eq({ "answer", "surface" }, seen.order, vim.inspect(seen))
    truthy(seen.surfaced[1]:find(defect, 1, true), seen.surfaced[1])
    truthy(seen.surfaced[1]:find("stack traceback", 1, true), seen.surfaced[1])
  end

  for _, row in ipairs(ROWS) do
    it(("INV-13: %s: a defect in %s is logged, answers local_failed{%s} once, then surfaces once"):format(row.flow, row.port, row.op), function()
      local seen = outcome(row, function()
        error("port defect")
      end)
      surfaced_after_the_answer(seen, "port defect")
      eq(seen.surfaced, logged, "the log is given the defect once, with its traceback")
      local e = results.error_of(seen.answers[1], row.flow, "local_failed")
      eq(row.op, e.op)
      truthy(e.detail:find("port defect", 1, true), e.detail)
    end)

    it(("INV-13: %s, control: %s answers, and so does the flow, its result once"):format(row.flow, row.port), function()
      local seen = outcome(row, answering(ok(row.answers)))
      eq({ "answer" }, seen.order, vim.inspect(seen))
      eq({}, logged)
      local value = results.value_of(seen.answers[1], row.flow)
      eq(row.value, row.seen and row.seen(value) or value)
    end)

    it(("INV-13: %s: a caller that raises on its answer is told nothing more, and its defect is logged and surfaces once"):format(row.flow), function()
      local seen = outcome(row, answering(ok(row.answers)), function()
        error("caller defect")
      end)
      surfaced_after_the_answer(seen, "caller defect")
      eq(seen.surfaced, logged)
      truthy(seen.answers[1].ok, vim.inspect(seen.answers[1]))
    end)
  end
end)

-- The catch-all's scanner, decided on sources written here, so a catch-all that finds nothing to flag
-- still proves it would catch a violation.

describe("stale work catch-all scanner", function()
  it("catch-all flags each path to the screen", function()
    eq({
      "line 1: names a view",
      "line 4: names a View",
      "line 2: names safe_buf",
      "line 3: names nvim_buf_",
      "line 5: names nvim_win_",
      "line 6: names nvim_exec_autocmds",
      "line 1: names lookout.shell.",
    }, screen_violations([[
local overlay_view = require("lookout.shell.overlay_view")
local sb = safe_buf
vim.api.nvim_buf_set_lines(0, 0, -1, false, {})
---@field port lookout.OverlayView
vim.api.nvim_win_get_cursor(0)
vim.api.nvim_exec_autocmds("User", {})
]]))
  end)

  it("catch-all accepts review, reviewed and viewed marks, and comments that mention a view", function()
    eq({}, screen_violations([[
-- hands its answer to Review, whose view draws it
local reviewed = require("lookout.orchestrator.reviewed")
---@param target lookout.ReviewTarget
local function relocate(viewed, preview)
  return viewed, preview, "Viewed"
end
]]))
  end)
end)
