-- Offline test of src/Probe.lua against a fake 3.3.5a API. Run with tests/probe/run.js.

local failures, checks = 0, 0
local function check(ok, label)
    checks = checks + 1
    if not ok then
        failures = failures + 1
        print("FAIL: " .. label)
    end
end

-- Fake client.
local now = 100
GetTime = function() return now end
time = function() return 1700000000 + math.floor(now) end
date = function() return "2026-12-14 20:00:00" end

local printed = {}
local realPrint = print
print = function(s) printed[#printed + 1] = tostring(s) end
local function printedMatch(pat)
    for i = 1, #printed do
        if string.find(printed[i], pat, 1, true) then return true end
    end
    return false
end

local noop = function() end
local frames, regCalls, unregCalls = {}, 0, 0
CreateFrame = function(kind, name)
    local f = { _name = name, _text = "", _scripts = {} }
    setmetatable(f, { __index = function(t, k)
        if k == "RegisterEvent" then return function() regCalls = regCalls + 1 end end
        if k == "UnregisterAllEvents" then return function() unregCalls = unregCalls + 1 end end
        if k == "SetScript" then return function(self, n, fn) self._scripts[n] = fn end end
        if k == "SetText" then return function(self, s) self._text = s end end
        if k == "CreateFontString" then return function() return CreateFrame() end end
        if k == "GetText" then return function(self) return self._text end end
        return noop
    end })
    frames[#frames + 1] = f
    return f
end
UIParent = {}

local zone = "Dalaran"
local logging = nil
local playerGuid = "0x0100000000000001"
local units = {}
local calls = { notify = 0 }
GetInstanceInfo = function() return "Ulduar", "raid", 3, "25 Player (Heroic)", 25 end
GetInstanceDifficulty = function() return 3 end
GetRaidDifficulty = function() return 2 end
GetDungeonDifficulty = function() return 1 end
IsInInstance = function() return 1, "raid" end
GetZoneText = function() return zone end
GetSubZoneText = function() return "" end
GetRealZoneText = function() return zone end
GetRealmName = function() return "Frostmourne" end
GetBuildInfo = function() return "3.3.5", "12340", "Mar 10 2010", 30300 end
GetNumRaidMembers = function() return 0 end
GetNumPartyMembers = function() return 2 end
LoggingCombat = function() return logging end
GetNumAddOns = function() return 2 end
GetAddOnInfo = function(i) return ({ "CombatLogEnhancer", "DBM-Core" })[i] end
IsAddOnLoaded = function(i) return i == 1 end
UnitExists = function(u) return units[u] ~= nil end
UnitGUID = function(u) if u == "player" then return playerGuid end return units[u] and units[u].guid end
UnitName = function(u) return units[u] and units[u].name end
UnitClassification = function(u) return units[u] and "worldboss" end
UnitHealth = function(u) return units[u] and units[u].hp or 0 end
UnitHealthMax = function(u) return units[u] and units[u].hpMax or 0 end
UnitReaction = function() return 2 end
UnitIsConnected = function() return true end
UnitIsUnit = function(a, b) return a == b end
UnitAffectingCombat = function() return nil end
InCombatLockdown = function() return nil end
CanInspect = function() return true end
CheckInteractDistance = function() return true end
NotifyInspect = function() calls.notify = calls.notify + 1 end
GetNumTalentGroups = function() return 2 end
GetActiveTalentGroup = function() return 1 end
GetTalentTabInfo = function(i) return "Tab" .. i, "icon", 10 * i end
GetInventoryItemLink = function(u, slot) if slot <= 16 then return "item:" .. slot end return nil end
GetGlyphSocketInfo = function() return true, 1, 1234 end
units.party1 = { guid = "0x01", name = "Friend" }

SPELL_FAILED_NOT_READY = "Not ready yet."
SPELL_FAILED_INTERRUPTED = "Interrupted"
SPELL_FAILED_NO_POWER = "Not enough mana"
SPELL_FAILED_BRACKETED = "[[WLOG_E1_x]]AAAA"
UNRELATED_GLOBAL = "x"

-- Load: nothing must happen.
dofile("src/Probe.lua")
local P = WowLogsProbe
check(type(P) == "table" and type(P.Handle) == "function", "module exposes Handle")
check(regCalls == 0 and #frames == 0, "inert on load: no frame, no RegisterEvent")
P.Resume()
check(regCalls == 0 and #frames == 0 and WowLogsAddonDB == nil, "Resume with no saved data does nothing and creates nothing")
WowLogsAddonDB = { probe = { enabled = false } }
P.Resume()
check(regCalls == 0 and #frames == 0, "Resume with enabled=false does nothing")
WowLogsAddonDB = nil

-- Commands that need the probe on are refused while off.
P.Handle("relay SPELL_FAILED_NOT_READY 10")
check(SPELL_FAILED_NOT_READY == "Not ready yet." and regCalls == 0, "relay refused while off")
P.Handle("selftest")
check(printedMatch("selftest: 37 OK, 0 MISSING"), "selftest all OK")
GetGlyphSocketInfo = nil
P.Handle("selftest")
check(printedMatch("MISSING GetGlyphSocketInfo"), "selftest reports a missing API")
GetGlyphSocketInfo = function() return true, 1, 1234 end

-- Turn on.
P.Handle("on")
local f = frames[1]
local function fire(ev, ...) f._scripts.OnEvent(f, ev, ...) end
local function advance(sec)
    now = now + sec
    f._scripts.OnUpdate(f, sec)
end
local d = WowLogsAddonDB.probe
check(d.enabled == true, "enabled persisted")
check(regCalls == 13, "on registers the 13 events (got " .. regCalls .. ")")
check(f._scripts.OnUpdate ~= nil, "OnUpdate set on enable")
check(#d.rings.instance == 1, "on records one instance snapshot")
local snap = d.rings.instance[1]
check(snap.info == "Ulduar|raid|3|25 Player (Heroic)|25", "instance info joined")
check(snap.addons == "CombatLogEnhancer", "loaded addon list only has loaded addons")
check(snap.epoch == time() and snap.wall == "2026-12-14 20:00:00" and snap.t == 100, "records are stamped")
check(snap.logging == "nil", "LoggingCombat nil recorded")

-- Duplicate skipping.
fire("PLAYER_ENTERING_WORLD")
check(#d.rings.instance == 1, "identical snapshot skipped")
zone = "Ulduar"
fire("ZONE_CHANGED_NEW_AREA")
check(#d.rings.instance == 2, "changed zone recorded")
fire("ZONE_CHANGED_NEW_AREA")
check(#d.rings.instance == 2, "consecutive duplicate skipped")
advance(2)
check(#d.rings.instance == 2, "delayed PEW snapshot deduped")
P.Handle("snap")
check(#d.rings.instance == 3, "manual snap always records")
GetRaidDifficulty = nil
P.Handle("snap")
check(d.rings.instance[4].raidDifficulty == "MISSING", "missing API recorded as MISSING")
GetRaidDifficulty = function() return 2 end

-- Boss units.
units.target = { guid = "0xF1", name = "Flame Leviathan", hp = 500, hpMax = 1000 }
fire("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
local b = d.rings.boss[#d.rings.boss]
check(b.units[1].unit == "boss1" and b.units[1].exists == false, "nonexistent boss1 recorded as exists=false")
check(b.units[5].unit == "target" and b.units[5].hpMax == 1000 and b.units[5].class == "worldboss", "target recorded with max HP")
local n0 = #d.rings.boss
fire("PLAYER_REGEN_DISABLED")
check(#d.rings.boss == n0 + 1 and d.rings.boss[#d.rings.boss].inCombat == true, "regen disabled samples in combat")
advance(5.1)
check(d.rings.boss[#d.rings.boss].trigger == "sampler", "5 s sampler fires in combat inside an instance")
fire("CHAT_MSG_MONSTER_YELL", "Defeat!", "Yogg")
check(d.rings.boss[#d.rings.boss].msg == "Defeat!", "yell recorded")
local n1 = #d.rings.boss
fire("UNIT_FACTION", "raid7")
check(#d.rings.boss == n1, "UNIT_FACTION for other units ignored")
fire("UNIT_FACTION", "boss1")
check(#d.rings.boss == n1 + 1, "UNIT_FACTION for boss1 sampled")
fire("PLAYER_REGEN_ENABLED")
local n2 = #d.rings.boss
advance(5.1)
check(#d.rings.boss == n2, "no sampler out of combat")

-- CLEU counting.
local function cleu(sub, src, failed, spellId)
    fire("COMBAT_LOG_EVENT_UNFILTERED", 1, sub, src, "Inno", 0x511, "0x0", nil, 0, spellId or 5, "Frostbolt", 4, failed)
end
cleu("SPELL_CAST_FAILED", playerGuid, "Not enough mana")
cleu("SPELL_CAST_FAILED", playerGuid, "Not enough mana")
cleu("SPELL_CAST_FAILED", playerGuid, "[[WLOG_E1_abc_1_2]]QQQQ")
cleu("SPELL_CAST_FAILED", "0x999", "Interrupted")
cleu("SPELL_DAMAGE", playerGuid, "Interrupted")
check(d.failedDistinct == 2, "two distinct failed types for the player (got " .. d.failedDistinct .. ")")
local e1 = d.failed["Not enough mana#15"]
check(e1 and e1.count == 2 and e1.bracket == false and e1.len == 15, "plain failed string counted")
local e2 = d.failed["[[WLOG_E1_abc_1_2]]QQQQ#23"]
check(e2 and e2.count == 1 and e2.bracket == true, "[[ failed string flagged")
for i = 1, 150 do cleu("SPELL_CAST_FAILED", playerGuid, "variant " .. i) end
check(d.failedDistinct == 100 and d.failedOverflow == 52, "distinct cap 100 with overflow counter (" .. d.failedDistinct .. "/" .. d.failedOverflow .. ")")

-- Globals scan.
P.Handle("globals")
local snapG = d.globalsSnap
check(snapG.count == 4, "4 SPELL_FAILED_* globals counted (got " .. tostring(snapG.count) .. ")")
check(snapG.brackets.SPELL_FAILED_BRACKETED == 17, "[[ global detected with length")
check(snapG.map.SPELL_FAILED_NO_POWER == "Not enough mana" and snapG.rev["Not enough mana"] == "SPELL_FAILED_NO_POWER", "name->value and reverse map")
-- Auto scan only while LoggingCombat.
SPELL_FAILED_NO_POWER = "changed"
advance(2.1)
local gn = #d.rings.globals
logging = 1
advance(2.1)
check(#d.rings.globals == gn + 1 and d.rings.globals[#d.rings.globals].kind == "change", "auto scan records a change once logging is on")
local gn2 = #d.rings.globals
advance(2.1)
check(#d.rings.globals == gn2, "no change, no record")
for i = 1, 70 do
    SPELL_FAILED_NO_POWER = "v" .. i
    advance(2.1)
end
check(#d.rings.globals == 50, "globals ring capped at 50 (got " .. #d.rings.globals .. ")")
SPELL_FAILED_NO_POWER = "Not enough mana"
advance(2.1)

-- Ring cap.
for i = 1, 450 do P.Handle("note n" .. i) end
check(#d.rings.notes == 400 and d.rings.notes[400].text == "n450", "ring capped at 400, newest kept")

-- Relay.
P.Handle("relay NOPE 10")
check(SPELL_FAILED_NOT_READY == "Not ready yet." and printedMatch("is not a SPELL_FAILED_* string global"), "unknown global refused")
P.Handle("relay SPELL_FAILED_NOT_READY 5000")
check(SPELL_FAILED_NOT_READY == "Not ready yet.", "relay length out of range refused")
P.Handle("relay spell_failed_not_ready 100")
check(SPELL_FAILED_NOT_READY == "[[WLP_T_" .. string.rep("A", 100), "relay sets the sentinel string")
P.Handle("relay SPELL_FAILED_INTERRUPTED 10")
check(SPELL_FAILED_INTERRUPTED == "Interrupted", "second relay refused while armed")
advance(3)
cleu("SPELL_CAST_FAILED", playerGuid, SPELL_FAILED_NOT_READY)
check(SPELL_FAILED_NOT_READY == "Not ready yet.", "relay restored on landing")
local rr = d.rings.relay
check(rr[#rr - 1].kind == "landed" and rr[#rr - 1].landed == 108 and rr[#rr - 1].requested == 100, "landed length recorded")
check(rr[#rr].kind == "restore" and rr[#rr].reason == "landed" and rr[#rr].restoredOk, "restore record on landing")

P.Handle("relay SPELL_FAILED_NOT_READY 20")
advance(14)
check(SPELL_FAILED_NOT_READY ~= "Not ready yet.", "still armed before ttl")
advance(2)
check(SPELL_FAILED_NOT_READY == "Not ready yet." and d.rings.relay[#d.rings.relay].reason == "timeout", "relay restored on 15 s timeout")

P.Handle("relay SPELL_FAILED_NOT_READY 20")
P.Handle("clear")
check(SPELL_FAILED_NOT_READY == "Not ready yet.", "relay restored on clear")
d = WowLogsAddonDB.probe
check(d.failedDistinct == 0 and next(d.rings) == nil, "clear wipes data")

-- Inspect + taint.
P.Handle("inspect")
check(calls.notify == 1, "NotifyInspect called")
P.Handle("inspect")
check(calls.notify == 1, "second inspect within 2 s refused")
advance(0.3)
fire("INSPECT_TALENT_READY")
local ins = d.rings.inspect
check(ins[2].kind == "ready" and ins[2].delayMs >= 299 and ins[2].delayMs <= 301 and ins[2].items0 == 16, "inspect ready recorded with delay and item count")
check(ins[2].group1[2] == "Tab2|icon|20" and ins[2].talentGroups == "2", "talent tab info recorded")
advance(0.6)
advance(1.6)
check(#ins == 4 and ins[3].afterReadySec == 0.5 and ins[4].afterReadySec == 2, "item counts at 0.5 s and 2 s")
fire("ADDON_ACTION_BLOCKED", "SomeAddon", "CastSpellByName()")
check(d.rings.taint[1].addon == "SomeAddon" and d.rings.taint[1].func == "CastSpellByName()", "taint event recorded")

-- Dump.
P.Handle("dump")
local dumpFrame = frames[#frames]
local eb
for i = 1, #frames do if frames[i]._name == "WowLogsProbeDumpEdit" then eb = frames[i] end end
check(eb and string.find(eb._text, "## boss", 1, true) and string.find(eb._text, "## taint", 1, true), "dump window text has sections")
check(printedMatch("Dump ready"), "dump prints")

-- Resume after a /reload with the flag on.
P.Handle("relay SPELL_FAILED_NOT_READY 20")
-- Off.
local regBefore = regCalls
P.Handle("off")
check(d.enabled == false, "enabled=false persisted")
check(unregCalls >= 1 and f._scripts.OnUpdate == nil, "off unregisters events and clears OnUpdate")
check(SPELL_FAILED_NOT_READY == "Not ready yet.", "relay restored on off")
check(regCalls == regBefore, "no registration while turning off")
P.Resume()
check(regCalls == regBefore, "Resume while enabled=false does nothing")
d.enabled = true
P.Resume()
check(regCalls == regBefore + 13, "Resume re-registers when left on")

print = realPrint
realPrint(string.format("probe spec: %d checks, %d failures", checks, failures))
if failures > 0 then error("probe spec failed") end
