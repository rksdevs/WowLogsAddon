-- WowLogsEnrich.Crc32: CRC-32 IEEE (polynomial 0xEDB88320), table driven, no bit operators.
-- Lua 5.1 only. Tables are built on first use (a 16x16 nibble xor table and the 256-entry crc table).

WowLogsEnrich = WowLogsEnrich or {}
WowLogsEnrich.Crc32 = WowLogsEnrich.Crc32 or {}
local C = WowLogsEnrich.Crc32

local floor, byte = math.floor, string.byte

local POLY = 3988292384 -- 0xEDB88320
local ALL = 4294967295  -- 0xFFFFFFFF

local nib, tbl

-- Bitwise xor of two integers in 0..2^32-1 through the nibble table.
local function xor32(a, b)
    local r, mult = 0.0, 1.0 -- floats on purpose: the Lua 5.3 test VM has 32-bit integers that would wrap
    for _ = 1, 8 do
        r = r + nib[(a % 16) * 16 + (b % 16)] * mult
        a = floor(a / 16)
        b = floor(b / 16)
        mult = mult * 16
    end
    return r
end

local function build()
    nib = {}
    for a = 0, 15 do
        for b = 0, 15 do
            local r, bit, x, y = 0, 1, a, b
            for _ = 1, 4 do
                if (x % 2) ~= (y % 2) then r = r + bit end
                x = floor(x / 2)
                y = floor(y / 2)
                bit = bit * 2
            end
            nib[a * 16 + b] = r
        end
    end
    tbl = {}
    for i = 0, 255 do
        local c = i
        for _ = 1, 8 do
            if c % 2 == 1 then c = xor32(floor(c / 2), POLY) else c = floor(c / 2) end
        end
        tbl[i] = c
    end
end

-- C.crc32(str) -> integer 0..2^32-1
function C.crc32(s)
    if not tbl then build() end
    local crc = ALL
    for i = 1, #s do
        local idx = xor32(crc % 256, byte(s, i)) -- both < 256, so only the low byte matters
        crc = xor32(floor(crc / 256), tbl[idx])
    end
    return ALL - crc -- xor with 0xFFFFFFFF
end

-- C.hex(n) -> 8 lowercase hex digits (manual: "%x" is unreliable above 2^31 on the 32-bit client).
function C.hex(n)
    local digits = "0123456789abcdef"
    local out = {}
    for i = 8, 1, -1 do
        local d = n % 16
        out[i] = string.sub(digits, d + 1, d + 1)
        n = floor(n / 16)
    end
    return table.concat(out)
end
