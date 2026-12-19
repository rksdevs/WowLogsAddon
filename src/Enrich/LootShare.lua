-- WowLogsEnrich.LootShare: shares what a boss dropped between group members who run this addon, so one person who
-- opens the corpse is enough. CAPTURE ONLY, like Loot.lua: the result is a record D k="W" with via="S" (Loot.pushWindow);
-- nothing here feeds rankings, kill/wipe or difficulty.
--
--   send:    Loot.onWindow queued an own window record -> onOwnWindow(src, rows) -> SendAddonMessage on RAID (in a raid) or
--            PARTY, once per corpse (src + item multiset) for WINDOW_MEMORY_SEC.
--   receive: CHAT_MSG_ADDON with our prefix, only while enrichment runs and the player is in a raid/party instance,
--            only on RAID/PARTY, only from a current group member other than the player. Chunks are reassembled per
--            (sender, batch id), validated, and queued as via="S" with src from the sender; an equal W record of the
--            last WINDOW_MEMORY_SEC (own window, roll or another share) is skipped by Loot.pushWindow.
--
-- Wire format (3.3.5 has no RegisterAddonMessagePrefix; prefix + tab + text must fit 254 bytes):
--   prefix "WLOGSD", text  1;<batch>;<idx>;<total>;<src>;<entry>,<entry>,...
--   batch = 4 random base36 characters, idx 1..total, total 1..MAX_CHUNKS, src = container name (control characters,
--   ";", "," and the pipe stripped, at most 64 bytes; empty = unknown), entry = <id>:<ench>:<g1>:<g2>:<g3>:<g4>:<suffix>:
--   <unique>x<qty>  (the item string of Loot without "item:", then the quantity). Every chunk carries src and total, so
--   chunks may arrive in any order. A batch that does not complete within BATCH_TTL is forgotten.
-- Lua 5.1 only: no goto, no // , no bit operators. State is created on first use, nothing runs at load.

WowLogsEnrich = WowLogsEnrich or {}
WowLogsEnrich.LootShare = WowLogsEnrich.LootShare or {}
local LS = WowLogsEnrich.LootShare

LS.PREFIX = "WLOGSD"
LS.VERSION = "1"
LS.MAX_BYTES = 254        -- prefix + 1 + text
LS.MAX_CHUNKS = 8         -- per list, both ways
LS.MAX_ITEMS = 40         -- per list (Loot.MAX_SLOTS)
LS.MAX_SRC = 64           -- decoder maxLootSrc
LS.MAX_BATCHES = 8        -- lists being reassembled at once
LS.BATCH_TTL = 30         -- seconds to receive the missing chunks
LS.MAX_FIELD = 10         -- digits of one item-string field
LS.MAX_ID = 999999        -- 3.3.5a item ids stay below this

local EVENTS = { "CHAT_MSG_ADDON" }

local sub, find, match, gsub, format, floor = string.sub, string.find, string.match, string.gsub, string.format, math.floor
local S

local function st()
    if not S then
        S = {
            running = false, frame = nil, sent = {}, batches = {}, nbatch = 0,
            c = { lists = 0, messages = 0, sentOnce = 0, noChannel = 0, notSent = 0, itemsDropped = 0,
                received = 0, rejected = 0, malformed = 0, accepted = 0, expired = 0, errors = 0 },
        }
    end
    return S
end

local function guarded(label, fn, ...)
    local ok, err = pcall(fn, ...)
    if not ok then
        local s = st()
        s.c.errors = s.c.errors + 1
        s.lastError = label .. ": " .. sub(tostring(err), 1, 200)
    end
    return ok
end

local function bare(n)
    if type(n) ~= "string" then return nil end
    n = gsub(n, "%-.*$", "")
    if n == "" then return nil end
    return n
end

------------------------------------------------------------------ encoding

local B36 = "0123456789abcdefghijklmnopqrstuvwxyz"
local function batchId()
    local out = ""
    for _ = 1, 4 do
        local k = math.random(1, 36)
        out = out .. sub(B36, k, k)
    end
    return out
end

-- Control characters, ";", "," and the pipe cannot travel in a field (or in chat); cut to MAX_SRC bytes.
local function cleanSrc(src)
    if type(src) ~= "string" then return "" end
    src = gsub(src, "[%c;,|]", "")
    return sub(src, 1, LS.MAX_SRC)
end

local function entryOf(row)
    return sub(row.s, 6) .. "x" .. format("%.0f", row.q)
end

-- LS.encode(src, rows [, batch]) -> list of message texts (at most MAX_CHUNKS), count of items that did not fit.
-- Pure. Each text plus the prefix and a tab is at most MAX_BYTES.
function LS.encode(src, rows, batch)
    batch = batch or batchId()
    src = cleanSrc(src)
    local headMax = #(LS.VERSION .. ";" .. batch .. ";99;99;" .. src .. ";")
    local budget = LS.MAX_BYTES - #LS.PREFIX - 1 - headMax
    local bodies, cur, curLen, dropped = {}, {}, 0, 0
    for i = 1, #rows do
        local e = entryOf(rows[i])
        local add = #e + (#cur > 0 and 1 or 0)
        if #e > budget then
            dropped = dropped + 1
        else
            if curLen + add > budget then
                bodies[#bodies + 1] = cur
                cur, curLen, add = {}, 0, #e
            end
            cur[#cur + 1] = e
            curLen = curLen + add
        end
    end
    if #cur > 0 then bodies[#bodies + 1] = cur end
    while #bodies > LS.MAX_CHUNKS do
        dropped = dropped + #bodies[#bodies]
        bodies[#bodies] = nil
    end
    local out = {}
    for i = 1, #bodies do
        out[i] = LS.VERSION .. ";" .. batch .. ";" .. i .. ";" .. #bodies .. ";" .. src .. ";" .. table.concat(bodies[i], ",")
    end
    return out, dropped
end

------------------------------------------------------------------ decoding

-- Item string fields: eight integers (the suffix may be negative), at most MAX_FIELD digits each.
local function parseEntry(e)
    local body, q = match(e, "^([-0-9:]+)x([0-9]+)$")
    if not body or #q > 4 then return nil end
    local fields, pos = {}, 1
    while true do
        local c = find(body, ":", pos, true)
        local f = c and sub(body, pos, c - 1) or sub(body, pos)
        if not match(f, "^%-?[0-9]+$") or #f > LS.MAX_FIELD then return nil end
        fields[#fields + 1] = f
        if not c then break end
        pos = c + 1
    end
    if #fields ~= 8 then return nil end
    local id = tonumber(fields[1])
    if not id or id < 1 or id > LS.MAX_ID or id ~= floor(id) then return nil end
    local qty = tonumber(q)
    if not qty or qty < 1 or qty > WowLogsEnrich.Loot.MAX_QTY then return nil end
    return { i = id, s = "item:" .. table.concat(fields, ":"), q = qty }
end

-- LS.decode(text) -> { batch, idx, total, src, rows } or nil. Pure; never raises on any string.
function LS.decode(text)
    if type(text) ~= "string" or #text > LS.MAX_BYTES then return nil end
    local v, batch, idx, total, src, body = match(text, "^([0-9]+);([0-9a-z]+);([0-9]+);([0-9]+);([^;]*);([^;]*)$")
    if v ~= LS.VERSION or #batch > 8 or #idx > 2 or #total > 2 or #src > LS.MAX_SRC then return nil end
    if find(src, "[%c|]") then return nil end
    idx, total = tonumber(idx), tonumber(total)
    if total < 1 or total > LS.MAX_CHUNKS or idx < 1 or idx > total then return nil end
    local rows, pos = {}, 1
    if body == "" then return nil end
    while true do
        local c = find(body, ",", pos, true)
        local e = c and sub(body, pos, c - 1) or sub(body, pos)
        local row = parseEntry(e)
        if not row then return nil end
        rows[#rows + 1] = row
        if #rows > LS.MAX_ITEMS then return nil end
        if not c then break end
        pos = c + 1
    end
    return { batch = batch, idx = idx, total = total, src = src, rows = rows }
end

------------------------------------------------------------------ sending

local function channel()
    if type(_G.GetNumRaidMembers) == "function" and (_G.GetNumRaidMembers() or 0) > 0 then return "RAID" end
    if type(_G.GetNumPartyMembers) == "function" and (_G.GetNumPartyMembers() or 0) > 0 then return "PARTY" end
    return nil
end

-- LS.onOwnWindow(src, rows): Loot.onWindow queued an own window record. Broadcasts it once per corpse.
function LS.onOwnWindow(src, rows)
    local s = S
    if not s or not s.running then return false end
    if not WowLogsEnrich.Roster.inGroupInstance() or type(_G.SendAddonMessage) ~= "function" then return false end
    local L = WowLogsEnrich.Loot
    local now = GetTime()
    for k, t in pairs(s.sent) do
        if now - t >= L.WINDOW_MEMORY_SEC then s.sent[k] = nil end
    end
    local key = (src or "") .. "#" .. L.itemKey(rows)
    if s.sent[key] then
        s.c.sentOnce = s.c.sentOnce + 1
        return false
    end
    local ch = channel()
    if not ch then
        s.c.noChannel = s.c.noChannel + 1
        return false
    end
    local texts, dropped = LS.encode(src, rows)
    s.sent[key] = now
    s.c.itemsDropped = s.c.itemsDropped + dropped
    if #texts == 0 then
        s.c.notSent = s.c.notSent + 1
        return false
    end
    for i = 1, #texts do
        if guarded("send", _G.SendAddonMessage, LS.PREFIX, texts[i], ch) then s.c.messages = s.c.messages + 1 end
    end
    s.c.lists = s.c.lists + 1
    return true
end

------------------------------------------------------------------ receiving

local function isMember(sender)
    local n = bare(sender)
    if not n then return false end
    local me = bare(UnitName("player"))
    if me and n == me then return false end
    local list = WowLogsEnrich.Roster.list()
    for i = 1, #list do
        if list[i].unit ~= "player" and bare(UnitName(list[i].unit)) == n then return true end
    end
    return false
end

local function expire(s, now)
    for k, b in pairs(s.batches) do
        if now - b.t >= LS.BATCH_TTL then
            s.batches[k] = nil
            s.nbatch = s.nbatch - 1
            s.c.expired = s.c.expired + 1
        end
    end
end

local function complete(s, b)
    local L = WowLogsEnrich.Loot
    local rows = {}
    for i = 1, b.total do
        local part = b.parts[i]
        for k = 1, #part do
            local r = part[k]
            if not L.EXCLUDED_ITEMS[r.i] then rows[#rows + 1] = r end
        end
    end
    if #rows == 0 or #rows > LS.MAX_ITEMS then
        s.c.malformed = s.c.malformed + 1
        return
    end
    local src = b.src ~= "" and b.src or nil
    if L.pushWindow(rows, src, "S") then
        s.c.accepted = s.c.accepted + 1
    end
end

local function onAddon(s, prefix, text, chan, sender)
    if prefix ~= LS.PREFIX then return end
    s.c.received = s.c.received + 1
    if chan ~= "RAID" and chan ~= "PARTY" then
        s.c.rejected = s.c.rejected + 1
        return
    end
    if not WowLogsEnrich.Roster.inGroupInstance() or not WowLogsEnrich.Loot.isRunning() or not isMember(sender) then
        s.c.rejected = s.c.rejected + 1
        return
    end
    local m = LS.decode(text)
    if not m then
        s.c.malformed = s.c.malformed + 1
        return
    end
    local now = GetTime()
    expire(s, now)
    local key = bare(sender) .. ":" .. m.batch
    local b = s.batches[key]
    if b and (b.total ~= m.total or b.src ~= m.src) then
        s.batches[key] = nil
        s.nbatch = s.nbatch - 1
        s.c.malformed = s.c.malformed + 1
        return
    end
    if not b then
        if s.nbatch >= LS.MAX_BATCHES then
            local oldest, ot
            for k, x in pairs(s.batches) do
                if not ot or x.t < ot then oldest, ot = k, x.t end
            end
            if oldest then
                s.batches[oldest] = nil
                s.nbatch = s.nbatch - 1
            end
        end
        b = { t = now, total = m.total, src = m.src, parts = {}, n = 0 }
        s.batches[key] = b
        s.nbatch = s.nbatch + 1
    end
    if b.parts[m.idx] then return end
    b.parts[m.idx] = m.rows
    b.n = b.n + 1
    if b.n == b.total then
        s.batches[key] = nil
        s.nbatch = s.nbatch - 1
        complete(s, b)
    end
end

local function onEvent(_, event, ...)
    local s = S
    if not s or not s.running or event ~= "CHAT_MSG_ADDON" then return end
    guarded(event, onAddon, s, ...)
end

------------------------------------------------------------------ lifecycle

function LS.start()
    local s = st()
    if s.running then return false end
    s.running = true
    if not s.frame then
        s.frame = CreateFrame("Frame")
        s.frame:SetScript("OnEvent", onEvent)
    end
    for i = 1, #EVENTS do
        local ev = EVENTS[i]
        guarded("register " .. ev, function() s.frame:RegisterEvent(ev) end)
    end
    return true
end

function LS.stop()
    local s = S
    if not s or not s.running then return false end
    s.running = false
    s.sent, s.batches, s.nbatch = {}, {}, 0
    if s.frame then
        for i = 1, #EVENTS do
            local ev = EVENTS[i]
            guarded("unregister " .. ev, function() s.frame:UnregisterEvent(ev) end)
        end
    end
    return true
end

function LS.isRunning() return S ~= nil and S.running end

function LS.reset()
    LS.stop()
    S = nil
end

function LS.stats()
    local s = st()
    local out = { running = s.running, lastError = s.lastError, batches = s.nbatch }
    for k, v in pairs(s.c) do out[k] = v end
    return out
end
