-- core/target_kind: the closed set of review targets, and tables that cannot miss one. That the set is the declared
-- types' is tests/acceptance/target_spec's (FR-020).

local target_kind = require("lookout.core.target_kind")

---An entry for every kind, its own name.
local function names()
  local out = {}
  for _, kind in ipairs(target_kind.ALL) do
    out[kind] = kind
  end
  return out
end

describe("target_kind", function()
  it("splits the kinds into those that review a PR and those that do not", function()
    local all = {}
    for _, kind in ipairs(target_kind.PR) do
      all[#all + 1] = kind
      eq(true, target_kind.is_pr(kind), kind)
    end
    for _, kind in ipairs(target_kind.LOCAL) do
      all[#all + 1] = kind
      eq(false, target_kind.is_pr(kind), kind)
    end
    eq(target_kind.ALL, all)
  end)

  it("total answers each kind's entry, false included", function()
    local entries = names()
    entries.commit = false
    local of = target_kind.total(entries)
    for _, kind in ipairs(target_kind.ALL) do
      eq(entries[kind], of(kind))
    end
  end)

  it("total refuses a table that misses any kind, or names another, as it is built", function()
    for _, kind in ipairs(target_kind.ALL) do
      local entries = names()
      entries[kind] = nil
      local ok, e = pcall(target_kind.total, entries)
      eq({ false, true }, { ok, tostring(e):find("misses " .. kind, 1, true) ~= nil }, tostring(e))
    end
    local entries = names()
    entries.tag = "tag"
    local ok, e = pcall(target_kind.total, entries)
    eq({ false, true }, { ok, tostring(e):find("names another: tag", 1, true) ~= nil }, tostring(e))
  end)

  it("a total raises on a kind outside the set, naming it", function()
    local of = target_kind.total(names())
    for _, kind in ipairs({ "tag", false }) do
      local ok, e = pcall(of, kind)
      eq({ false, true }, { ok, tostring(e):find("outside the closed set: " .. tostring(kind), 1, true) ~= nil }, tostring(e))
    end
    eq(false, (pcall(of, nil)))
  end)
end)
