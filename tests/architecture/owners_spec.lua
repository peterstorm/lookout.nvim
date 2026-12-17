-- Owner rules (ADR-0008): one owner module per trust boundary, held structurally over every
-- lua/lookout/**/*.lua through tests/architecture/source.lua, so comments and strings never count and an
-- access is read as the whole chain it spells (vim.fn["system"] is vim.fn.system).
--
-- Rows:
--   processes      only shell/process.lua starts a process: vim.system, vim.fn.system/systemlist,
--                  vim.fn.jobstart/termopen, vim.uv.spawn/vim.loop.spawn, io.popen, os.execute. Its argv
--                  confinement, environment, output cap and timeouts (tests/shell/process_spec.lua) hold
--                  for every run only because no other module starts one.
--   notifications  only shell/notify.lua reaches the screen's notifications: vim.notify,
--                  vim.notify_once, vim.api.nvim_notify (the text rule is tests/matrix/notify_text_spec.lua).
--   hiding         nowhere may an access hide what it reaches from these rows: vim, vim.fn, vim.api,
--                  vim.uv, vim.loop, io or os used as a value (an alias), indexed by a computed key, a
--                  Vimscript function called by name (vim.call, vim.fn.call, nvim_call_function), or _G.
-- Not covered: an Ex command that runs a shell (`vim.cmd("!…")`) is a string, which no token scan reads.

local source = require("architecture.source")

---@class owners.Rule
---@field owner string     the one file the accesses belong to
---@field what string
---@field chains string[]  an access is one of these, or a field of one

---@type owners.Rule[]
local RULES = {
  {
    owner = "lua/lookout/shell/process.lua",
    what = "starts a process",
    chains = {
      "vim.system", "vim.fn.system", "vim.fn.systemlist", "vim.fn.jobstart", "vim.fn.termopen", "vim.uv.spawn",
      "vim.loop.spawn", "io.popen", "os.execute",
    },
  },
  {
    owner = "lua/lookout/shell/notify.lua",
    what = "notifies",
    chains = { "vim.notify", "vim.notify_once", "vim.api.nvim_notify" },
  },
}

---Namespaces holding a row's accesses: used as a value or indexed by a computed key, they hide it.
local HIDING_ROOTS = { "vim", "vim.fn", "vim.api", "vim.uv", "vim.loop", "io", "os" }

---Calls that reach any Vimscript function by a name in a string.
local BY_NAME = { "vim.call", "vim.fn.call", "vim.api.nvim_call_function", "_G" }

---@param chain string
---@param prefix string
---@return boolean   chain is prefix, or a field, index or call of it
local function reaches(chain, prefix)
  if chain == prefix then
    return true
  end
  local rest = chain:sub(#prefix + 1)
  return vim.startswith(chain, prefix) and (rest:sub(1, 1) == "." or rest:sub(1, 1) == "[")
end

---The owner-rule violations in one file's source, as "line N: what".
---@param rel string
---@param src string
---@return string[]
local function violations(rel, src)
  local found = {}
  for _, c in ipairs(source.chains(source.tokenize(src))) do
    local chain = c.chain
    for _, rule in ipairs(RULES) do
      if rel ~= rule.owner then
        for _, banned in ipairs(rule.chains) do
          if reaches(chain, banned) then
            found[#found + 1] = ("line %d: %s %s outside %s"):format(c.line, chain, rule.what, rule.owner)
          end
        end
      end
    end
    local hidden = vim.tbl_contains(HIDING_ROOTS, chain) and chain
      or vim.iter(HIDING_ROOTS):find(function(root)
        return chain == root .. "[?]"
      end)
      or vim.iter(BY_NAME):find(function(name)
        return reaches(chain, name)
      end)
    if hidden then
      found[#found + 1] = ("line %d: %s hides what it reaches"):format(c.line, chain)
    end
  end
  return found
end

describe("owner scan", function()
  local ELSEWHERE = "lua/lookout/shell/peek.lua"

  local function flags(src, what)
    local found = violations(ELSEWHERE, src)
    truthy(
      vim.iter(found):any(function(v)
        return v:find(what, 1, true) ~= nil
      end),
      ("expected %q among %s for %s"):format(what, vim.inspect(found), src)
    )
  end

  local function passes(rel, src)
    eq({}, violations(rel, src), src)
  end

  it("flags every way of starting a process outside shell/process.lua", function()
    flags("vim.system({ 'git' }, {}, cb)", "vim.system starts a process outside lua/lookout/shell/process.lua")
    flags("local s = vim.system", "vim.system starts a process")
    flags("vim.fn.system('ls')", "vim.fn.system starts a process")
    flags("vim.fn['systemlist']('ls')", "vim.fn.systemlist starts a process")
    flags("vim.fn.jobstart({ 'git' })", "vim.fn.jobstart starts a process")
    flags("vim.fn.termopen('sh')", "vim.fn.termopen starts a process")
    flags("vim.uv.spawn('git', {}, cb)", "vim.uv.spawn starts a process")
    flags("vim.loop.spawn('git', {}, cb)", "vim.loop.spawn starts a process")
    flags("local f = io.popen('ls')", "io.popen starts a process")
    flags("os.execute('ls')", "os.execute starts a process")
  end)

  it("flags every way of notifying outside shell/notify.lua", function()
    flags("vim.notify('x')", "vim.notify notifies outside lua/lookout/shell/notify.lua")
    flags("vim.notify_once('x')", "vim.notify_once notifies")
    flags("vim.api.nvim_notify('x', 1, {})", "vim.api.nvim_notify notifies")
    flags("vim['notify']('x')", "vim.notify notifies")
  end)

  it("allows each owner its own accesses", function()
    passes("lua/lookout/shell/process.lua", "local system = vim.system\nlocal t = vim.uv.new_timer()")
    passes("lua/lookout/shell/notify.lua", "vim.notify(line, level)")
  end)

  it("flags an access that would hide a row: an alias, a computed index, a call by name", function()
    flags("local v = vim", "vim hides what it reaches")
    flags("local fn = vim.fn", "vim.fn hides")
    flags("local uv = vim.uv; uv.spawn('git')", "vim.uv hides")
    flags("local api = vim.api", "vim.api hides")
    flags("local o = os", "os hides")
    flags("vim.fn[name]('ls')", "vim.fn[?] hides")
    flags("vim[field]('x')", "vim[?] hides")
    flags("vim.call('system', 'ls')", "vim.call hides")
    flags("vim.fn.call('system', { 'ls' })", "vim.fn.call hides")
    flags("vim.api.nvim_call_function('system', { 'ls' })", "vim.api.nvim_call_function hides")
    flags("_G.vim.system({})", "_G.vim.system hides")
  end)

  it("ignores comments, strings and fields that only share a name", function()
    passes(ELSEWHERE, [=[
-- vim.system and vim.notify belong to their owners
--[[ os.execute('rm -rf /') ]]
local s = "vim.fn.system('ls') is shell/process.lua's"
local x = t.vim.system; local y = M.notify('x'); local z = self:system()
vim.api.nvim_buf_set_lines(0, 0, -1, false, {})
local n = vim.fn.FugitiveFind(x)
]=])
  end)
end)

describe("ADR-0008: one owner per boundary across lua/lookout", function()
  local files = source.files("")

  it("scans the whole tree, the owners included", function()
    for _, rule in ipairs(RULES) do
      truthy(vim.tbl_contains(files, rule.owner), rule.owner .. " scanned")
    end
    truthy(vim.tbl_contains(files, "lua/lookout/init.lua"), "init.lua scanned")
  end)

  it("each owner holds its accesses: the scan reads the real files", function()
    for _, rule in ipairs(RULES) do
      local accesses = vim.tbl_filter(function(c)
        return vim.iter(rule.chains):any(function(banned)
          return reaches(c.chain, banned)
        end)
      end, source.chains(source.tokenize(source.read(rule.owner))))
      truthy(#accesses > 0, rule.owner .. " " .. rule.what)
    end
  end)

  for _, rel in ipairs(files) do
    it(rel .. " reaches no boundary it does not own", function()
      eq({}, violations(rel, source.read(rel)), rel)
    end)
  end
end)
