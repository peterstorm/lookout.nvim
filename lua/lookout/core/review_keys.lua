-- The review tab's key registry (AD-17, FR-037, FR-075): every review-tab action declared once (SPECS),
-- `resolve` applying the user's remaps and `false`, `conflicts` naming the clashes config.parse cannot
-- see, and `help_lines` for g?.
--
-- Within one buffer kind an lhs runs one action. config.parse refuses two user-set keys of one scope
-- (keys, keys.worktree) that map one lhs; this module owns every other clash: a user key on another
-- action's default, and a keys.worktree lhs equal to a keys lhs that also binds in worktree buffers.
-- `resolve` takes a Config that passed both, so a clash there is a caller defect and raises.

local M = {}

---@type lookout.ReviewBufKind[]
local BUF_KINDS = { "panel", "object", "worktree", "thread" }

---@type lookout.ReviewTargetKind[]
local TARGET_KINDS = { "open_pr", "merged_pr", "closed_pr", "commit", "branch", "since_last_look" }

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
  panel("submit", "s", "submit the review", { "open_pr", "merged_pr", "closed_pr" }),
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
  panel("copy_notes", "y", "copy the local notes as markdown", { "commit", "branch", "since_last_look" }),
}

---The action ids, in SPECS order: the review-tab actions config's `keys` accepts.
---@type lookout.ReviewActionId[]
M.ACTIONS = vim.tbl_map(function(spec)
  return spec.id
end, M.SPECS)

-- Key notation ----------------------------------------------------------------------------------------

---Vim's modifier letters in key notation, `<A-` read as `<M-`.
local MODIFIERS = { C = "C", S = "S", M = "M", A = "M", D = "D", T = "T" }

---One `<...>` token of key notation in the spelling every other spelling of that key shares. Vim reads
---modifiers in any order and case, and a key name (`Tab`, `leader`, `F5`) in any case; a lone character
---keeps its case, except a letter under Ctrl alone (`<C-x>` is `<C-X>`, `<M-x>` is not `<M-X>`).
---@param body string  the token without its angle brackets
---@return string
local function notation(body)
  local mods, key = {}, body
  while #key > 2 and MODIFIERS[key:sub(1, 1):upper()] and key:sub(2, 2) == "-" do
    mods[#mods + 1] = MODIFIERS[key:sub(1, 1):upper()]
    key = key:sub(3)
  end
  table.sort(mods)
  local ctrl_letter = #mods == 1 and mods[1] == "C" and key:match("^%a$")
  if #key > 1 or ctrl_letter then
    key = key:lower()
  end
  mods[#mods + 1] = key
  return "<" .. table.concat(mods, "-") .. ">"
end

---An lhs as the key sequence Vim maps: two lhs are one key exactly when their sequences are equal
---(the rule config.parse applies within a scope).
---@param lhs string
---@return string
function M.key_sequence(lhs)
  return (lhs:gsub("<([^<>]+)>", notation))
end

-- Bindings and clashes --------------------------------------------------------------------------------

---One action bound in one buffer kind, with the setting that rules it there.
---@class lookout.review_keys.Binding
---@field spec lookout.ReviewKeySpec
---@field buf_kind lookout.ReviewBufKind
---@field lhs string
---@field setting string            its config path: keys.<id>, or keys.worktree.<id> where worktree_lhs rules
---@field scope "keys" | "worktree"  the config table that setting lives in
---@field user boolean              the user set it; false: the spec's default

---Two bindings of one key sequence, and the buffer kinds where they meet.
---@class lookout.review_keys.Clash
---@field first lookout.review_keys.Binding
---@field second lookout.review_keys.Binding
---@field kinds lookout.ReviewBufKind[]

---The setting that rules `spec` in a `kind` buffer: its scope, the user's value (nil: unset) and the
---default it falls back to.
---@param spec lookout.ReviewKeySpec
---@param kind lookout.ReviewBufKind
---@param user_keys lookout.ReviewKeyConfig
---@return "keys" | "worktree" scope
---@return string|false|nil value
---@return string default
local function setting_of(spec, kind, user_keys)
  if kind == "worktree" and spec.worktree_lhs then
    return "worktree", (user_keys.worktree or {})[spec.id], spec.worktree_lhs
  end
  return "keys", user_keys[spec.id], spec.lhs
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
        local scope, value, default = setting_of(spec, kind, user_keys)
        local lhs = value == nil and default or value
        if lhs then
          out[#out + 1] = {
            spec = spec,
            buf_kind = kind,
            lhs = lhs,
            setting = scope == "worktree" and "keys.worktree." .. spec.id or "keys." .. spec.id,
            scope = scope,
            user = value ~= nil,
          }
        end
      end
    end
  end
  return out
end

---Every pair of settings whose bindings map one key sequence in a buffer kind, however many share it:
---each pair once, the earlier action first, with all the kinds where it meets in buffer-kind order. In
---the order each pair first meets.
---@param binds lookout.review_keys.Binding[]
---@return lookout.review_keys.Clash[]
local function clashes(binds)
  local holders, by_pair, out = {}, {}, {} -- buffer kind and key sequence -> the bindings holding it
  for _, b in ipairs(binds) do
    local key = b.buf_kind .. "\0" .. M.key_sequence(b.lhs)
    holders[key] = holders[key] or {}
    for _, first in ipairs(holders[key]) do
      local pair = first.setting .. "\0" .. b.setting
      if by_pair[pair] == nil then
        by_pair[pair] = { first = first, second = b, kinds = {} }
        out[#out + 1] = by_pair[pair]
      end
      table.insert(by_pair[pair].kinds, b.buf_kind)
    end
    table.insert(holders[key], b)
  end
  return out
end

---"a", "a and b", "a, b and c".
---@param items string[]
---@return string
local function and_list(items)
  if #items == 1 then
    return items[1]
  end
  return table.concat(items, ", ", 1, #items - 1) .. " and " .. items[#items]
end

---A clash as config.parse words its problems.
---@param c lookout.review_keys.Clash
---@return string
local function problem(c)
  local function named(b)
    return b.user and b.setting or b.setting .. " (default)"
  end
  return ("%s and %s both map %s in %s buffers"):format(named(c.first), named(c.second), vim.inspect(c.first.lhs), and_list(c.kinds))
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
    elseif spec.targets ~= nil and not some_of(spec.targets, TARGET_KINDS) then
      defect(at .. ": targets, when given, must list some of " .. table.concat(TARGET_KINDS, ", "))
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
  local defaults = vim.tbl_map(problem, clashes(bindings(specs, {})))
  if #defaults > 0 then
    defect("the defaults clash: " .. table.concat(defaults, "; "))
  end
end

-- The module ------------------------------------------------------------------------------------------

---The problems `user_keys` causes that config.parse does not report itself, worded as its problems:
---a user key mapping another action's default, and a keys.worktree lhs mapping a keys lhs in worktree
---buffers. One line per pair of settings that meet, naming every buffer kind where they do, so a key
---three settings share yields a line for each such pair. Two user keys of one scope are config.parse's
---to report. Raises on spec defects.
---@param specs lookout.ReviewKeySpec[]
---@param user_keys lookout.ReviewKeyConfig
---@return string[]
function M.conflicts(specs, user_keys)
  check(specs, user_keys)
  local out = {}
  for _, c in ipairs(clashes(bindings(specs, user_keys))) do
    if not (c.first.user and c.second.user and c.first.scope == c.second.scope) then
      out[#out + 1] = problem(c)
    end
  end
  return out
end

---Every enabled action in each of its buffer kinds under the lhs that rules there: the user's keys.<id>
---(keys.worktree.<id> in worktree buffers for an action with a worktree lhs), else the default; false
---leaves it unbound. In SPECS order, then panel, object, worktree, thread. Entries of parsed Config keys
---that name no action (overlay keys, views) are not read. Raises on spec defects and on any clash,
---which a Config config.parse accepted and `conflicts` passed cannot hold.
---@param specs lookout.ReviewKeySpec[]
---@param user_keys lookout.ReviewKeyConfig
---@return lookout.ResolvedReviewKey[]
function M.resolve(specs, user_keys)
  check(specs, user_keys)
  local binds = bindings(specs, user_keys)
  local found = vim.tbl_map(problem, clashes(binds))
  if #found > 0 then
    error("review_keys: keys that config.parse and conflicts refuse: " .. table.concat(found, "; "), 0)
  end
  return vim.tbl_map(function(b)
    return { lhs = b.lhs, buf_kind = b.buf_kind, spec = b.spec }
  end, binds)
end

---True when the action applies to a review of `target_kind`.
---@param spec lookout.ReviewKeySpec
---@param target_kind lookout.ReviewTargetKind
---@return boolean
function M.applies(spec, target_kind)
  return spec.targets == nil or vim.list_contains(spec.targets, target_kind)
end

---g?'s lines: each registered action that applies to `target_kind`, once per key it binds, in SPECS
---order; the lhs first, then its description in one aligned column. An action bound under different
---keys in different buffer kinds says where each one acts. A target kind outside the closed set is a
---caller defect, raised.
---@param resolved lookout.ResolvedReviewKey[]
---@param registered table<lookout.ReviewActionId, true>
---@param target_kind lookout.ReviewTargetKind
---@return string[]
function M.help_lines(resolved, registered, target_kind)
  if not vim.list_contains(TARGET_KINDS, target_kind) then
    error("target kind outside the closed set: " .. tostring(target_kind))
  end
  ---@type { lhs: string, spec: lookout.ReviewKeySpec, places: string[] }[]
  local rows = {}
  local by_key = {} -- action id and key sequence -> its row
  local keys_of = {} ---@type table<lookout.ReviewActionId, integer>  how many rows the action has
  for _, r in ipairs(resolved) do
    local id = r.spec.id
    if registered[id] and M.applies(r.spec, target_kind) then
      local key = id .. "\0" .. M.key_sequence(r.lhs)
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
