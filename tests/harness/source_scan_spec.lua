-- tests/support/source_scan.lua: the static-scan toolkit of the matrix catch-all specs.
local scan = require("support.source_scan")

local function raised(fn)
  local ok, e = pcall(fn)
  truthy(not ok, "expected an error")
  return tostring(e)
end

---Positions of every line break in `s`.
local function breaks(s)
  local out, from = {}, 1
  while true do
    local p = s:find("\n", from, true)
    if not p then
      return out
    end
    out[#out + 1] = p
    from = p + 1
  end
end

describe("support.source_scan files", function()
  it("shipped_lua lists every shipped Lua file, repo-relative and sorted, and nothing else", function()
    local files = scan.shipped_lua()
    truthy(vim.tbl_contains(files, "lua/lookout/init.lua"), "lua/lookout/init.lua")
    truthy(vim.tbl_contains(files, "lua/lookout/core/placement.lua"), "a nested file: lua/lookout/core/placement.lua")
    local sorted = vim.deepcopy(files)
    table.sort(sorted)
    eq(sorted, files)
    for _, f in ipairs(files) do
      truthy(f:sub(1, 1) ~= "/" and f:match("%.lua$"), f)
      truthy(vim.tbl_contains(scan.SHIPPED_DIRS, f:match("^[^/]+")), "under a shipped dir: " .. f)
    end
  end)

  it("read answers a file's bytes, repo-relative or absolute, and names a file it cannot read", function()
    local rel = "lua/lookout/init.lua"
    local text = scan.read(rel)
    truthy(#text > 0)
    eq(text, scan.read(scan.ROOT .. "/" .. rel))
    local e = raised(function()
      scan.read("lua/lookout/no_such_file.lua")
    end)
    truthy(e:find("cannot read lua/lookout/no_such_file.lua", 1, true), e)
  end)
end)

---`n` spaces: what masking leaves of `n` bytes of a comment or a string's contents.
local function sp(n)
  return (" "):rep(n)
end

describe("support.source_scan mask", function()
  it("blanks a line comment to spaces and keeps the code and the line break", function()
    eq("local x = 1 " .. sp(#"-- a note") .. "\nreturn x", scan.mask("local x = 1 -- a note\nreturn x"))
  end)

  it("blanks a long comment of any level, its line breaks kept", function()
    eq("a " .. sp(#"--[[ one") .. "\n" .. sp(#"two ]]") .. " b", scan.mask("a --[[ one\ntwo ]] b"))
    eq("a " .. sp(#"--[==[ x ]] ") .. "\n" .. sp(#" ]==]") .. " b", scan.mask("a --[==[ x ]] \n ]==] b"))
  end)

  it("keeps ---@ annotations only when asked, never a long comment", function()
    local src = "---@param x string\nlocal f -- note\n--[[@x]]"
    eq(sp(18) .. "\nlocal f " .. sp(7) .. "\n" .. sp(8), scan.mask(src))
    eq("---@param x string\nlocal f " .. sp(7) .. "\n" .. sp(8), scan.mask(src, { annotations = true }))
  end)

  it("keeps string contents by default and blanks them with `strings`, delimiters kept", function()
    local src = [==[f("-- not a comment", 'x', [=[ long ]] ]=])]==]
    eq(src, scan.mask(src))
    eq('f("' .. sp(#"-- not a comment") .. "\", ' ', [=[" .. sp(#" long ]] ") .. "]=])", scan.mask(src, { strings = true }))
  end)

  it("reads escapes: an escaped quote stays in the string, an escaped line break continues it", function()
    local src = 'x = "a\\"b -- c" -- d\ny = "e\\\nf" -- g'
    eq('x = "a\\"b -- c" ' .. sp(4) .. '\ny = "e\\\nf" ' .. sp(4), scan.mask(src))
    eq('x = "' .. sp(#'a\\"b -- c') .. '" ' .. sp(4) .. '\ny = "' .. sp(2) .. "\n" .. sp(1) .. '" ' .. sp(4), scan.mask(src, { strings = true }))
  end)

  it("stops a quoted string left open at the line break, so the next line is code again", function()
    eq('x = "open\ny = 1 ' .. sp(4), scan.mask('x = "open\ny = 1 -- c'))
  end)

  it("masks a long string or comment left open to the end of the file, and never past it", function()
    eq("x = [[" .. sp(#" a -- b"), scan.mask("x = [[ a -- b", { strings = true }))
    eq("x = [[ a -- b", scan.mask("x = [[ a -- b"))
    eq("x " .. sp(#"--[[ a "), scan.mask("x --[[ a "))
  end)

  it("tells a minus and an index bracket from a comment and a long string", function()
    eq("a - b[c] - -d", scan.mask("a - b[c] - -d"))
    eq("t[ [[s]] ]", scan.mask("t[ [[s]] ]"))
  end)

  it("property: keeps the length and every line break of any mix of Lua's lexical forms", function()
    local pieces = { "x", " ", "\n", "-", "--", "--[[", "]]", "--[=[", "]=]", "[", "[[", "[=[", '"', "'", "\\", "@", "---@" }
    property(function(rand)
      local out = {}
      for i = 1, rand(0, 40) do
        out[i] = pieces[rand(1, #pieces)]
      end
      return { src = table.concat(out), strings = rand(1, 2) == 1, annotations = rand(1, 2) == 1 }
    end, function(c)
      local masked = scan.mask(c.src, { strings = c.strings, annotations = c.annotations })
      eq(#c.src, #masked, vim.inspect(c))
      eq(breaks(c.src), breaks(masked), vim.inspect(c))
    end)
  end)

  it("keeps the length and every line break of every shipped file", function()
    for _, rel in ipairs(scan.shipped_lua()) do
      local src = scan.read(rel)
      local masked = scan.mask(src, { strings = true })
      eq(#src, #masked, rel)
      eq(breaks(src), breaks(masked), rel)
    end
  end)
end)

describe("support.source_scan matches", function()
  it("line_of answers the 1-based line of a position", function()
    local src = "a\nbb\n\nc"
    eq(1, scan.line_of(src, 1))
    eq(2, scan.line_of(src, 3))
    eq(3, scan.line_of(src, 6))
    eq(4, scan.line_of(src, 7))
  end)

  it("find_all answers every match as 'line N: text', pattern by pattern, in source order", function()
    local code = "vim.notify(a)\nx = 1\nvim.notify(b) nvim_notify()"
    eq(
      { "line 1: vim.notify", "line 3: vim.notify", "line 3: nvim_notify" },
      scan.find_all(code, { "%f[%w_]vim%.notify", "nvim_notify" })
    )
    eq({}, scan.find_all(code, { "absent" }))
  end)

  it("find_all ends on a pattern that can match the empty string", function()
    eq(3, #scan.find_all("ab", { "x*" }))
  end)

  it("code_hits finds matches in code only, never in a comment", function()
    eq({ "line 2: vim.notify" }, scan.code_hits("-- vim.notify(x)\nvim.notify(y)", { "vim%.notify" }))
  end)

  it("require_patterns matches every call form of a require of that module, and only it", function()
    local pats = scan.require_patterns("lookout.core.notice")
    local function hits(src)
      return #scan.find_all(src, pats)
    end
    eq(1, hits('require("lookout.core.notice")'))
    eq(1, hits("require 'lookout.core.notice'"))
    eq(1, hits("require [[lookout.core.notice]]"))
    eq(1, hits('require ( "lookout.core.notice" )'))
    eq(0, hits('require("lookoutXcoreXnotice")'))
    eq(0, hits('myrequire("lookout.core.notice")'))
  end)

  it("offenders answers each hit of the scan in every file not allowed, as 'file line N: text'", function()
    local files = { "lua/lookout/init.lua", "lua/lookout/health.lua" }
    local function scan_all(src)
      return scan.find_all(src, { "^%-%-" })
    end
    local all = scan.offenders(files, nil, scan_all)
    local allowed = scan.offenders(files, { ["lua/lookout/init.lua"] = true }, scan_all)
    for _, o in ipairs(allowed) do
      truthy(vim.startswith(o, "lua/lookout/health.lua line "), o)
    end
    truthy(#all >= #allowed, "allowing a file only drops its hits")
    eq({}, scan.offenders(files, nil, function()
      return {}
    end))
  end)
end)

-- The copies this module replaces, verbatim, as oracles: on every shipped file (no string or comment
-- left open there) mask answers what each answered.
local oracle = {}

function oracle.strip_comments(src) -- notify_text, background_notice, store_writes, safe_display, object_refetch
  local out, i, n = {}, 1, #src
  while i <= n do
    local j = src:find("[-\"'%[]", i)
    if not j then
      out[#out + 1] = src:sub(i)
      break
    end
    out[#out + 1] = src:sub(i, j - 1)
    local c = src:sub(j, j)
    local long = src:match("^%[(=*)%[", c == "[" and j or j + 2)
    if c == "-" and src:sub(j + 1, j + 1) == "-" then
      local stop
      if long then
        local _, e = src:find("]" .. long .. "]", j + 4 + #long, true)
        stop = e or n
      else
        stop = (src:find("\n", j, true) or n + 1) - 1
      end
      out[#out + 1] = (src:sub(j, stop):gsub("[^\n]", " "))
      i = stop + 1
    elseif c == "[" and long then
      local _, e = src:find("]" .. long .. "]", j + 2 + #long, true)
      e = e or n
      out[#out + 1] = src:sub(j, e)
      i = e + 1
    elseif c == '"' or c == "'" then
      local k = j + 1
      while k <= n do
        local d = src:sub(k, k)
        if d == "\\" then
          k = k + 2
        elseif d == c or d == "\n" then
          break
        else
          k = k + 1
        end
      end
      out[#out + 1] = src:sub(j, k)
      i = k + 1
    else
      out[#out + 1] = c
      i = j + 1
    end
  end
  return table.concat(out)
end

local function blank(s)
  return (s:gsub("[^\n]", " "))
end

function oracle.stale_mask(src, keep) -- stale_work_spec: keep.strings KEEPS string contents
  local out, i, n = {}, 1, #src
  while i <= n do
    local j = src:find("[-\"'%[]", i)
    if not j then
      out[#out + 1] = src:sub(i)
      break
    end
    out[#out + 1] = src:sub(i, j - 1)
    i = j
    local c = src:sub(i, i)
    local long = src:match("^%[(=*)%[", c == "[" and i or i + 2)
    if c == "-" and src:sub(i + 1, i + 1) ~= "-" then
      out[#out + 1] = c
      i = i + 1
    elseif c == "-" then
      local stop
      if long then
        local _, e = src:find("]" .. long .. "]", i + 4 + #long, true)
        stop = e or n
      else
        stop = (src:find("\n", i, true) or n + 1) - 1
      end
      local text = src:sub(i, stop)
      out[#out + 1] = (keep.annotations and not long and text:match("^%-%-%-@")) and text or blank(text)
      i = stop + 1
    elseif c == "[" and long then
      local open = #long + 2
      local _, e = src:find("]" .. long .. "]", i + open, true)
      e = e or n
      local body = src:sub(i + open, e - open)
      out[#out + 1] = src:sub(i, i + open - 1) .. (keep.strings and body or blank(body)) .. src:sub(e - open + 1, e)
      i = e + 1
    elseif c == "[" then
      out[#out + 1] = c
      i = i + 1
    else
      local k = i + 1
      while k <= n do
        local d = src:sub(k, k)
        if d == "\\" then
          k = k + 2
        elseif d == c or d == "\n" then
          break
        else
          k = k + 1
        end
      end
      local body = src:sub(i + 1, k - 1)
      out[#out + 1] = c .. (keep.strings and body or blank(body)) .. src:sub(k, k)
      i = k + 1
    end
  end
  return table.concat(out)
end

describe("support.source_scan replaces the spec copies", function()
  it("mask(src) is every strip_comments copy on every shipped file", function()
    for _, rel in ipairs(scan.shipped_lua()) do
      local src = scan.read(rel)
      truthy(scan.mask(src) == oracle.strip_comments(src), rel)
    end
  end)

  it("stale_work's mask(src, keep) is mask(src, { strings = not keep.strings, annotations = keep.annotations })", function()
    for _, rel in ipairs(scan.shipped_lua()) do
      local src = scan.read(rel)
      for _, keep in ipairs({ {}, { strings = true }, { annotations = true }, { strings = true, annotations = true } }) do
        local mine = scan.mask(src, { strings = not keep.strings, annotations = keep.annotations })
        truthy(mine == oracle.stale_mask(src, keep), rel .. " " .. vim.inspect(keep))
      end
    end
  end)
end)
