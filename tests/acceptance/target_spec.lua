-- CT-4 acceptance: review targets and repository choice (AS-023; FR-010, FR-020 to FR-024, FR-076).
-- Production path only (AD-15): each case calls the real `setup` (lua/lookout/init.lua), runs
-- `:Review <args>` through Neovim's command dispatcher (nvim_cmd), presses telescope's prompt keys
-- through Neovim's input (nvim_feedkeys, mappings applied) and runs the real event loop (vim.wait). It
-- observes the tab that opens (or not), the panel's lines, the captured vim.notify and vim.ui.select,
-- the stand-in gh's call log and the repository's refs and worktrees.
--
-- The world is CT-5's (support/review_world.lua): main checked out, PR #142 "Refactor auth" by alice
-- (feature/auth -> main) in the bare origin, `origin` reading as https://github.com/lookout/demo.git.
-- The panel format is CT-5's (review_panel_spec.lua): line 1 `#<n> <title>` for a PR, line 2 its byline.
-- The wire this file fixes is types/target.lua's: repository-scoped GraphQL reads carry the chosen
-- repository as the variables `owner` and `name`; PR detail is `LookoutPrDetail`; an index node requests
-- the viewer's review through reviewRequests (and viewerLatestReviewRequest); the fork parent comes from
-- `gh repo view --json parent`. A failure is checked against CT-10's line for it (core/result.lua's
-- describe), never against wording copied here.

local world = require("support.world")
local gh = require("support.gh")
local rw = require("acceptance.support.review_world")

local WAIT = world.WAIT_MS
local OPS = rw.OPS
local T0 = 1765497600 -- 2025-12-12T00:00:00Z: the pick scenarios' updatedAt values count up from here
local HEADER_340 = "showing 200 of 340 open PRs"
local USAGE_WORDS = { "since", "pick", "worktree", "refresh", "close", "done" }
local BAD_GATEWAY = "HTTP 502: Bad Gateway (https://api.github.com/graphql)\n"
local FR020_KINDS = { "branch", "closed_pr", "commit", "merged_pr", "open_pr", "since_last_look" }

-- Seams ---------------------------------------------------------------------------------------------------

---The real setup (lua/lookout/init.lua): real ports and wiring, no overrides.
local function setup(opts)
  require("lookout").setup(opts)
end

---`:Review <args>` through Neovim's command dispatcher.
local function review(...)
  vim.api.nvim_cmd({ cmd = "Review", args = { ... } }, {})
end

---Keys through Neovim's input queue, mappings applied ("mx": remap, execute now).
local function press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

---Runs the event loop until pred() holds, or fails naming `what` (and `detail()`, when given).
local function wait_for(what, pred, detail)
  if not vim.wait(WAIT, pred, 10) then
    error(("timed out waiting for %s%s"):format(what, detail and (":\n" .. detail()) or ""), 2)
  end
end

---Runs the event loop for `ms`, letting anything that should not happen happen.
local function settle(ms)
  vim.wait(ms or 300, function()
    return false
  end, 10)
end

-- The world -------------------------------------------------------------------------------------------------

local iso = rw.iso

local function contains(text, needle)
  return text:find(needle, 1, true) ~= nil
end

---@class target_spec.Start
---@field before fun(w: review_world.World)?   adjusts the model and the repository before serving
---@field checkout table?                       w:checkout(opts): the PR's branch checked out
---@field serve (fun(w: review_world.World): review_world.ServeOpts)?   the stand-in's answers (nil: the world's)
---@field deps boolean?                         telescope loaded (use_deps) before setup

---A fresh world: the model adjusted, the stand-in gh served, Neovim in the repository, lookout set up
---with the world's options (its `repos` override included; the FR-076 cases set lookout up themselves).
---@param o target_spec.Start?
---@return review_world.World
local function start(o)
  o = o or {}
  local w = rw.new()
  if o.checkout then
    w:checkout(o.checkout)
  end
  if o.before then
    o.before(w)
  end
  w:serve(o.serve and o.serve(w) or nil)
  w:enter()
  if o.deps then
    world.use_deps({ "plenary.nvim", "telescope.nvim" })
    -- The user's telescope config: the first entry on top, so <Down> selects the second entry whatever
    -- height a headless results window reports.
    require("telescope").setup({ defaults = { sorting_strategy = "ascending" } })
  end
  setup(w:setup_opts())
  return w
end

---origin/HEAD names main, as a clone's does (the default branch, FR-021).
local function set_origin_head(w)
  w.repo:git({ "remote", "set-head", "origin", "main" })
end

---The catch-up start point of main (refs/lookout/last-look/main) at main's first commit.
local function set_last_look(w)
  w.repo:git({ "update-ref", "refs/lookout/last-look/main", w.initial })
end

---main gains a merge as GitHub's merge button makes one, "Merge pull request #7 from lookout/topic", of a
---one-commit branch topic: a recent merge a first catch-up can start from.
local function merge_on_main(w)
  local r = w.repo
  r:checkout("topic", { create = true })
  r:commit({ ["src/topic.lua"] = "local topic = 1\n" }, "Add topic")
  r:checkout("main")
  r:git({ "merge", "-q", "--no-ff", "--no-edit", "-m", "Merge pull request #7 from lookout/topic", "topic" })
  r:git({ "branch", "-q", "-d", "topic" })
end

---Every refs/lookout/last-look/* ref.
local function last_look_refs(w)
  return vim.split(vim.trim(w.repo:query({ "for-each-ref", "--format=%(refname)", "refs/lookout/last-look/" })), "\n", { trimempty = true })
end

---A remote `name` that reads as https://github.com/<slug>.git and fetches from a local bare repository
---holding main.
local function add_github_remote(w, name, slug)
  local path = w.repo:add_remote(name)
  w.repo:push("main", name)
  local url = ("https://github.com/%s.git"):format(slug)
  w.repo:git({ "remote", "set-url", name, url })
  w.repo:git({ "config", ("url.%s.insteadOf"):format(path), url })
end

-- Observations --------------------------------------------------------------------------------------------

---The current tab's panel text, or nil when it has no lookout panel.
local function panel_text()
  if rw.panel() == nil then
    return nil
  end
  return table.concat(rw.panel_lines(), "\n")
end

---Waits until the current tab's panel satisfies pred(text, lines); returns its lines.
local function wait_panel(what, pred)
  wait_for(what, function()
    local text = panel_text()
    return text ~= nil and pred(text, rw.panel_lines())
  end, function()
    return ("panel:\n%s\nnotifications: %s"):format(panel_text() or "(none)", vim.inspect(world.notifications()))
  end)
  return rw.panel_lines()
end

---Waits for #142's open-PR panel; returns its lines.
local function wait_pr_panel()
  return wait_panel("the review panel of #142", function(_, lines)
    return lines[1] == "#142 Refactor auth" and rw.section(lines, "Files") ~= nil
  end)
end

---The `number` variable of every PR-detail query, in order.
local function detail_numbers()
  local out = {}
  for _, c in ipairs(gh.calls()) do
    if c.operationName == OPS.detail then
      out[#out + 1] = c.variables and c.variables[rw.NUMBER_VAR]
    end
  end
  return out
end

---<CR> on a file's panel line; waits until the pane shows it. Returns the pane's buffer.
local function open_file(path)
  rw.focus_file(path)
  press("<CR>")
  wait_for("the pane to show " .. path, function()
    local _, buf = rw.pane()
    return buf ~= nil and vim.endswith(vim.api.nvim_buf_get_name(buf), "/" .. path)
  end)
  local _, buf = rw.pane()
  return assert(buf)
end

---Waits for exactly one message and returns it (after letting a second one arrive).
local function one_message()
  wait_for("a message", function()
    return #world.notifications() > 0
  end)
  settle()
  local notes = world.notifications()
  eq(1, #notes, "exactly one message: " .. vim.inspect(notes))
  return tostring(notes[1].msg)
end

---CT-10's line for an error (core/result.lua's describe).
local function line_of(e)
  return require("lookout.core.result").describe(e)
end

---True when `msg` is CT-10's line for `e`, whose `op` (when the error has one) and `detail` may be any
---text: the error's own fields fix the rest of the line.
local function is_line_of(msg, e)
  local line = line_of(vim.tbl_extend("force", e, { op = e.op or "OPMARK", detail = "DETAILMARK" }))
  local pat = vim.pesc(line):gsub("OPMARK", ".-"):gsub("DETAILMARK", ".-")
  return msg:match("^" .. pat .. "$") ~= nil
end

---True when `msg` is the line of fetch_failed{ from = "github", op = op } with any detail (any op when
---`op` is nil).
local function is_github_fetch_failed(msg, op)
  return is_line_of(msg, { kind = "fetch_failed", from = "github", op = op })
end

---True when `msg` is the line of local_failed{ op = op } with any detail (any op when `op` is nil).
local function is_local_failed(msg, op)
  return is_line_of(msg, { kind = "local_failed", op = op })
end

---Waits for the vim.ui.select stand-in to be called once; returns that call.
---@return lookout.test.Select
local function wait_select()
  wait_for("vim.ui.select", function()
    return #world.selects() > 0
  end, function()
    return "notifications: " .. vim.inspect(world.notifications())
  end)
  return world.selects()[1]
end

---The PR number an item of a pick shows (`#<n> …`), through the picker's format_item when it has one.
local function select_number(sel, item)
  local text
  if type(sel.opts.format_item) == "function" then
    text = sel.opts.format_item(item)
  elseif type(item) == "string" then
    text = item
  elseif type(item) == "table" and type(item.text) == "string" then
    text = item.text
  end
  local n = type(text) == "string" and text:match("#(%d+)") or nil
  return n and tonumber(n) or nil
end

local function select_numbers(sel)
  return vim.tbl_map(function(item)
    return select_number(sel, item) or -1
  end, sel.items)
end

---The `lookout preview` float the native pick opens beside vim.ui.select (AD-11), or nil.
local function preview_float()
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    local cfg = vim.api.nvim_win_get_config(win)
    if cfg.relative ~= "" then
      local buf = vim.api.nvim_win_get_buf(win)
      local title = cfg.title
      if type(title) == "table" then
        title = table.concat(vim.tbl_map(function(c)
          return type(c) == "table" and c[1] or tostring(c)
        end, title))
      end
      local named = contains(tostring(title or ""), "lookout preview") or contains(vim.api.nvim_buf_get_name(buf), "lookout preview")
      if named then
        return { win = win, buf = buf, lines = rw.buf_lines(buf), safe = rw.is_safe(buf) }
      end
    end
  end
  return nil
end

---The PR number a telescope entry shows: its display, else its ordinal, else its value.
local function entry_number(e)
  local texts = {}
  if type(e.display) == "string" then
    texts[#texts + 1] = e.display
  elseif type(e.display) == "function" then
    local ok, shown = pcall(e.display, e)
    if ok and type(shown) == "string" then
      texts[#texts + 1] = shown
    end
  end
  if type(e.ordinal) == "string" then
    texts[#texts + 1] = e.ordinal
  end
  local v = e.value
  if type(v) == "string" then
    texts[#texts + 1] = v
  elseif type(v) == "table" then
    if type(v.text) == "string" then
      texts[#texts + 1] = v.text
    end
    if type(v.pr) == "table" and type(v.pr.number) == "number" then
      return v.pr.number
    end
    if type(v.number) == "number" then
      return v.number
    end
  end
  for _, t in ipairs(texts) do
    local n = t:match("#(%d+)")
    if n then
      return tonumber(n)
    end
  end
  return nil
end

---The open telescope picker, once its prompt is the current buffer and its finder listed `count` entries.
local function wait_telescope(count)
  wait_for("the telescope prompt", function()
    return vim.bo.filetype == "TelescopePrompt"
  end, function()
    return "notifications: " .. vim.inspect(world.notifications())
  end)
  local state = require("telescope.actions.state")
  local picker = state.get_current_picker(vim.api.nvim_get_current_buf())
  local function entries()
    local out = {}
    if picker.manager == nil then
      return out
    end
    for e in picker.manager:iter() do
      out[#out + 1] = entry_number(e) or -1
    end
    return out
  end
  wait_for(("%d telescope entries"):format(count), function()
    return #entries() == count
  end, function()
    return vim.inspect(entries())
  end)
  return picker, entries()
end

-- The pick scenarios ------------------------------------------------------------------------------------------

---@class target_spec.PickPr
---@field number integer
---@field title string
---@field author string
---@field updated integer              seconds after T0
---@field requested string?            whose review the PR requests: the viewer (octocat) or another login

---An index node in GitHub's shape. Every head is a commit the origin holds (#142's own head, else main),
---so fetching it succeeds.
---@param w review_world.World
---@param p target_spec.PickPr
local function pick_node(w, p)
  local request = p.requested and { requestedReviewer = { __typename = "User", login = p.requested } } or nil
  local is_142 = p.number == rw.PR
  return {
    number = p.number,
    title = p.title,
    url = ("%s/pull/%d"):format(rw.URL, p.number),
    isDraft = false,
    state = "OPEN",
    author = { login = p.author },
    viewerDidAuthor = p.author == rw.VIEWER,
    reviewRequests = { nodes = request and { request } or {} },
    viewerLatestReviewRequest = (p.requested == rw.VIEWER) and request or vim.NIL,
    headRefName = is_142 and rw.HEAD_REF or ("pick/%d"):format(p.number),
    headRefOid = is_142 and w:pr().head or w:pr().base,
    baseRefName = "main",
    baseRefOid = w:pr().base,
    updatedAt = iso(T0 + p.updated),
    files = {
      totalCount = 1,
      pageInfo = { hasNextPage = false, endCursor = vim.NIL },
      nodes = { { path = "src/user.lua", additions = 1, deletions = 1, changeType = "MODIFIED" } },
    },
  }
end

---One index page answer.
local function page(nodes, total, has_next, cursor)
  return {
    data = {
      repository = {
        pullRequests = {
          totalCount = total,
          pageInfo = { hasNextPage = has_next, endCursor = cursor or vim.NIL },
          nodes = nodes,
        },
      },
    },
  }
end

---Seven open PRs: two request the viewer's review, two are the viewer's, three are the rest (one
---requests another user's review). Index order is GitHub's (updated, newest first).
---@type target_spec.PickPr[]
local PICK = {
  { number = 305, title = "My newer change", author = rw.VIEWER, updated = 900 },
  { number = 310, title = "Tidy docs", author = "erin", updated = 800 },
  { number = 312, title = "Fix lint", author = "frank", updated = 700, requested = "zoe" },
  { number = 301, title = "Bump parser", author = "dave", updated = 500, requested = rw.VIEWER },
  { number = 142, title = "Refactor auth", author = "alice", updated = 400, requested = rw.VIEWER },
  { number = 306, title = "My older change", author = rw.VIEWER, updated = 100 },
  { number = 311, title = "Old idea", author = "grace", updated = 50 },
}

---Review requested from me (newest first), then mine (newest first), then the rest (newest first).
local PICK_ORDER = { 301, 142, 305, 306, 310, 312, 311 }

local function title_of(n)
  for _, p in ipairs(PICK) do
    if p.number == n then
      return p.title
    end
  end
  error("no pick PR " .. n)
end

---ServeOpts answering the index with the seven PICK PRs in one page.
local function pick_serve(w)
  local nodes = vim.tbl_map(function(p)
    return pick_node(w, p)
  end, PICK)
  return { responses = { [OPS.index] = { { stdout = page(nodes, #nodes, false), repeats = true } } } }
end

---A serve function answering an index of `total` open PRs #1001, #1002, ... (#1001 the most recently
---updated, none requesting the viewer's review, none the viewer's), newest first, in pages of 100 linked
---by the `after` cursor ("page-1", "page-2", ...). Every page is answered, whichever pages lookout reads.
---@param total integer
---@return fun(w: review_world.World): review_world.ServeOpts
local function many_serve(total)
  return function(w)
    local size = 100
    local pages = {}
    for p = 1, math.ceil(total / size) do
      local nodes = {}
      for i = (p - 1) * size + 1, math.min(p * size, total) do
        nodes[#nodes + 1] = pick_node(w, { number = 1000 + i, title = ("Change %d"):format(i), author = "user" .. i, updated = 100000 - i })
      end
      pages[p] = page(nodes, total, p * size < total, ("page-%d"):format(p))
    end
    local index = {}
    for p = #pages, 2, -1 do
      index[#index + 1] = { stdout = pages[p], when = { after = ("page-%d"):format(p - 1) }, repeats = true }
    end
    index[#index + 1] = { stdout = pages[1], repeats = true }
    return { responses = { [OPS.index] = index } }
  end
end

---ServeOpts answering an index with no open PR.
local function empty_serve()
  return { responses = { [OPS.index] = { { stdout = page({}, 0, false), repeats = true } } } }
end

-- FR-076 scenarios -----------------------------------------------------------------------------------------------

---ServeOpts for the repository-choice cases: an empty index unless `index` gives one, and `gh repo view`
---answering the fork parent `parent` ("owner/name"; nil: no fork).
local function choice_serve(parent, index)
  local responses = {
    [OPS.index] = index or empty_serve().responses[OPS.index],
  }
  if parent then
    local owner, name = parent:match("^([^/]+)/([^/]+)$")
    responses["repo view"] = { { stdout = { parent = { name = name, owner = { login = owner } } }, repeats = true } }
  end
  return { responses = responses }
end

---Every repository a logged GraphQL read named through its `owner` and `name` variables, deduplicated
---("owner/name"; "?/?" for a repository-scoped read without them), and how many index reads there were.
local function queried_repos()
  local seen, out, index_reads = {}, {}, 0
  for _, c in ipairs(gh.calls()) do
    local scoped = c.operationName == OPS.index or c.operationName == OPS.detail
    local v = type(c.variables) == "table" and c.variables or {}
    if c.operationName == OPS.index then
      index_reads = index_reads + 1
    end
    if scoped or v.owner ~= nil then
      local slug = ("%s/%s"):format(tostring(v.owner or "?"), tostring(v.name or "?"))
      if not seen[slug] then
        seen[slug] = true
        out[#out + 1] = slug
      end
    end
  end
  return out, index_reads
end

---`:Review refresh`, then the repositories the reads named once the index was read.
local function refresh_and_read_repos()
  review("refresh")
  wait_for("an index query", function()
    local _, n = queried_repos()
    return n > 0
  end, function()
    return "gh calls: " .. vim.inspect(vim.tbl_map(function(c)
      return c.key
    end, gh.calls()))
  end)
  settle()
  return (queried_repos())
end

-- The kinds guard (FR-020) ------------------------------------------------------------------------------------

---@class target_spec.Alias
---@field types string[]         the `lookout.*` type names it lists
---@field literals string[]      the string literals of its members that are not inline tables
---@field inline_kinds string[]  the `kind` literal of each inline-table member

---@class target_spec.Declarations
---@field aliases table<string, target_spec.Alias>
---@field kind_of_class table<string, string>   class name -> its `---@field kind "<literal>"`

---A types file as declared: each `lookout.*` alias's members and each class's `kind` literal. LuaLS
---cannot check that three declarations re-list one set of kinds, so the FR-020 guard reads them.
---@param rel string  the file, relative to the runtimepath
---@return target_spec.Declarations
local function declarations(rel)
  local path = vim.api.nvim_get_runtime_file(rel, false)[1]
  truthy(path, rel .. " on the runtimepath")
  local aliases, kind_of_class = {}, {}
  local alias, class
  for line in io.lines(path) do
    local name, members = line:match("^%-%-%-@alias (lookout%.[%w_%.]+)(.*)$")
    if name then
      alias, class = { types = {}, literals = {}, inline_kinds = {} }, nil
      aliases[name] = alias
    elseif alias then
      members = line:match("^%-%-%-|(.*)$")
      alias = members and alias or nil
    end
    if alias then
      for t in members:gmatch("lookout%.[%w_%.]+") do
        alias.types[#alias.types + 1] = t
      end
      local inline = members:match('{%s*kind:%s*"([%w_]+)"')
      if inline then
        alias.inline_kinds[#alias.inline_kinds + 1] = inline
      else
        for l in members:gmatch('"([%w_]+)"') do
          alias.literals[#alias.literals + 1] = l
        end
      end
    end
    class = line:match("^%-%-%-@class (lookout%.[%w_]+)") or class
    local kind = line:match('^%-%-%-@field kind "([%w_]+)"')
    if kind and class then
      kind_of_class[class] = kind
    end
  end
  return { aliases = aliases, kind_of_class = kind_of_class }
end

local function sorted(list)
  local out = vim.list_extend({}, list)
  table.sort(out)
  return out
end

---The `kind` literals of a union alias's variants (named classes and inline tables), sorted.
---@param d target_spec.Declarations
---@param name string
---@return string[]
local function variant_kinds(d, name)
  local a = d.aliases[name]
  truthy(a, name .. " is declared")
  local out = vim.list_extend({}, a.inline_kinds)
  for _, t in ipairs(a.types) do
    local kind = d.kind_of_class[t]
    truthy(kind, t .. " declares its kind literal")
    out[#out + 1] = kind
  end
  return sorted(out)
end

-- Tests ---------------------------------------------------------------------------------------------------------

describe(":Review arguments", function()
  for _, form in ipairs({ "142", "#142", rw.URL .. "/pull/142" }) do
    it(("FR-022: :Review %s opens the review of #142"):format(form), function()
      start()
      review(form)
      wait_pr_panel()
      eq({ 142 }, detail_numbers(), "one PR-detail query, for #142")
    end)
  end

  it("FR-022: :Review <full SHA> opens a review of that commit with its subject and files", function()
    local sha
    start({
      before = function(w)
        sha = w.repo:commit({ ["src/extra.lua"] = "local extra = 1\n" }, "Add extra module")
      end,
    })
    review(sha)
    wait_panel("the commit review", function(text)
      return contains(text, sha:sub(1, 7)) and contains(text, "Add extra module") and contains(text, "src/extra.lua")
    end)
    eq({}, detail_numbers(), "no PR-detail query")
  end)

  it("FR-022: an abbreviated commit SHA is resolved locally and opens that commit's review", function()
    local sha
    start({
      before = function(w)
        sha = w.repo:commit({ ["src/extra.lua"] = "local extra = 1\n" }, "Add extra module")
      end,
    })
    local abbrev = sha:sub(1, 10)
    truthy(abbrev:find("%a") ~= nil, "the abbreviation is not all digits: " .. abbrev)
    review(abbrev)
    wait_panel("the commit review", function(text)
      return contains(text, sha:sub(1, 7)) and contains(text, "Add extra module") and contains(text, "src/extra.lua")
    end)
  end)

  it("FR-022: an abbreviated SHA naming no commit opens nothing and shows one local_failed line naming it", function()
    start()
    local before = rw.layout()
    review("0badc0de1")
    local msg = one_message()
    truthy(contains(msg, "0badc0de1"), "the message names the revision: " .. msg)
    truthy(contains(msg, "resolve_rev"), "the message is resolve_rev's local_failed line: " .. msg)
    eq(before, rw.layout(), "no tab, no window")
  end)

  it("FR-022: :Review since <rev> opens a catch-up from that revision to the head", function()
    local w = start()
    review("since", w.initial)
    local tip = w.repo:rev("main")
    wait_panel("the catch-up from main's first commit", function(text)
      return contains(text, "main") and contains(text, w.initial:sub(1, 7)) and contains(text, tip:sub(1, 7))
    end)
    eq({}, detail_numbers(), "no PR-detail query")
  end)

  it("FR-022: :Review since with no revision opens the catch-up from the stored last-look point", function()
    local w = start({ before = set_last_look })
    review("since")
    local tip = w.repo:rev("main")
    wait_panel("the catch-up from the last-look point", function(text)
      return contains(text, "main") and contains(text, w.initial:sub(1, 7)) and contains(text, tip:sub(1, 7))
    end)
    eq(0, #world.selects(), "no start point asked for: the stored one is used")
  end)

  -- The first use: no last-look point is stored. With a recent merge the user is asked for a start
  -- point; without one, one local_failed line says how to start a catch-up. Either way no tab opens
  -- until a start point is chosen, and nothing is stored.
  for _, form in ipairs({ { args = { "since" }, name = ":Review since" }, { args = {}, name = ":Review on the default branch" } }) do
    it(("FR-022: %s with no stored last-look point and no merge to start from opens nothing and says how to start a catch-up"):format(form.name), function()
      local w = start({ before = set_origin_head })
      settle()
      local before = rw.layout()
      review(unpack(form.args))
      local msg = one_message()
      truthy(is_local_failed(msg), "a local_failed line: " .. msg)
      truthy(contains(msg, ":Review since"), "it says how to start one: " .. msg)
      eq(0, #world.selects(), "no empty start-point choice")
      eq(before, rw.layout(), "no tab, no window")
      eq({}, last_look_refs(w), "nothing stored")
    end)

    it(("FR-022: %s with no stored last-look point asks for a start point among recent merges, and a cancelled choice opens nothing"):format(form.name), function()
      local w = start({
        before = function(w0)
          set_origin_head(w0)
          merge_on_main(w0)
        end,
      })
      settle()
      local before = rw.layout()
      review(unpack(form.args))
      local sel = wait_select()
      truthy(#sel.items > 0, "the choice offers the merge")
      eq(before, rw.layout(), "no tab while the start point is asked")
      sel.cancel()
      local msg = one_message()
      truthy(is_local_failed(msg), "a cancelled choice is one local_failed line: " .. msg)
      eq(before, rw.layout(), "no tab, no window")
      eq({}, last_look_refs(w), "nothing stored")
    end)
  end

  it("FR-022: :Review refresh runs one index query and opens nothing", function()
    start()
    settle(500)
    local before, queries = rw.layout(), gh.count(OPS.index)
    review("refresh")
    wait_for("an index query", function()
      return gh.count(OPS.index) > queries
    end)
    settle()
    eq(queries + 1, gh.count(OPS.index), "exactly one index query")
    eq(before, rw.layout(), "no tab, no window")
    eq({}, world.notifications(), "no message")
  end)

  it("FR-022: :Review worktree reopens the open review checked out in a private detached worktree", function()
    local w = start()
    review("142")
    wait_pr_panel()
    review("worktree")
    local root = w.git_dir .. "/lookout/worktrees/"
    local checkout
    wait_for("a private worktree at #142's head", function()
      for _, wt in ipairs(rw.worktrees(w.repo)) do
        if vim.startswith(wt.path, root) and wt.head == w:pr().head and wt.detached then
          checkout = wt
        end
      end
      return checkout ~= nil
    end, function()
      return vim.inspect(rw.worktrees(w.repo))
    end)
    wait_panel("the review reopened checked out", function(_, lines)
      return lines[1] == "#142 Refactor auth" and vim.endswith(lines[2] or "", "checked out · private")
    end)
  end)

  it("FR-022: :Review close closes the review tab and leaves the user's tabs as they were", function()
    start()
    local before = rw.layout()
    review("142")
    wait_pr_panel()
    eq(#before + 1, #vim.api.nvim_list_tabpages(), "the review's tab")
    review("close")
    wait_for("the review tab closed", function()
      return #vim.api.nvim_list_tabpages() == #before
    end)
    eq(before, rw.layout(), "the user's tabs and windows")
  end)

  it("FR-022: :Review done in a catch-up moves the last-look point to the reviewed head", function()
    local w = start()
    review("since", w.initial)
    local tip = w.repo:rev("main")
    wait_panel("the catch-up", function(text)
      return contains(text, tip:sub(1, 7))
    end)
    review("done")
    wait_for("refs/lookout/last-look/main at main's head", function()
      local at = w.repo:query({ "rev-parse", "--verify", "-q", "refs/lookout/last-look/main" }, { allow_failure = true })
      return vim.trim(at) == tip
    end)
  end)

  local INVALID = {
    { "frobnicate" },
    { "142", "143" },
    { "#12a" },
    { "https://github.com/someone/else/pull/142" },
    { "since", "--upload-pack=touch" },
  }
  for _, args in ipairs(INVALID) do
    it(("FR-022: :Review %s opens nothing and shows one usage line listing every accepted form"):format(table.concat(args, " ")), function()
      start()
      settle()
      local before = rw.layout()
      review(unpack(args))
      local msg = one_message()
      eq(nil, msg:find("\n", 1, true), "one line: " .. msg)
      for _, word in ipairs(USAGE_WORDS) do
        truthy(contains(msg, word), ("the usage line names %q: %s"):format(word, msg))
      end
      truthy(contains(msg, "#"), "the usage line names the #<number> form: " .. msg)
      eq(before, rw.layout(), "no tab, no window")
      eq({}, detail_numbers(), "no PR-detail query")
    end)
  end
end)

describe(":Review with no argument", function()
  it("FR-021: on the branch of an open PR, :Review opens that PR's review", function()
    start({ checkout = {}, before = set_origin_head })
    review()
    local lines = wait_pr_panel()
    truthy(vim.endswith(lines[2] or "", "checked out"), "the PR's own checkout: " .. tostring(lines[2]))
    eq(0, #world.selects(), "nothing asked")
  end)

  it("FR-021: on the default branch with no PR of its own, :Review opens the catch-up on it", function()
    local tip
    local w = start({
      before = function(w)
        set_origin_head(w)
        set_last_look(w)
        tip = w.repo:rev("main")
      end,
    })
    review()
    local lines = wait_panel("the catch-up on main", function(text)
      return contains(text, "main") and contains(text, w.initial:sub(1, 7)) and contains(text, tip:sub(1, 7))
    end)
    truthy(lines[1] ~= "#142 Refactor auth", "not the PR's review")
    eq({}, detail_numbers(), "no PR-detail query")
  end)

  it("FR-021: on another branch without a PR, :Review opens a branch review from its merge base", function()
    local base
    start({
      before = function(w)
        set_origin_head(w)
        base = w.repo:rev("main")
        w.repo:checkout("topic", { create = true })
        w.repo:commit({ ["src/topic.lua"] = "local topic = 1\n" }, "Start topic")
      end,
    })
    review()
    wait_panel("the branch review of topic", function(text)
      return contains(text, "topic") and contains(text, base:sub(1, 7)) and contains(text, "src/topic.lua")
    end)
    eq({}, detail_numbers(), "no PR-detail query")
    eq(0, #world.selects(), "no catch-up start point asked")
  end)

  it("FR-021: with HEAD detached off the default branch, :Review opens a branch review of the detached HEAD from its merge base", function()
    local base
    start({
      before = function(w)
        set_origin_head(w)
        base = w.repo:rev("main")
        w.repo:checkout("topic", { create = true })
        w.repo:commit({ ["src/topic.lua"] = "local topic = 1\n" }, "Start topic")
        w.repo:git({ "checkout", "--detach" })
      end,
    })
    review()
    wait_panel("the branch review of the detached HEAD", function(text)
      return contains(text, base:sub(1, 7)) and contains(text, "src/topic.lua")
    end)
    eq({}, detail_numbers(), "no PR-detail query")
    eq(0, #world.selects(), "no catch-up start point asked")
  end)
end)

describe("open-PR review modes", function()
  it("FR-020: an open PR that is not checked out opens as a read-only snapshot of its head", function()
    start()
    review("142")
    local lines = wait_pr_panel()
    truthy(vim.endswith(lines[2] or "", "snapshot"), "a snapshot: " .. tostring(lines[2]))
    local buf = open_file("src/auth.lua")
    eq(rw.lines("head", "src/auth.lua"), rw.buf_lines(buf), "the PR head's content")
    eq(false, vim.bo[buf].modifiable, "read-only")
  end)

  it("FR-020: an open PR whose head is checked out opens on the real, editable files", function()
    local w = start({ checkout = {} })
    review("142")
    local lines = wait_pr_panel()
    truthy(vim.endswith(lines[2] or "", "checked out"), "checked out: " .. tostring(lines[2]))
    local buf = open_file("src/auth.lua")
    eq(w:path("src/auth.lua"), rw.buf_path(buf), "the working tree's file")
    eq(true, vim.bo[buf].modifiable, "editable")
  end)
end)

describe("PR state", function()
  it("FR-023: an open PR opens as an open-PR review", function()
    start()
    review("142")
    local lines = wait_pr_panel()
    truthy(vim.startswith(lines[2] or "", "alice → main"), "the open PR's byline: " .. tostring(lines[2]))
    eq(nil, (lines[2] or ""):find("merged by", 1, true), "not merged: " .. tostring(lines[2]))
    eq(nil, (lines[2] or ""):find("closed without merging", 1, true), "not closed: " .. tostring(lines[2]))
  end)

  it("FR-023: a merged PR given by number opens as a read-only merged-PR review naming who merged it", function()
    start({
      before = function(w)
        local pr = w:pr()
        pr.state, pr.merged_by, pr.merged_at = "MERGED", "bob", T0 - 3 * 86400
      end,
    })
    review("142")
    local lines = wait_panel("the merged PR's review", function(_, l)
      return l[1] == "#142 Refactor auth" and contains(l[2] or "", "merged by bob · ")
    end)
    eq(nil, (lines[2] or ""):find("snapshot", 1, true), "no checkout part on a merged PR: " .. tostring(lines[2]))
    local buf = open_file("src/auth.lua")
    eq(false, vim.bo[buf].modifiable, "read-only")
  end)

  it("FR-023: a PR closed without merging, given by URL, opens read-only with closed without merging by <who>", function()
    start({
      before = function(w)
        local pr = w:pr()
        pr.state, pr.closed_by, pr.closed_at = "CLOSED", "carol", T0 - 2 * 86400
      end,
    })
    review(rw.URL .. "/pull/142")
    wait_panel("the closed PR's review", function(_, l)
      return l[1] == "#142 Refactor auth" and contains(l[2] or "", "closed without merging by carol · ")
    end)
    local buf = open_file("src/auth.lua")
    eq(false, vim.bo[buf].modifiable, "read-only")
  end)

  it("FR-023: a PR URL whose number GitHub does not know opens nothing and shows the pr_not_found line for it", function()
    start({
      serve = function()
        return { details = {}, missing = { 999 } }
      end,
    })
    settle()
    local before = rw.layout()
    review(rw.URL .. "/pull/999")
    eq(line_of({ kind = "pr_not_found", number = 999 }), one_message(), "the pr_not_found line")
    eq(before, rw.layout(), "no tab, no window")
    local asked = detail_numbers()
    truthy(#asked > 0, "the PR's state was asked of GitHub")
    for _, n in ipairs(asked) do
      eq(999, n, "every PR-detail query is for #999")
    end
  end)

  it("FR-023: when GitHub fails the PR-detail read, :Review #142 opens nothing and shows one fetch_failed line carrying GitHub's answer", function()
    start({
      serve = function()
        return { responses = { [OPS.detail] = { { stderr = BAD_GATEWAY, exit = 1, repeats = true } } } }
      end,
    })
    settle()
    local before = rw.layout()
    review("#142")
    local msg = one_message()
    truthy(is_github_fetch_failed(msg), "a fetch_failed line from GitHub: " .. msg)
    truthy(contains(msg, "502"), "the line carries GitHub's answer: " .. msg)
    eq(before, rw.layout(), "no tab, no window")
  end)
end)

describe(":Review pick", function()
  it("AS-023: the picker lists PRs requesting my review first, then mine, then the rest, each newest first", function()
    start({ serve = pick_serve })
    review("pick")
    local sel = wait_select()
    eq(PICK_ORDER, select_numbers(sel), "pick order")
  end)

  it("FR-024: choosing an entry opens its review; meanwhile the lookout preview float lists every entry under its number", function()
    start({ serve = pick_serve })
    review("pick")
    local sel = wait_select()
    eq(PICK_ORDER, select_numbers(sel), "pick order")
    local float
    wait_for("the lookout preview float", function()
      float = preview_float()
      return float ~= nil
    end)
    eq(true, float.safe, "the preview is a lookout buffer (b:lookout_safe)")
    local row = 0
    for i, n in ipairs(PICK_ORDER) do
      local heading = ("%d. #%d %s"):format(i, n, title_of(n))
      local found
      for r = row + 1, #float.lines do
        if float.lines[r]:sub(1, #heading) == heading then
          found = r
          break
        end
      end
      truthy(found, ("heading %q after row %d in:\n%s"):format(heading, row, table.concat(float.lines, "\n")))
      row = found
    end
    sel.choose(2)
    wait_for("the preview float closed", function()
      return preview_float() == nil
    end)
    wait_pr_panel()
  end)

  it("FR-024: a cancelled pick closes the preview float and opens nothing", function()
    start({ serve = pick_serve })
    local before = rw.layout()
    review("pick")
    local sel = wait_select()
    wait_for("the lookout preview float", function()
      return preview_float() ~= nil
    end)
    sel.cancel()
    wait_for("the preview float closed", function()
      return preview_float() == nil
    end)
    settle()
    eq(before, rw.layout(), "no tab, no window")
    eq({}, detail_numbers(), "no PR-detail query")
  end)

  it("FR-024: with telescope, the picker lists the pick order under the title lookout and <CR> on the second entry opens its review", function()
    start({ serve = pick_serve, deps = true })
    review("pick")
    local picker, numbers = wait_telescope(#PICK_ORDER)
    eq("lookout", picker.prompt_title, "the prompt title when no PR is hidden")
    eq(PICK_ORDER, numbers, "pick order")
    local state = require("telescope.actions.state")
    press("<Down>")
    wait_for("the second entry selected", function()
      local e = state.get_selected_entry()
      return e ~= nil and entry_number(e) == PICK_ORDER[2]
    end)
    press("<CR>")
    wait_pr_panel()
    eq(0, #world.selects(), "vim.ui.select not used")
  end)

  it("FR-010: with 340 open PRs and the default limit, the pick prompt is exactly the header and nothing is notified", function()
    start({ serve = many_serve(340) })
    review("pick")
    local sel = wait_select()
    eq(HEADER_340, sel.opts.prompt, "vim.ui.select's prompt")
    eq(200, #sel.items, "the 200 most recently updated PRs")
    eq(1001, select_number(sel, sel.items[1]), "the most recently updated first")
    settle()
    eq({}, world.notifications(), "no message about the hidden PRs")
  end)

  it("FR-010: with telescope and 340 open PRs, the picker's prompt title is the header", function()
    start({ serve = many_serve(340), deps = true })
    review("pick")
    local picker = wait_telescope(200)
    eq(HEADER_340, picker.prompt_title, "the prompt title")
    settle()
    eq({}, world.notifications(), "no message about the hidden PRs")
  end)

  it("FR-010: with no PR hidden, the pick has no header and nothing is notified", function()
    start({ serve = pick_serve })
    review("pick")
    local sel = wait_select()
    eq(nil, sel.opts.prompt, "no prompt")
    settle()
    eq({}, world.notifications(), "no message")
  end)

  it("FR-010: with exactly 200 open PRs and the default limit, the pick lists all 200 with no header and nothing is notified", function()
    start({ serve = many_serve(200) })
    review("pick")
    local sel = wait_select()
    eq(nil, sel.opts.prompt, "no prompt: no PR is hidden")
    eq(200, #sel.items, "every open PR")
    eq(1001, select_number(sel, sel.items[1]), "the most recently updated first")
    eq(1200, select_number(sel, sel.items[200]), "the least recently updated last")
    settle()
    eq({}, world.notifications(), "no message")
  end)

  it("FR-010: with 201 open PRs and the default limit, the pick lists the 200 most recently updated under showing 200 of 201 open PRs", function()
    start({ serve = many_serve(201) })
    review("pick")
    local sel = wait_select()
    eq("showing 200 of 201 open PRs", sel.opts.prompt, "vim.ui.select's prompt")
    eq(200, #sel.items, "the 200 most recently updated PRs")
    local numbers = select_numbers(sel)
    eq(1001, numbers[1], "the most recently updated first")
    eq(false, vim.tbl_contains(numbers, 1201), "the least recently updated PR is the hidden one")
    settle()
    eq({}, world.notifications(), "no message about the hidden PR")
  end)

  it("FR-024: with no open PR, :Review pick opens no picker and shows one line saying there are no open PRs", function()
    start({ serve = empty_serve })
    settle()
    local before = rw.layout()
    review("pick")
    local msg = one_message()
    truthy(contains(msg, "no open PRs"), "the line says there are no open PRs: " .. msg)
    eq(0, #world.selects(), "vim.ui.select not called")
    eq(before, rw.layout(), "no picker window, no tab")
  end)

  it("FR-024: when GitHub fails the index read, :Review pick opens no picker and shows one fetch_failed line carrying GitHub's answer", function()
    start({
      serve = function()
        return { responses = { [OPS.index] = { { stderr = BAD_GATEWAY, exit = 1, repeats = true } } } }
      end,
    })
    settle(500)
    local before, earlier = rw.layout(), #world.notifications()
    review("pick")
    wait_for("a line for the pick", function()
      return #world.notifications() > earlier
    end, function()
      return vim.inspect(world.notifications())
    end)
    settle()
    local lines = vim.list_slice(world.notifications(), earlier + 1)
    eq(1, #lines, "one line for the pick: " .. vim.inspect(lines))
    local msg = tostring(lines[1].msg)
    truthy(is_github_fetch_failed(msg), "a fetch_failed line from GitHub, not the no-open-PRs line: " .. msg)
    truthy(contains(msg, "502"), "the line carries GitHub's answer: " .. msg)
    eq(0, #world.selects(), "vim.ui.select not called")
    eq(nil, preview_float(), "no preview float")
    eq(before, rw.layout(), "no picker window, no tab")
  end)
end)

describe("repository choice", function()
  it("FR-076: without a fork parent, lookout queries origin's repository", function()
    local w = rw.new()
    w:serve(choice_serve(nil))
    w:enter()
    setup({})
    eq({ rw.SLUG }, refresh_and_read_repos(), "the repositories the GraphQL reads named")
  end)

  it("FR-076: when origin is a fork and a local remote points at its parent, lookout uses the parent's PRs", function()
    local w = rw.new()
    add_github_remote(w, "upstream", "upstream-org/demo")
    local parent_index = {
      {
        stdout = page({ pick_node(w, { number = 500, title = "Upstream change", author = "dave", updated = 10 }) }, 1, false),
        when = { owner = "upstream-org", name = "demo" },
        repeats = true,
      },
      { stdout = page({ pick_node(w, PICK[5]) }, 1, false), repeats = true },
    }
    w:serve(choice_serve("upstream-org/demo", parent_index))
    w:enter()
    setup({})
    eq({ "upstream-org/demo" }, refresh_and_read_repos(), "the repositories the GraphQL reads named")
    review("pick")
    eq({ 500 }, select_numbers(wait_select()), "the parent's open PRs")
  end)

  it("FR-076: when origin is a fork whose parent has no local remote, lookout uses origin", function()
    local w = rw.new()
    w:serve(choice_serve("upstream-org/demo"))
    w:enter()
    setup({})
    eq({ rw.SLUG }, refresh_and_read_repos(), "the repositories the GraphQL reads named")
  end)

  it("FR-076: a per-repository setting naming a remote wins over the fork parent", function()
    local w = rw.new()
    add_github_remote(w, "upstream", "upstream-org/demo")
    w:serve(choice_serve("upstream-org/demo"))
    w:enter()
    setup({ repos = { [w.root] = "origin" } })
    eq({ rw.SLUG }, refresh_and_read_repos(), "the repositories the GraphQL reads named")
  end)

  it("FR-076: a per-repository setting naming owner/name wins over origin", function()
    local w = rw.new()
    w:serve(choice_serve(nil))
    w:enter()
    setup({ repos = { [w.root] = "mirror-org/demo-mirror" } })
    eq({ "mirror-org/demo-mirror" }, refresh_and_read_repos(), "the repositories the GraphQL reads named")
  end)

  it("FR-076: when reading origin's fork parent fails, lookout queries no repository and shows the failure; once gh answers, it uses the parent's PRs", function()
    local w = rw.new()
    add_github_remote(w, "upstream", "upstream-org/demo")
    local failing = choice_serve("upstream-org/demo")
    failing.responses["repo view"] = { { stderr = "HTTP 502: Bad Gateway (https://api.github.com/repos/lookout/demo)\n", exit = 1, repeats = true } }
    w:serve(failing)
    w:enter()
    setup({})
    review("refresh")
    local function failure_lines()
      return vim.tbl_filter(function(n)
        return is_github_fetch_failed(tostring(n.msg), "fork_parent")
      end, world.notifications())
    end
    wait_for("the fork-parent read's fetch_failed line", function()
      return #failure_lines() > 0
    end, function()
      return "notifications: " .. vim.inspect(world.notifications())
    end)
    settle()
    truthy(gh.count("repo view") > 0, "the fork parent was asked of gh")
    for _, n in ipairs(world.notifications()) do
      local msg = tostring(n.msg)
      truthy(is_github_fetch_failed(msg, "fork_parent") and contains(msg, "502"), "every line is the fork-parent read's failure: " .. msg)
    end
    eq({}, (queried_repos()), "no repository-scoped read: origin is not assumed in the parent's place")
    w:serve(choice_serve("upstream-org/demo"))
    eq({ "upstream-org/demo" }, refresh_and_read_repos(), "the repositories the GraphQL reads named once gh answers")
  end)
end)

describe("the review target kinds", function()
  it("FR-020: exactly six review targets: lookout.ReviewTarget's variants, lookout.ReviewTargetKind and lookout.Byline's variants name the same six kinds, and lookout.PrTarget the three PR kinds", function()
    start()
    local target = declarations("lua/lookout/types/target.lua")
    local review_types = declarations("lua/lookout/types/review.lua")
    eq(FR020_KINDS, variant_kinds(target, "lookout.ReviewTarget"), "lookout.ReviewTarget's variant kinds (types/target.lua)")
    local kind_alias = review_types.aliases["lookout.ReviewTargetKind"]
    truthy(kind_alias, "lookout.ReviewTargetKind is declared in types/review.lua")
    eq(FR020_KINDS, sorted(kind_alias.literals), "lookout.ReviewTargetKind's literals (types/review.lua)")
    eq(FR020_KINDS, variant_kinds(review_types, "lookout.Byline"), "lookout.Byline's variant kinds (types/review.lua)")
    eq({ "closed_pr", "merged_pr", "open_pr" }, variant_kinds(target, "lookout.PrTarget"), "lookout.PrTarget's variant kinds")
  end)
end)
