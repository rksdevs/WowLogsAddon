-- WowLogsEnrich.Json: deterministic JSON encoder for enrichment records (wire format E1 body).
-- Lua 5.1 only: no goto, no // , no bit operators. Pure functions; nothing runs at load.
--
-- Key order: v, t, wallMs first, then the remaining keys sorted ascending, so the same record always
-- gives the same bytes. A table whose keys are exactly 1..n is an array (an empty table is []).
-- Strings are ASCII-escaped (non-ASCII UTF-8 becomes \uXXXX; invalid bytes become "?").
-- Integers use "%.0f" and never "%d" or tostring: "%d" wraps past 2^31 on the 32-bit client's long, and
-- tostring may print 1e+15 (and "3.0" on Lua 5.3, the test VM).

WowLogsEnrich = WowLogsEnrich or {}
WowLogsEnrich.Json = WowLogsEnrich.Json or {}
local J = WowLogsEnrich.Json

local floor, format, byte, sub, concat = math.floor, string.format, string.byte, string.sub, table.concat

local FIRST = { v = 1, t = 2, wallMs = 3 }

local ESC = { [34] = '\\"', [92] = "\\\\", [8] = "\\b", [12] = "\\f", [10] = "\\n", [13] = "\\r", [9] = "\\t" }

local HEX = "0123456789abcdef"
local function u4(n)
    local a, b, c, d = floor(n / 4096) % 16, floor(n / 256) % 16, floor(n / 16) % 16, n % 16
    return "\\u" .. sub(HEX, a + 1, a + 1) .. sub(HEX, b + 1, b + 1) .. sub(HEX, c + 1, c + 1) .. sub(HEX, d + 1, d + 1)
end

-- Cuts s to at most max bytes without splitting a UTF-8 sequence.
function J.truncate(s, max)
    if #s <= max then return s end
    local cut = max
    -- back up over continuation bytes (10xxxxxx) so the cut lands on a lead byte
    while cut > 0 do
        local b = byte(s, cut + 1)
        if b and b >= 128 and b < 192 then cut = cut - 1 else break end
    end
    return sub(s, 1, cut)
end

local function encodeString(s)
    local out, n = { '"' }, 1
    local i, len = 1, #s
    while i <= len do
        local b = byte(s, i)
        local piece
        if b < 128 then
            piece = ESC[b]
            if not piece then
                if b < 32 or b == 127 then piece = u4(b) else piece = sub(s, i, i) end
            end
            i = i + 1
        else
            local need, cp
            if b >= 194 and b <= 223 then need, cp = 1, b - 192
            elseif b >= 224 and b <= 239 then need, cp = 2, b - 224
            elseif b >= 240 and b <= 244 then need, cp = 3, b - 240 end
            if need then
                for k = 1, need do
                    local c = byte(s, i + k)
                    if c and c >= 128 and c < 192 then cp = cp * 64 + (c - 128) else need = nil break end
                end
            end
            if need and ((need == 2 and cp < 2048) or (need == 3 and (cp < 65536 or cp > 1114111))) then need = nil end
            if need and cp >= 55296 and cp <= 57343 then need = nil end
            if not need then
                piece = "?"
                i = i + 1
            else
                if cp >= 65536 then
                    local c2 = cp - 65536
                    piece = u4(55296 + floor(c2 / 1024)) .. u4(56320 + c2 % 1024)
                else
                    piece = u4(cp)
                end
                i = i + 1 + need
            end
        end
        n = n + 1
        out[n] = piece
    end
    out[n + 1] = '"'
    return concat(out)
end
J.encodeString = encodeString

local function encodeNumber(n)
    if n ~= n or n == 1 / 0 or n == -1 / 0 then error("wlog json: non-finite number") end
    if n == floor(n) then
        if n == 0 then return "0" end
        return format("%.0f", n)
    end
    return format("%.14g", n)
end

local function isArray(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    for i = 1, n do
        if t[i] == nil then return false, n end
    end
    return true, n
end

local function keyLess(a, b)
    local fa, fb = FIRST[a], FIRST[b]
    if fa and fb then return fa < fb end
    if fa then return true end
    if fb then return false end
    return a < b
end

local encodeValue

local function encodeTable(t, caps, depth)
    if depth > 8 then error("wlog json: nesting too deep") end
    local arr, n = isArray(t)
    local out = {}
    if arr then
        for i = 1, n do out[i] = encodeValue(t[i], caps, depth + 1, nil) end
        return "[" .. concat(out, ",") .. "]"
    end
    local keys = {}
    for k in pairs(t) do
        if type(k) ~= "string" then error("wlog json: non-string key") end
        if t[k] ~= nil then keys[#keys + 1] = k end
    end
    table.sort(keys, keyLess)
    for i = 1, #keys do
        local k = keys[i]
        out[i] = encodeString(k) .. ":" .. encodeValue(t[k], caps, depth + 1, k)
    end
    return "{" .. concat(out, ",") .. "}"
end

encodeValue = function(v, caps, depth, key)
    local tv = type(v)
    if tv == "string" then
        local max = caps and key and caps[key]
        if max then v = J.truncate(v, max) end
        return encodeString(v)
    elseif tv == "number" then
        return encodeNumber(v)
    elseif tv == "boolean" then
        return v and "true" or "false"
    elseif tv == "table" then
        return encodeTable(v, caps, depth)
    end
    error("wlog json: cannot encode " .. tv)
end

-- J.encode(value [, caps]) -> string. caps = { key = maxBytes }: a string stored under that object key
-- is cut to maxBytes (the decoder's caps; see Codec.CAPS). Errors on functions, non-finite numbers and
-- non-string keys; Codec.build wraps this in pcall.
function J.encode(value, caps)
    return encodeValue(value, caps, 0, nil)
end
