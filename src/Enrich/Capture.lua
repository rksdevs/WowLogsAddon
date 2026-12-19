-- WowLogsEnrich.Capture: event frame, 5 s sampler and enable/disable for records C, H and E, and the
-- record hub for L (Loadout), G (GuildScan), P (Positions), N (Pets) and D (Loot, LootShare): those modules push through Cap.pushRecord and are
-- started and stopped together with Capture, so every stand-down / taint / off path that disables Capture
-- also stops them.
-- Inert until Capture.enable() (E8.3's SetEnabled calls it): while disabled no frame exists or has a
-- script, no event is registered and no hook is installed. Disabling unregisters everything, clears the
-- OnUpdate and drops the queue. Every handler runs under pcall; errors are counted, never propagated.
-- Records are encoded at capture time (Codec.build) and pushed to Queue; nothing here touches the combat
-- log or any global string (the relay is E8.3).
-- Lua 5.1 only: no goto, no // , no bit operators. State is created on first use, nothing runs at load.

WowLogsEnrich = WowLogsEnrich or {}
WowLogsEnrich.Capture = WowLogsEnrich.Capture or {}
local Cap = WowLogsEnrich.Capture

-- Cap.hooks.onRecord(kind, record): optional observer called before encoding (tests / fixture generator).
Cap.hooks = Cap.hooks or {}
-- Cap.skipModules = true: enable/disable leave Loadout, GuildScan, Positions, Pets and Loot alone (tests of the C/H/E path).
Cap.skipModules = Cap.skipModules or false

local floor, sub = math.floor, string.sub
local S

local function st()
    if not S then
        S = { enabled = false, acc = 0, kacc = 0, mid = 0, errors = 0, encodeDrops = 0, captured = { C = 0, H = 0, E = 0, L = 0, G = 0, P = 0, N = 0, D = 0 } }
    end
    return S
end

local function clock()
    return GetTime()
end

local B36 = "0123456789abcdefghijklmnopqrstuvwxyz"
local function base36(n)
    n = floor(n)
    if n <= 0 then return "0" end
    local out = ""
    while n > 0 do
        local d = n % 36
        out = sub(B36, d + 1, d + 1) .. out
        n = floor(n / 36)
    end
    return out
end

-- sid: last 8 alphanumerics of the player GUID + base36 of time(); one per game session (a /reload
-- restarts it, and time() keeps it distinct from the previous one).
local function sessionId(s)
    if not s.sid then
        local g = UnitGUID("player") or ""
        local tail = sub((string.gsub(g, "[^0-9A-Za-z]", "")), -8)
        if tail == "" then tail = "x" end
        local t = 0
        if type(time) == "function" then t = time() or 0 end
        s.sid = tail .. base36(t)
    end
    return s.sid
end

local function nextMid(s)
    s.mid = s.mid + 1
    return base36(s.mid)
end

local function guarded(label, fn, ...)
    local ok, err = pcall(fn, ...)
    if not ok then
        local s = st()
        s.errors = s.errors + 1
        s.lastError = label .. ": " .. sub(tostring(err), 1, 200)
    end
    return ok
end

-- Cap.pushRecord(kind, record [, opts]) -> true when encoded and queued. Too-large and encoder failures are
-- counted as encodeDrops. opts.key replaces an unsent message of the same lane and key (Queue.push); opts.maxChunks
-- refuses (false, "chunks", n, not counted as a drop) a message that needs more chunks, so the caller can split it.
function Cap.pushRecord(kind, record, opts)
    local s = st()
    local E = WowLogsEnrich
    if not record.wallMs then record.wallMs = E.WallClock.ms() end
    if Cap.hooks.onRecord then guarded("onRecord", Cap.hooks.onRecord, kind, record) end
    local chunks, err = E.Codec.build(sessionId(s), nextMid(s), record)
    if not chunks then
        s.encodeDrops = s.encodeDrops + 1
        s.lastEncodeError = err
        return false
    end
    if opts and opts.maxChunks and #chunks > opts.maxChunks then return false, "chunks", #chunks end
    local now = clock()
    E.Queue.evict(now)
    E.Queue.push(kind, chunks, now, opts and opts.key)
    s.captured[kind] = (s.captured[kind] or 0) + 1
    -- a boss record (E) or drops (D) may be the last thing of the night: keep the relay awake for a while and let the
    -- main window's Send button count it (nothing is ever opened by itself)
    if (kind == "E" or kind == "D") and E.Drain then guarded("send button", E.Drain.onEnqueue, kind) end
    return true
end

-- Cap.emitContext(force): C when in a raid/party instance and (changed or older than the dedupe window).
function Cap.emitContext(force)
    local Ctx = WowLogsEnrich.Context
    local rec = Ctx.snapshot()
    if not rec then return false end
    if not Ctx.shouldEmit(rec, clock(), force) then return false end
    return Cap.pushRecord("C", rec)
end

local function wall()
    return WowLogsEnrich.WallClock.ms()
end

local KILL_TICK_SEC = 0.5

local refreshTicker

-- One OnUpdate serves the 5 s sampler (only while an attempt is active) and the Phase K settle reads (only
-- while one is due); it is installed only while either is needed and removed when neither is.
local function onUpdate(_, elapsed)
    local s = S
    local N, K = WowLogsEnrich.Encounter, WowLogsEnrich.Kill
    s.kacc = s.kacc + elapsed
    if s.kacc >= KILL_TICK_SEC then
        s.kacc = 0
        if K.pending() then guarded("settle", function() K.tick(clock(), wall()) end) end
    end
    if N.isActive() then
        s.acc = s.acc + elapsed
        if s.acc >= N.SAMPLE_SEC then
            s.acc = 0
            guarded("sample", function() N.sample(clock(), wall()) end)
        end
    end
    refreshTicker()
end

local function setFaction(s, on)
    if s.factionOn == on or not s.frame then return end
    s.factionOn = on
    -- UNIT_FACTION on boss tokens: PROBE-DEPENDENT (does the server fire it when a boss turns friendly?).
    if on then
        guarded("register UNIT_FACTION", function() s.frame:RegisterEvent("UNIT_FACTION") end)
    else
        guarded("unregister UNIT_FACTION", function() s.frame:UnregisterEvent("UNIT_FACTION") end)
    end
end

-- Installs / removes the OnUpdate and the dynamic UNIT_FACTION registration to match the state.
function refreshTicker()
    local s = S
    if not s or not s.frame or not s.enabled then return end
    local N, K = WowLogsEnrich.Encounter, WowLogsEnrich.Kill
    local want = N.isActive() or K.pending()
    if want and not s.ticking then
        s.acc, s.kacc = 0, 0
        s.ticking = true
        s.frame:SetScript("OnUpdate", onUpdate)
    elseif not want and s.ticking then
        s.ticking = false
        s.frame:SetScript("OnUpdate", nil)
    end
    setFaction(s, (N.isActive() and K.forNpc(N.currentNpc()) ~= nil) or K.pending())
end

local function wire()
    local h = WowLogsEnrich.Encounter.hooks
    h.onStart = function() Cap.emitContext(true) end
    h.onActive = function(on)
        if on and S then S.acc = 0 end
        refreshTicker()
        local P = WowLogsEnrich.Positions
        if P and P.onEncounter then guarded("positions", P.onEncounter, on) end
    end
    local k = WowLogsEnrich.Kill.hooks
    k.onAmend = function(rec) Cap.pushRecord("E", rec) end
    k.onChange = refreshTicker
    h.onSample = function(units, wallMs)
        Cap.pushRecord("H", { v = 1, t = "H", wallMs = wallMs, obs = UnitGUID("player"), u = units })
    end
    h.onEnd = function(rec) Cap.pushRecord("E", rec) end
end

local handlers = {
    PLAYER_ENTERING_WORLD = function()
        WowLogsEnrich.Encounter.onZoneOut(clock(), wall())
        WowLogsEnrich.Encounter.abandon()
        WowLogsEnrich.Kill.clear()
        refreshTicker()
        Cap.emitContext(false)
    end,
    ZONE_CHANGED_NEW_AREA = function()
        WowLogsEnrich.Kill.zoneCheck()
        Cap.emitContext(false)
    end,
    PLAYER_DIFFICULTY_CHANGED = function() Cap.emitContext(false) end,
    INSTANCE_ENCOUNTER_ENGAGE_UNIT = function() WowLogsEnrich.Encounter.onEngageUnit(clock(), wall()) end,
    PLAYER_REGEN_DISABLED = function() WowLogsEnrich.Encounter.onCombatStart(clock(), wall()) end,
    PLAYER_REGEN_ENABLED = function() WowLogsEnrich.Encounter.onCombatEnd(clock(), wall()) end,
    CHAT_MSG_MONSTER_YELL = function(msg, speaker)
        if type(msg) ~= "string" then return end
        local N = WowLogsEnrich.Encounter
        if N.isActive() then
            N.onYell(msg, clock(), wall(), speaker)
        else
            WowLogsEnrich.Kill.onYell(msg, speaker, clock(), wall())
        end
    end,
    -- Rare event. Kill.onLoot returns at once unless a Phase K boss attempt ended in the last 10 minutes; Loot.onWindow
    -- (record D) returns at once unless Loot is running. Each is guarded on its own, so one cannot take the other down.
    LOOT_OPENED = function()
        guarded("kill loot", function() WowLogsEnrich.Kill.onLoot(clock(), wall()) end)
        local Lt = WowLogsEnrich.Loot
        if Lt and Lt.onWindow then guarded("loot window", Lt.onWindow) end
    end,
    PLAYER_TARGET_CHANGED = function()
        local N = WowLogsEnrich.Encounter
        if not N.isActive() and UnitAffectingCombat("player") then N.onTargetChange(clock(), wall()) end
    end,
    PLAYER_FOCUS_CHANGED = function()
        local N = WowLogsEnrich.Encounter
        if not N.isActive() and UnitAffectingCombat("player") then N.onTargetChange(clock(), wall()) end
    end,
}
Cap.handlers = handlers

-- Events registered only while needed (see refreshTicker); dispatched like the static ones.
local dynamic = {
    UNIT_FACTION = function(unit) WowLogsEnrich.Kill.onFaction(unit, clock(), wall()) end,
}

-- Cap.dispatch(event, ...): every handler under its own pcall; ignored while disabled.
function Cap.dispatch(event, ...)
    if not S or not S.enabled then return false end
    local h = handlers[event] or dynamic[event]
    if not h then return false end
    return guarded(event, h, ...)
end

local function onEvent(_, event, ...)
    Cap.dispatch(event, ...)
end

-- DBM callbacks cannot be unregistered, so they are registered at most once (first enable) and the
-- callback checks the enabled flag. No-op without DBM or without DBM:RegisterCallback.
local function hookDbm(s)
    if s.dbmHooked then return end
    s.dbmHooked = true
    local dbm = _G.DBM
    if type(dbm) ~= "table" or type(dbm.RegisterCallback) ~= "function" then return end
    local function cb(kind)
        return function()
            if S and S.enabled then guarded("dbm", function() WowLogsEnrich.Encounter.onDbm(kind, clock(), wall()) end) end
        end
    end
    guarded("dbm register", function()
        dbm:RegisterCallback("kill", cb("kill"))
        dbm:RegisterCallback("wipe", cb("wipe"))
    end)
end

-- Modules that push L, G, P, N and D records; started after Capture, stopped before it.
local MODULES = { "Loadout", "GuildScan", "Positions", "Pets", "Loot", "LootShare" }

function Cap.isEnabled()
    return S ~= nil and S.enabled
end

function Cap.enable()
    local s = st()
    if s.enabled then return false end
    s.enabled = true
    wire()
    if not s.frame then
        s.frame = CreateFrame("Frame")
        s.frame:SetScript("OnEvent", onEvent)
    end
    for event in pairs(handlers) do
        guarded("register " .. event, function() s.frame:RegisterEvent(event) end)
    end
    hookDbm(s)
    -- BigWigs: TODO. No cheap, verified hook on 3.3.5a (callback names and arguments differ between BigWigs
    -- builds); BIGWIGS_KILL / BIGWIGS_WIPE stay unsent until the probe run confirms one. Do not guess an API.
    guarded("initial context", Cap.emitContext, false)
    for _, name in ipairs(MODULES) do
        local m = (not Cap.skipModules) and WowLogsEnrich[name]
        if m and m.start then guarded("start " .. name, m.start) end
    end
    return true
end

function Cap.disable()
    if not S or not S.enabled then return false end
    S.enabled = false
    for _, name in ipairs(MODULES) do
        local m = WowLogsEnrich[name]
        if m and m.stop then guarded("stop " .. name, m.stop) end
    end
    if S.frame then
        for event in pairs(handlers) do
            guarded("unregister " .. event, function() S.frame:UnregisterEvent(event) end)
        end
        S.frame:SetScript("OnUpdate", nil)
        if S.factionOn then guarded("unregister UNIT_FACTION", function() S.frame:UnregisterEvent("UNIT_FACTION") end) end
    end
    S.ticking, S.factionOn = false, false
    if WowLogsEnrich.Drain then guarded("stop drain", WowLogsEnrich.Drain.stop) end
    WowLogsEnrich.Kill.clear()
    WowLogsEnrich.Encounter.abandon()
    WowLogsEnrich.Queue.clear()
    WowLogsEnrich.Context.reset()
    return true
end

-- Cap.reset(): disable and forget all state, including counters and the frame reference (tests).
function Cap.reset()
    Cap.disable()
    S = nil
end

function Cap.stats()
    local s = st()
    return {
        enabled = s.enabled, active = WowLogsEnrich.Encounter.isActive(),
        captured = { C = s.captured.C, H = s.captured.H, E = s.captured.E, L = s.captured.L, G = s.captured.G, P = s.captured.P, N = s.captured.N, D = s.captured.D },
        errors = s.errors, lastError = s.lastError, kill = WowLogsEnrich.Kill.stats(),
        encodeDrops = s.encodeDrops, lastEncodeError = s.lastEncodeError,
        queue = WowLogsEnrich.Queue.stats(),
    }
end
