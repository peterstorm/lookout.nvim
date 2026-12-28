-- core/review_loaded: what a review tab has read of its target. Pure: each step answers a new value.

local review_loaded = require("lookout.core.review_loaded")
local results = require("support.results")
local sha = results.sha

local FULL = { kind = "worktree", base = sha(1), root = "/repo" }
local OF_COMMIT = { span = { kind = "commits", base = sha(2), head = sha(3) }, diffs = { ["a.lua"] = { path = "a.lua", hunks = {} } } }

local function whole()
  return {
    span = FULL,
    files = { { path = "a.lua", status = "M", additions = 1, deletions = 1, blob = sha(10) }, { path = "b.lua", status = "A", additions = 2, deletions = 0 } },
    diffs = { ["a.lua"] = { path = "a.lua", old = true }, ["b.lua"] = { path = "b.lua" } },
    contents = { ["a.lua"] = { "was" }, ["b.lua"] = { "b" } },
    commits = { { sha = sha(3) } },
  }
end

local EDIT = {
  path = "a.lua",
  diff = { path = "a.lua", new = true },
  content = { "now" },
  entry = { additions = 5, deletions = 0, blob = sha(11) },
}

local function read_target()
  return review_loaded.placed(review_loaded.placing(whole()))
end

describe("review_loaded", function()
  it("a target just read is in its full view; it is whole once its drafts and notes are placed", function()
    local placing = review_loaded.placing(whole())
    eq({ "placing", true }, { placing.kind, placing.view == placing.whole })
    local read = review_loaded.placed(placing)
    eq({ "read", true, true }, { read.kind, read.whole == placing.whole, read.view == read.whole })
  end)

  it("a view has its own diffs over the same target, and widening gives the target's back", function()
    local full = read_target()
    local narrowed = review_loaded.in_view(full, OF_COMMIT)
    eq({ true, true }, { narrowed.view == OF_COMMIT, narrowed.whole == full.whole })
    eq(full, review_loaded.in_view(narrowed, nil))
  end)

  it("only files that were read are placed on or viewed", function()
    for _, l in ipairs({ review_loaded.READING, review_loaded.UNREADABLE, read_target() }) do
      eq(false, (pcall(review_loaded.placed, l)), l.kind)
    end
    for _, l in ipairs({ review_loaded.READING, review_loaded.UNREADABLE, review_loaded.placing(whole()) }) do
      eq(false, (pcall(review_loaded.in_view, l, OF_COMMIT)), l.kind)
    end
    eq({ nil, nil }, { review_loaded.UNREADABLE.whole, review_loaded.UNREADABLE.view })
  end)

  it("an edit changes its file's counts, blob, diff and content, no other file, and not what it was given", function()
    local before = read_target()
    local after = review_loaded.edited(before, EDIT)
    local expected = whole()
    expected.files[1] = { path = "a.lua", status = "M", additions = 5, deletions = 0, blob = sha(11) }
    expected.diffs["a.lua"], expected.contents["a.lua"] = EDIT.diff, EDIT.content
    eq({ kind = "read", whole = expected, view = expected }, after)
    eq(true, after.view == after.whole, "the full view shows the edit")
    eq(whole(), before.whole)
    eq("placing", review_loaded.edited(review_loaded.placing(whole()), EDIT).kind, "an edit places nothing")
  end)

  it("an edit under a narrowed view leaves the commit's own diffs, and is there once it is widened", function()
    local after = review_loaded.edited(review_loaded.in_view(read_target(), OF_COMMIT), EDIT)
    eq(OF_COMMIT, after.view)
    eq(EDIT.diff, review_loaded.in_view(after, nil).view.diffs["a.lua"])
  end)
end)
