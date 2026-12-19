-- Offline tests of src/Enrich (codec) on fengari (Lua 5.3). Run with tests/enrich/run.js.
-- The Go contract test (enrich/wlog_lua_test.go, TestWLOGLuaEncoderBodies) is the real proof that the
-- Go decoder accepts the output; the inflate below is an independent check that runs without Go.

dofile("tests/enrich/load.lua")
local E = WowLogsEnrich

local failures, checks = 0, 0
local function check(ok, label)
    checks = checks + 1
    if not ok then
        failures = failures + 1
        print("FAIL: " .. label)
    end
end
local function eq(a, b, label)
    check(a == b, label .. " (got " .. tostring(a) .. ", want " .. tostring(b) .. ")")
end

-- Deterministic pseudo random numbers (not math.random: 5.1 and 5.3 differ).
local seed = 12345
local function rnd(n)
    seed = (seed * 1103515245 + 12345) % 2147483648
    return math.floor(seed / 65536) % n
end
local function rndBytes(n, max)
    local t = {}
    for i = 1, n do t[i] = string.char(rnd(max or 256)) end
    return table.concat(t)
end

------------------------------------------------------------------ CRC-32
eq(E.Crc32.hex(E.Crc32.crc32("123456789")), "cbf43926", "crc32 check value")
eq(E.Crc32.hex(E.Crc32.crc32("")), "00000000", "crc32 empty")
eq(E.Crc32.hex(E.Crc32.crc32("a")), "e8b7be43", "crc32 a")
eq(E.Crc32.hex(E.Crc32.crc32("abc")), "352441c2", "crc32 abc")
eq(E.Crc32.hex(E.Crc32.crc32("The quick brown fox jumps over the lazy dog")), "414fa339", "crc32 fox")
eq(E.Crc32.hex(E.Crc32.crc32(string.rep("\255", 32))), "ff6cab0b", "crc32 32x ff")
eq(E.Crc32.hex(0), "00000000", "hex zero")
eq(E.Crc32.hex(4294967295), "ffffffff", "hex max")
eq(E.Crc32.hex(255), "000000ff", "hex pad")

------------------------------------------------------------------ base64url
local b64 = E.Base64Url
eq(b64.encode(""), "", "b64 empty")
eq(b64.encode("f"), "Zg", "b64 f")
eq(b64.encode("fo"), "Zm8", "b64 fo")
eq(b64.encode("foo"), "Zm9v", "b64 foo")
eq(b64.encode("foob"), "Zm9vYg", "b64 foob")
eq(b64.encode("fooba"), "Zm9vYmE", "b64 fooba")
eq(b64.encode("foobar"), "Zm9vYmFy", "b64 foobar")
eq(b64.encode("\251\239\190"), "----", "b64 uses - for 62")
eq(b64.encode("\255\255\255"), "____", "b64 uses _ for 63")
eq(b64.encode("\251\255"), "-_8", "b64 two bytes")

local ALPHA = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
local function b64decode(s)
    local out, acc, bits = {}, 0, 0
    for i = 1, #s do
        local v = string.find(ALPHA, string.sub(s, i, i), 1, true)
        if not v then error("bad b64 char " .. string.sub(s, i, i)) end
        acc = acc * 64 + (v - 1)
        bits = bits + 6
        if bits >= 8 then
            bits = bits - 8
            local d = 2 ^ bits
            out[#out + 1] = string.char(math.floor(acc / d) % 256)
            acc = acc % d
        end
    end
    return table.concat(out)
end

local all = {}
for i = 0, 255 do all[#all + 1] = string.char(i) end
local allBytes = table.concat(all)
local enc = b64.encode(allBytes)
eq(b64decode(enc), allBytes, "b64 round trip all 256 bytes")
check(not string.find(enc, "[^A-Za-z0-9%-_]"), "b64 alphabet only")
check(not string.find(enc, "]", 1, true), "b64 never contains ]")
for n = 0, 40 do
    local s = rndBytes(n)
    eq(b64decode(b64.encode(s)), s, "b64 round trip random len " .. n)
end

------------------------------------------------------------------ pure-Lua inflate (stored + fixed Huffman)
local LEN_BASE = { 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 }
local LEN_EXTRA = { 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 }
local DIST_BASE = { 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577 }
local DIST_EXTRA = { 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13 }

local function inflate(data)
    local pos, bitbuf, bitcnt = 1, 0, 0
    local function bit()
        if bitcnt == 0 then
            local b = string.byte(data, pos)
            if not b then error("inflate: out of input") end
            pos = pos + 1
            bitbuf, bitcnt = b, 8
        end
        local v = bitbuf % 2
        bitbuf = math.floor(bitbuf / 2)
        bitcnt = bitcnt - 1
        return v
    end
    local function bits(n) -- LSB first
        local v, m = 0, 1
        for _ = 1, n do v = v + bit() * m; m = m * 2 end
        return v
    end
    local out = {}
    local function sym()
        local code = 0
        for _ = 1, 7 do code = code * 2 + bit() end
        if code <= 23 then return 256 + code end
        code = code * 2 + bit()
        if code >= 48 and code <= 191 then return code - 48 end
        if code >= 192 and code <= 199 then return 280 + (code - 192) end
        code = code * 2 + bit()
        if code >= 400 and code <= 511 then return 144 + (code - 400) end
        error("inflate: bad fixed code")
    end
    repeat
        local final = bit()
        local btype = bits(2)
        if btype == 0 then
            bitcnt = 0
            local len = string.byte(data, pos) + string.byte(data, pos + 1) * 256
            local nlen = string.byte(data, pos + 2) + string.byte(data, pos + 3) * 256
            if len + nlen ~= 65535 then error("inflate: stored LEN/NLEN mismatch") end
            pos = pos + 4
            for i = 0, len - 1 do out[#out + 1] = string.sub(data, pos + i, pos + i) end
            pos = pos + len
        elseif btype == 1 then
            while true do
                local s = sym()
                if s < 256 then
                    out[#out + 1] = string.char(s)
                elseif s == 256 then
                    break
                else
                    local li = s - 256
                    if li > 29 then error("inflate: bad length symbol") end
                    local len = LEN_BASE[li] + bits(LEN_EXTRA[li])
                    local dc = 0
                    for _ = 1, 5 do dc = dc * 2 + bit() end
                    if dc > 29 then error("inflate: bad distance symbol") end
                    local dist = DIST_BASE[dc + 1] + bits(DIST_EXTRA[dc + 1])
                    if dist > #out then error("inflate: distance too far back") end
                    local start = #out - dist
                    for k = 1, len do out[#out + 1] = out[start + k] end
                end
            end
        else
            error("inflate: unsupported block type " .. btype)
        end
    until final == 1
    if pos <= #data and bitcnt == 0 then error("inflate: trailing bytes") end
    return table.concat(out)
end

------------------------------------------------------------------ deflate
local D = E.Deflate
local function roundTrip(s, label)
    local c = D.compress(s)
    local ok, back = pcall(inflate, c)
    check(ok and back == s, "deflate round trip: " .. label .. (ok and "" or " (" .. tostring(back) .. ")"))
    return c
end

eq(D.compress(""), "\1\0\0\255\255", "deflate empty is an empty final stored block")
roundTrip("", "empty")
roundTrip("a", "one byte")
roundTrip("hello world", "short")
eq(string.byte(D.compress("short text"), 1), 1, "input under 32 bytes is a stored block")
roundTrip(string.rep("a", 31), "31 bytes")
roundTrip(string.rep("a", 32), "32 identical bytes")
roundTrip(string.rep("a", 1000), "long run (matches overlap, over 258)")
roundTrip(string.rep("abcdefgh", 400), "repeated block")
roundTrip(string.rep("0123456789", 50) .. "tail", "repeat plus tail")
roundTrip(rndBytes(2000), "random bytes")
roundTrip(rndBytes(40), "random 40 bytes")
roundTrip(rndBytes(3000, 4), "low-entropy bytes")
roundTrip(allBytes .. allBytes, "all byte values twice")
roundTrip(string.rep("x", 70000), "70000 bytes, over the stored block limit")
do
    local parts = {}
    for i = 1, 600 do parts[i] = '{"g":"Creature-0-1-2-3-' .. (30000 + rnd(900)) .. '-0000' .. rnd(99999) .. '","hp":' .. rnd(1000000) .. '}' end
    local text = table.concat(parts, ",")
    local c = roundTrip(text, "json-like text")
    check(#c < #text, "json-like text shrinks")
end
do
    -- far matches: the window is 32 KiB, so a repeat 40000 bytes back must not be referenced
    local head = rndBytes(300)
    local s = head .. rndBytes(40000, 200) .. head
    roundTrip(s, "repeat beyond the 32 KiB window")
end
do
    local s = string.rep("The quick brown fox. ", 60)
    eq(D.compress(s), D.compress(s), "deflate deterministic")
    check(#D.compress(s) < #s / 4, "repeated text compresses well")
end
do
    -- never larger than the stored form
    for _, n in ipairs({ 32, 33, 100, 500 }) do
        local s = rndBytes(n)
        check(#D.compress(s) <= n + 5, "random " .. n .. " bytes cost at most a stored block")
    end
end

------------------------------------------------------------------ json
local J = E.Json
eq(J.encode({ b = 1, a = 2, wallMs = 5, t = "C", v = 1 }), '{"v":1,"t":"C","wallMs":5,"a":2,"b":1}', "json key order")
eq(J.encode({ 1, 2, 3 }), "[1,2,3]", "json array")
eq(J.encode({}), "[]", "json empty table")
eq(J.encode({ a = true, b = false }), '{"a":true,"b":false}', "json booleans")
eq(J.encode({ a = { b = { 1, { c = "x" } } } }), '{"a":{"b":[1,{"c":"x"}]}}', "json nesting")
eq(J.encode("q\"b\\n\n\t\1"), '"q\\"b\\\\n\\n\\t\\u0001"', "json escapes")
eq(J.encode("\195\169"), '"\\u00e9"', "json 2-byte utf8")
eq(J.encode("\226\130\172"), '"\\u20ac"', "json 3-byte utf8")
eq(J.encode("\240\159\152\128"), '"\\ud83d\\ude00"', "json 4-byte utf8 as surrogate pair")
eq(J.encode("a\255b"), '"a?b"', "json invalid byte")
eq(J.encode("\195"), '"?"', "json truncated sequence")
eq(J.encode("\192\128"), '"??"', "json overlong sequence")
eq(J.encode("\237\160\128"), '"???"', "json utf8-encoded surrogate")
eq(J.encode("\127"), '"\\u007f"', "json DEL")
do
    local s = J.encode({ "\195\169" })
    check(not string.find(s, "[\128-\255]"), "json output is ASCII")
end
-- numbers: always integer digits, never exponent form or a trailing .0
eq(J.encode(1765700000000), "1765700000000", "json wallMs")
eq(J.encode(1765700000000 / 1), "1765700000000", "json float-typed integer")
eq(J.encode(1e15), "1000000000000000", "json 1e15")
eq(J.encode(2 ^ 40), "1099511627776", "json 2^40")
eq(J.encode(0), "0", "json zero")
eq(J.encode(-0.0), "0", "json negative zero")
eq(J.encode(-5), "-5", "json negative")
eq(J.encode(3.0), "3", "json 3.0")
eq(J.encode(1.5), "1.5", "json fraction")
eq(J.encode(8 / 2), "4", "json division result")
check(not pcall(J.encode, 0 / 0), "json rejects NaN")
check(not pcall(J.encode, 1 / 0), "json rejects inf")
check(not pcall(J.encode, { f = print }), "json rejects functions")
check(not pcall(J.encode, { [1] = 1, x = 2 }), "json rejects mixed tables")
-- caps
eq(J.encode({ name = string.rep("a", 80) }, { name = 64 }), '{"name":"' .. string.rep("a", 64) .. '"}', "json caps cut a named string")
eq(J.encode({ other = string.rep("a", 80) }, { name = 64 }), '{"other":"' .. string.rep("a", 80) .. '"}', "json caps ignore other keys")
eq(J.truncate("ab\195\169cd", 3), "ab", "truncate does not split a utf8 sequence")
eq(J.truncate("ab\195\169cd", 4), "ab\195\169", "truncate keeps a whole sequence")
eq(J.truncate("abc", 3), "abc", "truncate exact")
eq(J.truncate("\226\130\172\226\130\172", 4), "\226\130\172", "truncate 3-byte sequences")

------------------------------------------------------------------ wall clock
local W = E.WallClock
eq(W.fromFields({ year = 1970, month = 1, day = 1, hour = 0, min = 0, sec = 0 }), 0, "wall epoch")
eq(W.fromFields({ year = 2025, month = 12, day = 14, hour = 8, min = 13, sec = 20 }), 1765700000000, "wall fixture value")
eq(W.fromFields({ year = 2000, month = 3, day = 1, hour = 0, min = 0, sec = 0 }), 951868800000, "wall 2000-03-01")
eq(W.fromFields({ year = 2024, month = 2, day = 29, hour = 23, min = 59, sec = 59 }), 1709251199000, "wall leap day")
eq(W.fromFields({ year = 2024, month = 3, day = 1, hour = 0, min = 0, sec = 0 }), 1709251200000, "wall day after leap day")
eq(W.fromFields({ year = 1969, month = 12, day = 31, hour = 23, min = 59, sec = 59 }), -1000, "wall before epoch")
eq(W.fromFields({ year = 2100, month = 3, day = 1, hour = 0, min = 0, sec = 0 }), 4107542400000, "wall 2100 not a leap year")
eq(W.ms(function(f) return { year = 2025, month = 12, day = 14, hour = 8, min = 13, sec = 20 } end), 1765700000000, "wall ms with injected date")
do
    local asked
    W.ms(function(f) asked = f; return { year = 1970, month = 1, day = 1, hour = 0, min = 0, sec = 1 } end)
    eq(asked, "*t", "wall asks for the *t table")
    local real = W.ms()
    check(type(real) == "number" and real > 1700000000000 and real % 1000 == 0, "wall ms default is whole seconds")
end

------------------------------------------------------------------ codec
local Codec = E.Codec
local HEADER = "^%[%[WLOG_E1_([0-9A-Za-z%-]+)_([0-9a-z]+)_(%d)/(%d)_(%x%x%x%x%x%x%x%x)%]%](.*)$"

local function parseChunk(c)
    local sid, mid, seq, total, crc, body = string.match(c, HEADER)
    if not sid then return nil end
    return { sid = sid, mid = mid, seq = tonumber(seq), total = tonumber(total), crc = crc, body = body }
end

-- Reassembles chunks the way the Go decoder does, then returns the JSON text or nil, reason.
local function decodeMessage(chunks)
    local parts, crc, total, sid, mid
    parts = {}
    for _, c in ipairs(chunks) do
        local p = parseChunk(c)
        if not p then return nil, "header" end
        if crc and (p.crc ~= crc or p.total ~= total or p.sid ~= sid or p.mid ~= mid) then return nil, "inconsistent headers" end
        crc, total, sid, mid = p.crc, p.total, p.sid, p.mid
        parts[p.seq] = p.body
    end
    if #parts ~= total then return nil, "missing chunks" end
    local comp = b64decode(table.concat(parts))
    if E.Crc32.hex(E.Crc32.crc32(comp)) ~= crc then return nil, "crc" end
    return inflate(comp)
end

do
    local rec = { v = 1, t = "C", wallMs = 1765700000000, obs = "0x0600000000000A01", inst = "Test Raid" }
    local chunks, err = Codec.build("sess-1", "c1", rec)
    check(chunks ~= nil, "build ok: " .. tostring(err))
    eq(#chunks, 1, "small record is one chunk")
    local p = parseChunk(chunks[1])
    check(p ~= nil, "header parses")
    eq(p.sid, "sess-1", "header sid")
    eq(p.mid, "c1", "header mid")
    eq(p.seq, 1, "header seq")
    eq(p.total, 1, "header total")
    eq(decodeMessage(chunks), J.encode(rec, Codec.CAPS), "message decodes back to the encoded JSON")
    check(string.sub(chunks[1], 1, 10) == "[[WLOG_E1_", "marker")
    local a, b = Codec.build("sess-1", "c1", rec), Codec.build("sess-1", "c1", rec)
    eq(table.concat(a, "\n"), table.concat(b, "\n"), "build is deterministic")
end

do
    local ok1 = Codec.build("a", "b", { v = 1 })
    check(ok1 ~= nil, "shortest ids")
    local long = Codec.build(string.rep("S", 24), "zzzzzzzz", { v = 1 })
    check(long ~= nil, "longest ids")
    check(Codec.build(string.rep("S", 25), "m", { v = 1 }) == nil, "sid over 24 rejected")
    check(Codec.build("s", "123456789", { v = 1 }) == nil, "mid over 8 rejected")
    check(Codec.build("", "m", { v = 1 }) == nil, "empty sid rejected")
    check(Codec.build("s", "", { v = 1 }) == nil, "empty mid rejected")
    check(Codec.build("s_x", "m", { v = 1 }) == nil, "underscore in sid rejected")
    check(Codec.build("s", "M", { v = 1 }) == nil, "upper case mid rejected")
    check(Codec.build("s]", "m", { v = 1 }) == nil, "bracket in sid rejected")
    check(Codec.build("s", "m", "text") == nil, "non-table record rejected")
    check(Codec.build(nil, "m", { v = 1 }) == nil, "nil sid rejected")
    local c, err = Codec.build("s", "m", { f = print })
    check(c == nil and string.find(err, "json", 1, true), "unencodable record reports json error")
    local big = {}
    for i = 1, 20000 do big[i] = string.char(48 + rnd(75)) end
    local c2, err2 = Codec.build("s", "m", { v = 1, junk = table.concat(big) })
    check(c2 == nil and err2 == "too large", "message over 8 chunks returns nil, too large")
end

-- caps applied by key
do
    local rec = { v = 1, t = "E", wallMs = 5, name = string.rep("n", 100), g = string.rep("g", 60), sig = { { n = string.rep("s", 40) } } }
    local chunks = Codec.build("s", "m", rec)
    local js = decodeMessage(chunks)
    check(string.find(js, '"name":"' .. string.rep("n", 64) .. '"', 1, true) ~= nil, "name cut to 64")
    check(string.find(js, '"g":"' .. string.rep("g", 40) .. '"', 1, true) ~= nil, "guid cut to 40")
    check(string.find(js, '"n":"' .. string.rep("s", 24) .. '"', 1, true) ~= nil, "signal name cut to 24")
end

-- property test: 200 random records
do
    local names = { "ENGAGE_UNIT", "DEFEAT_YELL", "TURNED_FRIENDLY", "LOOT_CACHE", "ALL_DEAD", "OUT_OF_COMBAT", "DBM_KILL", "DBM_WIPE" }
    local function hexg() return string.format("0xF1%02X%06X%08X", 30 + rnd(10), rnd(16777216), rnd(2147483648)) end
    local function word(n)
        local t = {}
        for i = 1, rnd(n) + 1 do t[i] = string.char(97 + rnd(26)) end
        return table.concat(t)
    end
    local function randomRecord(i)
        local kind = rnd(3)
        local wall = 1765700000000 + rnd(100000000) * 1000
        if kind == 0 then
            return { v = 1, t = "C", wallMs = wall, obs = hexg(), inst = word(90), itype = "raid", zone = word(30),
                diffIdx = rnd(5), diffName = word(20), maxPl = 10 + rnd(2) * 15, plDiff = rnd(4), dyn = rnd(2) == 1 }
        elseif kind == 1 then
            local u = {}
            for k = 1, 1 + rnd(8) do u[k] = { g = hexg(), hp = rnd(5000000), max = 5000000 + rnd(5000000) } end
            return { v = 1, t = "H", wallMs = wall, obs = hexg(), u = u }
        end
        local sig = {}
        for k = 1, rnd(17) do sig[k] = { n = names[rnd(8) + 1], ms = wall - rnd(100000), g = hexg(), npc = rnd(40000) } end
        return { v = 1, t = "E", wallMs = wall, obs = hexg(), startMs = wall - 60000, g = hexg(), npc = rnd(40000),
            name = word(100), hpPm = rnd(1001), hm = rnd(2) == 1, ps = i, sig = sig }
    end
    local multi, built = 0, 0
    local worst = 0
    for i = 1, 200 do
        local sid = (i % 2 == 0) and "ab12cd34-1k2j3h" or "Q"
        local mid = ({ "1", "zz", "a0b1c2d3" })[i % 3 + 1]
        local rec = randomRecord(i)
        local chunks, err = Codec.build(sid, mid, rec)
        if not chunks then
            check(err == "too large", "record " .. i .. " failed for the wrong reason: " .. tostring(err))
        else
            built = built + 1
            check(#chunks <= 8, "record " .. i .. " has at most 8 chunks")
            if #chunks > 1 then multi = multi + 1 end
            local crc
            for n, c in ipairs(chunks) do
                check(#c <= 950, "record " .. i .. " chunk " .. n .. " is " .. #c .. " bytes")
                local p = parseChunk(c)
                check(p ~= nil, "record " .. i .. " chunk " .. n .. " header")
                if p then
                    eq(p.seq, n, "record " .. i .. " seq")
                    eq(p.total, #chunks, "record " .. i .. " total")
                    eq(p.sid, sid, "record " .. i .. " sid")
                    eq(p.mid, mid, "record " .. i .. " mid")
                    crc = crc or p.crc
                    eq(p.crc, crc, "record " .. i .. " crc identical in every chunk")
                    check(not string.find(p.body, "[^A-Za-z0-9%-_]"), "record " .. i .. " body is base64url")
                    check(#p.body >= 1, "record " .. i .. " body not empty")
                    if n < #chunks then eq(#c, 950, "record " .. i .. " non-final chunks are full") end
                end
            end
            local js, why = decodeMessage(chunks)
            eq(js, J.encode(rec, Codec.CAPS), "record " .. i .. " reassembles to its JSON (" .. tostring(why) .. ")")
        end
    end
    check(built >= 190, "property test built " .. built .. " of 200")
    print(string.format("property test: %d built, %d multi-chunk", built, multi))
end

-- D (boss drops): item string cut to 120 bytes, container name to 64, recipient name to 24 (the shared key n), other keys untouched
do
    local rec = { v = 1, t = "D", wallMs = 1765700000000, obs = "0x0600000000000A01", k = "W", src = string.rep("a", 100),
        d = { { i = 50274, s = "item:" .. string.rep("1", 200), q = 1, n = string.rep("b", 60), g = "0x0600000000000C01", o = -1500 } } }
    local js = J.encode(rec, Codec.CAPS)
    check(js:find('"src":"' .. string.rep("a", 64) .. '"', 1, true) ~= nil, "src cut to 64")
    check(js:find('"s":"item:' .. string.rep("1", 115) .. '"', 1, true) ~= nil, "item string cut to 120")
    check(js:find('"n":"' .. string.rep("b", 24) .. '"', 1, true) ~= nil, "recipient name cut to 24")
    check(js:find('"o":-1500', 1, true) ~= nil and js:find('"i":50274', 1, true) ~= nil and js:find('"k":"W"', 1, true) ~= nil, "numbers and kind untouched")
    local chunks = Codec.build("sess-1", "d1", rec)
    check(chunks ~= nil and #chunks == 1, "a D message is one chunk")
    eq(decodeMessage(chunks), js, "D message decodes back to the encoded JSON")
end

-- a typical encounter message: timing (fengari, not the game client; relative only)
do
    local sigs = {}
    for k = 1, 6 do sigs[k] = { n = "ENGAGE_UNIT", ms = 1765700000000 + k * 1000, g = "0xF130008063000101", npc = 32867 } end
    local rec = { v = 1, t = "E", wallMs = 1765700090000, obs = "0x0600000000000A01", startMs = 1765700000000,
        g = "0xF130008063000101", npc = 32867, name = "Test Boss", hpPm = 31, hm = false, ps = 12, sig = sigs }
    local js = J.encode(rec, Codec.CAPS)
    local N = 200
    local t0 = os.clock()
    for _ = 1, N do Codec.build("sess-1", "e1", rec) end
    local per = (os.clock() - t0) / N * 1000
    local t1 = os.clock()
    for _ = 1, N do D.compress(js) end
    local perDeflate = (os.clock() - t1) / N * 1000
    print(string.format("timing (fengari, NOT in game): json %d bytes -> build %.3f ms per message, deflate alone %.3f ms", #js, per, perDeflate))
end

print(string.format("enrich codec spec: %d checks, %d failure(s)", checks, failures))
if failures > 0 then os.exit(1) end
