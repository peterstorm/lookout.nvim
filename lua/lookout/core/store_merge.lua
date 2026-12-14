-- core/store_merge: what a save stores, and which of this session's writes another session's later
-- save replaced (AD-4, NFR-023). Pure: shell/store.lua runs `merge` under the review-file lock on the
-- freshly parsed file and passes the clock in; it runs `lost` on every load, save and re-read.
--
-- Per item, `base` is the document the saving session loaded, `mine` that session's edits of it and
-- `theirs` the file as stored now. An item only one side changed (its rev differs from base's) comes
-- from that side; one both changed comes from mine, the later save, and is a conflict unless both hold
-- the same content. An item mine lacks is one mine did not change: nothing is deleted by absence, only
-- by a tombstone, and tombstones merge like any edit. Tombstones older than 30 days are dropped.
--
-- `prev_rev` on every item a save stores from mine names the stored rev that write replaced knowingly:
-- the one its session loaded (base's), or theirs when theirs holds the same content. A conflict's loser
-- therefore appears in neither `rev` nor `prev_rev` of the winner, which is how `lost` tells a write
-- replaced blind from one another session saw and then edited.

local text = require("lookout.core.text")

---The sections of a review document, the closed set every entry and saved rev is filed under.
---@alias lookout.store_merge.Section "drafts"|"viewed"|"notes"|"refused"|"submissions"

---section -> item id -> rev: the revs a session stored, as `merge` reports them in `saved` and `lost`
---reads them back.
---@alias lookout.store_merge.SavedRevs table<lookout.store_merge.Section, table<string, string>>

---One stored item, the shape every section's item shares (types/store.lua types its value per section).
---@alias lookout.store_merge.StoredItem
---| { rev: string, prev_rev: string?, at: integer, deleted: false, value: table }
---| { rev: string, prev_rev: string?, at: integer, deleted: true }

---@class lookout.store_merge.Entry
---@field section lookout.store_merge.Section
---@field id string

---An item another session's save replaced over this session's write, with the item that replaced it:
---all `describe_lost` needs, and the rev (`item.rev`) the session adopts so it reports the item once.
---@class lookout.store_merge.LostEntry : lookout.store_merge.Entry
---@field item lookout.store_merge.StoredItem   the item stored in its place now

---@class lookout.store_merge.Outcome
---@field doc lookout.ReviewDoc                   the document to store
---@field conflicts lookout.store_merge.Entry[]   items both sides changed to different content, mine kept
---@field saved lookout.store_merge.SavedRevs     the rev of every item stored from mine, every section present

local M = {}

---Sections in the order conflicts and lost entries are listed.
---@type lookout.store_merge.Section[]
local SECTIONS = { "drafts", "viewed", "notes", "refused", "submissions" }

---section -> what the user calls one of its items; `at` introduces its place, when it has one; a
---viewed mark is keyed by its path, so even its tombstone names its place.
---@type table<lookout.store_merge.Section, { name: string, at: string?, key_is_place: true? }>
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

---`item` naming `prev_rev` as the rev it replaced; `item` itself when it already does.
local function replacing(item, prev_rev)
  if item.prev_rev == prev_rev then
    return item
  end
  local out = vim.tbl_extend("force", {}, item)
  out.prev_rev = prev_rev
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
  local base_rev = b and b.rev
  if m == nil or m.rev == base_rev then
    return t, false, false
  end
  -- theirs absent though base had it: theirs dropped an expired tombstone, which holds no one's content
  if t == nil or t.rev == base_rev then
    return replacing(m, base_rev), true, false
  end
  if t.rev == m.rev then
    return t, true, false
  end
  if same_content(m, t) then
    return replacing(m, t.rev), true, false
  end
  return replacing(m, base_rev), true, true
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
---@return lookout.store_merge.Outcome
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
---that is neither the one this session saved nor one that names it as replaced, each with the item
---stored in its place. An item no longer stored (an expired tombstone) replaced nothing. A section
---`my_saved` lacks saved nothing.
---@param my_saved lookout.store_merge.SavedRevs
---@param theirs lookout.ReviewDoc
---@return lookout.store_merge.LostEntry[]
function M.lost(my_saved, theirs)
  for section in pairs(my_saved) do
    noun_of(section)
  end
  local out = {}
  for _, section in ipairs(SECTIONS) do
    local revs = my_saved[section] or {}
    for _, id in ipairs(sorted_keys(revs)) do
      local t = theirs[section][id]
      if t and t.rev ~= revs[id] and t.prev_rev ~= revs[id] then
        out[#out + 1] = { section = section, id = id, item = t }
      end
    end
  end
  return out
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
---@param entry lookout.store_merge.LostEntry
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
