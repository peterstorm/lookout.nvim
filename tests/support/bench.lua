-- The benchmark world and sampler (AD-16, CT-13, CT-14, CT-15).
--
-- World: built once per run with `git fast-import` straight into the bare origin, copied per call
-- (world.template). The model (`bench.model()`, pure) is:
--   * main: src/big.lua (2,000 lines) and src/mod01.lua .. src/mod24.lua;
--   * PR #1..#5 touch src/big.lua, each in its own 20-line region (10 lines replaced, 3 inserted);
--     PR #5 is the 25-file PR (src/big.lua plus every mod file);
--   * PR #6..#200 each add docs/prNNN.md; 200 open PRs, served as two index pages of 100;
--   * every head is refs/pull/<n>/head in the origin only (the working clone fetches them).
-- `bench.gh_responses(world, opts)` gives undelayed stand-in gh responses for that index and the PR
-- details in GitHub's GraphQL shape (`opts.node`/`opts.detail` reshape them); operation names and the
-- cursor variable are the caller's (gh_query owns them).
--
-- Sampling: per budget 3 warm-ups then 20 samples, p95 by nearest rank (the 19th sorted sample). A
-- sample runs from vim.uv.hrtime() just before `dispatch` to the User autocmd `event` (or to the
-- `done` callback dispatch receives), its wait capped at twice the budget; the measurement stops at
-- the second over-budget sample (the p95 is already breached). `assert_budget` fails with the p95 and
-- every sample. A warm-up is waited for past that cap, up to WAIT_MS: it may fill a cache, which takes far
-- longer than the budget of a hit, and a sample started meanwhile would time the rest of that work.
--
-- Load: a budget holds as declared on an idle host (LOOKOUT_WAIT_MS unset). A loaded host stretches
-- every dispatch and timer without any lookout regression, so the sampler judges against the budget
-- times support.budget.load() (WAIT_MS against its 1500 ms default; CI's 5000 gives 3.3x), the rule
-- NFR-001's bounds follow (support.budget.nfr001). `spec.load` overrides the factor.

local budget = require("support.budget")
local world = require("support.world")
local gh = require("support.gh")

local M = {}

M.WARMUPS = 3
M.SAMPLES = 20
M.BIG = "src/big.lua"
M.BIG_LINES = 2000
M.TOUCHING = { 1, 2, 3, 4, 5 }
M.WIDE_PR = 5
M.OPEN_PRS = 200
M.PAGE_SIZE = 100
local MODS = 24
local EPOCH = 1765411200

-- Pure: statistics ----------------------------------------------------------------------------------

---The 95th percentile by nearest rank: the ceil(0.95 n)-th smallest sample (n = 20 → the 19th).
---@param samples number[]
---@return number
function M.p95(samples)
  assert(#samples > 0, "p95 of no samples")
  local sorted = vim.list_slice(samples, 1)
  table.sort(sorted)
  return sorted[math.floor((95 * #sorted + 99) / 100)]
end

-- Pure: the benchmark model -------------------------------------------------------------------------

local function big_lines()
  local lines = {}
  for i = 1, M.BIG_LINES do
    lines[i] = ("local v%04d = %d -- benchmark line %d"):format(i, i, i)
  end
  return lines
end

local function mod_lines(m)
  local lines = {}
  for i = 1, 40 do
    lines[i] = ("local m%02d_%02d = %d"):format(m, i, i)
  end
  return lines
end

local function join(lines)
  return table.concat(lines, "\n") .. "\n"
end

---PR k's edit of src/big.lua: lines [s, s+9] replaced, 3 lines inserted after them.
local function big_for_pr(k)
  local lines, out = big_lines(), {}
  local s = k * 300 + 1
  for i = 1, #lines do
    if i >= s and i <= s + 9 then
      out[#out + 1] = lines[i]:gsub("benchmark", ("pr%d"):format(k))
    else
      out[#out + 1] = lines[i]
    end
    if i == s + 9 then
      for j = 1, 3 do
        out[#out + 1] = ("local pr%d_new%d = true"):format(k, j)
      end
    end
  end
  return out
end

---@class lookout.bench.File
---@field path string
---@field content string
---@field additions integer
---@field deletions integer

---@class lookout.bench.Pr
---@field number integer
---@field title string
---@field author string
---@field head_ref string
---@field updated_at string  ISO-8601
---@field files lookout.bench.File[]
---@field head_oid string?   set once built
---@field base_oid string?

---@class lookout.bench.Model
---@field base table<string, string>  path → content on main
---@field prs lookout.bench.Pr[]      by number

---The benchmark repository and its 200 open PRs, as data.
---@return lookout.bench.Model
function M.model()
  local base = { [M.BIG] = join(big_lines()) }
  for m = 1, MODS do
    base[("src/mod%02d.lua"):format(m)] = join(mod_lines(m))
  end
  local prs = {}
  for n = 1, M.OPEN_PRS do
    local files = {}
    if n <= #M.TOUCHING then
      files[#files + 1] = { path = M.BIG, content = join(big_for_pr(n)), additions = 13, deletions = 10 }
    end
    if n == M.WIDE_PR then
      for m = 1, MODS do
        local lines = mod_lines(m)
        lines[10] = lines[10] .. " -- wide " .. m
        lines[20] = lines[20] .. " -- wide " .. m
        files[#files + 1] = { path = ("src/mod%02d.lua"):format(m), content = join(lines), additions = 2, deletions = 2 }
      end
    end
    if n > #M.TOUCHING then
      local doc = {}
      for i = 1, 5 do
        doc[i] = ("PR %d note %d"):format(n, i)
      end
      files[#files + 1] = { path = ("docs/pr%03d.md"):format(n), content = join(doc), additions = 5, deletions = 0 }
    end
    prs[n] = {
      number = n,
      title = ("benchmark PR %d"):format(n),
      author = ("author%d"):format(n % 7),
      head_ref = ("bench/pr-%d"):format(n),
      updated_at = os.date("!%Y-%m-%dT%H:%M:%SZ", EPOCH + (M.OPEN_PRS - n) * 60),
      files = files,
    }
  end
  return { base = base, prs = prs }
end

---The fast-import stream building main and every refs/pull/<n>/head of a model.
---@param model lookout.bench.Model
---@return string
function M.fast_import_stream(model)
  local out, mark = {}, 0
  local function blob(content)
    mark = mark + 1
    out[#out + 1] = ("blob\nmark :%d\ndata %d\n%s\n"):format(mark, #content, content)
    return mark
  end
  local function commit(ref, from, files, message, t)
    local marks = {}
    for i, f in ipairs(files) do
      marks[i] = blob(f.content)
    end
    mark = mark + 1
    local who = ("Lookout Bench <bench@lookout.invalid> %d +0000"):format(t)
    out[#out + 1] = ("commit %s\nmark :%d\nauthor %s\ncommitter %s\ndata %d\n%s\n"):format(ref, mark, who, who, #message, message)
    if from then
      out[#out + 1] = ("from :%d\n"):format(from)
    end
    for i, f in ipairs(files) do
      out[#out + 1] = ("M 100644 :%d %s\n"):format(marks[i], f.path)
    end
    out[#out + 1] = "\n"
    return mark
  end
  local base_files = {}
  for _, path in ipairs(vim.tbl_keys(model.base)) do
    base_files[#base_files + 1] = { path = path, content = model.base[path] }
  end
  table.sort(base_files, function(a, b)
    return a.path < b.path
  end)
  local main = commit("refs/heads/main", nil, base_files, "benchmark base", EPOCH)
  for n, pr in ipairs(model.prs) do
    commit(("refs/pull/%d/head"):format(n), main, pr.files, pr.title, EPOCH + n)
  end
  out[#out + 1] = "done\n"
  return table.concat(out)
end

-- Shell: the world --------------------------------------------------------------------------------------

local built ---@type lookout.bench.Model?

local function build(r)
  local model = M.model()
  local res = vim.system({ vim.env.LOOKOUT_REAL_GIT, "fast-import", "--quiet", "--done" }, {
    cwd = r.origin,
    stdin = M.fast_import_stream(model),
    text = true,
  }):wait()
  assert(res.code == 0, "fast-import failed: " .. (res.stderr or ""))
  r:query({ "fetch", "-q", "origin", "+refs/heads/main:refs/remotes/origin/main" })
  r:query({ "checkout", "-q", "-B", "main", "origin/main" })
  r:query({ "branch", "-q", "--set-upstream-to=origin/main", "main" })
  local base_oid = vim.trim(r:origin_git({ "rev-parse", "refs/heads/main" }))
  local heads = {}
  for line in r:origin_git({ "for-each-ref", "--format=%(refname) %(objectname)", "refs/pull/" }):gmatch("[^\n]+") do
    local n, oid = line:match("^refs/pull/(%d+)/head (%x+)$")
    heads[tonumber(n)] = oid
  end
  for n, pr in ipairs(model.prs) do
    pr.head_oid = assert(heads[n], "no head for PR " .. n)
    pr.base_oid = base_oid
  end
  built = model
end

---@class lookout.bench.World
---@field repo lookout.test.Repo  a fresh registered copy: work (main checked out, no PR objects) + origin
---@field model lookout.bench.Model

---A fresh copy of the benchmark world (built on first use in a run).
---@return lookout.bench.World
function M.world()
  local r = world.template("bench", build, { initial = false })
  return { repo = r, model = assert(built) }
end

-- Shell: stand-in gh responses ----------------------------------------------------------------------------

---@param pr lookout.bench.Pr
---@param slug string
local function default_node(pr, slug)
  local files = {}
  for i, f in ipairs(pr.files) do
    files[i] = { path = f.path, additions = f.additions, deletions = f.deletions }
  end
  return {
    number = pr.number,
    title = pr.title,
    url = ("https://github.com/%s/pull/%d"):format(slug, pr.number),
    isDraft = false,
    isCrossRepository = false,
    author = { login = pr.author },
    headRefName = pr.head_ref,
    headRefOid = pr.head_oid,
    baseRefName = "main",
    baseRefOid = pr.base_oid,
    updatedAt = pr.updated_at,
    files = { totalCount = #files, pageInfo = { hasNextPage = false, endCursor = vim.NIL }, nodes = files },
  }
end

---@class lookout.bench.GhOpts
---@field index_op string          operationName of the open-PR index query
---@field cursor_var string?       the index's page-cursor variable (default "after")
---@field detail_op string?        operationName of the PR-detail query
---@field number_var string?       the detail's PR-number variable (default "number")
---@field slug string?             "owner/name" (default "lookout/bench")
---@field node (fun(pr: lookout.bench.Pr, default: table): table)?    reshape an index node
---@field detail (fun(pr: lookout.bench.Pr, default: table): table)?  reshape a detail response

---Undelayed responses for the 200-PR index (two pages, cursor "page-1") and every PR's detail.
---@param w lookout.bench.World
---@param opts lookout.bench.GhOpts
---@return table<string, table[]>
function M.gh_responses(w, opts)
  local slug = opts.slug or "lookout/bench"
  local cursor_var = opts.cursor_var or "after"
  local pages = {}
  for p = 1, math.ceil(#w.model.prs / M.PAGE_SIZE) do
    local nodes = {}
    for n = (p - 1) * M.PAGE_SIZE + 1, math.min(p * M.PAGE_SIZE, #w.model.prs) do
      local pr = w.model.prs[n]
      local node = default_node(pr, slug)
      nodes[#nodes + 1] = opts.node and opts.node(pr, node) or node
    end
    local last = p * M.PAGE_SIZE >= #w.model.prs
    pages[p] = {
      data = {
        repository = {
          pullRequests = {
            totalCount = #w.model.prs,
            pageInfo = { hasNextPage = not last, endCursor = ("page-%d"):format(p) },
            nodes = nodes,
          },
        },
      },
    }
  end
  local index = {}
  for p = #pages, 2, -1 do
    index[#index + 1] = { stdout = pages[p], when = { [cursor_var] = ("page-%d"):format(p - 1) }, repeats = true }
  end
  index[#index + 1] = { stdout = pages[1], repeats = true }
  local responses = { [opts.index_op] = index }
  if opts.detail_op then
    local number_var = opts.number_var or "number"
    local details = {}
    for _, pr in ipairs(w.model.prs) do
      local body = { data = { repository = { pullRequest = default_node(pr, slug) } } }
      details[#details + 1] = { stdout = opts.detail and opts.detail(pr, body) or body, when = { [number_var] = pr.number }, repeats = true }
    end
    responses[opts.detail_op] = details
  end
  return responses
end

---Writes the benchmark scenario (gh_responses plus `extra` responses) for the stand-in gh.
---@param w lookout.bench.World
---@param opts lookout.bench.GhOpts
---@param extra table<string, table|table[]>?
function M.scenario(w, opts, extra)
  return gh.scenario({ responses = vim.tbl_extend("force", M.gh_responses(w, opts), extra or {}) })
end

-- Shell: the sampler --------------------------------------------------------------------------------------

---@class lookout.bench.Spec
---@field label string
---@field budget_ms number
---@field dispatch fun(done: fun())          the timed call; t0 is taken just before it
---@field event string?                      User autocmd pattern ending a sample (nil: `done` ends it)
---@field match (fun(ev: table): boolean)?   which of those autocmds count (default: any)
---@field before (fun(i: integer, warmup: boolean))?  untimed, before each dispatch
---@field after (fun(i: integer, warmup: boolean))?   untimed, after each sample
---@field subtract_ms number?               subtracted from every sample (a configured debounce)
---@field warmups integer?
---@field samples integer?
---@field load number?                      host-load factor, at least 1 (default support.budget.load())

---@class lookout.bench.Result
---@field label string
---@field budget_ms number   as declared
---@field limit_ms number    what the samples were judged against: budget_ms times the load factor
---@field samples number[]      ms; a sample that hit its cap is recorded at the cap
---@field capped integer[]      indexes of samples that hit the cap
---@field over integer          samples over budget
---@field stopped_early boolean the second over-budget sample ended the measurement
---@field p95 number?           nil when stopped early
---@field breached boolean

---One dispatch, waited for at most `cap` ms: how long it took, and whether it was still under way at the cap.
---@param spec lookout.bench.Spec
---@param cap number
---@return number ms, boolean capped
local function sample(spec, cap)
  local done_at
  local function done()
    done_at = done_at or vim.uv.hrtime()
  end
  local au
  if spec.event then
    au = vim.api.nvim_create_autocmd("User", {
      pattern = spec.event,
      callback = function(ev)
        if spec.match == nil or spec.match(ev) then
          done()
        end
      end,
    })
  end
  -- A timer counts from the loop's cached time (libuv 1.48, Neovim 0.10), which samples that end at once never
  -- refresh: without this, one that `dispatch` starts fires early by as long as the loop has not run.
  vim.uv.update_time()
  local t0 = vim.uv.hrtime()
  spec.dispatch(done)
  vim.wait(cap + (spec.subtract_ms or 0), function()
    return done_at ~= nil
  end, 1)
  if au then
    pcall(vim.api.nvim_del_autocmd, au)
  end
  if done_at == nil then
    return cap, true
  end
  return (done_at - t0) / 1e6 - (spec.subtract_ms or 0), false
end

---Measures one budget (AD-16). Never raises for a breach: see assert_budget.
---@param spec lookout.bench.Spec
---@return lookout.bench.Result
function M.measure(spec)
  assert(type(spec.dispatch) == "function" and type(spec.budget_ms) == "number", "measure: dispatch and budget_ms are required")
  local load = spec.load or budget.load()
  assert(type(load) == "number" and load >= 1, "measure: load is a factor of at least 1")
  local limit = spec.budget_ms * load
  local cap = 2 * limit
  for i = 1, spec.warmups or M.WARMUPS do
    if spec.before then
      spec.before(i, true)
    end
    local _, unfinished = sample(spec, math.max(cap, budget.WAIT_MS))
    if spec.after then
      spec.after(i, true)
    end
    if unfinished then
      break -- the samples say so, each capped
    end
  end
  local result = { label = spec.label or "sample", budget_ms = spec.budget_ms, limit_ms = limit, samples = {}, capped = {}, over = 0, stopped_early = false, breached = false }
  for i = 1, spec.samples or M.SAMPLES do
    if spec.before then
      spec.before(i, false)
    end
    local ms, capped = sample(spec, cap)
    if spec.after then
      spec.after(i, false)
    end
    result.samples[i] = ms
    if capped then
      result.capped[#result.capped + 1] = i
    end
    if ms > limit then
      result.over = result.over + 1
      if result.over >= 2 then
        result.stopped_early = i < (spec.samples or M.SAMPLES)
        result.breached = true
        break
      end
    end
  end
  if not result.stopped_early then
    result.p95 = M.p95(result.samples)
    result.breached = result.p95 > limit
  end
  return result
end

---One line naming the p95 (or the early stop) and every sample.
---@param r lookout.bench.Result
---@return string
function M.describe(r)
  local parts = {}
  local capped = {}
  for _, i in ipairs(r.capped) do
    capped[i] = true
  end
  for i, ms in ipairs(r.samples) do
    parts[i] = capped[i] and (">%.1f"):format(ms) or ("%.1f"):format(ms)
  end
  local head = r.p95 and ("p95 %.1f ms"):format(r.p95) or ("stopped at the second over-budget sample of %d"):format(#r.samples)
  local bound = r.limit_ms == r.budget_ms and ("budget %d ms"):format(r.budget_ms)
    or ("budget %d ms (%.0f ms on this host's load)"):format(r.budget_ms, r.limit_ms)
  return ("%s: %s, %s; samples (ms): %s"):format(r.label, head, bound, table.concat(parts, ", "))
end

---Raises when the budget is breached, with the p95 and every sample.
---@param r lookout.bench.Result
---@return lookout.bench.Result
function M.assert_budget(r)
  if r.breached then
    error(M.describe(r), 2)
  end
  return r
end

return M
