-- Orchestrator tests: default off, the persisted toggle, /wla enrich routing (and that /wla probe still
-- works), the options panel, the taint breaker end to end and a capture -> relay -> combat-log run.
-- Run with tests/enrich/run.js.

dofile("tests/enrich/load.lua")
local Fake = dofile("tests/enrich/fakeclient.lua")
local E = WowLogsEnrich
local R, Q = E.Relay, E.Queue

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

local said
local function boot(db)
    local W = Fake.install()
    Fake.resetModules()
    said = {}
    E.hooks.say = function(t) said[#said + 1] = t end
    _G.WowLogsAddonDB = db
    W.snap = W.sf()
    return W
end

local function scriptsSet(W)
    local n = 0
    for _, fr in ipairs(W.frames) do
        for _ in pairs(fr.scripts) do n = n + 1 end
    end
    return n
end

------------------------------------------------------------------ default off: nothing registered, nothing touched
do
    local W = boot(nil)
    E.Init()
    check(not E.isEnabled(), "fresh install: off")
    eq(E.status().state, "off", "status off")
    eq(W.calls.CreateFrame, 0, "off: no frame created")
    eq(W.calls.RegisterEvent, 0, "off: no event registered")
    eq(scriptsSet(W), 0, "off: no script set")
    W.logging = true
    W.inCombat = true
    W.fire("PLAYER_REGEN_DISABLED")
    W.castFail("SPELL_FAILED_OUT_OF_RANGE")
    W.advance(5)
    eq(#W.sfWrites, 0, "off: no SPELL_FAILED_* global written")
    check(rawget(_G, "WowLogsAddonDB") == nil, "off: Init does not even create the saved variable")

    local W2 = boot({ meta = {} })
    E.Init()
    check(not E.isEnabled(), "DB without enrich settings: off")
    eq(W2.calls.RegisterEvent, 0, "still nothing registered")
    local W3 = boot({ meta = { enrich = { enabled = false } } })
    E.Init()
    eq(W3.calls.CreateFrame, 0, "explicit off: no frame")
    E.SetEnabled(false)
    eq(W3.calls.RegisterEvent, 0, "SetEnabled(false) while off registers nothing")
end

------------------------------------------------------------------ enable, persist, disable
do
    local W = boot({ meta = {} })
    E.Init()
    W.logging = true
    eq(E.SetEnabled(true), true, "SetEnabled(true)")
    eq(_G.WowLogsAddonDB.meta.enrich.enabled, true, "persisted in WowLogsAddonDB.meta.enrich.enabled")
    check(E.Capture.isEnabled() and R.isStarted(), "capture and relay running")
    eq(E.status().state, "on", "status on")
    W.logging = false
    eq(E.status().state, "no_combat_log", "status: no combat log")
    W.logging = true

    -- "reload": module state is gone, the saved variable stays
    local db = _G.WowLogsAddonDB
    W = boot(db)
    E.Init()
    check(E.isEnabled(), "enabled survives a reload")
    check(E.Capture.isEnabled() and R.isStarted(), "and starts at login")

    W.logging = true
    W.inCombat = true
    W.fire("PLAYER_REGEN_DISABLED")
    Q.push("E", { "[[WLOG_E1_s_x_1/1_00000000]]x" }, W.now)
    W.castFail("SPELL_FAILED_NOT_READY")
    check(R.isDirty(), "armed")
    E.SetEnabled(false)
    check(not R.isDirty() and W.sfEqual(W.snap), "disable restores the globals")
    eq(_G.WowLogsAddonDB.meta.enrich.enabled, false, "disable persisted")
    check(not E.Capture.isEnabled() and not R.isStarted(), "capture and relay stopped")
    eq(Q.size(), 0, "queue dropped")
    for _, fr in ipairs(W.frames) do
        for ev in pairs(fr.events) do check(false, "event still registered after disable: " .. ev) end
        check(fr.scripts.OnUpdate == nil, "no OnUpdate after disable")
    end
end

------------------------------------------------------------------ taint breaker end to end
do
    local W = boot({ meta = { enrich = { enabled = true } } })
    E.Init()
    W.logging = true
    W.inCombat = true
    W.fire("PLAYER_REGEN_DISABLED")
    Q.push("E", { "[[WLOG_E1_s_x_1/1_00000000]]x" }, W.now)
    W.castFail("SPELL_FAILED_NOT_READY")
    check(R.isDirty(), "armed")
    W.fire("ADDON_ACTION_BLOCKED", "WowLogsAddon", "ClearTarget()")
    eq(E.status().state, "relay_disabled", "status: relay disabled")
    check(W.sfEqual(W.snap), "restored")
    check(not E.Capture.isEnabled(), "capture stopped too (nothing to carry its records)")
    check(type(_G.WowLogsAddonDB.meta.enrich.tainted) == "string", "tainted date recorded")
    eq(_G.WowLogsAddonDB.meta.enrich.enabled, true, "the setting itself stays on")
    check(#said >= 1 and said[#said]:find("/wla enrich on", 1, true) ~= nil, "one line printed telling how to re-enable")
    local n = #W.sfWrites
    W.fire("ZONE_CHANGED_NEW_AREA")
    W.fire("PLAYER_ENTERING_WORLD")
    check(not R.isStarted(), "zoning does not revive a tripped relay")
    eq(#W.sfWrites, n, "no writes after the trip")
    E.HandleCommand("on")
    eq(E.status().state, "on", "/wla enrich on clears the session breaker")
    check(R.isStarted(), "relay running again")
end

------------------------------------------------------------------ commands
do
    local W = boot({ meta = {} })
    E.Init()
    E.HandleCommand("STATUS")
    check(said[1] and said[1]:find("Off", 1, true), "status while off")
    E.HandleCommand("  On ")
    check(E.isEnabled(), "'on' (case/space tolerant)")
    E.HandleCommand("off")
    check(not E.isEnabled(), "'off'")
    said = {}
    E.HandleCommand("bogus")
    check(said[1] and said[1]:find("Usage", 1, true), "unknown subcommand prints usage")
    said = {}
    E.HandleCommand("")
    check(said[1] and said[1]:find("queue", 1, true), "bare /wla enrich prints status")
end

------------------------------------------------------------------ Core.lua routing: enrich and probe both reach their handlers
do
    local W = boot({ meta = {} })
    local probeArgs
    _G.SlashCmdList = {}
    _G.WowLogsProbe = { Handle = function(r) probeArgs = r end }
    _G.WowLogsBridge = { GetStatusText = function() return "bridge" end, RequestRefresh = function() end }
    _G.WowLogsUI = { Toggle = function() _G.uiToggled = true end }
    _G.WowLogsDataStore = { Init = function() end }
    _G.WowLogsTooltip = { Init = function() end }
    dofile("src/Core.lua")
    local slash = _G.SlashCmdList["WOWLOGS"]
    check(type(slash) == "function", "Core registered the slash command")
    slash("enrich on")
    check(E.isEnabled(), "/wla enrich on routes to the orchestrator")
    slash("Enrich off")
    check(not E.isEnabled(), "/wla Enrich off (any case)")
    slash("probe status now")
    eq(probeArgs, "status now", "/wla probe ... still reaches the probe, args intact")
    slash("")
    check(_G.uiToggled, "bare /wla still toggles the window")
    -- login: Enrich.Init runs after DataStore.Init
    _G.WowLogsAddonDB = { meta = { enrich = { enabled = true } } }
    W.logging = true
    for _, fr in ipairs(W.frames) do
        if fr.events.PLAYER_LOGIN then fr.scripts.OnEvent(fr, "PLAYER_LOGIN") end
    end
    check(E.Capture.isEnabled(), "PLAYER_LOGIN starts enrichment when the saved setting is on")
    _G.SlashCmdList, _G.WowLogsProbe, _G.WowLogsBridge, _G.WowLogsUI = nil, nil, nil, nil
    _G.WowLogsDataStore, _G.WowLogsTooltip, _G.uiToggled = nil, nil, nil
end

------------------------------------------------------------------ options panel
do
    local W = boot({ meta = {} })
    W.enableOptionsPanel()
    E.Init()
    eq(#W.options.added, 1, "one options category registered")
    local panel = E.UI.panel()
    eq(panel.name, "WoW Logs", "category name")
    check(panel.check ~= nil, "checkbox exists")
    check(not panel.check:GetChecked(), "checkbox starts unchecked")
    check(panel.statusText:GetText():find("Status: Off", 1, true) ~= nil, "status line shows Off")
    -- click: the fake does not toggle by itself, the real button does before OnClick
    panel.check:SetChecked(true)
    panel.check.scripts.OnClick(panel.check)
    check(E.isEnabled(), "checkbox on enables")
    check(panel.statusText:GetText():find("Status: On", 1, true) ~= nil, "status refreshed after the click")
    panel.check:SetChecked(false)
    panel.check.scripts.OnClick(panel.check)
    check(not E.isEnabled(), "checkbox off disables")
    -- /wla enrich on updates the checkbox
    E.HandleCommand("on")
    check(panel.check:GetChecked() == 1, "command updates the checkbox")
    W.setAlc(true, true)
    E.evaluate()
    check(panel.statusText:GetText():find("Standing down", 1, true) ~= nil, "panel status: standing down")
    -- OnShow arms a 1 s refresh that OnHide removes
    panel.scripts.OnShow(panel)
    check(panel.scripts.OnUpdate ~= nil, "OnUpdate only while shown")
    panel.scripts.OnHide(panel)
    eq(panel.scripts.OnUpdate, nil, "OnUpdate removed on hide")
    check(E.UI.open(), "open() calls InterfaceOptionsFrame_OpenToCategory")
    eq(W.options.opened, 2, "opened twice (3.3.5a first-call quirk)")
    E.HandleCommand("config")
    eq(W.options.opened, 4, "/wla enrich config opens the panel")
end

------------------------------------------------------------------ capture -> relay -> combat log, end to end
do
    local W = boot({ meta = { enrich = { enabled = true } } })
    W.logging = true
    E.Init()
    local G1 = "0xF130008063000101"
    W.inCombat = true
    W.setUnit("boss1", { guid = G1, hp = 1000000, max = 1000000, name = "Test Boss" })
    W.fire("PLAYER_REGEN_DISABLED")
    W.fire("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
    W.advance(5)
    W.setUnit("boss1", { hp = 0, dead = true })
    W.advance(5)
    W.inCombat = false
    W.fire("PLAYER_REGEN_ENABLED")
    local queued = Q.size()
    check(queued >= 3, "capture queued C, H and E (" .. queued .. ")")
    local order = {}
    check(R.isActive(), "the boss record's keepalive keeps the relay in scope after combat")
    check(R.keepaliveLeft() > 0, "keepalive window open")
    for _ = 1, 40 do
        W.advance(1)
        local r = W.castFail("SPELL_FAILED_OUT_OF_RANGE")
        if r:sub(1, 7) == "[[WLOG_" then
            local e = r:match("^%[%[WLOG_E1_[%w%-]+_[%w]+_%d+/%d+_%x+%]%]")
            check(e ~= nil, "landed text is a well-formed chunk")
            order[#order + 1] = "x"
        end
        if Q.size() == 0 then break end
    end
    eq(Q.size(), 0, "everything relayed")
    check(#W.log >= 3, "chunks reached the log")
    check(W.sfEqual(W.snap), "globals identical at the end")
    local sawE = false
    for i, line in ipairs(W.log) do
        if line:find("_%d+/%d+_") then sawE = true end
    end
    check(sawE, "log lines carry seq/total headers")
    -- first landed message is the E (pop order E, C, H); its mid is the one Capture assigned last-but-not-first
    local c = E.Capture.stats().captured
    check(c.C >= 1 and c.H >= 1 and c.E == 1, "captured counts C>=1 H>=1 E=1")
    local x = E.status()
    check(x.landed >= 3 and x.messagesLanded >= 3, "status counts landed chunks")
end

------------------------------------------------------------------ L and G run with enrichment, stop with it, and show in status
do
    local W = boot({ meta = {} })
    W.setGroup(4)
    W.logging = true
    E.Init()
    check(not E.Loadout.isRunning() and not E.GuildScan.isRunning(), "off: the L and G modules do not run")
    eq(W.calls.CreateFrame, 0, "off: no frame")
    E.SetEnabled(true)
    check(E.Loadout.isRunning() and E.GuildScan.isRunning() and E.Positions.isRunning(), "on: Loadout, GuildScan and Positions run")
    W.advance(30)
    local x = E.status()
    check(x.capture.captured.L >= 1 and x.capture.captured.G >= 1, "L and G records were built")
    E.HandleCommand("status")
    local all = table.concat(said, "\n")
    check(all:find("L gear+talents: built", 1, true) ~= nil, "status shows the L line")
    check(all:find("G guild: built", 1, true) ~= nil, "status shows the G line")
    check(all:find("P positions", 1, true) ~= nil, "status shows the P line")
    -- full stand-down: both modules stop, no event or script is left on any frame
    W.setAlc(true, true)
    E.evaluate()
    check(not E.Loadout.isRunning() and not E.GuildScan.isRunning() and not E.Positions.isRunning(), "stand-down stops L, G and P")
    -- only the orchestrator's own watch frame (it must notice ALC leaving) keeps events
    local withEvents, extra = 0, 0
    for _, fr in ipairs(W.frames) do
        local n = 0
        for ev in pairs(fr.events) do
            n = n + 1
            if ev ~= "ADDON_LOADED" and ev ~= "PLAYER_ENTERING_WORLD" and ev ~= "ZONE_CHANGED_NEW_AREA" then extra = extra + 1 end
        end
        if n > 0 then withEvents = withEvents + 1 end
        check(fr.scripts.OnUpdate == nil, "no OnUpdate during stand-down")
    end
    eq(withEvents, 1, "stand-down: one frame with events (the watch frame)")
    eq(extra, 0, "stand-down: no module or relay event left")
    local n = #W.inspects
    W.advance(60)
    eq(#W.inspects, n, "no inspect during stand-down")
    W.setAlc(false)
    E.evaluate()
    check(E.Loadout.isRunning(), "runs again after ALC is gone")
    -- taint breaker
    W.fire("ADDON_ACTION_BLOCKED", "WowLogsAddon", "NotifyInspect()")
    check(not E.Loadout.isRunning() and not E.GuildScan.isRunning(), "taint breaker stops L and G")
    -- off
    E.HandleCommand("on")
    check(E.Loadout.isRunning(), "re-enabled")
    E.SetEnabled(false)
    check(not E.Loadout.isRunning() and not E.GuildScan.isRunning(), "off stops L and G")
    for _, fr in ipairs(W.frames) do
        for ev in pairs(fr.events) do check(false, "event still registered after off: " .. ev) end
        check(fr.scripts.OnUpdate == nil, "no OnUpdate after off")
    end
    eq(Q.size(), 0, "queue dropped")
end

print(string.format("enrich spec: %d checks, %d failures", checks, failures))
if failures > 0 then error("enrich spec failed") end
