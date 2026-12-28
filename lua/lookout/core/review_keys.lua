-- The review tab's key registry (AD-17, FR-037, FR-075): every review-tab action declared once (SPECS),
-- `resolve` applying the user's remaps and `false`, `conflicts` naming the clashes they cause, `help_lines` for g?, and
-- whose keys a buffer that several review tabs show has (`claim_of`, `claim_followed`).
--
-- Within one buffer kind an lhs runs one action, whoever set it: `conflicts` hands every binding, the user's and the
-- defaults, to core/key_clashes. config.parse refuses what it names, so a clash in `resolve` is a caller defect and
-- raises.

local key_clashes = require("lookout.core.key_clashes")
local target_kind = require("lookout.core.target_kind")

local M = {}

---@type lookout.ReviewBufKind[]
local BUF_KINDS = { "panel", "object", "worktree", "thread" }

---Where a buffer kind's keys act, as g? names it.
---@type table<lookout.ReviewBufKind, string>
local PLACES = { panel = "panel", object = "snapshot files", worktree = "editable files", thread = "thread view" }

---An action of the panel, the object buffers and the worktree buffers. `worktree_lhs` replaces `lhs`
---in worktree buffers, where the bare key would shadow Vim's.
---@param id lookout.ReviewActionId
---@param lhs string
---@param desc string
---@param worktree_lhs string?
---@return lookout.ReviewKeySpec
local function tab_wide(id, lhs, desc, worktree_lhs)
  return { id = id, lhs = lhs, desc = desc, buffers = { "panel", "object", "worktree" }, worktree_lhs = worktree_lhs }
end

---An action of the panel alone, on every target kind unless `targets` names some.
---@param id lookout.ReviewActionId
---@param lhs string
---@param desc string
---@param targets lookout.ReviewTargetKind[]?
---@return lookout.ReviewKeySpec
local function panel(id, lhs, desc, targets)
  return { id = id, lhs = lhs, desc = desc, buffers = { "panel" }, targets = targets }
end

---Every review-tab action, in g? order.
---@type lookout.ReviewKeySpec[]
M.SPECS = {
  tab_wide("next_hunk", "]c", "next hunk"),
  tab_wide("prev_hunk", "[c", "previous hunk"),
  tab_wide("next_file", "]f", "next file"),
  tab_wide("prev_file", "[f", "previous file"),
  tab_wide("next_unviewed", "]u", "next unviewed file"),
  tab_wide("next_thread", "]t", "next thread or draft"),
  tab_wide("prev_thread", "[t", "previous thread or draft"),
  tab_wide("thread_peek", "K", "peek the thread on the line, else the LSP hover"),
  tab_wide("goto_worktree", "gF", "open the line in the working tree"),
  tab_wide("toggle_layout", "t", "toggle inline and side-by-side diff", "<leader>rt"),
  tab_wide("browse", "gx", "open in the browser"),
  panel("help", "g?", "list the review keys"),
  panel("submit", "s", "submit the review", target_kind.PR),
  panel("refresh", "R", "refresh the review"),
  panel("interdiff", "i", "show what changed since your last review", { "open_pr" }),
  panel("caught_up", "D", "mark the catch-up done", { "since_last_look" }),
  panel("expand_diff", "=", "expand or collapse the file's diff"),
  panel("toggle_viewed", "<Space>", "toggle viewed, then go to the next unviewed file"),
  panel("open", "<CR>", "open the line: file, commit, thread or section"),
  panel("widen", "<BS>", "widen back to the whole review"),
  panel("close", "q", "close the review"),
  tab_wide("comment", "c", "comment on the line or range", "<leader>rc"),
  tab_wide("suggest", "S", "suggest a change to the lines", "<leader>rS"),
  tab_wide("file_comment", "C", "comment on the file", "<leader>rC"),
  panel("copy_notes", "y", "copy the local notes as markdown", target_kind.LOCAL),
}

---The action ids, in SPECS order: the review-tab actions config's `keys` accepts.
---@type lookout.ReviewActionId[]
M.ACTIONS = vim.tbl_map(function(spec)
  return spec.id
end, M.SPECS)

-- Bindings --------------------------------------------------------------------------------

---One action bound in one buffer kind (`place`), under the setting that rules it there.
---@class lookout.review_keys.Binding : lookout.KeyBinding
---@field spec lookout.ReviewKeySpec
---@field place lookout.ReviewBufKind

---The setting that rules `spec` in a `kind` buffer: its config path, the user's value (nil: unset) and
---the default it falls back to.
---@param spec lookout.ReviewKeySpec
---@param kind lookout.ReviewBufKind
---@param user_keys lookout.ReviewKeyConfig
---@return string path   keys.<id>, or keys.worktree.<id> where worktree_lhs rules
---@return string|false|nil value
---@return string default
local function setting_of(spec, kind, user_keys)
  if kind == "worktree" and spec.worktree_lhs then
    return "keys.worktree." .. spec.id, (user_keys.worktree or {})[spec.id], spec.worktree_lhs
  end
  return "keys." .. spec.id, user_keys[spec.id], spec.lhs
end

---Every enabled binding, in SPECS order then buffer-kind order.
---@param specs lookout.ReviewKeySpec[]
---@param user_keys lookout.ReviewKeyConfig
---@return lookout.review_keys.Binding[]
local function bindings(specs, user_keys)
  local out = {}
  for _, spec in ipairs(specs) do
    for _, kind in ipairs(BUF_KINDS) do
      if vim.list_contains(spec.buffers, kind) then
        local path, value, default = setting_of(spec, kind, user_keys)
        local lhs = value == nil and default or value
        if lhs then
          out[#out + 1] = {
            spec = spec,
            place = kind,
            lhs = lhs,
            setting = value == nil and path .. " (default)" or path,
          }
        end
      end
    end
  end
  return out
end

-- Spec defects ----------------------------------------------------------------------------------------

local function is_text(v)
  return type(v) == "string" and v ~= ""
end

---True when `list` is a non-empty list of members of `allowed`.
local function some_of(list, allowed)
  return type(list) == "table"
    and #list > 0
    and vim.iter(list):all(function(x)
      return vim.list_contains(allowed, x)
    end)
end

---Raises on a defect of `specs`, or of `user_keys.worktree` against them: both come from code, never
---from the user (config.parse refuses an unknown keys.worktree entry).
---@param specs lookout.ReviewKeySpec[]
---@param user_keys lookout.ReviewKeyConfig
local function check(specs, user_keys)
  local function defect(msg)
    error("review_keys: " .. msg, 0)
  end
  local declared, has_worktree_lhs = {}, {}
  for i, spec in ipairs(specs) do
    local at = ("spec %d (%s)"):format(i, tostring(spec.id))
    if not is_text(spec.id) or spec.id == "worktree" then
      defect(at .. ": an action id is a non-empty name other than worktree, which keys.worktree holds")
    elseif declared[spec.id] then
      defect(at .. " is declared twice")
    elseif not (is_text(spec.lhs) and is_text(spec.desc)) then
      defect(at .. " needs a non-empty lhs and desc")
    elseif not some_of(spec.buffers, BUF_KINDS) then
      defect(at .. ": buffers must list some of " .. table.concat(BUF_KINDS, ", "))
    elseif spec.targets ~= nil and not some_of(spec.targets, target_kind.ALL) then
      defect(at .. ": targets, when given, must list some of " .. table.concat(target_kind.ALL, ", "))
    elseif spec.worktree_lhs ~= nil and not (is_text(spec.worktree_lhs) and vim.list_contains(spec.buffers, "worktree")) then
      defect(at .. ": a worktree lhs needs a worktree buffer and must be a non-empty string")
    end
    declared[spec.id] = true
    has_worktree_lhs[spec.id] = spec.worktree_lhs ~= nil
  end
  for id in pairs(user_keys.worktree or {}) do
    if not has_worktree_lhs[id] then
      defect(("keys.worktree.%s: %s has no worktree lhs"):format(id, tostring(id)))
    end
  end
  local defaults = key_clashes.problems(bindings(specs, {}))
  if #defaults > 0 then
    defect("the defaults clash: " .. table.concat(defaults, "; "))
  end
end

-- The module ------------------------------------------------------------------------------------------

---The clashes `user_keys` causes among themselves and with the defaults, as core/key_clashes words them: one
---line per pair of settings that meet, naming every buffer kind where they do. Raises on spec defects.
---@param specs lookout.ReviewKeySpec[]
---@param user_keys lookout.ReviewKeyConfig
---@return string[]
function M.conflicts(specs, user_keys)
  check(specs, user_keys)
  return key_clashes.problems(bindings(specs, user_keys))
end

---Every enabled action in each of its buffer kinds under the lhs that rules there: the user's keys.<id>
---(keys.worktree.<id> in worktree buffers for an action with a worktree lhs), else the default; false
---leaves it unbound. In SPECS order, then panel, object, worktree, thread. Entries of parsed Config keys
---that name no action (overlay keys, views) are not read. Raises on spec defects and on any clash, which
---a Config that config.parse accepted cannot hold.
---@param specs lookout.ReviewKeySpec[]
---@param user_keys lookout.ReviewKeyConfig
---@return lookout.ResolvedReviewKey[]
function M.resolve(specs, user_keys)
  check(specs, user_keys)
  local binds = bindings(specs, user_keys)
  local found = key_clashes.problems(binds)
  if #found > 0 then
    error("review_keys: keys that config.parse refuses: " .. table.concat(found, "; "), 0)
  end
  return vim.tbl_map(function(b)
    return { lhs = b.lhs, buf_kind = b.place, spec = b.spec }
  end, binds)
end

---True when the action applies to a review of `kind`.
---@param spec lookout.ReviewKeySpec
---@param kind lookout.ReviewTargetKind
---@return boolean
function M.applies(spec, kind)
  return spec.targets == nil or vim.list_contains(spec.targets, kind)
end

---Tab `tab`'s claim on a buffer, the one a key pressed there runs for; nil when the tab does not review it.
---@generic C: { tab: integer }
---@param claims C[]   one per tab, the latest last
---@param tab integer
---@return C?
function M.claim_of(claims, tab)
  return vim.iter(claims):find(function(c)
    return c.tab == tab
  end)
end

---The claim whose keys a buffer carries while the user is in `tab`: that tab's own. Without one a buffer the user is in
---(`focused`) carries none, for every key there is the user's; one they are not in carries the latest claim's.
---@generic C: { tab: integer }
---@param claims C[]   one per tab, the latest last
---@param tab integer
---@param focused boolean
---@return C?
function M.claim_followed(claims, tab, focused)
  local own = M.claim_of(claims, tab)
  if own or focused then
    return own
  end
  return claims[#claims]
end

---g?'s lines: each registered action that applies to `kind`, once per key it binds, in SPECS
---order; the lhs first, then its description in one aligned column. An action bound under different
---keys in different buffer kinds says where each one acts. A target kind outside the closed set is a
---caller defect, raised.
---@param resolved lookout.ResolvedReviewKey[]
---@param registered table<lookout.ReviewActionId, true>
---@param kind lookout.ReviewTargetKind
---@return string[]
function M.help_lines(resolved, registered, kind)
  if not vim.list_contains(target_kind.ALL, kind) then
    error("target kind outside the closed set: " .. tostring(kind))
  end
  ---@type { lhs: string, spec: lookout.ReviewKeySpec, places: string[] }[]
  local rows = {}
  local by_key = {} -- action id and key sequence -> its row
  local keys_of = {} ---@type table<lookout.ReviewActionId, integer>  how many rows the action has
  for _, r in ipairs(resolved) do
    local id = r.spec.id
    if registered[id] and M.applies(r.spec, kind) then
      local key = id .. "\0" .. key_clashes.sequence(r.lhs)
      if by_key[key] == nil then
        by_key[key] = { lhs = r.lhs, spec = r.spec, places = {} }
        rows[#rows + 1] = by_key[key]
        keys_of[id] = (keys_of[id] or 0) + 1
      end
      table.insert(by_key[key].places, PLACES[r.buf_kind])
    end
  end
  local width = 0
  for _, row in ipairs(rows) do
    width = math.max(width, #row.lhs)
  end
  return vim.tbl_map(function(row)
    local where = keys_of[row.spec.id] > 1 and " (" .. table.concat(row.places, ", ") .. ")" or ""
    return row.lhs .. (" "):rep(width - #row.lhs + 2) .. row.spec.desc .. where
  end, rows)
end

return M
