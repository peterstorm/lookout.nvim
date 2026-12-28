-- PR #142 as gh_parse answers it (lookout.PrCore) and its files as a review lists them: the core specs' builders.
--
--   local pr = require("core.support.pr")
--   local pr_core = pr.between(BASE, HEAD); pr_core({ number = 120 })
--   pr.entry("src/auth.lua", "M", BLOB, { additions = 4 })

local M = {}

---@param over table   the fields the case is about, base_oid and head_oid among them
---@return lookout.PrCore
function M.core(over)
  return vim.tbl_extend("force", {
    number = 142,
    title = "Refactor auth",
    body = "Moves session handling into auth.",
    author = { kind = "user", login = "alice" },
    url = "https://github.com/lookout/demo/pull/142",
    is_draft = false,
    base_ref = "main",
    head_ref = "feature/auth",
    viewer_is_author = false,
    checks = "passing",
    updated_at = 1700000000,
  }, over)
end

---`core` with its base and head commits given, for a spec whose cases share them.
---@param base_oid string
---@param head_oid string
---@return fun(over: table?): lookout.PrCore
function M.between(base_oid, head_oid)
  return function(over)
    return M.core(vim.tbl_extend("keep", over or {}, { base_oid = base_oid, head_oid = head_oid }))
  end
end

---@param path string
---@param status string
---@param blob string?
---@param extra table?
---@return lookout.FileEntry
function M.entry(path, status, blob, extra)
  return vim.tbl_extend("force", {
    path = path,
    status = status,
    blob = blob,
    additions = 1,
    deletions = 1,
    generated = false,
    threads = 0,
  }, extra or {})
end

return M
