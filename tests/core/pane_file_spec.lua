-- core/pane_file: what the pane shows of a file, and the next change in it.

local inline = require("lookout.core.inline")
local pane_file = require("lookout.core.pane_file")

local FROM = { sha = ("a"):rep(40), path = "src/was.lua" }
local HEAD = ("b"):rep(40)
local BASE_LINES, LINES = { "one", "two" }, { "one", "TWO" }

describe("pane_file.of", function()
  local both = { path = "src/a.lua", base = FROM.sha, base_path = FROM.path, lines = LINES, base_lines = BASE_LINES, render = inline.render(BASE_LINES, LINES) }

  it("is the real file under a root", function()
    eq(vim.tbl_extend("error", both, { kind = "worktree", abs = "/r/src/a.lua" }), pane_file.of("src/a.lua", "/r", HEAD, FROM, BASE_LINES, LINES, false))
  end)

  it("is the object at its commit without one, saying whether the head lacks it", function()
    for _, deleted in ipairs({ true, false }) do
      eq(vim.tbl_extend("error", both, { kind = "object", sha = HEAD, deleted = deleted }), pane_file.of("src/a.lua", nil, HEAD, FROM, BASE_LINES, LINES, deleted))
    end
  end)
end)

describe("pane_file.rerendered", function()
  it("is the file built with its new head, over the base it was shown against", function()
    local now = { "zero", "one", "TWO" }
    local shown = pane_file.of("src/a.lua", "/r", HEAD, FROM, BASE_LINES, LINES, false)
    eq(pane_file.of("src/a.lua", "/r", HEAD, FROM, BASE_LINES, now, false), pane_file.rerendered(shown, now))
  end)
end)

describe("pane_file.next_stop", function()
  it("answers none for a file without a change", function()
    eq(nil, pane_file.next_stop({}, 3))
  end)

  it("property: pressed again and again it visits every change once, in order, then the first again", function()
    property(function(rand)
      local stops, line = {}, 0
      for i = 1, rand(1, 8) do
        line = line + rand(1, 9)
        stops[i] = { line = line, version = line }
      end
      return { stops = stops, from = rand(1, line + 5) }
    end, function(c)
      local first = pane_file.next_stop(c.stops, c.from)
      local seen, at = {}, first
      repeat
        truthy(not seen[at.line], "a change visited twice before the walk is round")
        seen[at.line] = true
        at = pane_file.next_stop(c.stops, at.line)
      until at == first
      eq(#c.stops, vim.tbl_count(seen))
      truthy(first.line > c.from or first == c.stops[1], "it moves on, or wraps to the first")
    end)
  end)
end)
