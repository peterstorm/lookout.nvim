-- core/renames: the path a diff's base holds a file at (FR-024, FR-039). Pure, over the changes git's
-- rename and copy detection answers.

local renames = require("lookout.core.renames")

local CHANGES = {
  { path = "new.lua", status = "R", previous_path = "old.lua" },
  { path = "copy.lua", status = "C", previous_path = "kept.lua" },
  { path = "old.lua", status = "A" }, -- a new file where the renamed one was
  { path = "edited.lua", status = "M" },
  { path = "gone.lua", status = "D" },
}

describe("renames.base_path", function()
  it("answers the previous path of a renamed or copied file, and any other path as it is", function()
    for path, want in pairs({
      ["new.lua"] = "old.lua",
      ["copy.lua"] = "kept.lua",
      ["old.lua"] = "old.lua", -- not followed back through the rename
      ["edited.lua"] = "edited.lua",
      ["gone.lua"] = "gone.lua",
      ["untouched.lua"] = "untouched.lua",
    }) do
      eq(want, renames.base_path(CHANGES, path), path)
    end
    eq("a.lua", renames.base_path({}, "a.lua"))
  end)

  it("property: only the changed file's own previous path is ever answered in its place, whatever the order", function()
    local names = { "a", "b", "c", "d", "e" }
    property(function(rand)
      local changes = {}
      for i, path in ipairs(names) do
        local status = ({ "M", "A", "D", "R", "C" })[rand(1, 5)]
        local moved = status == "R" or status == "C"
        table.insert(changes, rand(1, i), { path = path, status = status, previous_path = moved and names[rand(1, #names)] or nil })
      end
      return changes
    end, function(changes)
      for _, c in ipairs(changes) do
        eq(c.previous_path or c.path, renames.base_path(changes, c.path))
      end
      eq("elsewhere", renames.base_path(changes, "elsewhere"))
    end)
  end)
end)
