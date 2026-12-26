-- scripts/typecheck.lua: LuaLS over lua/, against the recorded baseline (AS-014). Run by the CI job `types`
-- and by hand:
--
--   nvim -l scripts/typecheck.lua            fails when a file has more diagnostics of one code than recorded
--   nvim -l scripts/typecheck.lua --write    records the counts as they are now
--
-- LuaLS cannot follow every narrowing the code relies on (a lookout.Result through `ok`, above all), so
-- lua/ has known diagnostics. scripts/typecheck-baseline.txt counts them per file and code, and only a
-- count that grows fails: a new diagnostic is fixed, or recorded with --write where the checker is wrong.
-- The counts hold for one LuaLS version and one Neovim runtime, those the CI job pins.
--
-- LUA_LS names the server (default: lua-language-server on PATH).

local root = vim.fs.dirname(vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")))
local BASELINE = root .. "/scripts/typecheck-baseline.txt"

---@param text string
local function fail(text)
  io.stderr:write("typecheck: " .. text .. "\n")
  os.exit(1)
end

---@param path string
---@return string
local function read(path)
  local f = io.open(path, "rb")
  if not f then
    fail("cannot read " .. path)
  end
  local bytes = f:read("*a")
  f:close()
  return bytes
end

---@param path string
---@param bytes string
local function write(path, bytes)
  local f = assert(io.open(path, "wb"))
  f:write(bytes)
  f:close()
end

---Every diagnostic LuaLS has for lua/, by "<code> <file>": the line and message of each.
---@return table<string, { line: integer, message: string }[]>
local function diagnostics()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local config, report = dir .. "/luarc.json", dir .. "/report.json"
  write(config, vim.json.encode({
    runtime = { version = "LuaJIT", path = { "?.lua", "?/init.lua" } },
    diagnostics = { globals = { "vim" } },
    workspace = { library = { vim.env.VIMRUNTIME .. "/lua" }, checkThirdParty = false },
  }))
  local server = vim.env.LUA_LS or "lua-language-server"
  local started, ran = pcall(function()
    return vim.system({
      server, "--check=" .. root .. "/lua", "--checklevel=Warning", "--configpath=" .. config,
      "--check_format=json", "--check_out_path=" .. report, "--logpath=" .. dir .. "/log",
    }, { text = true }):wait()
  end)
  if not started then
    fail(("cannot run %s: %s"):format(server, ran))
  elseif not vim.uv.fs_stat(report) then
    fail(("%s exited %d without a report:\n%s%s"):format(server, ran.code, ran.stdout, ran.stderr))
  end
  local found = {}
  for uri, list in pairs(vim.json.decode(read(report))) do
    local file = assert(uri:match("/(lookout/.*)$"), "a diagnostic outside lua/lookout: " .. uri)
    for _, d in ipairs(list) do
      local key = d.code .. " " .. file
      found[key] = found[key] or {}
      table.insert(found[key], { line = d.range.start.line + 1, message = d.message })
    end
  end
  vim.fn.delete(dir, "rf")
  return found
end

---@return table<string, integer>
local function baseline()
  local counts = {}
  for line in vim.gsplit(read(BASELINE), "\n", { trimempty = true }) do
    local count, key = line:match("^(%d+) (%S+ %S+)$")
    if not count then
      fail("scripts/typecheck-baseline.txt holds a line that is no `<count> <code> <file>`: " .. line)
    end
    counts[key] = tonumber(count)
  end
  return counts
end

local found = diagnostics()
local keys = vim.tbl_keys(found)
table.sort(keys)

if arg[1] == "--write" then
  local lines, total = {}, 0
  for _, key in ipairs(keys) do
    lines[#lines + 1], total = ("%d %s"):format(#found[key], key), total + #found[key]
  end
  write(BASELINE, table.concat(lines, "\n") .. "\n")
  io.stdout:write(("typecheck: recorded %d diagnostics\n"):format(total))
  os.exit(0)
elseif arg[1] then
  fail("unknown argument " .. arg[1])
end

local recorded, grown, shrunk = baseline(), {}, 0
for _, key in ipairs(keys) do
  local was = recorded[key] or 0
  if #found[key] > was then
    grown[#grown + 1] = ("%s: %d, recorded %d"):format(key, #found[key], was)
    for _, d in ipairs(found[key]) do
      grown[#grown + 1] = ("  line %d: %s"):format(d.line, vim.split(d.message, "\n", { plain = true })[1])
    end
  end
end
for key, was in pairs(recorded) do
  shrunk = shrunk + math.max(0, was - #(found[key] or {}))
end
if #grown > 0 then
  fail("new diagnostics (one of the lines listed under each):\n" .. table.concat(grown, "\n"))
end
io.stdout:write("typecheck: no new diagnostics" .. (shrunk > 0 and ("; %d fewer than recorded, --write records it"):format(shrunk) or "") .. "\n")
