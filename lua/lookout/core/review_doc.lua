-- core/review_doc: the review document's edits (AD-4, AD-5, AD-24). Pure: time and revision ids
-- arrive in a stamp the shell makes, and every function returns a new document, leaving its input as
-- it was (sections are copied on write; items are replaced, never mutated).
--
-- Items are live `{rev, prev_rev, older_revs, at, deleted = false, value}` or tombstones `{rev, prev_rev,
-- older_revs, at, deleted = true}`. A write records the rev it replaced as `prev_rev` and the revs that one
-- had replaced as `older_revs` (`replacing`), which store_merge reads. A write that changes nothing (the
-- same live value again, deleting what is already gone) leaves the item and its rev as they were, so it
-- neither bumps a rev nor reports a conflict to another session.
--
-- `claim` and `settle` are the submission's compare-and-swap (AD-5): shell/store.lua runs them under
-- the review-file lock on the freshly parsed file and writes the document they return.

---@class lookout.review_doc.Stamp
---@field now integer        the `at` of every item the call writes
---@field rev_ids string[]   fresh revision ids: `apply` gives changes[i] rev_ids[i]; `claim` and `settle` are one edit each and give every item they write rev_ids[1]

local M = {}

---section -> the value field its items are keyed by
local KEY_FIELD = { drafts = "id", viewed = "path", notes = "id", refused = "id", submissions = "id" }

---DocChange kind -> its section and either the change field holding the put value or the one holding the deleted key
---@type table<string, { section: string, value: string?, key: string? }>
local CHANGES = {
  put_draft = { section = "drafts", value = "draft" },
  delete_draft = { section = "drafts", key = "id" },
  put_viewed = { section = "viewed", value = "viewed" },
  delete_viewed = { section = "viewed", key = "path" },
  put_note = { section = "notes", value = "note" },
  delete_note = { section = "notes", key = "id" },
  put_refused = { section = "refused", value = "refused" },
  delete_refused = { section = "refused", key = "id" },
}

---SubmissionSettle kind -> whether it also removes the drafts the record sent
local SETTLE_REMOVES_DRAFTS = { posted = true, rejected = false }

---@param key lookout.ReviewKey
---@return lookout.ReviewDoc
function M.empty(key)
  return { schema = 1, key = key, drafts = {}, viewed = {}, notes = {}, refused = {}, submissions = {} }
end

---`holder[field]` when it is a string; otherwise a caller defect naming `what` (an item is never
---written under a nil or non-string key).
---@param level integer the error level, counted from this function's caller
---@return string
local function string_key(holder, field, what, level)
  local key = holder[field]
  if type(key) ~= "string" then
    error(('%s has no string "%s" (got %s)'):format(what, field, type(key)), level + 1)
  end
  return key
end

---The key a section stores `value` under: its id, or its path for a viewed mark.
---@param section "drafts"|"viewed"|"notes"|"refused"|"submissions"
---@param value table
---@return string
function M.key_of(section, value)
  local field = KEY_FIELD[section]
  if not field then
    error(('no section "%s" in a review document'):format(tostring(section)), 2)
  end
  return string_key(value, field, ("a %s value"):format(section), 2)
end

---The most `older_revs` an item keeps, so a much edited one does not grow the file for good. A session that
---missed more edits of one item than this is told it was replaced, though it was not: the safe mistake.
local OLDER_REVS_MAX = 32

---The revs a write over `item` replaces knowingly, newest first: its own, then those it had replaced itself.
---@param item lookout.StoredItem?  nil: nothing was there
---@return string[]
function M.revs_of(item)
  if not item then
    return {}
  end
  return vim.list_extend({ item.rev, item.prev_rev }, item.older_revs or {})
end

---`item` as the write that knowingly replaced `revs`, newest first (none: the item's first write).
---@param item lookout.StoredItem
---@param revs string[]
---@return lookout.StoredItem
function M.replacing(item, revs)
  local out = vim.tbl_extend("force", {}, item)
  out.prev_rev = revs[1]
  out.older_revs = #revs > 1 and vim.list_slice(revs, 2, OLDER_REVS_MAX + 1) or nil
  return out
end

---`doc` with section[key] replaced by `item`.
---@param doc lookout.ReviewDoc
---@return lookout.ReviewDoc
local function with_item(doc, section, key, item)
  local out = vim.tbl_extend("force", {}, doc)
  out[section] = vim.tbl_extend("force", {}, doc[section])
  out[section][key] = item
  return out
end

---`doc` after writing `value` under section[key] (nil: a tombstone) with `rev` at `now`; `doc` itself
---when the write changes nothing.
---@param doc lookout.ReviewDoc
---@param value table?
---@return lookout.ReviewDoc
local function write(doc, section, key, value, now, rev)
  local cur = doc[section][key]
  local gone = cur == nil or cur.deleted
  if value == nil and gone or value ~= nil and not gone and vim.deep_equal(cur.value, value) then
    return doc
  end
  local replaced = M.revs_of(cur)
  if replaced[1] == rev then -- an item one edit writes twice (a replace reusing its expected id)
    table.remove(replaced, 1)
  end
  local item = { rev = rev, at = now, deleted = value == nil, value = value --[[@as any]] }
  return with_item(doc, section, key, M.replacing(item, replaced))
end

---@return boolean
local function live_at(doc, draft_id, rev)
  local item = doc.drafts[draft_id]
  return item ~= nil and not item.deleted and item.rev == rev
end

---The rev of a one-edit call.
---@param stamp lookout.review_doc.Stamp
---@return string
local function edit_rev(stamp)
  local rev = stamp.rev_ids[1]
  if type(rev) ~= "string" then
    error("the stamp has no rev id", 3)
  end
  return rev
end

---The value a change puts (nil for a delete) and the key it addresses. A change missing either is a
---caller defect, raised with the change kind, never written under a nil key or skipped.
---@return table? value
---@return string key
local function target_of(change, route)
  local what = change.kind .. " change"
  if not route.value then
    return nil, string_key(change, route.key, what, 3)
  end
  local value = change[route.value]
  if type(value) ~= "table" then
    error(('%s has no "%s" value'):format(what, route.value), 3)
  end
  return value, string_key(value, KEY_FIELD[route.section], what, 3)
end

---Applies DocChanges in order; changes[i] takes stamp.rev_ids[i].
---@param doc lookout.ReviewDoc
---@param changes lookout.DocChange[]
---@param stamp lookout.review_doc.Stamp
---@return lookout.ReviewDoc
function M.apply(doc, changes, stamp)
  if #stamp.rev_ids < #changes then
    error(("%d changes need %d rev ids, the stamp has %d"):format(#changes, #changes, #stamp.rev_ids), 2)
  end
  local out = doc
  for i, change in ipairs(changes) do
    local route = CHANGES[change.kind]
    if not route then
      error(('unknown DocChange kind "%s"'):format(tostring(change.kind)), 2)
    end
    local value, key = target_of(change, route)
    out = write(out, route.section, key, value, stamp.now, stamp.rev_ids[i])
  end
  return out
end

---A section's live values, by id.
---@param section table<string, lookout.StoredItem>
---@return any[]
function M.live(section)
  local ids = vim.tbl_keys(section)
  table.sort(ids)
  local out = {}
  for _, id in ipairs(ids) do
    if not section[id].deleted then
      out[#out + 1] = section[id].value
    end
  end
  return out
end

---The live value a section holds under `id`, or nil.
---@param section table<string, lookout.StoredItem>
---@param id string
---@return any?
function M.live_value(section, id)
  local item = section[id]
  return item and not item.deleted and item.value or nil
end

---The live submission record, if any (store_parse refuses a file holding two).
---@param doc lookout.ReviewDoc
---@return lookout.SubmissionRecord?
function M.live_record(doc)
  return M.live(doc.submissions)[1]
end

---The compare-and-swap before a submission (AD-5). `new` wins only when no record is live, `replace`
---only when the live record is `expected_id` (tombstoning it in the same edit); either only when every
---draft of `record.draft_revs` is live at that rev. A lost claim answers the document unchanged.
---@param doc lookout.ReviewDoc
---@param claim lookout.SubmissionClaim
---@param stamp lookout.review_doc.Stamp
---@return lookout.ClaimOutcome
function M.claim(doc, claim, stamp)
  local rev = edit_rev(stamp)
  local live = M.live_record(doc)
  if claim.kind == "new" then
    if live then
      return { kind = "record_exists", existing = live, doc = doc }
    end
  elseif claim.kind == "replace" then
    if not live or live.id ~= claim.expected_id then
      return { kind = "record_changed", existing = live, doc = doc }
    end
  else
    error(('unknown SubmissionClaim kind "%s"'):format(tostring(claim.kind)), 2)
  end
  for draft_id, planned in pairs(claim.record.draft_revs) do
    if not live_at(doc, draft_id, planned) then
      return { kind = "drafts_changed", doc = doc }
    end
  end
  local out = live and write(doc, "submissions", live.id, nil, stamp.now, rev) or doc
  return { kind = "claimed", doc = write(out, "submissions", claim.record.id, claim.record, stamp.now, rev) }
end

---Ends a live submission record (AD-5). `posted` tombstones it and each draft of its `draft_revs` still
---live at the sent rev, so a draft edited during the send stays pending with its new text; `rejected`
---tombstones only the record. A record that is not live changes nothing, so no settle removes a later
---record.
---@param doc lookout.ReviewDoc
---@param s lookout.SubmissionSettle
---@param stamp lookout.review_doc.Stamp
---@return lookout.ReviewDoc
function M.settle(doc, s, stamp)
  local removes_drafts = SETTLE_REMOVES_DRAFTS[s.kind]
  if removes_drafts == nil then
    error(('unknown SubmissionSettle kind "%s"'):format(tostring(s.kind)), 2)
  end
  local rev = edit_rev(stamp)
  local item = doc.submissions[s.record_id]
  if item == nil or item.deleted then
    return doc
  end
  local out = write(doc, "submissions", s.record_id, nil, stamp.now, rev)
  if removes_drafts then
    for draft_id, sent_rev in pairs(item.value.draft_revs) do
      if live_at(doc, draft_id, sent_rev) then
        out = write(out, "drafts", draft_id, nil, stamp.now, rev)
      end
    end
  end
  return out
end

return M
