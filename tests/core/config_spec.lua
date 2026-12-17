-- core/config: the defaults, parse(opts) -> Result<Config>, and view_keys (AD-17, FR-075, FR-076,
-- NFR-022). Every key is remappable or false; an invalid option refuses the whole config with one
-- local_failed error that names every problem, so setup can keep the defaults and say why.

local OVERLAY_DEFAULTS = {
  next_pr = "]p",
  prev_pr = "[p",
  peek = "<leader>rp",
  picker = "<leader>rP",
  toggle_virt_text = "<leader>rv",
  blame_pr = "<leader>rb",
}

local VIEW_DEFAULTS = {
  peek = { next = "<Tab>", prev = "<S-Tab>", yank = "y", open = "o", close = "q", close_alt = "<Esc>" },
  thread = { send = "<C-s>", toggle_resolved = "<C-r>", close = "q" },
  composer = { save = "<C-s>" },
  submit = { next_event = "<Tab>", confirm = "<C-s>", cancel = "q" },
  help = { close = "q" },
  log = { close = "q" },
}

-- The review-tab actions are declared once, in core/review_keys (AD-17): keys takes each of them, and
-- keys.worktree each one with a worktree lhs.
local SPECS = require("lookout.core.review_keys").SPECS

local REVIEW_ACTIONS = vim.tbl_map(function(spec)
  return spec.id
end, SPECS)

local WORKTREE_ACTIONS = vim.tbl_map(
  function(spec)
    return spec.id
  end,
  vim.tbl_filter(function(spec)
    return spec.worktree_lhs ~= nil
  end, SPECS)
)

-- The buffer kinds of the review tab, each one scope of one action per lhs (FR-075).
local BUF_KINDS = { "panel", "object", "worktree", "thread" }

local function config()
  return require("lookout.core.config")
end

---The parsed Config; fails the testcase when parse refused.
local function parsed(opts)
  local r = config().parse(opts)
  truthy(type(r) == "table" and r.ok == true, "parse refused: " .. vim.inspect(r))
  return r.value
end

---The refusal's error; fails the testcase when parse accepted.
local function refused(opts)
  local r = config().parse(opts)
  truthy(type(r) == "table" and r.ok == false, "parse accepted: " .. vim.inspect(r))
  return r.error
end

local function contains(haystack, needle)
  return haystack:find(needle, 1, true) ~= nil
end

describe("config.parse defaults", function()
  it("fills every default from an empty table", function()
    local cfg = parsed({})
    eq(true, cfg.include_drafts)
    eq(200, cfg.max_prs)
    eq(120, cfg.ttl_s)
    eq(150, cfg.debounce_ms)
    eq(true, cfg.virt_text)
    eq({ gh_ms = 30000, fetch_ms = 120000, git_ms = 10000, submit_ms = 60000 }, cfg.timeouts)
    eq({}, cfg.repos)
    eq(require("lookout.core.generated").default_lockfiles(), cfg.generated.lockfiles)
  end)

  it("defaults the overlay keys, the float and view keys, and no review-tab override", function()
    local keys = parsed({}).keys
    for name, lhs in pairs(OVERLAY_DEFAULTS) do
      eq(lhs, keys[name], "keys." .. name)
    end
    eq(VIEW_DEFAULTS, keys.views)
    eq({}, keys.worktree)
    for _, id in ipairs(REVIEW_ACTIONS) do
      eq(nil, keys[id], "review-tab defaults live in core/review_keys, not in keys." .. id)
    end
  end)

  it("treats nil options as an empty table (setup() with no argument)", function()
    eq(parsed({}), parsed(nil))
  end)

  it("gives a fresh Config on every call", function()
    local a, b = parsed({}), parsed({})
    a.keys.views.peek.next = "x"
    table.insert(a.generated.lockfiles, "mine.lock")
    a.timeouts.gh_ms = 1
    eq("<Tab>", b.keys.views.peek.next)
    eq(require("lookout.core.generated").default_lockfiles(), b.generated.lockfiles)
    eq(30000, parsed({}).timeouts.gh_ms)
  end)
end)

describe("config.parse scalars and tables", function()
  it("takes a partial timeouts table over the defaults (NFR-022)", function()
    eq(
      { gh_ms = 1234, fetch_ms = 2345, git_ms = 3456, submit_ms = 60000 },
      parsed({ timeouts = { gh_ms = 1234, fetch_ms = 2345, git_ms = 3456 } }).timeouts
    )
  end)

  it("takes every scalar option", function()
    local cfg = parsed({ include_drafts = false, max_prs = 50, ttl_s = 0, debounce_ms = 0, virt_text = false })
    eq(false, cfg.include_drafts)
    eq(50, cfg.max_prs)
    eq(0, cfg.ttl_s)
    eq(0, cfg.debounce_ms)
    eq(false, cfg.virt_text)
  end)

  it("takes the per-repository override, by toplevel or owner/name, naming a remote or a repository (FR-076)", function()
    local repos = { ["/home/me/src/app"] = "upstream", ["acme/app"] = "acme-forks/app" }
    eq(repos, parsed({ repos = repos }).repos)
  end)

  it("replaces the lockfile list with generated.lockfiles, an empty list included", function()
    eq({ "my.lock", "deps.lock" }, parsed({ generated = { lockfiles = { "my.lock", "deps.lock" } } }).generated.lockfiles)
    eq({}, parsed({ generated = { lockfiles = {} } }).generated.lockfiles)
  end)

  it("never aliases or changes the caller's tables", function()
    local opts = {
      timeouts = { gh_ms = 300 },
      repos = { ["acme/app"] = "upstream" },
      generated = { lockfiles = { "my.lock" } },
      keys = { peek = false, worktree = { comment = "<leader>cc" }, views = { peek = { yank = "Y" } } },
    }
    local before = vim.deepcopy(opts)
    local cfg = parsed(opts)
    eq(before, opts)
    opts.timeouts.gh_ms = 1
    opts.repos["acme/app"] = "origin"
    opts.generated.lockfiles[1] = "other.lock"
    opts.keys.worktree.comment = "x"
    opts.keys.views.peek.yank = "x"
    eq(300, cfg.timeouts.gh_ms)
    eq("upstream", cfg.repos["acme/app"])
    eq({ "my.lock" }, cfg.generated.lockfiles)
    eq("<leader>cc", cfg.keys.worktree.comment)
    eq("Y", cfg.keys.views.peek.yank)
  end)
end)

describe("config.parse keys (FR-075)", function()
  it("remaps or disables every overlay key", function()
    for name in pairs(OVERLAY_DEFAULTS) do
      eq("<leader>x", parsed({ keys = { [name] = "<leader>x" } }).keys[name], "remap " .. name)
      eq(false, parsed({ keys = { [name] = false } }).keys[name], "disable " .. name)
    end
  end)

  it("keeps a remap or false for every review-tab action, and only those the user set", function()
    for _, id in ipairs(REVIEW_ACTIONS) do
      local keys = parsed({ keys = { [id] = "<leader>z" } }).keys
      eq("<leader>z", keys[id], "remap " .. id)
      eq(false, parsed({ keys = { [id] = false } }).keys[id], "disable " .. id)
      for _, other in ipairs(REVIEW_ACTIONS) do
        if other ~= id then
          eq(nil, keys[other], other .. " stays unset beside " .. id)
        end
      end
    end
  end)

  it("takes keys.<id> for every action core/review_keys declares, and keys.worktree.<id> exactly for those with a worktree lhs", function()
    eq(#SPECS, #REVIEW_ACTIONS)
    truthy(#WORKTREE_ACTIONS > 0, "some action has a worktree lhs")
    for i, spec in ipairs(SPECS) do
      eq("<leader>z" .. i, parsed({ keys = { [spec.id] = "<leader>z" .. i } }).keys[spec.id], "keys." .. spec.id)
      local r = config().parse({ keys = { worktree = { [spec.id] = "<leader>w" } } })
      eq(spec.worktree_lhs ~= nil, r.ok, "keys.worktree." .. spec.id .. ": " .. vim.inspect(r.error))
    end
  end)

  it("remaps or disables each worktree-buffer key on its own", function()
    for _, id in ipairs(WORKTREE_ACTIONS) do
      eq({ [id] = "<leader>w" }, parsed({ keys = { worktree = { [id] = "<leader>w" } } }).keys.worktree)
      eq({ [id] = false }, parsed({ keys = { worktree = { [id] = false } } }).keys.worktree)
    end
  end)

  it("remaps or disables every float and view key, keeping the view's other defaults", function()
    for view, actions in pairs(VIEW_DEFAULTS) do
      for action in pairs(actions) do
        local remapped = parsed({ keys = { views = { [view] = { [action] = "<F5>" } } } }).keys.views
        eq(vim.tbl_extend("force", actions, { [action] = "<F5>" }), remapped[view], view .. "." .. action)
        local disabled = parsed({ keys = { views = { [view] = { [action] = false } } } }).keys.views
        eq(false, disabled[view][action], view .. "." .. action .. " disabled")
        for other, defaults in pairs(VIEW_DEFAULTS) do
          if other ~= view then
            eq(defaults, disabled[other], other .. " keeps its defaults")
          end
        end
      end
    end
  end)
end)

describe("config.parse one action per lhs in a scope (FR-075)", function()
  ---Refuses `opts`, naming every path in `paths` and the shared `lhs`.
  local function refuses_shared(opts, paths, lhs)
    local e = refused(opts)
    eq("local_failed", e.kind)
    eq("config", e.op)
    for _, path in ipairs(paths) do
      truthy(contains(e.detail, path), "detail names " .. path .. ": " .. e.detail)
    end
    truthy(contains(e.detail, lhs), "detail names the lhs " .. lhs .. ": " .. e.detail)
    return e
  end

  it("refuses two overlay keys on one lhs", function()
    refuses_shared({ keys = { next_pr = "<leader>x", prev_pr = "<leader>x" } }, { "keys.next_pr", "keys.prev_pr" }, "<leader>x")
  end)

  it("refuses an overlay key remapped onto another overlay key's default", function()
    refuses_shared({ keys = { next_pr = "[p" } }, { "keys.next_pr", "keys.prev_pr" }, "[p")
    refuses_shared({ keys = { blame_pr = "<leader>rp" } }, { "keys.blame_pr", "keys.peek" }, "<leader>rp")
  end)

  it("refuses two keys of one view on one lhs, the view's defaults included, in every view", function()
    refuses_shared({ keys = { views = { peek = { yank = "q" } } } }, { "keys.views.peek.close", "keys.views.peek.yank" }, "q")
    refuses_shared({ keys = { views = { thread = { send = "<F2>", close = "<F2>" } } } }, { "keys.views.thread.close", "keys.views.thread.send" }, "<F2>")
    refuses_shared({ keys = { views = { submit = { cancel = "<Tab>" } } } }, { "keys.views.submit.cancel", "keys.views.submit.next_event" }, "<Tab>")
    for view, actions in pairs(VIEW_DEFAULTS) do
      local names = vim.tbl_keys(actions)
      table.sort(names)
      if #names >= 2 then
        local a, b = names[1], names[2]
        refuses_shared(
          { keys = { views = { [view] = { [a] = actions[b] } } } },
          { ("keys.views.%s.%s"):format(view, a), ("keys.views.%s.%s"):format(view, b) },
          actions[b]
        )
      end
    end
  end)

  it("refuses two worktree-buffer keys on one lhs", function()
    refuses_shared(
      { keys = { worktree = { comment = "<leader>w", toggle_layout = "<leader>w" } } },
      { "keys.worktree.comment", "keys.worktree.toggle_layout" },
      "<leader>w"
    )
  end)

  it("refuses two review-tab actions the user set to one lhs", function()
    refuses_shared({ keys = { next_hunk = "]h", prev_hunk = "]h" } }, { "keys.next_hunk", "keys.prev_hunk" }, "]h")
    refuses_shared({ keys = { close = "Q", copy_notes = "Q" } }, { "keys.close", "keys.copy_notes" }, "Q")
  end)

  it("names every pair once, after the first action holding the lhs, in a stable order", function()
    local opts = { keys = { next_hunk = "x", prev_hunk = "x", refresh = "x", views = { log = { close = 1 } } } }
    local e = refused(opts)
    local _, pairs_named = e.detail:gsub("both map", "")
    eq(2, pairs_named, e.detail)
    truthy(contains(e.detail, "keys.views.log.close"), "the type problem is named too: " .. e.detail)
    eq(e.detail, refused(opts).detail)
  end)

  it("reads key notation as Vim does: names and Ctrl letters without case, <A-> as <M->, modifiers in any order", function()
    refuses_shared({ keys = { views = { peek = { yank = "<esc>" } } } }, { "keys.views.peek.close_alt", "keys.views.peek.yank" }, "<esc>")
    refuses_shared({ keys = { next_pr = "<C-X>", prev_pr = "<c-x>" } }, { "keys.next_pr", "keys.prev_pr" }, "<c-x>")
    refuses_shared({ keys = { next_pr = "<s-TAB>", prev_pr = "<S-Tab>" } }, { "keys.next_pr", "keys.prev_pr" }, "<S-Tab>")
    refuses_shared({ keys = { next_pr = "<C-S-k>", prev_pr = "<S-C-k>" } }, { "keys.next_pr", "keys.prev_pr" }, "<S-C-k>")
    refuses_shared({ keys = { next_pr = "<A-j>", prev_pr = "<M-j>" } }, { "keys.next_pr", "keys.prev_pr" }, "<M-j>")
    refuses_shared({ keys = { next_pr = "<Leader>x", prev_pr = "<leader>x" } }, { "keys.next_pr", "keys.prev_pr" }, "<leader>x")
  end)

  it("keeps keys apart that Vim keeps apart: case outside notation, and a letter under Alt or Shift", function()
    parsed({ keys = { next_pr = "gx", prev_pr = "gX" } })
    parsed({ keys = { next_pr = "<M-x>", prev_pr = "<M-X>" } })
    parsed({ keys = { next_pr = "<leader>x", prev_pr = "<leader>X" } })
    parsed({ keys = { next_pr = "<S-a>", prev_pr = "<S-A>" } })
  end)

  it("accepts any number of disabled keys, swaps, and a default freed by its remap", function()
    parsed({ keys = { next_pr = false, prev_pr = false, peek = false, next_hunk = false, prev_hunk = false } })
    parsed({ keys = { next_pr = "[p", prev_pr = "]p" } })
    parsed({ keys = { views = { peek = { close = false, yank = "q" } } } })
    parsed({ keys = { views = { peek = { close = "x", yank = "q" } } } })
    parsed({ keys = { worktree = { comment = false, suggest = false } } })
  end)

  it("lets one lhs serve keys of different scopes", function()
    parsed({ keys = { peek = "q", views = { peek = { yank = "<leader>rp" } } } })
    parsed({ keys = { next_hunk = "]p", views = { thread = { close = "]p" }, log = { close = "]p" } } } })
    parsed({ keys = { worktree = { comment = "]p" } } })
  end)

  it("refuses a review-tab key on another action's default, naming the default", function()
    local e = refuses_shared({ keys = { next_hunk = "]f" } }, { "keys.next_hunk", "keys.next_file (default)", "both map" }, "]f")
    truthy(contains(e.detail, "panel, object and worktree buffers"), "names where they meet: " .. e.detail)
    refuses_shared({ keys = { refresh = "q" } }, { "keys.refresh", "keys.close (default)" }, "q")
    refuses_shared({ keys = { next_hunk = "<leader>rc" } }, { "keys.next_hunk", "keys.worktree.comment (default)", "worktree buffers" }, "<leader>rc")
  end)

  it("refuses a keys.worktree lhs equal to a keys lhs that binds in worktree buffers", function()
    refuses_shared(
      { keys = { next_hunk = "<leader>x", worktree = { comment = "<leader>x" } } },
      { "keys.next_hunk", "keys.worktree.comment", "worktree buffers" },
      "<leader>x"
    )
    refuses_shared({ keys = { worktree = { suggest = "]c" } } }, { "keys.next_hunk (default)", "keys.worktree.suggest" }, "]c")
  end)

  it("reads key notation as Vim does across the review tab", function()
    refuses_shared({ keys = { refresh = "<cr>" } }, { "keys.refresh", "keys.open (default)" }, "<cr>")
    refuses_shared({ keys = { worktree = { comment = "<LEADER>rS" } } }, { "keys.worktree.comment", "keys.worktree.suggest (default)" }, "<LEADER>rS")
  end)

  it("accepts review-tab keys that never meet in one buffer kind, and defaults freed by a remap or false", function()
    parsed({ keys = { worktree = { comment = "q" } } })
    parsed({ keys = { toggle_layout = "<leader>x", worktree = { toggle_layout = "<leader>x" } } })
    parsed({ keys = { comment = "<leader>rc" } })
    parsed({ keys = { close = false, refresh = "q" } })
    parsed({ keys = { next_hunk = "]f", next_file = "]n" } })
    parsed({ keys = { next_hunk = "[c", prev_hunk = "]c" } })
    parsed({ keys = { worktree = { comment = "<leader>rS", suggest = "<leader>rc" } } })
  end)

  it("names a review-tab clash beside every other problem, in a stable order", function()
    local opts = { max_prs = 0, keys = { next_hunk = "]f", peek = 1, worktree = { comment = "]u" } } }
    local e = refused(opts)
    for _, name in ipairs({ "max_prs", "keys.peek", "keys.next_file (default)", "keys.worktree.comment" }) do
      truthy(contains(e.detail, name), "detail names " .. name .. ": " .. e.detail)
    end
    eq(e.detail, refused(opts).detail)
  end)
end)

describe("config.view_keys", function()
  it("gives each view's default keys", function()
    local cfg = parsed({})
    for view, actions in pairs(VIEW_DEFAULTS) do
      eq(actions, config().view_keys(cfg, view), view)
    end
  end)

  it("drops false entries and keeps remaps", function()
    local cfg = parsed({ keys = { views = { peek = { close_alt = false, yank = "Y" }, help = { close = false } } } })
    eq({ next = "<Tab>", prev = "<S-Tab>", yank = "Y", open = "o", close = "q" }, config().view_keys(cfg, "peek"))
    eq({}, config().view_keys(cfg, "help"))
  end)

  it("gives a table the caller may change without touching the Config", function()
    local cfg = parsed({})
    config().view_keys(cfg, "submit").confirm = "x"
    eq("<C-s>", config().view_keys(cfg, "submit").confirm)
    eq("<C-s>", cfg.keys.views.submit.confirm)
  end)

  it("raises on a view outside the closed set (a caller defect)", function()
    local ok, e = pcall(config().view_keys, parsed({}), "nope")
    eq(false, ok)
    truthy(contains(tostring(e), "nope"), "names the view: " .. tostring(e))
  end)
end)

describe("config.parse refusals", function()
  it("refuses options that are not a table, as one local_failed error", function()
    for _, opts in ipairs({ 42, "keys", true, false }) do
      local e = refused(opts)
      eq("local_failed", e.kind)
      eq("config", e.op)
    end
  end)

  ---Each case: options, then a fragment the problem's detail names.
  local CASES = {
    { { colour = "red" }, "colour" },
    { { keys = { nope = "x" } }, "keys.nope" },
    { { keys = { peek = true } }, "keys.peek" },
    { { keys = { peek = "" } }, "keys.peek" },
    { { keys = { peek = 1 } }, "keys.peek" },
    { { keys = { next_hunk = true } }, "keys.next_hunk" },
    { { keys = { worktree = { next_hunk = "x" } } }, "keys.worktree.next_hunk" },
    { { keys = { worktree = "x" } }, "keys.worktree" },
    { { keys = { views = { nope = {} } } }, "keys.views.nope" },
    { { keys = { views = { peek = { nope = "x" } } } }, "keys.views.peek.nope" },
    { { keys = { views = { peek = { yank = 0 } } } }, "keys.views.peek.yank" },
    { { keys = { views = { composer = "x" } } }, "keys.views.composer" },
    { { keys = "x" }, "keys" },
    { { include_drafts = "yes" }, "include_drafts" },
    { { virt_text = 1 }, "virt_text" },
    { { max_prs = 0 }, "max_prs" },
    { { max_prs = 2.5 }, "max_prs" },
    { { max_prs = math.huge }, "max_prs" },
    { { max_prs = 0 / 0 }, "max_prs" },
    { { max_prs = "200" }, "max_prs" },
    { { ttl_s = -1 }, "ttl_s" },
    { { debounce_ms = -5 }, "debounce_ms" },
    { { timeouts = { gh_ms = 0 } }, "timeouts.gh_ms" },
    { { timeouts = { fetch_ms = -1 } }, "timeouts.fetch_ms" },
    { { timeouts = { git_ms = 1.5 } }, "timeouts.git_ms" },
    { { timeouts = { submit_ms = "60s" } }, "timeouts.submit_ms" },
    { { timeouts = { other_ms = 5 } }, "timeouts.other_ms" },
    { { timeouts = 5 }, "timeouts" },
    { { repos = { ["acme/app"] = "" } }, "repos" },
    { { repos = { ["acme/app"] = 3 } }, "repos" },
    { { repos = { [""] = "upstream" } }, "repos" },
    { { repos = { [1] = "upstream" } }, "repos" },
    { { repos = "upstream" }, "repos" },
    { { generated = { lockfiles = "yarn.lock" } }, "generated.lockfiles" },
    { { generated = { lockfiles = { "yarn.lock", "" } } }, "generated.lockfiles" },
    { { generated = { lockfiles = { a = "yarn.lock" } } }, "generated.lockfiles" },
    { { generated = { other = true } }, "generated.other" },
  }
  for _, case in ipairs(CASES) do
    local opts, names = case[1], case[2]
    it(("refuses %s, naming %s"):format(vim.inspect(opts, { newline = " ", indent = "" }), names), function()
      local e = refused(opts)
      eq("local_failed", e.kind)
      eq("config", e.op)
      truthy(contains(e.detail, names), "detail names " .. names .. ": " .. e.detail)
    end)
  end

  it("names every problem in one error, in a stable order", function()
    local opts = { max_prs = -1, keys = { peek = 1, views = { log = { close = true } } }, zebra = 1 }
    local e = refused(opts)
    for _, name in ipairs({ "max_prs", "keys.peek", "keys.views.log.close", "zebra" }) do
      truthy(contains(e.detail, name), "detail names " .. name .. ": " .. e.detail)
    end
    eq(e.detail, refused(opts).detail)
  end)

  it("describes as one clean lookout line, even with hostile option names and values", function()
    local e = refused({ ["bad\nkey\27[2J"] = 1, keys = { peek = { "\r\n" } }, repos = { ["x\0y"] = "\n" } })
    local line = require("lookout.core.result").describe(e)
    truthy(vim.startswith(line, "lookout: "), line)
    truthy(not line:find("[%z\1-\31\127]"), "no control character: " .. vim.inspect(line))
  end)
end)

-- Properties -------------------------------------------------------------------------------------------

local function pick(rand, list)
  return list[rand(1, #list)]
end

-- Each spelled once: no two of these are one key to Vim, so plain string equality is the oracle's
-- "same lhs" (the notation rules have their own examples above).
local LHS = { "<leader>a", "]x", "[x", "<C-k>", "<F2>", "gq", "Q", "<Tab>", "<Esc>" }

---@param t table
---@return string[]
local function sorted_names(t)
  local names = vim.tbl_keys(t)
  table.sort(names)
  return names
end

local OVERLAY_NAMES = sorted_names(OVERLAY_DEFAULTS)
local VIEW_NAMES = sorted_names(VIEW_DEFAULTS)

---Overrides for one scope: a random subset of `names`, each remapped or disabled, such that no two of
---the scope's keys (`defaults` of the names left out included) share an lhs, nor any key share an lhs of
---`reserved` (nil: none).
---@param names string[]
---@param defaults table<string, string>
---@param reserved table<string, string|false>?
local function gen_scope(rand, names, defaults, reserved)
  local chosen, taken, out = {}, {}, {}
  for _, lhs in pairs(reserved or {}) do
    if lhs then
      taken[lhs] = true
    end
  end
  for _, name in ipairs(names) do
    chosen[name] = rand(1, 3) == 1
    if not chosen[name] and defaults[name] then
      taken[defaults[name]] = true
    end
  end
  local pool = vim.list_extend(vim.deepcopy(LHS), vim.tbl_map(function(name)
    return defaults[name]
  end, sorted_names(defaults)))
  for _, name in ipairs(names) do
    if chosen[name] then
      local free = vim.tbl_filter(function(lhs)
        return not taken[lhs]
      end, pool)
      -- One in four chosen keys is disabled (false), as is one with no lhs left to take.
      local lhs = false
      if rand(1, 4) ~= 1 and #free > 0 then
        lhs = pick(rand, free)
      end
      if lhs then
        taken[lhs] = true
      end
      out[name] = lhs
    end
  end
  return out
end

---Valid options: a random subset of every option, each with a random valid value.
local function gen_options(rand)
  local opts = {}
  local function maybe()
    return rand(1, 3) == 1
  end
  -- No lhs of LHS is a review-tab default; the worktree keys keep off the review-tab keys' lhs, which
  -- bind in worktree buffers too.
  local review = gen_scope(rand, REVIEW_ACTIONS, {})
  local keys = vim.tbl_extend("error", gen_scope(rand, OVERLAY_NAMES, OVERLAY_DEFAULTS), review)
  if maybe() then
    keys.worktree = gen_scope(rand, WORKTREE_ACTIONS, {}, review)
  end
  if maybe() then
    keys.views = {}
    for _, view in ipairs(VIEW_NAMES) do
      if maybe() then
        keys.views[view] = gen_scope(rand, sorted_names(VIEW_DEFAULTS[view]), VIEW_DEFAULTS[view])
      end
    end
  end
  if maybe() then
    opts.keys = keys
  end
  if maybe() then
    opts.include_drafts = rand(1, 2) == 1
  end
  if maybe() then
    opts.virt_text = rand(1, 2) == 1
  end
  if maybe() then
    opts.max_prs = rand(1, 1000)
  end
  if maybe() then
    opts.ttl_s = rand(0, 3600)
  end
  if maybe() then
    opts.debounce_ms = rand(0, 1000)
  end
  if maybe() then
    opts.timeouts = {}
    for _, kind in ipairs({ "gh_ms", "fetch_ms", "git_ms", "submit_ms" }) do
      if maybe() then
        opts.timeouts[kind] = rand(1, 200000)
      end
    end
  end
  if maybe() then
    opts.repos = {}
    for i = 1, rand(0, 3) do
      opts.repos[pick(rand, { "/src/a", "acme/app", "/home/me/x" }) .. i] = pick(rand, { "upstream", "origin", "acme/app" })
    end
  end
  if maybe() then
    local lockfiles = {}
    for i = 1, rand(0, 3) do
      lockfiles[i] = pick(rand, { "a.lock", "b.lock", "yarn.lock" })
    end
    opts.generated = { lockfiles = lockfiles }
  end
  return opts
end

-- A small pool, two review-tab defaults ("q", "]f") and an overlay default ("[p") among it.
local FEW = { "a", "b", "<Tab>", "q", "[p", "]f", false }

---Keys drawn from a small pool, so scopes often repeat an lhs.
local function gen_keys(rand)
  local keys = { worktree = {}, views = {} }
  for _, name in ipairs(vim.list_extend(vim.deepcopy(OVERLAY_NAMES), REVIEW_ACTIONS)) do
    if rand(1, 4) == 1 then
      keys[name] = pick(rand, FEW)
    end
  end
  for _, id in ipairs(WORKTREE_ACTIONS) do
    if rand(1, 2) == 1 then
      keys.worktree[id] = pick(rand, FEW)
    end
  end
  for _, view in ipairs(VIEW_NAMES) do
    keys.views[view] = {}
    for _, action in ipairs(sorted_names(VIEW_DEFAULTS[view])) do
      if rand(1, 2) == 1 then
        keys.views[view][action] = pick(rand, FEW)
      end
    end
  end
  return keys
end

---The lhs of `names` in `given`, a name left out taking its default (nil: none): whether one repeats.
local function repeats(names, given, defaults)
  local seen = {}
  for _, name in ipairs(names) do
    local lhs = given[name]
    if lhs == nil then
      lhs = defaults[name]
    end
    if lhs then
      if seen[lhs] then
        return true
      end
      seen[lhs] = true
    end
  end
  return false
end

---Whether some scope holds one lhs twice: the oracle, from the scopes as AD-17 and FR-075 name them.
---Each review-tab buffer kind is a scope of its own, holding every action that binds there under the
---setting that rules it (keys.worktree.<id> in worktree buffers for an action with a worktree lhs), the
---SPECS defaults included.
local function binds_twice(keys)
  if repeats(OVERLAY_NAMES, keys, OVERLAY_DEFAULTS) or repeats(REVIEW_ACTIONS, keys, {}) then
    return true
  end
  if repeats(WORKTREE_ACTIONS, keys.worktree, {}) then
    return true
  end
  for _, view in ipairs(VIEW_NAMES) do
    if repeats(sorted_names(VIEW_DEFAULTS[view]), keys.views[view], VIEW_DEFAULTS[view]) then
      return true
    end
  end
  for _, kind in ipairs(BUF_KINDS) do
    local names, given, defaults = {}, {}, {}
    for _, spec in ipairs(SPECS) do
      if vim.list_contains(spec.buffers, kind) then
        names[#names + 1] = spec.id
        if kind == "worktree" and spec.worktree_lhs then
          given[spec.id], defaults[spec.id] = keys.worktree[spec.id], spec.worktree_lhs
        else
          given[spec.id], defaults[spec.id] = keys[spec.id], spec.lhs
        end
      end
    end
    if repeats(names, given, defaults) then
      return true
    end
  end
  return false
end

describe("config properties", function()
  it("the scope generator both remaps and disables keys, so the properties see each", function()
    local seen = {}
    property(200, function(rand)
      return gen_scope(rand, OVERLAY_NAMES, OVERLAY_DEFAULTS)
    end, function(scope)
      for _, lhs in pairs(scope) do
        seen[type(lhs)] = true
      end
    end)
    eq({ boolean = true, string = true }, seen)
  end)

  it("property: a Config is a fixed point of parse", function()
    property(gen_options, function(opts)
      local cfg = parsed(opts)
      eq(cfg, parsed(cfg))
    end)
  end)

  it("property: every option given is the option parsed; every option left out is its default", function()
    local defaults = parsed({})
    property(gen_options, function(opts)
      local cfg = parsed(opts)
      for _, name in ipairs({ "include_drafts", "virt_text", "max_prs", "ttl_s", "debounce_ms" }) do
        local want = opts[name]
        if want == nil then
          want = defaults[name]
        end
        eq(want, cfg[name], name)
      end
      eq(vim.tbl_extend("force", defaults.timeouts, opts.timeouts or {}), cfg.timeouts)
      eq(opts.repos or {}, cfg.repos)
      eq(opts.generated and opts.generated.lockfiles or defaults.generated.lockfiles, cfg.generated.lockfiles)
      local keys = opts.keys or {}
      for name, lhs in pairs(OVERLAY_DEFAULTS) do
        local want = keys[name]
        if want == nil then
          want = lhs
        end
        eq(want, cfg.keys[name], "keys." .. name)
      end
      for _, id in ipairs(REVIEW_ACTIONS) do
        eq(keys[id], cfg.keys[id], "keys." .. id)
      end
      eq(keys.worktree or {}, cfg.keys.worktree)
    end)
  end)

  it("property: view_keys is the view's configured keys without the false ones", function()
    property(gen_options, function(opts)
      local cfg = parsed(opts)
      local views = opts.keys and opts.keys.views or {}
      for view, defaults in pairs(VIEW_DEFAULTS) do
        local given = views[view] or {}
        local got = config().view_keys(cfg, view)
        for action, default in pairs(defaults) do
          local lhs = given[action]
          if lhs == nil then
            lhs = default
          end
          eq(lhs or nil, got[action], view .. "." .. action)
        end
        for action, lhs in pairs(got) do
          truthy(defaults[action] ~= nil and type(lhs) == "string", view .. "." .. action .. " is a declared key")
        end
      end
    end)
  end)

  it("property: parse refuses exactly the keys that bind one lhs twice in a scope or a review-tab buffer kind", function()
    property(gen_keys, function(keys)
      local r = config().parse({ keys = keys })
      eq(not binds_twice(keys), r.ok, vim.inspect(r.error))
      if not r.ok then
        truthy(contains(r.error.detail, "both map"), r.error.detail)
      end
    end)
  end)

  it("property: every Config parse accepts resolves its review-tab keys without a clash", function()
    local review_keys = require("lookout.core.review_keys")
    local function clash_free(opts)
      local r = config().parse(opts)
      if r.ok then
        eq({}, review_keys.conflicts(SPECS, r.value.keys))
        local ok, e = pcall(review_keys.resolve, SPECS, r.value.keys)
        truthy(ok, "resolve raised on a parsed Config: " .. tostring(e))
      end
    end
    property(gen_options, clash_free)
    property(function(rand)
      return { keys = gen_keys(rand) }
    end, clash_free)
  end)

  it("property: parse never raises, and refuses exactly the wrong-typed values", function()
    local VALUES = { 0, -1, 1.5, 7, "", "x", true, false, {}, { "x" }, function() end }
    local PATHS = {
      { "max_prs" }, { "ttl_s" }, { "debounce_ms" }, { "include_drafts" }, { "virt_text" },
      { "timeouts", "gh_ms" }, { "timeouts", "submit_ms" }, { "keys", "peek" }, { "keys", "next_hunk" },
      { "keys", "worktree", "comment" }, { "keys", "views", "thread", "send" }, { "generated", "lockfiles" },
      { "repos", "acme/app" }, { "unknown" },
    }
    ---Whether `v` is valid at `path`: the oracle, written per option rather than per parser.
    local function valid(path, v)
      local leaf = path[#path]
      if leaf == "unknown" then
        return false
      elseif leaf == "max_prs" or path[1] == "timeouts" then
        return type(v) == "number" and v >= 1 and v % 1 == 0
      elseif leaf == "ttl_s" or leaf == "debounce_ms" then
        return type(v) == "number" and v >= 0 and v % 1 == 0
      elseif leaf == "include_drafts" or leaf == "virt_text" then
        return type(v) == "boolean"
      elseif leaf == "lockfiles" then
        return type(v) == "table" and (next(v) == nil or vim.deep_equal(v, { "x" }))
      elseif path[1] == "repos" then
        return type(v) == "string" and v ~= ""
      end
      return v == false or (type(v) == "string" and v ~= "")
    end
    property(function(rand)
      return { path = pick(rand, PATHS), value = pick(rand, VALUES), base = gen_options(rand) }
    end, function(case)
      local opts = vim.deepcopy(case.base)
      local at = opts
      for i = 1, #case.path - 1 do
        local k = case.path[i]
        at[k] = type(at[k]) == "table" and at[k] or {}
        at = at[k]
      end
      at[case.path[#case.path]] = case.value
      local ok, r = pcall(config().parse, opts)
      truthy(ok, "parse raised: " .. tostring(r))
      eq(valid(case.path, case.value), r.ok, table.concat(case.path, ".") .. " = " .. vim.inspect(case.value))
    end)
  end)
end)
