-- Review:note_review_work, status, reload_state and pick (AD-20, FR-021, FR-064): the recorded head, the
-- state reload and the PR picker.
-- Driven through the shared world in orchestrator.support.review_world.

local W = require("orchestrator.support.review_world")
local result, review_doc, ok, err, sha, HEAD = W.result, W.review_doc, W.ok, W.err, W.sha, W.HEAD
local C1, C2, BLOB_A, NOW, MERGED, pr_target = W.C1, W.C2, W.BLOB_A, W.NOW, W.MERGED, W.pr_target
local world, open_pr, file_ctx = W.world, W.open_pr, W.file_ctx

-- note_review_work, status, reload_state ------------------------------------------------------------------

describe("Review:note_review_work", function()
  it("records the loaded head the first time, and not again at that head", function()
    local w = world()
    local tab = open_pr(w)
    w.review:note_review_work(tab)
    w.review:handle(tab).note_review_work()
    eq({ { pr = 142, head = HEAD, old = nil } }, w.reviewed.records)
  end)

  it("work stored after its tab closed is recorded once, and not when the tab had recorded the head", function()
    for _, before in ipairs({ false, true }) do
      local w = world()
      local tab = open_pr(w)
      local h = w.review:handle(tab)
      if before then
        h.note_review_work()
      end
      w.review:close(tab)
      h.note_review_work()
      eq({ { pr = 142, head = HEAD, old = nil } }, w.reviewed.records, "recorded before: " .. tostring(before))
    end
  end)

  it("work stored after its tab closed records nothing while what the reviewed ref holds was never read", function()
    local w = world()
    w.reviewed.read_answer = err({ kind = "local_failed", op = "read_ref", detail = "cannot read" })
    local tab = open_pr(w)
    local h = w.review:handle(tab)
    w.review:close(tab)
    h.note_review_work()
    eq({}, w.reviewed.records)
  end)

  it("records nothing for a merged PR", function()
    local w = world()
    w.targets.answers.default = ok(pr_target(MERGED))
    local tab = open_pr(w)
    w.review:note_review_work(tab)
    eq({}, w.reviewed.records)
  end)

  it("a lost reviewed-head CAS leaves the tab usable and records nothing again at that head", function()
    local w = world()
    w.reviewed.ref = { kind = "behind", baseline = { reviewed = C1, commits = 2, rebased = false } }
    w.reviewed.record_answer = ok({ moved = false, now = C2 })
    local tab = open_pr(w)
    w.review:note_review_work(tab)
    eq({ { pr = 142, head = HEAD, old = C1 } }, w.reviewed.records)
    w.review:note_review_work(tab)
    eq(1, #w.reviewed.records, "no second record against the stale old value")
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/a.lua"))
    eq("#142 · 1/3 · 0 drafts", w.view.labels[tab], "later work still runs")
    eq({}, w.notes, "Reviewed passes its own failures to background; the tab says nothing")
  end)

  it("a record that failed is made again by the next review work, and once it is answered never again", function()
    local w = world()
    w.reviewed.record_answer = err({ kind = "local_failed", op = "update_ref", detail = "cannot lock ref" })
    local tab = open_pr(w)
    w.review:note_review_work(tab)
    w.reviewed.record_answer = nil
    w.review:note_review_work(tab)
    w.review:note_review_work(tab)
    local one = { pr = 142, head = HEAD, old = nil }
    eq({ one, one }, w.reviewed.records)
  end)

  it("review work done while the record is out makes no second one", function()
    local w = world()
    local tab, answer = open_pr(w), nil
    function w.reviewed:record(_, _, _, cb)
      w.reviewed.records[#w.reviewed.records + 1] = true
      answer = cb
    end
    w.review:note_review_work(tab)
    w.review:note_review_work(tab)
    eq(1, #w.reviewed.records)
    answer(ok({ moved = true }))
    w.review:note_review_work(tab)
    eq(1, #w.reviewed.records)
  end)

  it("a reviewed head that could not be read is read again before it is recorded, and its ↻ line appears", function()
    local w = world()
    local failed = { kind = "local_failed", op = "read_ref", detail = "cannot read" }
    w.reviewed.read_answer = err(failed)
    local tab = open_pr(w)
    w.review:note_review_work(tab)
    eq({}, w.reviewed.records, "what the ref holds is not known: nothing to compare and swap")
    eq({ result.describe(failed), result.describe(failed) }, vim.tbl_map(function(n)
      return n.msg
    end, w.notes))
    w.reviewed.read_answer = nil
    w.reviewed.ref = { kind = "behind", baseline = { reviewed = C1, commits = 2, rebased = false } }
    w.review:note_review_work(tab)
    eq({ { pr = 142, head = HEAD, old = C1 } }, w.reviewed.records)
    truthy(W.has_line(w.view.panels[tab], "↻ 2 commits"), vim.inspect(W.texts(w.view.panels[tab])))
    eq(2, #w.notes)
  end)

  it("a failed reviewed-head record leaves the tab usable", function()
    local w = world()
    w.reviewed.record_answer = err({ kind = "local_failed", op = "update_ref", detail = "cannot lock ref" })
    local tab = open_pr(w)
    w.review:note_review_work(tab)
    eq(1, #w.reviewed.records)
    w.review:dispatch(tab, "toggle_viewed", file_ctx(tab, "src/a.lua"))
    eq("#142 · 1/3 · 0 drafts", w.view.labels[tab])
    eq({}, w.notes)
  end)
end)

describe("Review:status and reload_state", function()
  it("status is the review summary, empty for a tab that reviews nothing", function()
    local w = world()
    local tab = open_pr(w)
    eq("#142 · 0/3 · 0 drafts", w.review:status(tab))
    eq("", w.review:status(tab + 1000))
  end)

  it("reload_state reloads the tab's document and redraws it", function()
    local w = world()
    local tab = open_pr(w)
    w.store.doc = review_doc.apply(review_doc.empty({ kind = "pr", n = 142 }), {
      { kind = "put_viewed", viewed = { path = "src/a.lua", blob = BLOB_A } },
    }, { now = NOW, rev_ids = { "elsewhere" } })
    w.review:reload_state(tab)
    eq(2, w.store.loads)
    eq("#142 · 1/3 · 0 drafts", w.view.labels[tab])
  end)
end)

-- pick ----------------------------------------------------------------------------------------------------

describe("Review:pick", function()
  local function summary(n, opts)
    return vim.tbl_extend("force", {
      number = n,
      title = "PR " .. n,
      author = { kind = "user", login = "alice" },
      is_draft = false,
      head_ref = "topic-" .. n,
      head_oid = sha(0x200 + n),
      base_ref = "main",
      updated_at = NOW - n,
      review_requested = false,
      viewer_is_author = false,
      files = { { path = "src/a.lua", additions = 3, deletions = 1 } },
      files_truncated = false,
    }, opts or {})
  end

  it("lists the index's PRs, review requested first, under the hidden-PR header, and opens the one chosen", function()
    local w = world()
    w.index = { kind = "fresh", index = { prs = { summary(1), summary(2, { review_requested = true }) }, total_open = 30, shown = 2 }, at = NOW, tried_at = NOW }
    w.choose = 1
    w.new():pick()
    eq(1, #w.picks)
    eq({ header = "showing 2 of 30 open PRs" }, w.picks[1].opts)
    eq(2, w.picks[1].entries[1].pr.number)
    truthy(w.picks[1].entries[1].text:find("#2 PR 2", 1, true), w.picks[1].entries[1].text)
    eq({ kind = "pr", number = 2 }, w.targets.requests[1])
  end)

  it("from a stale index lists the PRs the stale index kept and opens the one chosen", function()
    local w = world()
    w.index = {
      kind = "stale",
      index = { prs = { summary(7), summary(8) }, total_open = 2, shown = 2 },
      at = NOW - 600,
      tried_at = NOW,
      error = { kind = "fetch_failed", from = "github", op = "open_prs", detail = "timeout" },
    }
    w.choose = 2
    w.new():pick()
    eq(1, #w.picks)
    eq(
      { 7, 8 },
      vim.tbl_map(function(e)
        return e.pr.number
      end, w.picks[1].entries)
    )
    eq({ kind = "pr", number = 8 }, w.targets.requests[1])
    eq({}, w.notes)
  end)

  it("a picker closed without a choice opens nothing, resolves nothing and says nothing", function()
    local w = world()
    w.index = { kind = "fresh", index = { prs = { summary(1), summary(2) }, total_open = 2, shown = 2 }, at = NOW, tried_at = NOW }
    w.cancel = true
    w.new():pick()
    eq(1, #w.picks, "the picker was offered")
    eq({}, w.targets.requests, "no PR resolved")
    eq({}, w.view.tabs, "no tab")
    eq({}, w.objects.pins, "nothing pinned")
    eq({}, w.notes)
  end)

  it("with a good index asks the Session for no refresh", function()
    local w = world()
    w.index = { kind = "fresh", index = { prs = { summary(1) }, total_open = 1, shown = 1 }, at = NOW, tried_at = NOW }
    w.new():pick()
    eq({ {}, 1 }, { w.refreshes, #w.picks })
  end)

  it("without a good index refreshes manually first, then lists the index that refresh read", function()
    for _, kind in ipairs({ "empty", "failing", "off" }) do
      local w = world()
      w.index = ({
        empty = { kind = "empty" },
        failing = { kind = "failing", tried_at = NOW, error = { kind = "fetch_failed", from = "github", op = "open_prs", detail = "timeout" } },
        off = { kind = "off", reason = { kind = "gh_missing" } },
      })[kind]
      w.refresh_answer = ok({ kind = "fresh", index = { prs = { summary(4) }, total_open = 1, shown = 1 }, at = NOW, tried_at = NOW })
      w.new():pick()
      eq({ "manual" }, w.refreshes, kind)
      eq(1, #w.picks, kind)
      eq(4, w.picks[1].entries[1].pr.number, kind)
      eq({}, w.notes, kind)
    end
  end)

  it("when the refresh fails loudly opens no picker and adds nothing to the Session's line: never no open PRs", function()
    for _, e in ipairs({
      { kind = "fetch_failed", from = "github", op = "open_prs", detail = "HTTP 502: Bad Gateway" },
      { kind = "rate_limited", reset_at = NOW + 60 },
    }) do
      local w = world()
      w.index = { kind = "failing", tried_at = NOW, error = e }
      w.refresh_answer = err(e)
      w.new():pick()
      eq({ "manual" }, w.refreshes, e.kind)
      eq({ 0, {} }, { #w.picks, w.notes }, e.kind .. ": the Session shows a manual refresh's loud failure, at ERROR")
    end
  end)

  it("when the refresh fails quietly opens no picker and names why in one line, never no open PRs", function()
    local w = world()
    w.index = { kind = "off", reason = { kind = "gh_missing" } }
    w.refresh_answer = err({ kind = "gh_missing" })
    w.new():pick()
    eq(0, #w.picks)
    eq({ { msg = result.describe({ kind = "gh_missing" }), level = vim.log.levels.ERROR } }, w.notes)
  end)

  it("with no open PR opens no picker and says so in one line", function()
    local w = world()
    w.index = { kind = "fresh", index = { prs = {}, total_open = 0, shown = 0 }, at = NOW, tried_at = NOW }
    w.new():pick()
    eq(0, #w.picks)
    eq({ { msg = "lookout: no open PRs", level = vim.log.levels.INFO } }, w.notes)
  end)
end)

-- group.default-target-says --------------------------------------------------------------------------------

describe("group.default-target-says: :Review alone without a good index", function()
  local OFFLINE = { kind = "fetch_failed", from = "github", op = "open_prs", detail = "dial tcp: no route to host" }

  it("refreshes manually, opens the branch review all the same, and says in one WARN line that the PRs could not be read", function()
    for _, e in ipairs({ OFFLINE, { kind = "rate_limited", reset_at = NOW + 60 } }) do
      local w = W.branch_world()
      w.index = { kind = "failing", tried_at = NOW, error = e }
      w.refresh_answer = err(e)
      w.new():open({ kind = "default" })
      eq({ "manual" }, w.refreshes, e.kind)
      eq(1, #w.view.tabs, e.kind .. ": it works offline")
      eq({ { kind = "default" } }, w.targets.requests, e.kind)
      eq(1, #w.notes, vim.inspect(w.notes))
      eq(vim.log.levels.WARN, w.notes[1].level)
      local msg = w.notes[1].msg
      for _, part in ipairs({ "open PRs could not be read", result.reason(e), ":Review <number>" }) do
        truthy(msg:find(part, 1, true), ("the line says %q: %s"):format(part, msg))
      end
      eq(nil, msg:find("\n", 1, true), "one line")
    end
  end)

  it("says nothing when the Session has no GitHub index at all", function()
    for _, reason in ipairs({ { kind = "gh_missing" }, { kind = "no_github_remote" } }) do
      local w = W.branch_world()
      w.index = { kind = "off", reason = reason }
      w.refresh_answer = err(reason)
      w.new():open({ kind = "default" })
      eq(1, #w.view.tabs, reason.kind)
      eq({}, w.notes, reason.kind)
    end
  end)

  it("resolves the default target only once the refresh answered, and says nothing when it read the PRs", function()
    local w = W.branch_world()
    local answer
    function w.session.refresh(_, reason, cb)
      w.refreshes[#w.refreshes + 1] = reason
      answer = cb
    end
    w.new():open({ kind = "default" })
    eq({}, w.targets.requests, "the default target is chosen from the PRs")
    assert(answer, "a refresh is asked")(ok({ kind = "fresh", index = { prs = {}, total_open = 0, shown = 0 }, at = NOW, tried_at = NOW }))
    eq({ { kind = "default" } }, w.targets.requests)
    eq({}, w.notes)
  end)

  it("a good index, or a request that names its target, asks the Session for no refresh", function()
    local w = W.branch_world()
    w.new():open({ kind = "pr", number = 142 })
    w.index = { kind = "fresh", index = { prs = {}, total_open = 0, shown = 0 }, at = NOW, tried_at = NOW }
    w.review:open({ kind = "default" })
    eq({ 2, {}, {} }, { #w.view.tabs, w.refreshes, w.notes })
  end)
end)
