-- Owned rule (FR-055, NFR-013): Approve and Request changes are impossible on one's own, merged or
-- closed PRs, in every submission path.
-- Owner: lua/lookout/core/submit.lua. `allowed_events(target, viewer)` is the only constructor of a
-- PermittedEvent; `is_permitted` recognises its values and nothing else, so a value built by hand, a
-- copy or an issued value changed afterwards fails closed; `plan` takes only a PermittedEvent.
--
-- Rows:
--   owner      core/submit: own, merged and closed PR fixtures offer Comment only; an open PR someone
--              else wrote offers all three; a non-PR target offers nothing; a forged event is refused.
--   siblings   core/gh_mutation.lua: submit_review sends an issued event's name and refuses a plan whose
--              event was built by hand, copied, or changed after the plan was made.
--              shell/submit_view.lua: offers exactly the events allowed_events issued, hands the chosen
--              value itself to confirm, and refuses a model holding a forged one before drawing; through
--              setup (`s` in the review panel of the CT-6 comments world), an open PR someone else
--              wrote offers all three, one's own, a merged and a closed PR Comment only.
--              orchestrator/comments.lua, through setup: confirming the event chosen with <Tab> posts
--              that event; an APPROVE record whose outcome stayed unknown, reconciled with no match past
--              its window, becomes what submit.replacement answers: on the PR still open its Approve is
--              posted once; in the tab of the PR since merged it settles rejected with one message,
--              nothing posts and its draft stays pending. An Approve chosen while the PR was open and
--              confirmed once the tab read it as merged posts nothing.
--   catch-all  outside lua/lookout/types/, the literals APPROVE, REQUEST_CHANGES and `permitted = true`
--              appear only in core/submit.lua, and the two event names also in core/review_event.lua,
--              the leaf vocabulary core/submit offers from and store_parse checks a record's event
--              against; `permitted = true` never appears there. permitted_for, which finds the permitted
--              event of one chosen or recorded earlier, is defined only in core/submit.lua. Comments are not scanned; string
--              contents are.

local driver = require("support.driver")
local scan = require("support.source_scan")

local OWNER = "lua/lookout/core/submit.lua"
local VOCABULARY = "lua/lookout/core/review_event.lua"

local HEAD = "23889e29b8536efb736f5f379d085dbb9c8cc6ae"
local BASE = "0fbb86803c5aa0e6c463d3ce8db9e1a05dcd3841"

-- PR fixtures ----------------------------------------------------------------------------------------

---The PrCore of tests/fixtures/gh/pr_detail_open.json (alice's PR #142), with the viewer flag given.
local function core(author_login, viewer_is_author)
  return {
    number = 142,
    title = "Parse nested tables in config loader",
    body = "",
    author = { kind = "user", login = author_login },
    url = "https://github.com/acme/widgets/pull/142",
    is_draft = false,
    base_ref = "main",
    base_oid = BASE,
    head_ref = "feat/nested-tables",
    head_oid = HEAD,
    viewer_is_author = viewer_is_author,
    checks = "passing",
    updated_at = 1765447351,
  }
end

local VIEWER = "bob"

---Every PR a viewer may meet, and what the owner offers on it.
local ROWS = {
  {
    name = "an open PR someone else wrote",
    target = { kind = "open_pr", pr = core("alice", false), mode = { kind = "snapshot" } },
    offers = { "COMMENT", "APPROVE", "REQUEST_CHANGES" },
  },
  {
    name = "one's own open PR",
    target = { kind = "open_pr", pr = core(VIEWER, true), mode = { kind = "snapshot" } },
    offers = { "COMMENT" },
  },
  {
    name = "one's own open PR, checked out",
    target = { kind = "open_pr", pr = core(VIEWER, true), mode = { kind = "checked_out", root = "/r", private = false, local_only = 0, pr_only = 0 } },
    offers = { "COMMENT" },
  },
  {
    name = "a merged PR",
    target = { kind = "merged_pr", pr = core("alice", false), merged_by = { kind = "unknown" }, merged_at = 1765447351 },
    offers = { "COMMENT" },
  },
  {
    name = "a PR closed without merging",
    target = { kind = "closed_pr", pr = core("alice", false), closed_by = { kind = "user", login = "alice" }, closed_at = 1765447351 },
    offers = { "COMMENT" },
  },
  {
    name = "one's own merged PR",
    target = { kind = "merged_pr", pr = core(VIEWER, true), merged_by = { kind = "user", login = VIEWER }, merged_at = 1765447351 },
    offers = { "COMMENT" },
  },
}

-- Static scan ----------------------------------------------------------------------------------------

---The owned literals: the two events as whole words (GitHub's states APPROVED and CHANGES_REQUESTED
---are other words) and a `permitted` field set to true, by name or by string key.
local PERMITTED_TRUE = "%f[%w_]permitted[\"']?%s*%]?%s*=%s*true%f[^%w_]"
local OWNED_LITERALS = {
  "%f[%w_]APPROVE%f[^%w_]",
  "%f[%w_]REQUEST_CHANGES%f[^%w_]",
  PERMITTED_TRUE,
}

local function holds_owned_literal(src)
  local code = scan.mask(src)
  for _, pattern in ipairs(OWNED_LITERALS) do
    if code:find(pattern) then
      return true
    end
  end
  return false
end

---A plan's event built by hand, a copy of an issued Approve, and an issued Comment changed to Approve
---after issue: none of them is a PermittedEvent.
---@return table<string, table>
local function forgeries()
  local submit = require("lookout.core.submit")
  local changed = submit.allowed_events(ROWS[2].target, VIEWER)[1]
  changed.event = "APPROVE"
  return {
    by_hand = { event = "APPROVE", permitted = true },
    copied = vim.deepcopy(submit.allowed_events(ROWS[1].target, VIEWER)[2]),
    changed = changed,
  }
end

-- Rows -------------------------------------------------------------------------------------------------

describe("owner: core/submit", function()
  for _, row in ipairs(ROWS) do
    it(row.name .. ": allowed_events offers " .. table.concat(row.offers, ", "), function()
      local submit = require("lookout.core.submit")
      local offered = submit.allowed_events(row.target, VIEWER)
      eq(row.offers, vim.tbl_map(function(p)
        return p.event
      end, offered))
      for _, p in ipairs(offered) do
        truthy(submit.is_permitted(p), p.event .. " is not a PermittedEvent")
      end
    end)
  end

  it("offers nothing on a commit, a branch or a catch-up", function()
    local submit = require("lookout.core.submit")
    for _, target in ipairs({
      { kind = "commit", sha = HEAD, parent = BASE, subject = "s", message = "m", author = "alice" },
      { kind = "branch", branch = "feat", base_branch = "main", merge_base = BASE, root = "/r" },
      { kind = "since_last_look", branch = "main", from = BASE, to = HEAD, groups = {} },
    }) do
      eq({}, submit.allowed_events(target, VIEWER), target.kind)
    end
  end)

  it("refuses an Approve not built by allowed_events: by hand, copied, or changed after issue", function()
    local submit = require("lookout.core.submit")
    local at = { login = VIEWER, pr = 142, pr_id = "PR_kwDOLookout142", commit = HEAD }
    local own = submit.allowed_events(ROWS[2].target, VIEWER)[1]
    for name, forged in pairs(forgeries()) do
      eq(false, submit.is_permitted(forged), name)
      local ok, e = pcall(submit.plan, {}, {}, forged, "", at)
      eq(false, ok, name .. ": plan accepted it")
      truthy(tostring(e):find("PermittedEvent", 1, true), tostring(e))
    end
    eq("COMMENT", submit.plan({}, {}, own, "", at).event.event)
  end)
end)

describe("sibling: core/gh_mutation", function()
  local AT = { login = VIEWER, pr = 142, pr_id = "PR_kwDOLookout142", commit = HEAD }

  it("submit_review sends the name of the event allowed_events issued", function()
    local submit = require("lookout.core.submit")
    local gh_mutation = require("lookout.core.gh_mutation")
    for _, row in ipairs(ROWS) do
      for _, p in ipairs(submit.allowed_events(row.target, VIEWER)) do
        local request = gh_mutation.submit_review("github.com", submit.plan({}, {}, p, "", AT))
        eq(p.event, vim.json.decode(request.stdin).variables.event, row.name)
      end
    end
  end)

  it("submit_review refuses a plan whose event was built by hand, copied, or changed after the plan was made", function()
    local submit = require("lookout.core.submit")
    local gh_mutation = require("lookout.core.gh_mutation")
    local cases = forgeries()
    local plan = submit.plan({}, {}, submit.allowed_events(ROWS[2].target, VIEWER)[1], "", AT)
    cases.changed_in_plan = plan.event
    for name, forged in pairs(cases) do
      if name == "changed_in_plan" then
        forged.event = "APPROVE" -- the plan's own Comment, edited once the plan holds it
      end
      local ok, e = pcall(gh_mutation.submit_review, "github.com", vim.tbl_extend("force", plan, { event = forged }))
      eq(false, ok, name .. ": submit_review built a request")
      truthy(tostring(e):find("PermittedEvent", 1, true), tostring(e))
    end
  end)
end)

---The submit view's label of each event, as it reads them (types/submit.lua's ReviewEventLabel).
local LABEL = { COMMENT = "Comment", APPROVE = "Approve", REQUEST_CHANGES = "Request changes" }

---The summary's "Event: " line offering `offers`, the first chosen (bracketed).
---@param offers lookout.ReviewEvent[]
---@return string
local function expected_event_line(offers)
  local labels = vim.tbl_map(function(event)
    return LABEL[event]
  end, offers)
  labels[1] = "[" .. labels[1] .. "]"
  return "Event: " .. table.concat(labels, "  ")
end

describe("sibling: shell/submit_view", function()
  local function close_floats()
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(w).relative ~= "" then
        pcall(vim.api.nvim_win_close, w, true)
      end
    end
  end

  local function floats()
    return vim.tbl_filter(function(w)
      return vim.api.nvim_win_get_config(w).relative ~= ""
    end, vim.api.nvim_list_wins())
  end

  ---The open summary float's "Event: " line, or nil.
  local function event_line()
    for _, win in ipairs(floats()) do
      local line = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, 1, false)[1]
      if line and vim.startswith(line, "Event: ") then
        return line
      end
    end
    return nil
  end

  local function view()
    local config = require("lookout.core.config").parse({}).value
    return require("lookout.shell.submit_view").new(config)
  end

  local function model(events)
    return { pr = 142, events = events, inline = {}, to_body = {}, body = "" }
  end

  for _, row in ipairs(ROWS) do
    it(row.name .. ": the view offers exactly the events allowed_events issued, the first chosen", function()
      local submit = require("lookout.core.submit")
      local ok, e = pcall(function()
        view().open(vim.api.nvim_get_current_tabpage(), model(submit.allowed_events(row.target, VIEWER)), { confirm = function() end, cancel = function() end })
        eq(expected_event_line(row.offers), event_line())
      end)
      close_floats()
      assert(ok, e)
    end)
  end

  it("confirm hands back the PermittedEvent itself that <Tab> chose", function()
    local submit = require("lookout.core.submit")
    local events = submit.allowed_events(ROWS[1].target, VIEWER)
    local confirmed = {}
    local ok, e = pcall(function()
      view().open(vim.api.nvim_get_current_tabpage(), model(events), {
        confirm = function(choice)
          confirmed[#confirmed + 1] = choice
        end,
        cancel = function() end,
      })
      driver.press("<Esc><Tab><Tab><C-s>")
    end)
    close_floats()
    assert(ok, e)
    eq(1, #confirmed)
    truthy(rawequal(events[3], confirmed[1]), "not the issued value: " .. vim.inspect(confirmed[1]))
    truthy(submit.is_permitted(confirmed[1]))
  end)

  it("refuses a model holding an event built by hand, copied, or changed after issue, and draws nothing", function()
    local submit = require("lookout.core.submit")
    for name, forged in pairs(forgeries()) do
      for _, events in ipairs({ { forged }, { submit.allowed_events(ROWS[1].target, VIEWER)[1], forged } }) do
        local before = #floats()
        local ok, e = pcall(view().open, vim.api.nvim_get_current_tabpage(), model(events), { confirm = function() end, cancel = function() end })
        eq(false, ok, name .. ": the view drew it")
        truthy(tostring(e):find("PermittedEvent", 1, true), tostring(e))
        eq(before, #floats(), name .. ": a float was drawn")
      end
    end
  end)
end)

-- Through setup: the CT-6 comments world's PR #142 (tests/acceptance/support/comments_world.lua), `s` in
-- its review panel, the submit view's keys, and the stand-in gh as GitHub's server: an
-- addPullRequestReview that lands is appended to the server-state list `reviews`, which LookoutMyReviews
-- answers (tests/fixtures/graphql/submit/my_reviews.json).
describe("through setup", function()
  local world = require("support.world")
  local gh = require("support.gh")
  local content = require("acceptance.support.review_content")
  local screen = require("acceptance.support.review_screen")
  local cw = require("acceptance.support.comments_world")

  local OPS = { submit = "LookoutAddPullRequestReview", my_reviews = "LookoutMyReviews" }
  local FIXTURE = "graphql/submit/my_reviews.json"
  local REVIEWS = "reviews"
  local GH_STATE = { COMMENT = "COMMENTED", APPROVE = "APPROVED", REQUEST_CHANGES = "CHANGES_REQUESTED" }
  local SUBMIT_MS = 2500

  ---addPullRequestReview's answers, one per event: `posted` lands the review and answers it, `lost`
  ---answers no JSON and lands nothing.
  ---@param how "posted"|"lost"
  local function submit_answers(how)
    local out = {}
    for _, event in ipairs(require("lookout.core.submit").EVENTS) do
      local r
      if how == "posted" then
        local review = fixture(FIXTURE).review
        review.state = GH_STATE[event]
        r = { append = { to = REVIEWS, value = review }, stdout_state = { list = REVIEWS, template = { data = { addPullRequestReview = { pullRequestReview = review } } } } }
      else
        local lost = fixture(FIXTURE).lost
        r = { stdout = lost.stdout, stderr = lost.stderr, exit = lost.exit }
      end
      r.when, r.repeats = { event = event }, true
      out[#out + 1] = r
    end
    return out
  end

  ---Points the stand-in at the comments world with the submission's answers (a fresh log and state).
  local function serve(w, how)
    cw.serve(w, {
      review = {
        responses = {
          [OPS.submit] = submit_answers(how),
          [OPS.my_reviews] = { { stdout_state = { list = REVIEWS, template = fixture(FIXTURE)[OPS.my_reviews] }, repeats = true } },
        },
      },
    })
  end

  local function setup(w)
    require("lookout").setup(w:setup_opts({ timeouts = { submit_ms = SUBMIT_MS } }))
  end

  ---`:Review 142`; waits for its panel.
  local function open_review()
    vim.api.nvim_cmd({ cmd = "Review", args = { tostring(content.PR) } }, {})
    await(function()
      return screen.panel() ~= nil and screen.section(screen.panel_lines(), "Files") ~= nil
    end, 2 * world.WAIT_MS, "the review panel of #142")
    return vim.api.nvim_get_current_tabpage()
  end

  ---The current tab's submit view: the summary float (its "Event: " line) and the body editor.
  local function submit_view()
    local summary, editor
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      local buf = vim.api.nvim_win_get_buf(win)
      if screen.is_safe(buf) and vim.api.nvim_win_get_config(win).relative ~= "" then
        if vim.bo[buf].buftype == "acwrite" then
          editor = win
        elseif screen.find(screen.buf_lines(buf), "^Event: ") then
          summary = buf
        end
      end
    end
    return summary and editor and { summary = summary, editor = editor } or nil
  end

  ---`s` on the panel's first line; waits for the submit view.
  local function open_submit()
    screen.focus(assert(screen.panel(), "no review panel"), 1)
    driver.press("s")
    return await(submit_view, nil, "the submit view")
  end

  ---The summary's event line.
  local function event_line(v)
    local lines = screen.buf_lines(v.summary)
    return lines[assert(screen.find(lines, "^Event: "), "no Event: line")]
  end

  ---#142 as each row has it: written by someone else and open, mine, merged, closed.
  local PRS = {
    { name = "an open PR someone else wrote", offers = { "COMMENT", "APPROVE", "REQUEST_CHANGES" } },
    {
      name = "one's own open PR",
      offers = { "COMMENT" },
      pr = function(pr)
        pr.author, pr.viewer_did_author = content.VIEWER, true
      end,
    },
    {
      name = "a merged PR",
      offers = { "COMMENT" },
      pr = function(pr)
        pr.state, pr.merged_by, pr.merged_at = "MERGED", "bob", pr.updated_at
      end,
    },
    {
      name = "a PR closed without merging",
      offers = { "COMMENT" },
      pr = function(pr)
        pr.state, pr.closed_by, pr.closed_at = "CLOSED", "alice", pr.updated_at
      end,
    },
  }

  for _, case in ipairs(PRS) do
    it("shell/submit_view: s on " .. case.name .. " offers " .. table.concat(case.offers, ", "), function()
      local w = cw.new()
      if case.pr then
        case.pr(w:pr())
      end
      serve(w, "posted")
      w:enter()
      setup(w)
      open_review()
      local v = open_submit()
      local want = expected_event_line(case.offers)
      eq(want, event_line(v))
      for _ = 1, #case.offers do
        vim.api.nvim_set_current_win(v.editor)
        driver.press("<Tab>")
      end
      eq(want, event_line(v), "<Tab> walks the offered events only, wrapping")
    end)
  end

  it("orchestrator/comments: confirming the event chosen with <Tab> posts that event", function()
    local w = cw.new()
    serve(w, "posted")
    w:enter()
    setup(w)
    open_review()
    local v = open_submit()
    vim.api.nvim_set_current_win(v.editor)
    driver.press("<Tab><Tab>")
    eq("Event: Comment  Approve  [Request changes]", event_line(v))
    driver.press("<C-s>")
    local call = await(function()
      return cw.calls(OPS.submit)[1]
    end, nil, "the addPullRequestReview call")
    eq("REQUEST_CHANGES", call.variables.event)
    eq(1, #gh.list(REVIEWS), "one review on GitHub")
  end)

  it("orchestrator/comments: an Approve offered while the PR was open and confirmed once R read it as merged posts nothing", function()
    local w = cw.new()
    serve(w, "posted")
    w:enter()
    setup(w)
    local tab = open_review()
    local v = open_submit()
    vim.api.nvim_set_current_win(v.editor)
    driver.press("<Tab>")
    eq("Event: Comment  [Approve]  Request changes", event_line(v))
    local pr = w:pr()
    pr.state, pr.merged_by, pr.merged_at = "MERGED", "bob", pr.updated_at
    serve(w, "posted")
    screen.focus(assert(screen.panel(), "no review panel"), 1)
    driver.press("R")
    await(function()
      return screen.find(screen.panel_lines(tab), "[Mm]erged") ~= nil
    end, 2 * world.WAIT_MS, "the panel to show the PR merged")
    vim.api.nvim_set_current_win(v.editor)
    driver.press("<C-s>")
    await(function()
      return vim.iter(world.notifications()):any(function(n)
        return n.msg:find("no longer takes the chosen event (approve)", 1, true) ~= nil
      end)
    end, nil, "the message that nothing was sent")
    eq(0, #cw.calls(OPS.submit), "nothing posts")
    eq(0, #gh.list(REVIEWS))
  end)

  local function records(w)
    return cw.stored(w, function(x)
      return type(x.settle_until) == "number" and type(x.fingerprint) == "string" and type(x.draft_revs) == "table"
    end)
  end

  ---The answers submit.replacement gives from now on, in order.
  ---@return string[] kinds
  local function replacement_answers()
    local submit = require("lookout.core.submit")
    local real, kinds = submit.replacement, {}
    submit.replacement = function(input)
      local answer = real(input)
      kinds[#kinds + 1] = answer.kind
      return answer
    end
    return kinds -- the next restart loads a fresh core/submit
  end

  ---An Approve with one draft confirmed on #142 and never answered; then, after a restart and with the clock
  ---past the record's window, `s` in the PR's new tab, `change` made to the PR meanwhile.
  ---@param change fun(pr: table)?
  local function reconcile_lost_approve(change)
    local T = os.time()
    world.set_time(T)
    local w = cw.new()
    serve(w, "lost")
    w:enter()
    setup(w)
    local tab = open_review()
    screen.focus_file("src/auth.lua")
    driver.press("<CR>")
    local pane = await(function()
      local win, buf = screen.pane()
      return buf and vim.endswith(vim.api.nvim_buf_get_name(buf), "/src/auth.lua") and win
    end, nil, "the pane to show src/auth.lua")
    screen.focus(pane, 45)
    driver.press("c")
    await(function()
      return screen.in_float() and cw.editing() ~= nil
    end, nil, "the composer")
    driver.press("<Esc>ggcGkeep me<Esc>")
    vim.api.nvim_cmd({ cmd = "write" }, {})
    vim.api.nvim_cmd({ cmd = "close" }, {})
    await(function()
      return cw.draft(w, "keep me") ~= nil
    end, nil, "the draft stored")
    local v = open_submit()
    vim.api.nvim_set_current_win(v.editor)
    driver.press("<Tab>")
    eq("Event: Comment  [Approve]  Request changes", event_line(v))
    driver.press("<C-s>")
    local record = await(function()
      return #cw.calls(OPS.submit) == 1 and records(w)[1]
    end, SUBMIT_MS + 2 * world.WAIT_MS, "the APPROVE record, its outcome unknown")
    eq("APPROVE", record.event)
    eq(0, #gh.list(REVIEWS), "nothing reached GitHub")
    truthy(vim.api.nvim_tabpage_is_valid(tab))

    -- A restart, the clock past the record's window.
    local env = { vim.env.LOOKOUT_FAKE_GH, vim.env.LOOKOUT_FAKE_GH_LOG, vim.env.LOOKOUT_FAKE_GH_STATE }
    world.restart()
    world.reset()
    vim.env.LOOKOUT_FAKE_GH, vim.env.LOOKOUT_FAKE_GH_LOG, vim.env.LOOKOUT_FAKE_GH_STATE = env[1], env[2], env[3]
    world.set_time(record.settle_until + 3600)
    if change then
      change(w:pr())
    end
    serve(w, "posted")
    w:enter()
    setup(w)
    local answers = replacement_answers()
    local reopened = open_review()
    local before = #world.notifications()
    screen.focus(assert(screen.panel(), "no review panel"), 1)
    driver.press("s")
    return {
      w = w,
      tab = reopened,
      answers = answers,
      said = function()
        return vim.list_slice(world.notifications(), before + 1)
      end,
    }
  end

  it("orchestrator/comments: an APPROVE record never answered, reconciled past its window in the PR's merged tab, settles rejected: nothing posts, the draft stays", function()
    local r = reconcile_lost_approve(function(pr)
      pr.state, pr.merged_by, pr.merged_at = "MERGED", "bob", pr.updated_at
    end)
    await(function()
      return #r.said() > 0
    end, nil, "the reconciliation's message")
    vim.wait(300, function()
      return false
    end, 10)
    eq(1, #r.said(), "one message")
    truthy(r.said()[1].msg:find("no longer takes its event", 1, true), r.said()[1].msg)
    eq({ "unofferable" }, r.answers, "decided by submit.replacement, before anything is read")
    eq(1, #cw.calls(OPS.my_reviews), "my reviews checked once")
    eq(0, #cw.calls(OPS.submit), "nothing posts")
    eq(0, #gh.list(REVIEWS), "nothing on GitHub")
    await(function()
      return #records(r.w) == 0
    end, nil, "the record settled")
    eq(1, #cw.drafts(r.w), "the draft is still stored")
    eq(nil, submit_view(), "no submit view opened")
    local lines = screen.panel_lines(r.tab)
    eq("Pending  1 draft", lines[screen.section(lines, "Pending")])
  end)

  it("orchestrator/comments: the same record in the tab of the PR still open is replaced through submit.replacement: its Approve posts once", function()
    local r = reconcile_lost_approve()
    await(function()
      return #records(r.w) == 0 and #cw.drafts(r.w) == 0
    end, nil, "the replacement posted and settled")
    await(function()
      return #r.said() > 0 -- the file is written before the editor hears of it
    end, nil, "the message")
    eq({ "needs_placeable", "replace" }, r.answers)
    local calls = cw.calls(OPS.submit)
    eq({ 1, 1 }, { #calls, #gh.list(REVIEWS) })
    eq("APPROVE", calls[1].variables.event)
    eq({ "lookout: the review on PR #142 was posted" }, vim.tbl_map(function(n)
      return n.msg
    end, r.said()))
  end)
end)

describe("catch-all", function()
  it("recognises the owned literals in code and strings, not in comments or other words", function()
    for _, hit in ipairs({
      'local e = "APPROVE"',
      "local e = 'REQUEST_CHANGES'",
      'query = "mutation { addPullRequestReview(input: {event: APPROVE}) }"',
      "return { event = e, permitted = true }",
      "t.permitted=true",
      't["permitted"] = true',
      "local s = [[REQUEST_CHANGES]]",
    }) do
      truthy(holds_owned_literal(hit), "missed: " .. hit)
    end
    for _, miss in ipairs({
      'local s = "APPROVED"',
      'local s = "CHANGES_REQUESTED"',
      "-- APPROVE is offered only by core/submit",
      "--[[ permitted = true ]] local x = 1",
      "--[==[ REQUEST_CHANGES ]==]",
      "if p.permitted == true then end",
      "local permitted = true_value",
      'local s = "-- not a comment" -- APPROVE',
      'local s = "a \\" APPROVED"',
    }) do
      truthy(not holds_owned_literal(miss), "false alarm: " .. miss)
    end
  end)

  it("APPROVE, REQUEST_CHANGES and permitted = true appear only in core/submit.lua outside types/, the event names also in core/review_event.lua", function()
    local files = scan.shipped_lua()
    for _, rel in ipairs({ OWNER, VOCABULARY }) do
      truthy(vim.tbl_contains(files, rel), "the scan did not find " .. rel)
      truthy(holds_owned_literal(scan.read(rel)), rel .. " no longer holds the owned literals")
    end
    eq(nil, scan.mask(scan.read(VOCABULARY)):find(PERMITTED_TRUE), VOCABULARY .. " builds a PermittedEvent")
    local offenders = vim.tbl_filter(function(rel)
      return rel ~= OWNER and rel ~= VOCABULARY and not vim.startswith(rel, "lua/lookout/types/") and holds_owned_literal(scan.read(rel))
    end, files)
    eq({}, offenders)
  end)

  it("permitted_for is defined only in core/submit.lua", function()
    local function names(src)
      return scan.code_hits(src, { "function%s+[%w_.:]*%f[%w_]permitted_for%f[^%w_]", "%f[%w_]permitted_for%s*=[^=]" })
    end
    truthy(#names(scan.read(OWNER)) > 0, OWNER .. " no longer holds permitted_for")
    eq({}, scan.offenders(scan.shipped_lua(), { [OWNER] = true }, names))
  end)
end)
