-- core/review_keys clashes (FR-075): every pair of settings that map one key in a buffer kind is named,
-- each pair once with all the buffer kinds where it meets, however many settings share that key.
-- `conflicts` names the pairs config.parse leaves to it; `resolve` refuses naming every pair.

local function rk()
  return require("lookout.core.review_keys")
end

---The error `fn` raises; fails the testcase when it returns.
local function raises(fn)
  local ok, e = pcall(fn)
  truthy(not ok, "expected an error")
  return tostring(e)
end

-- AD-17's table in g? order, written out independently of the module: action id, default lhs, the
-- buffer kinds it binds in, and its worktree-buffer default when it has one.
local TAB_WIDE = { "panel", "object", "worktree" }
local PANEL = { "panel" }
local ACTIONS = {
  { "next_hunk", "]c", TAB_WIDE }, { "prev_hunk", "[c", TAB_WIDE }, { "next_file", "]f", TAB_WIDE },
  { "prev_file", "[f", TAB_WIDE }, { "next_unviewed", "]u", TAB_WIDE }, { "next_thread", "]t", TAB_WIDE },
  { "prev_thread", "[t", TAB_WIDE }, { "thread_peek", "K", TAB_WIDE }, { "goto_worktree", "gF", TAB_WIDE },
  { "toggle_layout", "t", TAB_WIDE, "<leader>rt" }, { "browse", "gx", TAB_WIDE }, { "help", "g?", PANEL },
  { "submit", "s", PANEL }, { "refresh", "R", PANEL }, { "interdiff", "i", PANEL }, { "caught_up", "D", PANEL },
  { "expand_diff", "=", PANEL }, { "toggle_viewed", "<Space>", PANEL }, { "open", "<CR>", PANEL },
  { "widen", "<BS>", PANEL }, { "close", "q", PANEL }, { "comment", "c", TAB_WIDE, "<leader>rc" },
  { "suggest", "S", TAB_WIDE, "<leader>rS" }, { "file_comment", "C", TAB_WIDE, "<leader>rC" },
  { "copy_notes", "y", PANEL },
}
local KIND_ORDER = { panel = 1, object = 2, worktree = 3, thread = 4 }

describe("review_keys clashes: three or more settings on one key", function()
  it("names the default holder against each user key, and two user keys of one scope not at all", function()
    eq({
      'keys.help and keys.comment (default) both map "c" in panel buffers',
      'keys.comment (default) and keys.suggest both map "c" in panel and object buffers',
    }, rk().conflicts(rk().SPECS, { help = "c", suggest = "c" }))
  end)

  it("names a keys.worktree lhs against every keys lhs that binds it in worktree buffers", function()
    eq({
      'keys.prev_hunk (default) and keys.next_file both map "[c" in panel, object and worktree buffers',
      'keys.prev_hunk (default) and keys.worktree.suggest both map "[c" in worktree buffers',
      'keys.next_file and keys.worktree.suggest both map "[c" in worktree buffers',
    }, rk().conflicts(rk().SPECS, { next_file = "[c", worktree = { suggest = "[c" } }))
  end)

  it("names every pair of four settings on one key, in any notation", function()
    eq({
      'keys.refresh and keys.open (default) both map "<cr>" in panel buffers',
      'keys.open (default) and keys.close both map "<CR>" in panel buffers',
      'keys.open (default) and keys.comment both map "<CR>" in panel buffers',
    }, rk().conflicts(rk().SPECS, { refresh = "<cr>", close = "<CR>", comment = "<CR>" }))
  end)

  it("resolve refuses naming every pair, the ones config.parse refuses itself too", function()
    local e = raises(function()
      rk().resolve(rk().SPECS, { help = "c", suggest = "c" })
    end)
    eq(
      'review_keys: keys that config.parse and conflicts refuse: keys.help and keys.comment (default) both map "c" in panel buffers; '
        .. 'keys.help and keys.suggest both map "c" in panel buffers; '
        .. 'keys.comment (default) and keys.suggest both map "c" in panel and object buffers',
      e
    )
  end)
end)

-- An independent clash oracle from the table above: every binding of every action in every buffer kind,
-- compared pairwise, grouped by the two settings.

---Remap lhs drawn from few keys, with notation variants, so three or more settings on one key is common.
local POOL = { "c", "S", "[c", "]c", "<CR>", "<cr>", "q", "<leader>rc", "<Leader>rc", "<leader>rS", "x", "<C-x>", "<c-X>" }
local SAME_KEY = { ["<cr>"] = "<CR>", ["<Leader>rc"] = "<leader>rc", ["<c-X>"] = "<C-x>" }
local WORKTREE_IDS = { "comment", "suggest", "file_comment", "toggle_layout" }

local function pick(rand, list)
  return list[rand(#list)]
end

local function gen_lhs(rand)
  return rand(6) == 1 and false or pick(rand, POOL)
end

---A raw remap table: 0 to 5 actions and, half the time, 0 to 3 worktree keys.
local function gen_keys(rand)
  local keys = {}
  for _ = 1, rand(6) - 1 do
    keys[pick(rand, ACTIONS)[1]] = gen_lhs(rand)
  end
  if rand(2) == 1 then
    keys.worktree = {}
    for _ = 1, rand(4) - 1 do
      keys.worktree[pick(rand, WORKTREE_IDS)] = gen_lhs(rand)
    end
  end
  return keys
end

---Every enabled binding under `keys`, in g? order then buffer-kind order.
local function oracle_bindings(keys)
  local out = {}
  for _, a in ipairs(ACTIONS) do
    local id, default, kinds, worktree_default = a[1], a[2], a[3], a[4]
    for _, kind in ipairs(kinds) do
      local setting, scope, value, lhs = "keys." .. id, "keys", keys[id], default
      if kind == "worktree" and worktree_default then
        setting, scope, value, lhs = "keys.worktree." .. id, "worktree", (keys.worktree or {})[id], worktree_default
      end
      if value ~= nil then
        lhs = value
      end
      if lhs then
        out[#out + 1] = { kind = kind, setting = setting, scope = scope, user = value ~= nil, lhs = lhs, key = SAME_KEY[lhs] or lhs }
      end
    end
  end
  return out
end

---Every pair of settings that share a key in some buffer kind, as conflicts words it: the earlier
---action first (bindings come in g? order), its lhs quoted, the kinds in buffer-kind order. `reportable`
---unless both are user keys of one scope, which config.parse refuses itself.
---@return table<string, boolean>  each line to whether it is reportable
local function oracle_pairs(keys)
  local binds, by_pair = oracle_bindings(keys), {}
  for i, a in ipairs(binds) do
    for j = i + 1, #binds do
      local b = binds[j]
      if a.kind == b.kind and a.key == b.key then
        local id = a.setting .. "\0" .. b.setting
        by_pair[id] = by_pair[id] or { first = a, second = b, kinds = {}, reportable = not (a.user and b.user and a.scope == b.scope) }
        table.insert(by_pair[id].kinds, a.kind)
      end
    end
  end
  local out = {}
  for _, p in pairs(by_pair) do
    table.sort(p.kinds, function(x, y)
      return KIND_ORDER[x] < KIND_ORDER[y]
    end)
    local function named(b)
      return b.user and b.setting or b.setting .. " (default)"
    end
    local kinds = #p.kinds == 1 and p.kinds[1] or table.concat(p.kinds, ", ", 1, #p.kinds - 1) .. " and " .. p.kinds[#p.kinds]
    local line = ("%s and %s both map %s in %s buffers"):format(named(p.first), named(p.second), vim.inspect(p.first.lhs), kinds)
    out[line] = p.reportable
  end
  return out
end

---True when three or more bindings share a key in one buffer kind.
local function crowded(keys)
  local count = {}
  for _, b in ipairs(oracle_bindings(keys)) do
    local spot = b.kind .. "\0" .. b.key
    count[spot] = (count[spot] or 0) + 1
    if count[spot] >= 3 then
      return true
    end
  end
  return false
end

---The lines as a set, failing on a line named twice.
local function line_set(lines)
  local out = {}
  for _, line in ipairs(lines) do
    eq(nil, out[line], "named twice: " .. line)
    out[line] = true
  end
  return out
end

describe("review_keys clash properties", function()
  it("property: conflicts names exactly the oracle's pairs config.parse leaves to it, each once with every kind where it meets", function()
    local seen = { crowded = 0, clashing = 0, clean = 0 }
    property(gen_keys, function(keys)
      local want = {}
      for line, reportable in pairs(oracle_pairs(keys)) do
        if reportable then
          want[line] = true
        end
      end
      eq(want, line_set(rk().conflicts(rk().SPECS, keys)))
      local tally = crowded(keys) and next(want) and "crowded" or next(want) and "clashing" or "clean"
      seen[tally] = seen[tally] + 1
    end)
    truthy(seen.crowded > 0 and seen.clashing > 0 and seen.clean > 0, "the property saw crowded, clashing and clean tables: " .. vim.inspect(seen))
  end)

  it("property: resolve refuses naming exactly the oracle's pairs, and resolves when there are none", function()
    local prefix = "review_keys: keys that config.parse and conflicts refuse: "
    property(gen_keys, function(keys)
      local want = vim.tbl_map(function()
        return true
      end, oracle_pairs(keys))
      local ok, e = pcall(rk().resolve, rk().SPECS, keys)
      if next(want) == nil then
        truthy(ok, tostring(e))
      else
        truthy(not ok and vim.startswith(e, prefix), tostring(e))
        eq(want, line_set(vim.split(e:sub(#prefix + 1), "; ", { plain = true })))
      end
    end)
  end)
end)
