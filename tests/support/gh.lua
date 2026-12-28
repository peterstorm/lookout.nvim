-- The stand-in gh (tests/support/bin/gh, AD-15): its scenario model, pure and shared with the stand-in,
-- and the spec-side helpers: write a scenario, read the call log, count by operationName, read server
-- state.
--
-- A scenario is JSON (written by `scenario`):
--   { "responses": { "<key>": [ <response>, ... ] } }        -- a single response may stand for its list
-- The key of a call is its GraphQL operationName (`gh api graphql --input -`), its REST path
-- (`gh api repos/o/r/pulls`), or its first two words for other commands (`auth status`, `repo view`).
-- A response:
--   stdout        string, or a table encoded as JSON
--   stdout_file   a file whose bytes are stdout (relative paths resolve from the repository root)
--   stdout_state  "<list>" (stdout = that server-state list as JSON) or { list = "<list>", template = <t> }
--                 (stdout = the template with "$list" bound to the list and "$count" to its length, as JSON)
--   stderr        string;  exit  integer (default 0);  delay_ms  sleep before answering (default 0)
--   append        { to = "<list>", value = <t> } or a list of them: add the value, built from the call,
--                 to server state before the delay and exit, so a killed or failing call still lands
--   when          a table every listed variable must equal (vim.NIL: absent or null); default: any call
--   repeats       true: answers every matching call; otherwise a response answers once, in order
-- Templates <t> are JSON values whose strings are expanded: a whole string "$path" becomes the value at
-- path (keeping its type), "${path}" inside a string interpolates it. Paths start at `variables`,
-- `list`, `now` (ISO-8601 UTC), `seq` (a counter per call) or `argv`, then descend with dots.
-- With no response for `auth status` or `repo view` the stand-in answers logged in / `{"parent":null}`;
-- any other unanswered call exits 1 naming its key.
--
-- Environment: LOOKOUT_FAKE_GH (scenario path), LOOKOUT_FAKE_GH_LOG (one JSON line per call:
-- argv, stdin, key, operationName, variables, response index, at_ms), LOOKOUT_FAKE_GH_STATE (server
-- state: lists, consumed responses, counter; defaults to the scenario path .. ".state").

local M = {}

-- Pure ------------------------------------------------------------------------------------------------

local API_VALUE_FLAGS = {
  ["--hostname"] = true, ["-H"] = true, ["--header"] = true, ["-X"] = true, ["--method"] = true,
  ["--input"] = true, ["-f"] = true, ["-F"] = true, ["--field"] = true, ["--raw-field"] = true,
  ["-q"] = true, ["--jq"] = true, ["-t"] = true, ["--template"] = true, ["--cache"] = true, ["-p"] = true,
  ["--preview"] = true,
}

---True when the call reads its request body from stdin (`--input -`).
---@param argv string[]
---@return boolean
function M.reads_stdin(argv)
  for i = 1, #argv - 1 do
    if argv[i] == "--input" and argv[i + 1] == "-" then
      return true
    end
  end
  return false
end

---The GraphQL operation a request body names: its `operationName`, else the name its document
---declares (`query OpenPrs(...)`), else its first top-level field (`{ viewer { login } }` → viewer).
---@param body any decoded stdin JSON
---@return string?
function M.operation_name(body)
  if type(body) ~= "table" then
    return nil
  end
  if type(body.operationName) == "string" and body.operationName ~= "" then
    return body.operationName
  end
  if type(body.query) ~= "string" then
    return nil
  end
  local doc = body.query:gsub("#[^\n]*", "")
  for keyword, name in doc:gmatch("%f[%w_](%a+)%s+([_%a][_%w]*)") do
    if keyword == "query" or keyword == "mutation" or keyword == "subscription" then
      return name
    end
  end
  return doc:match("^%s*%a*%s*{%s*([_%a][_%w]*)")
end

---@class lookout.test.GhRequest
---@field key string
---@field operationName string?
---@field variables table?

---What a call asks for.
---@param argv string[]
---@param stdin string?
---@return lookout.test.GhRequest
function M.request(argv, stdin)
  local body
  if stdin and stdin ~= "" then
    local ok, decoded = pcall(vim.json.decode, stdin)
    body = ok and decoded or nil
  end
  if argv[1] == "api" then
    local endpoint
    local i = 2
    while i <= #argv do
      local a = argv[i]
      if API_VALUE_FLAGS[a] then
        i = i + 1
      elseif a:sub(1, 1) ~= "-" then
        endpoint = a
        break
      end
      i = i + 1
    end
    if endpoint == "graphql" then
      local op = M.operation_name(body)
      local vars = type(body) == "table" and type(body.variables) == "table" and body.variables or nil
      return { key = op or "graphql", operationName = op, variables = vars }
    end
    return { key = (endpoint or ""):gsub("^/", ""), variables = type(body) == "table" and body or nil }
  end
  local words = {}
  for _, a in ipairs(argv) do
    if a:sub(1, 1) == "-" or #words == 2 then
      break
    end
    words[#words + 1] = a
  end
  return { key = table.concat(words, " ") }
end

---True when every variable `when` lists equals the call's (vim.NIL in `when`: absent or null).
---@param when table?
---@param variables table?
---@return boolean
function M.matches(when, variables)
  if when == nil or when == vim.NIL then
    return true
  end
  variables = type(variables) == "table" and variables or {}
  for k, want in pairs(when) do
    local got = variables[k]
    if want == vim.NIL then
      if got ~= nil and got ~= vim.NIL then
        return false
      end
    elseif type(want) == "table" and type(got) == "table" then
      if not M.matches(want, got) then
        return false
      end
    elseif got ~= want then
      return false
    end
  end
  return true
end

---A key's responses as a list (a lone response stands for its list).
---@param scenario table
---@param key string
---@return table[]
function M.queue(scenario, key)
  local r = type(scenario.responses) == "table" and scenario.responses[key] or nil
  if type(r) ~= "table" then
    return {}
  end
  return vim.islist(r) and r or { r }
end

---The index of the response answering a call: the first unconsumed one whose `when` matches.
---@param queue table[]
---@param consumed table<integer, true>
---@param variables table?
---@return integer?
function M.select(queue, consumed, variables)
  for i, response in ipairs(queue) do
    if (response.repeats or not consumed[i]) and M.matches(response.when, variables) then
      return i
    end
  end
  return nil
end

local function lookup(ctx, path)
  local v = ctx
  for part in path:gmatch("[^%.]+") do
    if type(v) ~= "table" then
      return nil
    end
    v = v[tonumber(part) or part]
  end
  return v
end

---A template with its strings expanded against `ctx` (see the header). Pure; `ctx` is not changed.
---@param template any
---@param ctx table
---@return any
function M.expand(template, ctx)
  if type(template) == "string" then
    local whole = template:match("^%$([%a_][%w_%.]*)$")
    if whole then
      local v = lookup(ctx, whole)
      if v == nil then
        return vim.NIL
      end
      return vim.deepcopy(v)
    end
    return (template:gsub("%${([%a_][%w_%.]*)}", function(path)
      local v = lookup(ctx, path)
      return (v == nil or v == vim.NIL) and "" or (type(v) == "table" and vim.json.encode(v) or tostring(v))
    end))
  elseif type(template) == "table" then
    local out = {}
    for k, v in pairs(template) do
      out[k] = M.expand(v, ctx)
    end
    return setmetatable(out, getmetatable(template))
  end
  return template
end

---@class lookout.test.GhState
---@field lists table<string, any[]>
---@field consumed table<string, integer[]>
---@field seq integer

---@return lookout.test.GhState
function M.empty_state()
  return { lists = vim.empty_dict(), consumed = vim.empty_dict(), seq = 0 }
end

---@param raw any decoded state file
---@return lookout.test.GhState
function M.parse_state(raw)
  if type(raw) ~= "table" then
    return M.empty_state()
  end
  return {
    lists = type(raw.lists) == "table" and raw.lists or vim.empty_dict(),
    consumed = type(raw.consumed) == "table" and raw.consumed or vim.empty_dict(),
    seq = type(raw.seq) == "number" and raw.seq or 0,
  }
end

---@class lookout.test.GhAnswer
---@field stdout string?
---@field stdout_file string?
---@field stderr string
---@field exit integer
---@field delay_ms integer

---@class lookout.test.GhOutcome
---@field state lookout.test.GhState  the server state after this call
---@field answer lookout.test.GhAnswer
---@field index integer?  the response that answered (nil: a default or unanswered)

local DEFAULTS = {
  ["auth status"] = { stdout = "github.com\n  ✓ Logged in to github.com account octocat (keyring)\n  - Active account: true\n" },
  ["repo view"] = { stdout = '{"parent":null}\n' },
}

---The stand-in's whole decision for one call: which response answers, what it prints, and the server
---state it leaves. Pure: the caller reads and writes the state file around it.
---@param scenario table
---@param state lookout.test.GhState
---@param req lookout.test.GhRequest
---@param env { now: string, argv: string[] }
---@return lookout.test.GhOutcome
function M.respond(scenario, state, req, env)
  local next_state = vim.deepcopy(state)
  next_state.seq = state.seq + 1
  local queue = M.queue(scenario, req.key)
  local consumed = {}
  for _, i in ipairs(state.consumed[req.key] or {}) do
    consumed[i] = true
  end
  local index = M.select(queue, consumed, req.variables)
  if not index then
    local default = #queue == 0 and DEFAULTS[req.key] or nil
    return {
      state = next_state,
      answer = default and { stdout = default.stdout, stderr = "", exit = 0, delay_ms = 0 }
        or { stderr = ("stand-in gh: no response for %q in the scenario\n"):format(req.key), exit = 1, delay_ms = 0 },
    }
  end
  local response = queue[index]
  if not response.repeats then
    local list = vim.deepcopy(state.consumed[req.key] or {})
    list[#list + 1] = index
    next_state.consumed[req.key] = list
  end
  local ctx = { variables = req.variables or vim.empty_dict(), now = env.now, seq = next_state.seq, argv = env.argv }
  local appends = response.append
  if type(appends) == "table" and not vim.islist(appends) then
    appends = { appends }
  end
  for _, a in ipairs(appends or {}) do
    local items = vim.deepcopy(next_state.lists[a.to] or {})
    items[#items + 1] = M.expand(a.value, ctx)
    next_state.lists[a.to] = items
  end
  local answer = { stderr = response.stderr or "", exit = response.exit or 0, delay_ms = response.delay_ms or 0 }
  if response.stdout_state ~= nil then
    local spec = type(response.stdout_state) == "string" and { list = response.stdout_state } or response.stdout_state
    local list = next_state.lists[spec.list] or {}
    local body = spec.template == nil and list or M.expand(spec.template, vim.tbl_extend("force", ctx, { list = list, count = #list }))
    answer.stdout = vim.json.encode(body) .. "\n"
  elseif response.stdout_file ~= nil then
    answer.stdout_file = response.stdout_file
  elseif type(response.stdout) == "table" then
    answer.stdout = vim.json.encode(response.stdout) .. "\n"
  else
    answer.stdout = response.stdout
  end
  return { state = next_state, answer = answer, index = index }
end

-- Shell: spec-side helpers ----------------------------------------------------------------------------

---A whole file's bytes, or nil when it cannot be opened (the stand-in gh reads through this too).
---@param path string
---@return string?
function M.read(path)
  local fd = io.open(path, "rb")
  if not fd then
    return nil
  end
  local s = fd:read("*a")
  fd:close()
  return s
end
local read = M.read

local function write(path, text)
  local fd = assert(io.open(path, "wb"), "cannot write " .. path)
  fd:write(text)
  fd:close()
end

---Writes a scenario and points the stand-in at it with a fresh call log and server state (the env
---reaches every process lookout starts, and a peer Neovim). Returns the three paths.
---@param scenario { responses: table<string, table|table[]> }
---@return { path: string, log: string, state: string }
function M.scenario(scenario)
  assert(type(scenario) == "table" and type(scenario.responses) == "table", "a scenario is { responses = { [key] = response(s) } }")
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local paths = { path = dir .. "/scenario.json", log = dir .. "/calls.jsonl", state = dir .. "/state.json" }
  write(paths.path, vim.json.encode(scenario))
  write(paths.log, "")
  vim.env.LOOKOUT_FAKE_GH = paths.path
  vim.env.LOOKOUT_FAKE_GH_LOG = paths.log
  vim.env.LOOKOUT_FAKE_GH_STATE = paths.state
  return paths
end

---Unpoints the stand-in (world.reset calls it).
function M.clear()
  vim.env.LOOKOUT_FAKE_GH = nil
  vim.env.LOOKOUT_FAKE_GH_LOG = nil
  vim.env.LOOKOUT_FAKE_GH_STATE = nil
end

---@class lookout.test.GhCall
---@field argv string[]
---@field stdin string?
---@field key string
---@field operationName string?
---@field variables table?
---@field response integer?  index of the response that answered
---@field at_ms number

---Every call the stand-in logged, in order. A call counts once its line ends in "\n": the stand-in
---appends under its lock and this reads without it, so a trailing line without one is mid-append.
---@return lookout.test.GhCall[]
function M.calls()
  local path = vim.env.LOOKOUT_FAKE_GH_LOG
  local text = path and read(path) or ""
  local calls = {}
  for line in text:gmatch("([^\n]+)\n") do
    calls[#calls + 1] = vim.json.decode(line)
  end
  return calls
end

---How many calls named this operationName (or, for REST and other commands, this key).
---@param name string
---@return integer
function M.count(name)
  local n = 0
  for _, c in ipairs(M.calls()) do
    if c.operationName == name or c.key == name then
      n = n + 1
    end
  end
  return n
end

---The stand-in's server state (`lists`, `consumed`, `seq`).
---@return lookout.test.GhState
function M.server_state()
  local path = vim.env.LOOKOUT_FAKE_GH_STATE
  local text = path and read(path)
  return M.parse_state(text and text ~= "" and vim.json.decode(text) or nil)
end

---One server-state list (empty when none).
---@param name string
---@return any[]
function M.list(name)
  return M.server_state().lists[name] or {}
end

---The logged calls of one key (operationName, REST path or `auth status`/`repo view`), in order.
---@param key string
---@return table[]
function M.calls_of(key)
  return vim.tbl_filter(function(c)
    return c.key == key
  end, M.calls())
end

---The answer naming the signed-in user, given every time it is asked for (LookoutViewer).
---@param login string
---@return table
function M.viewer(login)
  return { stdout = { data = { viewer = { login = login } } }, repeats = true }
end

---Points the stand-in at `op` failing with GitHub's HTTP 502 on every call.
---@param op string
function M.always_502(op)
  M.scenario({
    responses = { [op] = { stderr = "HTTP 502: Bad Gateway (https://api.github.com/graphql)\n", exit = 1, repeats = true } },
  })
end

return M
