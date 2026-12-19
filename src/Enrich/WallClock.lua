-- WowLogsEnrich.WallClock: the PC wall-clock digits read as UTC, in ms (owner decision D1; the same frame
-- as the combat log's own timestamps, so the server needs no clock learner). Whole-second resolution.
-- Deliberately NOT time()/os.time(): those apply the local timezone, the digits must stay as shown on
-- the clock. Days-from-civil arithmetic on date("*t") fields. Lua 5.1 only; nothing runs at load.

WowLogsEnrich = WowLogsEnrich or {}
WowLogsEnrich.WallClock = WowLogsEnrich.WallClock or {}
local W = WowLogsEnrich.WallClock

local floor = math.floor

-- Days since 1970-01-01 of a proleptic Gregorian date (H. Hinnant's days_from_civil).
function W.daysFromCivil(y, m, d)
    if m <= 2 then y = y - 1 end
    local era = floor(y / 400)
    local yoe = y - era * 400
    local mp = m > 2 and m - 3 or m + 9
    local doy = floor((153 * mp + 2) / 5) + d - 1
    local doe = yoe * 365 + floor(yoe / 4) - floor(yoe / 100) + doy
    return era * 146097 + doe - 719468
end

-- W.fromFields(t) -> ms for a date("*t")-style table { year, month, day, hour, min, sec }.
function W.fromFields(t)
    local days = W.daysFromCivil(t.year, t.month, t.day)
    -- 86400.0: float arithmetic on purpose (the Lua 5.3 test VM has 32-bit integers that would wrap)
    return (days * 86400.0 + t.hour * 3600 + t.min * 60 + t.sec) * 1000
end

-- W.ms([dateFn]) -> ms. dateFn defaults to the client's global date; tests inject a fake.
function W.ms(dateFn)
    dateFn = dateFn or date
    return W.fromFields(dateFn("*t"))
end
