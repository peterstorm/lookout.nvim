-- core/number: what a whole number is, for the readers of values from outside lookout.

local number = require("lookout.core.number")

describe("number.is_integer", function()
  it("holds a finite whole number, and nothing else", function()
    for _, yes in ipairs({ 0, -3, 1100, 2 ^ 53 }) do
      eq(true, number.is_integer(yes), tostring(yes))
    end
    for _, no in ipairs({ 1.5, math.huge, -math.huge, 0 / 0, "1", vim.NIL }) do
      eq(false, number.is_integer(no), tostring(no))
    end
    eq(false, number.is_integer(nil))
  end)
end)
