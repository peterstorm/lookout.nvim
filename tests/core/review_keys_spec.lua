-- core/review_keys: the one declaration of every review-tab action (AD-17), `resolve` (remaps and
-- false, FR-075), `conflicts` (the clashes config.parse cannot see: with review-tab defaults, and a
-- keys.worktree lhs against a keys lhs in worktree buffers) and `help_lines` (g?, FR-037).

local function rk()
  return require("lookout.core.review_keys")
end

local function config()
  return require("lookout.core.config")
end

local PR_KINDS = { "open_pr", "merged_pr", "closed_pr" }
local NO_PR_KINDS = { "commit", "branch", "since_last_look" }
local TARGET_KINDS = vim.list_extend(vim.deepcopy(PR_KINDS), NO_PR_KINDS)

-- AD-17's table, written out independently of the module.
local DEFAULTS = {
  next_hunk = "]c", prev_hunk = "[c", next_file = "]f", prev_file = "[f", next_unviewed = "]u",
  next_thread = "]t", prev_thread = "[t", thread_peek = "K", goto_worktree = "gF", toggle_layout = "t",
  browse = "gx", help = "g?", submit = "s", refresh = "R", interdiff = "i", caught_up = "D",
  expand_diff = "=", toggle_viewed = "<Space>", open = "<CR>", widen = "<BS>", close = "q", comment = "c",
  suggest = "S", file_comment = "C", copy_notes = "y",
}
local WORKTREE_DEFAULTS = { comment = "<leader>rc", suggest = "<leader>rS", file_comment = "<leader>rC", toggle_layout = "<leader>rt" }
local PANEL_ONLY = { "open", "widen", "expand_diff", "toggle_viewed", "interdiff", "submit", "refresh", "help", "close", "caught_up", "copy_notes" }
local TAB_WIDE = {
  "next_hunk", "prev_hunk", "next_file", "prev_file", "next_unviewed", "next_thread", "prev_thread",
  "thread_peek", "goto_worktree", "browse", "toggle_layout", "comment", "suggest", "file_comment",
}

---Every action id to true.
local function all_registered()
  local out = {}
  for id in pairs(DEFAULTS) do
    out[id] = true
  end
  return out
end

---The resolved keys of one buffer kind: action id -> lhs.
local function bound(resolved, kind)
  local out = {}
  for _, r in ipairs(resolved) do
    if r.buf_kind == kind then
      eq(nil, out[r.spec.id], ("%s bound twice in %s buffers"):format(r.spec.id, kind))
      out[r.spec.id] = r.lhs
    end
  end
  return out
end

local function spec_of(id)
  for _, s in ipairs(rk().SPECS) do
    if s.id == id then
      return s
    end
  end
end

---The error `fn` raises; fails the testcase when it returns.
local function raises(fn)
  local ok, e = pcall(fn)
  truthy(not ok, "expected an error")
  return tostring(e)
end

local function contains(haystack, needle)
  return haystack:find(needle, 1, true) ~= nil
end

---A minimal valid spec list for defect tests.
local function specs_with(extra)
  local list = {
    { id = "next_hunk", lhs = "]c", desc = "next hunk", buffers = { "panel", "object", "worktree" } },
    { id = "comment", lhs = "c", desc = "comment", buffers = { "panel", "object", "worktree" }, worktree_lhs = "<leader>rc" },
  }
  return vim.list_extend(list, extra or {})
end

describe("review_keys.SPECS", function()
  it("declares every review-tab action once, at AD-17's default lhs", function()
    local seen = {}
    for _, s in ipairs(rk().SPECS) do
      eq(nil, seen[s.id], "declared twice: " .. s.id)
      seen[s.id] = true
      eq(DEFAULTS[s.id], s.lhs, s.id)
      truthy(type(s.desc) == "string" and s.desc ~= "", s.id .. " has a description")
    end
    eq(vim.tbl_count(DEFAULTS), #rk().SPECS)
  end)

  it("exports ACTIONS: the action ids in SPECS order", function()
    eq(
      vim.tbl_map(function(s)
        return s.id
      end, rk().SPECS),
      rk().ACTIONS
    )
  end)

  it("binds the panel-only keys in the panel and the tab-wide keys in panel, object and worktree buffers", function()
    for _, id in ipairs(PANEL_ONLY) do
      eq({ "panel" }, spec_of(id).buffers, id)
    end
    for _, id in ipairs(TAB_WIDE) do
      eq({ "panel", "object", "worktree" }, spec_of(id).buffers, id)
    end
    eq(#rk().SPECS, #PANEL_ONLY + #TAB_WIDE)
  end)

  it("gives exactly comment, suggest, file_comment and toggle_layout a <leader>r worktree lhs", function()
    for _, s in ipairs(rk().SPECS) do
      eq(WORKTREE_DEFAULTS[s.id], s.worktree_lhs, s.id)
    end
  end)

  it("limits submit to PRs, interdiff to open PRs, D to catch-ups and y to targets without a PR", function()
    eq(PR_KINDS, spec_of("submit").targets)
    eq({ "open_pr" }, spec_of("interdiff").targets)
    eq({ "since_last_look" }, spec_of("caught_up").targets)
    eq(NO_PR_KINDS, spec_of("copy_notes").targets)
    for _, s in ipairs(rk().SPECS) do
      if not vim.list_contains({ "submit", "interdiff", "caught_up", "copy_notes" }, s.id) then
        eq(nil, s.targets, s.id .. " applies to every target kind")
      end
    end
  end)

  it("ACTIONS is the ReviewActionId alias of types/review.lua", function()
    local here = debug.getinfo(1, "S").source:sub(2)
    local root = vim.fn.fnamemodify(here, ":p:h:h:h")
    local src = table.concat(vim.fn.readfile(root .. "/lua/lookout/types/review.lua"), "\n")
    local alias = src:match("%-%-%-@alias lookout%.ReviewActionId\n(.-)\n\n")
    truthy(alias, "the alias in types/review.lua")
    local declared = {}
    for id in alias:gmatch('"([%w_]+)"') do
      declared[#declared + 1] = id
    end
    local actions = vim.deepcopy(rk().ACTIONS)
    table.sort(declared)
    table.sort(actions)
    eq(declared, actions)
  end)

  it("agrees with core/config: keys takes every action, keys.worktree exactly those with a worktree lhs", function()
    local keys = {}
    for i, id in ipairs(rk().ACTIONS) do
      keys[id] = "<leader>z" .. i
    end
    local r = config().parse({ keys = keys })
    truthy(r.ok, vim.inspect(r.error))
    for id, lhs in pairs(keys) do
      eq(lhs, r.value.keys[id], "keys." .. id)
    end
    for _, s in ipairs(rk().SPECS) do
      local w = config().parse({ keys = { worktree = { [s.id] = "<leader>w" } } })
      eq(s.worktree_lhs ~= nil, w.ok, "keys.worktree." .. s.id .. ": " .. vim.inspect(w.error))
    end
  end)
end)

describe("review_keys.resolve", function()
  it("binds every default: each action in its buffer kinds, the worktree lhs in worktree buffers, nothing in the thread view", function()
    local resolved = rk().resolve(rk().SPECS, {})
    eq(DEFAULTS, bound(resolved, "panel"))
    local object, worktree = {}, {}
    for _, id in ipairs(TAB_WIDE) do
      object[id] = DEFAULTS[id]
      worktree[id] = WORKTREE_DEFAULTS[id] or DEFAULTS[id]
    end
    eq(object, bound(resolved, "object"))
    eq(worktree, bound(resolved, "worktree"))
    eq({}, bound(resolved, "thread"))
  end)

  it("carries each entry's spec", function()
    for _, r in ipairs(rk().resolve(rk().SPECS, {})) do
      eq(spec_of(r.spec.id), r.spec)
    end
  end)

  it("binds a remapped action under its new lhs in every buffer kind it has, and not under the default", function()
    local resolved = rk().resolve(rk().SPECS, { next_hunk = "]h" })
    for _, kind in ipairs({ "panel", "object", "worktree" }) do
      eq("]h", bound(resolved, kind).next_hunk, kind)
    end
    for _, r in ipairs(resolved) do
      truthy(r.lhs ~= "]c", "]c still bound in " .. r.buf_kind)
    end
  end)

  it("leaves an action set to false unbound everywhere", function()
    local resolved = rk().resolve(rk().SPECS, { help = false, next_hunk = false })
    for _, r in ipairs(resolved) do
      truthy(r.spec.id ~= "help" and r.spec.id ~= "next_hunk", r.spec.id .. " bound in " .. r.buf_kind)
    end
  end)

  it("keys.<id> of a worktree action remaps panel and object buffers only; keys.worktree.<id> the worktree buffers only", function()
    local resolved = rk().resolve(rk().SPECS, { comment = "<leader>kc", worktree = { suggest = "<leader>wS", toggle_layout = false } })
    eq("<leader>kc", bound(resolved, "panel").comment)
    eq("<leader>kc", bound(resolved, "object").comment)
    eq("<leader>rc", bound(resolved, "worktree").comment, "keys.comment leaves the worktree lhs")
    eq("S", bound(resolved, "object").suggest, "keys.worktree.suggest leaves the bare S")
    eq("<leader>wS", bound(resolved, "worktree").suggest)
    eq("t", bound(resolved, "object").toggle_layout)
    eq(nil, bound(resolved, "worktree").toggle_layout, "keys.worktree.toggle_layout = false")
  end)

  it("keys.<id> = false of a worktree action leaves its worktree lhs bound", function()
    local resolved = rk().resolve(rk().SPECS, { comment = false })
    eq(nil, bound(resolved, "panel").comment)
    eq("<leader>rc", bound(resolved, "worktree").comment)
  end)

  it("reads only the action ids of a parsed KeysConfig: overlay keys and views are not review-tab keys", function()
    local keys = assert(config().parse({ keys = { next_file = "]n" } }).value).keys
    local resolved = rk().resolve(rk().SPECS, keys)
    local want = vim.deepcopy(DEFAULTS)
    want.next_file = "]n"
    eq(want, bound(resolved, "panel"))
  end)

  it("refuses a spec with a worktree lhs but no worktree buffer", function()
    local e = raises(function()
      rk().resolve(specs_with({ { id = "help", lhs = "g?", desc = "help", buffers = { "panel" }, worktree_lhs = "<leader>r?" } }), {})
    end)
    truthy(contains(e, "help") and contains(e, "worktree"), e)
  end)

  it("refuses an action id named worktree: keys.worktree is the worktree-buffer table", function()
    local e = raises(function()
      rk().resolve(specs_with({ { id = "worktree", lhs = "W", desc = "w", buffers = { "panel" } } }), {})
    end)
    truthy(contains(e, "worktree"), e)
  end)

  it("refuses an action declared twice, an unknown buffer or target kind, an empty kind list and an empty lhs, naming the spec and its defect", function()
    -- Each defective spec is the third in the list; `names` are what its refusal must say: the spec
    -- (its position and id) and the field or rule it breaks.
    local defects = {
      { spec = { id = "next_hunk", lhs = "]h", desc = "again", buffers = { "panel" } }, names = { "spec 3 (next_hunk)", "declared twice" } },
      { spec = { id = "help", lhs = "g?", desc = "help", buffers = { "float" } }, names = { "spec 3 (help)", "buffers" } },
      { spec = { id = "help", lhs = "g?", desc = "help", buffers = {} }, names = { "spec 3 (help)", "buffers" } },
      { spec = { id = "help", lhs = "g?", desc = "help", buffers = { "panel" }, targets = { "tag" } }, names = { "spec 3 (help)", "targets" } },
      { spec = { id = "help", lhs = "g?", desc = "help", buffers = { "panel" }, targets = {} }, names = { "spec 3 (help)", "targets" } },
      { spec = { id = "help", lhs = "", desc = "help", buffers = { "panel" } }, names = { "spec 3 (help)", "lhs" } },
      { spec = { id = "help", lhs = "g?", desc = "", buffers = { "panel" } }, names = { "spec 3 (help)", "desc" } },
      {
        spec = { id = "help", lhs = "g?", desc = "help", buffers = { "panel", "worktree" }, worktree_lhs = "" },
        names = { "spec 3 (help)", "worktree lhs" },
      },
    }
    for _, d in ipairs(defects) do
      local e = raises(function()
        rk().resolve(specs_with({ d.spec }), {})
      end)
      for _, name in ipairs(d.names) do
        truthy(contains(e, name), ("%s: %q does not name %q"):format(vim.inspect(d.spec), e, name))
      end
    end
  end)

  it("names a buffers defect as buffers and a targets defect as targets, not the other", function()
    local buffers = raises(function()
      rk().resolve(specs_with({ { id = "help", lhs = "g?", desc = "help", buffers = { "float" }, targets = { "tag" } } }), {})
    end)
    truthy(contains(buffers, "buffers") and not contains(buffers, "targets"), buffers)
    local targets = raises(function()
      rk().resolve(specs_with({ { id = "help", lhs = "g?", desc = "help", buffers = { "panel" }, targets = { "tag" } } }), {})
    end)
    truthy(contains(targets, "targets") and not contains(targets, "buffers"), targets)
  end)

  it("refuses specs whose defaults share an lhs in a buffer kind, in any notation", function()
    local e = raises(function()
      rk().resolve(specs_with({ { id = "help", lhs = "]C", desc = "help", buffers = { "panel" } }, { id = "open", lhs = "<cr>", desc = "o", buffers = { "panel" } }, { id = "widen", lhs = "<CR>", desc = "w", buffers = { "panel" } } }), {})
    end)
    truthy(contains(e, "open") and contains(e, "widen"), e)
  end)

  it("refuses a keys.worktree entry for an action without a worktree lhs", function()
    local e = raises(function()
      rk().resolve(rk().SPECS, { worktree = { next_hunk = "]h" } })
    end)
    truthy(contains(e, "keys.worktree.next_hunk"), e)
  end)

  it("raises on a clash a parsed Config cannot hold, naming both settings", function()
    local e = raises(function()
      rk().resolve(rk().SPECS, { next_hunk = "]f" })
    end)
    truthy(contains(e, "keys.next_hunk") and contains(e, "keys.next_file"), e)
  end)
end)

describe("review_keys.conflicts", function()
  it("finds none in the defaults", function()
    eq({}, rk().conflicts(rk().SPECS, {}))
  end)

  it("names a user lhs that another action's default holds, and the buffer kinds where they meet", function()
    eq(
      { 'keys.next_hunk and keys.next_file (default) both map "]f" in panel, object and worktree buffers' },
      rk().conflicts(rk().SPECS, { next_hunk = "]f" })
    )
  end)

  it("reads key notation as Vim does: <cr> is <CR>", function()
    eq({ 'keys.toggle_viewed and keys.open (default) both map "<cr>" in panel buffers' }, rk().conflicts(rk().SPECS, { toggle_viewed = "<cr>" }))
  end)

  it("names a keys.worktree lhs equal to a keys lhs that also binds in worktree buffers", function()
    eq(
      { 'keys.next_hunk and keys.worktree.comment both map "<leader>h" in worktree buffers' },
      rk().conflicts(rk().SPECS, { next_hunk = "<leader>h", worktree = { comment = "<leader>h" } })
    )
  end)

  it("names a keys.worktree lhs equal to a default of the worktree buffers", function()
    eq(
      { 'keys.prev_hunk (default) and keys.worktree.suggest both map "[c" in worktree buffers' },
      rk().conflicts(rk().SPECS, { worktree = { suggest = "[c" } })
    )
  end)

  it("lets a keys lhs of a worktree action equal a keys.worktree lhs: they never meet in one buffer", function()
    eq({}, rk().conflicts(rk().SPECS, { comment = "<leader>h", worktree = { suggest = "<leader>h" } }))
  end)

  it("lets a bare key the worktree buffers no longer bind go to another action there", function()
    eq({}, rk().conflicts(rk().SPECS, { worktree = { comment = "c" } }))
  end)

  it("lets keys swap or free a default", function()
    eq({}, rk().conflicts(rk().SPECS, { next_hunk = "]f", next_file = "]c" }))
    eq({}, rk().conflicts(rk().SPECS, { next_hunk = "]f", next_file = false }))
  end)

  it("leaves two user keys of one scope to config.parse, which refuses them", function()
    local keys = { next_hunk = "x", prev_hunk = "x" }
    eq({}, rk().conflicts(rk().SPECS, keys))
    eq(false, config().parse({ keys = keys }).ok)
    local worktree = { worktree = { comment = "x", suggest = "x" } }
    eq({}, rk().conflicts(rk().SPECS, worktree))
    eq(false, config().parse({ keys = worktree }).ok)
  end)

  it("refuses spec defects as resolve does, with resolve's message", function()
    local defective = specs_with({ { id = "worktree", lhs = "W", desc = "w", buffers = { "panel" } } })
    local e = raises(function()
      rk().conflicts(defective, {})
    end)
    truthy(contains(e, "spec 3 (worktree)") and contains(e, "keys.worktree"), e)
    eq(
      raises(function()
        rk().resolve(defective, {})
      end),
      e
    )
  end)
end)

-- Remap tables drawn from a small pool so that clashes, notation variants, swaps and false are common.
local POOL = {
  "]c", "[c", "]f", "[f", "]u", "]t", "K", "gF", "t", "gx", "g?", "s", "R", "i", "D", "=", "<Space>", "<space>",
  "<CR>", "<cr>", "<BS>", "q", "c", "S", "C", "y", "<leader>rc", "<Leader>rc", "<leader>rS", "<leader>rt",
  "]h", "<leader>h", "x", "<C-x>", "<c-X>",
}
local WORKTREE_IDS = { "comment", "suggest", "file_comment", "toggle_layout" }

local function pick(rand, list)
  return list[rand(#list)]
end

---false or an lhs from the pool.
local function gen_lhs(rand)
  return rand(5) == 1 and false or pick(rand, POOL)
end

---A remap table setting a few actions (0 to 4) and, half the time, a few worktree keys (0 to 2): few
---enough that many tables are clean, so the properties guarded on a clean table are not vacuous.
local function gen_keys(rand)
  local keys = {}
  for _ = 1, rand(5) - 1 do
    keys[pick(rand, rk().ACTIONS)] = gen_lhs(rand)
  end
  if rand(2) == 1 then
    keys.worktree = {}
    for _ = 1, rand(3) - 1 do
      keys.worktree[pick(rand, WORKTREE_IDS)] = gen_lhs(rand)
    end
  end
  return keys
end

---True when two entries of one buffer kind map one key sequence.
local function shares_lhs(resolved)
  local seen = {}
  for _, r in ipairs(resolved) do
    local k = r.buf_kind .. "\0" .. rk().key_sequence(r.lhs)
    if seen[k] then
      return true
    end
    seen[k] = true
  end
  return false
end

-- An independent clash oracle, worked out from AD-17's tables above rather than from the module: every
-- binding of every action in every buffer kind, compared pairwise.

---The spellings in POOL that Vim reads as another one, to that one.
local SAME_KEY = { ["<space>"] = "<Space>", ["<cr>"] = "<CR>", ["<Leader>rc"] = "<leader>rc", ["<c-X>"] = "<C-x>" }

---A POOL or default lhs as the one spelling of its key.
local function same_key(lhs)
  return SAME_KEY[lhs] or lhs
end

---Every enabled binding under the raw remap table `keys`: the setting that rules each action in each
---buffer kind it binds in (keys.worktree.<id> in worktree buffers for an action with a worktree default),
---whether the user set it, and its key.
local function oracle_bindings(keys)
  local out = {}
  for id, default in pairs(DEFAULTS) do
    for _, kind in ipairs(vim.list_contains(TAB_WIDE, id) and { "panel", "object", "worktree" } or { "panel" }) do
      local scope, value, lhs = "keys", keys[id], default
      if kind == "worktree" and WORKTREE_DEFAULTS[id] then
        scope, value, lhs = "worktree", (keys.worktree or {})[id], WORKTREE_DEFAULTS[id]
      end
      if value ~= nil then
        lhs = value
      end
      if lhs then
        local setting = scope == "worktree" and "keys.worktree." .. id or "keys." .. id
        out[#out + 1] = { kind = kind, setting = setting, scope = scope, user = value ~= nil, key = same_key(lhs) }
      end
    end
  end
  return out
end

---Every two bindings that share a key in one buffer kind. `reportable` unless both are user keys of one
---scope, which config.parse refuses itself and conflicts leaves to it.
local function oracle_clashes(keys)
  local binds, out = oracle_bindings(keys), {}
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
local function named(binding)
  return binding.user and binding.setting or binding.setting .. " (default)"
end

---Two named settings meeting on a key in a buffer kind, as one string: the settings sorted.
local function spot(kind, key, x, y)
  local settings = { x, y }
  table.sort(settings)
  return table.concat({ kind, key, settings[1], settings[2] }, "\0")
end

---Every spot of the oracle's clashes, or only of those config.parse leaves to conflicts, to true.
local function oracle_spots(clashes, reportable_only)
  local out = {}
  for _, c in ipairs(clashes) do
    if c.reportable or not reportable_only then
      out[spot(c.kind, c.key, named(c.a), named(c.b))] = true
    end
  end
  return out
end

---Every spot `problems` names, to true: each problem worded as config.parse words its problems, naming
---two settings, the key they both map and every buffer kind where they meet. Fails the testcase on a
---problem worded otherwise or a pair of settings named twice.
local function named_spots(problems)
  local out, named_pairs = {}, {}
  for _, line in ipairs(problems) do
    local first, second, quoted, kinds = line:match('^(.-) and (.-) both map "(.-)" in (.-) buffers$')
    truthy(first, "worded as config.parse's problems: " .. line)
    local pair = spot("", "", first, second)
    eq(nil, named_pairs[pair], "pair named twice: " .. line)
    named_pairs[pair] = true
    for _, kind in ipairs(vim.split((kinds:gsub(" and ", ", ")), ", ", { plain = true })) do
      out[spot(kind, same_key(quoted), first, second)] = true
    end
  end
  return out
end

describe("review_keys properties", function()
  it("property: a remap table config.parse accepts with no conflicts resolves with no two actions on one lhs in a buffer kind", function()
    property(gen_keys, function(keys)
      local parsed = config().parse({ keys = keys })
      if parsed.ok and #rk().conflicts(rk().SPECS, parsed.value.keys) == 0 then
        local resolved = rk().resolve(rk().SPECS, parsed.value.keys)
        eq(false, shares_lhs(resolved))
      end
    end)
  end)

  it("property: on a raw remap table, conflicts names only real clashes config.parse leaves to it, and every key they share", function()
    local seen = { clashing = 0, clean = 0 }
    property(gen_keys, function(keys)
      local reported = named_spots(rk().conflicts(rk().SPECS, keys))
      eq(oracle_spots(oracle_clashes(keys), true), reported, "exactly the clashes config.parse leaves to conflicts, each pair of settings where it meets")
      local key = next(reported) and "clashing" or "clean"
      seen[key] = seen[key] + 1
    end)
    truthy(seen.clashing > 0 and seen.clean > 0, "the property saw clean and clashing tables: " .. vim.inspect(seen))
  end)

  it("property: on a raw remap table, resolve raises exactly when conflicts is non-empty or two user keys of one scope clash, naming every clash", function()
    local seen = { raised = 0, resolved = 0 }
    property(gen_keys, function(keys)
      local clashes = oracle_clashes(keys)
      local scope_clash = vim.iter(clashes):any(function(c)
        return not c.reportable
      end)
      local ok, err = pcall(rk().resolve, rk().SPECS, keys)
      local raised = not ok
      eq(#clashes > 0, raised, "resolve raises exactly on a clash")
      if raised then
        local listed = tostring(err):match("^review_keys: keys that config%.parse and conflicts refuse: (.+)$")
        truthy(listed, "the clash error, not another: " .. tostring(err))
        eq(oracle_spots(clashes, false), named_spots(vim.split(listed, "; ", { plain = true })), "the clash error names every clash: " .. listed)
      end
      if not scope_clash then
        eq(#rk().conflicts(rk().SPECS, keys) > 0, raised, "without a clash config.parse refuses itself, resolve raises exactly when conflicts is non-empty")
      end
      local key = raised and "raised" or "resolved"
      seen[key] = seen[key] + 1
    end)
    truthy(seen.raised > 0 and seen.resolved > 0, "the property saw resolve raise and succeed: " .. vim.inspect(seen))
  end)

  it("property: every action binds in exactly its own buffer kinds, under the setting that rules there", function()
    property(gen_keys, function(keys)
      local ok = pcall(rk().resolve, rk().SPECS, keys)
      if not ok then
        return
      end
      local resolved = rk().resolve(rk().SPECS, keys)
      for _, kind in ipairs({ "panel", "object", "worktree", "thread" }) do
        local got = bound(resolved, kind)
        for _, s in ipairs(rk().SPECS) do
          local want = nil
          if vim.list_contains(s.buffers, kind) then
            local setting = keys[s.id]
            local default = s.lhs
            if kind == "worktree" and s.worktree_lhs then
              setting, default = (keys.worktree or {})[s.id], s.worktree_lhs
            end
            if setting == nil then
              want = default
            else
              want = setting or nil
            end
          end
          eq(want, got[s.id], ("%s in %s buffers"):format(s.id, kind))
        end
      end
    end)
  end)

  it("property: key_sequence agrees with config.parse on which two lhs are one key", function()
    property(function(rand)
      return { a = pick(rand, POOL), b = pick(rand, POOL) }
    end, function(case)
      local r = config().parse({ keys = { next_pr = case.a, prev_pr = case.b } })
      eq(rk().key_sequence(case.a) ~= rk().key_sequence(case.b), r.ok, vim.inspect(r.error))
    end)
  end)
end)

describe("review_keys.help_lines", function()
  ---The line listing `lhs`: `lhs`, whitespace, then the rest.
  local function line_of(lines, lhs)
    for _, l in ipairs(lines) do
      if l:match("^%s*" .. vim.pesc(lhs) .. "%s") then
        return l
      end
    end
  end

  it("lists every registered action that applies to the target, lhs first then its description", function()
    local lines = rk().help_lines(rk().resolve(rk().SPECS, {}), all_registered(), "open_pr")
    for _, id in ipairs(vim.list_extend(vim.deepcopy(TAB_WIDE), PANEL_ONLY)) do
      local s = spec_of(id)
      local listed = line_of(lines, s.lhs)
      if vim.list_contains({ "caught_up", "copy_notes" }, id) then
        eq(nil, listed, id .. " does not apply to an open PR")
      else
        truthy(listed and contains(listed, s.desc), id .. ":\n" .. table.concat(lines, "\n"))
      end
    end
  end)

  it("lists D only on a catch-up, y only without a PR, s only on PRs and i only on open PRs", function()
    local resolved, registered = rk().resolve(rk().SPECS, {}), all_registered()
    local function listed(kind, lhs)
      return line_of(rk().help_lines(resolved, registered, kind), lhs) ~= nil
    end
    for _, kind in ipairs(TARGET_KINDS) do
      eq(kind == "since_last_look", listed(kind, "D"), "D on " .. kind)
      eq(vim.list_contains(NO_PR_KINDS, kind), listed(kind, "y"), "y on " .. kind)
      eq(vim.list_contains(PR_KINDS, kind), listed(kind, "s"), "s on " .. kind)
      eq(kind == "open_pr", listed(kind, "i"), "i on " .. kind)
      truthy(listed(kind, "]c"), "]c on " .. kind)
    end
  end)

  it("leaves out an action without a handler", function()
    local registered = all_registered()
    registered.submit = nil
    local lines = rk().help_lines(rk().resolve(rk().SPECS, {}), registered, "open_pr")
    eq(nil, line_of(lines, "s"))
    truthy(line_of(lines, "R"), "R listed")
  end)

  it("lists a remapped key under its new lhs, and a disabled one not at all", function()
    local lines = rk().help_lines(rk().resolve(rk().SPECS, { next_hunk = "]h", help = false }), all_registered(), "open_pr")
    truthy(line_of(lines, "]h"), "]h listed")
    eq(nil, line_of(lines, "]c"), "]c not listed")
    eq(nil, line_of(lines, "g?"), "g? not listed")
  end)

  it("lists an action with another lhs in editable files once per lhs, naming where each binds", function()
    local lines = rk().help_lines(rk().resolve(rk().SPECS, {}), all_registered(), "open_pr")
    local bare, leader = line_of(lines, "c"), line_of(lines, "<leader>rc")
    truthy(bare and contains(bare, spec_of("comment").desc) and contains(bare, "(panel, snapshot files)"), tostring(bare))
    truthy(leader and contains(leader, spec_of("comment").desc) and contains(leader, "(editable files)"), tostring(leader))
    local next_hunk = assert(line_of(lines, "]c"))
    eq(nil, next_hunk:find("%("), "an action with one lhs everywhere names no buffer kinds: " .. next_hunk)
  end)

  it("lists each action and lhs once, in SPECS order, descriptions aligned in one column", function()
    local lines = rk().help_lines(rk().resolve(rk().SPECS, {}), all_registered(), "since_last_look")
    local col
    local order = {}
    for _, l in ipairs(lines) do
      local lhs, gap = l:match("^(%S+)(%s+)")
      truthy(lhs, "an lhs first: " .. l)
      col = col or #lhs + #gap
      eq(col, #lhs + #gap, "aligned: " .. l)
      order[#order + 1] = lhs
    end
    eq(#order, #vim.fn.uniq(vim.fn.sort(vim.deepcopy(order))), "each lhs once")
    eq("]c", order[1])
  end)

  it("lists nothing when nothing is registered", function()
    eq({}, rk().help_lines(rk().resolve(rk().SPECS, {}), {}, "open_pr"))
  end)

  it("refuses a target kind outside the closed set", function()
    raises(function()
      rk().help_lines(rk().resolve(rk().SPECS, {}), all_registered(), "tag")
    end)
  end)

  it("property: every line is a resolved, registered, applicable key, and every such key has its line", function()
    property(function(rand)
      local registered = {}
      for id in pairs(DEFAULTS) do
        if rand(3) > 1 then
          registered[id] = true
        end
      end
      return { keys = gen_keys(rand), registered = registered, kind = pick(rand, TARGET_KINDS) }
    end, function(case)
      local ok, resolved = pcall(rk().resolve, rk().SPECS, case.keys)
      if not ok then
        return
      end
      local lines = rk().help_lines(resolved, case.registered, case.kind)
      local want = {}
      for _, r in ipairs(resolved) do
        if case.registered[r.spec.id] and rk().applies(r.spec, case.kind) then
          want[rk().key_sequence(r.lhs) .. "\0" .. r.spec.desc] = true
        end
      end
      local got = {}
      for _, l in ipairs(lines) do
        local lhs, desc = l:match("^(%S+)%s+(.-)$")
        desc = desc:gsub(" %b()$", "")
        local key = rk().key_sequence(lhs) .. "\0" .. desc
        eq(nil, got[key], "listed twice: " .. l)
        got[key] = true
      end
      eq(want, got)
    end)
  end)
end)
