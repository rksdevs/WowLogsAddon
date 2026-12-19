-- WowLogsEnrich.GuildScan: record G, the guild of everyone in the raid or party. Own implementation.
--
-- One GetGuildInfo(unit) per member (guild name, rank name, 0-based rank index). Sent on zone-in into a raid or
-- party instance, on a roster change (debounced) and as a baseline every BASELINE_SEC. Only members whose
-- state changed are sent, except in a baseline.
--
-- Guildless members are sent too (name index -1): the server counts them in the guild share, so a raid that is
-- mostly one guild shows as such. GetGuildInfo returns nothing both for "no guild" and for "not loaded yet", so a
-- member counts as guildless only when it is connected, visible, and the empty answer repeats at least
-- GUILDLESS_CONFIRM_SEC later (the local player: IsInGuild() decides at once). Members that are not visible
-- (out of range, loading) are left out until they are, for up to WINDOW_SEC after a trigger; whoever resolves
-- later is sent in a follow-up message. No inspect is needed, so there is no range or cooldown problem; it also runs in
-- combat, the only time the relay can carry the message (the Companion reads guild and rank during its inspects,
-- also in combat: docs/companion-parity.md).
-- Wire format (decoder wlogGuild): { v, t="G", wallMs, obs, names = { guild, ... }, p = { {guid, nameIdx|-1,
--   rankIdx, rankName}, ... } }; at most 20 rows per message here (decoder cap 40, one or two chunks each).
-- Lua 5.1 only: no goto, no // , no bit operators. State is created on first use, nothing runs at load.

WowLogsEnrich = WowLogsEnrich or {}
WowLogsEnrich.GuildScan = WowLogsEnrich.GuildScan or {}
local G = WowLogsEnrich.GuildScan

G.TICK_SEC = 1
G.SCAN_DELAY_SEC = 5          -- zone-in to the first scan
G.DEBOUNCE_SEC = 3            -- roster change to scan
G.RESCAN_SEC = 6              -- unresolved members are looked at again
G.WINDOW_SEC = 180            -- keep rescanning unresolved members this long after a trigger
G.GUILDLESS_CONFIRM_SEC = 4
G.BASELINE_SEC = 3600
G.BATCH = 20
G.NAME_MAX = 48               -- decoder maxWLOGGuildName
G.MAX_CHUNKS = 3

local EVENTS = {
    "PLAYER_ENTERING_WORLD", "ZONE_CHANGED_NEW_AREA", "RAID_ROSTER_UPDATE", "PARTY_MEMBERS_CHANGED",
    "PLAYER_GUILD_UPDATE",
}

local sub = string.sub
local S

local function st()
    if not S then
        S = {
            running = false, inInst = false, acc = 0, timerOn = false, members = {},
            dueAt = nil, windowEnd = 0, baselineAt = nil,
            c = { scans = 0, messages = 0, rows = 0, guilded = 0, guildless = 0, unresolved = 0, notSent = 0, errors = 0 },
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

local function cut(s)
    if type(s) ~= "string" then return "" end
    return WowLogsEnrich.Json.truncate(s, G.NAME_MAX)
end

-- Reads one member -> "guild", name, rankName, rankIdx | "none" (confirmed guildless) | "unknown".
local function readMember(s, m, unit, now)
    if unit == "player" then
        if type(IsInGuild) == "function" and not IsInGuild() then return "none" end
    elseif not (UnitIsConnected(unit) and UnitIsVisible(unit)) then
        m.nilAt = nil
        return "unknown"
    end
    local name, rankName, rankIdx = GetGuildInfo(unit)
    if type(name) == "string" and name ~= "" then
        m.nilAt = nil
        return "guild", cut(name), cut(rankName), (type(rankIdx) == "number" and rankIdx >= 0) and rankIdx or -1
    end
    if unit == "player" then return "unknown" end   -- IsInGuild() but no name yet: not loaded
    m.nilAt = m.nilAt or now
    if now - m.nilAt >= G.GUILDLESS_CONFIRM_SEC then return "none" end
    return "unknown"
end

-- Pushes rows (already built) as G messages; splits a message that needs too many chunks.
local function pushRows(s, rows)
    if #rows == 0 then return end
    local names, idx = {}, {}
    local out = {}
    for i = 1, #rows do
        local r = rows[i]
        local ni = -1
        if r.name then
            ni = idx[r.name]
            if ni == nil then
                names[#names + 1] = r.name
                ni = #names - 1
                idx[r.name] = ni
            end
        end
        out[i] = { r.guid, ni, r.rankIdx or 0, r.rankName or "" }
    end
    local rec = { v = 1, t = "G", obs = UnitGUID("player"), names = names, p = out }
    local ok, why = WowLogsEnrich.Capture.pushRecord("G", rec, { maxChunks = G.MAX_CHUNKS })
    if not ok then
        if why == "chunks" and #rows > 1 then
            local half = math.floor(#rows / 2)
            local a, b = {}, {}
            for i = 1, #rows do
                if i <= half then a[#a + 1] = rows[i] else b[#b + 1] = rows[i] end
            end
            pushRows(s, a)
            pushRows(s, b)
        else
            s.c.notSent = s.c.notSent + 1
        end
        return
    end
    s.c.messages = s.c.messages + 1
    s.c.rows = s.c.rows + #rows
end

-- G.scan(now, force): reads the whole roster once. force = baseline (everybody resolved is sent).
function G.scan(now, force)
    local s = S
    if not s or not s.running then return end
    s.c.scans = s.c.scans + 1
    local list = WowLogsEnrich.Roster.list()
    local present = {}
    local rows, unresolved = {}, 0
    for i = 1, #list do
        local guid, unit = list[i].guid, list[i].unit
        present[guid] = true
        local m = s.members[guid]
        if not m then
            m = {}
            s.members[guid] = m
        end
        local kind, name, rankName, rankIdx = readMember(s, m, unit, now)
        if kind == "unknown" then
            unresolved = unresolved + 1
        else
            local sig = (kind == "none") and "-" or (name .. "|" .. rankName .. "|" .. string.format("%.0f", rankIdx))
            if force or m.sig ~= sig then
                if kind == "none" then
                    rows[#rows + 1] = { guid = guid }
                    s.c.guildless = s.c.guildless + 1
                else
                    rows[#rows + 1] = { guid = guid, name = name, rankIdx = rankIdx, rankName = rankName }
                    s.c.guilded = s.c.guilded + 1
                end
                m.sig = sig
            end
        end
    end
    for g in pairs(s.members) do
        if not present[g] then s.members[g] = nil end
    end
    s.c.unresolved = unresolved
    local batch = {}
    for i = 1, #rows do
        batch[#batch + 1] = rows[i]
        if #batch >= G.BATCH then
            pushRows(s, batch)
            batch = {}
        end
    end
    pushRows(s, batch)
    if unresolved > 0 and now < s.windowEnd then s.dueAt = now + G.RESCAN_SEC else s.dueAt = nil end
end

function G.step(now)
    local s = S
    if not s or not s.running or not s.inInst then return end
    if s.baselineAt and now >= s.baselineAt then
        s.baselineAt = now + G.BASELINE_SEC
        s.members = {}                    -- forget what was sent: everything resolved goes out again
        s.windowEnd = now + G.WINDOW_SEC
        s.dueAt = now
    end
    if s.dueAt and now >= s.dueAt then
        s.dueAt = nil
        G.scan(now, false)
    end
end

local function trigger(s, now, delay)
    local due = now + delay
    if not s.dueAt or due < s.dueAt then s.dueAt = due end
    if now + G.WINDOW_SEC > s.windowEnd then s.windowEnd = now + G.WINDOW_SEC end
end

local function zoneIn(s, now)
    s.inInst = WowLogsEnrich.Roster.inGroupInstance()
    s.members, s.dueAt = {}, nil
    if s.inInst then
        trigger(s, now, G.SCAN_DELAY_SEC)
        s.baselineAt = now + G.BASELINE_SEC
    else
        s.baselineAt = nil
    end
    G.refreshTimer()
end

local handlers = {
    PLAYER_ENTERING_WORLD = zoneIn,
    ZONE_CHANGED_NEW_AREA = function(s, now)
        if WowLogsEnrich.Roster.inGroupInstance() ~= s.inInst then zoneIn(s, now) end
    end,
    RAID_ROSTER_UPDATE = function(s, now) if s.inInst then trigger(s, now, G.DEBOUNCE_SEC) end end,
    PARTY_MEMBERS_CHANGED = function(s, now) if s.inInst then trigger(s, now, G.DEBOUNCE_SEC) end end,
    PLAYER_GUILD_UPDATE = function(s, now)
        if s.inInst then
            local me = UnitGUID("player")
            if me and s.members[me] then s.members[me].sig = nil end
            trigger(s, now, G.DEBOUNCE_SEC)
        end
    end,
}

local function onEvent(_, event)
    local s = S
    if not s or not s.running then return end
    local h = handlers[event]
    if h then guarded(event, h, s, GetTime()) end
end

local function onUpdate(_, elapsed)
    local s = S
    s.acc = s.acc + elapsed
    if s.acc < G.TICK_SEC then return end
    s.acc = 0
    guarded("tick", G.step, GetTime())
end

-- The OnUpdate exists only while we are inside a raid or party instance.
function G.refreshTimer()
    local s = S
    if not s or not s.frame then return end
    if s.running and s.inInst and not s.timerOn then
        s.timerOn, s.acc = true, 0
        s.frame:SetScript("OnUpdate", onUpdate)
    elseif (not s.running or not s.inInst) and s.timerOn then
        s.timerOn = false
        s.frame:SetScript("OnUpdate", nil)
    end
end

function G.start()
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
    guarded("zone", zoneIn, s, GetTime())
    return true
end

function G.stop()
    local s = S
    if not s or not s.running then return false end
    s.running, s.inInst = false, false
    s.members, s.dueAt, s.baselineAt = {}, nil, nil
    if s.frame then
        for i = 1, #EVENTS do
            local ev = EVENTS[i]
            guarded("unregister " .. ev, function() s.frame:UnregisterEvent(ev) end)
        end
    end
    G.refreshTimer()
    return true
end

function G.isRunning() return S ~= nil and S.running end

function G.reset()
    G.stop()
    S = nil
end

function G.stats()
    local s = st()
    local out = { running = s.running, inInstance = s.inInst, lastError = s.lastError }
    for k, v in pairs(s.c) do out[k] = v end
    return out
end
