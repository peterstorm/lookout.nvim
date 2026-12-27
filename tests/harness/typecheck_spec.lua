-- scripts/typecheck.lua (AS-014): only a count that grows fails. A stand-in language server writes the
-- report, built here from the recorded baseline, so no LuaLS is needed.

local ROOT = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))))

---The report LuaLS would write for the recorded counts, `extra` more of `key` in it.
---@param key string?   "<code> <file>"
---@param extra integer?
---@return string json
local function report(key, extra)
  local counts = {}
  for line in io.lines(ROOT .. "/scripts/typecheck-baseline.txt") do
    local count, k = line:match("^(%d+) (.+)$")
    counts[k] = tonumber(count)
  end
  if key then
    counts[key] = (counts[key] or 0) + extra
  end
  local out = {}
  for k, count in pairs(counts) do
    local code, file = k:match("^(%S+) (%S+)$")
    local uri = "file:///x/lua/" .. file
    out[uri] = out[uri] or {}
    for i = 1, count do
      table.insert(out[uri], { code = code, message = "message " .. i .. "\n- detail", range = { start = { line = i - 1, character = 0 } } })
    end
  end
  return vim.json.encode(out)
end

---Runs the script with a server that writes `json`, or with `server` itself.
---@param json string?
---@param server string?
---@return vim.SystemCompleted
local function run(json, server)
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  if json then
    server = dir .. "/server"
    vim.fn.writefile({ json }, dir .. "/canned.json")
    vim.fn.writefile({ "#!/bin/sh", 'for a in "$@"; do case "$a" in --check_out_path=*) cp "' .. dir .. '/canned.json" "${a#*=}" ;; esac; done' }, server)
    vim.uv.fs_chmod(server, 493) -- 0755
  end
  local done = vim.system({ vim.v.progpath, "-l", ROOT .. "/scripts/typecheck.lua" }, { text = true, env = { LUA_LS = server } }):wait()
  vim.fn.delete(dir, "rf")
  return done
end

describe("scripts/typecheck.lua", function()
  it("passes on the recorded counts", function()
    local done = run(report())
    eq({ 0, "typecheck: no new diagnostics\n" }, { done.code, done.stdout }, done.stderr)
  end)

  it("fails on one more diagnostic than recorded, naming its file, code and lines", function()
    local done = run(report("undefined-field lookout/core/text.lua", 1))
    eq(1, done.code, done.stdout)
    truthy(done.stderr:find("undefined-field lookout/core/text.lua: 1, recorded 0\n  line 1: message 1", 1, true), done.stderr)
  end)

  it("fails, saying why, when the server cannot run or writes no report", function()
    for server, why in pairs({ ["/nonexistent/server"] = "cannot run", ["false"] = "exited 1 without a report" }) do
      local done = run(nil, server)
      eq(1, done.code, server)
      truthy(done.stderr:find(why, 1, true), done.stderr)
    end
  end)
end)
