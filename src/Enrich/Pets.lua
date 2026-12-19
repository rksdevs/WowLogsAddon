-- WowLogsEnrich.Pets: record N, which pet belongs to which owner. CAPTURE ONLY. Own implementation of the same
-- observation the Frostmourne Logs Companion makes (its PetTracker): the pairs are written into the combat log so
-- the owner can later compare them with the platform's own pet resolution after real raids. The platform decodes
-- and counts them and uses them for nothing.
--
-- What is read: the controlled-pet unit slot of every group member, UnitGUID("pet" / "raidNpet" / "partyNpet"),
-- plus the pet's name. Totems, mirror images, shadowfiends, treants and other guardians have no unit slot and are
-- not seen (the Companion skips them too: its separate guardian scan is not done here). Vehicles are not looked at.
--
-- Triggers (the Companion's, no polling): UNIT_PET (a group member's pet changed; any other token is ignored),
-- RAID_ROSTER_UPDATE / PARTY_MEMBERS_CHANGED (someone joined or left: a full sweep, debounced), and
-- PLAYER_REGEN_DISABLED (a pull starts: a full sweep at once, when everyone is bunched and in range). Only inside
-- a raid or party instance, like the rest of the writer. The only OnUpdate is a debounce timer that exists for the
-- DEBOUNCE_SEC after something was found, so a pull-start sweep and a burst of UNIT_PET become one message.
--
-- Dedupe: a pair is sent once per session; again when that owner's pet GUID changes; and again after REFRESH_SEC
-- (a message that was dropped by the lane, or a combat log that was rotated, would otherwise lose it for the whole
-- session; set 0 to switch off). A pair only counts as sent once it was queued.
--
-- Wire format (decoder wlogPets), one message = up to BATCH pairs:
--   { v=1, t="N", wallMs, obs, pp = { { ownerGuid, petGuid, petName }, ... } }
-- The pet's NPC id is not sent: the decoder derives it from the GUID. A name that is not loaded yet is "".
-- Backlog: lane N holds 4 messages; when full the OLDEST pet message is dropped, never another lane.
-- Lua 5.1 only: no goto, no // , no bit operators. State is created on first use, nothing runs at load.

WowLogsEnrich = WowLogsEnrich or {}
WowLogsEnrich.Pets = WowLogsEnrich.Pets or {}
local P = WowLogsEnrich.Pets

P.DEBOUNCE_SEC = 2
P.BATCH = 16             -- pairs per message (decoder cap 40)
P.MAX_CHUNKS = 2
P.REFRESH_SEC = 1800
P.NAME_MAX = 48          -- decoder maxWLOGGuildName-style cap for strings inside arrays
P.MAX_KNOWN = 200        -- owners remembered; the table is cleared when it grows past this

local EVENTS = { "UNIT_PET", "RAID_ROSTER_UPDATE", "PARTY_MEMBERS_CHANGED", "PLAYER_REGEN_DISABLED" }

local sub, find = string.sub, string.find
local S

local function st()
    if not S then
        S = {
            running = false, frame = nil, timerOn = false, wait = 0, sweepDue = false,
            known = {}, nKnown = 0, pending = {}, pendingAt = {},
            c = { events = 0, sweeps = 0, seen = 0, noPet = 0, unchanged = 0, outside = 0, pairs = 0, messages = 0,
                splits = 0, notSent = 0, errors = 0 },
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

local function petName(tok)
    local n = UnitName(tok)
    if type(n) ~= "string" or n == "" or n == (_G.UNKNOWNOBJECT or "Unknown") then return "" end
    return WowLogsEnrich.Json.truncate(n, P.NAME_MAX)
end

-- Looks at one owner's pet slot; a new or changed pair is put in the pending list (the newest pet of an owner wins).
local function consider(s, ownerGuid, petTok, now)
    s.c.seen = s.c.seen + 1
    local petGuid = UnitGUID(petTok)
    if type(petGuid) ~= "string" or petGuid == "" then
        s.c.noPet = s.c.noPet + 1
        return
    end
    local k = s.known[ownerGuid]
    if k and k.pet == petGuid and (P.REFRESH_SEC <= 0 or now - k.at < P.REFRESH_SEC) then
        s.c.unchanged = s.c.unchanged + 1
        return
    end
    local row = { ownerGuid, petGuid, petName(petTok) }
    local at = s.pendingAt[ownerGuid]
    if at then
        s.pending[at] = row
    else
        s.pending[#s.pending + 1] = row
        s.pendingAt[ownerGuid] = #s.pending
    end
end

local function remember(s, row, now)
    if not s.known[row[1]] then
        if s.nKnown >= P.MAX_KNOWN then s.known, s.nKnown = {}, 0 end
        s.nKnown = s.nKnown + 1
    end
    s.known[row[1]] = { pet = row[2], at = now }
end

-- Pushes rows from..to of list; splits a message that needs more than MAX_CHUNKS.
local function pushRange(s, list, from, to, now)
    if to < from then return end
    local rows = {}
    for i = from, to do rows[#rows + 1] = list[i] end
    local rec = { v = 1, t = "N", obs = UnitGUID("player"), pp = rows }
    local ok, why = WowLogsEnrich.Capture.pushRecord("N", rec, { maxChunks = P.MAX_CHUNKS })
    if ok then
        s.c.messages = s.c.messages + 1
        s.c.pairs = s.c.pairs + #rows
        for i = 1, #rows do remember(s, rows[i], now) end
        return
    end
    if why == "chunks" and to > from then
        s.c.splits = s.c.splits + 1
        local mid = math.floor((from + to) / 2)
        pushRange(s, list, from, mid, now)
        pushRange(s, list, mid + 1, to, now)
    else
        s.c.notSent = s.c.notSent + #rows
    end
end

local function flush(s, now)
    local list = s.pending
    s.pending, s.pendingAt = {}, {}
    local i = 1
    while i <= #list do
        local to = i + P.BATCH - 1
        if to > #list then to = #list end
        pushRange(s, list, i, to, now)
        i = to + 1
    end
end

local function inInstance()
    return WowLogsEnrich.Roster.inGroupInstance()
end

-- Full sweep of the group's pet slots.
local function sweep(s, now)
    s.sweepDue = false
    if not inInstance() then
        s.c.outside = s.c.outside + 1
        return
    end
    s.c.sweeps = s.c.sweeps + 1
    local list = WowLogsEnrich.Roster.list()
    for i = 1, #list do
        local u = list[i].unit
        consider(s, list[i].guid, (u == "player") and "pet" or (u .. "pet"), now)
    end
end

local function setTimer(s, on)
    if not s.frame then return end
    if on and not s.timerOn then
        s.timerOn = true
        s.frame:SetScript("OnUpdate", P.onUpdate)
    elseif not on and s.timerOn then
        s.timerOn = false
        s.frame:SetScript("OnUpdate", nil)
    end
end

local function arm(s)
    if s.timerOn then return end
    s.wait = P.DEBOUNCE_SEC
    setTimer(s, true)
end

function P.onUpdate(_, elapsed)
    local s = S
    if not s then return end
    s.wait = s.wait - elapsed
    if s.wait > 0 then return end
    setTimer(s, false)
    guarded("debounce", function()
        local now = GetTime()
        if s.sweepDue then sweep(s, now) end
        flush(s, now)
    end)
end

local function isMemberToken(tok)
    return type(tok) == "string" and (tok == "player" or find(tok, "^raid[0-9]+$") ~= nil or find(tok, "^party[0-9]+$") ~= nil)
end

local handlers = {
    UNIT_PET = function(s, now, unit)
        if not isMemberToken(unit) then return end
        s.c.events = s.c.events + 1
        if not inInstance() then
            s.c.outside = s.c.outside + 1
            return
        end
        local owner = UnitGUID(unit)
        if type(owner) ~= "string" or owner == "" then return end
        consider(s, owner, (unit == "player") and "pet" or (unit .. "pet"), now)
        if #s.pending > 0 then arm(s) end
    end,
    RAID_ROSTER_UPDATE = function(s)
        s.c.events = s.c.events + 1
        s.sweepDue = true
        arm(s)
    end,
    PARTY_MEMBERS_CHANGED = function(s)
        s.c.events = s.c.events + 1
        s.sweepDue = true
        arm(s)
    end,
    PLAYER_REGEN_DISABLED = function(s, now)
        s.c.events = s.c.events + 1
        sweep(s, now)
        flush(s, now)
    end,
}

local function onEvent(_, event, ...)
    local s = S
    if not s or not s.running then return end
    local h = handlers[event]
    if h then guarded(event, h, s, GetTime(), ...) end
end

-- P.start(): called with Capture. Registers the four events; nothing else.
function P.start()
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

function P.stop()
    local s = S
    if not s or not s.running then return false end
    s.running, s.sweepDue = false, false
    s.known, s.nKnown, s.pending, s.pendingAt = {}, 0, {}, {}
    if s.frame then
        for i = 1, #EVENTS do
            local ev = EVENTS[i]
            guarded("unregister " .. ev, function() s.frame:UnregisterEvent(ev) end)
        end
    end
    setTimer(s, false)
    return true
end

function P.isRunning() return S ~= nil and S.running end

function P.reset()
    P.stop()
    S = nil
end

function P.stats()
    local s = st()
    local q = WowLogsEnrich.Queue.stats()
    local out = { running = s.running, lastError = s.lastError, known = s.nKnown, pending = #s.pending,
        dropped = (q.droppedByKind and q.droppedByKind.N) or 0 }
    for k, v in pairs(s.c) do out[k] = v end
    return out
end
