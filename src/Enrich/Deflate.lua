-- WowLogsEnrich.Deflate: compress-only raw DEFLATE (RFC 1951), written for this addon (not derived from
-- LibDeflate or any other library). No zlib header, no dictionary. Lua 5.1 only: no bit operators.
--
-- Strategy: input under 32 bytes is a stored block; otherwise one fixed-Huffman block (BTYPE 01) with
-- greedy LZ77 over a 3-byte hash chain (window 32 KiB, match 3..258, chain depth 24). If the compressed
-- form is not smaller than a stored block the stored block is used. Deterministic: same input, same bytes.
-- The Go decoder (compress/flate) accepts all of it; tests/enrich checks the round trip.

WowLogsEnrich = WowLogsEnrich or {}
WowLogsEnrich.Deflate = WowLogsEnrich.Deflate or {}
local D = WowLogsEnrich.Deflate

local floor, byte, char, concat = math.floor, string.byte, string.char, table.concat

local WINDOW = 32768
local MAX_MATCH = 258
local MAX_CHAIN = 24
local STORED_BELOW = 32

local LEN_BASE = { 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 }
local LEN_EXTRA = { 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 }
local DIST_BASE = { 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577 }
local DIST_EXTRA = { 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13 }

local POW2 = {}
for i = 0, 24 do POW2[i] = 2 ^ i end

-- Lazily built: bit-reversed fixed Huffman codes and the length -> symbol map.
local litCode, litLen, lenSym

local function reverse(code, nbits)
    local r = 0
    for _ = 1, nbits do
        r = r * 2 + code % 2
        code = floor(code / 2)
    end
    return r
end

local function build()
    litCode, litLen, lenSym = {}, {}, {}
    for s = 0, 287 do
        local code, n
        if s <= 143 then code, n = 48 + s, 8
        elseif s <= 255 then code, n = 400 + (s - 144), 9
        elseif s <= 279 then code, n = s - 256, 7
        else code, n = 192 + (s - 280), 8 end
        litCode[s] = reverse(code, n)
        litLen[s] = n
    end
    for i = 1, 29 do
        local top = LEN_BASE[i] + 2 ^ LEN_EXTRA[i] - 1
        if i == 29 then top = 258 end
        if i == 28 then top = 257 end -- 227 + 31 would overlap symbol 285 (length 258)
        for l = LEN_BASE[i], top do lenSym[l] = i end
    end
end

-- Bit writer state (module locals, reset per call; the engine is single threaded).
local out, nout, bitbuf, bitcnt

local function put(value, nbits)
    bitbuf = bitbuf + value * POW2[bitcnt]
    bitcnt = bitcnt + nbits
    while bitcnt >= 8 do
        nout = nout + 1
        out[nout] = bitbuf % 256
        bitbuf = floor(bitbuf / 256)
        bitcnt = bitcnt - 8
    end
end

local function flush()
    if bitcnt > 0 then
        nout = nout + 1
        out[nout] = bitbuf % 256
        bitbuf, bitcnt = 0, 0
    end
end

local function bytesToString(t, n)
    local parts, np = {}, 0
    local i = 1
    while i <= n do
        local j = i + 199
        if j > n then j = n end
        np = np + 1
        parts[np] = char(unpack(t, i, j))
        i = j + 1
    end
    return concat(parts)
end

local function stored(s)
    local n = #s
    local parts = {}
    local pos, np = 1, 0
    repeat
        local len = n - pos + 1
        if len > 65535 then len = 65535 end
        local final = (pos + len > n) and 1 or 0
        local nlen = 65535 - len
        np = np + 1
        parts[np] = char(final, len % 256, floor(len / 256), nlen % 256, floor(nlen / 256)) .. string.sub(s, pos, pos + len - 1)
        pos = pos + len
    until pos > n
    return concat(parts)
end

local function fixed(s)
    local n = #s
    out, nout, bitbuf, bitcnt = {}, 0, 0, 0
    put(1, 1) -- BFINAL
    put(1, 2) -- BTYPE 01: fixed Huffman (value 1, LSB first)
    local head, prev = {}, {}
    local b1, b2, b3
    local function insert(p)
        if p + 2 <= n then
            local key = byte(s, p) * 65536 + byte(s, p + 1) * 256 + byte(s, p + 2)
            prev[p] = head[key]
            head[key] = p
        end
    end
    local i = 1
    while i <= n do
        local bestLen, bestDist = 0, 0
        if i + 2 <= n then
            b1, b2, b3 = byte(s, i, i + 2)
            local cand = head[b1 * 65536 + b2 * 256 + b3]
            local chain = 0
            local maxLen = n - i + 1
            if maxLen > MAX_MATCH then maxLen = MAX_MATCH end
            while cand and chain < MAX_CHAIN do
                local dist = i - cand
                if dist > WINDOW then break end
                local l = 3
                while l < maxLen and byte(s, cand + l) == byte(s, i + l) do l = l + 1 end
                if l > bestLen then
                    bestLen, bestDist = l, dist
                    if l == maxLen then break end
                end
                cand = prev[cand]
                chain = chain + 1
            end
        end
        if bestLen >= 3 then
            local ls = lenSym[bestLen]
            local sym = 256 + ls
            put(litCode[sym], litLen[sym])
            if LEN_EXTRA[ls] > 0 then put(bestLen - LEN_BASE[ls], LEN_EXTRA[ls]) end
            local ds = 1
            while ds < 30 and DIST_BASE[ds + 1] and DIST_BASE[ds + 1] <= bestDist do ds = ds + 1 end
            put(reverse(ds - 1, 5), 5)
            if DIST_EXTRA[ds] > 0 then put(bestDist - DIST_BASE[ds], DIST_EXTRA[ds]) end
            for k = i, i + bestLen - 1 do insert(k) end
            i = i + bestLen
        else
            local c = byte(s, i)
            put(litCode[c], litLen[c])
            insert(i)
            i = i + 1
        end
    end
    put(litCode[256], litLen[256]) -- end of block
    flush()
    local res = bytesToString(out, nout)
    out = nil
    return res
end

-- D.compress(str) -> raw deflate bytes
function D.compress(s)
    local n = #s
    if n < STORED_BELOW then return stored(s) end
    if not litCode then build() end
    local res = fixed(s)
    if #res >= n + 5 and n <= 65535 then return stored(s) end
    return res
end
