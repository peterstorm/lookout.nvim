-- core/pr_line: a PR in one line, for the pickers and the peek.

local pr_line = require("lookout.core.pr_line")

local NOW = 1700000000

local function pr(extra)
  return vim.tbl_extend("force", {
    number = 7,
    title = "Trim the parser",
    author = { kind = "user", login = "alice" },
    updated_at = NOW - 2 * 86400,
    files = { { path = "a.lua", additions = 3, deletions = 1 }, { path = "b.lua", additions = 0, deletions = 4 } },
  }, extra or {})
end

describe("pr_line", function()
  it("title: number, title, author and when it was last updated; a deleted author is named as one", function()
    eq("#7 Trim the parser · alice · 2d ago", pr_line.title(pr(), NOW))
    eq("#7 Trim the parser · " .. require("lookout.core.actor").name({ kind = "unknown" }) .. " · 2d ago", pr_line.title(pr({ author = { kind = "unknown" } }), NOW))
  end)

  it("entry: the title, what changed where the picker looks, and its preview", function()
    local p = pr()
    eq({ pr = p, text = pr_line.title(p, NOW) .. " · +5 −2", preview = { "x" } }, pr_line.entry(p, NOW, { additions = 5, deletions = 2 }, { "x" }))
  end)

  it("whole: every file's lines together, each file's in the preview", function()
    local p = pr()
    eq(pr_line.entry(p, NOW, { additions = 3, deletions = 5 }, { "+3 −1 a.lua", "+0 −4 b.lua" }), pr_line.whole(p, NOW))
    eq(pr_line.entry(pr({ files = {} }), NOW, { additions = 0, deletions = 0 }, {}), pr_line.whole(pr({ files = {} }), NOW))
  end)
end)
