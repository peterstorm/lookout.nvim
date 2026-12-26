-- Notice rules, pure: whether a background failure is shown, and the wording of the outdated-items warning.
--
--   family, key, empty, decide   whether a background failure is shown (below)
--   unreadable_items             the one line for a file's drafts and notes whose item drift could not be
--                                read (FR-021), said by orchestrator/placements
--
-- A background failure is shown once per notice key per Neovim session (AD-13, FR-072), decided over a
-- seen set: shell/notify.background is the only caller and holds the one process-wide set, adopting the
-- set a `show` answers. A quiet answer carries no set, so nothing is remembered without being shown.
--
-- The key is the error's kind, except for local_failed, whose key also names its op's family
-- (ADR-0007): local_failed covers unrelated local work, and a background notice about a refused
-- setting must not hide a later one saying the review store cannot save or its lock cannot be taken.

---@class lookout.NoticeSeen
---@field package keys table<lookout.NoticeKey, true>

---@alias lookout.NoticeDecision { show: true, seen: lookout.NoticeSeen } | { show: false }

---The family of a local_failed op: which local work failed, as far as the once-per-session notice
---tells failures apart.
---  input  a value lookout parses was refused: setup() options, a `repos` override, a path, an ObjectNeed
---  store  the review store's own work: a load, save, claim or settle of a review file
---  lock   the review store's lock could not be taken
---  guess  a fact git could not tell was assumed: the repository's default branch
---  other  any other local operation: a local git command, a ref move, a process, a gitcmd refusal
---@alias lookout.NoticeFamily "input" | "store" | "lock" | "guess" | "other"

---What a background notice is shown once per session for: a lookout.LoudError kind, or
---"local_failed:<lookout.NoticeFamily>". Built only by M.key.
---@alias lookout.NoticeKey string

local result = require("lookout.core.result")
local text = require("lookout.core.text")

local M = {}

---The ops of the input family named whole; `path.<parser>` is matched by its prefix.
---@type table<string, true>
local INPUT_OPS = { config = true, ["repo.override"] = true, object_need = true }

---The family a local_failed op belongs to. An op that is not a non-empty string is a defect, raised.
---@param op string
---@return lookout.NoticeFamily
function M.family(op)
  if type(op) ~= "string" or op == "" then
    error("notice: a local_failed op must be a non-empty string, got " .. vim.inspect(op), 2)
  end
  if op == "lock" then
    return "lock"
  elseif op == "store" or vim.startswith(op, "store.") then
    return "store"
  elseif op == "default_branch" then
    return "guess"
  elseif INPUT_OPS[op] or vim.startswith(op, "path.") then
    return "input"
  end
  return "other"
end

---The notice key of a background failure: its kind, and for local_failed its op's family too. A value
---with no kind is a defect, raised.
---@param e lookout.LoudError
---@return lookout.NoticeKey
function M.key(e)
  if type(e) ~= "table" or type(e.kind) ~= "string" or e.kind == "" then
    error("notice: a background failure must be an error with a kind, got " .. vim.inspect(e), 2)
  end
  if e.kind == "local_failed" then
    return "local_failed:" .. M.family(e.op)
  end
  return e.kind
end

---@return lookout.NoticeSeen
function M.empty()
  return { keys = {} }
end

---@param seen lookout.NoticeSeen
---@param key lookout.NoticeKey   what M.key answers for the failure
---@return lookout.NoticeDecision
function M.decide(seen, key)
  if type(key) ~= "string" or key == "" then
    error("notice: key must be a non-empty string, got " .. vim.inspect(key), 2)
  end
  if seen.keys[key] then
    return { show = false }
  end
  local keys = vim.deepcopy(seen.keys)
  keys[key] = true
  return { show = true, seen = { keys = keys } }
end

---`n` of `noun` in words: "1 draft", "2 drafts".
---@param n integer
---@param noun string
---@return string
local function counted(n, noun)
  return ("%d %s%s"):format(n, noun, n == 1 and "" or "s")
end

---FR-021's line for the drafts and notes of one (path, commit) that are outdated because an item drift of
---theirs could not be read. A warning about no item is a defect, raised.
---@param w lookout.placements.Warning
---@return string
function M.unreadable_items(w)
  local total = w.drafts + w.notes
  if total == 0 then
    error("notice: a warning about no draft and no note", 2)
  end
  local items = {} ---@type string[]
  if w.drafts > 0 then
    items[#items + 1] = counted(w.drafts, "draft")
  end
  if w.notes > 0 then
    items[#items + 1] = counted(w.notes, "note")
  end
  return ("lookout: %s on %s written at %s %s outdated, as how that file changed since could not be read (%s); R reads it again"):format(
    table.concat(items, " and "),
    text.single_line(text.sanitize(w.path)),
    w.commit:sub(1, 7),
    total == 1 and "is" or "are",
    result.reason(w.error) -- one clean line already
  )
end

return M
