-- core/urls: GitHub browser URLs from parsed parts (AD-8 "Browser links"). Pure.

local GH = { host = "github.com", owner = "octo", name = "lookout" }
local GHE = { host = "github.example.com", owner = "platform-team", name = "svc.api" }
local SHA = "0123456789abcdef0123456789abcdef01234567"
local SHA256 = string.rep("ab", 32)

local function urls()
  return require("lookout.core.urls")
end

---Percent-decoding, written independently of the module under test.
local function decode(s)
  return (s:gsub("%%(%x%x)", function(h)
    return string.char(tonumber(h, 16))
  end))
end

local ALNUM = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"

local function pick(rand, chars)
  local i = rand(1, #chars)
  return chars:sub(i, i)
end

local function word(rand, chars, min, max)
  local out = {}
  for _ = 1, rand(min, max) do
    out[#out + 1] = pick(rand, chars)
  end
  return table.concat(out)
end

---A path segment of arbitrary non-NUL, non-slash bytes (spaces, '#', '?', '%', UTF-8, controls).
local function segment(rand)
  local out = {}
  for _ = 1, rand(1, 8) do
    local b
    repeat
      b = rand(1, 255)
    until b ~= 47 -- "/"
    out[#out + 1] = string.char(b)
  end
  return table.concat(out)
end

local function repo_path(rand)
  local segs = {}
  for i = 1, rand(1, 4) do
    segs[i] = segment(rand)
  end
  return table.concat(segs, "/")
end

describe("urls builders", function()
  it("pr golden on github.com", function()
    eq("https://github.com/octo/lookout/pull/42", urls().pr(GH, 42))
  end)

  it("commit golden on github.com, SHA-1 and SHA-256", function()
    eq("https://github.com/octo/lookout/commit/" .. SHA, urls().commit(GH, SHA))
    eq("https://github.com/octo/lookout/commit/" .. SHA256, urls().commit(GH, SHA256))
  end)

  it("blob golden without a line", function()
    eq("https://github.com/octo/lookout/blob/" .. SHA .. "/lua/lookout/init.lua", urls().blob(GH, SHA, "lua/lookout/init.lua"))
  end)

  it("blob golden at a line", function()
    eq("https://github.com/octo/lookout/blob/" .. SHA .. "/README.md#L17", urls().blob(GH, SHA, "README.md", 17))
  end)

  it("blob percent-encodes path bytes that would change the URL's meaning", function()
    eq(
      "https://github.com/octo/lookout/blob/" .. SHA .. "/docs/a%20b/c%23d%3Fe%25f.md#L3",
      urls().blob(GH, SHA, "docs/a b/c#d?e%f.md", 3)
    )
    eq("https://github.com/octo/lookout/blob/" .. SHA .. "/%C3%A6%C3%B8%C3%A5.txt", urls().blob(GH, SHA, "æøå.txt"))
  end)

  it("compare golden, a branch with slashes kept as path separators", function()
    eq("https://github.com/octo/lookout/compare/main...feature/overlay", urls().compare(GH, "main", "feature/overlay"))
  end)

  it("compare percent-encodes branch bytes that would change the URL's meaning", function()
    eq("https://github.com/octo/lookout/compare/release%231...fix%3Fx%20y", urls().compare(GH, "release#1", "fix?x y"))
  end)

  it("every builder uses a GitHub Enterprise host", function()
    local base = "https://github.example.com/platform-team/svc.api"
    eq(base .. "/pull/7", urls().pr(GHE, 7))
    eq(base .. "/commit/" .. SHA, urls().commit(GHE, SHA))
    eq(base .. "/blob/" .. SHA .. "/src/main.go#L1", urls().blob(GHE, SHA, "src/main.go", 1))
    eq(base .. "/compare/develop...topic", urls().compare(GHE, "develop", "topic"))
  end)

  it("blob's encoded path decodes back to the path and holds only URL path characters", function()
    property(function(rand)
      return repo_path(rand)
    end, function(path)
      local url = urls().blob(GH, SHA, path)
      local prefix = "https://github.com/octo/lookout/blob/" .. SHA .. "/"
      truthy(url:sub(1, #prefix) == prefix, "prefix kept: " .. url)
      local encoded = url:sub(#prefix + 1)
      truthy(not encoded:find("[^%w%-._~/%%]"), "only unreserved, '/' and escapes: " .. encoded)
      eq(path, decode(encoded))
    end)
  end)

  it("compare's encoded branches decode back to base and branch", function()
    ---A git ref name: no "..", no component starting or ending with "." (git check-ref-format), but
    ---'#', '%' and '@' are legal and must not change the URL's meaning.
    local function ref(rand)
      local parts = {}
      for i = 1, rand(1, 4) do
        parts[#parts + 1] = word(rand, ALNUM .. "-_#%@", 1, 6)
        if i > 1 then
          parts[#parts - 1] = parts[#parts - 1] .. (rand(1, 2) == 1 and "/" or ".")
        end
      end
      return table.concat(parts)
    end
    property(function(rand)
      return { base = ref(rand), branch = ref(rand) }
    end, function(c)
      local url = urls().compare(GH, c.base, c.branch)
      local prefix = "https://github.com/octo/lookout/compare/"
      truthy(url:sub(1, #prefix) == prefix, "prefix kept: " .. url)
      local rest = url:sub(#prefix + 1)
      truthy(not rest:find("[^%w%-._~/%%]"), "only unreserved, '/' and escapes: " .. rest)
      -- a ref holds no ".." and ends in no ".", so the first "..." is the separator
      local left, right = rest:match("^(.-)%.%.%.(.*)$")
      truthy(left, "a '...' separator: " .. url)
      eq(c.base, decode(left))
      eq(c.branch, decode(right))
    end)
  end)
end)

describe("urls.thread", function()
  it("accepts a github.com review-thread URL and rebuilds it from its parts", function()
    eq(
      "https://github.com/octo/lookout/pull/42#discussion_r1234567",
      urls().thread(GH, "https://github.com/octo/lookout/pull/42#discussion_r1234567")
    )
    eq(
      "https://github.com/octo/lookout/pull/42#pullrequestreview-99",
      urls().thread(GH, "https://github.com/octo/lookout/pull/42#pullrequestreview-99")
    )
  end)

  it("accepts a thread URL on the session's GitHub Enterprise host", function()
    eq(
      "https://github.example.com/platform-team/svc.api/pull/3#discussion_r8",
      urls().thread(GHE, "https://github.example.com/platform-team/svc.api/pull/3#discussion_r8")
    )
  end)

  it("matches the host case-insensitively and answers with the session's host", function()
    eq("https://github.com/octo/lookout/pull/1#discussion_r1", urls().thread(GH, "https://GitHub.COM/octo/lookout/pull/1#discussion_r1"))
  end)

  it("refuses a foreign thread host", function()
    eq(nil, urls().thread(GHE, "https://github.com/octo/lookout/pull/42#discussion_r1"))
    eq(nil, urls().thread(GH, "https://github.example.com/octo/lookout/pull/42#discussion_r1"))
    eq(nil, urls().thread(GH, "https://evil.example/octo/lookout/pull/42#discussion_r1"))
  end)

  it("refuses host look-alikes: suffixes, prefixes, userinfo, ports", function()
    for _, raw in ipairs({
      "https://github.com.evil.example/octo/lookout/pull/1#discussion_r1",
      "https://evilgithub.com/octo/lookout/pull/1#discussion_r1",
      "https://github.com@evil.example/octo/lookout/pull/1#discussion_r1",
      "https://user@github.com/octo/lookout/pull/1#discussion_r1",
      "https://github.com:443/octo/lookout/pull/1#discussion_r1",
      "https://github.com:8443/octo/lookout/pull/1#discussion_r1",
    }) do
      eq(nil, urls().thread(GH, raw), raw)
    end
  end)

  it("refuses other schemes and scheme-relative URLs", function()
    for _, raw in ipairs({
      "http://github.com/octo/lookout/pull/1#discussion_r1",
      "//github.com/octo/lookout/pull/1#discussion_r1",
      "javascript:alert(1)//github.com/octo/lookout/pull/1#discussion_r1",
      "file:///github.com/octo/lookout/pull/1#discussion_r1",
      "github.com/octo/lookout/pull/1#discussion_r1",
    }) do
      eq(nil, urls().thread(GH, raw), raw)
    end
  end)

  it("refuses anything but /<owner>/<name>/pull/<n>#<fragment>", function()
    for _, raw in ipairs({
      "https://github.com/octo/lookout/pull/1",
      "https://github.com/octo/lookout/pull/1#",
      "https://github.com/octo/lookout/pull/1/files#discussion_r1",
      "https://github.com/octo/lookout/pull/1/#discussion_r1",
      "https://github.com/octo/lookout/pull/1?x=1#discussion_r1",
      "https://github.com/octo/lookout/issues/1#issuecomment-1",
      "https://github.com/octo/lookout/pull/0#discussion_r1",
      "https://github.com/octo/lookout/pull/007#discussion_r1",
      "https://github.com/octo/lookout/pull/-1#discussion_r1",
      "https://github.com/octo/lookout/pull/1a#discussion_r1",
      "https://github.com/octo/pull/1#discussion_r1",
      "https://github.com/a/b/c/pull/1#discussion_r1",
      "https://github.com/../lookout/pull/1#discussion_r1",
      "https://github.com/octo/./pull/1#discussion_r1",
      "https://github.com/octo/look%20out/pull/1#discussion_r1",
      "https://github.com/octo/lookout/pull/1#discussion r1",
      "https://github.com/octo/lookout/pull/1#a\"onmouseover=x",
      "https://github.com/octo/lookout/pull/1#a#b",
      "https://github.com/octo/lookout/pull/1#discussion_r1\n",
      " https://github.com/octo/lookout/pull/1#discussion_r1",
      "https://github.com/octo/lookout/pull/1#discussion_r1 ",
      "",
    }) do
      eq(nil, urls().thread(GH, raw), vim.inspect(raw))
    end
  end)

  it("answers nil for a raw value that is not a string", function()
    eq(nil, urls().thread(GH, nil))
    eq(nil, urls().thread(GH, 42))
    eq(nil, urls().thread(GH, vim.NIL))
  end)

  it("accepts any well-formed thread URL on the session host, unchanged", function()
    property(function(rand)
      local owner = word(rand, ALNUM .. "-", 1, 12)
      local name = word(rand, ALNUM .. "-_.", 1, 12)
      if name == "." or name == ".." then
        name = name .. "x"
      end
      local n = rand(1, 999999)
      local fragment = word(rand, ALNUM .. "_-", 1, 24)
      return ("https://github.com/%s/%s/pull/%d#%s"):format(owner, name, n, fragment)
    end, function(raw)
      eq(raw, urls().thread(GH, raw))
    end)
  end)

  it("refuses the same URLs on any other host", function()
    property(function(rand)
      local host
      repeat
        host = word(rand, "abcdefghijklmnopqrstuvwxyz0123456789-.", 1, 20)
      until host:lower() ~= GH.host
      return ("https://%s/octo/lookout/pull/%d#discussion_r%d"):format(host, rand(1, 9999), rand(1, 9999))
    end, function(raw)
      eq(nil, urls().thread(GH, raw))
    end)
  end)
end)
