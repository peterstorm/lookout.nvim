-- The former reader of a mutation's timestamps, shell/gh.lua's `epoch`, kept as the oracle for time.parse_utc_lenient
-- and for gh_mutation's former classifiers (AD-2: production has one copy). Verbatim but for its name.

local DAYS_IN_MONTH = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }

---@param v any
---@return integer?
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

return former_epoch
