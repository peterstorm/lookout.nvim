-- Owned rule (AD-8): every notification is one line with no control character other than `\t`.
-- Owner: lua/lookout/shell/notify.lua (`line`).
--
-- Rows:
--   owner        notify.line with line breaks, escape sequences and C0/C1 controls gives the vim.notify
--                stand-in one clean line.
--   describe     core/result.describe of all 13 kinds with a HOSTILE string in every string field is one
--                clean line, and notify.line hands it to vim.notify unchanged.
--   ports        shell/ports.session_ports(config).notify is notify.line itself, so a hostile line through
--                it reaches the stand-in as one clean line.
--   describe_lost core/store_merge.describe_lost of a lost draft, note, viewed mark, unsent reply, review
--                submission and deleted draft, every path and id HOSTILE, is one clean line that keeps
--                the place's words.
--   unreadable_items  core/notice.unreadable_items, the one line for drafts and notes outdated because an
--                item drift could not be read (FR-021): its exact wording for 0, 1 and several of each kind;
--                with a HOSTILE path and every error kind HOSTILE it is one clean line that keeps their
--                words, and notify.line shows it unchanged. orchestrator/placements says it: over a fake
--                ObjectStore whose reads fail with a HOSTILE reason, a file of a HOSTILE path gives one
--                clean line at WARN. doc/lookout.txt quotes the line as the code words it (FR-027).
--   init         through the real setup (init.lua attaching every installed wiring module):
--                an invalid config naming a hostile option shows one clean line; a GitHub error full of
--                controls reaches the screen as one clean line through FocusGained's automatic refresh
--                (background) and :Review refresh (notify); the usage and "not available" lines of
--                :Review and :Lookout with hostile arguments are clean; the notify, background and
--                on_lost setup hands the wiring modules turn hostile text and describe_lost's lines
--                into clean lines.
--   comments     through the real setup in the CT-6 comments world (wiring/comments, orchestrator/comments):
--                GitHub refusing a reply and a resolve with a HOSTILE reason shows one clean line each,
--                and GitHub rejecting a submission with a HOSTILE reason for its thread shows one clean
--                line; each keeps the reason's words.
--   not covered  no listed path lacks a row. A notification no row reaches is held by the static
--                catch-all alone: it can only go through shell/notify.lua's `line`.
--   catch-all    static: vim.notify (and vim.notify_once, nvim_notify) appears only in shell/notify.lua;
--                every `notify` field declared in lua/lookout/types/ is lookout.NotifyFn; only
--                shell/ports.lua and init.lua require lookout.shell.notify.
--                dynamic: every testcase of this file runs with vim.notify replaced by a capturing
--                stand-in, and fails when any captured message is not one clean line, so every row is
--                held to the rule without asking.

local driver = require("support.driver")
local gh = require("support.gh")
local repo = require("support.repo")
local scan = require("support.source_scan")
local world = require("support.world")
local notice = require("lookout.core.notice")
local result = require("lookout.core.result")
local store_merge = require("lookout.core.store_merge")

local OWNER = "lua/lookout/shell/notify.lua"
local MODULE = "lookout.shell.notify"

---Text a PR title, a GitHub error, a path or a git message could carry: line breaks of every kind,
---terminal escape sequences, NUL, DEL, C1 controls, a bell and runs of whitespace.
local HOSTILE = "evil\n2nd\r\n\27[31mred\27[0m \27]8;;https://x.example\27\\link\0nul\127del\194\155csi\194\133nel\226\128\168ls\226\128\169ps\7bell\ttab   gap\n"

---What a HOSTILE field keeps once cleaned: its first words, controls removed.
local KEPT = "evil 2nd [31mred[0m"

-- The dynamic catch-all ---------------------------------------------------------------------------------

---Why `msg` is not one clean line, or nil: not a string, or holding a control character other than
---`\t` (C0, DEL, C1) or a Unicode line or paragraph separator.
---@param msg any
---@return string?
local function unclean(msg)
  if type(msg) ~= "string" then
    return "not a string: " .. vim.inspect(msg)
  end
  if msg:find("[%z\1-\8\10-\31\127]") or msg:find("\194[\128-\159]") or msg:find("\226\128[\168\169]") then
    return ("not one clean line: %q"):format(msg)
  end
  return nil
end

---What the innermost running watch has recorded.
local notified ---@type { msg: any, level: any }[]

---Replaces vim.notify with a stand-in recording into a new list (`notified` while it runs); returns a
---function that puts the previous vim.notify and list back and answers every message this watch
---recorded that is not one clean line. Watches nest.
---@return fun(): string[] stop
local function watch()
  local real, outer, mine = vim.notify, notified, {}
  notified = mine
  vim.notify = function(msg, level)
    mine[#mine + 1] = { msg = msg, level = level }
  end
  return function()
    vim.notify, notified = real, outer
    local offences = {}
    for _, n in ipairs(mine) do
      offences[#offences + 1] = unclean(n.msg)
    end
    return offences
  end
end

---Every testcase of this file runs watched: `it` is shadowed so the stand-in spans exactly the
---testcase's body.
---@param name string
---@param fn fun()
local function it(name, fn)
  _G.it(name, function()
    local stop = watch()
    local ok, err = xpcall(fn, debug.traceback)
    local offences = stop()
    if not ok then
      error(err, 0)
    end
    if #offences > 0 then
      error("dynamic catch-all: notifications that are not one clean line:\n  " .. table.concat(offences, "\n  "), 0)
    end
  end)
end

-- The static catch-all -------------------------------------------------------------------------------------

---The doors to Neovim's notification: vim.notify, vim.notify_once (by field or index) and nvim_notify.
local NOTIFY_DOORS = {
  "%f[%w_]vim%s*%.%s*notify%f[^%w_]",
  "%f[%w_]vim%s*%.%s*notify_once%f[^%w_]",
  "%f[%w_]vim%s*%[%s*[\"']notify[\"']%s*%]",
  "%f[%w_]vim%s*%[%s*[\"']notify_once[\"']%s*%]",
  "%f[%w_]nvim_notify%f[^%w_]",
}

---A require of lookout.shell.notify, in any call form.
local REQUIRES_NOTIFY = {
  "%f[%w_]require%s*%(?%s*[\"']lookout%.shell%.notify[\"']",
  "%f[%w_]require%s*%(?%s*%[%[lookout%.shell%.notify%]%]",
}

---Every `field` the LuaCATS annotations in `src` declare, as { line, type }: `---@field <field> T`
---(also `<field>?`) and `<field>: T` (also `<field>?:`) inside a `---@class` or `---@alias` table literal.
---@param src string
---@param field string
---@return { line: integer, type: string }[]
local function declared_fields(src, field)
  local found, n = {}, 0
  for line in (src .. "\n"):gmatch("([^\n]*)\n") do
    n = n + 1
    local t = line:match("^%s*%-%-%-%s*@field%s+" .. field .. "%??%s+([^%s]+)")
    if t then
      found[#found + 1] = { line = n, type = t }
    elseif line:match("^%s*%-%-%-%s*@") or line:match("^%s*%-%-%-%s*|") then
      for typ in line:gmatch("%f[%w_]" .. field .. "%??%s*:%s*([%w_.]+)") do
        found[#found + 1] = { line = n, type = typ }
      end
    end
  end
  return found
end

-- Rows --------------------------------------------------------------------------------------------------------

describe("owner: shell/notify.line", function()
  it("hands the stand-in one clean line for a message full of line breaks and controls", function()
    local notify = require("support.fresh").module(MODULE)
    notify.line("lookout: " .. HOSTILE, vim.log.levels.ERROR)
    eq(1, #notified)
    eq(nil, unclean(notified[1].msg))
    eq(vim.log.levels.ERROR, notified[1].level)
    eq("lookout: evil 2nd [31mred[0m ]8;;https://x.example\\linknuldelcsi nel ls psbell tab gap", notified[1].msg)
  end)
end)

---One error of each of the 13 kinds, every string field HOSTILE.
local ALL_KINDS = {
  { kind = "not_git_repo", cwd = HOSTILE },
  { kind = "no_github_remote", remotes = { HOSTILE, "origin\r" } },
  { kind = "gh_missing" },
  { kind = "gh_unauthenticated", host = HOSTILE },
  { kind = "rate_limited", reset_at = 1765411200 },
  { kind = "fetch_failed", from = "github", op = HOSTILE, detail = HOSTILE },
  { kind = "pr_not_found", number = 999 },
  { kind = "object_missing", sha = HOSTILE, pr = 3 },
  { kind = "submit_rejected", per_thread = { { draft_id = "d1", reason = HOSTILE }, { draft_id = "d2", reason = "\r\nsecond\0" } }, reason = HOSTILE },
  { kind = "submit_unknown", pr = 4, retry_after = 1765411260 },
  { kind = "worktree_failed", detail = HOSTILE },
  { kind = "reply_refused", action = "reply", reason = HOSTILE },
  { kind = "local_failed", op = HOSTILE, detail = HOSTILE },
}

describe("row: core/result.describe", function()
  it("covers the 13 kinds of the closed set", function()
    local kinds = {}
    for _, e in ipairs(ALL_KINDS) do
      result.split(e) -- raises for a kind outside the closed set
      kinds[e.kind] = true
    end
    eq(13, vim.tbl_count(kinds))
  end)

  it("describes every kind as one clean line, even with hostile fields", function()
    for _, e in ipairs(ALL_KINDS) do
      local line = result.describe(e)
      eq(nil, unclean(line), e.kind)
      truthy(vim.startswith(line, "lookout: "), line)
      eq(nil, line:find("  ", 1, true), e.kind .. " collapses whitespace: " .. line)
    end
  end)

  it("describes as one clean line when every field cleans to nothing", function()
    local blank = "\n\r\27\0\194\133"
    for _, e in ipairs({
      { kind = "submit_rejected", per_thread = { { draft_id = "d1", reason = blank } }, reason = blank },
      { kind = "fetch_failed", from = "remote", op = blank, detail = blank },
      { kind = "reply_refused", action = "unresolve", reason = blank },
    }) do
      eq(nil, unclean(result.describe(e)), e.kind)
    end
  end)

  it("keeps the hostile field's words: cleaning removes controls, not content", function()
    for _, e in ipairs({ ALL_KINDS[1], ALL_KINDS[6], ALL_KINDS[11], ALL_KINDS[13] }) do
      local line = result.describe(e)
      truthy(line:find(KEPT, 1, true), line)
    end
  end)

  it("notify.line shows each described line unchanged", function()
    local notify = require("support.fresh").module(MODULE)
    for _, e in ipairs(ALL_KINDS) do
      notify.line(result.describe(e), vim.log.levels.WARN)
    end
    eq(vim.tbl_map(result.describe, ALL_KINDS), vim.tbl_map(function(n)
      return n.msg
    end, notified))
  end)
end)

describe("row: shell/ports.session_ports", function()
  it("binds notify.line itself as SessionPorts.notify, so a hostile line arrives as one clean line", function()
    for _, name in ipairs({ "lookout.shell.ports", MODULE }) do
      package.loaded[name] = nil
    end
    local ports = require("lookout.shell.ports")
    local notify = require(MODULE) -- the instance ports bound
    local config = require("lookout.core.config").parse({})
    truthy(config.ok, vim.inspect(config.error))
    local bound = ports.session_ports(config.value).notify
    truthy(rawequal(notify.line, bound), "session_ports(config).notify is not notify.line")

    bound("lookout: " .. HOSTILE, vim.log.levels.ERROR)
    eq(1, #notified)
    eq(nil, unclean(notified[1].msg))
    eq(vim.log.levels.ERROR, notified[1].level)
    eq("lookout: evil 2nd [31mred[0m ]8;;https://x.example\\linknuldelcsi nel ls psbell tab gap", notified[1].msg)
  end)
end)

---One lost entry of every section, every path and id HOSTILE; a draft's tombstone names no place.
---@type lookout.store_merge.LostEntry[]
local LOST = {
  { section = "drafts", id = HOSTILE, item = { rev = "r2", at = 1, deleted = false, value = { path = HOSTILE, line = 12 } } },
  { section = "notes", id = HOSTILE, item = { rev = "r2", at = 1, deleted = false, value = { path = HOSTILE, range = { first = 3, last = 9 } } } },
  { section = "viewed", id = HOSTILE, item = { rev = "r2", at = 1, deleted = true } },
  { section = "refused", id = HOSTILE, item = { rev = "r2", at = 1, deleted = false, value = { body = HOSTILE } } },
  { section = "submissions", id = HOSTILE, item = { rev = "r2", at = 1, deleted = false, value = { body = HOSTILE } } },
  { section = "drafts", id = HOSTILE, item = { rev = "r3", at = 1, deleted = true } },
}

describe("row: core/store_merge.describe_lost", function()
  it("describes a lost item of every section as one clean line, even with a hostile path or id", function()
    for _, entry in ipairs(LOST) do
      local line = store_merge.describe_lost(entry)
      eq(nil, unclean(line), entry.section)
      truthy(vim.startswith(line, "lookout: your "), line)
      eq(nil, line:find("  ", 1, true), entry.section .. " collapses whitespace: " .. line)
    end
  end)

  it("keeps the place's words: a draft's and a note's path, a viewed mark's key", function()
    for i, place in ipairs({ ":12 was replaced", ":3-9 was replaced", " was deleted" }) do
      local line = store_merge.describe_lost(LOST[i])
      truthy(line:find(KEPT, 1, true), line)
      truthy(line:find(place, 1, true), line)
    end
  end)
end)

describe("row: core/notice.unreadable_items", function()
  local COMMIT = "1a2b3c4" .. ("d"):rep(33)
  local WHY = { kind = "local_failed", op = "show", detail = "bad object" }

  ---@return string
  local function line_of(drafts, notes, path, e)
    return notice.unreadable_items({ path = path or "src/a.lua", commit = COMMIT, drafts = drafts, notes = notes, error = e or WHY })
  end

  it("FR-021: names only the kinds affected, drafts first, singular for one, and is/are by the whole count", function()
    for _, c in ipairs({
      { 1, 0, "1 draft", "is" },
      { 0, 1, "1 note", "is" },
      { 2, 0, "2 drafts", "are" },
      { 0, 3, "3 notes", "are" },
      { 1, 1, "1 draft and 1 note", "are" },
      { 1, 2, "1 draft and 2 notes", "are" },
      { 2, 1, "2 drafts and 1 note", "are" },
      { 2, 2, "2 drafts and 2 notes", "are" },
    }) do
      eq(
        ("lookout: %s on src/a.lua written at 1a2b3c4 %s outdated, as how that file changed since could not be read (reading the file from git failed: bad object); R reads it again"):format(c[3], c[4]),
        line_of(c[1], c[2])
      )
    end
  end)

  it("raises when it names no item: a defect, never a line", function()
    eq(false, (pcall(line_of, 0, 0)))
  end)

  it("a hostile path and a hostile reason of every kind give one clean line that keeps the path's words, shown unchanged", function()
    local notify = require("support.fresh").module(MODULE)
    local lines = vim.tbl_map(function(e)
      return line_of(2, 1, HOSTILE, e)
    end, ALL_KINDS)
    for i, line in ipairs(lines) do
      local kind = ALL_KINDS[i].kind
      eq(nil, unclean(line), kind)
      truthy(vim.startswith(line, "lookout: 2 drafts and 1 note on " .. KEPT), line)
      truthy(vim.endswith(line, "); R reads it again"), line)
      eq(nil, line:find("  ", 1, true), kind .. " collapses whitespace: " .. line)
      notify.line(line, vim.log.levels.WARN)
    end
    eq(lines, vim.tbl_map(function(n)
      return n.msg
    end, notified))
  end)

  it("orchestrator/placements says it once, as one clean line, for a hostile path whose reads fail with a hostile reason", function()
    local fx = require("core.support.review_doc")
    local review_doc = require("lookout.core.review_doc")
    local draft, note = fx.line_draft("d", HOSTILE), fx.lines_note("n", HOSTILE)
    draft.side, draft.commit = "RIGHT", COMMIT
    note.rev = { kind = "commit", sha = COMMIT }
    local doc = review_doc.apply(
      review_doc.empty(fx.KEY),
      { { kind = "put_draft", draft = draft }, { kind = "put_note", note = note } },
      { now = 1, rev_ids = fx.fresh_revs("p", 2) }
    )
    local failure = { kind = "local_failed", op = "show", detail = HOSTILE }
    local placements = require("lookout.orchestrator.placements").new({
      objects = require("orchestrator.support.object_store").new({ answers = { show = { ok = false, error = failure } } }),
      state = {
        loaded = function()
          return { doc = doc }
        end,
      },
      token = function()
        return true
      end,
      notify = require("support.fresh").module(MODULE).line,
      log = function() end,
      content_of = function() end,
    })
    placements:loaded({ kind = "commits", base = ("a"):rep(40), head = ("b"):rep(40) })
    local answered = 0
    for _ = 1, 2 do
      placements:placed(function()
        answered = answered + 1
      end)
    end
    eq(2, answered)
    eq({ { msg = line_of(1, 1, HOSTILE, failure), level = vim.log.levels.WARN } }, notified)
  end)

  it("FR-027: :help quotes the line as the code words it, its path, commit and reason as <path>, <sha7> and <why>", function()
    local help = scan.read("doc/lookout.txt"):gsub("%s+", " ")
    local line = notice.unreadable_items({ path = "<path>", commit = "<sha7>", drafts = 2, notes = 1, error = WHY }):gsub("%(.+%)", "(<why>)")
    truthy(help:find(line, 1, true), "doc/lookout.txt does not quote: " .. line)
  end)
end)

-- Through setup ------------------------------------------------------------------------------------------------

local INDEX_OP = "LookoutOpenPrs"
local SLUG = "lookout/notify"
local START_DIR = vim.fn.getcwd()

after_each_check(function()
  package.preload["lookout.wiring.overlay"] = nil
  vim.api.nvim_set_current_dir(START_DIR)
end)

local function command(cmd, ...)
  vim.api.nvim_cmd({ cmd = cmd, args = { ... } }, {})
end

---Waits until the watch recorded `n` notifications.
---@param n integer
---@param what string
local function await_notified(n, what)
  await(function()
    return #notified >= n
  end, 2 * world.WAIT_MS, what)
end

---Sets lookout up, the real `setup` with `opts`, in a new repository that is the current directory and
---whose `repos` override names SLUG.
---@param opts table?
local function set_up_in_repo(opts)
  local r = repo.new()
  vim.api.nvim_set_current_dir(r.dir)
  require("lookout").setup(vim.tbl_extend("force", { repos = { [vim.uv.fs_realpath(r.dir)] = SLUG } }, opts or {}))
end

---The deps the real setup hands its wiring modules: wiring/overlay is wrapped, for this testcase, by a
---package.preload entry that records them and attaches the real module.
---@return lookout.WiringDeps
local function deps_through_setup()
  local name, deps = "lookout.wiring.overlay", nil
  package.preload[name] = function()
    local real = assert(loadfile(scan.ROOT .. "/lua/lookout/wiring/overlay.lua"))()
    return {
      attach = function(d)
        deps = d
        real.attach(d)
      end,
    }
  end
  vim.api.nvim_set_current_dir(world.tmpdir("notify-text-deps"))
  require("lookout").setup({})
  return truthy(deps, "setup attached wiring/overlay")
end

describe("row: init.lua (through setup)", function()
  it("an invalid config naming a hostile option shows one clean line", function()
    vim.api.nvim_set_current_dir(world.tmpdir("notify-text-config"))
    require("lookout").setup({ [HOSTILE] = true, max_prs = HOSTILE })
    eq(1, #notified, vim.inspect(notified))
    eq(vim.log.levels.ERROR, notified[1].level)
    truthy(notified[1].msg:find("running with the defaults", 1, true), notified[1].msg)
    truthy(notified[1].msg:find([["evil\n2nd]], 1, true), "the option, quoted: " .. notified[1].msg)
  end)

  it("a GitHub error full of controls reaches the screen as one clean line: FocusGained's notice and :Review refresh's line", function()
    gh.scenario({
      responses = { [INDEX_OP] = { stdout = { data = vim.NIL, errors = { { message = HOSTILE } } }, exit = 1, repeats = true } },
    })
    set_up_in_repo()
    driver.fire("FocusGained")
    await_notified(1, "the automatic refresh's notice")
    command("Review", "refresh")
    await_notified(2, ":Review refresh's line")
    eq({ vim.log.levels.WARN, vim.log.levels.ERROR }, { notified[1].level, notified[2].level })
    for _, n in ipairs(notified) do
      truthy(n.msg:find(KEPT, 1, true), n.msg)
    end
  end)

  it(":Review and :Lookout with hostile arguments show clean usage and not-available lines", function()
    vim.api.nvim_set_current_dir(world.tmpdir("notify-text-commands"))
    require("lookout").setup({})
    command("Review", "\27[31mevil\194\155", "\27]8;;x\7")
    await_notified(1, ":Review's usage line")
    command("Lookout", "\27[31mevil\194\155")
    command("Review", "close")
    await_notified(3, ":Lookout's usage line and :Review close's line")
    truthy(vim.startswith(notified[1].msg, "lookout: usage: :Review"), notified[1].msg)
    truthy(vim.startswith(notified[2].msg, "lookout: usage: :Lookout"), notified[2].msg)
    truthy(notified[3].msg:find(":Review close", 1, true), notified[3].msg)
  end)

  it("the notify, background and on_lost setup hands the wiring modules show hostile text as clean lines", function()
    local deps = deps_through_setup()
    deps.notify("lookout: " .. HOSTILE, vim.log.levels.ERROR)
    deps.background({ kind = "fetch_failed", from = "github", op = HOSTILE, detail = HOSTILE })
    deps.on_lost({ HOSTILE })
    eq(3, #notified, vim.inspect(notified))
    for _, n in ipairs(notified) do
      truthy(n.msg:find(KEPT, 1, true), n.msg)
    end
  end)

  it("on_lost shows each line describe_lost gives, unchanged and in order, at WARN", function()
    local deps = deps_through_setup()
    local lines = vim.tbl_map(store_merge.describe_lost, LOST)
    deps.on_lost(lines)
    eq(lines, vim.tbl_map(function(n)
      return n.msg
    end, notified))
    for _, n in ipairs(notified) do
      eq(vim.log.levels.WARN, n.level)
    end
  end)
end)

-- Through setup in the CT-6 comments world: PR #142 with its open thread on src/auth.lua:40
-- (tests/acceptance/support/comments_world.lua), GitHub's refusals and rejection carrying HOSTILE.
describe("row: wiring/comments and orchestrator/comments (through setup)", function()
  local content = require("acceptance.support.review_content")
  local screen = require("acceptance.support.review_screen")
  local cw = require("acceptance.support.comments_world")

  local SUBMIT = "LookoutAddPullRequestReview"
  local OPEN_ENTRY = "should this be httpOnly%?$"

  local press = driver.press

  ---GitHub refusing the mutation whose answer field is `field`, its reason HOSTILE.
  ---@param field string
  ---@param path (string|integer)[]
  local function refusal(field, path)
    return {
      {
        stdout = { data = { [field] = vim.NIL }, errors = { { type = "UNPROCESSABLE", path = path, message = HOSTILE } } },
        stderr = "gh: " .. HOSTILE,
        exit = 1,
        repeats = true,
      },
    }
  end

  ---The comments world, served with `responses` over its own, entered and set up; #142's panel open.
  ---@param responses table
  ---@return review_world.World
  local function open_review(responses)
    local w = cw.new()
    cw.serve(w, { review = { responses = responses } })
    w:enter()
    require("lookout").setup(w:setup_opts())
    command("Review", tostring(content.PR))
    await(function()
      return screen.panel() ~= nil and screen.section(screen.panel_lines(), "Files") ~= nil
    end, 2 * world.WAIT_MS, "the review panel of #142")
    return w
  end

  ---Lets the loop run a moment more, then asserts the watch recorded exactly `n` notifications, each
  ---keeping KEPT.
  local function assert_notified(n)
    vim.wait(300, function()
      return false
    end, 10)
    eq(n, #notified, vim.inspect(notified))
    for _, m in ipairs(notified) do
      truthy(m.msg:find(KEPT, 1, true), m.msg)
    end
  end

  it("AS-041: a refused reply and a refused resolve, GitHub's reason hostile, each show one clean line", function()
    local reply = refusal("addPullRequestReviewThreadReply", { "addPullRequestReviewThreadReply" })
    open_review({
      [cw.OPS.reply] = reply,
      [cw.OPS.resolve] = refusal("resolveReviewThread", { "resolveReviewThread" }),
    })
    screen.focus_panel(OPEN_ENTRY)
    press("<CR>")
    await(function()
      return cw.editing() ~= nil and cw.conversation("should this be httpOnly?") ~= nil
    end, nil, "the thread view")
    press("<Esc>ggcGplease reconsider<Esc><C-s>")
    await_notified(1, "the refused reply's line")
    assert_notified(1)
    press("<C-r>")
    await_notified(2, "the refused resolve's line")
    assert_notified(2)
  end)

  it("a submission GitHub rejects, its thread's reason hostile, shows one clean line", function()
    local w = open_review({
      [SUBMIT] = refusal("addPullRequestReview", { "addPullRequestReview", "threads", 0 }),
    })
    screen.focus_file("src/auth.lua")
    press("<CR>")
    local pane = await(function()
      local win, buf = screen.pane()
      return buf and vim.endswith(vim.api.nvim_buf_get_name(buf), "/src/auth.lua") and win
    end, nil, "the pane to show src/auth.lua")
    screen.focus(pane, 45)
    press("c")
    await(function()
      return screen.in_float() and cw.editing() ~= nil
    end, nil, "the composer")
    press("<Esc>ggcGinline at 45<Esc>")
    vim.api.nvim_cmd({ cmd = "write" }, {})
    vim.api.nvim_cmd({ cmd = "close" }, {})
    await(function()
      return cw.draft(w, "inline at 45") ~= nil
    end, nil, "the draft stored")
    screen.focus(assert(screen.panel(), "no review panel"), 1)
    press("s")
    await(function()
      return cw.editing() ~= nil
    end, nil, "the submit view's body editor")
    press("<C-s>")
    await_notified(1, "the rejection's line")
    assert_notified(1)
    eq(1, #cw.calls(SUBMIT), "one addPullRequestReview")
  end)
end)

describe("catch-all: dynamic", function()
  it("flags a message that is not one clean line, and passes a clean one", function()
    local stop = watch()
    vim.notify("one\nline", vim.log.levels.INFO)
    vim.notify("esc\27[0m", vim.log.levels.INFO)
    vim.notify("c1 \194\155", vim.log.levels.INFO)
    vim.notify("ls \226\128\168", vim.log.levels.INFO)
    vim.notify({ "table" }, vim.log.levels.INFO)
    vim.notify("clean\twith a tab", vim.log.levels.INFO)
    local offences = stop()
    eq(5, #offences, vim.inspect(offences))
  end)
end)

describe("catch-all: static", function()
  it("recognises each door to vim.notify, and nothing else", function()
    for _, hit in ipairs({
      "vim.notify(msg, level)",
      "local n = vim.notify",
      'vim["notify"](msg)',
      "vim.notify_once(msg)",
      "vim.api.nvim_notify(msg, 3, {})",
    }) do
      eq(1, #scan.code_hits(hit, NOTIFY_DOORS), "missed: " .. hit)
    end
    for _, miss in ipairs({
      "-- vim.notify in a comment",
      "--[[ vim.notify\n in a long comment ]]",
      "notify.line(msg, level)",
      "ports.notify(msg, level)",
      "local vim_notify_count = 1",
    }) do
      eq({}, scan.code_hits(miss, NOTIFY_DOORS), "false alarm: " .. miss)
    end
  end)

  it("vim.notify appears only in " .. OWNER, function()
    local files = scan.shipped_lua()
    truthy(vim.tbl_contains(files, OWNER), "the scan did not find " .. OWNER)
    truthy(#scan.code_hits(scan.read(OWNER), NOTIFY_DOORS) > 0, OWNER .. " no longer calls vim.notify")
    local offenders = {}
    for _, rel in ipairs(files) do
      if rel ~= OWNER then
        for _, hit in ipairs(scan.code_hits(scan.read(rel), NOTIFY_DOORS)) do
          offenders[#offenders + 1] = rel .. " " .. hit
        end
      end
    end
    eq({}, offenders)
  end)

  it("recognises each notify field declaration, and nothing else", function()
    eq({ { line = 1, type = "lookout.NotifyFn" } }, declared_fields("---@field notify lookout.NotifyFn", "notify"))
    eq({ { line = 1, type = "fun()" } }, declared_fields("---@field notify? fun()", "notify"))
    eq({ { line = 2, type = "NotifyFn" } }, declared_fields("x\n---@class lookout.P { git: G, notify: NotifyFn }", "notify"))
    eq({}, declared_fields("---@field notifier lookout.NotifyFn\n---@alias lookout.NotifyFn fun(msg: string)", "notify"))
  end)

  it("every notify field declared in lua/lookout/types/ is lookout.NotifyFn", function()
    local declared, offenders = 0, {}
    for _, rel in ipairs(scan.shipped_lua()) do
      if vim.startswith(rel, "lua/lookout/types/") then
        for _, f in ipairs(declared_fields(scan.read(rel), "notify")) do
          declared = declared + 1
          if f.type ~= "lookout.NotifyFn" then
            offenders[#offenders + 1] = ("%s line %d: notify is %s"):format(rel, f.line, f.type)
          end
        end
      end
    end
    truthy(declared > 0, "the scan found no notify field in lua/lookout/types/")
    eq({}, offenders)
  end)

  it("recognises each require of lookout.shell.notify, and nothing else", function()
    for _, hit in ipairs({
      'local notify = require("lookout.shell.notify")',
      "local n = require 'lookout.shell.notify'",
      "require([[lookout.shell.notify]]).line(m, 1)",
    }) do
      eq(1, #scan.code_hits(hit, REQUIRES_NOTIFY), "missed: " .. hit)
    end
    for _, miss in ipairs({
      '-- require("lookout.shell.notify")',
      'require("lookout.shell.notify_view")',
      'require("lookout.core.notice")',
    }) do
      eq({}, scan.code_hits(miss .. "\n", REQUIRES_NOTIFY), "false alarm: " .. miss)
    end
  end)

  it("only shell/ports.lua and init.lua require lookout.shell.notify", function()
    local allowed = { ["lua/lookout/shell/ports.lua"] = true, ["lua/lookout/init.lua"] = true }
    local offenders = {}
    for _, rel in ipairs(scan.shipped_lua()) do
      if not allowed[rel] then
        for _, hit in ipairs(scan.code_hits(scan.read(rel), REQUIRES_NOTIFY)) do
          offenders[#offenders + 1] = rel .. " " .. hit
        end
      end
    end
    eq({}, offenders)
  end)
end)
