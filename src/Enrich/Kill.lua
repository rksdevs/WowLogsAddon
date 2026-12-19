-- WowLogsEnrich.Kill: Phase K kill/wipe evidence for five Ulduar bosses (Hodir, Thorim, Freya, Mimiron,
-- Algalon). Data tables (npc allow-lists, stock enUS yells, chest names) plus three late-evidence paths that
-- Encounter/Capture wire in:
--   1. settle reads at attempt end (inside Encounter.finish, so they go into the E record), +3 s and +10 s
--      (amendment E records): TURNED_FRIENDLY / BOSS_UNATTACKABLE / BOSS_GONE from boss1..4 (fallback target/
--      focus) restricted to the boss's npc allow-list;
--   2. a "closing" state for CLOSING_SEC after the attempt: a stock yell that arrives after the E went out
--      (Algalon's outro) and LOOT_OPENED with a matching chest name become amendment E records
--      (same obs/ps/g/startMs as the original, later wallMs, only the late signals);
--   3. UNIT_FACTION on boss tokens (faster flip). PROBE-DEPENDENT: it only helps if the server actually
--      fires UNIT_FACTION for the boss when it turns friendly; registered by Capture only while an attempt of
--      these bosses is active or a settle is pending.
-- No timer of its own: Capture's one OnUpdate calls K.tick while K.pending() (a settle read is due). The
-- closing state needs no timer (expiry is checked lazily on the next event). Nothing runs at load except
-- filling the yell tables. Lua 5.1 only: no goto, no // , no bit operators.
--
-- Sources (AzerothCore db_world, stock enUS; Freemode S2 / Warmane text and names are to be confirmed by the
-- probe run, see the kill-night section of docs/probe-runsheet.md):
--   creature_text.sql: 32845 group 4 (Hodir SAY_DEATH), 32865 group 9 (Thorim SAY_DEATH), 32906 group 3
--   (Freya SAY_DEATH), 33350 group 13 (Mimiron SAY_V07TRON_DEATH), 32871 group 12 (Algalon OUTRO_1) and
--   group 9 (SAY_ALGALON_ASCEND).
--   gameobject_template.sql names: "Cache of Winter" (194307/194308), "Rare Cache of Winter" (194200/194201),
--   "Cache of Storms" (194312-194315, hard mode has the same name), "Freya's Gift" (194324-194331, all
--   variants), "Cache of Innovation" (194789, 194956-194958, hard mode same name), "Gift of the Observer"
--   (194821/194822).
--   creature_template.sql: difficulty_entry_1 of 32845/32865/32871/32906 is 32846/33147/33070/33360 and of the
--   Mimiron vehicles 33432/33651/33670 is 34106/34108/34109. GUIDs normally carry the base entry; the
--   difficulty entries are allowed too in case the client GUID shows them (probe).

WowLogsEnrich = WowLogsEnrich or {}
WowLogsEnrich.Kill = WowLogsEnrich.Kill or {}
local K = WowLogsEnrich.Kill

K.SETTLE_SEC = { 3, 10 }
K.CLOSING_SEC = 600
K.TOKENS = { "boss1", "boss2", "boss3", "boss4" }
K.FALLBACK = { "target", "focus" }
K.MAX_PROBE = 20
-- K.hooks.onAmend(record): Capture pushes the amendment E. K.hooks.onChange(): Capture re-evaluates its ticker.
K.hooks = K.hooks or {}

local sub, upper, gsub = string.sub, string.upper, string.gsub

local function setOf(list)
    local t = {}
    for i = 1, #list do t[list[i]] = true end
    return t
end

-- key = base npc entry. allow = every npc entry that may count for the boss (never Freya's elders nor
-- Mimiron's vehicles). chests = exact enUS gameobject names.
K.BOSSES = {
    [32845] = { key = 32845, name = "Hodir", speaker = "Hodir", allow = { 32845, 32846 },
        chests = { "Cache of Winter", "Rare Cache of Winter" } },
    [32865] = { key = 32865, name = "Thorim", speaker = "Thorim", allow = { 32865, 33147 },
        chests = { "Cache of Storms" } },
    [32906] = { key = 32906, name = "Freya", speaker = "Freya", allow = { 32906, 33360 },
        chests = { "Freya's Gift" } },
    [33350] = { key = 33350, name = "Mimiron", speaker = "Mimiron", allow = { 33350 },
        chests = { "Cache of Innovation" } },
    [32871] = { key = 32871, name = "Algalon", speaker = "Algalon the Observer", allow = { 32871, 33070 },
        chests = { "Gift of the Observer" } },
}
-- Mimiron's three vehicles (and their difficulty entries): their presence starts a Mimiron attempt but they
-- never count for a friendly / unattackable / gone read.
K.ALIAS = { [33432] = 33350, [33651] = 33350, [33670] = 33350, [34106] = 33350, [34108] = 33350, [34109] = 33350 }

local KEY_BY_NPC = {}
K.SPEAKERS = {}
for key, def in pairs(K.BOSSES) do
    def.allowSet = setOf(def.allow)
    def.chestSet = setOf(def.chests)
    for i = 1, #def.allow do KEY_BY_NPC[def.allow[i]] = key end
    K.SPEAKERS[def.speaker] = true
end
for npc, key in pairs(K.ALIAS) do KEY_BY_NPC[npc] = key end

-- Chest gameobject entries (for GetLootSourceInfo GUIDs, if the client has that API; probe).
K.CHEST_IDS = {
    [194200] = "Rare Cache of Winter", [194201] = "Rare Cache of Winter",
    [194307] = "Cache of Winter", [194308] = "Cache of Winter",
    [194312] = "Cache of Storms", [194313] = "Cache of Storms", [194314] = "Cache of Storms", [194315] = "Cache of Storms",
    [194324] = "Freya's Gift", [194325] = "Freya's Gift", [194326] = "Freya's Gift", [194327] = "Freya's Gift",
    [194328] = "Freya's Gift", [194329] = "Freya's Gift", [194330] = "Freya's Gift", [194331] = "Freya's Gift",
    [194789] = "Cache of Innovation", [194956] = "Cache of Innovation", [194957] = "Cache of Innovation",
    [194958] = "Cache of Innovation",
    [194821] = "Gift of the Observer", [194822] = "Gift of the Observer",
}

-- {speaker, exact text, npc key}. Stock AzerothCore enUS; FM S2 / Warmane to be confirmed by the probe.
K.STOCK_DEFEAT = {
    { "Hodir", "I... I am released from his grasp... at last.", 32845 }, -- creature_text 32845 group 4
    { "Thorim", "Stay your arms! I yield!", 32865 }, -- creature_text 32865 group 9
    { "Freya", "His hold on me dissipates. I can see clearly once more. Thank you, heroes.", 32906 }, -- 32906 group 3
    { "Mimiron", "It would appear that I've made a slight miscalculation. I allowed my mind to be corrupted by the fiend in the prison, overriding my primary directive. All systems seem to be functional now. Clear.", 33350 }, -- 33350 group 13
    { "Algalon the Observer", "I have seen worlds bathed in the Makers' flames, their denizens fading without as much as a whimper. Entire planetary systems born and razed in the time that it takes your mortal hearts to beat once. Yet all throughout, my own heart devoid of emotion... of empathy. I. Have. Felt. Nothing. A million-million lives wasted. Had they all held within them your tenacity? Had they all loved life as you do?", 32871 }, -- 32871 group 12 (OUTRO_1)
}
K.STOCK_WIPE = {
    { "Algalon the Observer", "You are out of time.", 32871 }, -- creature_text 32871 group 9 (SAY_ALGALON_ASCEND)
}

function K.yellKey(speaker, msg)
    return (speaker or "") .. "\n" .. msg
end

-- Fills Encounter.DEFEAT_YELLS / WIPE_YELLS (keyed speaker + "\n" + text, value = npc key). Called at load;
-- tests that emptied the tables call it again.
function K.installStockYells()
    local N = WowLogsEnrich.Encounter
    N.DEFEAT_YELLS = N.DEFEAT_YELLS or {}
    N.WIPE_YELLS = N.WIPE_YELLS or {}
    for i = 1, #K.STOCK_DEFEAT do
        local y = K.STOCK_DEFEAT[i]
        N.DEFEAT_YELLS[K.yellKey(y[1], y[2])] = y[3]
    end
    for i = 1, #K.STOCK_WIPE do
        local y = K.STOCK_WIPE[i]
        N.WIPE_YELLS[K.yellKey(y[1], y[2])] = y[3]
    end
end

local S -- { closing = { [key] = c }, stats = {...}, mem = {...}, seenYell = {} }

local function st()
    if not S then
        S = { closing = {}, seenYell = {}, mem = {},
            stats = { settleReads = 0, amendments = 0, lootOpens = 0, lootMatched = 0, factionEvents = 0, lootSource = nil, lastLootName = nil } }
    end
    return S
end

function K.forNpc(npc)
    local key = KEY_BY_NPC[npc]
    return key and K.BOSSES[key] or nil
end

-- A TURNED_FRIENDLY flip seen by the sampler counts only for an allow-listed npc when the attempt is one of
-- these bosses (Freya's elders and Mimiron's vehicles flip too); any other attempt is unchanged.
function K.friendlyAllowed(primaryNpc, g)
    local def = K.forNpc(primaryNpc)
    if not def then return true end
    return def.allowSet[WowLogsEnrich.Encounter.npcFromGuid(g)] == true
end

-- Persistent probe notes (SavedVariables meta.enrich.killProbe when the settings table exists, else memory).
local function pdata()
    local d = _G.WowLogsAddonDB
    if type(d) == "table" and type(d.meta) == "table" and type(d.meta.enrich) == "table" then
        local e = d.meta.enrich
        if type(e.killProbe) ~= "table" then e.killProbe = {} end
        return e.killProbe
    end
    return st().mem
end

local function note(listName, text)
    local p = pdata()
    if type(p[listName]) ~= "table" then p[listName] = {} end
    local l = p[listName]
    if #l >= K.MAX_PROBE then table.remove(l, 1) end
    l[#l + 1] = text
end

-- Unmatched yell from one of the five speakers while an attempt or closing state exists: the probe keeps the
-- exact text (the stock table may differ on the server).
function K.noteYell(speaker, msg)
    if not (speaker and K.SPEAKERS[speaker]) then return false end
    local s = st()
    local key = K.yellKey(speaker, msg)
    if s.seenYell[key] then return false end
    s.seenYell[key] = true
    note("yells", speaker .. ": " .. sub(msg, 1, 400))
    return true
end

local function bool(v)
    if v then return "1" end
    return "0"
end

-- One unit read. nil when the token is empty or not one of the boss's allow-listed npcs.
local function readUnit(def, tok)
    if not UnitExists(tok) then return nil end
    local g = UnitGUID(tok)
    if not g then return nil end
    local npc = WowLogsEnrich.Encounter.npcFromGuid(g)
    if not def.allowSet[npc] then return nil end
    -- Deliberately UnitIsDead only: health is never used here (Thorim's health resets to max at his death).
    -- UnitReaction argument order is not verified on 3.3.5a; it is recorded for the probe, never decided on.
    local react
    if type(UnitReaction) == "function" then react = UnitReaction("player", tok) end
    return {
        token = tok, g = g, npc = npc,
        dead = (UnitIsDead(tok) and true) or false,
        friend = (UnitIsFriend("player", tok) and true) or false,
        attackable = (UnitCanAttack("player", tok) and true) or false,
        reaction = react,
        combat = (UnitAffectingCombat(tok) and true) or false,
        hp = UnitHealth(tok) or 0, max = UnitHealthMax(tok) or 0,
    }
end

-- Boss tokens first; target/focus only when no boss token showed the boss. Distinct GUIDs.
local function readAll(def)
    local list, seen = {}, {}
    for i = 1, #K.TOKENS do
        local r = readUnit(def, K.TOKENS[i])
        if r and not seen[r.g] then
            seen[r.g] = true
            list[#list + 1] = r
        end
    end
    if #list == 0 then
        for i = 1, #K.FALLBACK do
            local r = readUnit(def, K.FALLBACK[i])
            if r and not seen[r.g] then
                seen[r.g] = true
                list[#list + 1] = r
            end
        end
    end
    return list
end

local function describe(def, tag, r)
    return def.name .. " " .. tag .. " tok=" .. r.token .. " npc=" .. tostring(r.npc) .. " friend=" .. bool(r.friend)
        .. " atk=" .. bool(r.attackable) .. " react=" .. tostring(r.reaction) .. " dead=" .. bool(r.dead)
        .. " combat=" .. bool(r.combat) .. " hp=" .. tostring(r.hp) .. "/" .. tostring(r.max)
end

-- Signals of one set of reads. add(name, ms, g, npc) records (and dedupes). seenG: a boss GUID known to have
-- been present earlier; absent now = BOSS_GONE.
local function signalsFrom(def, reads, wall, add, seenG, tag)
    local newSeen = seenG
    for i = 1, #reads do
        local r = reads[i]
        newSeen = r.g
        S.stats.settleReads = S.stats.settleReads + 1
        note("reads", describe(def, tag, r))
        if r.friend and not r.dead then add("TURNED_FRIENDLY", wall, r.g, r.npc) end
        if not r.attackable and not r.dead then add("BOSS_UNATTACKABLE", wall, r.g, r.npc) end
    end
    if #reads == 0 and seenG then
        add("BOSS_GONE", wall, seenG, WowLogsEnrich.Encounter.npcFromGuid(seenG))
    end
    return newSeen
end

-- Read at attempt end (called by Encounter.finish before the E record is built). tracked = the attempt's
-- tracked GUID table. Returns the last allow-listed boss GUID seen, for K.begin.
function K.readAtEnd(def, tracked, wall, add)
    st()
    local seen
    for g in pairs(tracked) do
        if def.allowSet[WowLogsEnrich.Encounter.npcFromGuid(g)] then seen = g end
    end
    return signalsFrom(def, readAll(def), wall, add, seen, "t0")
end

local function changed()
    if K.hooks.onChange then K.hooks.onChange() end
end

-- Called after the E record went out. rec = that record, seenG from readAtEnd.
function K.begin(def, rec, now, wall, seenG)
    local s = st()
    local sent = {}
    for i = 1, #rec.sig do sent[rec.sig[i].n .. "#" .. (rec.sig[i].g or "")] = true end
    local due = {}
    for i = 1, #K.SETTLE_SEC do due[i] = now + K.SETTLE_SEC[i] end
    local zone
    if type(GetRealZoneText) == "function" then zone = GetRealZoneText() end
    s.closing[def.key] = { def = def, rec = rec, endGet = now, lastWall = rec.wallMs, sent = sent, due = due,
        seenG = seenG, lootDone = false, zone = zone }
    changed()
end

local function prune(now)
    local s = S
    if not s then return end
    for key, c in pairs(s.closing) do
        if now - c.endGet > K.CLOSING_SEC then s.closing[key] = nil end
    end
end

function K.pending()
    local s = S
    if not s then return false end
    for _, c in pairs(s.closing) do
        if #c.due > 0 then return true end
    end
    return false
end

-- K.closingBoss(now) -> the name of the boss whose attempt ended most recently and is still in its closing state
-- (CLOSING_SEC), or nil. Read-only: nothing is pruned or changed. Loot uses it as the container of a group-loot roll.
function K.closingBoss(now)
    local s = S
    if not s then return nil end
    local best, bestAt
    for _, c in pairs(s.closing) do
        if now - c.endGet <= K.CLOSING_SEC and (not bestAt or c.endGet > bestAt) then
            best, bestAt = c.def.name, c.endGet
        end
    end
    return best
end

function K.hasClosing()
    local s = S
    if not s then return false end
    return next(s.closing) ~= nil
end

-- Amendment E: same obs/ps/g/startMs, a wallMs after every earlier record of the attempt, only the new
-- signals. hpPm repeats the original's (MergeEncounters keeps the earliest non-negative value, so it is
-- harmless, and the Go fixture test reads hpPm from every E).
local function amend(c, sigs, wall)
    local rec = c.rec
    if wall <= c.lastWall then wall = c.lastWall + 1 end
    c.lastWall = wall
    local a = { v = 1, t = "E", wallMs = wall, obs = rec.obs, startMs = rec.startMs, g = rec.g, npc = rec.npc,
        name = rec.name, hpPm = rec.hpPm, hm = rec.hm, ps = rec.ps, mp = rec.mp, rn = rec.rn, sig = sigs }
    st().stats.amendments = st().stats.amendments + 1
    if K.hooks.onAmend then K.hooks.onAmend(a) end
    return a
end

-- Collector for a closing state: records into a list unless the (name, guid) was already sent.
local function collector(c, out)
    return function(name, ms, g, npc)
        local key = name .. "#" .. (g or "")
        if c.sent[key] then return false end
        c.sent[key] = true
        out[#out + 1] = { n = name, ms = ms, g = g, npc = npc }
        return true
    end
end

local function settleRead(c, tag, wall)
    local out = {}
    c.seenG = signalsFrom(c.def, readAll(c.def), wall, collector(c, out), c.seenG, tag)
    if #out > 0 then amend(c, out, wall) end
end

-- Capture's OnUpdate: runs the due settle reads (+3 s, +10 s).
function K.tick(now, wall)
    local s = S
    if not s then return false end
    prune(now)
    for _, c in pairs(s.closing) do
        while #c.due > 0 and now >= c.due[1] do
            local idx = #K.SETTLE_SEC - #c.due + 1
            table.remove(c.due, 1)
            settleRead(c, "t+" .. tostring(K.SETTLE_SEC[idx]), wall)
        end
    end
    if not K.pending() then changed() end
    return true
end

-- UNIT_FACTION for a boss token. During an attempt of these bosses a friendly alive allow-listed unit adds
-- TURNED_FRIENDLY to the attempt; while a settle is pending it reads and amends instead.
function K.onFaction(unit, now, wall)
    if type(unit) ~= "string" or sub(unit, 1, 4) ~= "boss" then return false end
    local N = WowLogsEnrich.Encounter
    local s = st()
    s.stats.factionEvents = s.stats.factionEvents + 1
    if N.isActive() then
        local def = K.forNpc(N.currentNpc())
        if not def then return false end
        local r = readUnit(def, unit)
        if r and r.friend and not r.dead then N.addSignal("TURNED_FRIENDLY", wall, r.g, r.npc) end
        return true
    end
    for _, c in pairs(s.closing) do
        if #c.due > 0 then
            local r = readUnit(c.def, unit)
            if r then
                local out = {}
                local add = collector(c, out)
                if r.friend and not r.dead then add("TURNED_FRIENDLY", wall, r.g, r.npc) end
                if #out > 0 then amend(c, out, wall) end
            end
        end
    end
    return true
end

-- A yell while no attempt is active (the attempt already ended): a stock defeat/wipe text of a boss in the
-- closing state becomes an amendment.
function K.onYell(msg, speaker, now, wall)
    local s = S
    if not s or next(s.closing) == nil then return false end
    prune(now)
    local N = WowLogsEnrich.Encounter
    local key = K.yellKey(speaker, msg)
    local hit = false
    for _, c in pairs(s.closing) do
        local out = {}
        local add = collector(c, out)
        local v = N.DEFEAT_YELLS[key]
        if v and K.forNpc(v) == c.def then add("DEFEAT_YELL", wall, nil, v) end
        local w = N.WIPE_YELLS[key]
        if w and K.forNpc(w) == c.def then add("WIPE_YELL", wall, nil, w) end
        if #out > 0 then
            hit = true
            amend(c, out, wall)
        end
    end
    if not hit then K.noteYell(speaker, msg) end
    return hit
end

local function goEntry(g)
    if type(g) ~= "string" then return nil end
    if upper(sub(g, 1, 6)) == "0XF110" then return tonumber(sub(g, 7, 12), 16) end
    local e = string.match(g, "^GameObject%-[0-9]+%-[0-9]+%-[0-9]+%-[0-9]+%-([0-9]+)%-")
    if e then return tonumber(e) end
    return nil
end

local function cleanName(t)
    t = gsub(t, "|c[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]", "")
    t = gsub(t, "|r", "")
    return t
end

-- The opened container's name: GetLootSourceInfo (PROBE-DEPENDENT: absent on most 3.3.5a clients, returns the
-- source GUID, mapped through CHEST_IDS), else the first line of the tooltip the mouse is over. Returns name,
-- source label; the label that worked is kept in the stats.
function K.readLootSource()
    local fn = _G.GetLootSourceInfo
    if type(fn) == "function" then
        local ok, g = pcall(fn, 1)
        if ok then
            local nm = K.CHEST_IDS[goEntry(g)]
            if nm then return nm, "lootsource" end
        end
    end
    local gt, line = _G.GameTooltip, _G.GameTooltipTextLeft1
    if gt and line and type(line.GetText) == "function" then
        local shown = true
        if type(gt.IsShown) == "function" then
            local ok, v = pcall(function() return gt:IsShown() end)
            shown = ok and v and true or false
        end
        if shown then
            local ok, t = pcall(function() return line:GetText() end)
            if ok and type(t) == "string" and t ~= "" then return cleanName(t), "tooltip" end
        end
    end
    return nil, nil
end

-- LOOT_OPENED: a chest name of a boss in the closing state -> one LOOT_CACHE amendment per closing state.
function K.onLoot(now, wall)
    local s = S
    if not s or next(s.closing) == nil then return false end
    prune(now)
    if next(s.closing) == nil then return false end
    local name, src = K.readLootSource()
    s.stats.lootOpens = s.stats.lootOpens + 1
    s.stats.lastLootName = name
    if name then
        s.stats.lootSource = src
        note("loot", src .. ": " .. sub(name, 1, 80))
    end
    if not name then return false end
    local hit = false
    for _, c in pairs(s.closing) do
        if not c.lootDone and c.def.chestSet[name] then
            c.lootDone = true
            hit = true
            s.stats.lootMatched = s.stats.lootMatched + 1
            amend(c, { { n = "LOOT_CACHE", ms = wall, npc = c.def.key } }, wall)
        end
    end
    return hit
end

-- The same boss is pulled again: its closing state (and pending settle) ends.
function K.onPull(npc)
    local s = S
    if not s then return false end
    local def = K.forNpc(npc)
    if not def or not s.closing[def.key] then return false end
    s.closing[def.key] = nil
    changed()
    return true
end

-- Zone change: closing states of another zone end.
function K.zoneCheck()
    local s = S
    if not s or next(s.closing) == nil then return false end
    local zone
    if type(GetRealZoneText) == "function" then zone = GetRealZoneText() end
    local any = false
    for key, c in pairs(s.closing) do
        if c.zone ~= zone then
            s.closing[key] = nil
            any = true
        end
    end
    if any then changed() end
    return any
end

-- Drops every closing state and pending settle (entering world, disable).
function K.clear()
    local s = S
    if not s or next(s.closing) == nil then return false end
    s.closing = {}
    return true
end

function K.stats()
    local s = st()
    local n = 0
    for _ in pairs(s.closing) do n = n + 1 end
    local x = s.stats
    return { closing = n, pending = K.pending(), settleReads = x.settleReads, amendments = x.amendments,
        lootOpens = x.lootOpens, lootMatched = x.lootMatched, lootSource = x.lootSource,
        lastLootName = x.lastLootName, factionEvents = x.factionEvents }
end

-- Forgets everything, counters and probe notes in memory included (tests).
function K.resetAll()
    S = nil
    K.hooks = {}
end

K.installStockYells()
