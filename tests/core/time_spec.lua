-- core/time: GitHub's DateTime ↔ epoch seconds ↔ the UTC text lookout shows. Pure: the calendar is
-- computed, never read from a clock or a time zone (INV-1). The oracle in the properties is os.date's
-- UTC form, which the spec may call and the core may not.

local time = require("lookout.core.time")

---The DateTime GitHub would send for the instant `format_utc` shows as `shown`.
---@param shown string  `YYYY-MM-DD HH:MM:SS UTC`
---@return string
local function datetime(shown)
  return (shown:gsub(" UTC$", "Z"):gsub(" ", "T"))
end

local LAST = 253402300799 -- 9999-12-31 23:59:59 UTC, the last instant a four-digit year holds

describe("time.parse_utc", function()
  it("reads GitHub's DateTime as epoch seconds", function()
    eq(0, time.parse_utc("1970-01-01T00:00:00Z"))
    eq(1796916000, time.parse_utc("2026-12-10T15:20:00Z"))
    eq(951782400, time.parse_utc("2000-02-29T00:00:00Z"))
    eq(LAST, time.parse_utc("9999-12-31T23:59:59Z"))
    eq(-1, time.parse_utc("1969-12-31T23:59:59Z"))
  end)

  it("drops fractional seconds", function()
    eq(1796916000, time.parse_utc("2026-12-10T15:20:00.999Z"))
    eq(1796916000, time.parse_utc("2026-12-10T15:20:00.1Z"))
  end)

  it("reads a leap second as the next minute's first", function()
    eq(time.parse_utc("2016-12-31T23:59:59Z") + 1, time.parse_utc("2016-12-31T23:59:60Z"))
  end)

  it("answers nil for anything that is not a UTC DateTime", function()
    for _, bad in ipairs({
      "2026-12-10 15:20:00Z", -- no T
      "2026-12-10T15:20:00", -- no zone
      "2026-12-10T15:20:00+02:00", -- an offset
      "2026-12-10T15:20Z",
      "2026-13-01T00:00:00Z",
      "2026-00-01T00:00:00Z",
      "2026-04-31T00:00:00Z",
      "2023-02-29T00:00:00Z", -- not a leap year
      "1900-02-29T00:00:00Z", -- a century that is not one
      "2026-12-00T00:00:00Z",
      "2026-12-10T24:00:00Z",
      "2026-12-10T23:60:00Z",
      "2026-12-10T23:59:61Z",
      "2026-12-10T15:20:00.Z",
      " 2026-12-10T15:20:00Z",
      "",
    }) do
      eq(nil, time.parse_utc(bad), bad)
    end
    for _, bad in ipairs({ 1796916000, true, vim.NIL, {} }) do
      eq(nil, time.parse_utc(bad), vim.inspect(bad))
    end
  end)
end)

describe("time.format_utc", function()
  it("shows epoch seconds as YYYY-MM-DD HH:MM:SS UTC", function()
    eq("1970-01-01 00:00:00 UTC", time.format_utc(0))
    eq("2026-12-10 15:20:00 UTC", time.format_utc(1796916000))
    eq("2000-02-29 00:00:00 UTC", time.format_utc(951782400))
    eq("1969-12-31 23:59:59 UTC", time.format_utc(-1))
    eq("9999-12-31 23:59:59 UTC", time.format_utc(LAST))
  end)

  it("property: agrees with os.date's UTC calendar on any instant from 1970 to 9999", function()
    property(function(rand)
      return rand(0, LAST)
    end, function(epoch)
      eq(os.date("!%Y-%m-%d %H:%M:%S UTC", epoch), time.format_utc(epoch))
    end)
  end)
end)

describe("time: the round trip", function()
  it("property: parse_utc reads back the instant format_utc shows, from year 0 to 9999", function()
    property(function(rand)
      return rand(-62167219200, LAST) -- 0000-01-01 00:00:00 UTC onwards
    end, function(epoch)
      eq(epoch, time.parse_utc(datetime(time.format_utc(epoch))))
    end)
  end)

  it("property: format_utc shows the very fields a valid DateTime names", function()
    property(function(rand)
      local y, mo = rand(0, 9999), rand(1, 12)
      local leap = (y % 4 == 0 and y % 100 ~= 0) or y % 400 == 0
      local days = ({ 31, leap and 29 or 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 })[mo]
      return ("%04d-%02d-%02d %02d:%02d:%02d UTC"):format(y, mo, rand(1, days), rand(0, 23), rand(0, 59), rand(0, 59))
    end, function(shown)
      eq(shown, time.format_utc(assert(time.parse_utc(datetime(shown)), shown)))
    end)
  end)
end)
