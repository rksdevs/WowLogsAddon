-- WowLogsEnrich.Encounter: boss engagement tracking for record H (boss HP samples) and record E
-- (encounter end with signals). Pure logic over the unit API; Capture wires the events, the 5 s sampler
-- and the hooks below. No CLEU parsing, no timers of its own.
--
-- Engaged = INSTANCE_ENCOUNTER_ENGAGE_UNIT fired (valid for 10 s) AND at least one of boss1..boss4 exists
-- AND the player is in combat, inside a raid/party instance. Fallback when no boss1..4 token exists
-- (PROBE-DEPENDENT: which Ulduar/ICC bosses expose them): target/focus whose UnitClassification is
-- "worldboss" and that is in combat (mirrors ALC's worldboss filter). Raw hp/max are sent, never percentages.
-- An attempt ends once: ALL_DEAD (every tracked unit dead), PLAYER_REGEN_ENABLED (OUT_OF_COMBAT; deferred
-- while the player is dead/ghost and a boss is still fighting), DBM kill/wipe, or a 30 min safety stop.
-- Signal names are the decoder's allow-list; each is {n, ms, g?, npc?}, at most 16, sorted by time.
-- Lua 5.1 only: no goto, no // , no bit operators. State is created on first use, nothing runs at load.

WowLogsEnrich = WowLogsEnrich or {}
WowLogsEnrich.Encounter = WowLogsEnrich.Encounter or {}
local N = WowLogsEnrich.Encounter

local floor, sub, upper = math.floor, string.sub, string.upper

N.TOKENS = { "boss1", "boss2", "boss3", "boss4" }
N.FALLBACK = { "target", "focus" }
N.SAMPLE_SEC = 5
N.MAX_UNITS = 8
N.MAX_SIGNALS = 16
N.ENGAGE_VALID_SEC = 10
N.MAX_ATTEMPT_SEC = 1800
N.REPULL_GUARD_SEC = 15
N.TERMINAL = { ALL_DEAD = true, OUT_OF_COMBAT = true, DBM_KILL = true, DBM_WIPE = true }
-- Exact yell text -> npc id (number) or true. Keys are the text alone or speaker, a newline, text (Kill.yellKey);
-- Kill.lua fills the speaker-qualified stock AzerothCore enUS texts of the five Phase K bosses at load (FM S2 /
-- Warmane text to be confirmed by the probe). Capture-time cost is two table lookups per CHAT_MSG_MONSTER_YELL
-- while engaged. WIPE_YELLS holds wipe/enrage texts (Algalon "You are out of time.").
N.DEFEAT_YELLS = N.DEFEAT_YELLS or {}
N.WIPE_YELLS = N.WIPE_YELLS or {}
-- Set by Capture: onStart(wallMs), onActive(bool), onSample(units, wallMs), onEnd(record).
N.hooks = N.hooks or {}

local S, sess

local function newAttempt()
    return { active = false, tracked = {}, sig = {}, sigSeen = {}, deadWait = false }
end

local function st()
    if not S then S = newAttempt() end
    return S
end

local function ses()
    if not sess then sess = { ps = 0 } end
    return sess
end

-- N.reset(): drops the attempt state (the pull serial survives). N.resetAll(): everything.
function N.reset() S = nil end
function N.resetAll()
    S = nil
    sess = nil
end

function N.isActive() return S ~= nil and S.active end

-- N.pullInfo() -> pull serial, start wall ms of the active attempt (nil, nil when idle). Same identity as the E record.
function N.pullInfo()
    if S and S.active then return S.ps, S.startMs end
    return nil, nil
end

-- Creature entry of the active attempt's primary boss (nil when idle).
function N.currentNpc()
    if S and S.active and S.primary then return S.primary.npc end
    return nil
end

-- Instance size fields of record E: mp = GetInstanceInfo max players, rn = raid roster count (decoder 0..40).
local function clampCount(n)
    if type(n) ~= "number" or n ~= n or n < 0 or n > 40 then return nil end
    return floor(n)
end

local function sizeFields()
    local _, _, _, _, maxPl = GetInstanceInfo()
    local rn
    if type(GetNumRaidMembers) == "function" then rn = GetNumRaidMembers() end
    return clampCount(maxPl), clampCount(rn)
end

-- Creature entry from a GUID: 3.3.5a "0xF130<6 hex entry><6 hex>" (README example 0xF130008063... = 32867)
-- or the later "Creature-0-1-2-3-<entry>-<spawn>" form.
function N.npcFromGuid(g)
    if type(g) ~= "string" then return nil end
    local hi = upper(sub(g, 1, 6))
    if hi == "0XF130" or hi == "0XF150" then
        return tonumber(sub(g, 7, 12), 16)
    end
    local npc = string.match(g, "^%a+%-[0-9]+%-[0-9]+%-[0-9]+%-[0-9]+%-([0-9]+)%-")
    if npc then return tonumber(npc) end
    return nil
end

local function permille(hp, max)
    if not max or max <= 0 then return nil end
    -- 1000.0: float on purpose (the 32-bit-integer test VM would wrap hp * 1000 for raid-boss pools)
    local p = floor(hp * 1000.0 / max + 0.5)
    if p < 0 then p = 0 end
    if p > 1000 then p = 1000 end
    return p
end

local function entry(tok, boss)
    if not UnitExists(tok) then return nil end
    local g = UnitGUID(tok)
    if not g then return nil end
    local hp, max = UnitHealth(tok) or 0, UnitHealthMax(tok) or 0
    local dead = (UnitIsDead(tok) and true) or false
    if not dead and max > 0 and hp <= 0 then dead = true end
    return {
        token = tok, g = g, hp = hp, max = max, dead = dead, boss = boss,
        friendly = (UnitIsFriend("player", tok) and true) or false,
        combat = (UnitAffectingCombat(tok) and true) or false,
        name = UnitName(tok),
    }
end

-- Every exposed boss token, else (fallback) worldboss target/focus that is in combat or already tracked.
local function readEntries(tracked)
    local list, seen = {}, {}
    for i = 1, #N.TOKENS do
        local e = entry(N.TOKENS[i], true)
        if e and not seen[e.g] then
            seen[e.g] = true
            list[#list + 1] = e
        end
    end
    if #list == 0 then
        for i = 1, #N.FALLBACK do
            local tok = N.FALLBACK[i]
            if UnitExists(tok) and UnitClassification(tok) == "worldboss" then
                local e = entry(tok, false)
                if e and not seen[e.g] and (e.combat or (tracked and tracked[e.g])) then
                    seen[e.g] = true
                    list[#list + 1] = e
                end
            end
        end
    end
    return list
end

-- N.addSignal(name, ms [, g [, npc]]): used by the handlers above; public for tests.
local function addSignal(name, ms, g, npc)
    local s = st()
    local key = name .. "#" .. (g or "")
    if s.sigSeen[key] then return false end
    local list = s.sig
    if #list >= N.MAX_SIGNALS then
        -- full: only a terminal signal may displace the oldest non-terminal one
        if not N.TERMINAL[name] then return false end
        local at
        for i = 1, #list do
            if not N.TERMINAL[list[i].n] then
                at = i
                break
            end
        end
        if not at then return false end
        table.remove(list, at)
    end
    s.sigSeen[key] = true
    list[#list + 1] = { n = name, ms = ms, g = g, npc = npc }
    return true
end

N.addSignal = function(...) return addSignal(...) end

-- Phase K bosses: only the boss's own npc may raise TURNED_FRIENDLY (Freya's elders, Mimiron's vehicles flip).
local function friendlyOk(g)
    local K = WowLogsEnrich.Kill
    if not K then return true end
    return K.friendlyAllowed(S and S.primary and S.primary.npc, g)
end

-- Updates tracking from fresh entries. Returns the live H units (alive, max > 0, <= MAX_UNITS) and
-- whether every tracked unit is dead.
local function process(entries, wall)
    local s = st()
    local live = {}
    for i = 1, #entries do
        local e = entries[i]
        local t = s.tracked[e.g]
        if not t then
            s.tracked[e.g] = { dead = e.dead, friendly = e.friendly }
            s.count = (s.count or 0) + 1
        else
            if e.friendly and not t.friendly and not e.dead and friendlyOk(e.g) then
                addSignal("TURNED_FRIENDLY", wall, e.g, N.npcFromGuid(e.g))
            end
            t.friendly = e.friendly
            t.dead = e.dead
        end
        if s.primary and e.g == s.primary.g then
            local p = permille(e.hp, e.max)
            if p then s.hpPm = p end
        end
        if not e.dead and e.max > 0 and #live < N.MAX_UNITS then
            live[#live + 1] = { g = e.g, hp = floor(e.hp), max = floor(e.max) }
        end
    end
    local allDead = (s.count or 0) > 0
    for _, t in pairs(s.tracked) do
        if not t.dead then
            allDead = false
            break
        end
    end
    return live, allDead
end

local function anyInCombat(entries, tracked)
    for i = 1, #entries do
        local e = entries[i]
        if tracked[e.g] and not e.dead and e.combat then return true end
    end
    return false
end

local function sortedSignals(list)
    local out = {}
    for i = 1, #list do
        local item, j = list[i], #out
        -- stable insertion sort by ms
        while j >= 1 and out[j].ms > item.ms do
            out[j + 1] = out[j]
            j = j - 1
        end
        out[j + 1] = item
    end
    return out
end

local function finish(now, wall)
    local s = st()
    local ss = ses()
    local p = s.primary
    -- Phase K bosses: settle read at the end, so its signals are part of this record (later reads amend).
    local K = WowLogsEnrich.Kill
    local kdef = K and K.forNpc(p.npc)
    local seenG
    if kdef then seenG = K.readAtEnd(kdef, s.tracked, wall, addSignal) end
    local mp, rn = sizeFields()
    local rec = {
        v = 1, t = "E", wallMs = wall,
        obs = UnitGUID("player"),
        mp = mp, rn = rn,
        startMs = s.startMs,
        g = p.g, npc = p.npc, name = p.name,
        hpPm = s.hpPm,
        hm = false, -- hard mode: only ever set from a probe-confirmed signal; none exists yet
        ps = s.ps,
        sig = sortedSignals(s.sig),
    }
    ss.lastEndGuid, ss.lastEndAt = p.g, now
    N.reset()
    local h = N.hooks
    if h.onActive then h.onActive(false) end
    if h.onEnd then h.onEnd(rec) end
    if kdef then K.begin(kdef, rec, now, wall, seenG) end
    return true
end

-- Starts an attempt if the engaged conditions hold. viaEngage: called from the ENGAGE_UNIT event.
function N.tryStart(now, wall, viaEngage)
    local s = st()
    if s.active then return false end
    local itype = WowLogsEnrich.Context.instanceType()
    if not itype then return false end
    if not UnitAffectingCombat("player") then return false end
    local entries = readEntries(nil)
    local first
    for i = 1, #entries do
        if not entries[i].dead then
            first = entries[i]
            break
        end
    end
    if not first then return false end
    if first.boss then
        -- boss1..4 exposed: the engage event is the authority
        if not (s.engageAt and now - s.engageAt <= N.ENGAGE_VALID_SEC) then return false end
    else
        local ss = ses()
        if ss.lastEndGuid == first.g and ss.lastEndAt and now - ss.lastEndAt < N.REPULL_GUARD_SEC then return false end
        if not first.combat then return false end
    end
    local ss = ses()
    ss.ps = ss.ps + 1
    s.active = true
    s.ps = ss.ps
    s.startGet, s.startMs = now, wall
    s.primary = { g = first.g, npc = N.npcFromGuid(first.g), name = first.name }
    s.engageAt = nil
    do
        local K = WowLogsEnrich.Kill
        if K then K.onPull(s.primary.npc) end
    end
    if first.boss then
        for i = 1, #entries do
            if entries[i].boss then addSignal("ENGAGE_UNIT", wall, entries[i].g, N.npcFromGuid(entries[i].g)) end
        end
    end
    local live = process(entries, wall)
    local h = N.hooks
    if h.onStart then h.onStart(wall) end
    if h.onActive then h.onActive(true) end
    if #live > 0 and h.onSample then h.onSample(live, wall) end
    return true
end

-- INSTANCE_ENCOUNTER_ENGAGE_UNIT
function N.onEngageUnit(now, wall)
    local s = st()
    s.engageAt = now
    if not s.active then return N.tryStart(now, wall, true) end
    local entries = readEntries(s.tracked)
    for i = 1, #entries do
        if entries[i].boss then addSignal("ENGAGE_UNIT", wall, entries[i].g, N.npcFromGuid(entries[i].g)) end
    end
    process(entries, wall)
    return true
end

-- PLAYER_REGEN_DISABLED
function N.onCombatStart(now, wall)
    local s = st()
    if s.active then
        s.deadWait = false
        return false
    end
    return N.tryStart(now, wall, false)
end

-- PLAYER_TARGET_CHANGED / PLAYER_FOCUS_CHANGED: the worldboss fallback needs a trigger without a ticker.
function N.onTargetChange(now, wall)
    local s = st()
    if s.active then return false end
    return N.tryStart(now, wall, false)
end

-- Sampler tick (Capture calls it every SAMPLE_SEC while active).
function N.sample(now, wall)
    local s = st()
    if not s.active then return false end
    if now - s.startGet > N.MAX_ATTEMPT_SEC then
        addSignal("OUT_OF_COMBAT", wall)
        return finish(now, wall)
    end
    local entries = readEntries(s.tracked)
    local live, allDead = process(entries, wall)
    if allDead then
        addSignal("ALL_DEAD", wall)
        return finish(now, wall)
    end
    if s.deadWait then
        if not anyInCombat(entries, s.tracked) then
            addSignal("OUT_OF_COMBAT", wall)
            return finish(now, wall)
        end
    elseif not UnitAffectingCombat("player") then
        -- a missed PLAYER_REGEN_ENABLED must not leave the sampler running
        return N.onCombatEnd(now, wall)
    end
    local h = N.hooks
    if #live > 0 and h.onSample then h.onSample(live, wall) end
    return true
end

-- PLAYER_REGEN_ENABLED
function N.onCombatEnd(now, wall)
    local s = st()
    if not s.active then
        s.engageAt = nil
        return false
    end
    local entries = readEntries(s.tracked)
    local _, allDead = process(entries, wall)
    if allDead then addSignal("ALL_DEAD", wall) end
    if not allDead and UnitIsDeadOrGhost("player") and anyInCombat(entries, s.tracked) then
        s.deadWait = true -- the raid is still fighting without us: keep sampling until the boss resets or dies
        return true
    end
    addSignal("OUT_OF_COMBAT", wall)
    return finish(now, wall)
end

-- CHAT_MSG_MONSTER_YELL (msg, speaker)
function N.onYell(msg, now, wall, speaker)
    local s = S
    if not s or not s.active then return false end
    local key = (speaker or "") .. "\n" .. msg
    local hit = false
    local v = N.DEFEAT_YELLS[key] or N.DEFEAT_YELLS[msg]
    if v then
        addSignal("DEFEAT_YELL", wall, nil, type(v) == "number" and v or nil)
        hit = true
    end
    local w = N.WIPE_YELLS[key] or N.WIPE_YELLS[msg]
    if w then
        addSignal("WIPE_YELL", wall, nil, type(w) == "number" and w or nil)
        hit = true
    end
    if not hit then
        local K = WowLogsEnrich.Kill
        if K and K.forNpc(s.primary and s.primary.npc) then K.noteYell(speaker, msg) end
    end
    return hit
end

-- DBM "kill" / "wipe" callbacks.
function N.onDbm(kind, now, wall)
    local s = S
    if not s or not s.active then return false end
    addSignal(kind == "kill" and "DBM_KILL" or "DBM_WIPE", wall)
    return finish(now, wall)
end

-- PLAYER_ENTERING_WORLD while an attempt is running. The logger died and is waiting for the boss to reset
-- (deadWait) and now releases to a graveyard outside the instance: that wipe still gets its E (OUT_OF_COMBAT,
-- last boss health), because the loading screen would otherwise drop it and most wipes end that way.
-- Any other loading screen mid-fight is still a silent drop (N.abandon): the fight state is unknowable.
function N.onZoneOut(now, wall)
    local s = S
    if not s or not s.active or not s.deadWait then return false end
    addSignal("OUT_OF_COMBAT", wall)
    return finish(now, wall)
end

-- Silent drop (zoning, disable): no E is emitted.
function N.abandon()
    local was = N.isActive()
    N.reset()
    if was and N.hooks.onActive then N.hooks.onActive(false) end
    return was
end
