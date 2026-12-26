-- core/content: a buffer's lines as the content of its file, the empty file included. Pure.
--   of_buffer   { "" } is the empty file, unless the file is known to hold one blank line
--   text        what git hashes for the file's blob

local content = require("lookout.core.content")
local gen = require("support.gen")

describe("content.of_buffer", function()
  it("an empty buffer, always one empty line, is the empty file", function()
    eq({}, content.of_buffer({ "" }))
    eq({}, content.of_buffer({ "" }, {}))
    eq({}, content.of_buffer({ "" }, { "one", "two" }), "every line deleted")
  end)

  it("a file known to hold one blank line, unedited, keeps it", function()
    eq({ "" }, content.of_buffer({ "" }, { "" }))
  end)

  it("any other buffer is its lines", function()
    eq({ "one", "" }, content.of_buffer({ "one", "" }))
    eq({ "", "" }, content.of_buffer({ "", "" }, {}))
  end)

  it("a file's own content read back from its unedited buffer is that content, and content stays content", function()
    property(function(rand)
      return gen.random_lines(rand, { max = 4 })
    end, function(file)
      local buffer = #file == 0 and { "" } or file
      local got = content.of_buffer(buffer, file)
      eq(file, got)
      eq(got, content.of_buffer(got, file))
    end)
  end)
end)

describe("content.text", function()
  it("ends every line, and is empty for the empty file", function()
    eq("", content.text({}))
    eq("\n", content.text({ "" }))
    eq("one\ntwo\n", content.text({ "one", "two" }))
  end)
end)
