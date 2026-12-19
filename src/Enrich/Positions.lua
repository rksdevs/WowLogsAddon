-- WowLogsEnrich.Positions: record P, where the people of your group stand during a boss encounter. Own
-- implementation. Group members only: GetPlayerMapPosition cannot see enemies, so no enemy position is ever
-- sent, estimated or guessed.
--
-- While an encounter is active (Encounter.isActive), every SAMPLE_SEC (2.5 s) GetPlayerMapPosition is read for
-- "player" and every raid/party member. (0, 0) means unknown and is never sent as a position (it is -9999 in the
-- table, "unknown"). The OnUpdate that drives this exists only while an encounter is active; no event is
-- registered at all.
--
-- The map: positions are fractions of the map the client has selected. If the world map is open nothing is read
-- and nothing is changed. If the player's own position reads (0, 0) the selected map is not the one the player
-- is on: the map is set to the current zone for the read and put back (SetMapZoom + SetDungeonMapLevel) right
-- after, inside the same call, so it can never be open in between. Normally the client already shows the
-- instance map and neither call happens.
--
-- Wire format (decoder wlogPositions), one message = one map and one unit table:
--   { v=1, t="P", wallMs, obs, m = map file name, lv = dungeon level, ps = pull serial, startMs = encounter start,
--     t0 = wall ms of the first row, us = { guid, ... }, dt = { ms offset of each row from t0, ... },
--     dl = 1, c = { row, ... } }
-- Row = 2 numbers per unit (x, y in 0..1000 = thousandths of the map). With dl = 1 (the format used) every cell
-- is the difference to the previous KNOWN value of that unit (first one: from 0), and -9999 marks unknown, so a
-- player who stands still costs "0,0". One message is at most MAX_CHUNKS (2) chunks: bigger ones are split.
-- Backlog: lane P holds 4 messages; when full the OLDEST position message is dropped, never another lane.
-- Lua 5.1 only: no goto, no // , no bit operators. State is created on first use, nothing runs at load.

WowLogsEnrich = WowLogsEnrich or {}
WowLogsEnrich.Positions = WowLogsEnrich.Positions or {}
local P = WowLogsEnrich.Positions

P.SAMPLE_SEC = 2.5
P.MAX_ROWS = 24          -- rows per message (one minute) before it is sent; half the chunks per minute of 12
P.FLUSH_SEC = 60         -- ... or this long after its first row
P.MAX_CHUNKS = 2
P.SCALE = 1000
P.UNKNOWN = -9999
P.DELTA = true

local floor, sub, concat = math.floor, string.sub, table.concat
local S

local function st()
    if not S then
        S = {
            running = false, active = false, frame = nil, acc = 0, buf = nil, pull = nil, startMs = nil,
            c = { samples = 0, rows = 0, messages = 0, splits = 0, unknownCells = 0, mapOpenSkips = 0, noMap = 0,
                mapSet = 0, mapRestored = 0, notSent = 0, errors = 0 },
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

local function enabled()
    local E = WowLogsEnrich
    return not E.positionsEnabled or E.positionsEnabled()
end

-- P.encodeRows(rows, delta) -> rows as sent. rows[k] = { x1, y1, x2, y2, ... } with -1 (unknown) or 0..1000.
function P.encodeRows(rows, delta)
    local out = {}
    local ref = {}
    for k = 1, #rows do
        local src, cells = rows[k], {}
        for i = 1, #src do
            local v = src[i]
            if delta then
                if v < 0 then
                    cells[i] = P.UNKNOWN
                else
                    cells[i] = v - (ref[i] or 0)
                    ref[i] = v
                end
            else
                cells[i] = v
            end
        end
        out[k] = cells
    end
    return out
end

local function buildRecord(b, from, to)
    local rows, offs = {}, {}
    local base = b.rows[from].ms
    for k = from, to do
        rows[#rows + 1] = b.rows[k].cells
        offs[#offs + 1] = b.rows[k].ms - base
    end
    return {
        v = 1, t = "P", obs = UnitGUID("player"), m = b.map, lv = b.level, ps = b.ps, startMs = b.startMs,
        t0 = b.t0 + base, us = b.units, dt = offs, dl = P.DELTA and 1 or nil,
        c = P.encodeRows(rows, P.DELTA),
    }
end

-- Pushes rows from..to of buffer b; splits a message that needs more than MAX_CHUNKS.
local function pushRange(s, b, from, to)
    if to < from then return end
    local rec = buildRecord(b, from, to)
    local ok, why = WowLogsEnrich.Capture.pushRecord("P", rec, { maxChunks = P.MAX_CHUNKS })
    if ok then
        s.c.messages = s.c.messages + 1
        return
    end
    if why == "chunks" and to > from then
        s.c.splits = s.c.splits + 1
        local mid = floor((from + to) / 2)
        pushRange(s, b, from, mid)
        pushRange(s, b, mid + 1, to)
    else
        s.c.notSent = s.c.notSent + 1
    end
end

local function flush(s)
    local b = s.buf
    s.buf = nil
    if b and #b.rows > 0 then pushRange(s, b, 1, #b.rows) end
end

local function quantize(x)
    local q = floor(x * P.SCALE + 0.5)
    if q < 0 then q = 0 end
    if q > P.SCALE then q = P.SCALE end
    return q
end

local function worldMapOpen()
    local f = _G.WorldMapFrame
    return type(f) == "table" and type(f.IsShown) == "function" and f:IsShown() and true or false
end

local function callNum(name, default)
    local fn = _G[name]
    if type(fn) ~= "function" then return default end
    local v = fn()
    if type(v) == "number" then return v end
    return default
end

-- Takes one sample. Returns nothing; every outcome is counted.
function P.sample(now)
    local s = S
    if not s or not s.active then return end
    if worldMapOpen() then
        s.c.mapOpenSkips = s.c.mapOpenSkips + 1
        return
    end
    local px, py = GetPlayerMapPosition("player")
    local prev
    if (px or 0) == 0 and (py or 0) == 0 then
        if type(SetMapToCurrentZone) ~= "function" then
            s.c.noMap = s.c.noMap + 1
            return
        end
        prev = { cont = callNum("GetCurrentMapContinent", -1), zone = callNum("GetCurrentMapZone", 0),
            level = callNum("GetCurrentMapDungeonLevel", 0) }
        SetMapToCurrentZone()
        s.c.mapSet = s.c.mapSet + 1
        px, py = GetPlayerMapPosition("player")
    end
    local known = (px or 0) ~= 0 or (py or 0) ~= 0
    if known then
        P.collect(s, now, px, py)
    else
        s.c.noMap = s.c.noMap + 1
    end
    if prev then
        -- put the player's map selection back (continent/zone, then dungeon level)
        if prev.cont >= 0 and type(SetMapZoom) == "function" then
            SetMapZoom(prev.cont, prev.zone > 0 and prev.zone or nil)
            if prev.level > 0 and type(SetDungeonMapLevel) == "function" then SetDungeonMapLevel(prev.level) end
            s.c.mapRestored = s.c.mapRestored + 1
        end
    end
end

-- Reads the group and appends one row (the map is already the right one).
function P.collect(s, now, px, py)
    local list = WowLogsEnrich.Roster.list()
    local map = type(GetMapInfo) == "function" and GetMapInfo() or nil
    if type(map) ~= "string" then map = "unknown" end
    local level = callNum("GetCurrentMapDungeonLevel", 0)
    local sig = {}
    for i = 1, #list do sig[i] = list[i].guid end
    local key = map .. "#" .. level .. "#" .. concat(sig, ",")
    local b = s.buf
    if b and (b.key ~= key or (now - b.startNow) >= P.FLUSH_SEC) then
        flush(s)
        b = nil
    end
    if not b then
        b = { key = key, map = map, level = level, units = sig, rows = {}, startNow = now, t0 = WowLogsEnrich.WallClock.ms(),
            ps = s.pull, startMs = s.startMs }
        s.buf = b
    end
    local cells, anyKnown = {}, false
    for i = 1, #list do
        local x, y
        if i == 1 then x, y = px, py else x, y = GetPlayerMapPosition(list[i].unit) end
        if type(x) == "number" and type(y) == "number" and (x ~= 0 or y ~= 0) then
            cells[#cells + 1] = quantize(x)
            cells[#cells + 1] = quantize(y)
            anyKnown = true
        else
            cells[#cells + 1] = -1
            cells[#cells + 1] = -1
            s.c.unknownCells = s.c.unknownCells + 1
        end
    end
    s.c.samples = s.c.samples + 1
    if not anyKnown then return end
    b.rows[#b.rows + 1] = { ms = floor((now - b.startNow) * 1000 + 0.5), cells = cells }
    s.c.rows = s.c.rows + 1
    if #b.rows >= P.MAX_ROWS then flush(s) end
end

local function onUpdate(_, elapsed)
    local s = S
    s.acc = s.acc + elapsed
    if s.acc < P.SAMPLE_SEC then return end
    s.acc = 0
    guarded("sample", P.sample, GetTime())
end

local function setTimer(s, on)
    if on then
        if not s.frame then s.frame = CreateFrame("Frame") end
        s.acc = P.SAMPLE_SEC     -- first sample on the first frame
        s.frame:SetScript("OnUpdate", onUpdate)
    elseif s.frame then
        s.frame:SetScript("OnUpdate", nil)
    end
end

-- Encounter hook (Capture): an attempt started or ended.
function P.onEncounter(on)
    local s = S
    if not s or not s.running then return end
    if on then
        if s.active or not enabled() then return end
        local N = WowLogsEnrich.Encounter
        s.pull, s.startMs = N.pullInfo()
        s.active = true
        setTimer(s, true)
    elseif s.active then
        s.active = false
        setTimer(s, false)
        guarded("flush", flush, s)
    end
end

-- P.start(): called with Capture. Registers nothing; an encounter that is already running is picked up.
function P.start()
    local s = st()
    if s.running then return false end
    s.running = true
    if WowLogsEnrich.Encounter.isActive() then P.onEncounter(true) end
    return true
end

function P.stop()
    local s = S
    if not s or not s.running then return false end
    s.running, s.active, s.buf = false, false, nil
    setTimer(s, false)
    return true
end

-- P.refresh(): the /wla enrich positions switch changed.
function P.refresh()
    local s = S
    if not s or not s.running then return end
    if enabled() then
        if not s.active and WowLogsEnrich.Encounter.isActive() then P.onEncounter(true) end
    elseif s.active then
        s.active, s.buf = false, nil
        setTimer(s, false)
    end
end

function P.isRunning() return S ~= nil and S.running end

function P.reset()
    P.stop()
    S = nil
end

function P.stats()
    local s = st()
    local q = WowLogsEnrich.Queue.stats()
    local out = { running = s.running, active = s.active, enabled = enabled(), lastError = s.lastError,
        dropped = (q.droppedByKind and q.droppedByKind.P) or 0 }
    for k, v in pairs(s.c) do out[k] = v end
    return out
end
