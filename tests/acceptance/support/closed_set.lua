-- FR-071's closed set of failure lines (SC-008) as a reusable matcher: a failure reaches the user as
-- result.describe(e) of one of the kinds below, one clean line. Templates leave the fields lookout
-- chooses (an op name, a detail) wild with ANY; describe's numbers match any digits.
--
--   local closed = require("acceptance.support.closed_set")
--   closed.matches_kind(line, { kind = "fetch_failed", from = "github", op = closed.ANY, detail = closed.ANY })
--   closed.kind_of(line)          -- the kind, or nil outside the set
--   closed.assert_closed_set()    -- every notification so far one clean line, every failure in the set

local world = require("support.world")

local M = {}

---A wildcard field of a kind template: any text (or none).
M.ANY = setmetatable({}, {
  __tostring = function()
    return "ANY"
  end,
})
local ANY = M.ANY

---Every concrete error a template stands for: each ANY becomes a marker (appended to `markers`), or the
---empty string. CT-10 runs result.split over each.
---@param v any
---@param markers string[]
---@return any[]
function M.alternatives(v, markers)
  if v == ANY then
    markers[#markers + 1] = ("ZZWILD%sZZ"):format(string.char(64 + #markers + 1))
    return { markers[#markers], "" }
  end
  if type(v) ~= "table" then
    return { v }
  end
  local keys = vim.tbl_keys(v)
  table.sort(keys, function(a, b)
    return tostring(a) < tostring(b)
  end)
  local alts = { {} }
  for _, k in ipairs(keys) do
    local next_alts = {}
    for _, sub in ipairs(M.alternatives(v[k], markers)) do
      for _, a in ipairs(alts) do
        local c = vim.deepcopy(a)
        c[k] = sub
        next_alts[#next_alts + 1] = c
      end
    end
    alts = next_alts
  end
  return alts
end

local function digits_any(s)
  return (s:gsub("%d+", "#"))
end

---True when `line` is result.describe of an error the template stands for: equal outside the ANY
---fields, with any digits wherever describe prints a number.
---@param line string
---@param template table
---@return boolean
function M.matches_kind(line, template)
  local describe = require("lookout.core.result").describe
  local markers = {}
  for _, e in ipairs(M.alternatives(template, markers)) do
    local pat = vim.pesc(digits_any(describe(e)))
    for _, m in ipairs(markers) do
      pat = pat:gsub(m, ".-")
    end
    if digits_any(line):match("^" .. pat .. "$") then
      return true
    end
  end
  return false
end

---FR-071's closed set as templates: a failure's line is one of these (SC-008).
M.KINDS = {
  { kind = "not_git_repo", cwd = ANY },
  { kind = "no_github_remote", remotes = {} },
  { kind = "no_github_remote", remotes = { ANY } },
  { kind = "gh_missing" },
  { kind = "gh_unauthenticated", host = ANY },
  { kind = "rate_limited", reset_at = 0 },
  { kind = "fetch_failed", from = "github", op = ANY, detail = ANY },
  { kind = "fetch_failed", from = "remote", op = ANY, detail = ANY },
  { kind = "pr_not_found", number = 1 },
  { kind = "object_missing", sha = ANY, cause = ANY },
  { kind = "object_missing", sha = ANY, pr = 1, cause = ANY },
  { kind = "submit_rejected", per_thread = {}, reason = ANY },
  { kind = "submit_rejected", per_thread = { { draft_id = ANY, reason = ANY } }, reason = ANY },
  { kind = "submit_rejected", per_thread = { { draft_id = ANY, reason = ANY }, { draft_id = ANY, reason = ANY } }, reason = ANY },
  { kind = "submit_unknown", pr = 1 },
  { kind = "submit_unknown", pr = 1, cause = ANY },
  { kind = "submit_unknown", pr = 1, retry_after = 0 },
  { kind = "worktree_failed", detail = ANY },
  { kind = "reply_refused", action = "reply", reason = ANY },
  { kind = "reply_refused", action = "resolve", reason = ANY },
  { kind = "reply_refused", action = "unresolve", reason = ANY },
  { kind = "local_failed", op = ANY, detail = ANY },
}

---The kind of the closed set whose line `line` is, or nil.
---@param line string
---@return string?
function M.kind_of(line)
  for _, t in ipairs(M.KINDS) do
    if M.matches_kind(line, t) then
      return t.kind
    end
  end
  return nil
end

---One human line: no line break and no control character but `\t` (C1 included).
---@param msg any
function M.assert_one_clean_line(msg)
  truthy(type(msg) == "string" and msg ~= "", "a notification is a non-empty string: " .. vim.inspect(msg))
  truthy(not msg:gsub("\t", ""):find("%c"), "a notification holds a line break or control character: " .. vim.inspect(msg))
  truthy(not msg:find("\194[\128-\159]"), "a notification holds a C1 control character: " .. vim.inspect(msg))
end

---Every notification so far is one clean line, and every warning or error is a line of the closed set.
function M.assert_closed_set()
  for _, n in ipairs(world.notifications()) do
    M.assert_one_clean_line(n.msg)
    if (n.level or vim.log.levels.INFO) >= vim.log.levels.WARN then
      truthy(M.kind_of(n.msg), "a failure line outside FR-071's 13 kinds: " .. vim.inspect(n.msg))
    end
  end
end

return M
