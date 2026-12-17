-- shell/store: the StorePort (types/store.lua, CT-8; AD-4, AD-5, AD-26). The only module that writes
-- files or takes a lock (tests/matrix/store_writes_spec.lua). It locks, reads, parses through
-- core/store_parse, calls the pure core (review_doc.claim/settle, store_merge.merge/lost), writes by
-- tmp + fsync + rename and answers; every rule about what a document holds lives in the core.
--
-- Files, all under <common dir>/lookout/:
--   reviews/<repo key>/<review key>.json   one per review, shared by every worktree
--   <file>.lock                            flock(LOCK_EX | LOCK_NB) on its descriptor, retried every 20 ms
--                                          for up to 2 s; never deleted, never broken: the kernel frees it
--                                          when the descriptor closes or the holder dies
--   <file>.<pid>.<hrtime>.tmp              a write in progress, renamed over <file>; never read
--   commit-prs/<repo key>.json             the commit-to-PR cache (FR-104), merged as a union
--   saved/<repo key>/<writer>/<review key>.json
--                                          this writer's saved revs (lookout.SavedRevs): what `lost`
--                                          compares the stored document with, kept on disk so a
--                                          replacement made while this Neovim was closed is reported by
--                                          its next load (NFR-023). <writer> is 16 hex of the SHA-256 of
--                                          StoreOpts.writer. Not named *.json under reviews/, so no
--                                          reader of review files meets it.
--
-- Every write runs under its file's lock on the freshly read and parsed file. A review file that is not
-- this review's document (not JSON, refused by store_parse, another key) or that a later lookout wrote is
-- never overwritten: each write to it answers local_failed naming it and the cause. A load of one that is
-- not this review's document announces that refusal as one line, local_failed{op = "store.load"} through
-- result.describe (FR-101), once until a load finds the file readable or refused for another cause. It
-- goes through on_lost, the one notification channel StoreOpts gives the store (types/store.lua). A
-- saved-revs file that is not JSON or holds a malformed section or rev is read for what it
-- holds; its drops go to on_dropped, and on_lost announces once, as one local_failed{op =
-- "store.saved_revs"} line naming the file, that lost-edit detection (NFR-023) is weakened for that
-- review; the load then rewrites the file whole, so a later read has nothing to announce. A saved-revs
-- write that fails is retried by the next load or save of that review. Lost
-- edits are looked for on every load and on the re-read inside every save; each is announced once through
-- on_lost, and the writer's saved rev for it becomes the winner's. Two Neovims of one writer (one
-- checkout) keep their saved revs apart in memory; the last to write the file wins, which can repeat or
-- miss a lost-edit line, never an edit.

local repo = require("lookout.core.repo")
local result = require("lookout.core.result")
local review_doc = require("lookout.core.review_doc")
local sha256 = require("lookout.core.sha256")
local store_merge = require("lookout.core.store_merge")
local store_parse = require("lookout.core.store_parse")

local M = {}

local LOCK_WAIT_MS = 2000
local LOCK_RETRY_MS = 20
local FILE_MODE = 420 -- 0644
local DIR_MODE = 493 -- 0755
local LUANIL = { luanil = { object = true, array = true } }

---@type lookout.StoreSection[]
local SECTIONS = { "drafts", "viewed", "notes", "refused", "submissions" }

-- The lock: flock(2) through LuaJIT ffi ------------------------------------------------------------------------

---What one non-blocking flock attempt found.
---@alias lookout.store.Attempt "locked" | "busy" | "failed"

---One non-blocking exclusive flock on `fd`, or nil when this Neovim has no LuaJIT ffi.
---@type (fun(fd: integer): lookout.store.Attempt, string?)?
local try_flock = (function()
  local has_ffi, ffi = pcall(require, "ffi")
  if not has_ffi then
    return nil
  end
  pcall(ffi.cdef, "int flock(int fd, int operation);") -- raises only when another module declared it first
  local LOCK_EX, LOCK_NB = 2, 4
  local EWOULDBLOCK = (ffi.os == "OSX" or ffi.os == "BSD") and 35 or 11
  return function(fd)
    if ffi.C.flock(fd, LOCK_EX + LOCK_NB) == 0 then
      return "locked"
    end
    local errno = ffi.errno()
    if errno == EWOULDBLOCK then
      return "busy"
    end
    return "failed", ("flock failed with errno %d"):format(errno)
  end
end)()

---@param op string
---@param detail string
---@return lookout.Err
local function failed(op, detail)
  return result.err({ kind = "local_failed", op = op, detail = detail })
end

-- Files ------------------------------------------------------------------------------------------------------

---`dir` and its missing parents.
---@param dir string
---@return true? ok
---@return string? err
local function mkdir_p(dir)
  local stat = vim.uv.fs_stat(dir)
  if stat then
    return stat.type == "directory" or nil, dir .. " is not a directory"
  end
  local parent = vim.fs.dirname(dir)
  if parent ~= dir then
    local ok, err = mkdir_p(parent)
    if not ok then
      return nil, err
    end
  end
  local ok, err, code = vim.uv.fs_mkdir(dir, DIR_MODE)
  if ok or code == "EEXIST" then
    return true
  end
  return nil, err
end

---The file's bytes; nil when it does not exist.
---@param path string
---@return lookout.Result  Result<string?>
local function read_file(path)
  local fd, err, code = vim.uv.fs_open(path, "r", 0)
  if not fd then
    if code == "ENOENT" then
      return result.ok(nil)
    end
    return failed("store.read", err)
  end
  local stat, stat_err = vim.uv.fs_fstat(fd)
  local data, read_err = nil, stat_err
  if stat then
    data, read_err = vim.uv.fs_read(fd, stat.size, 0)
  end
  vim.uv.fs_close(fd)
  if not data then
    return failed("store.read", ("%s: %s"):format(path, read_err))
  end
  return result.ok(data)
end

---The JSON a file holds, decoded with luanil, or why it holds none.
---@param bytes string
---@return boolean ok
---@return any value_or_why  the decoded value, or the decoder's error
local function decode(bytes)
  return pcall(vim.json.decode, bytes, LUANIL)
end

---Why a file is not the lookout file `what` names: the JSON decode error or the parser's refusal
---(store_parse's "not a lookout review file: " lead-in dropped, since the detail says it already).
---@param path string
---@param what string     "review" or "commit-prs"
---@param cause string
---@return string
local function not_a_file(path, what, cause)
  local why = cause:gsub("^not a lookout review file: ", "")
  return ("%s is not a lookout %s file: %s"):format(path, what, why)
end

---Replaces `path` with `value` as JSON, all or nothing: a sibling .tmp written and fsynced, renamed over
---`path`, then the directory fsynced. The directory fsync is best effort: the rename has happened, and a
---filesystem that cannot fsync a directory still holds the old or the new file whole.
---@param op string
---@param path string
---@param value table
---@return lookout.Result  Result<nil>
local function write_json(op, path, value)
  local bytes = vim.json.encode(value)
  local dir = vim.fs.dirname(path)
  local made, mkdir_err = mkdir_p(dir)
  if not made then
    return failed(op, mkdir_err)
  end
  local tmp = ("%s.%d.%x.tmp"):format(path, vim.uv.os_getpid(), vim.uv.hrtime())
  local fd, open_err = vim.uv.fs_open(tmp, "w", FILE_MODE)
  if not fd then
    return failed(op, open_err)
  end
  local written, err = vim.uv.fs_write(fd, bytes, 0)
  if written == #bytes then
    written, err = vim.uv.fs_fsync(fd)
  elseif written then
    written, err = nil, ("%s: wrote %d of %d bytes"):format(tmp, written, #bytes)
  end
  vim.uv.fs_close(fd)
  if written then
    written, err = vim.uv.fs_rename(tmp, path)
  end
  if not written then
    vim.uv.fs_unlink(tmp)
    return failed(op, err)
  end
  local dir_fd = vim.uv.fs_open(dir, "r", 0)
  if dir_fd then
    vim.uv.fs_fsync(dir_fd)
    vim.uv.fs_close(dir_fd)
  end
  return result.ok(nil)
end

---Runs `body` under the exclusive lock of `path`'s `.lock` file and answers `cb` with its Result. A lock
---another descriptor holds is retried every 20 ms on the event loop; after 2 s, or when flock fails
---otherwise, `cb` answers local_failed{op = "lock"}. `body` runs synchronously while the lock is held.
---@param path string
---@param body fun(): lookout.Result
---@param cb lookout.Callback<any>
local function with_lock(path, body, cb)
  if not try_flock then
    return cb(failed("lock", "this Neovim has no LuaJIT ffi"))
  end
  local lock = path .. ".lock"
  local made, mkdir_err = mkdir_p(vim.fs.dirname(lock))
  if not made then
    return cb(failed("lock", mkdir_err))
  end
  local fd, open_err = vim.uv.fs_open(lock, "a", FILE_MODE)
  if not fd then
    return cb(failed("lock", open_err))
  end
  local deadline = vim.uv.hrtime() + LOCK_WAIT_MS * 1e6
  local function attempt()
    local got, why = try_flock(fd)
    if got == "busy" and vim.uv.hrtime() < deadline then
      vim.defer_fn(attempt, LOCK_RETRY_MS)
      return
    end
    if got ~= "locked" then
      vim.uv.fs_close(fd)
      local detail = why and ("%s: %s"):format(lock, why) or ("%s is held by another session"):format(lock)
      return cb(failed("lock", detail))
    end
    local ran, answer = pcall(body)
    vim.uv.fs_close(fd) -- releases the lock, also when body raised (a caller defect, re-raised)
    if not ran then
      error(answer, 0)
    end
    cb(answer)
  end
  attempt()
end

-- Saved revs (NFR-023) -----------------------------------------------------------------------------------------

---A saved-revs file, decoded: each section's string id -> string rev entries; anything else is
---reported in `dropped` and left out. A file that is not JSON drops every section, naming the error.
---@param ok boolean     whether the bytes decoded
---@param decoded any    the decoded value, or the decoder's error
---@return lookout.SavedRevs saved
---@return lookout.Dropped[] dropped
local function parse_saved(ok, decoded)
  local saved, dropped = {}, {}
  local whole = (not ok and ("is not JSON: " .. tostring(decoded)))
    or (type(decoded) ~= "table" and "is not a table of saved revs")
    or nil
  local sections = whole and {} or decoded
  for _, section in ipairs(SECTIONS) do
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

---`saved` with every entry of `more` laid over it.
---@param saved lookout.SavedRevs
---@param more lookout.SavedRevs
---@return lookout.SavedRevs
local function overlay(saved, more)
  local out = {}
  for _, section in ipairs(SECTIONS) do
    out[section] = vim.tbl_extend("force", {}, saved[section] or {}, more[section] or {})
  end
  return out
end

---The rev each lost entry's winner is stored under: what the writer adopts, so it reports each once.
---@param entries lookout.LostEntry[]
---@return lookout.SavedRevs
local function winners(entries)
  local out = {}
  for _, e in ipairs(entries) do
    out[e.section] = out[e.section] or {}
    out[e.section][e.id] = e.item.rev
  end
  return out
end

-- The store -----------------------------------------------------------------------------------------------------

---@param opts lookout.StoreOpts
---@return lookout.StorePort
function M.new(opts)
  local repo_key = repo.repo_key(opts.repo)
  local base_dir = opts.common_dir .. "/lookout"
  local reviews_dir = ("%s/reviews/%s"):format(base_dir, repo_key)
  local saved_dir = ("%s/saved/%s/%s"):format(base_dir, repo_key, sha256.hex(opts.writer):sub(1, 16))
  local cache_path = ("%s/commit-prs/%s.json"):format(base_dir, repo_key)

  ---key string -> this writer's saved revs for that review, read from disk on first use
  ---@type table<string, lookout.SavedRevs>
  local saved_by_key = {}
  ---key string -> the saved revs its file holds, as read whole or last written; nil: not known
  ---@type table<string, lookout.SavedRevs>
  local on_disk_by_key = {}
  ---key string -> the refusal last announced for its review file; nil once a load found it readable
  ---@type table<string, string>
  local announced_by_key = {}

  local function stamp()
    return { now = opts.now(), rev_ids = { opts.rev_id() } }
  end

  ---@param path string
  ---@param dropped lookout.Dropped[]
  local function report_dropped(path, dropped)
    if #dropped > 0 then
      opts.on_dropped(path, dropped)
    end
  end

  ---The review file read: its Loaded and, when that is readonly, the refusal every write to it answers,
  ---built where the reason is decided.
  ---@alias lookout.store.Read
  ---| { loaded: { kind: "writable", doc: lookout.ReviewDoc } }
  ---| { loaded: { kind: "readonly", doc: lookout.ReviewDoc, reason: "unparseable" | "newer_schema" }, refusal: string }

  ---@param key lookout.ReviewKey
  ---@param path string
  ---@param cause string   why the file is not this review's document
  ---@return lookout.Result  Result<lookout.store.Read>
  local function unparseable(key, path, cause)
    return result.ok({
      loaded = { kind = "readonly", doc = review_doc.empty(key), reason = "unparseable" },
      refusal = not_a_file(path, "review", cause),
    })
  end

  ---The review file: writable empty when there is none; readonly when it is not this review's document
  ---(not JSON, refused by the parser, another review's key) or a later lookout wrote it, its refusal
  ---naming the cause. Dropped items go to on_dropped.
  ---@param key lookout.ReviewKey
  ---@param path string
  ---@return lookout.Result  Result<lookout.store.Read>
  local function read_doc(key, path)
    local bytes = read_file(path)
    if not bytes.ok then
      return bytes
    elseif bytes.value == nil then
      return result.ok({ loaded = { kind = "writable", doc = review_doc.empty(key) } })
    end
    local decoded_ok, decoded = decode(bytes.value)
    if not decoded_ok then
      return unparseable(key, path, "not JSON: " .. tostring(decoded))
    end
    local parsed = store_parse.parse_review_doc(decoded)
    if not parsed.ok then
      return unparseable(key, path, parsed.error.detail)
    elseif not vim.deep_equal(parsed.value.doc.key, key) then
      return unparseable(key, path, "it holds the review " .. repo.key_string(parsed.value.doc.key))
    end
    report_dropped(path, parsed.value.dropped)
    if parsed.value.kind == "newer" then
      return result.ok({
        loaded = { kind = "readonly", doc = parsed.value.doc, reason = "newer_schema" },
        refusal = ("%s was written by a newer lookout (schema %d); it is read-only here"):format(path, parsed.value.schema),
      })
    end
    return result.ok({ loaded = { kind = "writable", doc = parsed.value.doc } })
  end

  ---The review file's document when it may be written, else local_failed{op} with its refusal.
  ---@return lookout.Result  Result<lookout.ReviewDoc>
  local function writable_doc(op, key, path)
    local read = read_doc(key, path)
    if not read.ok then
      return read
    elseif read.value.loaded.kind == "readonly" then
      return failed(op, read.value.refusal)
    end
    return result.ok(read.value.loaded.doc)
  end

  ---@param ks string
  ---@return string
  local function saved_path(ks)
    return ("%s/%s.json"):format(saved_dir, ks)
  end

  ---@param ks string
  ---@return lookout.Result  Result<lookout.SavedRevs>
  local function saved_of(ks)
    if saved_by_key[ks] then
      return result.ok(saved_by_key[ks])
    end
    local path = saved_path(ks)
    local bytes = read_file(path)
    if not bytes.ok then
      return bytes
    end
    local saved, dropped = parse_saved(true, {}) -- no file holds no revs
    if bytes.value ~= nil then
      saved, dropped = parse_saved(decode(bytes.value))
    end
    report_dropped(path, dropped)
    if #dropped > 0 then -- read once per review per store: saved_by_key answers every later call
      local detail = ("%s is unreadable in part, so an edit another session made while this one was closed may not be named as lost"):format(path)
      opts.on_lost({ result.describe({ kind = "local_failed", op = "store.saved_revs", detail = detail }) })
    end
    saved_by_key[ks] = saved
    on_disk_by_key[ks] = #dropped == 0 and saved or nil -- a file with drops is rewritten whole
    return result.ok(saved)
  end

  ---Adopts `next` as this writer's saved revs for the review, announces `lost` once through on_lost, and
  ---writes `next` to disk unless the file is known to hold it. The announcement and the memory never wait
  ---on the disk; a failed disk write answers local_failed, which fails the load or save that called it (a
  ---save's document is written by then; merging it again on the next save changes nothing in it and
  ---retries this write).
  ---@param ks string
  ---@param next lookout.SavedRevs
  ---@param lost lookout.LostEntry[]
  ---@return lookout.Result  Result<nil>
  local function remember(ks, next, lost)
    saved_by_key[ks] = next
    if #lost > 0 then
      opts.on_lost(vim.tbl_map(store_merge.describe_lost, lost))
    end
    if vim.deep_equal(on_disk_by_key[ks], next) then
      return result.ok(nil)
    end
    local written = write_json("store.saved_revs", saved_path(ks), next)
    on_disk_by_key[ks] = written.ok and next or nil
    return written
  end

  ---@param key lookout.ReviewKey
  ---@return string ks, string path
  local function review_path(key)
    local ks = repo.key_string(key)
    return ks, ("%s/%s.json"):format(reviews_dir, ks)
  end

  ---Runs `edit(fresh document)` under the review file's lock; `edit` answers the document to write (nil:
  ---none) and the call's answer.
  ---@param op string
  ---@param key lookout.ReviewKey
  ---@param edit fun(doc: lookout.ReviewDoc): lookout.ReviewDoc?, any
  ---@param cb lookout.Callback<any>
  local function locked_edit(op, key, edit, cb)
    local _, path = review_path(key)
    with_lock(path, function()
      local fresh = writable_doc(op, key, path)
      if not fresh.ok then
        return fresh
      end
      local doc, answer = edit(fresh.value)
      if doc then
        local written = write_json(op, path, doc)
        if not written.ok then
          return written
        end
      end
      return result.ok(answer)
    end, cb)
  end

  ---@type lookout.StorePort
  local port = {}

  ---Announces, once, that the review file a load read is not this review's document.
  ---@param ks string
  ---@param read lookout.store.Read
  local function announce_unparseable(ks, read)
    local refusal = read.loaded.reason == "unparseable" and read.refusal or nil
    if refusal and refusal ~= announced_by_key[ks] then
      opts.on_lost({ result.describe({ kind = "local_failed", op = "store.load", detail = refusal }) })
    end
    announced_by_key[ks] = refusal
  end

  function port.load(key, cb)
    local ks, path = review_path(key)
    local read = read_doc(key, path)
    if not read.ok then
      return cb(read)
    end
    announce_unparseable(ks, read.value)
    local saved = saved_of(ks)
    if not saved.ok then
      return cb(saved)
    end
    local lost = store_merge.lost(saved.value, read.value.loaded.doc)
    local kept = remember(ks, overlay(saved.value, winners(lost)), lost)
    if not kept.ok then
      return cb(kept)
    end
    cb(result.ok({ loaded = read.value.loaded, lost = lost }))
  end

  function port.save(key, base, mine, cb)
    local ks, path = review_path(key)
    with_lock(path, function()
      local theirs = writable_doc("store.save", key, path)
      if not theirs.ok then
        return theirs
      end
      local saved = saved_of(ks)
      if not saved.ok then
        return saved
      end
      local lost = store_merge.lost(saved.value, theirs.value)
      local adopted = overlay(saved.value, winners(lost))
      local merged = store_merge.merge(base, mine, theirs.value, opts.now())
      local written = write_json("store.save", path, merged.doc)
      local kept = remember(ks, written.ok and overlay(adopted, merged.saved) or adopted, lost)
      if not written.ok then
        return written
      elseif not kept.ok then
        return kept
      end
      return result.ok({ doc = merged.doc, conflicts = merged.conflicts, lost = lost })
    end, cb)
  end

  function port.claim_submission(key, claim, cb)
    locked_edit("store.claim", key, function(doc)
      local outcome = review_doc.claim(doc, claim, stamp())
      return outcome.kind == "claimed" and outcome.doc or nil, outcome
    end, cb)
  end

  function port.settle_submission(key, s, cb)
    locked_edit("store.settle", key, function(doc)
      local out = review_doc.settle(doc, s, stamp())
      return not vim.deep_equal(out, doc) and out or nil, { doc = out } -- written only when its content changed
    end, cb)
  end

  ---The cache's entries; local_failed naming the file when it is not a commit-prs file.
  ---@param op string
  ---@return lookout.Result  Result<table<lookout.Sha, lookout.PrRef[]>>
  local function cache_entries(op)
    local bytes = read_file(cache_path)
    if not bytes.ok then
      return bytes
    elseif bytes.value == nil then
      return result.ok({})
    end
    local decoded_ok, decoded = decode(bytes.value)
    if not decoded_ok then
      return failed(op, not_a_file(cache_path, "commit-prs", "not JSON: " .. tostring(decoded)))
    end
    local parsed = store_parse.parse_commit_prs(decoded)
    if not parsed.ok then
      return failed(op, not_a_file(cache_path, "commit-prs", parsed.error.detail))
    end
    report_dropped(cache_path, parsed.value.dropped)
    return result.ok(parsed.value.entries)
  end

  function port.commit_prs_get(sha, cb)
    local entries = cache_entries("commit_prs.get")
    if not entries.ok then
      return cb(entries)
    end
    cb(result.ok(entries.value[sha]))
  end

  function port.commit_prs_put(sha, prs, cb)
    with_lock(cache_path, function()
      local entries = cache_entries("commit_prs.put")
      if not entries.ok then
        return entries
      elseif entries.value[sha] then
        return result.ok(nil) -- a commit's PRs never change: the first list stored stays
      end
      local union = vim.tbl_extend("force", {}, entries.value, { [sha] = prs })
      return write_json("commit_prs.put", cache_path, { schema = 1, entries = union })
    end, cb)
  end

  return port
end

return M
