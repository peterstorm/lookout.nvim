-- core/review_files: the FileEntry list of a review tab, from git's changes and diffs.

local review_files = require("lookout.core.review_files")

local BLOB, HASHED = ("1"):rep(40), ("2"):rep(40)

local function hunk(old_count, new_count)
  return { old_start = 1, old_count = old_count, new_start = 1, new_count = new_count, old_lines = {}, new_lines = {} }
end

local function diff(path, hunks, over)
  return vim.tbl_extend("force", { path = path, status = "M", binary = false, hunks = hunks }, over or {})
end

local function entry(path, over)
  return vim.tbl_extend("force", { path = path, status = "M", blob = BLOB, additions = 0, deletions = 0, generated = false, threads = 0 }, over or {})
end

describe("review_files", function()
  it("counts a diff's lines on each side, none for a file without one", function()
    eq({ 5, 3 }, { review_files.counts(diff("a", { hunk(1, 4), hunk(2, 1) })) })
    eq({ 0, 0 }, { review_files.counts(nil) })
    eq({ 0, 0 }, { review_files.counts(diff("a", {}, { binary = true })) })
  end)

  it("by_path and find answer by path, nothing for one that is not listed", function()
    local a, b = diff("a", {}), diff("b", {})
    eq({ a = a, b = b }, review_files.by_path({ a, b }))
    eq(entry("b"), review_files.find({ entry("a"), entry("b") }, "b"))
    eq(nil, review_files.find({ entry("a") }, "b"))
    eq(nil, review_files.find({ entry("a") }, nil))
  end)
end)

describe("review_files.entries", function()
  local function one(change, over)
    over = over or {}
    return review_files.entries({ change }, over.diffs or {}, over.attrs or {}, over.lockfiles or {}, over.blobs or {})[1]
  end

  it("takes status and blob from the change and the counts from its diff; no thread is counted yet", function()
    eq(entry("a", { additions = 2, deletions = 1 }), one({ path = "a", status = "M", blob = BLOB }, { diffs = { a = diff("a", { hunk(1, 2) }) } }))
  end)

  it("names the old path of a rename or a copy alone", function()
    for status, old in pairs({ R = "was", C = "was", M = false, A = false, T = false }) do
      eq(old or nil, one({ path = "a", status = status, previous_path = "was", blob = BLOB }).old_path, status)
    end
  end)

  it("a deleted file has no blob; a working tree's file the one hashed of what I have", function()
    eq(nil, one({ path = "a", status = "D", blob = BLOB }, { blobs = { a = HASHED } }).blob)
    eq(HASHED, one({ path = "a", status = "M" }, { blobs = { a = HASHED } }).blob)
    eq(BLOB, one({ path = "a", status = "M", blob = BLOB }, { blobs = { a = HASHED } }).blob)
  end)

  it("is generated as check-attr says, else by the lockfile names", function()
    local change = { path = "x.lock", status = "M", blob = BLOB }
    eq(true, one(change, { lockfiles = { "x.lock" } }).generated)
    eq(false, one(change, { lockfiles = { "x.lock" }, attrs = { ["x.lock"] = false } }).generated)
    eq(true, one({ path = "a", status = "M", blob = BLOB }, { attrs = { a = true } }).generated)
  end)
end)

describe("review_files.changed_since", function()
  it("lists each file as the interdiff changed it, its blob, flag and threads still the target's", function()
    local target = entry("a", { status = "A", additions = 90, generated = true, threads = 2 })
    local since = diff("a", { hunk(1, 3) }, { status = "R", old_path = "was" })
    eq({ entry("a", { status = "R", old_path = "was", additions = 3, deletions = 1, generated = true, threads = 2 }) }, review_files.changed_since({ target, entry("b") }, { a = since }))
  end)

  it("property: it lists exactly the target's files the interdiff names, in the target's order", function()
    property(function(rand)
      local files, diffs = {}, {}
      for i = 1, rand(0, 8) do
        files[i] = entry("f" .. i)
      end
      for i = 1, 10 do -- f9 and f10 are the interdiff's alone
        if rand(1, 2) == 1 then
          diffs["f" .. i] = diff("f" .. i, { hunk(rand(0, 3), rand(0, 3)) })
        end
      end
      return { files = files, diffs = diffs }
    end, function(c)
      local got = vim.tbl_map(function(f)
        return f.path
      end, review_files.changed_since(c.files, c.diffs))
      local at = 0
      for _, f in ipairs(c.files) do
        if c.diffs[f.path] then
          at = at + 1
          eq(f.path, got[at])
        end
      end
      eq(at, #got)
    end)
  end)
end)

describe("review_files.with_threads", function()
  it("counts each file's threads, replacing the count it had, and changes no input", function()
    local files = { entry("a", { threads = 9 }), entry("b", { threads = 9 }) }
    local before = vim.deepcopy(files)
    eq({ entry("a", { threads = 2 }), entry("b") }, review_files.with_threads(files, { { path = "a" }, { path = "gone" }, { path = "a" } }))
    eq(before, files)
  end)
end)
