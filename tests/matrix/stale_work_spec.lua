-- Owned rule: work for a left buffer or a closed review is discarded, never drawn (NFR-006, AS-020).
-- Owner: lua/lookout/async.lua (Generations, lookout.Token). After every await an orchestrator calls its
-- token and drops the work when it answers false (AD-2).
--
-- Rows:
--   owner        async.lua: a flow whose key is bumped or dropped mid-await sees its token answer false;
--                through async.run and async.await alone, a flow whose token is live resumes once, with
--                its port's answer, and a port answering twice raises in the port, never resuming it again.
--   siblings     orchestrator/overlay.lua (per bufnr): Overlay over a Session built as setup builds it
--                (Session.for_dir over session_ports(config), refreshed once), the real HunkCache and the
--                real overlay_view behind a recorder that announces each draw and clear with
--                `User LookoutOverlayChanged { bufnr }`, as setup's wiring does (types/overlay.lua), in a
--                copy of the CT-2 overlay world (real git behind the shim). With LOOKOUT_SLOW_GIT
--                delaying `git diff`, a buffer entered and left while its diff runs gets no draw and no
--                clear: nothing on screen, and a listener on LookoutOverlayChanged never runs for it; the
--                buffer entered next, still entered when its slow diff answers, is drawn exactly once.
--                orchestrator/review.lua (per tab): through setup in a copy of the CT-5 review world, the
--                review tab's view (shell/tab, which the file pane's shows also reach) recorded per tab.
--                Each awaited step is held (LOOKOUT_SLOW_GIT on its git subcommand, the stand-in gh's
--                delay, or the review file's lock held as another Neovim's save would) while `:Review
--                close` closes the tab: once the answer comes, nothing reaches the closed tab's view, no
--                LookoutReviewChanged fires, nothing is said and no tab opens. The steps: reviewed:read
--                (the first load), targets:resolve (R), and the awaited effects open_file (<CR>),
--                goto_worktree (gF), load_files (a commit narrowed to), record_reviewed and apply
--                (<Space>) with the reload fan-out (FocusGained) queued behind it, whose edit is still
--                stored; `:Review worktree`'s reopen after Checkouts:create; interdiff:compute (i, a tab
--                whose reviewed ref is behind the head); and branch:on_change (an edit of a branch review's
--                file, once the debounce ran). Each has a control: the same step for a tab left open does
--                reach the screen.
--                orchestrator/comments.lua (per tab: handle.current): through setup in a copy of the CT-6
--                comments world, with Comments' views recorded as well (shell/composer, shell/thread_view,
--                shell/submit_view and the pane's signs, file_pane:set_signs). The tab is closed while
--                Comments awaits the threads read as the tab opens (the stand-in gh's delay), the drift
--                read placing a draft written before a push (R; LOOKOUT_SLOW_GIT on `git show`), a reply
--                (<C-s> in the thread view, GitHub's refusal delayed) and a submission (confirm, GitHub's
--                rejection delayed): no float, no sign, no notification, no LookoutReviewChanged, no tab.
--                The controls get the threads' signs, the draft's sign, GitHub's reason in the thread view
--                and the rejection's reasons.
--                orchestrator/history.lua (per bufnr): through setup in a copy of the CT-5 review world,
--                with shell/peek recorded. A blame (<leader>rb, `git blame` held) of a buffer left before it
--                answers (BufLeave: history:buf_leave) shows nothing; one blamed again before it answers
--                shows only the newer blame's float. A catch-up itself is never stale (it always answers,
--                NFR-022), so its row is the review tab it opens: `:Review since <rev>` closed while its
--                files are read gets nothing.
--                orchestrator/review_state.lua (per tab): over the real shell/store, an apply and a reload
--                held by the review file's lock while the tab's token goes stale: no subscriber is called,
--                both callers are answered and the edit is stored; the control, live, fans out both.
--   not covered  Comments' other awaits: the composer's read of the lines it anchors to (c, S), the
--                resolve toggle (<C-r>), copy_notes' drift reads (y) and the claim, settle and my-reviews
--                query of a submission retried with s. No row here drives them; catch-all 1 holds each to
--                calling handle.current() right after its await, as the rows above prove it drops the rest.
--                The overlay's path through setup's wiring (its BufEnter and BufLeave handlers) is
--                AS-020's, in tests/acceptance/overlay_spec.lua.
--   catch-all 1  every lua/lookout/orchestrator/*.lua calling async.await or async.all, exemptions aside,
--                obtains a lookout.Token and calls it right after each await.
--   catch-all 2  no exempt file (session, object_store, hunk_cache, checkouts, targets, reviewed,
--                branch_review, interdiff) names view, safe_buf, nvim_buf_, nvim_win_ or
--                nvim_exec_autocmds, or requires a lookout.shell. module: it has no path to the screen.

local ROOT = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h"))

---The named exemptions: they draw nothing and hand each result to a caller that checks its own token.
local EXEMPT = {
  ["session.lua"] = true,
  ["object_store.lua"] = true,
  ["hunk_cache.lua"] = true,
  ["checkouts.lua"] = true,
  ["targets.lua"] = true,
  ["reviewed.lua"] = true,
  ["branch_review.lua"] = true,
  ["interdiff.lua"] = true,
}

-- Static analysis of Lua source --------------------------------------------------------------------

local function read(path)
  local fd = assert(io.open(path, "rb"), "cannot read " .. path)
  local text = fd:read("*a")
  fd:close()
  return text
end

local function blank(s)
  return (s:gsub("[^\n]", " "))
end

---The source with comments (and, unless kept, string bodies) blanked to spaces: the same length and
---the same line breaks, so a position in the result is a position in the source.
---@param src string
---@param keep { strings: boolean?, annotations: boolean? }
---@return string
local function mask(src, keep)
  local out, i, n = {}, 1, #src
  while i <= n do
    local j = src:find("[-\"'%[]", i)
    if not j then
      out[#out + 1] = src:sub(i)
      break
    end
    out[#out + 1] = src:sub(i, j - 1)
    i = j
    local c = src:sub(i, i)
    local long = src:match("^%[(=*)%[", c == "[" and i or i + 2)
    if c == "-" and src:sub(i + 1, i + 1) ~= "-" then
      out[#out + 1] = c
      i = i + 1
    elseif c == "-" then -- a comment: long, a ---@ annotation, or to the end of the line
      local stop
      if long then
        local _, e = src:find("]" .. long .. "]", i + 4 + #long, true)
        stop = e or n
      else
        stop = (src:find("\n", i, true) or n + 1) - 1
      end
      local text = src:sub(i, stop)
      out[#out + 1] = (keep.annotations and not long and text:match("^%-%-%-@")) and text or blank(text)
      i = stop + 1
    elseif c == "[" and long then -- a long string
      local open = #long + 2
      local _, e = src:find("]" .. long .. "]", i + open, true)
      e = e or n
      local body = src:sub(i + open, e - open)
      out[#out + 1] = src:sub(i, i + open - 1) .. (keep.strings and body or blank(body)) .. src:sub(e - open + 1, e)
      i = e + 1
    elseif c == "[" then
      out[#out + 1] = c
      i = i + 1
    else -- a quoted string
      local k = i + 1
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
      local body = src:sub(i + 1, k - 1)
      out[#out + 1] = c .. (keep.strings and body or blank(body)) .. src:sub(k, k)
      i = k + 1
    end
  end
  return table.concat(out)
end

local function line_of(text, pos)
  local _, breaks = text:sub(1, pos - 1):gsub("\n", "")
  return breaks + 1
end

local function closing_paren(code, open)
  local depth = 0
  for p = open, #code do
    local ch = code:sub(p, p)
    if ch == "(" then
      depth = depth + 1
    elseif ch == ")" then
      depth = depth - 1
      if depth == 0 then
        return p
      end
    end
  end
  return #code
end

---What follows an await call: the rest of the line its call closes on, and the next line holding code.
local function after(code, close)
  local line_end = code:find("\n", close + 1, true) or #code + 1
  local s = line_end + 1
  while s <= #code do
    local e = code:find("\n", s, true) or #code + 1
    if code:sub(s, e - 1):find("%S") then
      return code:sub(close + 1, e - 1)
    end
    s = e + 1
  end
  return code:sub(close + 1)
end

local TOKEN = "lookout%.Token%f[^%w_]"

---Names typed lookout.Token in ---@ annotations: params, fields, inline shapes, an annotated local.
---@param src string
---@return table<string, true>
local function annotated_tokens(src)
  local names = {}
  for line in (src .. "\n"):gmatch("([^\n]*)\n") do
    local annotation = line:match("^%s*%-%-%-@(.*)$")
    if annotation then
      local name = annotation:match("^param%s+([%a_][%w_]*)%??%s+" .. TOKEN)
        or annotation:match("^field%s+([%a_][%w_]*)%??%s+" .. TOKEN)
      if name then
        names[name] = true
      end
      for shaped in annotation:gmatch("([%a_][%w_]*)%??%s*:%s*" .. TOKEN) do
        names[shaped] = true
      end
    end
  end
  for name in src:gmatch("%-%-%-@type%s+" .. TOKEN .. "[^\n]*\n%s*local%s+([%a_][%w_]*)") do
    names[name] = true
  end
  return names
end

---Field names the shared type declarations (lua/lookout/types/*.lua) type lookout.Token, e.g. ReviewHandle.current.
---@return table<string, true>
local function shared_token_fields()
  local names = {}
  for _, path in ipairs(vim.fn.globpath(ROOT .. "/lua/lookout/types", "*.lua", false, true)) do
    for name in pairs(annotated_tokens(read(path))) do
      names[name] = true
    end
  end
  return names
end

---Catch-all (1) over one orchestrator's source: the violations, one line each (empty when it conforms).
---@param src string
---@param shared table<string, true>  token field names declared in types/
---@return string[]
local function token_violations(src, shared)
  local code = mask(src, {})
  local with_strings = mask(src, { strings = true })
  local violations = {}

  local aliases, bindings = {}, {}
  for at, alias in with_strings:gmatch("()local%s+([%a_][%w_]*)%s*=%s*require%s*%(?%s*[\"']lookout%.async[\"']") do
    aliases[#aliases + 1] = alias
    bindings[at] = true
  end
  local mentions = 0
  for _ in with_strings:gmatch("[\"']lookout%.async[\"']") do
    mentions = mentions + 1
  end
  if mentions ~= #aliases then
    violations[#violations + 1] = "binds lookout.async other than `local x = require(\"lookout.async\")`"
  end

  local awaits = {} ---@type integer[]  position of each await call's open paren
  for _, alias in ipairs(aliases) do
    for at in code:gmatch("()%f[%w_]" .. alias .. "%f[^%w_]") do
      local member, paren = code:match("^%s*%.%s*([%a_][%w_]*)%s*()", at + #alias)
      local binding_at = code:sub(1, at - 1):match("()local%s+$")
      if not (binding_at and bindings[binding_at]) then
        if not member then
          violations[#violations + 1] = ("line %d: uses %s other than as %s.<member>"):format(line_of(code, at), alias, alias)
        elseif member == "await" or member == "all" then
          if code:sub(paren, paren) == "(" then
            awaits[#awaits + 1] = paren
          else
            violations[#violations + 1] = ("line %d: takes %s.%s without calling it"):format(line_of(code, at), alias, member)
          end
        end
      end
    end
  end
  if #awaits == 0 then
    return violations
  end

  local tokens = vim.tbl_extend("force", {}, shared, annotated_tokens(src))
  for name in code:gmatch("([%a_][%w_]*)%s*=%s*[%a_][%w_%.]*:bump%s*%(") do
    tokens[name] = true
  end
  if vim.tbl_isempty(tokens) then
    violations[#violations + 1] = "awaits but obtains no lookout.Token (gens:bump, or a param or field typed lookout.Token)"
    return violations
  end
  table.sort(awaits)
  for _, open in ipairs(awaits) do
    local window = after(code, closing_paren(code, open))
    local checked = false
    for name in pairs(tokens) do
      checked = checked or window:find("%f[%w_]" .. name .. "%s*%(%s*%)") ~= nil
    end
    if not checked then
      violations[#violations + 1] = ("line %d: no token call right after this await"):format(line_of(code, open))
    end
  end
  return violations
end

---Catch-all (2) over one exempt module's source: each way it names the screen.
---@param src string
---@return string[]
local function screen_violations(src)
  local text = mask(src, { strings = true, annotations = true })
  local violations = {}
  local function flag(at, what)
    if at then
      violations[#violations + 1] = ("line %d: names %s"):format(line_of(text, at), what)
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
  ---A flow shaped like an orchestrator's: bump the key's token, await a port the event loop answers,
  ---call the token, and draw only when it is current.
  local function flow(async, gens, key, drawn, delay)
    local token = gens:bump(key)
    async.run(function()
      local r = async.await(function(cb)
        vim.defer_fn(function()
          cb({ ok = true, value = key })
        end, delay)
      end)
      if not token() then
        drawn[#drawn + 1] = { key = key, dropped = true }
        return
      end
      drawn[#drawn + 1] = { key = key, value = r.value }
    end)
  end

  it("owner: work for a buffer left mid-await is dropped before drawing", function()
    local async = require("lookout.async")
    local gens, drawn = async.Generations.new(), {}
    flow(async, gens, 1, drawn, 20)
    gens:drop(1) -- BufLeave
    await(function()
      return #drawn == 1
    end, nil, "the flow to finish")
    eq({ { key = 1, dropped = true } }, drawn)
  end)

  it("owner: work for a review closed mid-await is dropped before drawing", function()
    local async = require("lookout.async")
    local gens, drawn = async.Generations.new(), {}
    flow(async, gens, "tab:3", drawn, 20)
    gens:drop("tab:3") -- the tab closed
    await(function()
      return #drawn == 1
    end, nil, "the flow to finish")
    eq({ { key = "tab:3", dropped = true } }, drawn)
  end)

  it("owner: a re-edited buffer draws only its latest flow's work", function()
    local async = require("lookout.async")
    local gens, drawn = async.Generations.new(), {}
    flow(async, gens, 5, drawn, 40) -- the first edit's flow answers last
    flow(async, gens, 5, drawn, 5) -- the second edit bumps the key
    await(function()
      return #drawn == 2
    end, nil, "both flows to finish")
    eq({ { key = 5, value = 5 }, { key = 5, dropped = true } }, drawn)
  end)

  it("owner: work for a buffer still current is drawn", function()
    local async = require("lookout.async")
    local gens, drawn = async.Generations.new(), {}
    flow(async, gens, 2, drawn, 5)
    flow(async, gens, 9, drawn, 5)
    gens:drop(9) -- another buffer's leave does not touch buffer 2's work
    await(function()
      return #drawn == 2
    end, nil, "both flows to finish")
    table.sort(drawn, function(a, b)
      return a.key < b.key
    end)
    eq({ { key = 2, value = 2 }, { key = 9, dropped = true } }, drawn)
  end)

  it("owner: through async.run and async.await, a flow with a live token resumes once, with its port's answer", function()
    local async = require("lookout.async")
    local gens = async.Generations.new()
    local token = gens:bump(4)
    local resumed = {}
    async.run(function()
      local r = async.await(function(cb)
        vim.defer_fn(function()
          cb({ ok = true, value = "hunks" })
        end, 10)
      end)
      resumed[#resumed + 1] = { live = token(), answer = r }
    end)
    eq({}, resumed, "the flow waits for its port")
    await(function()
      return #resumed > 0
    end, nil, "the flow to resume")
    vim.wait(50, function()
      return false
    end, 10)
    eq({ { live = true, answer = { ok = true, value = "hunks" } } }, resumed)
  end)

  it("owner: a port answering twice raises in the port and never resumes the flow again", function()
    local async = require("lookout.async")
    local resumed, second = 0, nil
    async.run(function()
      async.await(function(cb)
        vim.defer_fn(function()
          cb({ ok = true, value = 1 })
          second = { pcall(cb, { ok = true, value = 2 }) }
        end, 10)
      end)
      resumed = resumed + 1
    end)
    await(function()
      return second ~= nil
    end, nil, "both answers")
    eq(false, second[1], "the second answer raised")
    truthy(tostring(second[2]):find("answered twice", 1, true), tostring(second[2]))
    eq(1, resumed)
  end)

  it("catch-all 1: every orchestrator that awaits calls its lookout.Token right after each await", function()
    local shared = shared_token_fields()
    local failures = {}
    for _, path in ipairs(orchestrators()) do
      local name = vim.fs.basename(path)
      if not EXEMPT[name] then
        for _, v in ipairs(token_violations(read(path), shared)) do
          failures[#failures + 1] = ("orchestrator/%s %s"):format(name, v)
        end
      end
    end
    eq({}, failures)
  end)

  it("catch-all 2: no exempt orchestrator has a path to the screen", function()
    local failures = {}
    for _, path in ipairs(orchestrators()) do
      local name = vim.fs.basename(path)
      if EXEMPT[name] then
        for _, v in ipairs(screen_violations(read(path))) do
          failures[#failures + 1] = ("orchestrator/%s %s"):format(name, v)
        end
      end
    end
    eq({}, failures)
  end)
end)

-- The rows ----------------------------------------------------------------------------------------------

local world = require("support.world")

---Runs the event loop for `ms` with nothing to wait for (an absence is checked after it).
local function settle(ms)
  vim.wait(ms, function()
    return false
  end, 10)
end

-- The overlay row: Overlay over a Session built as setup builds it ----------------------------------

describe("sibling: orchestrator/overlay.lua (per bufnr)", function()
  local ow = require("acceptance.support.overlay_world")

  ---Answers what `start(cb)` called back with, running the event loop until it did.
  local function answer_of(start, what)
    local got
    start(function(r)
      got = r
    end)
    return await(function()
      return got
    end, 4 * world.WAIT_MS, what)
  end

  ---The shim's completed `git diff` calls naming `path`.
  local function diffs_of(path)
    return vim.tbl_filter(function(c)
      return vim.tbl_contains(c.argv, path)
    end, world.git_calls("diff"))
  end

  ---Opens a repository file in the current window, running no autocmd: lookout's are not set up here.
  local function open(r, path)
    vim.cmd("noautocmd edit " .. vim.fn.fnameescape(r:path(path)))
    return vim.api.nvim_get_current_buf()
  end

  ---A copy of the CT-2 overlay world whose index lists #142 (src/auth.lua lines 40-41) and #210
  ---(src/third.lua line 3): the Session built as setup builds it and refreshed once (heads synced), and
  ---an Overlay over it, the real HunkCache and the real overlay_view behind a recorder of every draw
  ---and clear, which fires `User LookoutOverlayChanged { bufnr }` after each as setup's wiring does.
  ---`w.events` listens for that User event from before the first load.
  local function overlay_world()
    for name in pairs(package.loaded) do
      if name == "lookout" or vim.startswith(name, "lookout.") then
        package.loaded[name] = nil -- a fresh lookout, as a new Neovim session loads it
      end
    end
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
    w.overlay = require("lookout.orchestrator.overlay").new(session, require("lookout.orchestrator.hunk_cache").new(session), {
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
    world.slow_git({ diff = 800 })
    local auth = open(w.repo, ow.AUTH)
    w.overlay:buf_enter(auth)
    settle(150)
    eq({}, diffs_of(ow.AUTH), "precondition: the left buffer's diff has not answered yet")
    w.overlay:buf_leave(auth) -- BufLeave mid-await

    local third = open(w.repo, ow.THIRD)
    w.overlay:buf_enter(third)
    await(function()
      return #diffs_of(ow.AUTH) > 0 and #diffs_of(ow.THIRD) > 0
    end, 4 * world.WAIT_MS, "both slow diffs to answer")
    await(function()
      return #w.calls_for(third) > 0
    end, nil, "the entered buffer's draw")
    settle(300)

    eq({}, w.calls_for(auth), "the left buffer's work reached the view")
    eq({ marks = {}, labels = {} }, ow.view(auth), "nothing drawn into the left buffer")
    eq(0, w.events.count("LookoutOverlayChanged", auth), "a LookoutOverlayChanged ran for the left buffer")
    eq({ "draw" }, w.calls_for(third), "the entered buffer is drawn once")
    eq(1, w.events.count("LookoutOverlayChanged", third), "one LookoutOverlayChanged for the entered buffer")
    eq({ marks = { [3] = { "exact:open" } }, labels = { [3] = { "#210 heidi · force pushed" } } }, ow.view(third))
  end)

  it("a buffer entered again after leaving draws only the latest load's work", function()
    local w = overlay_world()
    world.slow_git({ diff = 800 })
    local auth = open(w.repo, ow.AUTH)
    w.overlay:buf_enter(auth)
    settle(150)
    w.overlay:buf_leave(auth)
    w.overlay:buf_enter(auth) -- a new load, whose token is the only live one
    await(function()
      return #w.calls_for(auth) > 0
    end, 4 * world.WAIT_MS, "the latest load's draw")
    settle(300)
    eq({ "draw" }, w.calls_for(auth), "one draw: the first load's late answer is dropped")
    eq(1, w.events.count("LookoutOverlayChanged", auth), "one LookoutOverlayChanged: the latest load's")
    eq({ [40] = { "exact:open" }, [41] = { "exact:open" } }, ow.marks(auth))
  end)
end)

-- A review file's lock held by this test -----------------------------------------------------------------

---Holds the exclusive flock shell/store takes on `lock` (its own descriptor, so the store's attempts find
---it busy and retry every 20 ms, for up to 2 s), as another Neovim mid-save would. Answers the release.
---@param lock string
---@return fun() release
local function hold_lock(lock)
  local ffi = require("ffi")
  pcall(ffi.cdef, "int flock(int fd, int operation);") -- raises only when declared before (shell/store)
  vim.fn.mkdir(vim.fs.dirname(lock), "p")
  local fd = assert(vim.uv.fs_open(lock, "a", 420))
  local LOCK_EX, LOCK_NB, LOCK_UN = 2, 4, 8
  assert(ffi.C.flock(fd, LOCK_EX + LOCK_NB) == 0, "the review file's lock is free: " .. lock)
  return function()
    ffi.C.flock(fd, LOCK_UN)
    vim.uv.fs_close(fd)
  end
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
-- (LOOKOUT_SLOW_GIT on its git subcommand, the stand-in gh's delay, or the review file's lock held as
-- another Neovim's save would) while its work goes stale; once its answer comes, nothing it would show
-- reaches the screen. Each step has a control: the same step left current does reach it.

local rw = require("acceptance.support.review_world")
local cw = require("acceptance.support.comments_world")
local gh = require("support.gh")

local SLOW = 500 -- far longer than the 150 to 300 ms each step runs before its `pending` check
local DEMO = { host = "github.com", owner = "lookout", name = "demo" }
local KEY = { kind = "pr", n = rw.PR }
local REVIEWED_REF = "refs/lookout/reviewed/" .. rw.PR
local SUBMIT_OP = "LookoutAddPullRequestReview"

local function review(...)
  vim.api.nvim_cmd({ cmd = "Review", args = { ... } }, {})
end

local function press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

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
  require("lookout").setup(w:setup_opts())
  return w, view
end

---`:Review 142`, its panel and its first file; answers the review tab.
---@return integer
local function open_review()
  review(tostring(rw.PR))
  await(function()
    return rw.panel() ~= nil and rw.file(rw.panel_lines(), "src/auth.lua") ~= nil
  end, 2 * world.WAIT_MS, "the review panel of #142")
  await(function()
    local _, buf = rw.pane()
    return buf ~= nil and vim.deep_equal(rw.lines("head", "src/auth.lua"), rw.buf_lines(buf))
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

---Delays git subcommand `sub` from now on, logging every git call.
local function delay(sub)
  world.git_log()
  world.slow_git({ [sub] = SLOW })
end

---The completed git calls of subcommand `sub` whose argv holds `arg` (any, without it).
local function completed(sub, arg)
  return vim.tbl_filter(function(c)
    return arg == nil or vim.tbl_contains(c.argv, arg)
  end, world.git_calls(sub))
end

---Answers, from now on, whether the delayed `sub` call naming `arg` completed, after asserting it has
---not yet: the awaited step is running.
local function pending(sub, arg)
  eq({}, completed(sub, arg), ("precondition: the delayed git %s has not answered"):format(sub))
  return function()
    return #completed(sub, arg) > 0
  end
end

---@class stale_work.Seen
---@field view string[]       the screen's calls (stale_work.ViewRecord)
---@field events table[]      LookoutReviewChanged data
---@field messages string[]   vim.notify lines
---@field new_tabs integer

---The view armed on `tab`, and the User events, messages and tabs counted from now on; the returned
---function answers what reached the screen since.
---@param tab integer
---@param view stale_work.ViewRecord
---@return fun(): stale_work.Seen
local function watch(tab, view)
  view.arm(tab)
  local events, messages, tabs = {}, #world.notifications(), #vim.api.nvim_list_tabpages()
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
    }
  end
end

---`:Review close` of a review tab.
---@param tab integer
local function close(tab)
  vim.api.nvim_set_current_tabpage(tab)
  review("close")
  await(function()
    return not vim.api.nvim_tabpage_is_valid(tab)
  end, nil, "the review tab to close")
end

---@class stale_work.ReviewCase
---@field step string    the awaited step
---@field shows string   what its answer puts on screen for work still current
---@field world (fun(): review_world.World)?  builds, serves and enters the world (default: review_world)
---@field begin fun(w: review_world.World): integer, (fun(): boolean)?, fun()?
---  starts the step and answers once it is under way: the tab, whether the delayed answer came (nil:
---  wait SLOW), and what lets it come (a held lock's release; nil: time alone)
---@field stale (fun(tab: integer, w: review_world.World))?  what makes the work stale (default: close(tab))
---@field when string?   the stale case's name for that (default: "a tab closed while it is awaited")
---@field reached (fun(seen: stale_work.Seen): boolean)?  the control's proof (default: any call, event or tab)
---@field stored fun(w: review_world.World)?  checked after the stale case: what it kept
---@field then_ms integer?  how long the rest of the step runs after that answer (default 400)

---Runs `c` with its work made stale mid-step (`stales`) or left current (the control), and answers what
---reached the screen once the step's answer came.
---@param c stale_work.ReviewCase
---@param stales boolean
---@return stale_work.Seen seen
---@return review_world.World w
local function run_case(c, stales)
  local w, view = start(c.world)
  local tab, answered, release = c.begin(w)
  local ok, seen = xpcall(function()
    if stales then
      (c.stale or close)(tab, w)
    end
    local since = watch(tab, view)
    if release then
      release()
      release = nil
    end
    if answered then
      await(answered, 4 * world.WAIT_MS, "the delayed answer")
    else
      settle(SLOW)
    end
    settle(c.then_ms or 400)
    return since()
  end, debug.traceback)
  if release then
    release()
  end
  if not ok then
    error(seen, 0)
  end
  if vim.api.nvim_tabpage_is_valid(tab) and vim.t[tab].lookout_panel ~= nil then
    close(tab) -- the control's tab, closed while lookout is loaded
  end
  return seen, w
end

---The stale case and the control of every case.
---@param cases stale_work.ReviewCase[]
local function rows(cases)
  for _, c in ipairs(cases) do
    it(("%s: %s gets no draw, no LookoutReviewChanged, no message, no tab"):format(c.step, c.when or "a tab closed while it is awaited"), function()
      local seen, w = run_case(c, true)
      eq({ view = {}, events = {}, messages = {}, new_tabs = 0 }, seen)
      if c.stored then
        c.stored(w)
      end
    end)

    it(("%s, control: %s gets %s"):format(c.step, c.when and "work left current" or "a tab left open", c.shows), function()
      local seen = run_case(c, false)
      local reached = c.reached and c.reached(seen) or (#seen.view + #seen.events + seen.new_tabs > 0)
      truthy(reached, "nothing reached the screen: " .. vim.inspect(seen))
    end)
  end
end

-- The review row: Review through setup, in the CT-5 review world -----------------------------------------

describe("sibling: orchestrator/review.lua (per tab), through setup", function()
  rows({
    {
      step = "reviewed:read (the tab's first load)",
      shows = "the panel and the first file",
      begin = function()
        delay("for-each-ref")
        review(tostring(rw.PR))
        local tab = review_tab(4 * world.WAIT_MS)
        eq({ "" }, rw.panel_lines(tab), "precondition: the panel is not drawn yet")
        return tab, pending("for-each-ref", REVIEWED_REF)
      end,
    },
    {
      step = "targets:resolve (R re-reads the PR)",
      shows = "the redrawn panel",
      begin = function(w)
        local tab = open_review()
        w:serve({ detail_delay_ms = SLOW })
        local before = gh.count(rw.OPS.detail)
        rw.focus_panel("^#142")
        press("R")
        await(function()
          return gh.count(rw.OPS.detail) > before
        end, 4 * world.WAIT_MS, "R's PR read to start")
        return tab
      end,
    },
    {
      step = "open_file (<CR> on a file)",
      shows = "the file",
      begin = function()
        local tab = open_review()
        delay("show")
        rw.focus_file("src/user.lua")
        press("<CR>")
        settle(150)
        return tab, pending("show")
      end,
    },
    {
      step = "goto_worktree (gF)",
      shows = "the working tree's file in a new tab",
      begin = function()
        local tab = open_review()
        delay("diff")
        rw.focus(assert(rw.pane()), 40)
        press("gF")
        settle(150)
        return tab, pending("diff")
      end,
    },
    {
      step = "load_files (<CR> on a commit narrows to it)",
      shows = "the narrowed panel",
      begin = function()
        local tab = open_review()
        rw.focus_panel("^▸ Commits")
        press("<CR>") -- the section unfolds: a redraw, no read
        await(function()
          return rw.find(rw.panel_lines(), "Harden session cookie") ~= nil
        end, nil, "the commit list")
        delay("diff")
        rw.focus_panel("Harden session cookie")
        press("<CR>")
        settle(150)
        return tab, pending("diff")
      end,
    },
    {
      step = "record_reviewed (<Space>, the head's first review work)",
      shows = "the panel and the next unviewed file",
      begin = function()
        local tab = open_review()
        delay("update-ref")
        rw.focus_file("src/auth.lua")
        press("<Space>")
        settle(150)
        return tab, pending("update-ref", REVIEWED_REF)
      end,
    },
    {
      step = "apply (<Space>'s save) and the reload fan-out (FocusGained) behind it",
      shows = "the panel with the viewed mark",
      begin = function(w)
        local tab = open_review()
        local release = hold_lock(review_lock(w.git_dir, DEMO, KEY))
        rw.focus_file("src/user.lua")
        press("<Space>") -- the viewed mark's save waits for the lock
        vim.api.nvim_exec_autocmds("FocusGained", { modeline = false }) -- the reload queues behind it
        settle(150)
        return tab, nil, release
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
          on_dropped = function() end,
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
        delay("worktree")
        review("worktree")
        settle(150)
        return tab, pending("worktree", "add")
      end,
      then_ms = 2 * SLOW + 400, -- the reopen reads `git worktree list` next, delayed as well
    },
    {
      step = "interdiff:compute (i: the changes since the last-reviewed head)",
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
          return rw.find(rw.panel_lines(), "^↻ 1 commits? since your last look") ~= nil
        end, nil, "the ↻ line")
        delay("diff")
        rw.focus(assert(rw.panel()), 1)
        press("i")
        settle(150)
        return tab, pending("diff")
      end,
    },
    {
      step = "branch:on_change (an edit of a branch review's file, after the debounce)",
      shows = "the file's redrawn diff",
      world = function()
        local w = review_world()
        w.repo:checkout("feature/notes", { create = true })
        local util = rw.lines("base", "src/util.lua")
        util[2] = 'local t2 = "two"'
        w.repo:commit({ ["src/util.lua"] = rw.text(util) }, "Tune util") -- a branch without a PR
        return w
      end,
      begin = function(w)
        review()
        await(function()
          return rw.panel() ~= nil and rw.file(rw.panel_lines(), "src/util.lua") ~= nil
        end, 2 * world.WAIT_MS, "the branch review's panel")
        rw.focus_file("src/util.lua")
        press("<CR>")
        local buf = await(function()
          local _, b = rw.pane()
          return b and vim.endswith(vim.api.nvim_buf_get_name(b), "/src/util.lua") and b
        end, nil, "the working file in the pane")
        local tab = vim.api.nvim_get_current_tabpage()
        delay("show")
        vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "-- edited" })
        vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf, modeline = false })
        settle(300) -- the 150 ms debounce, then BranchReview's read of the merge base's file
        return tab, pending("show", w.repo:rev("main") .. ":src/util.lua")
      end,
    },
  })
end)

-- The comments row: Comments' awaited work, dropped once handle.current() answers false ---------------------------

---<CR> on the open thread's panel entry; answers once its reply area is the current window.
local function open_thread()
  rw.focus_panel("should this be httpOnly%?$")
  press("<CR>")
  return await(function()
    return cw.editing()
  end, nil, "the thread view's reply area")
end

---The comments world (CT-6: #142 with its threads), served with `opts` (comments_world.ServeOpts), the
---threads read delayed `threads_ms` and addPullRequestReview answered by `submit` when given; entered.
---@param opts { serve: comments_world.ServeOpts?, threads_ms: integer?, submit: table? }
---@return fun(): review_world.World
local function comments_world(opts)
  return function()
    local w = cw.new()
    local serve = vim.deepcopy(opts.serve or {})
    local responses = {}
    if opts.threads_ms then
      local fd = assert(io.open(cw.serve(w).path, "rb"))
      local threads = vim.json.decode(fd:read("*a")).responses[cw.OPS.threads]
      fd:close()
      for _, r in ipairs(threads) do
        r.delay_ms = opts.threads_ms
      end
      responses[cw.OPS.threads] = threads
    end
    responses[SUBMIT_OP] = opts.submit and { opts.submit } or nil
    serve.review = { responses = responses }
    cw.serve(w, serve)
    w:enter()
    return w
  end
end

---GitHub's recorded rejection of a review (tests/fixtures/graphql/submit/my_reviews.json), answered
---after SLOW.
local function rejected()
  local f = fixture("graphql/submit/my_reviews.json").rejected
  return { stdout = f.stdout, stderr = f.stderr, exit = f.exit, delay_ms = SLOW, repeats = true }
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
      world = comments_world({ threads_ms = SLOW }),
      begin = function()
        local before = gh.count(cw.OPS.threads)
        review(tostring(rw.PR))
        local tab = review_tab(4 * world.WAIT_MS)
        await(function()
          return gh.count(cw.OPS.threads) > before
        end, 4 * world.WAIT_MS, "the threads read to start")
        return tab
      end,
      reached = called("file_pane.set_signs"),
      -- the stand-in gh answers SLOW after the read started, so after the close that follows it at
      -- once; the 600 ms that follow that answer leave the placement it starts time to reach the signs
      then_ms = 600,
    },
    {
      step = "Comments: the drift read placing a draft written before a push (R)",
      shows = "the draft's sign on its moved line",
      world = comments_world({}),
      begin = function(w)
        local tab = open_review()
        local head = w:pr().head
        rw.focus(assert(rw.pane()), 40)
        press("c")
        await(cw.editing, nil, "the composer")
        press("<Esc>ggcGfollow me<Esc>")
        vim.api.nvim_cmd({ cmd = "write" }, {})
        if rw.in_float() then
          vim.api.nvim_cmd({ cmd = "close" }, {})
        end
        await(function()
          return #cw.drafts(w) == 1
        end, nil, "the draft stored")
        local pushed = rw.lines("head", "src/auth.lua")
        table.insert(pushed, 1, "-- pushed on top")
        w:push({ ["src/auth.lua"] = pushed }, "Push on top")
        cw.serve(w)
        delay("show")
        rw.focus_panel("^#142")
        press("R")
        -- the drift reads the draft's file at its commit, then at the pushed head: the second is held
        await(function()
          return #completed("show", head .. ":src/auth.lua") > 0
        end, 4 * world.WAIT_MS, "the drift's read of the draft's commit")
        return tab
      end,
      reached = called("file_pane.set_signs"),
    },
    {
      step = "Comments: a reply (<C-s> in the thread view), GitHub's refusal on its way",
      shows = "GitHub's reason",
      world = comments_world({ serve = { reply = "locked", delay_ms = SLOW } }),
      begin = function()
        local tab = open_review()
        open_thread()
        press("<Esc>ggcGplease reconsider<Esc>")
        local before = gh.count(cw.OPS.reply)
        press("<C-s>")
        await(function()
          return gh.count(cw.OPS.reply) > before
        end, nil, "the reply to be sent")
        return tab
      end,
      reached = function(seen)
        return #seen.messages > 0 and vim.tbl_contains(seen.view, "thread_view.show")
      end,
    },
    {
      step = "Comments: a submission (confirm in the submit view), GitHub's rejection on its way",
      shows = "the rejection's reasons",
      world = comments_world({ submit = rejected() }),
      begin = function()
        local tab = open_review()
        rw.focus(assert(rw.panel()), 1)
        press("s")
        local editor = await(function()
          for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
            local buf = vim.api.nvim_win_get_buf(win)
            if rw.is_safe(buf) and vim.bo[buf].buftype == "acwrite" then
              return win
            end
          end
        end, nil, "the submit view's body editor")
        vim.api.nvim_set_current_win(editor)
        press('gg"_dGiOverall this reads well.<Esc>')
        local before = gh.count(SUBMIT_OP)
        press("<C-s>")
        await(function()
          return gh.count(SUBMIT_OP) > before
        end, nil, "the review to be sent")
        return tab
      end,
      reached = function(seen)
        return #seen.messages > 0
      end,
    },
  })
end)

-- The history row: History's blame dropped with its buffer; a catch-up's tab closed while it loads --------------------

---Opens a working-tree file in the current window (its BufEnter runs lookout's handlers).
local function edit(w, rel)
  vim.cmd.edit(vim.fn.fnameescape(w:path(rel)))
  return vim.api.nvim_get_current_buf()
end

---<leader>rb (keys.blame_pr) on `line` of `rel`, `git blame` held; answers the tab it was pressed in.
local function held_blame(w, rel, line)
  edit(w, rel)
  vim.api.nvim_win_set_cursor(0, { line, 0 })
  delay("blame")
  local before = #world.spawned("blame")
  press("<leader>rb")
  -- the blame first resolves HEAD; until its git blame is running, a second press or a buffer change
  -- would make it stale before it ever spawned, and the row would test nothing
  truthy(vim.wait(4 * world.WAIT_MS, function()
    return #world.spawned("blame") > before
  end, 10), "precondition: the held git blame started")
  return vim.api.nvim_get_current_tabpage(), pending("blame")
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
        delay("diff") -- History's catch-up reads each commit's diff too: the tab opens after those
        review("since", w.initial)
        local tab = review_tab(4 * world.WAIT_MS)
        eq({ "" }, rw.panel_lines(tab), "precondition: the panel is not drawn yet")
        return tab
      end,
    },
  })

  it("History: blame (<leader>rb) blamed again before it answers shows only the newer blame", function()
    local w, view = start(function()
      local w0 = review_world()
      local user = rw.lines("base", "src/user.lua")
      user[3] = "local u3 = 33"
      w0.repo:commit({ ["src/user.lua"] = rw.text(user) }, "Tune u3")
      return w0
    end)
    local tab = held_blame(w, "src/user.lua", 3) -- line 3 last changed by "Tune u3"
    local since = watch(tab, view)
    vim.api.nvim_win_set_cursor(0, { 1, 0 }) -- line 1 last changed by the base commit
    press("<leader>rb")
    local both = vim.wait(4 * world.WAIT_MS, function()
      return #completed("blame") >= 2
    end, 10)
    truthy(both, "timed out waiting for both blames to answer; git calls: " .. vim.inspect(world.git_calls()) .. "; messages: " .. vim.inspect(world.notifications()))
    settle(400)
    local seen = since()
    eq({ "peek.blame" }, seen.view, "one float: the newer blame's")
    eq({}, seen.messages)
    local shown = table.concat(vim.tbl_map(function(f)
      return cw.title(f.win) .. "\n" .. table.concat(f.lines, "\n")
    end, rw.floats()), "\n")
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
      on_dropped = function() end,
    })
    local state = require("lookout.orchestrator.review_state").new(STATE_KEY, {
      store = store,
      rev_id = function()
        seq = seq + 1
        return "tab-" .. seq
      end,
      now = os.time,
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
    local release = hold_lock(review_lock(common, GH_REPO, STATE_KEY))
    local answers = {}
    local ok, err = xpcall(function()
      state:apply({ VIEWED }, function(r)
        answers.apply = r
      end)
      state:reload(function(r)
        answers.reload = r
      end)
      settle(150)
      eq({}, answers, "precondition: the save waits for the lock")
      between()
    end, debug.traceback)
    release()
    if not ok then
      error(err, 0)
    end
    await(function()
      return answers.apply and answers.reload
    end, 4 * world.WAIT_MS, "both store answers")
    settle(100)
    return answers
  end

  it("a store answer that comes after the tab's token went stale calls no subscriber; each caller is answered", function()
    local common = world.tmpdir("stale-review-state")
    local gens, key = async.Generations.new(), {}
    local state, fanned = loaded_state(common, gens, key)
    local answers = held(common, state, function()
      gens:drop(key) -- the tab closed while the store held its answers
    end)
    eq({ "loaded" }, fanned, "a fan-out after the token went stale")
    truthy(answers.apply.ok, vim.inspect(answers.apply))
    truthy(answers.reload.ok, vim.inspect(answers.reload))
    eq({ "src/a.lua" }, vim.tbl_keys(answers.reload.value.doc.viewed), "the edit is stored all the same")
  end)

  it("control: the same answers for a live tab fan out, saved then reloaded", function()
    local common = world.tmpdir("live-review-state")
    local gens, key = async.Generations.new(), {}
    local state, fanned = loaded_state(common, gens, key)
    local answers = held(common, state, function() end)
    truthy(answers.apply.ok and answers.reload.ok, vim.inspect(answers))
    eq({ "loaded", "saved", "reloaded" }, fanned)
  end)
end)

-- The catch-all scanners, decided on sources written here, so a catch-all that finds nothing to scan
-- still proves it would catch a violation.

describe("stale work catch-all scanners", function()
  local NONE = {}

  it("catch-all 1 accepts a token bumped and called after each await", function()
    eq({}, token_violations([[
local async = require("lookout.async")
local M = {}
function M.enter(self, bufnr)
  local token = self.gens:bump(bufnr)
  async.run(function()
    local snap = async.await(function(cb) self.ports.snapshot(bufnr, cb) end)
    if not token() then return end
    local hunks = async.all(starts)
    if not token() then
      return
    end
    self.view.draw(snap, hunks)
  end)
end
return M
]], NONE))
  end)

  it("catch-all 1 flags an await with no token call after it", function()
    eq({ "line 7: no token call right after this await" }, token_violations([[
local async = require("lookout.async")
local function go(gens, key)
  local token = gens:bump(key)
  async.run(function()
    async.await(a)
    if not token() then return end
    local r = async.await(b)
    draw(r)
  end)
end
]], NONE))
  end)

  it("catch-all 1 flags an orchestrator that awaits without a token", function()
    eq({ "awaits but obtains no lookout.Token (gens:bump, or a param or field typed lookout.Token)" }, token_violations([[
local async = require("lookout.async")
async.run(function()
  local r = async.await(start)
  draw(r)
end)
]], NONE))
  end)

  it("catch-all 1 checks after a multi-line await call closes", function()
    eq({}, token_violations([[
local async = require("lookout.async")
---@param token lookout.Token
local function go(token)
  async.run(function()
    local r = async.await(function(cb)
      port(function(x)
        cb(x)
      end)
    end)

    -- the token, after a blank line and a comment
    if not token() then return end
  end)
end
]], NONE))
  end)

  it("catch-all 1 does not take a call inside the await for the check after it", function()
    eq({ "line 4: no token call right after this await" }, token_violations([[
local async = require("lookout.async")
---@param token lookout.Token
local function go(token)
  local r = async.await(function(cb) if token() then port(cb) end end)
  draw(r)
end
]], NONE))
  end)

  it("catch-all 1 accepts a token field declared in types/, called through its holder", function()
    eq({}, token_violations([[
local async = require("lookout.async")
local function reply(handle)
  async.run(function()
    local r = async.await(function(cb) gh.reply(cb) end)
    if not handle.current() then return end
  end)
end
]], { current = true }))
  end)

  it("catch-all 1 accepts a field typed lookout.Token and an annotated local", function()
    eq({}, token_violations([[
local async = require("lookout.async")
---@class lookout.Thing
---@field alive lookout.Token
local function go(thing)
  ---@type lookout.Token
  local live = thing.alive
  async.run(function()
    async.await(a)
    if not thing.alive() then return end
    async.await(b)
    if not live() then return end
  end)
end
]], NONE))
  end)

  it("catch-all 1 flags an await taken without being called", function()
    eq({ "line 2: takes async.await without calling it" }, token_violations([[
local async = require("lookout.async")
local await = async.await
]], NONE))
  end)

  it("catch-all 1 flags lookout.async bound in a form it cannot follow", function()
    eq({ "binds lookout.async other than `local x = require(\"lookout.async\")`" }, token_violations([[
local m = { async = require("lookout.async") }
]], NONE))
  end)

  it("catch-all 1 flags async passed around whole", function()
    eq({ "line 2: uses async other than as async.<member>" }, token_violations([[
local async = require("lookout.async")
helper(async)
]], NONE))
  end)

  it("catch-all 1 ignores awaits in comments and strings", function()
    eq({}, token_violations([==[
local async = require("lookout.async")
-- async.await(x) in a comment
local s = "async.await(y)"
--[[ async.all(z) ]]
local l = [[async.await(w)]]
]==], NONE))
  end)

  it("catch-all 1 accepts a file that never awaits", function()
    eq({}, token_violations([[
local M = {}
function M.f() return 1 end
return M
]], NONE))
  end)

  it("catch-all 2 flags each path to the screen", function()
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

  it("catch-all 2 accepts review, reviewed and viewed marks, and comments that mention a view", function()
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
