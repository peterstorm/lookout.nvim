-- core/time: GitHub's DateTime ↔ epoch seconds ↔ the UTC text lookout shows. Pure: the calendar is
-- computed, never read from a clock or a time zone (INV-1). The properties use two oracles: os.date's UTC
-- form for format_utc, which the spec may call and the core may not, and former_epoch (shell/gh.lua's
-- former timestamp reader) for parse_utc_lenient.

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

-- The former reader of a mutation's timestamps, shell/gh.lua's `epoch`, kept as the oracle for
-- time.parse_utc_lenient (AD-2: production has one copy; gh_mutation_spec's former classifiers carry
-- their own). Verbatim but for its name.
local DAYS_IN_MONTH = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
local function former_epoch(v)
  local y, mo, d, h, mi, s = (type(v) == "string" and v or ""):match("^(%d%d%d%d)-(%d%d)-(%d%d)T(%d%d):(%d%d):(%d%d)%.?%d*Z$")
  if not y then
    return nil
  end
  y, mo, d, h, mi, s = tonumber(y), tonumber(mo), tonumber(d), tonumber(h), tonumber(mi), tonumber(s)
  local leap = (y % 4 == 0 and y % 100 ~= 0) or y % 400 == 0
  if mo < 1 or mo > 12 or d < 1 or d > DAYS_IN_MONTH[mo] + ((mo == 2 and leap) and 1 or 0) or h > 23 or mi > 59 or s > 60 then
    return nil
  end
  local yy = mo <= 2 and y - 1 or y
  local era = math.floor(yy / 400)
  local yoe = yy - era * 400
  local doy = math.floor((153 * ((mo + 9) % 12) + 2) / 5) + d - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  return (era * 146097 + doe - 719468) * 86400 + h * 3600 + mi * 60 + s
end

---What follows the seconds: GitHub's spellings, the two parse_utc refuses and both parse_utc_lenient and the
---former epoch read (`.Z`, `123Z`), and malformed ends.
local TAILS = { "Z", ".5Z", ".123456Z", ".Z", "123Z", "", "+02:00", ".5", "z", "Z ", ".x1Z" }

describe("time.parse_utc_lenient", function()
  it("reads what parse_utc reads", function()
    eq(1796916000, time.parse_utc_lenient("2026-12-10T15:20:00Z"))
    eq(1796916000, time.parse_utc_lenient("2026-12-10T15:20:00.999Z"))
    eq(time.parse_utc("2016-12-31T23:59:60Z"), time.parse_utc_lenient("2016-12-31T23:59:60Z"))
  end)

  it("also reads a fraction spelt with no digits or with no point, which parse_utc refuses", function()
    for _, s in ipairs({ "2026-12-10T15:20:00.Z", "2026-12-10T15:20:00123Z" }) do
      eq(1796916000, time.parse_utc_lenient(s), s)
      eq(nil, time.parse_utc(s), s)
    end
  end)

  it("answers nil for anything else", function()
    for _, bad in ipairs({ "2026-12-10T15:20:00", "2026-13-01T00:00:00Z", "2023-02-29T00:00:00Z", "2026-12-10T24:00:00Z", " 2026-12-10T15:20:00Z", "", 1796916000, vim.NIL, {} }) do
      eq(nil, time.parse_utc_lenient(bad), vim.inspect(bad))
    end
  end)

  it("property: equals shell/gh's former epoch on generated strings, and parse_utc wherever parse_utc reads one", function()
    property(function(rand)
      if rand(1, 20) == 1 then
        return ({ 42, true, vim.NIL, {} })[rand(1, 4)]
      end
      return ("%s%04d-%02d-%02dT%02d:%02d:%02d%s"):format(
        rand(1, 20) == 1 and " " or "",
        rand(0, 9999),
        rand(0, 13),
        rand(0, 32),
        rand(0, 25),
        rand(0, 61),
        rand(0, 62),
        TAILS[rand(1, #TAILS)]
      )
    end, function(v)
      local read = time.parse_utc_lenient(v)
      eq(former_epoch(v), read)
      local strict = time.parse_utc(v)
      if strict ~= nil then
        eq(strict, read)
      end
    end)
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

describe("time.ago", function()
  it("counts whole minutes, hours and days, and says just now under a minute or ahead of the clock", function()
    local now = 1796916000
    for _, case in ipairs({
      { -30, "just now" }, { 0, "just now" }, { 59, "just now" },
      { 60, "1m ago" }, { 3599, "59m ago" },
      { 3600, "1h ago" }, { 86399, "23h ago" },
      { 86400, "1d ago" }, { 3 * 86400 + 5, "3d ago" },
    }) do
      eq(case[2], time.ago(now, now - case[1]), ("%d s"):format(case[1]))
    end
  end)
end)
