-- The review tab's keys on its buffers (AD-17, FR-037, FR-075). A port made by `new` binds buffer-local
-- normal-mode maps (desc "lookout: <desc>", nowait) on each buffer `attach` hands it: every action with a
-- handler that binds in that buffer kind and applies to the tab's target kind, under the lhs
-- core/review_keys.resolve gives for the user's keys. A press runs the action's one handler with the
-- tab, the buffer kind, the cursor line and, in the panel, the PanelAction of that line. The port owns
-- `help` (g?): the registered keys that apply to the tab's target, listed in shell/help_view; for a tab
-- that reviews nothing it opens nothing and says so through `notify` at WARN. Which keys bind and how
-- help words them is core/review_keys'; this module only maps, dispatches and opens.
--
-- A buffer belongs to every review tab that attached it (a real worktree file can show in two); its
-- maps follow the latest attach, and a press runs for the tab it is pressed in. `detach` removes a
-- tab's claim, and the maps go with the last claim. Closing the tabpage drops that tab's claims here
-- (TabClosed); a review that ends while its tabpage stays open detaches each buffer it attached itself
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

---What the port reads from the review tab it serves.
---@class lookout.ReviewKeysDeps
---@field config lookout.Config
---@field target_kind fun(tab: integer): lookout.ReviewTargetKind?   -- nil: the tab reviews nothing (gone or closed)
---@field panel_action fun(tab: integer, line: integer): lookout.PanelAction?   -- the panel line's action
---@field notify lookout.NotifyFn   -- says g? found no review in its tab

---One review tab's claim on a buffer: the kind the tab shows it as and the tab's target kind.
---@class lookout.review_keys.Claim
---@field tab integer
---@field buf_kind lookout.ReviewBufKind
---@field target lookout.ReviewTargetKind

---A map this port set: its lhs and callback, so only that map is ever deleted.
---@class lookout.review_keys.Map
---@field lhs string
---@field fn fun()

---An attached buffer: its claims (latest last; the maps follow it), its maps, the lhs the user took over
---and its BufWipeout autocmd.
---@class lookout.review_keys.Attached
---@field claims lookout.review_keys.Claim[]
---@field maps lookout.review_keys.Map[]
---@field taken table<string, true>   lhs where the user set a buffer-local map over lookout's
---@field on_wipe integer

local ports = 0 -- ports made so far: each gets its own autocmd group

---True when `map` is still the buffer-local map of its lhs in `bufnr`, not one the user set over it.
---@param bufnr integer
---@param map lookout.review_keys.Map
---@return boolean
local function still_ours(bufnr, map)
  return vim.api.nvim_buf_call(bufnr, function()
    local m = vim.fn.maparg(map.lhs, "n", false, true)
    return m.buffer == 1 and m.callback == map.fn
  end)
end

---True when a buffer-local normal-mode map holds `lhs` in `bufnr`.
---@param bufnr integer
---@param lhs string
---@return boolean
local function held(bufnr, lhs)
  return vim.api.nvim_buf_call(bufnr, function()
    return vim.fn.maparg(lhs, "n", false, true).buffer == 1
  end)
end

---Deletes the maps this port set that are still its own; an lhs the user set a map over since is left
---alone and remembered as taken.
---@param bufnr integer
---@param entry lookout.review_keys.Attached
local function unmap(bufnr, entry)
  for _, map in ipairs(entry.maps) do
    if still_ours(bufnr, map) then
      vim.keymap.del("n", map.lhs, { buffer = bufnr })
    else
      entry.taken[map.lhs] = true
    end
  end
  entry.maps = {}
end

---True when `lhs` is the user's in `bufnr`: they set a map over lookout's there and it still holds it.
---An lhs whose map the user removed since is lookout's again.
---@param bufnr integer
---@param entry lookout.review_keys.Attached
---@param lhs string
---@return boolean
local function users(bufnr, entry, lhs)
  if entry.taken[lhs] and held(bufnr, lhs) then
    return true
  end
  entry.taken[lhs] = nil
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

---A new key port over `deps`. Resolves `deps.config.keys` once; raises on a clash config.parse and
---core/review_keys.conflicts refuse (a caller defect).
---@param deps lookout.ReviewKeysDeps
---@return lookout.ReviewKeysPort
function M.new(deps)
  local resolved = core.resolve(core.SPECS, deps.config.keys)
  local handlers = {} ---@type table<lookout.ReviewActionId, fun(ctx: lookout.ReviewKeyCtx)>
  local attached = {} ---@type table<integer, lookout.review_keys.Attached>
  ports = ports + 1
  local group = vim.api.nvim_create_augroup("lookout.review_keys." .. ports, { clear = true })

  ---The claim a press in `bufnr` runs for: the current tab's, else the latest.
  ---@param entry lookout.review_keys.Attached
  ---@return lookout.review_keys.Claim
  local function claim_pressed(entry)
    local here = vim.api.nvim_get_current_tabpage()
    for _, c in ipairs(entry.claims) do
      if c.tab == here then
        return c
      end
    end
    return entry.claims[#entry.claims]
  end

  ---@param bufnr integer
  ---@param id lookout.ReviewActionId
  local function press(bufnr, id)
    local c = claim_pressed(attached[bufnr])
    local line = vim.api.nvim_win_get_cursor(0)[1]
    handlers[id]({
      tab = c.tab,
      buf_kind = c.buf_kind,
      line = line,
      action = c.buf_kind == "panel" and deps.panel_action(c.tab, line) or nil,
    })
  end

  ---Maps, in place of the buffer's earlier maps, every handled action of the latest claim's buffer
  ---kind that applies to its target, except at an lhs the user took over.
  ---@param bufnr integer
  ---@param entry lookout.review_keys.Attached
  local function map(bufnr, entry)
    unmap(bufnr, entry)
    local c = entry.claims[#entry.claims]
    for _, r in ipairs(resolved) do
      local id = r.spec.id
      if r.buf_kind == c.buf_kind and handlers[id] and core.applies(r.spec, c.target) and not users(bufnr, entry, r.lhs) then
        local fn = function()
          press(bufnr, id)
        end
        vim.keymap.set("n", r.lhs, fn, { buffer = bufnr, nowait = true, desc = "lookout: " .. r.spec.desc })
        entry.maps[#entry.maps + 1] = { lhs = r.lhs, fn = fn }
      end
    end
  end

  ---After the buffer's claims changed: maps for the latest claim, or, with none left, no maps and the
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

  ---Opens the keys that apply to `tab`'s target; a tab that reviews nothing gets a WARN notice instead.
  ---@param tab integer
  local function help(tab)
    local target = deps.target_kind(tab)
    if target == nil then
      deps.notify("lookout: no review in this tab, so no review keys to list", vim.log.levels.WARN)
      return
    end
    local registered = {}
    for id in pairs(handlers) do
      registered[id] = true
    end
    help_view.open(core.help_lines(resolved, registered, target), deps.config)
  end

  handlers.help = function(ctx)
    help(ctx.tab)
  end

  ---@type lookout.ReviewKeysPort
  local port = { ---@diagnostic disable-line: missing-fields
    help = help,
  }

  ---The one handler of `id`, mapped at once in every attached buffer where `id` acts. Raises on an id
  ---outside the registry or one that already has a handler (help is the port's own).
  function port.register(id, handler)
    if not vim.list_contains(core.ACTIONS, id) then
      error(("review_keys.register: %s is no review action"):format(tostring(id)), 2)
    end
    if handlers[id] then
      error(("review_keys.register: %s already has a handler"):format(id), 2)
    end
    handlers[id] = handler
    for bufnr, entry in pairs(attached) do
      map(bufnr, entry)
    end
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
    entry.claims[#entry.claims + 1] = { tab = tab, buf_kind = buf_kind, target = target }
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

  return port
end

return M
