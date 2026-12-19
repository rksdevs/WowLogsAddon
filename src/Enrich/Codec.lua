-- WowLogsEnrich.Codec: wire format E1 encoder (matches server/go-log-executables/enrich/wlog.go).
--
--   record table -> JSON -> raw deflate -> CRC-32 of the compressed bytes -> base64url -> chunks
--   chunk = "[[WLOG_E1_<sid>_<mid>_<seq>/<total>_<crc8hex>]]" .. body slice
--
-- Generic over any record table (C, H, E and later record types need no change here). Each chunk is at
-- most 950 bytes including its header; a message is at most 8 chunks; the crc is the same 8 lowercase
-- hex digits in every header. Lua 5.1 only: no goto, no // , no bit operators. Nothing runs at load.

WowLogsEnrich = WowLogsEnrich or {}
WowLogsEnrich.Codec = WowLogsEnrich.Codec or {}
local C = WowLogsEnrich.Codec

C.MAX_CHUNK = 950
C.MAX_CHUNKS = 8
C.MAX_SID = 24
C.MAX_MID = 8

-- The decoder's caps (wlog.go maxWLOGName / maxWLOGGUID / maxWLOGSigLen), applied by object key so the
-- same table works for every record type: name-like text 64 bytes, GUIDs 40, signal names and L player names 24.
-- Strings inside arrays carry no key and are cut by the producing module (G guild and rank names, 48 bytes).
C.CAPS = {
    name = 64, inst = 64, itype = 64, zone = 64, diffName = 64,
    g = 40, obs = 40,
    n = 24,
    -- L: class and race tokens (decoder maxLoadoutClass 16); P: map file name (64)
    cl = 16, rc = 16, m = 64,
    -- D: item string (decoder maxLootItemString 120), container name of a loot window (maxLootSrc 64). The recipient
    -- name of a D chat item is key n (24 here, tighter than the decoder's 48; player names are at most 12 letters).
    s = 120, src = 64,
}

local floor, format, sub, find = math.floor, string.format, string.sub, string.find

local function int2s(n)
    return format("%.0f", n)
end

local function validId(s, pattern, max)
    return type(s) == "string" and #s >= 1 and #s <= max and find(s, pattern) ~= nil
end

-- compressBody(record, caps) -> compressedBytes, json   (or nil, err)
local function compressBody(record, caps)
    local E = WowLogsEnrich
    local ok, js = pcall(E.Json.encode, record, caps)
    if not ok then return nil, "json: " .. tostring(js) end
    local ok2, comp = pcall(E.Deflate.compress, js)
    if not ok2 then return nil, "deflate: " .. tostring(comp) end
    return comp, js
end

-- C.build(sessionId, messageId, record [, caps]) -> { chunk1, ..., chunkN }, or nil, reason.
-- sessionId [0-9A-Za-z-]{1,24}, messageId [0-9a-z]{1,8}. caps overrides C.CAPS (key -> max bytes).
-- nil, "too large" when the message would need more than 8 chunks: the caller counts a drop.
function C.build(sessionId, messageId, record, caps)
    if not validId(sessionId, "^[0-9A-Za-z%-]+$", C.MAX_SID) then return nil, "bad session id" end
    if not validId(messageId, "^[0-9a-z]+$", C.MAX_MID) then return nil, "bad message id" end
    if type(record) ~= "table" then return nil, "record must be a table" end
    local comp, err = compressBody(record, caps or C.CAPS)
    if not comp then return nil, err end
    local E = WowLogsEnrich
    local crc = E.Crc32.hex(E.Crc32.crc32(comp))
    local body = E.Base64Url.encode(comp)
    -- seq and total are single digits (total <= 8), so every header has the same length.
    local headLen = #"[[WLOG_E1_" + #sessionId + 1 + #messageId + 1 + 3 + 1 + 8 + 2
    local per = C.MAX_CHUNK - headLen
    local total = floor((#body + per - 1) / per)
    if total < 1 then total = 1 end
    if total > C.MAX_CHUNKS then return nil, "too large" end
    local prefix = "[[WLOG_E1_" .. sessionId .. "_" .. messageId .. "_"
    local suffix = "/" .. int2s(total) .. "_" .. crc .. "]]"
    local chunks = {}
    for seq = 1, total do
        local s = (seq - 1) * per + 1
        chunks[seq] = prefix .. int2s(seq) .. suffix .. sub(body, s, s + per - 1)
    end
    return chunks
end
