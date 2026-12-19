-- ALC (Frostmourne Logs Companion) coexistence: Coexist detection and the full stand-down through the
-- Enrich orchestrator. While ALC is installed with its relay enabled no SPELL_FAILED_* global may ever be
-- written (ALC captures the originals at its first activation). Run with tests/enrich/run.js.

dofile("tests/enrich/load.lua")
local Fake = dofile("tests/enrich/fakeclient.lua")
local E = WowLogsEnrich
local C, R, Q = E.Coexist, E.Relay, E.Queue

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

local function msg(tag)
    return { "[[WLOG_E1_s_" .. tag .. "_1/1_00000000]]body" .. tag }
end

-- boot(setup): fresh client; setup(W) runs before the addon is initialised (ALC state, addon list).
local function boot(setup)
    local W = Fake.install()
    Fake.resetModules()
    _G.WowLogsAddonDB = { meta = {} }
    W.logging = true
    if setup then setup(W) end
    W.snap = W.sf()
    E.Init()
    return W
end

local function pull(W)
    W.inCombat = true
    W.fire("PLAYER_REGEN_DISABLED")
end

local function framesWithEvents(W, except)
    local n = 0
    for _, fr in ipairs(W.frames) do
        for ev in pairs(fr.events) do
            if not except[ev] then n = n + 1 end
        end
    end
    return n
end

------------------------------------------------------------------ Coexist detection
do
    local W = Fake.install()
    Fake.resetModules()
    check(not C.alcPresent(), "nothing installed: not present")
    check(C.alcRelayEnabled(), "no ALC_Config: relay counts as enabled (ALC default)")
    check(not C.shouldStandDown(), "nothing installed: no stand-down")

    W.setAlc(true, nil)
    check(C.alcPresent() and C.shouldStandDown(), "_G.ALC with no config: stand down")
    W.setAlc(true, true)
    check(C.shouldStandDown(), "hijack_enabled = true: stand down")
    W.setAlc(true, false)
    check(C.alcPresent() and not C.alcRelayEnabled() and not C.shouldStandDown(), "hijack_enabled = false: no stand-down")

    _G.ALC = { Other = {} }
    _G.ALC_Config = nil
    check(not C.alcPresent(), "an unrelated ALC table without Transport.SpellFailedRelay is not ALC")

    W.setAlc(false)
    W.addons = { { name = "Recount", loaded = true }, { name = "SomeLogsCompanion", loaded = false } }
    C.rescan()
    check(not C.alcPresent(), "name match that is not loaded: not present")
    W.addons[2].loaded = true
    C.rescan()
    check(C.alcPresent(), "loaded addon matching 'logscompanion' (any folder name, any case): present")
    W.addons = { { name = "FROSTMOURNELOGSCOMPANION", loaded = true } }
    C.rescan()
    check(C.alcPresent(), "case-insensitive match")
    W.addons = {}
    C.rescan()
    check(not C.alcPresent(), "rescan drops a stale match")

    C.noteAddonLoaded("Recount")
    check(not C.alcPresent(), "unrelated ADDON_LOADED ignored")
    C.noteAddonLoaded("TriumvirateLogsCompanion")
    check(C.alcPresent(), "ADDON_LOADED of a companion-named addon: present")
end

------------------------------------------------------------------ ALC present + relay enabled: full stand-down, no write ever
do
    local W = boot(function(w) w.setAlc(true, true) end)
    E.SetEnabled(true)
    local x = E.status()
    eq(x.state, "standing_down", "status: standing down")
    check(x.text:find("Standing down", 1, true) ~= nil, "status text says standing down")
    check(not E.Capture.isEnabled(), "capture not running")
    check(not R.isStarted(), "relay not started")
    eq(framesWithEvents(W, { ADDON_LOADED = true, PLAYER_ENTERING_WORLD = true, ZONE_CHANGED_NEW_AREA = true }), 0,
        "only the three watch events are registered")
    pull(W)
    W.fire("PLAYER_ENTERING_WORLD")
    W.fire("ZONE_CHANGED_NEW_AREA")
    Q.push("E", msg("e"), W.now)
    W.advance(30)
    W.castFail("SPELL_FAILED_OUT_OF_RANGE")
    W.castFail("SPELL_FAILED_NOT_READY")
    W.castFail("SPELL_FAILED_EQUIPPED_ITEM_CLASS")
    E.Drain.onEnqueue()
    W.advance(10)
    -- (changed 2026-12-18: there is no pop-up to be "shown" any more; offered counts keepalive requests, none while standing down)
    check(E.Drain.stats().offered == 0, "nothing offered while standing down")
    check(not R.requestKeepalive(45), "no keepalive either")
    eq(#W.sfWrites, 0, "no SPELL_FAILED_* global written, ever")
    for _, n in ipairs(R.GLOBALS) do eq(_G[n], "orig:" .. n, "stand-down: " .. n .. " untouched") end
    check(W.sfEqual(W.snap), "globals identical")
    check(rawget(_G.UIErrorsFrame, "AddMessage") == nil, "UIErrorsFrame untouched")
end

------------------------------------------------------------------ relay disabled in ALC: we run; ALC_Config absent: stand down
do
    local W = boot(function(w) w.setAlc(true, false) end)
    E.SetEnabled(true)
    eq(E.status().state, "on", "ALC with hijack_enabled = false: we run")
    check(R.isStarted() and E.Capture.isEnabled(), "relay and capture started")
    pull(W)
    Q.push("E", msg("e"), W.now)
    W.castFail("SPELL_FAILED_NOT_READY")
    check(R.isDirty(), "relay armed by the first failed cast")
    for _ = 1, 10 do W.castFail("SPELL_FAILED_NOT_READY") end   -- the context record and E both land
    eq(Q.size(), 0, "queue drained")
    check(W.sfEqual(W.snap), "landed and restored")
end
do
    local W = boot(function(w) w.setAlc(true, nil) end)
    E.SetEnabled(true)
    eq(E.status().state, "standing_down", "ALC present, no ALC_Config: stand down")
end

------------------------------------------------------------------ addon-list-only match (no _G.ALC): stand down
do
    local W = boot(function(w) w.addons = { { name = "TriumvirateLogsCompanion", loaded = true } } end)
    E.SetEnabled(true)
    eq(E.status().state, "standing_down", "addon-list match stands down")
    pull(W)
    W.advance(10)
    eq(#W.sfWrites, 0, "addon-list stand-down writes nothing")
end

------------------------------------------------------------------ ALC loads late (ADDON_LOADED): relay restored and stops
do
    local W = boot()
    E.SetEnabled(true)
    pull(W)
    Q.push("E", msg("e"), W.now)
    W.castFail("SPELL_FAILED_NOT_READY")
    check(R.isDirty(), "armed before ALC shows up")
    local writes = #W.sfWrites
    W.fire("ADDON_LOADED", "SomeOtherAddon")
    check(R.isDirty(), "an unrelated ADDON_LOADED changes nothing")
    W.setAlc(true, true)
    W.fire("ADDON_LOADED", "FrostmourneLogsCompanion")
    eq(E.status().state, "standing_down", "late load: standing down")
    check(not R.isStarted() and not E.Capture.isEnabled(), "late load: relay and capture stopped")
    check(W.sfEqual(W.snap), "late load: originals restored")
    local after = #W.sfWrites
    W.advance(30)
    W.castFail("SPELL_FAILED_OUT_OF_RANGE")
    eq(#W.sfWrites, after, "no write after the stand-down")
    check(after >= writes, "(sanity) writes only before")
end

------------------------------------------------------------------ ALC late load detected by the addon-list name alone
do
    local W = boot()
    E.SetEnabled(true)
    check(R.isStarted(), "running")
    W.fire("ADDON_LOADED", "AnotherLogsCompanionBuild")
    eq(E.status().state, "standing_down", "name-only late load: standing down")
end

------------------------------------------------------------------ ALC config flips mid-session
do
    local W = boot(function(w) w.setAlc(true, false) end)
    E.SetEnabled(true)
    pull(W)
    Q.push("E", msg("e"), W.now)
    W.castFail("SPELL_FAILED_NOT_READY")
    check(R.isDirty(), "ALC relay off: we are armed")
    _G.ALC_Config.hijack_enabled = true
    W.castFail("SPELL_FAILED_NOT_READY")   -- the next failed cast re-evaluates the scope
    eq(E.status().state, "standing_down", "ALC relay switched on mid-session: we stand down at the next failed cast")
    check(W.sfEqual(W.snap), "and restored")
    check(not R.isStarted(), "relay stopped")
    local n = #W.sfWrites
    W.advance(10)
    eq(#W.sfWrites, n, "nothing written while standing down")
    -- and back
    _G.ALC_Config.hijack_enabled = false
    W.fire("ZONE_CHANGED_NEW_AREA")
    eq(E.status().state, "on", "ALC relay switched off again: resumes at the next zone change")
    check(R.isStarted(), "relay running again")
end

print(string.format("coexist spec: %d checks, %d failures", checks, failures))
if failures > 0 then error("coexist spec failed") end
