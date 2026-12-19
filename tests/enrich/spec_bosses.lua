-- Kill / wipe signals for EVERY raid boss, not only the five Phase K ones: ENGAGE_UNIT, ALL_DEAD, OUT_OF_COMBAT,
-- DBM_KILL / DBM_WIPE reach the E record whatever the boss is, through boss tokens or through the worldboss
-- target fallback, and a wipe that ends by releasing out of the instance still produces an E.
-- Run with tests/enrich/run.js.

dofile("tests/enrich/load.lua")
local Fake = dofile("tests/enrich/fakeclient.lua")
local E = WowLogsEnrich
local Cap, N = E.Capture, E.Encounter

local failures, checks = 0, 0
local function check(ok, label)
    checks = checks + 1
    if not ok then
        failures = failures + 1
        print("FAIL: " .. label)
    end
end
local function eq(a, b, label)
    check(a == b, label .. " (got " .. tostring(a) .. ", want " .. tostring(b) .. ")")
end

-- Raid bosses outside the Phase K list (creature entries from AzerothCore creature_template).
local BOSSES = {
    { 36612, "Lord Marrowgar" }, { 36597, "The Lich King" }, { 34564, "Anub'arak" }, { 28860, "Sartharion" },
    { 28859, "Malygos" }, { 16028, "Patchwerk" }, { 15990, "Kel'Thuzad" }, { 10184, "Onyxia" },
    { 36853, "Sindragosa" }, { 39863, "Halion" }, { 33113, "Flame Leviathan" }, { 33293, "XT-002 Deconstructor" },
}

local function guid(npc, n) return string.format("0xF130%06X%06X", npc, n or 1) end

local function boot()
    local W = Fake.install()
    Fake.resetModules()
    Cap.skipModules = true
    local es = {}
    Cap.hooks.onRecord = function(kind, rec) if kind == "E" then es[#es + 1] = rec end end
    Cap.enable()
    return W, es
end

local function names(rec)
    local out = {}
    for _, s in ipairs(rec.sig) do out[#out + 1] = s.n end
    return table.concat(out, ",")
end

local function has(rec, n)
    for _, s in ipairs(rec.sig) do if s.n == n then return true end end
    return false
end

for _, b in ipairs(BOSSES) do
    local npc, name = b[1], b[2]
    ------------------------------------------------------------ boss tokens: kill
    do
        local W, es = boot()
        W.inCombat = true
        W.setUnit("boss1", { guid = guid(npc), hp = 1000000, max = 1000000, name = name })
        W.fire("PLAYER_REGEN_DISABLED")
        W.fire("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
        W.advance(5)
        W.setUnit("boss1", { hp = 0, dead = true })
        W.advance(5)
        W.inCombat = false
        W.fire("PLAYER_REGEN_ENABLED")
        eq(#es, 1, name .. " token kill: one E")
        if es[1] then
            eq(es[1].npc, npc, name .. ": npc")
            check(has(es[1], "ENGAGE_UNIT") and has(es[1], "ALL_DEAD"), name .. " kill: ENGAGE_UNIT and ALL_DEAD (" .. names(es[1]) .. ")")
            check(es[1].hpPm == 0, name .. " kill: hpPm 0")
            eq(es[1].mp, 25, name .. ": instance size")
        end
    end
    ------------------------------------------------------------ boss tokens: wipe
    do
        local W, es = boot()
        W.inCombat = true
        W.setUnit("boss1", { guid = guid(npc), hp = 1000000, max = 1000000, name = name })
        W.fire("PLAYER_REGEN_DISABLED")
        W.fire("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
        W.advance(5)
        W.setUnit("boss1", { hp = 420000 })
        W.advance(5)
        W.inCombat = false
        W.fire("PLAYER_REGEN_ENABLED")
        eq(#es, 1, name .. " token wipe: one E")
        if es[1] then
            check(has(es[1], "OUT_OF_COMBAT") and not has(es[1], "ALL_DEAD"), name .. " wipe: OUT_OF_COMBAT only (" .. names(es[1]) .. ")")
            eq(es[1].hpPm, 420, name .. " wipe: last boss health")
        end
    end
    ------------------------------------------------------------ worldboss target fallback: kill and wipe
    do
        local W, es = boot()
        W.inCombat = true
        W.setUnit("target", { guid = guid(npc), hp = 900, max = 1000, name = name, class = "worldboss" })
        W.fire("PLAYER_REGEN_DISABLED")
        W.advance(5)
        W.setUnit("target", { hp = 0, dead = true })
        W.advance(5)
        W.inCombat = false
        W.fire("PLAYER_REGEN_ENABLED")
        eq(#es, 1, name .. " fallback kill: one E")
        if es[1] then check(has(es[1], "ALL_DEAD"), name .. " fallback kill signals (" .. names(es[1]) .. ")") end
        local W2, es2 = boot()
        W2.inCombat = true
        W2.setUnit("target", { guid = guid(npc), hp = 900, max = 1000, name = name, class = "worldboss" })
        W2.fire("PLAYER_REGEN_DISABLED")
        W2.advance(5)
        W2.inCombat = false
        W2.fire("PLAYER_REGEN_ENABLED")
        eq(#es2, 1, name .. " fallback wipe: one E")
        if es2[1] then check(has(es2[1], "OUT_OF_COMBAT") and not has(es2[1], "ALL_DEAD"), name .. " fallback wipe signals") end
    end
end

------------------------------------------------------------------ DBM callbacks end any boss
do
    for _, kind in ipairs({ "kill", "wipe" }) do
        local W, es = boot()
        W.inCombat = true
        W.setUnit("boss1", { guid = guid(36612), hp = 500000, max = 1000000, name = "Lord Marrowgar" })
        W.fire("PLAYER_REGEN_DISABLED")
        W.fire("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
        W.advance(5)
        N.onDbm(kind, W.now, 1)
        eq(#es, 1, "DBM " .. kind .. ": one E")
        check(has(es[1], kind == "kill" and "DBM_KILL" or "DBM_WIPE"), "DBM " .. kind .. " signal")
    end
end

------------------------------------------------------------------ council: ALL_DEAD only when every boss is dead
do
    local W, es = boot()
    W.inCombat = true
    for i = 1, 3 do W.setUnit("boss" .. i, { guid = guid(37970 + i), hp = 1000, max = 1000, name = "Council " .. i }) end
    W.fire("PLAYER_REGEN_DISABLED")
    W.fire("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
    W.advance(5)
    W.setUnit("boss1", { hp = 0, dead = true })
    W.setUnit("boss2", { hp = 0, dead = true })
    W.advance(10)
    eq(#es, 0, "two of three dead: still running")
    W.setUnit("boss3", { hp = 0, dead = true })
    W.advance(5)
    eq(#es, 1, "all three dead: E")
    check(has(es[1], "ALL_DEAD"), "council ALL_DEAD")
end

------------------------------------------------------------------ the logger dies, the raid kills the boss
do
    local W, es = boot()
    W.inCombat = true
    W.setUnit("boss1", { guid = guid(36597), hp = 1000, max = 1000, name = "The Lich King" })
    W.fire("PLAYER_REGEN_DISABLED")
    W.fire("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
    W.advance(5)
    W.playerDead = true
    W.inCombat = false
    W.fire("PLAYER_REGEN_ENABLED")
    eq(#es, 0, "player dead, boss still fighting: waiting")
    W.setUnit("boss1", { hp = 0, dead = true })
    W.advance(5)
    eq(#es, 1, "boss died while the logger was dead: E")
    check(es[1] and has(es[1], "ALL_DEAD"), "ALL_DEAD seen from the ghost")
end

------------------------------------------------------------------ wipe: the logger releases out of the instance before the boss resets
do
    local W, es = boot()
    W.inCombat = true
    W.setUnit("boss1", { guid = guid(36597), hp = 600, max = 1000, name = "The Lich King" })
    W.fire("PLAYER_REGEN_DISABLED")
    W.fire("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
    W.advance(5)
    W.playerDead = true
    W.inCombat = false
    W.fire("PLAYER_REGEN_ENABLED")          -- dead, boss still in combat: waiting
    eq(#es, 0, "waiting for the boss")
    W.advance(1)
    W.instance.type = "none"                -- released: the graveyard is outside
    W.fire("PLAYER_ENTERING_WORLD")
    eq(#es, 1, "release before the boss reset still produces an E")
    if es[1] then
        check(has(es[1], "OUT_OF_COMBAT") and not has(es[1], "ALL_DEAD"), "wipe signals (" .. names(es[1]) .. ")")
        eq(es[1].hpPm, 600, "last boss health kept")
    end
    W.advance(30)
    eq(#es, 1, "exactly one E")
end

------------------------------------------------------------------ zoning while not waiting is still a silent drop (no phantom E)
do
    local W, es = boot()
    W.inCombat = true
    W.setUnit("boss1", { guid = guid(36597), hp = 600, max = 1000, name = "The Lich King" })
    W.fire("PLAYER_REGEN_DISABLED")
    W.fire("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
    W.advance(5)
    W.instance.type = "none"
    W.fire("PLAYER_ENTERING_WORLD")
    eq(#es, 0, "loading screen in the middle of a fight: no E")
    check(not N.isActive(), "attempt dropped")
end

print(string.format("bosses spec: %d checks, %d failures", checks, failures))
if failures > 0 then error("bosses spec failed") end
