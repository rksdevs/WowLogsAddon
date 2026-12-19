-- Phase K (WP-K1) tests: settle reads, stock yells, loot-cache amendments, UNIT_FACTION, E extras (mp / rn)
-- for Hodir, Thorim, Freya, Mimiron and Algalon, on the fake 3.3.5a client. Run with tests/enrich/run.js.

dofile("tests/enrich/load.lua")
local Fake = dofile("tests/enrich/fakeclient.lua")
local E = WowLogsEnrich
local Cap, K, N = E.Capture, E.Kill, E.Encounter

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

local function guid(npc, serial)
    return string.format("0xF130%06X%06X", npc, serial or 1)
end

local HODIR, THORIM, FREYA, MIMIRON, ALGALON = 32845, 32865, 32906, 33350, 32871
local ELDER = 32915 -- Elder Brightleaf (not a Freya allow-list entry)
local LEVIATHAN, VX001, AERIAL = 33432, 33651, 33670

local function boot()
    local W = Fake.install()
    Fake.resetModules()
    K.installStockYells()
    local recs = {}
    Cap.hooks.onRecord = function(kind, rec) recs[#recs + 1] = { kind = kind, rec = rec } end
    return W, recs
end

local function Es(recs)
    local out = {}
    for _, r in ipairs(recs) do
        if r.kind == "E" then out[#out + 1] = r.rec end
    end
    return out
end

local function names(rec)
    local out = {}
    for _, s in ipairs(rec.sig) do out[#out + 1] = s.n end
    return table.concat(out, ",")
end

local function has(rec, name, g)
    for _, s in ipairs(rec.sig) do
        if s.n == name and (g == nil or s.g == g) then return true end
    end
    return false
end

-- Boss pull: unit under `tok`, player in combat, engage event.
local function pull(W, tok, npc, name, extra)
    W.inCombat = true
    local u = { guid = guid(npc, 1), hp = 1000000, max = 1000000, name = name }
    for k, v in pairs(extra or {}) do u[k] = v end
    W.setUnit(tok, u)
    W.fire("PLAYER_REGEN_DISABLED")
    W.fire("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
end

local function leaveCombat(W)
    W.inCombat = false
    W.fire("PLAYER_REGEN_ENABLED")
end

local HODIR_DEFEAT = "I... I am released from his grasp... at last."
local THORIM_DEFEAT = "Stay your arms! I yield!"
local FREYA_DEFEAT = "His hold on me dissipates. I can see clearly once more. Thank you, heroes."
local MIMIRON_DEFEAT = "It would appear that I've made a slight miscalculation. I allowed my mind to be corrupted by the fiend in the prison, overriding my primary directive. All systems seem to be functional now. Clear."
local ALGALON_OUTRO = "I have seen worlds bathed in the Makers' flames, their denizens fading without as much as a whimper. Entire planetary systems born and razed in the time that it takes your mortal hearts to beat once. Yet all throughout, my own heart devoid of emotion... of empathy. I. Have. Felt. Nothing. A million-million lives wasted. Had they all held within them your tenacity? Had they all loved life as you do?"

------------------------------------------------------------------ stock yell tables
do
    boot()
    local D, Wp = N.DEFEAT_YELLS, N.WIPE_YELLS
    eq(D["Hodir\n" .. HODIR_DEFEAT], HODIR, "Hodir defeat yell keyed by speaker + text")
    eq(D["Thorim\n" .. THORIM_DEFEAT], THORIM, "Thorim defeat yell")
    eq(D["Freya\n" .. FREYA_DEFEAT], FREYA, "Freya defeat yell")
    eq(D["Mimiron\n" .. MIMIRON_DEFEAT], MIMIRON, "Mimiron defeat yell")
    eq(D["Algalon the Observer\n" .. ALGALON_OUTRO], ALGALON, "Algalon first outro line is a defeat yell")
    eq(Wp["Algalon the Observer\n" .. "You are out of time."], ALGALON, "Algalon Ascend line is a wipe yell")
    eq(D[HODIR_DEFEAT], nil, "text alone does not match a stock yell (speaker required)")
    eq(D["Thorim\n" .. HODIR_DEFEAT], nil, "wrong speaker does not match")
    eq(Wp["Algalon the Observer\n" .. ALGALON_OUTRO], nil, "outro is not a wipe yell")
end

------------------------------------------------------------------ Hodir kill: settle reads, amendments, loot
do
    local W, recs = boot()
    _G.WowLogsAddonDB = { meta = { enrich = {} } }
    Cap.enable()
    check(W.frames[1].events.UNIT_FACTION == nil, "UNIT_FACTION not registered while idle")
    pull(W, "boss1", HODIR, "Hodir")
    check(W.frames[1].events.UNIT_FACTION, "UNIT_FACTION registered while a Hodir attempt is active")
    W.advance(5)
    W.setUnit("boss1", { friendly = true, attackable = false })
    W.fireYell(HODIR_DEFEAT, "Hodir")
    W.fireYell("Hodir says something unknown", "Hodir")
    W.advance(5)
    leaveCombat(W)
    local es = Es(recs)
    eq(#es, 1, "one E at the end")
    local e = es[1]
    local g = guid(HODIR, 1)
    check(has(e, "TURNED_FRIENDLY", g), "TURNED_FRIENDLY from the sampler: " .. names(e))
    check(has(e, "DEFEAT_YELL"), "DEFEAT_YELL from the stock text")
    check(has(e, "BOSS_UNATTACKABLE", g), "BOSS_UNATTACKABLE from the end read: " .. names(e))
    check(not has(e, "BOSS_GONE"), "boss still present: no BOSS_GONE")
    eq(e.obs, "0x0600000000000A01", "E obs")
    eq(e.mp, 25, "E mp from GetInstanceInfo")
    eq(e.rn, 25, "E rn from GetNumRaidMembers")
    for _, s in ipairs(e.sig) do
        if s.n == "DEFEAT_YELL" then eq(s.npc, HODIR, "yell signal carries the npc key") end
    end
    check(W.frames[1].scripts.OnUpdate ~= nil, "settle keeps one small timer after the attempt")
    check(W.frames[1].events.UNIT_FACTION, "UNIT_FACTION still registered while the settle is pending")
    check(Cap.stats().kill.pending, "settle pending")

    W.advance(3)
    eq(#Es(recs), 1, "+3 s read found nothing new: no amendment")
    W.units.boss1 = nil -- Hodir despawned
    W.advance(7)
    es = Es(recs)
    eq(#es, 2, "+10 s read adds an amendment")
    local a = es[2]
    eq(a.t, "E", "amendment is an E")
    eq(a.ps, e.ps, "amendment ps")
    eq(a.g, e.g, "amendment g")
    eq(a.startMs, e.startMs, "amendment startMs")
    eq(a.obs, e.obs, "amendment obs")
    check(a.wallMs > e.wallMs, "amendment wallMs is later")
    eq(a.hpPm, e.hpPm, "amendment repeats the original hpPm (the merge keeps the earliest)")
    eq(a.mp, 25, "amendment keeps mp")
    eq(#a.sig, 1, "amendment carries only the late signal")
    eq(a.sig[1].n, "BOSS_GONE", "BOSS_GONE after the token vanished")
    eq(a.sig[1].g, g, "BOSS_GONE guid")
    check(W.frames[1].scripts.OnUpdate == nil, "timer removed after the +10 s read")
    check(W.frames[1].events.UNIT_FACTION == nil, "UNIT_FACTION unregistered after the settle")

    -- loot: wrong name, hidden tooltip, wrong boss's chest, then the right chest
    W.tooltip.shown, W.tooltip.text = true, "Cache of Storms"
    W.fire("LOOT_OPENED")
    W.tooltip.shown, W.tooltip.text = false, "Cache of Winter"
    W.fire("LOOT_OPENED")
    eq(#Es(recs), 2, "no amendment for another boss's chest or a hidden tooltip")
    W.tooltip.shown = true
    W.fire("LOOT_OPENED")
    es = Es(recs)
    eq(#es, 3, "LOOT_CACHE amendment")
    eq(es[3].sig[1].n, "LOOT_CACHE", "LOOT_CACHE signal")
    eq(es[3].sig[1].npc, HODIR, "LOOT_CACHE npc")
    eq(es[3].g, e.g, "loot amendment g")
    check(es[3].wallMs > es[2].wallMs, "loot amendment wallMs after the previous amendment")
    W.fire("LOOT_OPENED")
    eq(#Es(recs), 3, "the same chest is reported once")
    eq(Cap.stats().kill.lootSource, "tooltip", "loot source that worked is recorded")
    eq(Cap.stats().kill.lootMatched, 1, "loot matched counter")
    eq(Cap.stats().errors, 0, "no handler errors")
    eq(Cap.stats().encodeDrops, 0, "every record encoded")
    local p = _G.WowLogsAddonDB.meta.enrich.killProbe
    check(p and p.reads and #p.reads >= 2, "settle reads noted for the probe")
    check(p and p.yells and string.find(p.yells[1], "Hodir says something unknown", 1, true) ~= nil, "unmatched boss yell kept for the probe")
    check(p and p.loot and #p.loot >= 1, "loot names noted for the probe")
end

------------------------------------------------------------------ Hodir hard-mode chest name and Rare Cache
do
    local W, recs = boot()
    Cap.enable()
    pull(W, "boss1", HODIR, "Hodir", { friendly = true, attackable = false })
    leaveCombat(W)
    W.advance(11)
    W.tooltip.shown, W.tooltip.text = true, "|cff1eff00Rare Cache of Winter|r"
    W.fire("LOOT_OPENED")
    local es = Es(recs)
    eq(es[#es].sig[1].n, "LOOT_CACHE", "Rare Cache of Winter matches (colour codes stripped)")
end

------------------------------------------------------------------ wipe flow: boss hostile and attackable at every read
do
    local W, recs = boot()
    Cap.enable()
    pull(W, "boss1", HODIR, "Hodir")
    W.advance(5)
    W.setUnit("boss1", { hp = 300000 })
    leaveCombat(W)
    local e = Es(recs)[1]
    eq(names(e), "ENGAGE_UNIT,OUT_OF_COMBAT", "hostile attackable boss at the end read: no kill signal")
    W.advance(11)
    eq(#Es(recs), 1, "no amendment for a hostile attackable boss")
    check(W.frames[1].scripts.OnUpdate == nil, "timer gone after the settle")
    W.tooltip.shown, W.tooltip.text = true, "Cache of Winter"
    W.fire("LOOT_OPENED")
    eq(#Es(recs), 2, "a chest opened after any attempt amends; the server weighs it against the other signals")
end

------------------------------------------------------------------ UNIT_FACTION: faster flip, boss tokens only
do
    local W, recs = boot()
    Cap.enable()
    pull(W, "boss1", HODIR, "Hodir")
    local before = Cap.stats().kill.factionEvents
    W.fire("UNIT_FACTION", "raid3")
    eq(Cap.stats().kill.factionEvents, before, "non-boss unit ignored")
    W.setUnit("boss1", { friendly = true })
    W.fire("UNIT_FACTION", "boss1")
    W.setUnit("boss1", { friendly = false }) -- flipped back before any sample
    leaveCombat(W)
    local e = Es(recs)[1]
    check(has(e, "TURNED_FRIENDLY"), "UNIT_FACTION caught the flip before the sampler: " .. names(e))
    eq(Cap.stats().kill.factionEvents, before + 1, "faction event counted")
    W.advance(11)
    W.fire("UNIT_FACTION", "boss1")
    eq(Cap.stats().errors, 0, "no errors")
end

do
    -- while a settle is pending: a flip amends at once (before the +3 s read)
    local W, recs = boot()
    Cap.enable()
    pull(W, "boss1", HODIR, "Hodir")
    leaveCombat(W)
    eq(#Es(recs), 1, "hostile boss at the end")
    W.setUnit("boss1", { friendly = true })
    W.fire("UNIT_FACTION", "boss1")
    local es = Es(recs)
    eq(#es, 2, "flip during the settle amends")
    eq(es[2].sig[1].n, "TURNED_FRIENDLY", "amendment signal")
    W.advance(11)
end

do
    local W, recs = boot()
    Cap.enable()
    pull(W, "boss1", 32867, "Steelbreaker")
    check(W.frames[1].events.UNIT_FACTION == nil, "UNIT_FACTION not registered for a boss outside the five")
    leaveCombat(W)
    check(W.frames[1].scripts.OnUpdate == nil, "no settle timer for a boss outside the five")
    eq(#Es(recs), 1, "unchanged E for another boss")
    eq(Es(recs)[1].mp, 25, "mp present on every E")
end

do
    -- raid-boss pools (millions): hpPm must not overflow on a 32-bit integer VM
    local W, recs = boot()
    Cap.enable()
    pull(W, "boss1", HODIR, "Hodir", { hp = 8120000, max = 8120000 })
    leaveCombat(W)
    eq(Es(recs)[1].hpPm, 1000, "hpPm of an 8.12M pool")
end

------------------------------------------------------------------ Thorim: state, never HP
do
    local W, recs = boot()
    Cap.enable()
    pull(W, "boss1", THORIM, "Thorim")
    W.advance(5)
    -- Thorim yields: friendly and unattackable, health reset to max (a kill never shows HP 0)
    W.setUnit("boss1", { friendly = true, attackable = false, hp = 1000000 })
    W.fireYell(THORIM_DEFEAT, "Thorim")
    leaveCombat(W)
    local e = Es(recs)[1]
    check(has(e, "TURNED_FRIENDLY"), "Thorim TURNED_FRIENDLY: " .. names(e))
    check(has(e, "BOSS_UNATTACKABLE"), "Thorim BOSS_UNATTACKABLE")
    check(has(e, "DEFEAT_YELL"), "Thorim defeat yell")
    eq(e.hpPm, 1000, "hpPm is sent (supporting data only)")
end

do
    -- low health but hostile and attackable (a wipe at 3%): nothing is inferred from health
    local W, recs = boot()
    Cap.enable()
    pull(W, "boss1", THORIM, "Thorim")
    W.advance(5)
    W.setUnit("boss1", { hp = 30000 })
    W.advance(5)
    leaveCombat(W)
    local e = Es(recs)[1]
    eq(names(e), "ENGAGE_UNIT,OUT_OF_COMBAT", "low health alone gives no kill signal")
    eq(e.hpPm, 30, "hpPm still reported")
    W.advance(11)
    eq(#Es(recs), 1, "no amendment")
end

------------------------------------------------------------------ Freya: elders never count
do
    local W, recs = boot()
    Cap.enable()
    pull(W, "boss1", FREYA, "Freya")
    W.setUnit("boss2", { guid = guid(ELDER, 2), name = "Elder Brightleaf", hp = 500000, max = 500000 })
    W.fire("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
    W.advance(5)
    -- the elder flips friendly and unattackable first
    W.setUnit("boss2", { friendly = true, attackable = false })
    W.advance(5)
    local es = Es(recs)
    eq(#es, 0, "attempt still running")
    leaveCombat(W)
    local e = Es(recs)[1]
    check(not has(e, "TURNED_FRIENDLY"), "elder flip ignored: " .. names(e))
    check(not has(e, "BOSS_UNATTACKABLE"), "elder unattackable ignored")
    W.advance(11)
    eq(#Es(recs), 1, "elder reads never amend")
end

do
    local W, recs = boot()
    Cap.enable()
    pull(W, "boss1", FREYA, "Freya")
    W.setUnit("boss2", { guid = guid(ELDER, 2), name = "Elder Brightleaf", hp = 500000, max = 500000, friendly = true })
    W.fire("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
    W.advance(5)
    W.setUnit("boss1", { friendly = true, attackable = false })
    W.fireYell(FREYA_DEFEAT, "Freya")
    leaveCombat(W)
    local e = Es(recs)[1]
    check(has(e, "TURNED_FRIENDLY", guid(FREYA, 1)), "Freya's own flip counts: " .. names(e))
    check(not has(e, "TURNED_FRIENDLY", guid(ELDER, 2)), "no TURNED_FRIENDLY for the elder guid")
    check(has(e, "DEFEAT_YELL"), "Freya defeat yell")
    W.tooltip.shown, W.tooltip.text = true, "Freya's Gift"
    W.fire("LOOT_OPENED")
    local es = Es(recs)
    eq(es[#es].sig[1].n, "LOOT_CACHE", "Freya's Gift matches")
end

------------------------------------------------------------------ Mimiron: vehicles never count, Mimiron does
do
    local W, recs = boot()
    Cap.enable()
    pull(W, "boss1", LEVIATHAN, "Leviathan Mk II")
    W.setUnit("boss2", { guid = guid(VX001, 2), name = "VX-001", hp = 500000, max = 500000 })
    W.setUnit("boss3", { guid = guid(AERIAL, 3), name = "Aerial Command Unit", hp = 500000, max = 500000 })
    W.fire("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
    check(W.frames[1].events.UNIT_FACTION, "a vehicle-led attempt is a Mimiron attempt")
    W.advance(5)
    for _, tok in ipairs({ "boss1", "boss2", "boss3" }) do W.setUnit(tok, { friendly = true, attackable = false }) end
    W.advance(5)
    leaveCombat(W)
    local e = Es(recs)[1]
    check(not has(e, "TURNED_FRIENDLY"), "vehicle flips ignored: " .. names(e))
    check(not has(e, "BOSS_UNATTACKABLE"), "vehicle unattackable ignored")
    W.advance(11)
    eq(#Es(recs), 1, "vehicles never amend")
end

do
    local W, recs = boot()
    Cap.enable()
    pull(W, "boss1", LEVIATHAN, "Leviathan Mk II")
    W.setUnit("boss4", { guid = guid(MIMIRON, 4), name = "Mimiron", hp = 1000, max = 1000 })
    W.fire("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
    W.advance(5)
    W.setUnit("boss1", { friendly = true })
    W.setUnit("boss4", { friendly = true, attackable = false })
    W.fireYell(MIMIRON_DEFEAT, "Mimiron")
    W.advance(5)
    leaveCombat(W)
    local e = Es(recs)[1]
    check(has(e, "TURNED_FRIENDLY", guid(MIMIRON, 4)), "Mimiron's own flip counts: " .. names(e))
    check(not has(e, "TURNED_FRIENDLY", guid(LEVIATHAN, 1)), "vehicle guid never signals")
    check(has(e, "DEFEAT_YELL"), "Mimiron defeat yell")
    W.tooltip.shown, W.tooltip.text = true, "Cache of Innovation"
    W.fire("LOOT_OPENED")
    local es = Es(recs)
    eq(es[#es].sig[1].n, "LOOT_CACHE", "Cache of Innovation matches a vehicle-led attempt")
end

------------------------------------------------------------------ Algalon: outro yell after the E, GetLootSourceInfo path
do
    local W, recs = boot()
    Cap.enable()
    pull(W, "boss1", ALGALON, "Algalon the Observer")
    W.advance(5)
    W.setUnit("boss1", { friendly = true, attackable = false })
    leaveCombat(W)
    local e = Es(recs)[1]
    check(has(e, "TURNED_FRIENDLY"), "Algalon friendly at the end read")
    W.advance(2)
    W.fireYell(ALGALON_OUTRO, "Algalon the Observer")
    local es = Es(recs)
    eq(#es, 2, "outro yell after the E amends")
    eq(es[2].sig[1].n, "DEFEAT_YELL", "outro is DEFEAT_YELL")
    eq(es[2].sig[1].npc, ALGALON, "outro npc")
    W.fireYell(ALGALON_OUTRO, "Algalon the Observer")
    eq(#Es(recs), 2, "repeated outro not sent twice")
    W.fireYell("Some other yell", "Algalon the Observer")
    eq(#Es(recs), 2, "unmatched yell sends nothing")
    -- GetLootSourceInfo (not on 3.3.5a as far as known) wins over the tooltip when it exists
    W.setLootSource(function() return string.format("0xF110%06X%06X", 194821, 5), 1 end)
    W.fire("LOOT_OPENED")
    es = Es(recs)
    eq(#es, 3, "Gift of the Observer by GUID")
    eq(es[3].sig[1].n, "LOOT_CACHE", "LOOT_CACHE")
    eq(Cap.stats().kill.lootSource, "lootsource", "source label")
    W.advance(12)
end

do
    -- Algalon wipe: "You are out of time." then he despawns
    local W, recs = boot()
    Cap.enable()
    pull(W, "boss1", ALGALON, "Algalon the Observer")
    W.advance(5)
    W.fireYell("You are out of time.", "Algalon the Observer")
    W.units.boss1 = nil
    leaveCombat(W)
    local e = Es(recs)[1]
    check(has(e, "WIPE_YELL"), "WIPE_YELL: " .. names(e))
    check(has(e, "BOSS_GONE", guid(ALGALON, 1)), "BOSS_GONE at the end read")
    check(not has(e, "DEFEAT_YELL"), "no defeat yell on a wipe")
    check(not has(e, "TURNED_FRIENDLY"), "no friendly flag on a wipe")
    for _, s in ipairs(e.sig) do
        if s.n == "WIPE_YELL" then eq(s.npc, ALGALON, "wipe yell npc") end
    end
    W.advance(11)
    eq(#Es(recs), 1, "BOSS_GONE already sent: nothing new")
    -- the same yell from a different speaker does nothing
    W.fireYell("You are out of time.", "Somebody")
    eq(#Es(recs), 1, "wrong speaker ignored")
end

------------------------------------------------------------------ fallback target/focus (no boss tokens)
do
    local W, recs = boot()
    Cap.enable()
    W.inCombat = true
    W.setUnit("target", { guid = guid(HODIR, 1), hp = 500, max = 1000, class = "worldboss", name = "Hodir" })
    W.fire("PLAYER_TARGET_CHANGED")
    check(N.isActive(), "fallback attempt started")
    leaveCombat(W)
    local e = Es(recs)[1]
    eq(names(e), "OUT_OF_COMBAT", "hostile target: nothing new at the end")
    W.setUnit("target", { friendly = true, attackable = false })
    W.advance(3)
    local es = Es(recs)
    eq(#es, 2, "target token read at +3 s amends")
    check(has(es[2], "TURNED_FRIENDLY", guid(HODIR, 1)) and has(es[2], "BOSS_UNATTACKABLE"), "fallback signals: " .. names(es[2]))
end

------------------------------------------------------------------ closing state: next pull, zone, entering world, timeout
local function killHodir(W, recs)
    pull(W, "boss1", HODIR, "Hodir", { friendly = true, attackable = false })
    leaveCombat(W)
    W.advance(11)
    return #Es(recs)
end

local function lootHodir(W)
    W.tooltip.shown, W.tooltip.text = true, "Cache of Winter"
    W.fire("LOOT_OPENED")
end

do
    local W, recs = boot()
    Cap.enable()
    local n = killHodir(W, recs)
    W.advance(540)
    lootHodir(W)
    eq(#Es(recs), n + 1, "loot inside the 10 minute window amends")
end

do
    local W, recs = boot()
    Cap.enable()
    local n = killHodir(W, recs)
    W.advance(600)
    W.advance(2)
    lootHodir(W)
    eq(#Es(recs), n, "closing state timed out after 10 minutes")
    eq(Cap.stats().kill.closing, 0, "closing state dropped")
end

do
    local W, recs = boot()
    Cap.enable()
    local n = killHodir(W, recs)
    W.units.boss1 = nil
    pull(W, "boss1", HODIR, "Hodir")
    eq(Cap.stats().kill.closing, 0, "pulling the same boss again clears its closing state")
    leaveCombat(W)
    W.advance(11)
    local m = #Es(recs)
    lootHodir(W)
    -- the new attempt has its own closing state: this loot belongs to it
    eq(#Es(recs), m + 1, "the new attempt's own closing state takes the chest")
    eq(m, n + 1, "the second attempt's E was emitted")
end

do
    local W, recs = boot()
    Cap.enable()
    local n = killHodir(W, recs)
    W.fire("ZONE_CHANGED_NEW_AREA") -- same zone name: kept
    lootHodir(W)
    eq(#Es(recs), n + 1, "same-zone event keeps the closing state")
end

do
    local W, recs = boot()
    Cap.enable()
    local n = killHodir(W, recs)
    W.zone = "Elsewhere"
    W.fire("ZONE_CHANGED_NEW_AREA")
    lootHodir(W)
    eq(#Es(recs), n, "zone change clears the closing state")
end

do
    local W, recs = boot()
    Cap.enable()
    local n = killHodir(W, recs)
    W.fire("PLAYER_ENTERING_WORLD")
    lootHodir(W)
    eq(#Es(recs), n, "entering the world clears the closing state")
end

do
    -- another boss's pull does not end Hodir's closing state
    local W, recs = boot()
    Cap.enable()
    local n = killHodir(W, recs)
    W.units.boss1 = nil
    pull(W, "boss1", THORIM, "Thorim")
    leaveCombat(W)
    W.advance(11)
    lootHodir(W)
    eq(#Es(recs), n + 2, "Thorim's E plus Hodir's loot amendment")
end

------------------------------------------------------------------ inert when off, and clean disable
do
    local W, recs = boot()
    W.setUnit("boss1", { guid = guid(HODIR, 1), hp = 1, max = 1, name = "Hodir" })
    W.fire("UNIT_FACTION", "boss1")
    W.fire("LOOT_OPENED")
    W.fireYell(HODIR_DEFEAT, "Hodir")
    Cap.dispatch("UNIT_FACTION", "boss1")
    Cap.dispatch("LOOT_OPENED")
    eq(#recs, 0, "nothing captured while disabled")
    eq(W.calls.CreateFrame, 0, "no frame while disabled")
    eq(W.calls.RegisterEvent, 0, "no event registered while disabled")
    eq(W.calls.SetScript, 0, "no script while disabled")
    eq(K.stats().closing, 0, "no closing state")
end

do
    local W, recs = boot()
    Cap.enable()
    pull(W, "boss1", HODIR, "Hodir", { friendly = true })
    leaveCombat(W)
    check(K.pending(), "settle pending")
    Cap.disable()
    check(not K.hasClosing(), "disable drops the closing state")
    check(W.frames[1].scripts.OnUpdate == nil, "disable removes the timer")
    local any = false
    for _ in pairs(W.frames[1].events) do any = true end
    check(not any, "disable unregisters every event, UNIT_FACTION included")
    local n = #recs
    W.advance(20)
    W.units.boss1 = nil
    W.tooltip.shown, W.tooltip.text = true, "Cache of Winter"
    W.fire("LOOT_OPENED")
    eq(#recs, n, "nothing after disable")
    check(Cap.enable(), "re-enable")
    check(W.frames[1].scripts.OnUpdate == nil, "no timer after re-enable while idle")
end

------------------------------------------------------------------ E extras: out-of-range counts are dropped
do
    local W, recs = boot()
    W.raidMembers = 99
    W.instance.maxPl = 10
    Cap.enable()
    pull(W, "boss1", 32867, "Steelbreaker")
    leaveCombat(W)
    local e = Es(recs)[1]
    eq(e.mp, 10, "mp 10")
    eq(e.rn, nil, "rn above 40 is not sent")
end

do
    local W, recs = boot()
    _G.GetNumRaidMembers = nil
    Cap.enable()
    pull(W, "boss1", 32867, "Steelbreaker")
    leaveCombat(W)
    eq(Es(recs)[1].rn, nil, "no GetNumRaidMembers: rn omitted")
end

print(string.format("kill spec: %d checks, %d failures", checks, failures))
if failures > 0 then error("kill spec failed") end
