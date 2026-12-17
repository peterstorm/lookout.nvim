-- core/generated: which files the review panel collapses as generated (FR-032). Pure: the output of
-- `git check-attr -z linguist-generated` and the configured lockfile names in, a mark table and a
-- boolean out.

local NUL = "\0"

---Renders `git check-attr -z <attr> -- <paths>` output: one NUL-terminated path, attribute, info
---triple per path, exactly as git 2.40+ prints it.
---@param records { [1]: string, [2]: string }[] path, info
---@param attr string?
local function check_attr_output(records, attr)
  local out = {}
  for _, r in ipairs(records) do
    out[#out + 1] = r[1] .. NUL .. (attr or "linguist-generated") .. NUL .. r[2] .. NUL
  end
  return table.concat(out)
end

local function parsed(stdout)
  local r = require("lookout.core.generated").parse_check_attr(stdout)
  eq(true, r.ok, "parse_check_attr answered " .. vim.inspect(r))
  return r.value
end

local function refused(stdout)
  local r = require("lookout.core.generated").parse_check_attr(stdout)
  eq(false, r.ok, "parse_check_attr should refuse " .. vim.inspect(stdout))
  eq("local_failed", r.error.kind)
  eq("check_attr", r.error.op)
  truthy(type(r.error.detail) == "string" and r.error.detail ~= "", "the refusal names what was wrong")
  return r.error
end

describe("generated.parse_check_attr", function()
  it("reads the bytes git 2.56 printed for set, unset, true, false and unspecified", function()
    -- `git check-attr -z --source HEAD linguist-generated -- gen/a.js yarn.lock a.pb.go x.txt "sp ace:x"`
    -- over `gen/* linguist-generated`, `yarn.lock -linguist-generated`, `*.pb.go linguist-generated=true`,
    -- `x.txt linguist-generated=false`.
    local stdout = "gen/a.js\0linguist-generated\0set\0"
      .. "yarn.lock\0linguist-generated\0unset\0"
      .. "a.pb.go\0linguist-generated\0true\0"
      .. "x.txt\0linguist-generated\0false\0"
      .. "sp ace:x\0linguist-generated\0unspecified\0"
    eq({
      ["gen/a.js"] = "generated",
      ["yarn.lock"] = "not_generated",
      ["a.pb.go"] = "generated",
      ["x.txt"] = "not_generated",
    }, parsed(stdout))
  end)

  it("answers an empty table for empty output", function()
    eq({}, parsed(""))
  end)

  it("treats any value other than false as generated, as GitHub does", function()
    eq(
      { a = "generated", b = "generated", c = "not_generated" },
      parsed(check_attr_output({ { "a", "yes" }, { "b", "1" }, { "c", "false" } }))
    )
  end)

  it("keeps paths with spaces, colons, quotes and newlines whole", function()
    local odd = 'dir with space/a: b "q"\nnext.lock'
    eq({ [odd] = "generated" }, parsed(check_attr_output({ { odd, "set" } })))
  end)

  it("refuses output cut off inside a record", function()
    refused("a.js\0linguist-generated\0set")
    refused("a.js\0linguist-generated\0")
    refused("a.js\0")
    refused("a.js")
  end)

  it("refuses a record for another attribute", function()
    local e = refused(check_attr_output({ { "a.js", "set" } }, "diff"))
    truthy(e.detail:find("diff", 1, true), "the refusal names the attribute: " .. e.detail)
  end)

  it("refuses a record with an empty path", function()
    refused(check_attr_output({ { "", "set" } }))
  end)

  it("names the attribute it reads, for the argv that asks git for it", function()
    eq("linguist-generated", require("lookout.core.generated").ATTRIBUTE)
  end)
end)

describe("generated.default_lockfiles", function()
  it("lists the well-known lockfiles", function()
    local names = require("lookout.core.generated").default_lockfiles()
    for _, want in ipairs({
      "package-lock.json",
      "yarn.lock",
      "pnpm-lock.yaml",
      "bun.lockb",
      "Cargo.lock",
      "Gemfile.lock",
      "poetry.lock",
      "composer.lock",
      "go.sum",
      "flake.lock",
      "lazy-lock.json",
    }) do
      truthy(vim.tbl_contains(names, want), "missing default lockfile " .. want)
    end
  end)

  it("answers a fresh list each call, so a caller's change never leaks", function()
    local generated = require("lookout.core.generated")
    local first = generated.default_lockfiles()
    first[1] = "mutated"
    table.insert(first, "extra")
    eq(false, vim.tbl_contains(generated.default_lockfiles(), "mutated"))
    eq(false, vim.tbl_contains(generated.default_lockfiles(), "extra"))
  end)

  it("names files only, never a directory, and each once", function()
    local seen = {}
    for _, name in ipairs(require("lookout.core.generated").default_lockfiles()) do
      eq(nil, name:find("/", 1, true), name)
      eq(nil, seen[name], "listed twice: " .. name)
      seen[name] = true
    end
  end)
end)

describe("generated.is_generated", function()
  local LOCKFILES = { "yarn.lock", "Cargo.lock" }

  it("a file the repository marks generated is generated", function()
    local generated = require("lookout.core.generated")
    eq(true, generated.is_generated("src/schema.pb.go", { ["src/schema.pb.go"] = "generated" }, LOCKFILES))
  end)

  it("a lockfile with no mark is generated, at the root and in a subdirectory", function()
    local generated = require("lookout.core.generated")
    eq(true, generated.is_generated("yarn.lock", {}, LOCKFILES))
    eq(true, generated.is_generated("crates/core/Cargo.lock", {}, LOCKFILES))
  end)

  it("a repository mark of not generated overrides the lockfile default", function()
    local generated = require("lookout.core.generated")
    eq(false, generated.is_generated("yarn.lock", { ["yarn.lock"] = "not_generated" }, LOCKFILES))
  end)

  it("an ordinary file with no mark is not generated", function()
    local generated = require("lookout.core.generated")
    eq(false, generated.is_generated("src/main.rs", {}, LOCKFILES))
  end)

  it("matches lockfile names whole and case-sensitively", function()
    local generated = require("lookout.core.generated")
    for _, path in ipairs({ "yarn.lock.bak", "myyarn.lock", "YARN.LOCK", "yarn.lock/readme.md", "docs/cargo.lock" }) do
      eq(false, generated.is_generated(path, {}, LOCKFILES), path)
    end
  end)

  it("uses the configured lockfiles in place of the defaults", function()
    local generated = require("lookout.core.generated")
    eq(false, generated.is_generated("yarn.lock", {}, { "deps.lock" }))
    eq(true, generated.is_generated("vendor/deps.lock", {}, { "deps.lock" }))
    eq(false, generated.is_generated("yarn.lock", {}, {}))
  end)

  it("without check-attr (git below 2.40) the lockfile defaults alone decide", function()
    local generated = require("lookout.core.generated")
    local lockfiles = generated.default_lockfiles()
    eq(true, generated.is_generated("package-lock.json", {}, lockfiles))
    eq(true, generated.is_generated("web/pnpm-lock.yaml", {}, lockfiles))
    eq(false, generated.is_generated("web/index.ts", {}, lockfiles))
  end)

  it("classifies a parsed check-attr answer end to end", function()
    local generated = require("lookout.core.generated")
    local marks = parsed(check_attr_output({
      { "api/gen.go", "set" },
      { "Cargo.lock", "unspecified" },
      { "yarn.lock", "unset" },
      { "src/lib.rs", "unspecified" },
    }))
    local got = {}
    for _, p in ipairs({ "api/gen.go", "Cargo.lock", "yarn.lock", "src/lib.rs" }) do
      got[p] = generated.is_generated(p, marks, LOCKFILES)
    end
    eq({ ["api/gen.go"] = true, ["Cargo.lock"] = true, ["yarn.lock"] = false, ["src/lib.rs"] = false }, got)
  end)
end)

-- Properties ----------------------------------------------------------------------------------------

local ALPHABET = "abcXYZ019._- :\"'\\\n\t"

---A path git could print: 1 to 3 non-empty segments over an alphabet with the awkward characters.
local function gen_path(rand)
  local segments = {}
  for s = 1, rand(1, 3) do
    local chars = {}
    for c = 1, rand(1, 8) do
      local i = rand(1, #ALPHABET)
      chars[c] = ALPHABET:sub(i, i)
    end
    segments[s] = table.concat(chars)
  end
  return table.concat(segments, "/")
end

local INFOS = { "set", "unset", "unspecified", "true", "false", "yes", "vendored" }
local WANT = {
  set = "generated",
  unset = "not_generated",
  ["true"] = "generated",
  ["false"] = "not_generated",
  yes = "generated",
  vendored = "generated",
}

describe("generated properties", function()
  it("parsing git's output recovers every specified mark and nothing else", function()
    property(function(rand)
      local records, want = {}, {}
      for i = 1, rand(0, 12) do
        local path = gen_path(rand) .. "#" .. i -- distinct paths
        local info = INFOS[rand(1, #INFOS)]
        records[#records + 1] = { path, info }
        want[path] = WANT[info]
      end
      return { stdout = check_attr_output(records), want = want }
    end, function(case)
      eq(case.want, parsed(case.stdout))
    end)
  end)

  it("parsing never raises: any bytes answer a Result", function()
    local bytes = { "\0", "\0", "a", "/", "linguist-generated", "set", "unset", "x", "\n" }
    property(function(rand)
      local parts = {}
      for i = 1, rand(0, 20) do
        parts[i] = bytes[rand(1, #bytes)]
      end
      return table.concat(parts)
    end, function(stdout)
      local ok, r = pcall(require("lookout.core.generated").parse_check_attr, stdout)
      truthy(ok, "raised: " .. tostring(r))
      truthy(r.ok == true or (r.ok == false and r.error.kind == "local_failed"), vim.inspect(r))
    end)
  end)

  it("a repository mark decides whatever the lockfile list holds", function()
    local generated = require("lookout.core.generated")
    property(function(rand)
      local path = gen_path(rand)
      local lockfiles = rand(0, 1) == 1 and { path:match("[^/]*$") } or {}
      return { path = path, mark = rand(0, 1) == 1 and "generated" or "not_generated", lockfiles = lockfiles }
    end, function(c)
      eq(c.mark == "generated", generated.is_generated(c.path, { [c.path] = c.mark }, c.lockfiles))
    end)
  end)

  it("an unmarked file's verdict does not depend on its directory", function()
    local generated = require("lookout.core.generated")
    local lockfiles = generated.default_lockfiles()
    property(function(rand)
      local name = rand(0, 1) == 1 and lockfiles[rand(1, #lockfiles)] or gen_path(rand):match("[^/]*$")
      return { name = name, dir = gen_path(rand) }
    end, function(c)
      eq(
        generated.is_generated(c.name, {}, lockfiles),
        generated.is_generated(c.dir .. "/" .. c.name, {}, lockfiles),
        c.name .. " under " .. c.dir
      )
    end)
  end)

  it("a mark for another path never changes a file's verdict", function()
    local generated = require("lookout.core.generated")
    local lockfiles = generated.default_lockfiles()
    property(function(rand)
      local path = rand(0, 1) == 1 and lockfiles[rand(1, #lockfiles)] or gen_path(rand)
      return { path = path, other = path .. "x", mark = rand(0, 1) == 1 and "generated" or "not_generated" }
    end, function(c)
      eq(
        generated.is_generated(c.path, {}, lockfiles),
        generated.is_generated(c.path, { [c.other] = c.mark }, lockfiles)
      )
    end)
  end)
end)
