-- core/op_words: what an error's line calls each operation.

local op_words = require("lookout.core.op_words")
local result = require("lookout.core.result")

describe("core/op_words", function()
  it("every operation's words start '<words> failed', plainly: no name of lookout's, one clean line", function()
    for op, words in pairs(op_words.WORDS) do
      truthy(words:find("^%l[%w '%(%)%-]+[%w%)]$"), ("%s: %q"):format(op, words))
      eq(("lookout: %s failed: why"):format(words), result.describe({ kind = "local_failed", op = op, detail = "why" }))
    end
  end)

  it("an argument refused for a git command is a failure of what that command was for", function()
    eq(op_words.of("show"), op_words.of("gitcmd.show"))
    eq("building the git command", op_words.of("gitcmd"))
  end)

  it("knows no words for an operation lookout does not have", function()
    eq(nil, op_words.of("an_op_without_words"))
    eq(nil, op_words.of(""))
  end)
end)
