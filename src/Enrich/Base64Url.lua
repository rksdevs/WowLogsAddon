-- WowLogsEnrich.Base64Url: RFC 4648 URL-safe base64 (alphabet A-Za-z0-9-_), no padding, no bit operators.
-- Lua 5.1 only. The alphabet has no "]", so a body can never form the "]]" that ends a chunk header.

WowLogsEnrich = WowLogsEnrich or {}
WowLogsEnrich.Base64Url = WowLogsEnrich.Base64Url or {}
local B = WowLogsEnrich.Base64Url

local floor, byte, sub, concat = math.floor, string.byte, string.sub, table.concat

local ALPHA = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
local CH = {}
for i = 0, 63 do CH[i] = sub(ALPHA, i + 1, i + 1) end

-- B.encode(str) -> string
function B.encode(s)
    local out, n = {}, 0
    local len = #s
    local i = 1
    while i + 2 <= len do
        local v = byte(s, i) * 65536 + byte(s, i + 1) * 256 + byte(s, i + 2)
        n = n + 1
        out[n] = CH[floor(v / 262144)] .. CH[floor(v / 4096) % 64] .. CH[floor(v / 64) % 64] .. CH[v % 64]
        i = i + 3
    end
    local rest = len - i + 1
    if rest == 1 then
        local v = byte(s, i) * 65536
        n = n + 1
        out[n] = CH[floor(v / 262144)] .. CH[floor(v / 4096) % 64]
    elseif rest == 2 then
        local v = byte(s, i) * 65536 + byte(s, i + 1) * 256
        n = n + 1
        out[n] = CH[floor(v / 262144)] .. CH[floor(v / 4096) % 64] .. CH[floor(v / 64) % 64]
    end
    return concat(out)
end
