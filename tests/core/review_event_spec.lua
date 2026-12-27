-- core/review_event: GitHub's review events, the leaf vocabulary core/submit offers from and
-- core/store_parse checks a stored record against.

local review_event = require("lookout.core.review_event")

describe("review_event.list", function()
  it("is GitHub's three review events, in the order the submit view offers them", function()
    eq({ "COMMENT", "APPROVE", "REQUEST_CHANGES" }, review_event.list())
  end)

  it("answers a fresh list on every call, so editing one widens nothing", function()
    local edited = review_event.list()
    edited[1], edited[4] = "DISMISS", "MERGE"
    truthy(edited ~= review_event.list(), "the same table twice")
    eq({ "COMMENT", "APPROVE", "REQUEST_CHANGES" }, review_event.list())
    eq(false, review_event.is_event("DISMISS"))
    eq(false, review_event.is_event("MERGE"))
  end)
end)

describe("review_event.is_event", function()
  it("accepts exactly the listed events", function()
    for _, event in ipairs(review_event.list()) do
      eq(true, review_event.is_event(event), event)
    end
    for _, other in ipairs({ "comment", "Approve", "APPROVED", "CHANGES_REQUESTED", "DISMISSED", "", " COMMENT" }) do
      eq(false, review_event.is_event(other), other)
    end
  end)

  it("refuses a value that is no string", function()
    for _, v in ipairs({ 1, true, { "COMMENT" } }) do
      eq(false, review_event.is_event(v), vim.inspect(v))
    end
    eq(false, review_event.is_event(nil))
  end)
end)
