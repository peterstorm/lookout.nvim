-- Test support: AD-17's review-tab key table and an independent clash oracle over it (FR-075), shared
-- by tests/core/review_keys_spec.lua and tests/core/review_keys_clash_spec.lua.
--
-- Everything here is written out from AD-17, never read from lua/lookout/core/review_keys, so the specs
-- that compare the module with it test the module rather than restate it. A change to AD-17's defaults
-- or to which spellings Vim reads as one key is made here once. Remap-table generators draw from a pool
-- the caller picks: a wide one keeps many tables clean, a crowded one puts three or more settings on one
-- key often.

local M = {}

-- AD-17's table ---------------------------------------------------------------------------------------

---The buffer kinds a tab-wide action binds in; a panel action binds in the panel alone.
local TAB_WIDE_KINDS = { "panel", "object", "worktree" }
local PANEL = { "panel" }

---@class support.clash_oracle.Action
---@field id string
---@field lhs string            its default lhs
---@field kinds string[]        the buffer kinds it binds in
---@field worktree_lhs string?  its worktree-buffer default, when it has one

---Every review-tab action in g? order.
---@type support.clash_oracle.Action[]
M.ACTIONS = {}
for _, a in ipairs({
  { "next_hunk", "]c", TAB_WIDE_KINDS }, { "prev_hunk", "[c", TAB_WIDE_KINDS },
  { "next_file", "]f", TAB_WIDE_KINDS }, { "prev_file", "[f", TAB_WIDE_KINDS },
  { "next_unviewed", "]u", TAB_WIDE_KINDS }, { "next_thread", "]t", TAB_WIDE_KINDS },
  { "prev_thread", "[t", TAB_WIDE_KINDS }, { "thread_peek", "K", TAB_WIDE_KINDS },
  { "goto_worktree", "gF", TAB_WIDE_KINDS }, { "toggle_layout", "t", TAB_WIDE_KINDS, "<leader>rt" },
  { "browse", "gx", TAB_WIDE_KINDS }, { "help", "g?", PANEL }, { "submit", "s", PANEL },
  { "refresh", "R", PANEL }, { "interdiff", "i", PANEL }, { "caught_up", "D", PANEL },
  { "expand_diff", "=", PANEL }, { "toggle_viewed", "<Space>", PANEL }, { "open", "<CR>", PANEL },
  { "widen", "<BS>", PANEL }, { "close", "q", PANEL }, { "comment", "c", TAB_WIDE_KINDS, "<leader>rc" },
  { "suggest", "S", TAB_WIDE_KINDS, "<leader>rS" }, { "file_comment", "C", TAB_WIDE_KINDS, "<leader>rC" },
  { "copy_notes", "y", PANEL },
}) do
  M.ACTIONS[#M.ACTIONS + 1] = { id = a[1], lhs = a[2], kinds = a[3], worktree_lhs = a[4] }
end

---action id -> its default lhs.
---@type table<string, string>
M.DEFAULTS = {}
---action id -> its worktree-buffer default, for the actions that have one.
---@type table<string, string>
M.WORKTREE_DEFAULTS = {}
---The ids of the actions that bind in every buffer kind of the tab, and of those that bind in the panel
---alone, each in g? order.
---@type string[], string[]
M.TAB_WIDE, M.PANEL_ONLY = {}, {}
for _, a in ipairs(M.ACTIONS) do
  M.DEFAULTS[a.id] = a.lhs
  M.WORKTREE_DEFAULTS[a.id] = a.worktree_lhs
  local ids = a.kinds == PANEL and M.PANEL_ONLY or M.TAB_WIDE
  ids[#ids + 1] = a.id
end

---The worktree-buffer settings keys.worktree may set.
local WORKTREE_IDS = { "comment", "suggest", "file_comment", "toggle_layout" }

-- Key spellings ---------------------------------------------------------------------------------------

---Remap lhs with clashes, notation variants, swaps and every buffer kind common, and enough distinct
---keys that many small tables are clean.
M.WIDE_POOL = {
  "]c", "[c", "]f", "[f", "]u", "]t", "K", "gF", "t", "gx", "g?", "s", "R", "i", "D", "=", "<Space>", "<space>",
  "<CR>", "<cr>", "<BS>", "q", "c", "S", "C", "y", "<leader>rc", "<Leader>rc", "<leader>rS", "<leader>rt",
  "]h", "<leader>h", "x", "<C-x>", "<c-X>",
}

---Remap lhs drawn from few keys, with notation variants, so three or more settings on one key is common.
M.CROWDED_POOL = { "c", "S", "[c", "]c", "<CR>", "<cr>", "q", "<leader>rc", "<Leader>rc", "<leader>rS", "x", "<C-x>", "<c-X>" }

---Every spelling in either pool that Vim reads as another one, to that one.
local SAME_KEY = { ["<space>"] = "<Space>", ["<cr>"] = "<CR>", ["<Leader>rc"] = "<leader>rc", ["<c-X>"] = "<C-x>" }

---A pool or default lhs as the one spelling of its key.
---@param lhs string
---@return string
function M.same_key(lhs)
  return SAME_KEY[lhs] or lhs
end

-- Generators -------------------------------------------------------------------------------------------

---@generic T
---@param rand fun(a: integer, b: integer?): integer
---@param list T[]
---@return T
function M.pick(rand, list)
  return list[rand(#list)]
end

---@class support.clash_oracle.Shape
---@field pool string[]          the lhs a setting draws from
---@field false_one_in integer   one setting in this many is false (disabled)
---@field max_actions integer    keys sets 0 to this many actions
---@field max_worktree integer   half the time, keys.worktree sets 0 to this many worktree keys

---A generator of raw remap tables of `shape`, for property().
---@param shape support.clash_oracle.Shape
---@return fun(rand: fun(a: integer, b: integer?): integer): table
function M.gen_keys(shape)
  local function gen_lhs(rand)
    return rand(shape.false_one_in) == 1 and false or M.pick(rand, shape.pool)
  end
  return function(rand)
    local keys = {}
    for _ = 1, rand(shape.max_actions + 1) - 1 do
      keys[M.pick(rand, M.ACTIONS).id] = gen_lhs(rand)
    end
    if rand(2) == 1 then
      keys.worktree = {}
      for _ = 1, rand(shape.max_worktree + 1) - 1 do
        keys.worktree[M.pick(rand, WORKTREE_IDS)] = gen_lhs(rand)
      end
    end
    return keys
  end
end

-- The oracle -------------------------------------------------------------------------------------------

---@class support.clash_oracle.Binding
---@field kind string     the buffer kind
---@field setting string  "keys.<id>" or "keys.worktree.<id>"
---@field scope "keys"|"worktree"
---@field user boolean    whether the user set it
---@field lhs string      as written
---@field key string      M.same_key(lhs)

---Every enabled binding under the raw remap table `keys`, in g? order then buffer-kind order: the
---setting that rules each action in each buffer kind it binds in (keys.worktree.<id> in worktree
---buffers for an action with a worktree default), whether the user set it, and its key.
---@param keys table
---@return support.clash_oracle.Binding[]
function M.bindings(keys)
  local out = {}
  for _, a in ipairs(M.ACTIONS) do
    for _, kind in ipairs(a.kinds) do
      local setting, scope, value, lhs = "keys." .. a.id, "keys", keys[a.id], a.lhs
      if kind == "worktree" and a.worktree_lhs then
        setting, scope, value, lhs = "keys.worktree." .. a.id, "worktree", (keys.worktree or {})[a.id], a.worktree_lhs
      end
      if value ~= nil then
        lhs = value
      end
      if lhs then
        out[#out + 1] = { kind = kind, setting = setting, scope = scope, user = value ~= nil, lhs = lhs, key = M.same_key(lhs) }
      end
    end
  end
  return out
end

---@class support.clash_oracle.Clash
---@field a support.clash_oracle.Binding   the earlier binding in g? order
---@field b support.clash_oracle.Binding
---@field kind string
---@field key string
---@field reportable boolean  false when both are user keys of one scope, which config.parse refuses itself

---Every two bindings that share a key in one buffer kind.
---@param keys table
---@return support.clash_oracle.Clash[]
function M.clashes(keys)
  local binds, out = M.bindings(keys), {}
  for i, a in ipairs(binds) do
    for j = i + 1, #binds do
      local b = binds[j]
      if a.kind == b.kind and a.key == b.key then
        out[#out + 1] = { a = a, b = b, kind = a.kind, key = a.key, reportable = not (a.user and b.user and a.scope == b.scope) }
      end
    end
  end
  return out
end

---A binding's setting as a problem names it: "keys.<id>" set by the user, or "keys.<id> (default)".
---@param binding support.clash_oracle.Binding
---@return string
function M.named(binding)
  return binding.user and binding.setting or binding.setting .. " (default)"
end

local KIND_ORDER = { panel = 1, object = 2, worktree = 3, thread = 4 }

---Every pair of settings that share a key in some buffer kind, as conflicts words it: the earlier
---action first, its lhs quoted as written, the kinds in buffer-kind order; each line to whether it is
---reportable (config.parse leaves it to conflicts).
---@param keys table
---@return table<string, boolean>
function M.pair_lines(keys)
  local by_pair, order = {}, {}
  for _, c in ipairs(M.clashes(keys)) do
    local id = c.a.setting .. "\0" .. c.b.setting
    if not by_pair[id] then
      by_pair[id] = { first = c.a, second = c.b, kinds = {}, reportable = c.reportable }
      order[#order + 1] = id
    end
    table.insert(by_pair[id].kinds, c.kind)
  end
  local out = {}
  for _, id in ipairs(order) do
    local p = by_pair[id]
    table.sort(p.kinds, function(x, y)
      return KIND_ORDER[x] < KIND_ORDER[y]
    end)
    local kinds = #p.kinds == 1 and p.kinds[1] or table.concat(p.kinds, ", ", 1, #p.kinds - 1) .. " and " .. p.kinds[#p.kinds]
    local line = ("%s and %s both map %s in %s buffers"):format(M.named(p.first), M.named(p.second), vim.inspect(p.first.lhs), kinds)
    out[line] = p.reportable
  end
  return out
end

---True when three or more bindings share a key in one buffer kind.
---@param keys table
---@return boolean
function M.crowded(keys)
  local count = {}
  for _, b in ipairs(M.bindings(keys)) do
    local spot = b.kind .. "\0" .. b.key
    count[spot] = (count[spot] or 0) + 1
    if count[spot] >= 3 then
      return true
    end
  end
  return false
end

return M
