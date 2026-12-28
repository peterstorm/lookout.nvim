-- The review world's PR, as text: who and what #142 "Refactor auth" is, each file's lines at main, at its first commit
-- and at its head, and the two threads a spec can put on it. Nothing here touches git or the editor; review_world.lua
-- describes the files and builds the repository from them.
--
--   local content = require("acceptance.support.review_content")
--   content.lines("head", "src/auth.lua")[32]   -- "local secure = true"

local M = {}

M.SLUG = "lookout/demo"
M.URL = "https://github.com/" .. M.SLUG
M.VIEWER = "octocat" -- the stand-in's `auth status` account
M.PR = 142
M.HEAD_REF = "feature/auth"
M.BASE_TIME = 1765411200 -- 2025-12-11T00:00:00Z, repo.lua's commit dates start here

---`n` lines "local <prefix><i> = <i>", but for those `overrides` gives.
---@param prefix string
---@param n integer
---@param overrides table<integer, string>?
---@return string[]
function M.numbered(prefix, n, overrides)
  local lines = {}
  for i = 1, n do
    lines[i] = overrides and overrides[i] or ("local %s%d = %d"):format(prefix, i, i)
  end
  return lines
end

---@param lines string[]
---@return string
function M.text(lines)
  return table.concat(lines, "\n") .. "\n"
end

local numbered = M.numbered

local AUTH_BASE = numbered("v", 60, { [30] = "local secure = false", [31] = "local legacy = 1" })

local AUTH_C1 = {}
for i, line in ipairs(AUTH_BASE) do
  if i == 30 then
    AUTH_C1[#AUTH_C1 + 1] = "local secure = true"
  elseif i ~= 31 then
    AUTH_C1[#AUTH_C1 + 1] = line
  end
  if i == 45 then
    AUTH_C1[#AUTH_C1 + 1] = 'local samesite = "strict"'
  end
end

local AUTH_HEAD = vim.list_extend({ "-- session handling", "local M = {}" }, AUTH_C1)

---What main holds before the PR: each file's lines.
M.BASE = {
  [".gitattributes"] = { "gen/*.lua linguist-generated=true" },
  ["src/auth.lua"] = AUTH_BASE,
  ["src/user.lua"] = numbered("u", 20),
  ["src/util.lua"] = numbered("t", 10),
  ["src/old.lua"] = numbered("o", 10),
  ["gen/schema.lua"] = numbered("s", 5),
  ["package-lock.json"] = { "{", '  "lockfileVersion": 3', "}" },
}

---The PR's commits, oldest first: each a message and its files (lines, or false: deleted).
M.COMMITS = {
  { message = "Harden session cookie", files = { ["src/auth.lua"] = AUTH_C1 } },
  {
    message = "Add token module",
    files = {
      ["src/auth.lua"] = AUTH_HEAD,
      ["src/token.lua"] = numbered("k", 12),
      ["src/user.lua"] = numbered("u", 20, { [5] = 'local u5 = "five"' }),
      ["src/util.lua"] = numbered("t", 10, { [2] = "local t2 = 22" }),
      ["src/old.lua"] = false,
      ["gen/schema.lua"] = numbered("s", 5, { [1] = "local s1 = 10" }),
      ["package-lock.json"] = { "{", '  "lockfileVersion": 4', "}" },
    },
  },
}

local REVS = { base = 0, c1 = 1, head = 2 }

---A file's lines at "base" (main), "c1" or "head" (#142's head as built); nil when absent there.
---@param rev "base"|"c1"|"head"
---@param path string
---@return string[]?
function M.lines(rev, path)
  local n = assert(REVS[rev], "rev is base, c1 or head")
  local lines = M.BASE[path]
  for i = 1, n do
    local v = M.COMMITS[i].files[path]
    if v ~= nil then
      lines = v or nil
    end
  end
  return lines and vim.deepcopy(lines) or nil
end

---The two threads with_threads() puts on #142 (head lines of src/auth.lua).
M.THREADS = {
  {
    id = "PRRT_open",
    path = "src/auth.lua",
    line = 40,
    resolved = false,
    author = "alice",
    body = "should this be httpOnly?",
    database_id = 1001,
    url = M.URL .. "/pull/142#discussion_r1001",
  },
  {
    id = "PRRT_resolved",
    path = "src/auth.lua",
    line = 52,
    resolved = true,
    author = "bob",
    body = "use a constant here",
    database_id = 1002,
    url = M.URL .. "/pull/142#discussion_r1002",
  },
}

---File lines (or false: deleted) as the file contents repo.lua writes.
---@param files table<string, string[]|false>
---@return table<string, string|false>
function M.texts(files)
  local out = {}
  for path, lines in pairs(files) do
    out[path] = lines and M.text(lines) or false
  end
  return out
end

return M
