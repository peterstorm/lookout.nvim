-- INV-1: the functional core performs no I/O. Loom's linter does not read Lua (AD-9), so this spec
-- scans every lua/lookout/core/**/*.lua for the references INV-1 forbids.
--
-- The scan reads tokens, not raw text: comments and string contents never trip it (a comment may say
-- "INV-1 rules out vim.fn.sha256"), while every way of reaching the forbidden surface does:
--   * vim.<field> for any field outside VIM_PURE, the allowlist of pure helpers below. The scan fails
--     closed: an I/O-capable field (vim.api, vim.fn, vim.uv, vim.fs, vim.call, vim.loader, ...) and a
--     field Neovim adds later are both flagged until someone reads it and lists it as pure;
--   * vim as a bare value (an alias or vim[...] would hide every field after it);
--   * io and os, whole (os.time, os.date, os.getenv, os.execute, io.open, ...);
--   * math.random / math.randomseed (randomness arrives as a parameter);
--   * globals that load code or reach the environment (_G, getfenv, setfenv, loadstring, loadfile,
--     dofile, print);
--   * require of ffi, of a lookout module outside lookout.core, or of a computed name.

---The vim fields the core may use: pure functions of their arguments and constant values, reaching no
---editor state, event loop, process, file, environment or screen. vim.fs is absent as a whole: its
---normalize and joinpath are pure, but dir, find, root and parents read the disk and the cwd.
local VIM_PURE = {}
for _, f in ipairs({
  -- tables and lists
  "tbl_map", "tbl_filter", "tbl_extend", "tbl_deep_extend", "tbl_keys", "tbl_values", "tbl_contains",
  "tbl_isempty", "tbl_count", "tbl_get", "list_extend", "list_slice", "list_contains", "islist",
  "isarray", "deep_equal", "deepcopy", "spairs", "iter", "empty_dict", "NIL",
  -- strings
  "split", "gsplit", "startswith", "endswith", "trim", "pesc", "inspect",
  -- encodings and text algorithms
  "json", "base64", "text", "diff",
}) do
  VIM_PURE[f] = true
end

local GLOBAL_FORBIDDEN = {
  _G = true,
  getfenv = true,
  setfenv = true,
  loadstring = true,
  loadfile = true,
  dofile = true,
  print = true,
}

---@class purity.Token
---@field type "name" | "string" | "op"
---@field value string
---@field line integer

---Lua source → tokens, comments dropped. Numbers come out as names; that is harmless here.
---@param src string
---@return purity.Token[]
local function tokenize(src)
  local tokens, i, line, n = {}, 1, 1, #src
  local function push(type, value, at_line)
    tokens[#tokens + 1] = { type = type, value = value, line = at_line }
  end
  ---The long bracket opening at i (`[`, `=`*, `[`): its level, or nil.
  local function long_open(at)
    local eqs = src:match("^%[(=*)%[", at)
    return eqs and #eqs or nil
  end
  ---Skip a long bracket of `level` whose opener ends just before `from`; returns its content.
  local function long_body(from, level)
    local close = "]" .. ("="):rep(level) .. "]"
    local stop = src:find(close, from, true)
    local body = src:sub(from, (stop or n + 1) - 1)
    local _, newlines = body:gsub("\n", "")
    line = line + newlines
    i = stop and stop + #close or n + 1
    return body
  end
  while i <= n do
    local c = src:sub(i, i)
    local bracket = c == "[" and long_open(i) -- a long string's level, when one opens here
    if c == "\n" then
      line = line + 1
      i = i + 1
    elseif c:match("%s") then
      i = i + 1
    elseif src:sub(i, i + 1) == "--" then
      local level = long_open(i + 2)
      if level then
        long_body(i + 2 + level + 2, level)
      else
        local eol = src:find("\n", i, true)
        i = eol or n + 1
      end
    elseif bracket then
      local at_line = line
      push("string", long_body(i + bracket + 2, bracket), at_line)
    elseif c == '"' or c == "'" then
      local j, parts, at_line = i + 1, {}, line
      while j <= n do
        local d = src:sub(j, j)
        if d == "\\" then
          local e = src:sub(j + 1, j + 1)
          if e == "\n" then
            line = line + 1
          end
          parts[#parts + 1] = d .. e
          j = j + 2
        elseif d == c then
          break
        else
          if d == "\n" then
            line = line + 1
          end
          parts[#parts + 1] = d
          j = j + 1
        end
      end
      push("string", table.concat(parts), at_line)
      i = j + 1
    elseif c:match("[%w_]") then
      local word = src:match("^[%w_]+", i)
      push("name", word, line)
      i = i + #word
    elseif src:sub(i, i + 2) == "..." then
      push("op", "...", line)
      i = i + 3
    elseif src:sub(i, i + 1) == ".." then
      push("op", "..", line)
      i = i + 2
    else
      push("op", c, line)
      i = i + 1
    end
  end
  return tokens
end

---The INV-1 violations in one Lua source, as "line N: what".
---@param src string
---@return string[]
local function violations(src)
  local tokens, found = tokenize(src), {}
  local function report(tok, what)
    found[#found + 1] = ("line %d: %s"):format(tok.line, what)
  end
  local function is(tok, type, value)
    return tok ~= nil and tok.type == type and (value == nil or tok.value == value)
  end
  for k, tok in ipairs(tokens) do
    local prev, nxt, field = tokens[k - 1], tokens[k + 1], tokens[k + 2]
    local free = tok.type == "name" and not (is(prev, "op", ".") or is(prev, "op", ":"))
    local dotted = is(nxt, "op", ".") and is(field, "name")
    if free and tok.value == "vim" then
      if not dotted then
        report(tok, "vim used as a value (an alias hides the fields reached through it)")
      elseif not VIM_PURE[field.value] then
        report(tok, "vim." .. field.value)
      end
    elseif free and (tok.value == "io" or tok.value == "os") then
      report(tok, dotted and (tok.value .. "." .. field.value) or tok.value)
    elseif free and tok.value == "math" and dotted and (field.value == "random" or field.value == "randomseed") then
      report(tok, "math." .. field.value)
    elseif free and GLOBAL_FORBIDDEN[tok.value] then
      report(tok, tok.value)
    elseif free and tok.value == "require" then
      local arg = is(nxt, "op", "(") and tokens[k + 2] or nxt
      local closed = not is(nxt, "op", "(") or is(tokens[k + 3], "op", ")")
      if not is(arg, "string") or not closed then
        report(tok, "require of a computed module name")
      elseif arg.value == "ffi" then
        report(tok, 'require("ffi")')
      elseif vim.startswith(arg.value, "lookout") and not vim.startswith(arg.value, "lookout.core.") then
        report(tok, ('require("%s") outside lookout.core'):format(arg.value))
      end
    end
  end
  return found
end

describe("purity scan", function()
  local function flags(src, what)
    local found = violations(src)
    truthy(#found > 0, ("expected %s to be flagged in %q"):format(what, src))
    truthy(
      vim.iter(found):any(function(v)
        return v:find(what, 1, true) ~= nil
      end),
      ("expected %q among %s"):format(what, vim.inspect(found))
    )
  end

  local function passes(src)
    eq({}, violations(src), src)
  end

  it("flags every reference INV-1 names", function()
    flags("vim.api.nvim_buf_get_lines(0, 0, -1, false)", "vim.api")
    flags("local x = vim.fn.sha256(s)", "vim.fn")
    flags("vim.system({ 'git' })", "vim.system")
    flags("vim.uv.now()", "vim.uv")
    flags("vim.loop.hrtime()", "vim.loop")
    flags("vim.schedule(f)", "vim.schedule")
    flags("vim.defer_fn(f, 10)", "vim.defer_fn")
    flags("vim.cmd('edit')", "vim.cmd")
    flags("vim.notify('x')", "vim.notify")
    flags("vim.ui.select({}, {}, f)", "vim.ui")
    flags("vim.keymap.set('n', 'x', f)", "vim.keymap")
    flags("local m = vim.bo.modified", "vim.bo")
    flags("vim.wo.number = true", "vim.wo")
    flags("local s = vim.b.lookout_safe", "vim.b")
    flags("local s = vim.w.x", "vim.w")
    flags("local s = vim.g.lookout", "vim.g")
    flags("local s = vim.o.columns", "vim.o")
    flags("vim.opt.rtp:get()", "vim.opt")
    flags("local f = io.open(p)", "io.open")
    flags("io.write('x')", "io.write")
    flags("local now = os.time()", "os.time")
    flags("local d = os.date('%c')", "os.date")
    flags("local h = os.getenv('HOME')", "os.getenv")
    flags("local r = math.random(1, 6)", "math.random")
  end)

  it("flags the same surface reached by other names", function()
    flags("vim.schedule_wrap(f)", "vim.schedule_wrap")
    flags("local home = vim.env.HOME", "vim.env")
    flags("local c = vim.v.count", "vim.v")
    flags("vim.wait(10, f)", "vim.wait")
    flags("math.randomseed(1)", "math.randomseed")
    flags("os.execute('rm -rf /')", "os.execute")
    flags("os.remove(p)", "os.remove")
    flags("local o = os", "os")
    flags("print('x')", "print")
    flags("dofile('x.lua')", "dofile")
    flags("loadstring('return 1')()", "loadstring")
    flags("_G.vim.fn.x()", "_G")
    flags("local ffi = require('ffi')", 'require("ffi")')
  end)

  it("fails closed: flags every vim field outside the pure allowlist, I/O-capable or unknown", function()
    flags("for name in vim.fs.dir(p) do end", "vim.fs")
    flags("local f = vim.fs.find('x', { upward = true })", "vim.fs")
    flags("local r = vim.fs.root(0, '.git')", "vim.fs")
    flags("local p = vim.fs.normalize(p)", "vim.fs")
    flags("vim.call('system', 'ls')", "vim.call")
    flags("vim.loader.enable()", "vim.loader")
    flags("vim.snippet.expand(s)", "vim.snippet")
    flags("vim.ui_attach(ns, {}, f)", "vim.ui_attach")
    flags("local ft = vim.filetype.match({ filename = p })", "vim.filetype")
    flags("local v = vim.version()", "vim.version")
    flags("vim.some_field_neovim_adds_later(x)", "vim.some_field_neovim_adds_later")
  end)

  it("allows every field of the pure allowlist", function()
    for field in pairs(VIM_PURE) do
      passes(("local x = vim.%s"):format(field))
    end
  end)

  it("flags vim used as a value, which would hide what is reached through it", function()
    flags("local v = vim; v.api.nvim_command('q')", "vim used as a value")
    flags("local api = vim['api']", "vim used as a value")
    flags("local f = rawget(vim, 'fn')", "vim used as a value")
  end)

  it("flags requiring the shell, the orchestrators or a computed name", function()
    flags('local notify = require("lookout.shell.notify")', 'require("lookout.shell.notify") outside lookout.core')
    flags("local s = require 'lookout.orchestrator.session'", 'require("lookout.orchestrator.session") outside lookout.core')
    flags("local l = require('lookout')", 'require("lookout") outside lookout.core')
    flags("local m = require(name)", "require of a computed module name")
    flags("local m = require('lookout.core.' .. name)", "require of a computed module name")
  end)

  it("allows the pure helpers and core modules", function()
    passes([[
local text = require("lookout.core.text")
local bit = require("bit")
local d = vim.text.diff(a, b, { result_type = "indices" })
local d2 = vim.diff(a, b)
local j = vim.json.decode(s, { luanil = { object = true, array = true } })
local l = vim.tbl_map(f, vim.list_extend({}, xs))
local ok = vim.startswith(s, "x") and vim.endswith(s, "y") and vim.deep_equal(a, b)
local parts = vim.split(s, "\n", { plain = true })
local shown = vim.inspect(x)
local t = vim.tbl_isempty(x) and vim.tbl_count(x)
local r = math.floor(x) + math.max(1, 2)
local s = ("%d"):format(n)
]])
  end)

  it("ignores comments and string contents", function()
    passes([====[
-- INV-1 rules out vim.fn.sha256 and io.open here
--[[ vim.api.nvim_buf_set_lines(0, 0, -1, false, {})
     os.time() ]]
--[==[ os.time() ]] still inside ]==]
local s = "vim.api is off limits; so is io.open"
local t = 'os.time() ' .. "print('x')"
local u = [=[ vim.notify("x") ]] still inside ]=]
local v = "escaped \" quote then vim.fn" .. 'it\'s fine: os.date'
]====])
  end)

  it("ignores fields that only share a forbidden name", function()
    passes("local x = t.io.open; local y = M.print(s); local z = self:vim(); local w = cfg.os.time")
    passes("local base = vim.base64.encode(s)") -- vim.b is forbidden, vim.base64 is a different field
  end)

  it("reports the line of each violation", function()
    eq({ "line 3: vim.api", "line 5: io.open" }, violations("local a = 1\n-- vim.fn.x\nvim.api.x()\nlocal s = [[\n]] io.open(p)\n"))
  end)
end)

describe("INV-1: lua/lookout/core performs no I/O", function()
  local here = debug.getinfo(1, "S").source:sub(2)
  local root = vim.fs.normalize(vim.fn.fnamemodify(here, ":p:h:h:h"))
  local core = root .. "/lua/lookout/core"
  local files = vim.fn.globpath(core, "**/*.lua", false, true)
  table.sort(files)

  it("scans the core, result.lua and text.lua included", function()
    local names = vim.tbl_map(function(f)
      return vim.fs.normalize(f):sub(#core + 2)
    end, files)
    truthy(vim.tbl_contains(names, "result.lua"), "result.lua scanned, got " .. vim.inspect(names))
    truthy(vim.tbl_contains(names, "text.lua"), "text.lua scanned, got " .. vim.inspect(names))
  end)

  for _, file in ipairs(files) do
    local rel = vim.fs.normalize(file):sub(#root + 2)
    it(rel .. " references nothing INV-1 forbids", function()
      local fd = assert(io.open(file, "rb"))
      local src = fd:read("*a")
      fd:close()
      eq({}, violations(src), rel)
    end)
  end
end)
