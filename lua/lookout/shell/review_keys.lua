-- The review tabs' keys on their buffers (AD-17, FR-037, FR-075). A port made by `new`, one per Session,
-- binds buffer-local normal-mode maps (desc "lookout: <desc>", nowait) on each buffer `attach` hands it:
-- every action with a handler that binds in that buffer kind and applies to the tab's target kind, under
-- the lhs core/review_keys.resolve gives for the user's keys. A press runs the action's one handler with
-- the tab, the buffer kind, the cursor line and, in the panel, the PanelAction of that line. `ranged` gives
-- an action a Visual-mode twin under the same lhs in the buffers showing a file's lines (object and
-- worktree): it leaves Visual mode and hands its handler the selection's lines.
--
-- The port owns `help` (g?): the registered keys that apply to the tab's target, listed in shell/help_view; for a tab
-- that reviews nothing it opens nothing and says so through `notify` at WARN. Which keys bind and how
-- help words them is core/review_keys'; this module only maps, dispatches and opens.
--
-- A buffer belongs to every review tab that attached it: a real worktree file can show in two, and so can an
-- object buffer, also in tabs of two Sessions (two worktrees of one repository, ADR-0032). Its maps are the
-- buffer's, whoever set them, so what each buffer carries is kept once for all ports (`attached`), and each
-- claim names the port that made it. The maps are those of the tab the buffer is used in, as its window is
-- entered: in a tab with no claim on it (the user's own window on a reviewed file) the buffer has none, and
-- every key there is the user's. Shown nowhere current, it has the latest attach's. A press runs for the tab it
-- is pressed in, through that tab's port. `detach` removes a tab's claim, and the maps go with the last claim.
-- Closing the tabpage drops that tab's claims here (TabClosed); a review that ends while its tabpage stays open detaches each buffer it attached itself
-- (Review:close does), or the maps on a real worktree file outlive it. A wiped buffer is forgotten. A
-- buffer-local map the user set over one of lookout's lhs is left alone: detach does not delete it, and
-- no later map pass (a register, a re-attach) replaces it while it holds the lhs. Once the user removes
-- it, the next map pass binds lookout's key there again.

local core = require("lookout.core.review_keys")
local help_view = require("lookout.shell.help_view")
local tab_view = require("lookout.shell.tab")

local M = {}

---@type lookout.ReviewBufKind[]
local BUF_KINDS = { "panel", "object", "worktree", "thread" }

---The buffer kinds a ranged action's twin is mapped in: the ones showing a file's lines.
local FILE_KINDS = { object = true, worktree = true }

---What the port reads from the review tab it serves.
---@class lookout.ReviewKeysDeps
---@field config lookout.Config
---@field target_kind fun(tab: integer): lookout.ReviewTargetKind?   -- nil: the tab reviews nothing (gone or closed)
---@field panel_action fun(tab: integer, line: integer): lookout.PanelAction?   -- the panel line's action
---@field notify lookout.NotifyFn   -- says g? found no review in its tab

---What a port binds: its keys as the user's config resolves them, and the handlers registered so far.
---@class lookout.review_keys.Bound
---@field deps lookout.ReviewKeysDeps
---@field resolved lookout.ResolvedReviewKey[]
---@field handlers table<lookout.ReviewActionId, fun(ctx: lookout.ReviewKeyCtx)>
---@field ranged table<lookout.ReviewActionId, lookout.RangedKeyHandler>

---One review tab's claim on a buffer: the kind the tab shows it as, the tab's target kind and its port.
---@class lookout.review_keys.Claim
---@field tab integer
---@field port lookout.review_keys.Bound
---@field buf_kind lookout.ReviewBufKind
---@field target lookout.ReviewTargetKind

---A map set here: its mode, lhs and callback, so only that map is ever deleted.
---@class lookout.review_keys.Map
---@field mode "n"|"x"
---@field lhs string
---@field fn fun()

---An attached buffer: its claims (latest last), the one its maps are of, its maps, the lhs the user took over
---and its BufWipeout autocmd.
---@class lookout.review_keys.Attached
---@field claims lookout.review_keys.Claim[]
---@field mapped lookout.review_keys.Claim?   nil: none, in a tab that does not review it
---@field maps lookout.review_keys.Map[]
---@field taken table<string, true>   mode and lhs where the user set a buffer-local map over lookout's
---@field on_wipe integer

local attached = {} ---@type table<integer, lookout.review_keys.Attached>  every port's, by buffer
local group = vim.api.nvim_create_augroup("lookout.review_keys", { clear = true })

---True when `map` is still the buffer-local map of its lhs in `bufnr`, not one the user set over it.
---@param bufnr integer
---@param map lookout.review_keys.Map
---@return boolean
local function still_ours(bufnr, map)
  return vim.api.nvim_buf_call(bufnr, function()
    local m = vim.fn.maparg(map.lhs, map.mode, false, true)
    return m.buffer == 1 and m.callback == map.fn
  end)
end

---True when a buffer-local map of `mode` holds `lhs` in `bufnr`.
---@param bufnr integer
---@param mode "n"|"x"
---@param lhs string
---@return boolean
local function held(bufnr, mode, lhs)
  return vim.api.nvim_buf_call(bufnr, function()
    return vim.fn.maparg(lhs, mode, false, true).buffer == 1
  end)
end

---Deletes the maps set here that are still lookout's own; an lhs the user set a map over since is left
---alone and remembered as taken.
---@param bufnr integer
---@param entry lookout.review_keys.Attached
local function unmap(bufnr, entry)
  for _, map in ipairs(entry.maps) do
    if still_ours(bufnr, map) then
      vim.keymap.del(map.mode, map.lhs, { buffer = bufnr })
    else
      entry.taken[map.mode .. map.lhs] = true
    end
  end
  entry.maps = {}
end

---True when `lhs` is the user's in `mode` in `bufnr`: they set a map over lookout's there and it still holds it.
---An lhs whose map the user removed since is lookout's again.
---@param bufnr integer
---@param entry lookout.review_keys.Attached
---@param mode "n"|"x"
---@param lhs string
---@return boolean
local function users(bufnr, entry, mode, lhs)
  if entry.taken[mode .. lhs] and held(bufnr, mode, lhs) then
    return true
  end
  entry.taken[mode .. lhs] = nil
  return false
end

---`claims` without `tab`'s.
---@param claims lookout.review_keys.Claim[]
---@param tab integer
---@return lookout.review_keys.Claim[]
local function without(claims, tab)
  return vim.tbl_filter(function(c)
    return c.tab ~= tab
  end, claims)
end

---The current tab's claim on `entry`'s buffer: the one a press runs for.
---@param entry lookout.review_keys.Attached
---@return lookout.review_keys.Claim?
local function claim_here(entry)
  local here = vim.api.nvim_get_current_tabpage()
  return vim.iter(entry.claims):find(function(c)
    return c.tab == here
  end)
end

---The claim `bufnr`'s maps follow: in the current window the current tab's, nil when it has none; elsewhere the
---current tab's, else the latest.
---@param bufnr integer
---@param entry lookout.review_keys.Attached
---@return lookout.review_keys.Claim?
local function claim_mapped(bufnr, entry)
  local here = claim_here(entry)
  if here or bufnr == vim.api.nvim_get_current_buf() then
    return here
  end
  return entry.claims[#entry.claims]
end

---Runs a press in `bufnr` for the tab it is made in: none when an autocommand was held back, so that the maps
---are still another tab's. That tab's port may have no handler for `id` when the maps are another port's.
---@param bufnr integer
---@param id lookout.ReviewActionId
local function press(bufnr, id)
  local c = claim_here(attached[bufnr])
  local handler = c and c.port.handlers[id]
  if c and handler then
    local line = vim.api.nvim_win_get_cursor(0)[1]
    handler({
      tab = c.tab,
      bufnr = bufnr,
      buf_kind = c.buf_kind,
      line = line,
      action = c.buf_kind == "panel" and c.port.deps.panel_action(c.tab, line) or nil,
    })
  end
end

---As `press`, for a twin: leaves Visual mode and hands on the selection's lines.
---@param bufnr integer
---@param id lookout.ReviewActionId
local function press_ranged(bufnr, id)
  local c = claim_here(attached[bufnr])
  local a, b = vim.fn.line("v"), vim.fn.line(".") -- read while Visual mode still marks the selection
  vim.cmd("normal! \27")
  local handler = c and c.port.ranged[id]
  if c and handler then
    local range = { first = math.min(a, b), last = math.max(a, b) }
    handler({ tab = c.tab, bufnr = bufnr, buf_kind = c.buf_kind, line = range.first }, range)
  end
end

---Maps, in place of the buffer's earlier maps, every handled action of the port and buffer kind of the claim the
---maps follow (claim_mapped) that applies to its target, except at an lhs the user took over. None without one.
---@param bufnr integer
---@param entry lookout.review_keys.Attached
local function map(bufnr, entry)
  unmap(bufnr, entry)
  local c = claim_mapped(bufnr, entry)
  entry.mapped = c
  if not c then
    return
  end
  local function bind(mode, r, run)
    if users(bufnr, entry, mode, r.lhs) then
      return
    end
    local function fn()
      run(bufnr, r.spec.id)
    end
    vim.keymap.set(mode, r.lhs, fn, { buffer = bufnr, nowait = true, desc = "lookout: " .. r.spec.desc })
    entry.maps[#entry.maps + 1] = { mode = mode, lhs = r.lhs, fn = fn }
  end
  for _, r in ipairs(c.port.resolved) do
    if r.buf_kind == c.buf_kind and core.applies(r.spec, c.target) then
      if c.port.handlers[r.spec.id] then
        bind("n", r, press)
      end
      if FILE_KINDS[c.buf_kind] and c.port.ranged[r.spec.id] then
        bind("x", r, press_ranged)
      end
    end
  end
end

---After the buffer's claims changed: its maps anew, or, with no claim left, no maps and the
---buffer forgotten.
---@param bufnr integer
---@param entry lookout.review_keys.Attached
local function settle(bufnr, entry)
  if #entry.claims > 0 then
    map(bufnr, entry)
    return
  end
  unmap(bufnr, entry)
  vim.api.nvim_del_autocmd(entry.on_wipe)
  attached[bufnr] = nil
end

-- WinEnter too: going to another tab whose current window shows the same buffer enters no buffer.
vim.api.nvim_create_autocmd({ "BufEnter", "WinEnter" }, {
  group = group,
  callback = function()
    local bufnr = vim.api.nvim_get_current_buf()
    local entry = attached[bufnr]
    if entry and claim_mapped(bufnr, entry) ~= entry.mapped then
      map(bufnr, entry)
    end
  end,
})

vim.api.nvim_create_autocmd("TabClosed", {
  group = group,
  callback = function()
    for bufnr, entry in pairs(attached) do
      local open = vim.tbl_filter(function(c)
        return tab_view.is_open(c.tab)
      end, entry.claims)
      if #open < #entry.claims then
        entry.claims = open
        settle(bufnr, entry)
      end
    end
  end,
})

---A new key port over `deps`. Resolves `deps.config.keys` once; raises on a clash config.parse and
---core/review_keys.conflicts refuse (a caller defect).
---@param deps lookout.ReviewKeysDeps
---@return lookout.ReviewKeysPort
function M.new(deps)
  ---@type lookout.review_keys.Bound
  local self = { deps = deps, resolved = core.resolve(core.SPECS, deps.config.keys), handlers = {}, ranged = {} }

  ---Keeps `handler` as `kept`'s one for `id`, mapped at once in every buffer whose maps are this port's. Raises
  ---on an id outside the registry or one that already has a handler (help is the port's own).
  ---@param op "register"|"ranged"
  ---@param kept table<lookout.ReviewActionId, function>
  ---@param id lookout.ReviewActionId
  ---@param handler function
  local function keep(op, kept, id, handler)
    if not vim.list_contains(core.ACTIONS, id) then
      error(("review_keys.%s: %s is no review action"):format(op, tostring(id)), 3)
    elseif kept[id] then
      error(("review_keys.%s: %s already has a handler"):format(op, id), 3)
    end
    kept[id] = handler
    for bufnr, entry in pairs(attached) do
      if entry.mapped and entry.mapped.port == self then
        map(bufnr, entry)
      end
    end
  end

  ---Opens the keys that apply to `tab`'s target; a tab that reviews nothing gets a WARN notice instead.
  ---@param tab integer
  local function help(tab)
    local target = deps.target_kind(tab)
    if target == nil then
      deps.notify("lookout: no review in this tab, so no review keys to list", vim.log.levels.WARN)
      return
    end
    local registered = {}
    for id in pairs(self.handlers) do
      registered[id] = true
    end
    help_view.open(core.help_lines(self.resolved, registered, target), deps.config)
  end

  self.handlers.help = function(ctx)
    help(ctx.tab)
  end

  ---@type lookout.ReviewKeysPort
  local port = { ---@diagnostic disable-line: missing-fields
    help = help,
  }

  ---The one handler of `id` in Normal mode.
  function port.register(id, handler)
    keep("register", self.handlers, id, handler)
  end

  ---The one handler of `id`'s Visual-mode twin.
  function port.ranged(id, handler)
    keep("ranged", self.ranged, id, handler)
  end

  ---Binds `bufnr` as `buf_kind` of review tab `tab`, replacing that tab's earlier claim on it. Raises on
  ---a buffer kind outside the closed set, or a tab that reviews nothing (attach follows the target's
  ---resolution).
  function port.attach(tab, bufnr, buf_kind)
    if not vim.list_contains(BUF_KINDS, buf_kind) then
      error(("review_keys.attach: buffer kind %s is none of %s"):format(tostring(buf_kind), table.concat(BUF_KINDS, ", ")), 2)
    end
    local target = deps.target_kind(tab)
    if target == nil then
      error(("review_keys.attach: tab %d has no review target"):format(tab), 2)
    end
    local entry = attached[bufnr]
    if entry == nil then
      entry = {
        claims = {},
        maps = {},
        taken = {},
        on_wipe = vim.api.nvim_create_autocmd("BufWipeout", {
          group = group,
          buffer = bufnr,
          once = true,
          callback = function()
            attached[bufnr] = nil
          end,
        }),
      }
      attached[bufnr] = entry
    end
    entry.claims = without(entry.claims, tab)
    entry.claims[#entry.claims + 1] = { tab = tab, port = self, buf_kind = buf_kind, target = target }
    map(bufnr, entry)
  end

  ---Drops `tab`'s claim on `bufnr`: with no claim left its maps go and the buffer is forgotten, so a
  ---later `register` leaves it unmapped until it is attached again. Does nothing for a buffer the tab
  ---never attached, or one wiped since.
  function port.detach(tab, bufnr)
    local entry = attached[bufnr]
    if entry then
      entry.claims = without(entry.claims, tab)
      settle(bufnr, entry)
    end
  end

  return port
end

return M
