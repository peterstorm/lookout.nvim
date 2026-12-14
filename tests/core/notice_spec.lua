-- core/notice: whether a background failure is shown, once per notice key (AD-13, FR-072): the kind, and
-- for local_failed its op's family too (ADR-0007). Pure over a seen set; shell/notify.background holds
-- the one process-wide set and adopts the set a `show` answers.

---A local_failed of `op`.
local function local_failed(op)
  return { kind = "local_failed", op = op, detail = "x" }
end

describe("notice", function()
  it("shows the first failure of a key and remembers the key", function()
    local notice = require("lookout.core.notice")
    local d = notice.decide(notice.empty(), "fetch_failed")
    eq(true, d.show)
    eq(false, notice.decide(d.seen, "fetch_failed").show)
  end)

  it("stays quiet for a key already seen", function()
    local notice = require("lookout.core.notice")
    local seen = notice.decide(notice.empty(), "object_missing").seen
    eq({ show = false }, notice.decide(seen, "object_missing"))
  end)

  it("keeps keys apart: a second key still shows once", function()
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

  it("refuses a key that is not a non-empty string", function()
    local notice = require("lookout.core.notice")
    for _, key in ipairs({ "", 3, false }) do
      local ok, e = pcall(notice.decide, notice.empty(), key)
      eq(false, ok)
      truthy(tostring(e):find("notice: key", 1, true), tostring(e))
    end
    local ok, e = pcall(notice.decide, notice.empty(), nil)
    eq(false, ok)
    truthy(tostring(e):find("notice: key", 1, true), tostring(e))
  end)

  it("shows exactly the first failure of each key, for any sequence", function()
    local notice = require("lookout.core.notice")
    local keys = { "gh_unauthenticated", "rate_limited", "fetch_failed", "object_missing", "local_failed:store" }
    property(function(rand)
      local seq = {}
      for i = 1, rand(0, 30) do
        seq[i] = keys[rand(#keys)]
      end
      return seq
    end, function(seq)
      local seen, shown, want, first = notice.empty(), {}, {}, {}
      for i, key in ipairs(seq) do
        local d = notice.decide(seen, key)
        if d.show then
          seen = d.seen
          shown[#shown + 1] = i
        end
        if not first[key] then
          first[key] = true
          want[#want + 1] = i
        end
      end
      eq(want, shown)
    end)
  end)
end)

describe("notice.key", function()
  it("is the kind for every loud kind but local_failed", function()
    local notice = require("lookout.core.notice")
    eq("fetch_failed", notice.key({ kind = "fetch_failed", from = "github", op = "open_prs", detail = "x" }))
    eq("rate_limited", notice.key({ kind = "rate_limited", reset_at = 1 }))
    eq("object_missing", notice.key({ kind = "object_missing", sha = string.rep("a", 40) }))
  end)

  it("names a local_failed op's family", function()
    local notice = require("lookout.core.notice")
    local cases = {
      ["config"] = "input",
      ["repo.override"] = "input",
      ["path.repo_path"] = "input",
      ["object_need"] = "input",
      ["store"] = "store",
      ["store.save"] = "store",
      ["store.load"] = "store",
      ["lock"] = "lock",
      ["update_ref"] = "other",
      ["gitcmd.show"] = "other",
      ["check_attr"] = "other",
      ["storefront"] = "other",
      ["lockfile"] = "other",
      ["pathology"] = "other",
    }
    for op, family in pairs(cases) do
      eq("local_failed:" .. family, notice.key(local_failed(op)), op)
    end
  end)

  it("refuses a failure with no kind, and a local_failed with no op", function()
    local notice = require("lookout.core.notice")
    for _, e in ipairs({ "local_failed", {}, { kind = "" } }) do
      local ok, err = pcall(notice.key, e)
      eq(false, ok)
      truthy(tostring(err):find("notice: a background failure", 1, true), tostring(err))
    end
    for _, op in ipairs({ "", 3 }) do
      local ok, err = pcall(notice.key, { kind = "local_failed", op = op, detail = "x" })
      eq(false, ok)
      truthy(tostring(err):find("notice: a local_failed op", 1, true), tostring(err))
    end
  end)

  it("a background config failure no longer hides a later store or lock failure", function()
    local notice = require("lookout.core.notice")
    local seen = notice.decide(notice.empty(), notice.key(local_failed("config"))).seen
    local store = notice.decide(seen, notice.key(local_failed("store.save")))
    eq(true, store.show, "the store failure after a config one")
    local lock = notice.decide(store.seen, notice.key(local_failed("lock")))
    eq(true, lock.show, "the lock failure after both")
    eq(false, notice.decide(lock.seen, notice.key(local_failed("store.claim"))).show, "a second store failure")
    eq(false, notice.decide(lock.seen, notice.key(local_failed("path.repo_path"))).show, "a second input failure")
  end)

  it("shows the first failure of each op family once, whatever the op and order", function()
    local notice = require("lookout.core.notice")
    local ops = { "config", "repo.override", "path.repo_path", "store.save", "store.load", "lock", "update_ref", "gitcmd.show" }
    local family_of = {
      config = "input", ["repo.override"] = "input", ["path.repo_path"] = "input",
      ["store.save"] = "store", ["store.load"] = "store", lock = "lock",
      update_ref = "other", ["gitcmd.show"] = "other",
    }
    property(function(rand)
      local seq = {}
      for i = 1, rand(0, 30) do
        seq[i] = ops[rand(#ops)]
      end
      return seq
    end, function(seq)
      local seen, shown, families = notice.empty(), {}, {}
      for _, op in ipairs(seq) do
        local d = notice.decide(seen, notice.key(local_failed(op)))
        if d.show then
          seen = d.seen
          shown[#shown + 1] = family_of[op]
        end
        families[family_of[op]] = true
      end
      -- every family met is shown exactly once
      local once = {}
      for _, f in ipairs(shown) do
        eq(nil, once[f], "shown twice: " .. f)
        once[f] = true
      end
      eq(families, once)
    end)
  end)
end)
