-- tests/core/support/review_doc: the review document's fixtures, shared by review_doc_spec,
-- store_merge_spec and store_parse_spec (AD-4, AD-5, AD-26).
--
--   local fx = require("core.support.review_doc")
--   local doc = review_doc.apply(review_doc.empty(fx.KEY), { { kind = "put_draft", draft = fx.file_draft("d1") } },
--     fx.stamp(10, "r1"))
--   fx.assert_well_formed(doc)
--
-- One copy replaces the three the round-2 review found (s16 architecture-tech-lead-1, code-simplifier-3).
-- The copies had drifted from the stored shapes: review_doc_spec and store_merge_spec built a refused
-- reply with thread_id and action (fields a RefusedReply does not have), records with a fingerprint
-- that is not SHA-256 hex, a suggestion without its side, and range drafts and lines notes whose
-- snapshot did not cover their range. Every builder here answers a value store_parse accepts (pinned by
-- store_parse_spec's "the shared fixtures are values a session can write"), so a property over them
-- exercises only states a session can store.
--
-- Builders take the id first and positional overrides after it, each optional:
--   file_draft(id, body?)                  review_doc_spec's draft(id, body), store_merge_spec's file_draft
--   line_draft(id, path?, line?)           store_merge_spec's line_draft(id, path, line)
--   range_draft(id, path?, first?, last?)  store_merge_spec's range_draft(id, path, first, last)
--   suggestion(id, path?, first?, last?)   store_merge_spec's suggestion(id, path, first, last)
--   file_note(id, path?, body?)            review_doc_spec's note(id, body) is file_note(id, nil, body)
--   lines_note(id, path?, first?, last?)
--   viewed(path, blob?)
--   refused(id, text?)
--   record(id, draft_revs?, fields?)       review_doc_spec's record(id, draft_revs); store_parse_spec's
--                                          record(id, overrides) is record(id, { d1 = "r-d1" }, overrides)
-- store_parse_spec's live(value, rev?) and tomb(rev?) build raw stored items, which only it needs.

local review_doc = require("lookout.core.review_doc")

local M = {}

M.KEY = { kind = "pr", n = 7 }
M.SHA = string.rep("a", 40)
---A SHA-256 commit, so a fixture covers both object formats.
M.SHA2 = string.rep("b", 64)
M.SECTIONS = { "drafts", "viewed", "notes", "refused", "submissions" }

---The stamp of one apply: the clock and the revs its changes take, in order.
---@param now integer
---@param ... string
function M.stamp(now, ...)
  return { now = now, rev_ids = { ... } }
end

---The snapshot of lines first..last: one distinct line each, so its length always covers the range.
local function snapshot(first, last)
  local out = {}
  for l = first, last do
    out[#out + 1] = "line " .. l
  end
  return out
end

---@return lookout.FileDraft
function M.file_draft(id, body)
  return { kind = "file", id = id, path = "src/a.lua", side = "RIGHT", commit = M.SHA, body = body or ("file " .. id) }
end

---@return lookout.LineDraftOne
function M.line_draft(id, path, line)
  line = line or 4
  return {
    kind = "line", id = id, path = path or "src/a.lua", side = "LEFT", commit = M.SHA, line = line,
    snapshot = snapshot(line, line), body = "line " .. id,
  }
end

---@return lookout.LineDraftRange
function M.range_draft(id, path, first, last)
  first, last = first or 3, last or 5
  return {
    kind = "range", id = id, path = path or "src/a.lua", side = "RIGHT", commit = M.SHA,
    range = { first = first, last = last }, snapshot = snapshot(first, last), body = "range " .. id,
  }
end

---@return lookout.SuggestionDraft
function M.suggestion(id, path, first, last)
  first = first or 9
  last = last or first
  return {
    kind = "suggestion", id = id, path = path or "src/b.lua", side = "RIGHT", commit = M.SHA2,
    range = { first = first, last = last }, snapshot = snapshot(first, last), replacement = { "new", "newer" },
    body = "suggest " .. id,
  }
end

function M.file_note(id, path, body)
  return { kind = "file", id = id, path = path or "src/a.lua", rev = { kind = "worktree" }, body = body or ("note " .. id) }
end

function M.lines_note(id, path, first, last)
  first, last = first or 1, last or 2
  return {
    kind = "lines", id = id, path = path or "src/a.lua", rev = { kind = "commit", sha = M.SHA },
    range = { first = first, last = last }, snapshot = snapshot(first, last), body = "note " .. id,
  }
end

function M.viewed(path, blob)
  return { path = path, blob = blob or M.SHA }
end

---@return lookout.RefusedReply
function M.refused(id, text)
  return { id = id, text = text or "my reply", reason = "rate limited" }
end

---A SHA-256-shaped fingerprint distinct per id (ids up to 32 bytes).
local function fingerprint_of(id)
  local hex = id:gsub(".", function(c)
    return ("%02x"):format(c:byte())
  end)
  return (("0"):rep(64) .. hex):sub(-64)
end

---A submission record of `draft_revs` (default none), inline_count counting them; `fields` overrides any
---field (a malformed record for a refusal test).
---@param id string
---@param draft_revs table<string, string>?
---@param fields table?
---@return lookout.SubmissionRecord
function M.record(id, draft_revs, fields)
  draft_revs = draft_revs or {}
  return vim.tbl_extend("force", {
    id = id,
    login = "octo",
    pr = 7,
    commit = M.SHA,
    event = "COMMENT",
    typed = "",
    body = "",
    inline_count = vim.tbl_count(draft_revs),
    draft_revs = draft_revs,
    fingerprint = fingerprint_of(id),
    started_at = 1000,
    settle_until = 1061,
  }, fields or {})
end

---Asserts every item of every section is a live item with a value under its own key (key_of), or a
---tombstone without one, each with a rev, an at, and a prev_rev other than its own rev.
function M.assert_well_formed(doc)
  eq(1, doc.schema, "schema")
  for _, section in ipairs(M.SECTIONS) do
    truthy(type(doc[section]) == "table", "section " .. section)
    for k, item in pairs(doc[section]) do
      local where = section .. "[" .. tostring(k) .. "]"
      truthy(type(k) == "string", where .. ": a string key")
      truthy(type(item.rev) == "string", where .. " has no rev")
      truthy(type(item.at) == "number", where .. " has no at")
      truthy(item.prev_rev == nil or type(item.prev_rev) == "string", where .. " prev_rev")
      truthy(item.prev_rev ~= item.rev, where .. ": prev_rev names the rev it replaced, never its own")
      if item.deleted == true then
        eq(nil, item.value, where .. ": a tombstone carries no value")
      else
        eq(false, item.deleted, where .. " deleted flag")
        truthy(item.value ~= nil, where .. ": a live item carries a value")
        eq(k, review_doc.key_of(section, item.value), where .. " key")
      end
    end
  end
end

local rev_counter = 0

---`n` revs never handed out before in this run, each `tag` followed by a counter.
---@param tag string
---@param n integer
---@return string[]
function M.fresh_revs(tag, n)
  local ids = {}
  for i = 1, n do
    rev_counter = rev_counter + 1
    ids[i] = tag .. rev_counter
  end
  return ids
end

---0 to `max` changes, each drawn by `gen_change(rand)`.
---@param rand fun(m: integer, n: integer): integer
---@param max integer
---@param gen_change fun(rand: fun(m: integer, n: integer): integer): table
---@return table[]
function M.gen_changes(rand, max, gen_change)
  local changes = {}
  for i = 1, rand(0, max) do
    changes[i] = gen_change(rand)
  end
  return changes
end

return M
