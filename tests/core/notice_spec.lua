-- core/notice: whether a background failure is shown, once per kind (AD-13, FR-072). Pure over a seen
-- set; shell/notify.background holds the one process-wide set and adopts the set a `show` answers.

describe("notice", function()
  it("shows the first failure of a kind and remembers the kind", function()
    local notice = require("lookout.core.notice")
    local d = notice.decide(notice.empty(), "fetch_failed")
    eq(true, d.show)
    eq(false, notice.decide(d.seen, "fetch_failed").show)
  end)

  it("stays quiet for a kind already seen", function()
    local notice = require("lookout.core.notice")
    local seen = notice.decide(notice.empty(), "object_missing").seen
    eq({ show = false }, notice.decide(seen, "object_missing"))
  end)

  it("keeps kinds apart: a second kind still shows once", function()
    local notice = require("lookout.core.notice")
    local seen = notice.decide(notice.empty(), "fetch_failed").seen
    local d = notice.decide(seen, "worktree_failed")
    eq(true, d.show)
    eq(false, notice.decide(d.seen, "fetch_failed").show)
    eq(false, notice.decide(d.seen, "worktree_failed").show)
  end)

  it("decide leaves the given set unchanged", function()
    local notice = require("lookout.core.notice")
    local empty = notice.empty()
    notice.decide(empty, "fetch_failed")
    eq(true, notice.decide(empty, "fetch_failed").show)
  end)

  it("refuses a kind that is not a non-empty string", function()
    local notice = require("lookout.core.notice")
    for _, kind in ipairs({ "", 3, false }) do
      local ok, e = pcall(notice.decide, notice.empty(), kind)
      eq(false, ok)
      truthy(tostring(e):find("notice: kind", 1, true), tostring(e))
    end
    local ok, e = pcall(notice.decide, notice.empty(), nil)
    eq(false, ok)
    truthy(tostring(e):find("notice: kind", 1, true), tostring(e))
  end)

  it("shows exactly the first failure of each kind, for any sequence", function()
    local notice = require("lookout.core.notice")
    local kinds = { "gh_unauthenticated", "rate_limited", "fetch_failed", "object_missing", "local_failed" }
    property(function(rand)
      local seq = {}
      for i = 1, rand(0, 30) do
        seq[i] = kinds[rand(#kinds)]
      end
      return seq
    end, function(seq)
      local seen, shown, want, first = notice.empty(), {}, {}, {}
      for i, kind in ipairs(seq) do
        local d = notice.decide(seen, kind)
        if d.show then
          seen = d.seen
          shown[#shown + 1] = i
        end
        if not first[kind] then
          first[kind] = true
          want[#want + 1] = i
        end
      end
      eq(want, shown)
    end)
  end)
end)
