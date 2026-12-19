-- WowLogsEnrich.Relay: carries queued chunks into the combat log as the fail-reason of failed casts. A list of
-- SPELL_FAILED_* globals is set to the next chunk, so the next failed cast writes the chunk into the
-- SPELL_CAST_FAILED line (CLEU arg 12, failedType). Behaviour follows the Frostmourne Logs Companion, which
-- players have used since 2018 (see docs/companion-parity.md for every rule and why); the code is our own.
--
-- Rules:
--   * scope: relay enabled, no ALC stand-down, LoggingCombat() on, and either inside a raid/party instance (in
--     combat or not: owner decision 2026-12-18, see docs/companion-parity.md 1.2) or a keepalive window
--     (R.requestKeepalive) is open. The keepalive outranks the instance test, never the logging test. When the
--     player leaves a raid/party instance with messages still queued, a 120 s keepalive keeps the relay up so the
--     data can still go out. Outside the scope nothing is registered but the cheap scope events.
--   * nothing is written at activation. The first failed cast of a scope only applies the head chunk (that failed
--     cast itself carries the client's own text); every later failed cast either proves the chunk landed (its
--     fail reason starts with R.PREFIX: the queue advances and the next chunk is applied at once) or did not
--     (the fail reason was a string the client builds in C, or a global not on the list: the same chunk stays
--     the head and is applied again). There is no timer and no stuck limit; a chunk only leaves the queue by
--     landing or by its lane's age limit.
--   * the globals stay rewritten while the queue has work; they are restored the moment the queue is empty, and on
--     scope exit, stand-down, stop, zoning and logout. Originals are captured when the globals first become
--     dirty and written back byte-identical.
--   * COMBAT_LOG_EVENT_UNFILTERED is registered only while the scope is active; its first test is the subevent
--     string. Every SPELL_CAST_FAILED counts, whoever failed (the log of a player only holds their own).
--   * taint breaker: ADDON_ACTION_BLOCKED/FORBIDDEN naming us disables the relay for the session.
--   * UIErrorsFrame.AddMessage is wrapped (installed on start, removed on stop) to hide the chunk text.
-- Lua 5.1 only: no goto, no // , no bit operators. State is created on first use, nothing runs at load.

local ADDON_NAME = ...

WowLogsEnrich = WowLogsEnrich or {}
WowLogsEnrich.Relay = WowLogsEnrich.Relay or {}
local R = WowLogsEnrich.Relay

R.addonName = R.addonName or ADDON_NAME or "WowLogsAddon"
R.hooks = R.hooks or {}   -- R.hooks.onTrip(addon, func), R.hooks.onStandDown(), R.hooks.onLanded(kind)

-- The fail-reason globals that get rewritten, most frequently seen first. Same set and order as the Companion's
-- (its Core/Constants.lua RELAY_FAIL_GLOBALS). Filtered at start to names that are string globals. Strings the
-- client builds in C have no global ("Not enough rage/energy/mana"): those failed casts cannot carry a chunk.
R.GLOBALS = R.GLOBALS or {
    -- high-frequency: the cooldown spam ("Not yet recovered") is by far the largest share of real logs
    "SPELL_FAILED_NOT_READY",
    "SPELL_FAILED_INTERRUPTED",
    "SPELL_FAILED_INTERRUPTED_COMBAT",
    "SPELL_FAILED_OUT_OF_RANGE",
    "SPELL_FAILED_LINE_OF_SIGHT",
    "SPELL_FAILED_INVALID_TARGET",
    "SPELL_FAILED_BAD_TARGETS",
    "SPELL_FAILED_NO_TARGETS",
    "SPELL_FAILED_TARGETS_DEAD",
    "SPELL_FAILED_CASTER_DEAD",
    "SPELL_FAILED_UNIT_NOT_INFRONT",
    "SPELL_FAILED_NOT_INFRONT",
    "SPELL_FAILED_NOT_BEHIND",
    "SPELL_FAILED_TOO_CLOSE",
    "SPELL_FAILED_AURA_BOUNCED",
    "SPELL_FAILED_AFFECTING_COMBAT",
    "SPELL_FAILED_ALREADY_AT_FULL_HEALTH",
    "SPELL_FAILED_ALREADY_AT_FULL_POWER",
    "SPELL_FAILED_CASTER_AURASTATE",
    "SPELL_FAILED_STUNNED",
    "SPELL_FAILED_CHARMED",
    "SPELL_FAILED_CONFUSED",
    "SPELL_FAILED_FLEEING",
    "SPELL_FAILED_PACIFIED",
    "SPELL_FAILED_SILENCED",
    "SPELL_FAILED_SPELL_IN_PROGRESS",
    "SPELL_FAILED_IMMUNE",
    "SPELL_FAILED_NO_COMBO_POINTS",
    "SPELL_FAILED_BAD_IMPLICIT_TARGETS",
    "SPELL_FAILED_CANT_BE_CHARMED",
    "SPELL_FAILED_CANT_BE_DISENCHANTED",
    "SPELL_FAILED_CANT_BE_MILLED",
    "SPELL_FAILED_CANT_BE_PROSPECTED",
    "SPELL_FAILED_CANT_CAST_ON_TAPPED",
    "SPELL_FAILED_LOW_CASTLEVEL",
    "SPELL_FAILED_ITEM_NOT_READY",
    "SPELL_FAILED_TOO_MANY_OF_ITEM",
    "SPELL_FAILED_MOREPOWERFULSPELLACTIVE",
    -- seen in real logs
    "SPELL_FAILED_ONLY_STEALTHED",
    "SPELL_FAILED_NOT_HERE",
    "SPELL_FAILED_MOVING",
    "SPELL_FAILED_CUSTOM_ERROR_32",
    -- the drain button's cast (Fishing without a pole): "Must have a %s equipped."
    "SPELL_FAILED_EQUIPPED_ITEM_CLASS",
}

R.PREFIX = "[[WLOG_"
R.KEEPALIVE_SEC = 45      -- default length of a keepalive window (R.requestKeepalive)
R.PUMP_SEC = 0.5          -- how often the keepalive expiry is looked at
R.LEAVE_KEEPALIVE_SEC = 120  -- keepalive after leaving a raid/party instance with messages still queued

local sub, lower = string.sub, string.lower
local S

local EVENTS = {
    "PLAYER_REGEN_DISABLED", "PLAYER_REGEN_ENABLED", "PLAYER_ENTERING_WORLD", "ZONE_CHANGED_NEW_AREA",
    "PLAYER_LEAVING_WORLD", "PLAYER_LOGOUT", "ADDON_ACTION_BLOCKED", "ADDON_ACTION_FORBIDDEN",
}
local CLEU = "COMBAT_LOG_EVENT_UNFILTERED"

local function st()
    if not S then
        S = {
            started = false, active = false, dirty = false, originals = {}, names = nil,
            pendingChunk = nil, pendingEntry = nil, keepaliveUntil = nil, pumpOn = false, pumpAcc = 0,
            tripped = false, wasInInstance = false,
            c = { applied = 0, restored = 0, eagerRestores = 0, lateLanding = 0, scopeIn = 0, errors = 0,
                keepalives = 0, landedChunks = 0 },
        }
    end
    return S
end

local function now()
    return GetTime()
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

local function loggingOn()
    if type(LoggingCombat) ~= "function" then return false end
    local v = LoggingCombat()
    return (v and v ~= 0) and true or false
end

local function inGroupInstance()
    if type(IsInInstance) ~= "function" then return false end
    local _, itype = IsInInstance()
    return itype == "raid" or itype == "party"
end

local function buildNames()
    local out = {}
    for i = 1, #R.GLOBALS do
        local n = R.GLOBALS[i]
        if type(_G[n]) == "string" then out[#out + 1] = n end
    end
    return out
end

-- restore(s): writes every captured original back. Safe to call at any time, also when clean.
local function restore(s)
    if next(s.originals) ~= nil then
        for name, v in pairs(s.originals) do _G[name] = v end
        s.originals = {}
        s.c.restored = s.c.restored + 1
    end
    s.dirty = false
    s.pendingChunk, s.pendingEntry = nil, nil
end

local function apply(s, chunk)
    if not s.names then s.names = buildNames() end
    for i = 1, #s.names do
        local n = s.names[i]
        if s.originals[n] == nil then
            local cur = _G[n]
            if type(cur) == "string" then s.originals[n] = cur end
        end
        if s.originals[n] ~= nil then _G[n] = chunk end
    end
    s.c.applied = s.c.applied + 1
    s.dirty = true
end

local function deactivate(s)
    restore(s)
    if s.active then
        s.active = false
        if s.frame then guarded("unregister cleu", function() s.frame:UnregisterEvent(CLEU) end) end
    end
end

local function activate(s)
    if s.active then return end
    s.active = true
    s.c.scopeIn = s.c.scopeIn + 1
    guarded("register cleu", function() s.frame:RegisterEvent(CLEU) end)
end

-- extendKeepalive(s, seconds): opens or extends the keepalive window and installs the expiry pump. No scope check.
local function extendKeepalive(s, seconds)
    local until_ = now() + seconds
    if not s.keepaliveUntil or until_ > s.keepaliveUntil then s.keepaliveUntil = until_ end
    if not s.pumpOn and s.frame then
        s.pumpOn, s.pumpAcc = true, 0
        s.frame:SetScript("OnUpdate", R.pump)
    end
end

-- scopeOk(s, t) -> inScope, standDown
local function scopeOk(s, t)
    if WowLogsEnrich.Coexist.shouldStandDown() then return false, true end
    if not loggingOn() then return false end
    if s.keepaliveUntil and t < s.keepaliveUntil then return true end
    return inGroupInstance()
end

-- R.update(): re-evaluates the scope. Called from the scope events, from every failed cast while active and from
-- the keepalive pump.
function R.update()
    local s = S
    if not s or not s.started then return end
    local t = now()
    -- Leaving a raid/party instance with data queued: keep the relay up a little longer (set before scopeOk so the
    -- window counts at once; no R.update recursion).
    local inInst = inGroupInstance()
    if s.wasInInstance and not inInst and WowLogsEnrich.Queue.size() > 0 and not WowLogsEnrich.Coexist.shouldStandDown() then
        extendKeepalive(s, R.LEAVE_KEEPALIVE_SEC)
        s.c.leaveKeepalives = (s.c.leaveKeepalives or 0) + 1
    end
    s.wasInInstance = inInst
    local ok, stand = scopeOk(s, t)
    if stand then
        deactivate(s)
        if R.hooks.onStandDown then guarded("onStandDown", R.hooks.onStandDown) end
        return
    end
    if not ok then
        deactivate(s)
        return
    end
    activate(s)
end

-- A failed cast. failedType is the fail reason the client wrote into this log line.
local function onFail(s, failedType)
    R.update()
    if not s.active then return end
    local Q = WowLogsEnrich.Queue
    Q.evict(now())
    local pe = s.pendingEntry
    if pe and pe.dead then s.pendingChunk, s.pendingEntry = nil, nil end

    local landed = type(failedType) == "string" and sub(failedType, 1, #R.PREFIX) == R.PREFIX
    if landed then
        if s.pendingChunk and s.pendingEntry then
            local entry = s.pendingEntry
            s.pendingChunk, s.pendingEntry = nil, nil
            Q.ack(entry)
            s.c.landedChunks = s.c.landedChunks + 1
            if R.hooks.onLanded then guarded("onLanded", R.hooks.onLanded, entry.kind) end
        else
            s.c.lateLanding = s.c.lateLanding + 1   -- a chunk of ours from before a restore; nothing to advance
        end
    elseif s.pendingChunk then
        Q.noteReapply()                                -- eaten: a C-built string or a global not on the list
    end

    local head, entry = Q.peek()
    if not head then
        if s.dirty then
            restore(s)
            s.c.eagerRestores = s.c.eagerRestores + 1
        end
        return
    end
    apply(s, head)
    s.pendingChunk, s.pendingEntry = head, entry
end

-- CLEU args after (self, event): timestamp, subevent, sourceGUID, sourceName, sourceFlags, destGUID, destName,
-- destFlags, spellId, spellName, spellSchool, failedType (arg 12; B0 probe confirms the index).
local function onCleu(_, _, _, subevent, _, _, _, _, _, _, _, _, _, failedType)
    if subevent ~= "SPELL_CAST_FAILED" then return end
    local s = S
    guarded("failed cast", onFail, s, failedType)
end

local function trip(addon, func)
    local s = S
    if not s or not s.started then return end
    if type(addon) ~= "string" or lower(addon) ~= lower(R.addonName) then return end
    s.tripped = true
    s.trippedFunc = tostring(func)
    R.stop()
    if R.hooks.onTrip then guarded("onTrip", R.hooks.onTrip, addon, func) end
end

local handlers = {
    PLAYER_REGEN_DISABLED = function() R.update() end,
    PLAYER_REGEN_ENABLED = function() R.update() end,
    PLAYER_ENTERING_WORLD = function() R.update() end,
    ZONE_CHANGED_NEW_AREA = function() R.update() end,
    PLAYER_LEAVING_WORLD = function() deactivate(S) end,
    PLAYER_LOGOUT = function() deactivate(S) end,
    ADDON_ACTION_BLOCKED = trip,
    ADDON_ACTION_FORBIDDEN = trip,
}

local function onEvent(self, event, ...)
    if event == CLEU then
        onCleu(self, event, ...)
        return
    end
    local s = S
    if not s or not s.started then return end
    local h = handlers[event]
    if h then guarded(event, h, ...) end
end

-- Keepalive pump: there may be no event to end the window, so a 2 Hz OnUpdate exists only while a window is open
-- and removes itself when it lapses.
function R.pump(_, elapsed)
    local s = S
    if not s then return end
    s.pumpAcc = s.pumpAcc + elapsed
    if s.pumpAcc < R.PUMP_SEC then return end
    s.pumpAcc = 0
    if not s.keepaliveUntil or now() >= s.keepaliveUntil then
        s.keepaliveUntil = nil
        s.pumpOn = false
        if s.frame then s.frame:SetScript("OnUpdate", nil) end
        guarded("keepalive end", R.update)
    end
end

-- R.requestKeepalive([seconds]) -> true when the relay is running. Keeps the relay in scope for that long even
-- outside an instance (never with combat logging off), so a failed cast, or a click on the Send button, can
-- carry a pending chunk. Asking again only ever extends the window.
function R.requestKeepalive(seconds)
    local s = S
    if not s or not s.started then return false end
    extendKeepalive(s, seconds or R.KEEPALIVE_SEC)
    s.c.keepalives = s.c.keepalives + 1
    guarded("keepalive", R.update)
    return true
end

-- R.canCarry() -> nil when a chunk can ride a failed cast right now, else why not: "logging" | "standdown" | "off".
function R.canCarry()
    local s = S
    if not s or not s.started then return "off" end
    if WowLogsEnrich.Coexist.shouldStandDown() then return "standdown" end
    if not loggingOn() then return "logging" end
    return nil
end

-- UIErrorsFrame wrapper: hides the chunk text. Installed on start, removed on stop (unless someone else
-- wrapped on top of it, in which case it stays as a flag-checked passthrough).
local function hookErrors(s)
    local f = _G.UIErrorsFrame
    if s.errWrapper or type(f) ~= "table" or type(f.AddMessage) ~= "function" then return end
    s.errPrev = rawget(f, "AddMessage")
    local orig = f.AddMessage
    local function wrapper(self, msg, ...)
        if S and S.started and type(msg) == "string" and sub(msg, 1, #R.PREFIX) == R.PREFIX then return end
        return orig(self, msg, ...)
    end
    s.errWrapper = wrapper
    f.AddMessage = wrapper
end

local function unhookErrors(s)
    local f = _G.UIErrorsFrame
    if not s.errWrapper then return end
    if type(f) == "table" and rawget(f, "AddMessage") == s.errWrapper then f.AddMessage = s.errPrev end
    s.errWrapper = nil
end

function R.start()
    local s = st()
    if s.started then return false end
    s.started = true
    s.names = buildNames()
    if not s.frame then
        s.frame = CreateFrame("Frame")
        s.frame:SetScript("OnEvent", onEvent)
    end
    for i = 1, #EVENTS do
        local ev = EVENTS[i]
        guarded("register " .. ev, function() s.frame:RegisterEvent(ev) end)
    end
    guarded("hook errors", hookErrors, s)
    R.update()
    return true
end

-- R.stop(): restores, unregisters everything, clears scripts. Never creates state or frames.
function R.stop()
    local s = S
    if not s or not s.started then return false end
    deactivate(s)
    s.started = false
    s.keepaliveUntil, s.pumpOn, s.wasInInstance = nil, false, false
    if s.frame then
        for i = 1, #EVENTS do
            local ev = EVENTS[i]
            guarded("unregister " .. ev, function() s.frame:UnregisterEvent(ev) end)
        end
        s.frame:SetScript("OnUpdate", nil)
    end
    unhookErrors(s)
    return true
end

function R.isStarted() return S ~= nil and S.started end
function R.isActive() return S ~= nil and S.active end
function R.isDirty() return S ~= nil and S.dirty end
function R.isTripped() return S ~= nil and S.tripped end
function R.keepaliveLeft()
    if not S or not S.keepaliveUntil then return 0 end
    local left = S.keepaliveUntil - now()
    return left > 0 and left or 0
end
function R.clearTrip()
    if S then S.tripped = false end
end

-- R.reset(): stop and forget all state, including counters (tests).
function R.reset()
    R.stop()
    S = nil
end

function R.stats()
    local s = st()
    local q = WowLogsEnrich.Queue.stats()
    local out = {
        started = s.started, active = s.active, dirty = s.dirty, tripped = s.tripped,
        names = s.names and #s.names or 0, lastError = s.lastError,
        landed = q.landed, messagesLanded = q.messagesLanded, reapplied = q.reapplied,
        logging = loggingOn(), keepalive = R.keepaliveLeft() > 0,
    }
    for k, v in pairs(s.c) do out[k] = v end
    return out
end
