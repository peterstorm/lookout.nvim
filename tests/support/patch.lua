-- Test support: run a body with shared module state patched, and own the restore.
--
-- Some specs check that a module stays correct when a caller tampers with a table it shares (an
-- exported list edited in place, a collaborator's function swapped out). Every spec in a run shares
-- the same loaded modules, so a patch that outlives its test leaks into the specs after it.
-- `with_patched` applies the patch, runs the body under pcall, always undoes the patch, and only then
-- re-raises the body's error, so no assertion inside the body can skip the restore.

local M = {}

---A patch: applies a change to shared state and answers the function that undoes it.
---@alias support.patch.Patch fun(): fun()

---Every value of a call, trailing nils included.
---@return { n: integer, [integer]: any }
local function pack(...)
  return { n = select("#", ...), ... }
end

---Runs `body` with `patch` applied and answers what `body` answered (every value, trailing nils
---included). The patch is undone before any error from `body` is re-raised, unchanged.
---@param patch support.patch.Patch
---@param body fun(): ...
---@return ...
function M.with_patched(patch, body)
  local restore = patch()
  local out = pack(pcall(body))
  restore()
  if not out[1] then
    error(out[2], 0)
  end
  return unpack(out, 2, out.n)
end

---Runs `body`, then `restore` however `body` ended, and only then re-raises `body`'s error, unchanged:
---a hand-made save-and-undo (a stand-in installed and removed by the caller) gets with_patched's rule.
---@param restore fun()
---@param body fun(): ...
---@return ...
function M.restoring(restore, body)
  return M.with_patched(function()
    return restore
  end, body)
end

---A patch setting `holder[key]` to `value`; undoing it puts the old value back.
---@param holder table
---@param key any
---@param value any
---@return support.patch.Patch
function M.field(holder, key, value)
  return function()
    local old = holder[key]
    holder[key] = value
    return function()
      holder[key] = old
    end
  end
end

---A patch replacing the contents of `list` in place with `contents` (the table itself stays the same,
---so every module holding it sees the edit); undoing it puts the old contents back in place.
---@param list any[]
---@param contents any[]
---@return support.patch.Patch
function M.list_contents(list, contents)
  local function fill(from)
    for i = #list, 1, -1 do
      list[i] = nil
    end
    for i, v in ipairs(from) do
      list[i] = v
    end
  end
  return function()
    local old = { unpack(list) }
    fill(contents)
    return function()
      fill(old)
    end
  end
end

return M
