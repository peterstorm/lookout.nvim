-- shell/store: the StorePort (types/store.lua, CT-8; AD-4, AD-5, AD-26). The only module that writes
-- files or takes a lock (tests/matrix/store_writes_spec.lua). It locks, reads, decodes, parses through
-- core/store_parse (parse_review_doc, parse_commit_prs, parse_saved), calls the pure core
-- (review_doc.claim/settle, store_merge.adopt/merge/overlay), writes by tmp + fsync + rename and
-- answers; every rule about what a document or a saved-revs file holds lives in the core.
--
-- Files, all under <common dir>/lookout/:
--   reviews/<repo key>/<review key>.json   one per review, shared by every worktree
--   <file>.lock                            flock(LOCK_EX | LOCK_NB) on its descriptor, retried every 20 ms
--                                          for up to 2 s; never deleted, never broken: the kernel frees it
--                                          when the descriptor closes or the holder dies
--   <file>.<pid>.<hrtime>.tmp              a write in progress, renamed over <file>; never read
--   commit-prs/<repo key>.json             the commit-to-PR cache (FR-104), merged as a union, a commit's
--                                          lists joined by core/history.join_prs
--   saved/<repo key>/<writer>/<review key>.json
--                                          this writer's saved revs (lookout.SavedRevs): what `lost`
--                                          compares the stored document with, kept on disk so a
--                                          replacement made while this Neovim was closed is reported by
--                                          its next load (NFR-023). <writer> is 16 hex of the SHA-256 of
--                                          StoreOpts.writer. Not named *.json under reviews/, so no
--                                          reader of review files meets it.
--
-- No write holds the editor up: a file is written, flushed and renamed off the main loop, and the call answers
-- once that is over. Reading a file, and making its directory, wait for no flush and stay on the main loop. The calls on one file take turns in this Neovim, a load included, so each sees what the
-- one before it stored. The lock is freed as soon as the file is written, off the main loop too: a prompt that
-- holds the main loop up never keeps another session waiting. Work still under way when Neovim quits is
-- finished first (`finish`, called on VimLeavePre).
--
-- Every write of a review file or the cache runs under its file's lock on the freshly read and parsed file.
-- A review file that is not this review's document (not JSON, refused by store_parse, another key) or that a
-- later lookout wrote is never overwritten: each write to it answers local_failed naming it and the cause. A load of one that is
-- not this review's document announces that refusal as one line, local_failed{op = "store.load"} through
-- result.describe (FR-101), once until a load finds the file readable or refused for another cause. It
-- goes through on_lost, the one notification channel StoreOpts gives the store (types/store.lua).
--
-- A draft or note store_parse drops from a writable review file is left out of the next write to it, so
-- on_lost also gets one line naming the file (store_parse.describe_unread), once until a read finds the
-- file with every draft and note readable: from a load while the file can still be copied, from the write
-- that erased them when that write was the first to find them.
--
-- A saved-revs file that is not JSON or holds a malformed section or rev is read for what it
-- holds; its drops go to on_dropped, and on_lost announces once, as one local_failed{op =
-- "store.saved_revs"} line naming the file, that lost-edit detection (NFR-023) is weakened for that
-- review; the load then rewrites the file whole, so a later read has nothing to announce. A saved-revs
-- write that fails is retried by the next load or save of that review. Lost
-- edits are looked for on every load and on the re-read inside every save; each is announced once through
-- on_lost, and the writer's saved rev for it becomes the winner's. Two Neovims of one writer (one
-- checkout) keep their saved revs apart in memory; the last to write the file wins, which can repeat or
-- miss a lost-edit line, never an edit.

local async = require("lookout.async")
local history_core = require("lookout.core.history")
local repo = require("lookout.core.repo")
local result = require("lookout.core.result")
local review_doc = require("lookout.core.review_doc")
local sha256 = require("lookout.core.sha256")
local store_merge = require("lookout.core.store_merge")
local store_parse = require("lookout.core.store_parse")
local wait = require("lookout.shell.wait")

local M = {}

local LOCK_WAIT_MS = 2000
local LOCK_RETRY_MS = 20
local FILE_MODE = 420 -- 0644
local DIR_MODE = 493 -- 0755
local LUANIL = { luanil = { object = true, array = true } }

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

---A vim.uv file call off the main loop, answering what it answers when called without a callback. The flow
---goes on in the call's own callback, a fast event.
---@param call function
---@param ... any  its arguments, the callback left out
---@return any value
---@return string? err
local function on_disk(call, ...)
  local args, n = { ... }, select("#", ...) + 1
  local value, err ---@type any, string?
  async.await(function(cb)
    args[n] = function(failure, answer)
      value, err = answer, failure
      cb(result.ok(nil))
    end
    call(unpack(args, 1, n))
  end)
  return value, err
end

---Replaces `path` with `bytes`, all or nothing: a sibling .tmp written and fsynced, renamed over `path`,
---then the directory fsynced. The directory fsync is best effort: the rename has happened, and a filesystem
---that cannot fsync a directory still holds the old or the new file whole. Ends in a fast event.
---@param path string
---@param bytes string
---@return string? err  why `path` is as it was
local function replace_file(path, bytes)
  local dir = vim.fs.dirname(path)
  local made, mkdir_err = mkdir_p(dir)
  if not made then
    return mkdir_err
  end
  local tmp = ("%s.%d.%x.tmp"):format(path, vim.uv.os_getpid(), vim.uv.hrtime())
  local fd, open_err = on_disk(vim.uv.fs_open, tmp, "w", FILE_MODE)
  if not fd then
    return open_err
  end
  local written, err = on_disk(vim.uv.fs_write, fd, bytes, 0)
  if written == #bytes then
    written, err = on_disk(vim.uv.fs_fsync, fd)
  elseif written then
    written, err = nil, ("%s: wrote %d of %d bytes"):format(tmp, written, #bytes)
  end
  on_disk(vim.uv.fs_close, fd)
  if written then
    written, err = on_disk(vim.uv.fs_rename, tmp, path)
  end
  if not written then
    on_disk(vim.uv.fs_unlink, tmp)
    return err
  end
  local dir_fd = on_disk(vim.uv.fs_open, dir, "r", 0)
  if dir_fd then
    on_disk(vim.uv.fs_fsync, dir_fd)
    on_disk(vim.uv.fs_close, dir_fd)
  end
  return nil
end

-- Turns ---------------------------------------------------------------------------------------------------------

---One call's turn on a file. `lock` is the descriptor holding the file's lock, while it is held.
---@class lookout.store.Turn
---@field path string
---@field lock integer?

---path -> the turns this Neovim takes on that file, whichever store asks.
---@type table<string, lookout.Lane>
local lanes = {}
local unfinished = 0 -- the turns asked for whose call has not been answered

---Frees the turn's lock, if it holds it.
---@param turn lookout.store.Turn
local function unlock(turn)
  if turn.lock then
    vim.uv.fs_close(turn.lock)
    turn.lock = nil
  end
end

---Runs `work` as a flow once the earlier turns on `path` are over, and answers `cb` with its Result. A defect
---in it goes to `log`, answers local_failed{op} and surfaces. The lock is free by the time `cb` hears either.
---@param log fun(line: string)
---@param op string
---@param path string
---@param work fun(turn: lookout.store.Turn): lookout.Result
---@param cb lookout.Callback<any>
local function take_turn(log, op, path, work, cb)
  lanes[path] = lanes[path] or async.lane()
  unfinished = unfinished + 1
  lanes[path](function(done)
    local turn = { path = path } ---@type lookout.store.Turn
    async.effect(op, function()
      return work(turn)
    end, function(r)
      unlock(turn)
      async.reporting(log, cb, r) -- a raise there must not keep the lane
      unfinished = unfinished - 1
      done()
    end, { log = log })
  end)
end

---Takes the exclusive lock of the turn's `.lock` file. One another descriptor holds is retried every 20 ms on
---the event loop; after 2 s, or when flock fails otherwise, the answer is local_failed{op = "lock"}.
---@param turn lookout.store.Turn
---@return lookout.Result<nil>
local function lock(turn)
  if not try_flock then
    return failed("lock", "this Neovim has no LuaJIT ffi")
  end
  local file = turn.path .. ".lock"
  local made, mkdir_err = mkdir_p(vim.fs.dirname(file))
  if not made then
    return failed("lock", mkdir_err)
  end
  local fd, open_err = vim.uv.fs_open(file, "a", FILE_MODE)
  if not fd then
    return failed("lock", open_err)
  end
  turn.lock = fd -- closed by unlock whether or not the lock is taken
  local deadline = vim.uv.hrtime() + LOCK_WAIT_MS * 1e6
  return async.await(function(cb)
    local function attempt()
      local got, why = try_flock(fd)
      if got == "locked" then
        return cb(result.ok(nil))
      elseif got == "busy" and vim.uv.hrtime() < deadline then
        vim.defer_fn(attempt, LOCK_RETRY_MS)
        return
      end
      cb(failed("lock", why and ("%s: %s"):format(file, why) or ("%s is held by another session"):format(file)))
    end
    attempt()
  end)
end

---Replaces the file at `path` with `value` as JSON (replace_file), the last thing the turn does under its
---lock: that is free again before the flow is back on the main loop, whatever holds the main loop up.
---@param turn lookout.store.Turn
---@param op string
---@param path string
---@param value table
---@return lookout.Result<nil>
local function write_json(turn, op, path, value)
  local why = replace_file(path, vim.json.encode(value))
  unlock(turn)
  if vim.in_fast_event() then
    async.await(vim.schedule)
  end
  return why and failed(op, why) or result.ok(nil)
end

---Runs the event loop until every call made so far is answered, and the calls those answers made: on
---VimLeavePre, so an edit made just before Neovim quits is stored.
---@param ms integer  the longest to wait
---@return boolean finished  false: `ms` passed, or the user pressed Ctrl-C
function M.finish(ms)
  return wait(ms, function()
    return unfinished == 0
  end) == "done"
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
  ---review file -> whether its unread drafts and notes were announced; nil once a read found none
  ---@type table<string, true>
  local unread_said = {}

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

  ---The review file read: its Loaded and, when a write to it is allowed, what that write leaves out, else
  ---the refusal every write to it answers, built where the reason is decided.
  ---@alias lookout.store.Read
  ---| { loaded: { kind: "writable", doc: lookout.ReviewDoc }, dropped: lookout.Dropped[] }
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
      return result.ok({ loaded = { kind = "writable", doc = review_doc.empty(key) }, dropped = {} })
    end
    local decoded_ok, decoded = decode(bytes.value)
    if not decoded_ok then
      return unparseable(key, path, "not JSON: " .. tostring(decoded))
    end
    local parsed = store_parse.parse_review_doc(decoded)
    if not parsed.ok then
      return unparseable(key, path, parsed.error.detail)
    end
    local file = parsed.value --[[@as lookout.ParsedDoc]]
    if not vim.deep_equal(file.doc.key, key) then
      return unparseable(key, path, "it holds the review " .. repo.key_string(file.doc.key))
    end
    report_dropped(path, file.dropped)
    if file.kind == "newer" then
      return result.ok({
        loaded = { kind = "readonly", doc = file.doc, reason = "newer_schema" },
        refusal = ("%s was written by a newer lookout (schema %d); it is read-only here"):format(path, file.schema),
      })
    end
    return result.ok({ loaded = { kind = "writable", doc = file.doc }, dropped = file.dropped })
  end

  ---Announces, once until a read finds none, the drafts and notes a read of the writable review file at
  ---`path` dropped. `erased`: the write that followed the read left them out.
  ---@param path string
  ---@param dropped lookout.Dropped[]
  ---@param erased boolean
  local function announce_unread(path, dropped, erased)
    local line = store_parse.describe_unread(path, dropped, erased)
    if line and not unread_said[path] then
      opts.on_lost({ line })
    end
    unread_said[path] = line and true or nil
  end

  ---The review file's document and what its read dropped when it may be written, else local_failed{op}
  ---with its refusal.
  ---@return lookout.Result  Result<{ doc: lookout.ReviewDoc, dropped: lookout.Dropped[] }>
  local function writable_doc(op, key, path)
    local read = read_doc(key, path)
    if not read.ok then
      return read
    elseif read.value.loaded.kind == "readonly" then
      return failed(op, read.value.refusal)
    end
    return result.ok({ doc = read.value.loaded.doc, dropped = read.value.dropped })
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
    local saved, dropped = store_parse.parse_saved(true, {}) -- no file holds no revs
    if bytes.value ~= nil then
      saved, dropped = store_parse.parse_saved(decode(bytes.value))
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
  ---@param turn lookout.store.Turn
  ---@param ks string
  ---@param next lookout.SavedRevs
  ---@param lost lookout.LostEntry[]
  ---@return lookout.Result  Result<nil>
  local function remember(turn, ks, next, lost)
    saved_by_key[ks] = next
    if #lost > 0 then
      opts.on_lost(vim.tbl_map(store_merge.describe_lost, lost))
    end
    if vim.deep_equal(on_disk_by_key[ks], next) then
      return result.ok(nil)
    end
    local written = write_json(turn, "store.saved_revs", saved_path(ks), next)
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
    take_turn(opts.log, op, path, function(turn)
      local locked = lock(turn)
      if not locked.ok then
        return locked
      end
      local fresh = writable_doc(op, key, path)
      if not fresh.ok then
        return fresh
      end
      local doc, answer = edit(fresh.value.doc)
      local written = doc and write_json(turn, op, path, doc)
      announce_unread(path, fresh.value.dropped, written ~= nil and written.ok)
      if written and not written.ok then
        return written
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
    take_turn(opts.log, "store.load", path, function(turn)
      local read = read_doc(key, path)
      if not read.ok then
        return read
      end
      announce_unparseable(ks, read.value)
      if read.value.dropped then
        announce_unread(path, read.value.dropped, false)
      end
      local saved = saved_of(ks)
      if not saved.ok then
        return saved
      end
      local adopted = store_merge.adopt(saved.value, read.value.loaded.doc)
      local kept = remember(turn, ks, adopted.saved, adopted.lost)
      if not kept.ok then
        return kept
      end
      return result.ok({ loaded = read.value.loaded, lost = adopted.lost })
    end, cb)
  end

  function port.save(key, base, mine, cb)
    local ks, path = review_path(key)
    take_turn(opts.log, "store.save", path, function(turn)
      local locked = lock(turn)
      if not locked.ok then
        return locked
      end
      local theirs = writable_doc("store.save", key, path)
      if not theirs.ok then
        return theirs
      end
      local saved = saved_of(ks)
      if not saved.ok then
        return saved
      end
      local adopted = store_merge.adopt(saved.value, theirs.value.doc)
      local merged = store_merge.merge(base, mine, theirs.value.doc, opts.now())
      local written = write_json(turn, "store.save", path, merged.doc)
      announce_unread(path, theirs.value.dropped, written.ok)
      local revs = written.ok and store_merge.overlay(adopted.saved, merged.saved) or adopted.saved
      local kept = remember(turn, ks, revs, adopted.lost)
      if not written.ok then
        return written
      elseif not kept.ok then
        return kept
      end
      return result.ok({ doc = merged.doc, conflicts = merged.conflicts, lost = adopted.lost })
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
    local cache = parsed.value --[[@as { entries: table<lookout.Sha, lookout.PrRef[]>, dropped: lookout.Dropped[] }]]
    report_dropped(cache_path, cache.dropped)
    return result.ok(cache.entries)
  end

  function port.commit_prs_get(sha, cb)
    local entries = cache_entries("commit_prs.get")
    if not entries.ok then
      return cb(entries)
    end
    cb(result.ok(entries.value[sha]))
  end

  function port.commit_prs_put(sha, prs, cb)
    take_turn(opts.log, "commit_prs.put", cache_path, function(turn)
      local locked = lock(turn)
      if not locked.ok then
        return locked
      end
      local entries = cache_entries("commit_prs.put")
      if not entries.ok then
        return entries
      end
      local stored = entries.value[sha]
      local joined = history_core.join_prs(stored or {}, prs)
      if vim.deep_equal(stored, joined) then
        return result.ok(nil)
      end
      local union = vim.tbl_extend("force", {}, entries.value, { [sha] = joined })
      return write_json(turn, "commit_prs.put", cache_path, { schema = 1, entries = union })
    end, cb)
  end

  return port
end

return M
