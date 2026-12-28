-- core/key_clashes: where two settings map one key (FR-075), the one rule behind every scope of keys: config's overlay
-- keys and views, and the review tab's buffer kinds (core/review_keys). An lhs runs one action in one place.

local M = {}

---One setting's key in one place.
---@class lookout.KeyBinding
---@field setting string   as a problem names it: its config path, "keys.close (default)" for a default the user left
---@field lhs string
---@field place string?    the buffer kind it acts in; nil: its scope is one place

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

---An lhs as the key sequence Vim maps: two lhs are one key exactly when their sequences are equal.
---@param lhs string
---@return string
function M.sequence(lhs)
  return (lhs:gsub("<([^<>]+)>", notation))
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

---A line for every two settings that map one key in one place: each pair once, the earlier binding first and its lhs
---quoted as written, with every place where they meet in binding order. Three settings on one key are three pairs.
---In the order each pair first meets.
---@param bindings lookout.KeyBinding[]
---@return string[]
function M.problems(bindings)
  local holders = {} ---@type table<string, lookout.KeyBinding[]>  place and key sequence -> the bindings holding it
  local by_pair, pairs_met = {}, {} ---@type table<string, { first: lookout.KeyBinding, second: lookout.KeyBinding, places: string[] }>, { first: lookout.KeyBinding, second: lookout.KeyBinding, places: string[] }[]
  for _, b in ipairs(bindings) do
    local spot = (b.place or "") .. "\0" .. M.sequence(b.lhs)
    holders[spot] = holders[spot] or {}
    for _, first in ipairs(holders[spot]) do
      local id = first.setting .. "\0" .. b.setting
      if not by_pair[id] then
        by_pair[id] = { first = first, second = b, places = {} }
        pairs_met[#pairs_met + 1] = by_pair[id]
      end
      table.insert(by_pair[id].places, b.place)
    end
    table.insert(holders[spot], b)
  end
  return vim.tbl_map(function(p)
    local where = #p.places > 0 and (" in %s buffers"):format(and_list(p.places)) or ""
    return ("%s and %s both map %s%s"):format(p.first.setting, p.second.setting, vim.inspect(p.first.lhs), where)
  end, pairs_met)
end

return M
