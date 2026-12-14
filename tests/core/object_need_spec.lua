-- core/object_need: the only ObjectNeed constructors (AD-22, AD-27). Pure. An ObjectNeed is never
-- empty: need.pr(n) names a PR; need.oids(shas) and need.pr_oids(n, shas) answer a Result that is
-- local_failed{op = "object_need"} for an empty list or an element that is not a full object id.
-- A PR number that is not a positive integer is a caller defect and raises.

local function need()
  return require("lookout.core.object_need")
end

local A = "0123456789abcdef0123456789abcdef01234567"
local B = string.rep("ab", 32)
local C = string.rep("c", 40)

local function value_of(r, what)
  truthy(r.ok, ("%s: expected ok, got %s"):format(what or "need", vim.inspect(r.error)))
  return r.value
end

local function error_of(r, what)
  truthy(not r.ok, ("%s: expected an error, got %s"):format(what or "need", vim.inspect(r.value)))
  return r.error
end

---Asserts `fn(module)` raises the PR-number defect; the module loads outside the guarded call, so a
---missing module fails the test instead of passing it.
local function raises(fn, what)
  local n = need()
  local ok, e = pcall(fn, n)
  truthy(not ok, (what or "call") .. " should raise")
  truthy(tostring(e):find("PR number", 1, true), "unexpected error: " .. tostring(e))
end

local HEX = "0123456789abcdefABCDEF"

local function sha(rand)
  local out = {}
  for i = 1, rand(1, 2) == 1 and 40 or 64 do
    local k = rand(1, #HEX)
    out[i] = HEX:sub(k, k)
  end
  return table.concat(out)
end

---A list of 0..5 elements, mostly Shas, sometimes junk (short hex, an option, a number).
local JUNK = { "abc", "-" .. A:sub(2), "HEAD", 7, "" }
local function sha_list(rand)
  local list = {}
  for i = 1, rand(0, 5) do
    list[i] = rand(1, 6) == 1 and JUNK[rand(1, #JUNK)] or sha(rand)
  end
  return list
end

local function is_sha(s)
  return type(s) == "string" and (#s == 40 or #s == 64) and s:find("^[0-9a-f]+$") ~= nil
end

describe("need.pr", function()
  it("names the PR", function()
    eq({ kind = "pr", pr = 7 }, need().pr(7))
  end)

  it("raises on a PR number that is not a positive integer (a caller defect)", function()
    for _, bad in ipairs({ 0, -1, 1.5, "7", true }) do
      raises(function(n)
        n.pr(bad)
      end, "need.pr(" .. vim.inspect(bad) .. ")")
    end
    raises(function(n)
      n.pr(nil)
    end, "need.pr(nil)")
  end)
end)

describe("need.oids", function()
  it("builds an oids need, Shas lowercased", function()
    eq({ kind = "oids", oids = { A } }, value_of(need().oids({ A })))
    eq({ kind = "oids", oids = { A, B } }, value_of(need().oids({ A:upper(), B })))
  end)

  it("drops repeated oids, first occurrence kept", function()
    eq({ kind = "oids", oids = { B, A } }, value_of(need().oids({ B, A, B, A:upper() })))
  end)

  it("refuses an empty list", function()
    eq({ kind = "local_failed", op = "object_need", detail = "no object ids to read" }, error_of(need().oids({})))
  end)

  it("refuses an element that is not a full object id, naming it", function()
    eq(
      { kind = "local_failed", op = "object_need", detail = "not a full object id (40 or 64 hex characters): HEAD" },
      error_of(need().oids({ A, "HEAD" }))
    )
    error_of(need().oids({ "-" .. A:sub(2) }))
    error_of(need().oids({ 7 }))
  end)

  it("refuses a list that is not a table", function()
    error_of(need().oids(A))
    error_of(need().oids(nil))
  end)

  it("copies, so the caller's list cannot empty the need", function()
    local list = { A }
    local n = value_of(need().oids(list))
    list[1] = nil
    eq({ kind = "oids", oids = { A } }, n)
  end)
end)

describe("need.pr_oids", function()
  it("builds a pr_oids need", function()
    eq({ kind = "pr_oids", pr = 7, oids = { A, C } }, value_of(need().pr_oids(7, { A, C })))
  end)

  it("refuses an empty list", function()
    eq({ kind = "local_failed", op = "object_need", detail = "no object ids to read" }, error_of(need().pr_oids(7, {})))
  end)

  it("refuses a hole that leaves the list empty (an absent baseline)", function()
    local reviewed = nil
    error_of(need().pr_oids(7, { reviewed }))
  end)

  it("refuses an element that is not a full object id", function()
    error_of(need().pr_oids(7, { A, "main" }))
  end)

  it("raises on a PR number that is not a positive integer (a caller defect)", function()
    raises(function(n)
      n.pr_oids(0, { A })
    end, "need.pr_oids(0, ...)")
  end)
end)

describe("ObjectNeed properties", function()
  it("property: no constructor yields an empty need; every oid is a full lowercase Sha", function()
    property(300, function(rand)
      return { pr = rand(1, 100000), list = sha_list(rand) }
    end, function(case)
      local valid = #case.list > 0
      for _, s in ipairs(case.list) do
        valid = valid and type(s) == "string" and is_sha(s:lower())
      end
      for _, r in ipairs({ need().oids(case.list), need().pr_oids(case.pr, case.list) }) do
        eq(valid, r.ok, vim.inspect(case.list))
        if r.ok then
          truthy(#r.value.oids >= 1, "empty need")
          for _, oid in ipairs(r.value.oids) do
            truthy(is_sha(oid), oid)
          end
        else
          eq("local_failed", r.error.kind)
          eq("object_need", r.error.op)
        end
      end
      truthy(need().pr(case.pr).pr == case.pr)
    end)
  end)

  it("property: the need's oids are exactly the input's distinct Shas, so building again changes nothing", function()
    property(function(rand)
      local list = {}
      for i = 1, rand(1, 6) do
        list[i] = (i > 1 and rand(1, 3) == 1) and list[rand(1, i - 1)] or sha(rand)
      end
      return list
    end, function(list)
      local n = value_of(need().oids(list))
      local seen = {}
      for _, oid in ipairs(n.oids) do
        truthy(not seen[oid], "repeated " .. oid)
        seen[oid] = true
      end
      for _, s in ipairs(list) do
        truthy(seen[s:lower()], "lost " .. s)
      end
      eq(n, value_of(need().oids(n.oids)))
      eq(n.oids, value_of(need().pr_oids(3, list)).oids)
    end)
  end)
end)
