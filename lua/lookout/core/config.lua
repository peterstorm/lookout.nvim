-- lookout's configuration (AD-17, FR-075, FR-076, NFR-022): the defaults, `parse(opts)` -> Result<Config>
-- and `view_keys`. Parsing is all or nothing: any invalid option refuses the whole config with one
-- local_failed error naming every problem, so setup keeps the defaults and shows one message.
--
-- Every key is remappable or `false` (disabled, left unmapped): the overlay keys, every review-tab
-- action (lookout.ReviewActionId), the worktree-buffer keys and the keys of each float and view. Within
-- one scope an lhs runs one action, so a parsed Config never maps two of a scope's keys alike. The
-- review-tab actions and their defaults, worktree ones included, are declared once in
-- core/review_keys.lua (AD-17): `keys` carries only the user's overrides for them, and parse refuses
-- every clash review_keys.conflicts finds between those overrides and the defaults, so
-- review_keys.resolve never raises on a parsed Config. Every other key has its default here.

local generated = require("lookout.core.generated")
local result = require("lookout.core.result")
local review_keys = require("lookout.core.review_keys")

---A key's left-hand side, or false: disabled and left unmapped (FR-075).
---@alias lookout.Lhs string|false

---A float or view with its own keys (AD-17).
---@alias lookout.ViewName "peek" | "thread" | "composer" | "submit" | "help" | "log"

---The review-tab actions whose worktree-buffer key differs from their panel key (AD-17).
---@alias lookout.WorktreeActionId "comment" | "suggest" | "file_comment" | "toggle_layout"

---@class lookout.KeysConfig : lookout.ReviewKeyConfig
---@field next_pr lookout.Lhs
---@field prev_pr lookout.Lhs
---@field peek lookout.Lhs
---@field picker lookout.Lhs
---@field toggle_virt_text lookout.Lhs
---@field blame_pr lookout.Lhs
---@field worktree table<lookout.WorktreeActionId, lookout.Lhs>   overrides only; defaults in core/review_keys
---@field views table<lookout.ViewName, table<string, lookout.Lhs>>

---Per-kind timeouts (NFR-022), each a positive number of milliseconds.
---@class lookout.Timeouts
---@field gh_ms integer      a GitHub API call
---@field fetch_ms integer   a `git fetch` of PR heads
---@field git_ms integer     a local git command
---@field submit_ms integer  a review submission, past which its outcome is unknown (FR-057)

---@class lookout.Config
---@field keys lookout.KeysConfig
---@field include_drafts boolean
---@field max_prs integer                   at least 1 (FR-010)
---@field ttl_s integer                     0 or more (FR-008)
---@field debounce_ms integer               0 or more
---@field timeouts lookout.Timeouts
---@field repos table<string, string>       toplevel or owner/name -> remote name or owner/name (FR-076)
---@field virt_text boolean
---@field generated { lockfiles: string[] } replaces core/generated's default lockfile names

local M = {}

local OVERLAY_KEYS = {
  next_pr = "]p",
  prev_pr = "[p",
  peek = "<leader>rp",
  picker = "<leader>rP",
  toggle_virt_text = "<leader>rv",
  blame_pr = "<leader>rb",
}

---@type lookout.ReviewActionId[]
local REVIEW_ACTIONS = review_keys.ACTIONS

---The actions with a worktree lhs: those keys.worktree takes.
---@type lookout.WorktreeActionId[]
local WORKTREE_ACTIONS = vim.iter(review_keys.SPECS)
  :filter(function(spec)
    return spec.worktree_lhs ~= nil
  end)
  :map(function(spec)
    return spec.id
  end)
  :totable()

---@type table<lookout.ViewName, table<string, string>>
local VIEW_KEYS = {
  peek = { next = "<Tab>", prev = "<S-Tab>", yank = "y", open = "o", close = "q", close_alt = "<Esc>" },
  thread = { send = "<C-s>", toggle_resolved = "<C-r>", close = "q" },
  composer = { save = "<C-s>" },
  submit = { next_event = "<Tab>", confirm = "<C-s>", cancel = "q" },
  help = { close = "q" },
  log = { close = "q" },
}

-- Parsers ---------------------------------------------------------------------------------------------

---Parses the option at `at` (its dotted path): the parsed value, or nil with a problem appended.
---@alias lookout.config.Parser fun(v: any, at: string, problems: string[]): any

---A value as a problem shows it: scalars literally, anything else by its type.
---@param v any
---@return string
local function shown(v)
  local t = type(v)
  if t == "string" or t == "number" or t == "boolean" then
    return vim.inspect(v)
  end
  return "a " .. t
end

---@param problems string[]
---@param at string
---@param wanted string
---@param v any
local function problem(problems, at, wanted, v)
  problems[#problems + 1] = ("%s must be %s, not %s"):format(at == "" and "the options" or at, wanted, shown(v))
end

---The path of field `k` of the table at `at`: `at.k` for a name, `at[<k>]` for any other key.
---@param at string
---@param k any
---@return string
local function child(at, k)
  if type(k) == "string" and k:match("^[%a_][%w_]*$") then
    return at == "" and k or (at .. "." .. k)
  end
  return ("%s[%s]"):format(at, vim.inspect(k))
end

---A table's keys in a stable order, whatever their types, so problems come out the same every time.
---@param t table
---@return any[]
local function sorted_keys(t)
  local keys = vim.tbl_keys(t)
  table.sort(keys, function(a, b)
    return type(a) .. tostring(a) < type(b) .. tostring(b)
  end)
  return keys
end

---A parser for the values `accepts` holds for, which it returns unchanged.
---@param wanted string
---@param accepts fun(v: any): boolean
---@return lookout.config.Parser
local function leaf(wanted, accepts)
  return function(v, at, problems)
    if accepts(v) then
      return v
    end
    problem(problems, at, wanted, v)
  end
end

local function is_text(v)
  return type(v) == "string" and v ~= ""
end

local text = leaf("a non-empty string", is_text)
local flag = leaf("true or false", function(v)
  return type(v) == "boolean"
end)
local lhs = leaf("a key (a non-empty string) or false", function(v)
  return v == false or is_text(v)
end)

---@param min integer
---@return lookout.config.Parser
local function whole(min)
  return leaf(("a whole number of at least %d"):format(min), function(v)
    return type(v) == "number" and v >= min and v < math.huge and v % 1 == 0
  end)
end

---`parser` for a given option; a copy of `fallback` for one left out (nil: it stays out).
---@param parser lookout.config.Parser
---@param fallback any
---@return lookout.config.Parser
local function opt(parser, fallback)
  return function(v, at, problems)
    if v == nil then
      return vim.deepcopy(fallback)
    end
    return parser(v, at, problems)
  end
end

---A table of the named fields, each parsed by its own parser (which sees nil for a field left out); a
---table left out parses as {}, and a name outside `fields` is a problem.
---@param fields table<string, lookout.config.Parser>
---@return lookout.config.Parser
local function record(fields)
  return function(v, at, problems)
    v = v == nil and {} or v
    if type(v) ~= "table" then
      return problem(problems, at, "a table", v)
    end
    for _, k in ipairs(sorted_keys(v)) do
      if fields[k] == nil then
        problems[#problems + 1] = "unknown option " .. child(at, k)
      end
    end
    local out = {}
    for _, k in ipairs(sorted_keys(fields)) do
      out[k] = fields[k](v[k], child(at, k), problems)
    end
    return out
  end
end

---A table of any keys `key` accepts to values `value` accepts.
---@param key lookout.config.Parser
---@param value lookout.config.Parser
---@return lookout.config.Parser
local function map(key, value)
  return function(v, at, problems)
    if type(v) ~= "table" then
      return problem(problems, at, "a table", v)
    end
    local out = {}
    for _, k in ipairs(sorted_keys(v)) do
      if key(k, at .. " key", problems) ~= nil then
        out[k] = value(v[k], child(at, k), problems)
      end
    end
    return out
  end
end

---`parser`, then a problem for every lhs two of the parsed table's `names` share: within a scope one
---lhs runs one action (FR-075). The names are read in order, so each problem names the first holder.
---@param parser lookout.config.Parser
---@param names string[]
---@return lookout.config.Parser
local function one_action_per_key(parser, names)
  names = vim.deepcopy(names)
  table.sort(names)
  return function(v, at, problems)
    local out = parser(v, at, problems)
    if type(out) ~= "table" then
      return out
    end
    local holder = {} ---@type table<string, string>  key sequence -> the first name mapping it
    for _, name in ipairs(names) do
      local key = out[name]
      if type(key) == "string" then
        local seq = review_keys.key_sequence(key)
        if holder[seq] then
          problems[#problems + 1] = ("%s and %s both map %s"):format(child(at, holder[seq]), child(at, name), shown(key))
        else
          holder[seq] = name
        end
      end
    end
    return out
  end
end

---`parser` for the `keys` option, then a problem for every clash review_keys.conflicts finds: a user key
---on another action's review-tab default, or a keys.worktree lhs on a keys lhs in worktree buffers. Its
---problems name `keys.` paths, so this serves the `keys` option alone.
---@param parser lookout.config.Parser
---@return lookout.config.Parser
local function clash_free_review_tab(parser)
  return function(v, at, problems)
    local out = parser(v, at, problems)
    if type(out) == "table" then
      vim.list_extend(problems, review_keys.conflicts(review_keys.SPECS, out))
    end
    return out
  end
end

---A list of items `item` accepts.
---@param item lookout.config.Parser
---@return lookout.config.Parser
local function list(item)
  return function(v, at, problems)
    if type(v) ~= "table" or not vim.islist(v) then
      return problem(problems, at, "a list", v)
    end
    local out = {}
    for i, x in ipairs(v) do
      out[i] = item(x, ("%s[%d]"):format(at, i), problems)
    end
    return out
  end
end

-- The options -----------------------------------------------------------------------------------------

-- The scopes of one action per lhs (FR-075): the overlay keys, the review-tab actions the user set, the
-- worktree-buffer keys the user set, and each view, defaults included where this module holds them.
-- Each review-tab buffer kind is a scope too, its defaults held by core/review_keys, which finds its
-- other clashes.
local function keys_parser()
  local fields = {}
  for name, default in pairs(OVERLAY_KEYS) do
    fields[name] = opt(lhs, default)
  end
  for _, id in ipairs(REVIEW_ACTIONS) do
    fields[id] = opt(lhs)
  end
  local worktree = {}
  for _, id in ipairs(WORKTREE_ACTIONS) do
    worktree[id] = opt(lhs)
  end
  fields.worktree = one_action_per_key(record(worktree), WORKTREE_ACTIONS)
  local views = {}
  for view, defaults in pairs(VIEW_KEYS) do
    local actions = {}
    for action, default in pairs(defaults) do
      actions[action] = opt(lhs, default)
    end
    views[view] = one_action_per_key(record(actions), vim.tbl_keys(defaults))
  end
  fields.views = record(views)
  return clash_free_review_tab(
    one_action_per_key(one_action_per_key(record(fields), vim.tbl_keys(OVERLAY_KEYS)), REVIEW_ACTIONS)
  )
end

local OPTIONS = record({
  keys = keys_parser(),
  include_drafts = opt(flag, true),
  max_prs = opt(whole(1), 200),
  ttl_s = opt(whole(0), 120),
  debounce_ms = opt(whole(0), 150),
  timeouts = record({
    gh_ms = opt(whole(1), 30000),
    fetch_ms = opt(whole(1), 120000),
    git_ms = opt(whole(1), 10000),
    submit_ms = opt(whole(1), 60000),
  }),
  repos = opt(map(text, text), {}),
  virt_text = opt(flag, true),
  generated = record({ lockfiles = opt(list(text), generated.default_lockfiles()) }),
})

---The user's options (nil: none) over the defaults, as a fresh Config that shares no table with
---`opts`; or one local_failed error (op "config") whose detail names every invalid or unknown option
---and every pair of keys in one scope that map the same lhs, a review-tab buffer kind's defaults
---included, so review_keys.resolve never raises on a parsed Config.
---@param opts table?
---@return lookout.Result<lookout.Config>
function M.parse(opts)
  local problems = {}
  local config = OPTIONS(opts, "", problems)
  if #problems > 0 then
    return result.err({ kind = "local_failed", op = "config", detail = table.concat(problems, "; ") })
  end
  return result.ok(config)
end

---The keys a float or view binds: its action names to their lhs, disabled ones dropped, as a fresh
---table. A view outside the closed set is a caller defect, raised.
---@param cfg lookout.Config
---@param view lookout.ViewName
---@return table<string, string>
function M.view_keys(cfg, view)
  if VIEW_KEYS[view] == nil then
    error("view outside the closed set: " .. tostring(view))
  end
  local out = {}
  for action, key in pairs(cfg.keys.views[view]) do
    if key then
      out[action] = key
    end
  end
  return out
end

return M
