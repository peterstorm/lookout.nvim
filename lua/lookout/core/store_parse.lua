-- core/store_parse: the trust boundary for stored files (AD-8 "Data parsing", AD-26). Pure. A review
-- file or the commit-prs cache, decoded with luanil (a JSON null reads as an absent field), enters as
-- `any` and leaves as typed values (types/store.lua, CT-8), or as local_failed{op = "store.load"}. A
-- writer's saved-revs file (`parse_saved`) leaves as lookout.SavedRevs and its drops, never refused whole.
--
-- Laws:
--   * It never raises, whatever it is given, and never changes its input: every answer is a Result
--     built from fresh tables holding only the declared fields.
--   * Every item is parsed into its section's value (Draft and Note per kind with Sha, RepoPath and
--     LineRange from core/path.lua; Viewed; RefusedReply; SubmissionRecord). A live item carries a value
--     keyed by review_doc.key_of; a tombstone carries none. A bad item is dropped and reported as
--     {kind = "item", section, id, reason} ({kind = "section", section, reason} when the whole section
--     is malformed), never partly trusted; the rest of the file is used.
--   * A submission record is never dropped alone: a malformed one, or two live ones, make the whole
--     file unparseable, so no claim passes over a record it could not read (AD-5).
--   * Re-parsing what it answered drops nothing and answers the same document.

local path = require("lookout.core.path")
local result = require("lookout.core.result")
local review_doc = require("lookout.core.review_doc")
local review_event = require("lookout.core.review_event")
local sha256 = require("lookout.core.sha256")
local store_merge = require("lookout.core.store_merge")
local text = require("lookout.core.text")

local M = {}
---@cast M lookout.StoreParseModule

---The sections whose bad items are dropped alone, in the order their drops are reported. A bad
---submission record makes the whole file unparseable instead (AD-5).
---@type lookout.StoreSection[]
local DROPPABLE = { "drafts", "viewed", "notes", "refused" }

-- Field parsers: each answers (true, value) or (false, why) ------------------------------------------------

---@alias lookout.store_parse.Parser fun(v: any): boolean, any

---@param v any
---@return boolean
local function is_integer(v)
  return type(v) == "number" and v == math.floor(v) and v > -math.huge and v < math.huge
end

---A parser accepting what `accepts` holds for, as it is.
---@param accepts fun(v: any): boolean
---@param why string
---@return lookout.store_parse.Parser
local function check(accepts, why)
  return function(v)
    if accepts(v) then
      return true, v
    end
    return false, why
  end
end

---A parser from one of core/path.lua's, answering its typed value.
---@param parse fun(v: any): lookout.Result
---@param why string
---@return lookout.store_parse.Parser
local function from_path(parse, why)
  return function(v)
    local r = parse(v)
    if r.ok then
      return true, r.value
    end
    return false, why
  end
end

---@param p lookout.store_parse.Parser
---@return lookout.store_parse.Parser
local function optional(p)
  return function(v)
    if v == nil then
      return true, nil
    end
    return p(v)
  end
end

---@param v any
---@return boolean
local function has_control(v)
  return v:find("[%z\1-\31\127]") ~= nil
end

---A list: a table whose keys are exactly 1..n.
---@param v any
---@return boolean
local function is_list(v)
  if type(v) ~= "table" then
    return false
  end
  local n = 0
  for _ in pairs(v) do
    n = n + 1
  end
  for i = 1, n do
    if v[i] == nil then
      return false
    end
  end
  return true
end

---A list each of whose elements `p` parses, answered as a fresh list.
---@param p lookout.store_parse.Parser
---@param why string
---@return lookout.store_parse.Parser
local function list_of(p, why)
  return function(v)
    if not is_list(v) then
      return false, why
    end
    local out = {}
    for i, el in ipairs(v) do
      local ok, parsed = p(el)
      if not ok then
        return false, why
      end
      out[i] = parsed
    end
    return true, out
  end
end

local P = {}

---Text naming something: not empty, no control character.
---@param v any
---@return boolean
local function is_label(v)
  return type(v) == "string" and v ~= "" and not has_control(v)
end

P.id = check(is_label, "is not an id")
P.name = check(is_label, "is not a name")

P.text = check(function(v)
  return type(v) == "string"
end, "is not text")

P.boolean = check(function(v)
  return type(v) == "boolean"
end, "is not a boolean")

P.count = check(function(v)
  return is_integer(v) and v >= 0
end, "is not a count")

P.line = check(function(v)
  return is_integer(v) and v >= 1
end, "is not a line number")

P.side = check(function(v)
  return v == "LEFT" or v == "RIGHT"
end, "is not LEFT or RIGHT")

P.event = check(review_event.is_event, "is not a review event")

-- GitHub's logins, bots ("dependabot[bot]") included: core/gh_parse.lua accepts the same.
P.login = check(function(v)
  return type(v) == "string" and v:find("^[%w][%w_.%-%[%]]*$") ~= nil
end, "is not a login")

P.fingerprint = check(function(v)
  return type(v) == "string" and #v == 64 and v:find("^%x+$") ~= nil
end, "is not a SHA-256 fingerprint")

P.sha = from_path(path.sha, "is not a SHA")
P.repo_path = from_path(path.repo_path, "is not a repository path")
P.range = from_path(path.line_range, "is not a line range")
local pr_number = from_path(path.pr_number, "is not a PR number")

---A PR number stored as a JSON number (path.pr_number also reads decimal text, which no file holds).
---@param v any
---@return boolean, any
function P.pr(v)
  if type(v) ~= "number" then
    return false, "is not a PR number"
  end
  return pr_number(v)
end

-- A line of code: no line break inside.
P.lines = list_of(check(function(v)
  return type(v) == "string" and not v:find("\n", 1, true)
end, ""), "is not a list of lines")

---A table of draft id -> the rev a plan read.
---@param v any
---@return boolean, any
function P.draft_revs(v)
  if type(v) ~= "table" then
    return false, "is not an object"
  end
  local out = {}
  for id, rev in pairs(v) do
    if not (P.id(id) and P.id(rev)) then
      return false, "is not a map of draft ids to revs"
    end
    out[id] = rev
  end
  return true, out
end

-- Records and tagged unions ------------------------------------------------------------------------------

---A record's fields, each { field, parser }.
---@alias lookout.store_parse.Spec { [1]: string, [2]: lookout.store_parse.Parser }[]

---The record `spec` describes, read from `node` into a fresh table; the first failing field names why.
---@param node any
---@param spec lookout.store_parse.Spec
---@return boolean, any
local function fields(node, spec)
  if type(node) ~= "table" then
    return false, "is not an object"
  end
  local out = {}
  for _, f in ipairs(spec) do
    local ok, v = f[2](node[f[1]])
    if not ok then
      return false, f[1] .. " " .. v
    end
    out[f[1]] = v
  end
  return true, out
end

---@param spec lookout.store_parse.Spec
---@return lookout.store_parse.Parser
local function record(spec)
  return function(node)
    return fields(node, spec)
  end
end

---A variant of a tagged union: `shared` fields, then those of the variant `node.kind` names, then the
---variant's `invariant`, which answers why a parsed value breaks it (nil when it holds).
---@alias lookout.store_parse.Variant { fields: lookout.store_parse.Spec, invariant: (fun(v: table): string?)? }

---@param shared lookout.store_parse.Spec
---@param variants table<string, lookout.store_parse.Variant>
---@return lookout.store_parse.Parser
local function union(shared, variants)
  local specs = {} ---@type table<string, lookout.store_parse.Spec>
  for kind, variant in pairs(variants) do
    specs[kind] = vim.list_extend(vim.list_extend({}, shared), variant.fields)
  end
  return function(node)
    if type(node) ~= "table" then
      return false, "is not an object"
    end
    local variant = type(node.kind) == "string" and variants[node.kind]
    if not variant then
      return false, "kind is unknown"
    end
    local ok, out = fields(node, specs[node.kind])
    if not ok then
      return false, out
    end
    out.kind = node.kind
    local why = variant.invariant and variant.invariant(out)
    if why then
      return false, why
    end
    return true, out
  end
end

-- Values of each section (types/comments.lua, types/submit.lua) ---------------------------------------------

---@param v { range: lookout.LineRange, snapshot: string[] }
---@return string?
local function covers_range(v)
  if #v.snapshot ~= v.range.last - v.range.first + 1 then
    return "snapshot does not cover range"
  end
end

---@type table<lookout.StoreSection, lookout.store_parse.Parser>
local VALUE = {}

VALUE.drafts = union({ { "id", P.id }, { "path", P.repo_path }, { "side", P.side }, { "commit", P.sha }, { "body", P.text } }, {
  file = { fields = {} },
  line = {
    fields = { { "line", P.line }, { "snapshot", P.lines } },
    invariant = function(d)
      if #d.snapshot ~= 1 then
        return "snapshot is not one line"
      end
    end,
  },
  range = {
    fields = { { "range", P.range }, { "snapshot", P.lines } },
    invariant = function(d)
      if d.range.first == d.range.last then
        return "range is not two or more lines"
      end
      return covers_range(d)
    end,
  },
  suggestion = {
    fields = { { "range", P.range }, { "snapshot", P.lines }, { "replacement", P.lines } },
    invariant = function(d)
      if d.side ~= "RIGHT" then
        return "side of a suggestion is not RIGHT"
      end
      return covers_range(d)
    end,
  },
})

VALUE.viewed = record({ { "path", P.repo_path }, { "blob", P.sha } })

local NOTE_REV = union({}, {
  commit = { fields = { { "sha", P.sha } } },
  worktree = { fields = {} },
})

VALUE.notes = union({ { "id", P.id }, { "path", P.repo_path }, { "rev", NOTE_REV }, { "body", P.text } }, {
  file = { fields = {} },
  lines = { fields = { { "range", P.range }, { "snapshot", P.lines } }, invariant = covers_range },
})

VALUE.refused = record({ { "id", P.id }, { "text", P.text }, { "reason", P.text } })

local SUBMISSION = record({
  { "id", P.id },
  { "login", P.login },
  { "pr", P.pr },
  { "commit", P.sha },
  { "event", P.event },
  { "typed", optional(P.text) },
  { "body", P.text },
  { "inline_count", P.count },
  { "comments", optional(list_of(record({ { "path", P.repo_path }, { "body", P.text } }), "is not a list of comments")) },
  { "draft_revs", P.draft_revs },
  { "fingerprint", P.fingerprint },
  { "started_at", P.count },
  { "settle_until", P.count },
})

function VALUE.submissions(node)
  local ok, r = SUBMISSION(node)
  if not ok then
    return false, r
  elseif r.settle_until <= r.started_at then
    return false, "settle_until is not after started_at"
  end
  r.typed = r.typed or r.body -- a record from before `typed`: all of its body is kept
  return true, r
end

-- Items and sections -------------------------------------------------------------------------------------

local STAMP = record({
  { "rev", P.id },
  { "prev_rev", optional(P.id) },
  { "older_revs", optional(list_of(P.id, "is not a list of revs")) },
  { "at", P.count },
  { "deleted", P.boolean },
})

---section -> the parser of its keys: a viewed mark is keyed by its path, every other item by its id.
---@type table<lookout.StoreSection, lookout.store_parse.Parser>
local KEY = { drafts = P.id, viewed = P.repo_path, notes = P.id, refused = P.id, submissions = P.id }

---One item of `section` stored under `key`: a tombstone, or a live item whose value is keyed by key_of.
---@param section lookout.StoreSection
---@param key any
---@param node any
---@return boolean, any
local function item(section, key, node)
  local key_ok, key_why = KEY[section](key)
  if not key_ok then
    return false, "key " .. key_why
  end
  local ok, out = STAMP(node)
  if not ok then
    return false, out
  elseif out.older_revs and not out.prev_rev then
    return false, "older_revs without a prev_rev"
  end
  if out.deleted then
    if node.value ~= nil then
      return false, "a tombstone carries a value"
    end
    return true, out
  end
  if node.value == nil then
    return false, "a live item has no value"
  end
  local value_ok, value = VALUE[section](node.value)
  if not value_ok then
    return false, value
  end
  if review_doc.key_of(section, value) ~= key then
    return false, "key is not its value's"
  end
  out.value = value
  return true, out
end

---An item key as one log line.
---@param key any
---@return string
local function shown(key)
  return type(key) == "string" and text.single_line(text.sanitize(key)) or tostring(key)
end

---The keys of `t`, in a stable order, so drops are reported alike on every read.
---@param t table
---@return any[]
local function sorted_keys(t)
  local keys = vim.tbl_keys(t)
  table.sort(keys, function(a, b)
    return tostring(a) < tostring(b)
  end)
  return keys
end

---The parsed items of a section stored as `node`, each one `parse` refuses reported in `dropped`.
---@param section string
---@param node any
---@param parse fun(key: any, node: any): boolean, any
---@param dropped lookout.Dropped[]
---@return table
local function section_of(section, node, parse, dropped)
  local out = {}
  if node == nil then
    return out
  elseif type(node) ~= "table" then
    dropped[#dropped + 1] = { kind = "section", section = section, reason = "is not an object" }
    return out
  end
  for _, key in ipairs(sorted_keys(node)) do
    local ok, parsed = parse(key, node[key])
    if ok then
      out[key] = parsed
    else
      dropped[#dropped + 1] = { kind = "item", section = section, id = shown(key), reason = parsed }
    end
  end
  return out
end

---The log line for what a parse of the file at `path` dropped: the item by its id, or the whole section.
---@param path string
---@param d lookout.Dropped
---@return string
function M.describe_dropped(path, d)
  if d.kind == "section" then
    return ("store %s dropped the whole %s section: %s"):format(path, d.section, d.reason)
  end
  return ("store %s dropped %s %s: %s"):format(path, d.section, d.id, d.reason)
end

---The sections a warning names, with what it calls one item, several and all of them: they hold text the
---user wrote for a review.
---@type { section: lookout.StoreSection, one: string, many: string, all: string }[]
local WRITTEN = {
  { section = "drafts", one = "draft", many = "drafts", all = "its whole drafts section" },
  { section = "notes", one = "note", many = "notes", all = "its whole notes section" },
  { section = "refused", one = "unsent reply", many = "unsent replies", all = "all its unsent replies" },
}

---The one line telling the user that text they wrote in the review file at `path` could not be read, so
---that they can copy the file before the next write leaves them out, or (`erased`) that a write just did.
---Nil when `dropped` names none.
---@param path string
---@param dropped lookout.Dropped[]
---@param erased boolean
---@return string?
function M.describe_unread(path, dropped, erased)
  local what = {}
  for _, w in ipairs(WRITTEN) do
    local count, whole = 0, false
    for _, d in ipairs(dropped) do
      if d.section == w.section then
        count, whole = count + 1, whole or d.kind == "section"
      end
    end
    if count > 0 then
      what[#what + 1] = whole and w.all or ("%d %s"):format(count, count == 1 and w.one or w.many)
    end
  end
  if #what == 0 then
    return nil
  end
  local line = erased and "lookout: could not read %s in %s; a write to that file just erased what it could not read (:Lookout log says why)"
    or "lookout: cannot read %s in %s; the next write to that file erases what it cannot read, so copy the file first (:Lookout log says why)"
  local named = #what > 2 and table.concat(what, ", ", 1, #what - 1) .. " and " .. what[#what] or table.concat(what, " and ")
  return line:format(named, text.single_line(text.sanitize(path)))
end

---The parsed items of a review document's section, each bad one reported in `dropped`.
---@param section lookout.StoreSection
---@param node any
---@param dropped lookout.Dropped[]
---@return table
local function items_of(section, node, dropped)
  return section_of(section, node, function(key, stored)
    return item(section, key, stored)
  end, dropped)
end

-- The review key ------------------------------------------------------------------------------------------

---The invariant of a branch-derived key: its hash8 is the first 8 hex of the SHA-256 of its `field`,
---as core/repo.lua's review_key builds it.
---@param field "name"|"branch"
---@return fun(k: table): string?
local function hash8_of(field)
  return function(v)
    if v.hash8 ~= sha256.hex(v[field]):sub(1, 8) then
      return "hash8 is not the branch name's"
    end
  end
end

local HASH8 = check(function(v)
  return type(v) == "string" and v:find("^%x%x%x%x%x%x%x%x$") ~= nil
end, "is not 8 hex characters")

local REVIEW_KEY = union({}, {
  pr = { fields = { { "n", P.pr } } },
  commit = { fields = { { "sha", P.sha } } },
  branch = { fields = { { "name", P.name }, { "hash8", HASH8 } }, invariant = hash8_of("name") },
  since = { fields = { { "branch", P.name }, { "hash8", HASH8 }, { "from", P.sha } }, invariant = hash8_of("branch") },
})

-- Files ----------------------------------------------------------------------------------------------------

---@param why string
---@return lookout.Err
local function unparseable(why)
  return result.err({ kind = "local_failed", op = "store.load", detail = "not a lookout review file: " .. why })
end

---The live submission records of parsed items.
---@param items table<string, lookout.SubmissionItem>
---@return integer
local function live_count(items)
  local n = 0
  for _, stored in pairs(items) do
    n = n + (stored.deleted and 0 or 1)
  end
  return n
end

---A review file, decoded: `current` for schema 1, `newer` (read with schema-1 rules, for display only)
---for a later one; local_failed{op = "store.load"} for no review document, a malformed submission
---record or two live ones.
---@param decoded any
---@return lookout.Result  Result<lookout.ParsedDoc>
function M.parse_review_doc(decoded)
  if type(decoded) ~= "table" then
    return unparseable("not a JSON object")
  elseif not (is_integer(decoded.schema) and decoded.schema >= 1) then
    return unparseable("no schema")
  end
  local key_ok, key = REVIEW_KEY(decoded.key)
  if not key_ok then
    return unparseable("key " .. key)
  end
  local doc, dropped = { schema = 1, key = key }, {}
  for _, section in ipairs(DROPPABLE) do
    doc[section] = items_of(section, decoded[section], dropped)
  end
  local bad_records = {}
  doc.submissions = items_of("submissions", decoded.submissions, bad_records)
  local bad = bad_records[1]
  if bad then
    return unparseable(("submission record %s: %s"):format(bad.id or "section", bad.reason))
  elseif live_count(doc.submissions) > 1 then
    return unparseable("two submission records are live")
  end
  if decoded.schema == 1 then
    return result.ok({ kind = "current", doc = doc, dropped = dropped })
  end
  return result.ok({ kind = "newer", schema = decoded.schema, doc = doc, dropped = dropped })
end

-- The commit-to-PR cache (FR-104) ---------------------------------------------------------------------------

local ACTOR = union({}, {
  user = { fields = { { "login", P.login } } },
  unknown = { fields = {} },
})

local PR_REF_STATE = union({}, {
  open = { fields = {} },
  merged = { fields = { { "at", P.count } } },
  closed = { fields = {} },
})

local PR_REF = record({
  { "number", P.pr },
  { "title", P.text },
  { "author", ACTOR },
  { "base_ref", P.name },
  { "state", PR_REF_STATE },
})

local PR_REFS = list_of(function(v)
  local ok, pr = PR_REF(v)
  if ok then
    pr.title = text.single_line(text.sanitize(pr.title))
  end
  return ok, pr
end, "is not a list of PRs")

---One cache entry: its key a lowercase SHA, its value the commit's whole PR list (one bad PR drops the
---entry, so a partial list is never cached as the commit's complete one).
---@param key any
---@param node any
---@return boolean, any
local function entry(key, node)
  local sha_ok, sha = P.sha(key)
  if not sha_ok or sha ~= key then
    return false, "key is not a lowercase SHA"
  end
  return PR_REFS(node)
end

---The commit-prs cache, decoded: { schema: 1, entries: table<Sha, PrRef[]> }, its bad entries dropped
---under the section "entries". A file of another schema is local_failed{op = "store.load"}.
---@param decoded any
---@return lookout.Result  Result<{ entries: table<lookout.Sha, lookout.PrRef[]>, dropped: lookout.Dropped[] }>
function M.parse_commit_prs(decoded)
  if type(decoded) ~= "table" then
    return unparseable("not a JSON object")
  elseif decoded.schema ~= 1 then
    return unparseable("schema is not 1")
  end
  local dropped = {}
  local entries = section_of("entries", decoded.entries, entry, dropped)
  return result.ok({ entries = entries, dropped = dropped })
end

-- A writer's saved revs (NFR-023) ------------------------------------------------------------------------------

---A saved-revs file, decoded (shell/store.lua's saved/<repo key>/<writer>/<review key>.json): each
---section's string id -> string rev entries, every section present; anything else is reported in
---`dropped` and left out, so a corrupt file still yields what it holds. Bytes that are not JSON drop every
---section, naming the decoder's error. Never raises and never changes its input.
---@param ok boolean     whether the bytes decoded
---@param decoded any    the decoded value, or the decoder's error
---@return lookout.SavedRevs saved
---@return lookout.Dropped[] dropped
function M.parse_saved(ok, decoded)
  local saved, dropped = {}, {}
  local whole = (not ok and ("is not JSON: " .. tostring(decoded)))
    or (type(decoded) ~= "table" and "is not a table of saved revs")
    or nil
  local sections = whole and {} or decoded
  for _, section in ipairs(store_merge.SECTIONS) do
    saved[section] = {}
    local node = sections[section]
    if whole or (node ~= nil and type(node) ~= "table") then
      dropped[#dropped + 1] = { kind = "section", section = section, reason = whole or "is not a table of saved revs" }
    end
    for id, rev in pairs(type(node) == "table" and node or {}) do
      if type(id) == "string" and type(rev) == "string" then
        saved[section][id] = rev
      else
        dropped[#dropped + 1] = { kind = "item", section = section, id = tostring(id), reason = "is not a saved rev" }
      end
    end
  end
  return saved, dropped
end

return M
