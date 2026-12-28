-- core/store_merge: what a save stores, and which of this session's writes another session's later
-- save replaced (AD-4, NFR-023). Pure: shell/store.lua runs `merge` under the review-file lock on the
-- freshly parsed file and passes the clock in; it runs `adopt` on every load and save, which keeps
-- `overlay(saved, winners(lost))` as the writer's saved revs, so each lost item is reported once.
--
-- Per item, `base` is the document the saving session loaded, `mine` that session's edits of it and
-- `theirs` the file as stored now. An item only one side changed (its rev differs from base's) comes
-- from that side; one both changed comes from mine, the later save, and is a conflict unless both hold
-- the same content. An item mine lacks is one mine did not change: nothing is deleted by absence, only
-- by a tombstone, and tombstones merge like any edit. Tombstones older than 30 days are dropped.
--
-- `prev_rev` on every item a save stores from mine names the stored rev that write replaced knowingly:
-- the one its session loaded (base's), or theirs when theirs holds the same content; `older_revs` names the
-- revs that one had replaced knowingly in turn. A conflict's loser therefore appears in none of the winner's
-- revs, which is how `lost` tells a write replaced blind from one another session saw and then edited,
-- however often it did.

-- The types it works in (lookout.StoreSection, lookout.SavedRevs, lookout.StoredItem, lookout.Conflict,
-- lookout.LostEntry, lookout.MergeOutcome, lookout.Adopted) and its signature (lookout.StoreMergeModule)
-- are declared once, in types/store.lua (CT-8).

---The name tests/matrix/notify_text_spec.lua annotates its entries with: lookout.LostEntry itself.
---@alias lookout.store_merge.LostEntry lookout.LostEntry

local review_doc = require("lookout.core.review_doc")
local text = require("lookout.core.text")

local M = {}
---@cast M lookout.StoreMergeModule

---The sections of a review document, in the order conflicts and lost entries are listed: the one list
---every reader of sections (store_parse.parse_saved, shell/store.lua through overlay) iterates. Read only.
---@type lookout.StoreSection[]
local SECTIONS = { "drafts", "viewed", "notes", "refused", "submissions" }
M.SECTIONS = SECTIONS

---section -> what the user calls one of its items; `at` introduces its place, when it has one; a
---viewed mark is keyed by its path, so even its tombstone names its place.
---@type table<lookout.StoreSection, { name: string, at: string?, key_is_place: true? }>
local NOUN = {
  drafts = { name = "draft", at = " at " },
  viewed = { name = "viewed mark", at = " on ", key_is_place = true },
  notes = { name = "note", at = " at " },
  refused = { name = "unsent reply" },
  submissions = { name = "review submission" },
}

local TOMBSTONE_TTL = 30 * 86400

---The section's noun; raises, blaming the caller of the public function, on a section no review
---document has.
local function noun_of(section)
  local noun = NOUN[section]
  if not noun then
    error(('no section "%s" in a review document'):format(tostring(section)), 3)
  end
  return noun
end

---@param s string
---@return string
local function clean(s)
  return text.single_line(text.sanitize(s))
end

---The union of the tables' keys, sorted.
---@param ... table
---@return string[]
local function sorted_keys(...)
  local keys = vim.tbl_keys(vim.tbl_extend("force", {}, ...))
  table.sort(keys)
  return keys
end

---`first`, then what only `second` holds.
---@param first string[]
---@param second string[]
---@return string[]
local function union(first, second)
  local out = vim.list_slice(first)
  for _, rev in ipairs(second) do
    if not vim.tbl_contains(first, rev) then
      out[#out + 1] = rev
    end
  end
  return out
end

---@return boolean
local function same_content(a, b)
  return a.deleted == b.deleted and vim.deep_equal(a.value, b.value)
end

---One item's merge: the item to store (nil: none), whether it came from mine, whether it is a conflict.
---@return table? item
---@return boolean from_mine
---@return boolean conflict
local function merge_item(b, m, t)
  local base_rev, seen = b and b.rev, review_doc.revs_of(b)
  if m == nil or m.rev == base_rev then
    return t, false, false
  end
  -- theirs absent though base had it: theirs dropped an expired tombstone, which holds no one's content
  if t == nil or t.rev == base_rev then
    return review_doc.replacing(m, seen), true, false
  end
  if t.rev == m.rev then
    return t, true, false
  end
  if same_content(m, t) then
    return review_doc.replacing(m, union(review_doc.revs_of(t), seen)), true, false
  end
  return review_doc.replacing(m, seen), true, true
end

---@return boolean
local function expired(item, now)
  return item.deleted and now - item.at > TOMBSTONE_TTL
end

---The document a save stores: base, mine and theirs merged item by item, tombstones older than 30
---days (`now` in epoch seconds) dropped.
---@param base lookout.ReviewDoc
---@param mine lookout.ReviewDoc
---@param theirs lookout.ReviewDoc
---@param now integer
---@return lookout.MergeOutcome
function M.merge(base, mine, theirs, now)
  if type(now) ~= "number" then
    error("merge needs now, the save's time in epoch seconds (got " .. type(now) .. ")", 2)
  end
  local doc = vim.tbl_extend("force", {}, mine)
  local conflicts, saved = {}, {}
  for _, section in ipairs(SECTIONS) do
    local b, m, t = base[section], mine[section], theirs[section]
    local items, revs = {}, {}
    for _, id in ipairs(sorted_keys(m, t)) do
      local item, from_mine, conflict = merge_item(b[id], m[id], t[id])
      if item and not expired(item, now) then
        items[id] = item
        revs[id] = from_mine and item.rev or nil
      end
      if conflict then
        conflicts[#conflicts + 1] = { section = section, id = id }
      end
    end
    doc[section], saved[section] = items, revs
  end
  return { doc = doc, conflicts = conflicts, saved = saved }
end

---The items another session's save replaced without seeing this session's write: stored under a rev
---that is neither the one this session saved nor one whose write knew of it, each with the item
---stored in its place. An item no longer stored (an expired tombstone) replaced nothing. A section
---`my_saved` lacks saved nothing.
---@param my_saved lookout.SavedRevs
---@param theirs lookout.ReviewDoc
---@return lookout.LostEntry[]
function M.lost(my_saved, theirs)
  for section in pairs(my_saved) do
    noun_of(section)
  end
  local out = {}
  for _, section in ipairs(SECTIONS) do
    local revs = my_saved[section] or {}
    for _, id in ipairs(sorted_keys(revs)) do
      local t = theirs[section][id]
      if t and not vim.tbl_contains(review_doc.revs_of(t), revs[id]) then
        out[#out + 1] = { section = section, id = id, item = t }
      end
    end
  end
  return out
end

---`saved` with every entry of `more` laid over it: `more`'s rev wins an id both hold. Every section is
---present in the answer, a key that is no section is left out, and neither input is changed.
---@param saved lookout.SavedRevs
---@param more lookout.SavedRevs
---@return lookout.SavedRevs
function M.overlay(saved, more)
  local out = {}
  for _, section in ipairs(SECTIONS) do
    out[section] = vim.tbl_extend("force", {}, saved[section] or {}, more[section] or {})
  end
  return out
end

---The rev each lost entry's winner is stored under: what the writer adopts (laid over its saved revs),
---so `lost` reports each item once. Only the sections of `entries` are present.
---@param entries lookout.LostEntry[]
---@return lookout.SavedRevs
function M.winners(entries)
  local out = {}
  for _, e in ipairs(entries) do
    out[e.section] = out[e.section] or {}
    out[e.section][e.id] = e.item.rev
  end
  return out
end

---What a writer takes from the file as stored now, on every load and save: the items another session's
---save replaced blind (`lost`), and its saved revs with each one's winner laid over them, so the next
---`lost` against the same file names none of them again.
---@param my_saved lookout.SavedRevs
---@param theirs lookout.ReviewDoc
---@return lookout.Adopted
function M.adopt(my_saved, theirs)
  local lost = M.lost(my_saved, theirs)
  return { lost = lost, saved = M.overlay(my_saved, M.winners(lost)) }
end

---Where a live draft or note sits: its path, then `:line` or `:first-last` when it is on lines.
---@return string
local function place_of(value)
  local path = clean(value.path)
  if value.line then
    return ("%s:%d"):format(path, value.line)
  end
  local r = value.range
  if r and r.first ~= r.last then
    return ("%s:%d-%d"):format(path, r.first, r.last)
  end
  return r and ("%s:%d"):format(path, r.first) or path
end

---The one notification line for a lost entry, every interpolated field cleaned (AD-8):
---"lookout: your draft at path:line was replaced by a later save in another session", told from the
---entry's own item. A tombstone is "deleted"; it carries no value, so only a viewed mark (keyed by its
---path) still names its place.
---@param entry lookout.LostEntry
---@return string
function M.describe_lost(entry)
  local noun = noun_of(entry.section)
  local item = entry.item
  local where = ""
  if noun.key_is_place then
    where = noun.at .. clean(entry.id)
  elseif noun.at and not item.deleted then
    where = noun.at .. place_of(item.value)
  end
  local verb = item.deleted and "deleted" or "replaced"
  return ("lookout: your %s%s was %s by a later save in another session"):format(noun.name, where, verb)
end

return M
