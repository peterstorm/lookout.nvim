-- core/path: the parsers of every typed value that reaches argv, a URL or the store (AD-8 "Arguments",
-- "Paths"; AD-27). Pure. Each answers a Result: the parsed value, or local_failed{op = "path.<parser>"}
-- whose detail names the rejected value.
--   sha          40 or 64 hex characters, lowercased
--   repo_path    repository-relative: not absolute, no "..", ".", empty segment, NUL or control
--                character, no segment starting with "-"
--   ref_name     a git ref name under refs/lookout/
--   pr_number    a positive integer (or its decimal text) that fits GitHub's Int
--   rev_arg      full{sha} for 40 or 64 hex, else short{rev} of [A-Za-z0-9._/-] not starting with "-"
--   remote_name  [A-Za-z0-9._/-], not starting with "-" or "/", no empty or dot-led segment, no "..",
--                no segment ending with ".lock" (git's remote-name rules)
--   line_range   { first, last }, integers, 1 <= first <= last

local function path()
  return require("lookout.core.path")
end

local SHA1 = "0123456789abcdef0123456789abcdef01234567"
local SHA256 = string.rep("ab", 32)

---The parsed value, failing the test on an error.
local function value_of(r, what)
  truthy(r.ok, ("%s: expected ok, got %s"):format(what or "parse", vim.inspect(r.error)))
  return r.value
end

---The error of a rejected parse, failing the test on a success.
local function error_of(r, what)
  truthy(not r.ok, ("%s: expected an error, got %s"):format(what or "parse", vim.inspect(r.value)))
  return r.error
end

---Asserts the parser rejects every input with local_failed{op = "path.<name>"}.
local function rejects(name, inputs)
  for _, input in ipairs(inputs) do
    local e = error_of(path()[name](input), ("%s(%s)"):format(name, vim.inspect(input)))
    eq("local_failed", e.kind, vim.inspect(input))
    eq("path." .. name, e.op, vim.inspect(input))
    eq("string", type(e.detail))
  end
end

---Asserts the parser accepts every input unchanged.
local function accepts(name, inputs)
  for _, input in ipairs(inputs) do
    eq(input, value_of(path()[name](input), ("%s(%s)"):format(name, vim.inspect(input))))
  end
end

local function has_control(s)
  return s:find("[%z\1-\31\127]") ~= nil or s:find("\194[\128-\159]") ~= nil
end

local function segments(s)
  return vim.split(s, "/", { plain = true })
end

-- Hostile pieces: options, traversal, controls, ref-name metacharacters, hex, prefixes.
local PIECES = {
  "a", "Z", "0", "f", "e3", "_", "-", "--", "-rf", ".", "..", "/", "//", " ", "\0", "\n", "\t", "\27",
  "\127", "\194\133", "\194\155", "é", "~", "^", ":", "@{", "@", "*", "?", "[", "\\", ".lock",
  "refs/lookout/", "refs/heads/", "main", "--upload-pack=x", SHA1:sub(1, 20), SHA1:sub(21),
}

local function hostile(rand)
  local parts = {}
  for i = 1, rand(0, 8) do
    parts[i] = PIECES[rand(1, #PIECES)]
  end
  return table.concat(parts)
end

local HEX = "0123456789abcdefABCDEF"

local function hex(rand, n)
  local out = {}
  for i = 1, n do
    local k = rand(1, #HEX)
    out[i] = HEX:sub(k, k)
  end
  return table.concat(out)
end

---A segment of arbitrary non-NUL, non-control, non-slash bytes (UTF-8 included), not starting with
---"-" and not "." or "..".
local SAFE_BYTES = {}
for b = 32, 255 do
  if b ~= 47 and b ~= 127 and b ~= 194 then -- "/", DEL; 194 would lead a C1 sequence
    SAFE_BYTES[#SAFE_BYTES + 1] = string.char(b)
  end
end

local function safe_segment(rand)
  local s
  repeat
    local out = {}
    for i = 1, rand(1, 8) do
      out[i] = SAFE_BYTES[rand(1, #SAFE_BYTES)]
    end
    s = table.concat(out)
  until s:sub(1, 1) ~= "-" and s ~= "." and s ~= ".."
  return s
end

local function valid_repo_path(rand)
  local segs = {}
  for i = 1, rand(1, 5) do
    segs[i] = safe_segment(rand)
  end
  return table.concat(segs, "/")
end

local NAME_CHARS = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-"

local function name_segment(rand)
  local out = {}
  for i = 1, rand(1, 8) do
    local k = rand(1, #NAME_CHARS)
    out[i] = NAME_CHARS:sub(k, k)
  end
  local s = table.concat(out)
  return s:sub(1, 1) == "-" and ("x" .. s) or s
end

local function valid_ref_name(rand)
  local segs = { "refs", "lookout" }
  for _ = 1, rand(1, 4) do
    segs[#segs + 1] = name_segment(rand)
  end
  return table.concat(segs, "/")
end

describe("path.sha", function()
  it("accepts 40 and 64 hex characters", function()
    accepts("sha", { SHA1, SHA256 })
  end)

  it("lowercases uppercase hex", function()
    eq(SHA1, value_of(path().sha(SHA1:upper())))
    eq(SHA256, value_of(path().sha(SHA256:upper())))
  end)

  it("rejects other lengths, non-hex, whitespace, options and non-strings", function()
    rejects("sha", {
      "",
      SHA1:sub(2),
      SHA1 .. "0",
      SHA256:sub(2),
      SHA256 .. "0",
      SHA1:sub(2) .. "g",
      " " .. SHA1:sub(2),
      SHA1 .. "\n",
      "-" .. SHA1:sub(2),
      "HEAD",
      42,
      true,
      {},
    })
  end)

  it("golden error: local_failed naming the value", function()
    eq({ kind = "local_failed", op = "path.sha", detail = "not a full object id (40 or 64 hex characters): xyz" }, error_of(path().sha("xyz")))
    eq({ kind = "local_failed", op = "path.sha", detail = "not a full object id (40 or 64 hex characters): 7" }, error_of(path().sha(7)))
  end)

  it("property: every random 40 or 64 hex string parses to its lowercase", function()
    property(function(rand)
      return hex(rand, rand(1, 2) == 1 and 40 or 64)
    end, function(s)
      eq(s:lower(), value_of(path().sha(s)))
    end)
  end)

  it("property: an accepted string is 40 or 64 lowercase hex, and parsing it again changes nothing", function()
    property(300, function(rand)
      return rand(1, 4) == 1 and hex(rand, rand(38, 66)) or hostile(rand)
    end, function(s)
      local r = path().sha(s)
      if r.ok then
        truthy(r.value:find("^%x+$") and (#r.value == 40 or #r.value == 64), r.value)
        eq(r.value:lower(), r.value)
        eq(r.value, value_of(path().sha(r.value)))
      end
    end)
  end)
end)

describe("path.repo_path", function()
  it("accepts repository-relative paths, dotfiles, spaces and UTF-8", function()
    accepts("repo_path", {
      "a",
      "README.md",
      "lua/lookout/init.lua",
      ".github/workflows/test.yml",
      "docs/a b/c#d?e%f.md",
      "æøå.txt",
      "a-b/c-d",
      "a/.b",
      "...",
      "a/b\\c",
    })
  end)

  it("rejects absolute paths, traversal, dot and empty segments", function()
    rejects("repo_path", { "", "/", "/etc/passwd", "..", "../x", "a/../b", "a/..", ".", "./a", "a/./b", "a//b", "a/" })
  end)

  it("rejects NUL and control characters", function()
    rejects("repo_path", { "a\0b", "a\nb", "a\rb", "a\tb", "\27[31m", "a\127", "a\194\133b", "a\194\155b" })
  end)

  it("rejects a segment starting with -", function()
    rejects("repo_path", { "-rf", "--output=x", "a/-x", "a/b/--" })
  end)

  it("rejects non-strings", function()
    rejects("repo_path", { 1, true, {}, function() end })
  end)

  it("golden errors name the reason and the value", function()
    eq(
      { kind = "local_failed", op = "path.repo_path", detail = "a .. segment escapes the repository: a/../b" },
      error_of(path().repo_path("a/../b"))
    )
    eq(
      { kind = "local_failed", op = "path.repo_path", detail = "a segment starts with -: a/-x" },
      error_of(path().repo_path("a/-x"))
    )
    eq(
      { kind = "local_failed", op = "path.repo_path", detail = "absolute, not repository-relative: /etc/passwd" },
      error_of(path().repo_path("/etc/passwd"))
    )
  end)

  it("property: every generated repository path parses to itself (idempotent)", function()
    property(function(rand)
      return valid_repo_path(rand)
    end, function(p)
      local once = value_of(path().repo_path(p))
      eq(p, once)
      eq(once, value_of(path().repo_path(once)))
    end)
  end)

  it("property: an accepted path holds no control character, traversal, absolute root or option segment", function()
    property(300, function(rand)
      return hostile(rand)
    end, function(s)
      local r = path().repo_path(s)
      if r.ok then
        local p = r.value
        truthy(not has_control(p), "control character")
        truthy(p:sub(1, 1) ~= "/", "absolute")
        for _, seg in ipairs(segments(p)) do
          truthy(seg ~= "" and seg ~= "." and seg ~= "..", "segment " .. vim.inspect(seg))
          truthy(seg:sub(1, 1) ~= "-", "option-like segment " .. vim.inspect(seg))
        end
        eq(p, value_of(path().repo_path(p)))
      end
    end)
  end)
end)

describe("path.ref_name", function()
  it("accepts refs under refs/lookout/, branch names with slashes included", function()
    accepts("ref_name", {
      "refs/lookout/pr/7",
      "refs/lookout/base/7",
      "refs/lookout/reviewed/12",
      "refs/lookout/commit/" .. SHA1,
      "refs/lookout/last-look/feature/x-1.2",
      "refs/lookout/last-look/æøå",
    })
  end)

  it("rejects refs outside refs/lookout/", function()
    rejects("ref_name", { "refs/heads/main", "refs/lookout", "refs/lookout/", "refs/lookoutx/pr/1", "HEAD", "main", "/refs/lookout/pr/1" })
  end)

  it("rejects what git's ref-name rules forbid", function()
    rejects("ref_name", {
      "refs/lookout/../heads/main",
      "refs/lookout/a..b",
      "refs/lookout/x.lock",
      "refs/lookout/x.lock/y",
      "refs/lookout/x/",
      "refs/lookout/x.",
      "refs/lookout//x",
      "refs/lookout/.x",
      "refs/lookout/a/.b",
      "refs/lookout/a b",
      "refs/lookout/a~1",
      "refs/lookout/a^",
      "refs/lookout/a:b",
      "refs/lookout/a?",
      "refs/lookout/a*",
      "refs/lookout/a[b",
      "refs/lookout/a\\b",
      "refs/lookout/a@{1}",
      "refs/lookout/a\0b",
      "refs/lookout/a\nb",
      "refs/lookout/a\127",
      "refs/lookout/a\194\133",
      7,
      {},
    })
  end)

  it("golden error", function()
    eq(
      { kind = "local_failed", op = "path.ref_name", detail = "not under refs/lookout/: refs/heads/main" },
      error_of(path().ref_name("refs/heads/main"))
    )
  end)

  it("property: every generated ref under refs/lookout/ parses to itself (idempotent)", function()
    property(function(rand)
      return valid_ref_name(rand)
    end, function(ref)
      eq(ref, value_of(path().ref_name(ref)))
    end)
  end)

  it("property: an accepted ref is under refs/lookout/, holds no .., space or control, and re-parses to itself", function()
    property(300, function(rand)
      return (rand(1, 2) == 1 and "refs/lookout/" or "") .. hostile(rand)
    end, function(s)
      local r = path().ref_name(s)
      if r.ok then
        local ref = r.value
        truthy(vim.startswith(ref, "refs/lookout/") and #ref > #"refs/lookout/", ref)
        truthy(not ref:find("..", 1, true), "..")
        truthy(not ref:find("[ ~^:?*%[\\]"), "metacharacter")
        truthy(not has_control(ref), "control")
        eq(ref, value_of(path().ref_name(ref)))
      end
    end)
  end)
end)

describe("path.pr_number", function()
  it("accepts positive integers and their decimal text", function()
    eq(1, value_of(path().pr_number(1)))
    eq(42, value_of(path().pr_number(42)))
    eq(42, value_of(path().pr_number("42")))
    eq(2147483647, value_of(path().pr_number(2147483647)))
  end)

  it("rejects zero, negatives, fractions, leading zeros, overflow, junk and non-numbers", function()
    rejects("pr_number", { 0, -1, 1.5, 0 / 0, math.huge, 2147483648, "0", "042", "-1", "4a", "", " 4", "4 ", "1e3", "0x10", true, {} })
  end)

  it("golden error", function()
    eq(
      { kind = "local_failed", op = "path.pr_number", detail = "not a pull request number: 4a" },
      error_of(path().pr_number("4a"))
    )
  end)

  it("property: n and its decimal text both parse to n", function()
    property(function(rand)
      return rand(1, 2147483647)
    end, function(n)
      eq(n, value_of(path().pr_number(n)))
      eq(n, value_of(path().pr_number(tostring(n))))
      eq(n, value_of(path().pr_number(value_of(path().pr_number(n)))))
    end)
  end)
end)

describe("path.rev_arg", function()
  it("40 or 64 hex is full{sha}, lowercased", function()
    eq({ kind = "full", sha = SHA1 }, value_of(path().rev_arg(SHA1)))
    eq({ kind = "full", sha = SHA256 }, value_of(path().rev_arg(SHA256)))
    eq({ kind = "full", sha = SHA1 }, value_of(path().rev_arg(SHA1:upper())))
  end)

  it("other hex and ref names are short{rev}", function()
    for _, rev in ipairs({ "abc123", SHA1:sub(2), SHA1 .. "0", "main", "feature/x", "v1.2.3", "HEAD", "release_2026-12" }) do
      eq({ kind = "short", rev = rev }, value_of(path().rev_arg(rev)), rev)
    end
  end)

  it("rejects options, ranges, revision operators, spaces, controls and non-strings", function()
    rejects("rev_arg", {
      "",
      "-x",
      "--upload-pack=x",
      "--output=/tmp/x",
      "a..b",
      "a...b",
      "main~1",
      "HEAD^",
      "@{-1}",
      "@",
      "a b",
      "a:b",
      "a\nb",
      "a\0b",
      "é",
      1,
      {},
    })
  end)

  it("golden error", function()
    eq(
      { kind = "local_failed", op = "path.rev_arg", detail = "a revision starts with -: --upload-pack=x" },
      error_of(path().rev_arg("--upload-pack=x"))
    )
  end)

  it("property: an accepted revision never starts with - and re-parses to itself", function()
    property(300, function(rand)
      return rand(1, 4) == 1 and hex(rand, rand(38, 66)) or hostile(rand)
    end, function(s)
      local r = path().rev_arg(s)
      if r.ok then
        local text = r.value.kind == "full" and r.value.sha or r.value.rev
        truthy(r.value.kind == "full" or r.value.kind == "short", r.value.kind)
        truthy(text:sub(1, 1) ~= "-", text)
        truthy(text:find("^[A-Za-z0-9._/-]+$"), text)
        eq(r.value, value_of(path().rev_arg(text)))
      end
    end)
  end)
end)

describe("path.remote_name", function()
  it("accepts remote names", function()
    accepts("remote_name", { "origin", "upstream", "my.fork", "team/fork", "a_b-c", "o1" })
  end)

  it("rejects options, paths, characters outside [A-Za-z0-9._/-], controls and non-strings", function()
    rejects("remote_name", {
      "",
      "-origin",
      "--upload-pack=x",
      "/tmp/evil",
      "team/",
      "a//b",
      ".",
      "..",
      "../x",
      "a/.b",
      "a b",
      "a:b",
      "git@github.com:o/r",
      "https://github.com/o/r",
      "orígin",
      "a\nb",
      "a\0",
      "a\27",
      2,
      {},
    })
  end)

  it("rejects what git's remote-name rules forbid: .. and a segment ending with .lock", function()
    -- `git remote add <name> <url>` answers "not a valid remote name" for each of these.
    rejects("remote_name", { "a..b", "x..", "x.lock", "team/x.lock", "team/x.lock/y" })
    accepts("remote_name", { "a.b", "x.", "lock", "x.locked", "x.lock_" })
  end)

  it("golden error", function()
    eq(
      { kind = "local_failed", op = "path.remote_name", detail = "a remote name starts with -: -origin" },
      error_of(path().remote_name("-origin"))
    )
  end)

  it("property: an accepted name is [A-Za-z0-9._/-] without a leading - or /, and re-parses to itself", function()
    property(300, function(rand)
      return hostile(rand)
    end, function(s)
      local r = path().remote_name(s)
      if r.ok then
        local name = r.value
        truthy(name:find("^[A-Za-z0-9._/-]+$"), name)
        truthy(not name:find("^[-/]"), name)
        truthy(not name:find("..", 1, true), "holds .. " .. name)
        for _, seg in ipairs(segments(name)) do
          truthy(not vim.endswith(seg, ".lock"), "segment ends with .lock: " .. name)
        end
        eq(name, value_of(path().remote_name(name)))
      end
    end)
  end)
end)

describe("path.line_range", function()
  it("accepts 1 <= first <= last", function()
    eq({ first = 1, last = 1 }, value_of(path().line_range({ first = 1, last = 1 })))
    eq({ first = 3, last = 7 }, value_of(path().line_range({ first = 3, last = 7 })))
  end)

  it("copies, so the caller's table cannot change the range", function()
    local input = { first = 2, last = 4 }
    local range = value_of(path().line_range(input))
    input.first = 9
    eq({ first = 2, last = 4 }, range)
  end)

  it("rejects empty, reversed, zero, negative, fractional, missing and non-table ranges", function()
    rejects("line_range", {
      { first = 5, last = 4 },
      { first = 0, last = 1 },
      { first = -1, last = 1 },
      { first = 1.5, last = 2 },
      { first = 1, last = 2.5 },
      { first = 1 },
      { last = 1 },
      { first = "1", last = "2" },
      {},
      "1-2",
      3,
    })
  end)

  it("property: every accepted range has 1 <= first <= last and re-parses to itself", function()
    property(function(rand)
      return { first = rand(-3, 20), last = rand(-3, 20) }
    end, function(input)
      local r = path().line_range(input)
      eq(input.first >= 1 and input.first <= input.last, r.ok, vim.inspect(input))
      if r.ok then
        eq(input, r.value)
        eq(r.value, value_of(path().line_range(r.value)))
      end
    end)
  end)
end)

describe("argv safety", function()
  it("property: no value parsed from hostile input starts with - (so none reads as an option in argv)", function()
    property(500, function(rand)
      local s = hostile(rand)
      return rand(1, 3) == 1 and ("-" .. s) or s
    end, function(s)
      local p = path()
      for _, name in ipairs({ "sha", "repo_path", "ref_name", "remote_name" }) do
        local r = p[name](s)
        if r.ok then
          truthy(r.value:sub(1, 1) ~= "-", ("%s accepted %s"):format(name, vim.inspect(r.value)))
        end
      end
      local rev = p.rev_arg(s)
      if rev.ok then
        local text = rev.value.sha or rev.value.rev
        truthy(text:sub(1, 1) ~= "-", "rev_arg accepted " .. vim.inspect(text))
      end
    end)
  end)
end)
