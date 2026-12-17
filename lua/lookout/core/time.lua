-- core/time: the one home of lookout's calendar arithmetic. Pure: it reads no clock and no time zone
-- (INV-1); every instant is integer epoch seconds in UTC.
--
--   parse_utc   GitHub's DateTime (`YYYY-MM-DDTHH:MM:SSZ`, fractional seconds dropped) → epoch seconds,
--               nil for anything else (gh_parse's timestamps)
--   format_utc  epoch seconds → `YYYY-MM-DD HH:MM:SS UTC` (result.describe's reset and retry times)
--
-- The two are inverse over years 0000-9999: parse_utc reads back the instant format_utc shows (with
-- its ` ` and ` UTC` written as `T` and `Z`). Both follow Howard Hinnant's `days_from_civil` and
-- `civil_from_days`, over the proleptic Gregorian calendar with years counted from March 1.

local M = {}

local DAYS_IN_MONTH = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
local DAY = 86400
local EPOCH_DAYS = 719468 -- days from 0000-03-01 to 1970-01-01
local ERA_DAYS = 146097 -- days in 400 years

---@param y integer
---@return boolean
local function is_leap(y)
  return (y % 4 == 0 and y % 100 ~= 0) or y % 400 == 0
end

---Days from 1970-01-01 to the civil date y-mo-d (Hinnant's `days_from_civil`).
---@param y integer
---@param mo integer  1..12
---@param d integer   1..31
---@return integer
local function days_from_civil(y, mo, d)
  local yy = mo <= 2 and y - 1 or y
  local era = math.floor(yy / 400)
  local yoe = yy - era * 400 -- [0, 399]
  local doy = math.floor((153 * ((mo + 9) % 12) + 2) / 5) + d - 1 -- [0, 365], from March 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy -- [0, 146096]
  return era * ERA_DAYS + doe - EPOCH_DAYS
end

---The civil date `days` after 1970-01-01 (Hinnant's `civil_from_days`).
---@param days integer
---@return integer year, integer month, integer day
local function civil_from_days(days)
  local z = days + EPOCH_DAYS
  local era = math.floor(z / ERA_DAYS)
  local doe = z - era * ERA_DAYS -- [0, 146096]
  local yoe = math.floor((doe - math.floor(doe / 1460) + math.floor(doe / 36524) - math.floor(doe / 146096)) / 365)
  local doy = doe - (365 * yoe + math.floor(yoe / 4) - math.floor(yoe / 100)) -- [0, 365], from March 1
  local mp = math.floor((5 * doy + 2) / 153) -- [0, 11], March = 0
  local day = doy - math.floor((153 * mp + 2) / 5) + 1
  local month = mp < 10 and mp + 3 or mp - 9
  return yoe + era * 400 + (month <= 2 and 1 or 0), month, day
end

local STAMP = "^(%d%d%d%d)-(%d%d)-(%d%d)T(%d%d):(%d%d):(%d%d)"

---GitHub's DateTime as epoch seconds; nil for anything that is not a valid UTC DateTime. A leap second
---(`:60`) reads as the next minute's first second.
---@param v any
---@return integer?
function M.parse_utc(v)
  if type(v) ~= "string" then
    return nil
  end
  local y, mo, d, h, mi, s = v:match(STAMP .. "Z$")
  if not y then
    y, mo, d, h, mi, s = v:match(STAMP .. "%.%d+Z$")
  end
  if not y then
    return nil
  end
  y, mo, d, h, mi, s = tonumber(y), tonumber(mo), tonumber(d), tonumber(h), tonumber(mi), tonumber(s)
  if mo < 1 or mo > 12 or d < 1 or d > DAYS_IN_MONTH[mo] + ((mo == 2 and is_leap(y)) and 1 or 0) then
    return nil
  elseif h > 23 or mi > 59 or s > 60 then
    return nil
  end
  return days_from_civil(y, mo, d) * DAY + h * 3600 + mi * 60 + s
end

---Epoch seconds as `YYYY-MM-DD HH:MM:SS UTC`.
---@param epoch integer
---@return string
function M.format_utc(epoch)
  local days = math.floor(epoch / DAY)
  local secs = epoch - days * DAY
  local year, month, day = civil_from_days(days)
  return ("%04d-%02d-%02d %02d:%02d:%02d UTC"):format(
    year,
    month,
    day,
    math.floor(secs / 3600),
    math.floor(secs % 3600 / 60),
    secs % 60
  )
end

return M
