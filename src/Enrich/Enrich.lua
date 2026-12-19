-- WowLogsEnrich orchestrator: the on/off switch for the whole enrichment writer.
--
-- Off (the default) = nothing registered, no relay, no global touched. On = Capture (records C/H/E, and through it
-- the L/G/P/N/D modules Loadout, GuildScan, Positions, Pets, Loot) + Relay (chunks into the combat log), unless the Frostmourne Logs Companion (ALC) is installed with its
-- relay enabled (full stand-down: Capture and Relay both stopped) or the taint breaker tripped.
-- Persisted in WowLogsAddonDB.meta.enrich = { enabled = bool, tainted = "date" (informational) }.
-- Lua 5.1 only: no goto, no // , no bit operators. State is created on first use, nothing runs at load.

WowLogsEnrich = WowLogsEnrich or {}
local E = WowLogsEnrich
E.hooks = E.hooks or {}   -- E.hooks.say(text): replaces print (tests)

local lower, sub = string.lower, string.sub
local S

local WATCH = { "ADDON_LOADED", "PLAYER_ENTERING_WORLD", "ZONE_CHANGED_NEW_AREA" }

local function st()
    if not S then S = { standDown = false, errors = 0 } end
    return S
end

local function say(text)
    local fn = E.hooks.say or print
    fn("[WoW Logs] " .. text)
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

-- Settings table; create = true builds the path. Reading never creates anything.
local function cfg(create)
    local d = _G.WowLogsAddonDB
    if type(d) ~= "table" then
        if not create then return nil end
        d = {}
        _G.WowLogsAddonDB = d
    end
    if type(d.meta) ~= "table" then
        if not create then return nil end
        d.meta = {}
    end
    if type(d.meta.enrich) ~= "table" then
        if not create then return nil end
        d.meta.enrich = {}
    end
    return d.meta.enrich
end

function E.isEnabled()
    local c = cfg(false)
    return c ~= nil and c.enabled == true
end

-- Positions (record P) have their own switch, on by default while enrichment is on: /wla enrich positions on|off.
function E.positionsEnabled()
    local c = cfg(false)
    return c == nil or c.positions ~= false
end

function E.SetPositions(on)
    on = on and true or false
    cfg(true).positions = on
    if E.Positions and E.Positions.refresh then guarded("positions refresh", E.Positions.refresh) end
    if E.UI and E.UI.refresh then guarded("ui refresh", E.UI.refresh) end
    return on
end

local function dateStamp()
    local t = date("*t")
    return string.format("%04.0f-%02.0f-%02.0f %02.0f:%02.0f", t.year, t.month, t.day, t.hour, t.min)
end

local function onWatch(_, event, name)
    local s = S
    if not s or not E.isEnabled() then return end
    if event == "ADDON_LOADED" then
        E.Coexist.noteAddonLoaded(name)
        if E.Coexist.shouldStandDown() == s.standDown then return end
    end
    guarded(event, E.evaluate)
end

local function setWatch(on)
    local s = st()
    if on then
        if not s.frame then
            s.frame = CreateFrame("Frame")
            s.frame:SetScript("OnEvent", onWatch)
        end
        if not s.watching then
            for i = 1, #WATCH do s.frame:RegisterEvent(WATCH[i]) end
            s.watching = true
        end
    elseif s.watching then
        for i = 1, #WATCH do s.frame:UnregisterEvent(WATCH[i]) end
        s.watching = false
    end
end

-- stopSendSide(): the send window (exit / logout) and the saved E/D lanes follow the relay: both end with it.
local function stopSendSide()
    if E.SendWindow then guarded("send window stop", E.SendWindow.stop) end
    if E.Persist then guarded("persist stop", E.Persist.stop) end
end

-- E.evaluate(): brings Capture and Relay in line with the setting, ALC stand-down and the taint breaker.
-- Safe to call at any time and idempotent.
local function apply()
    local s = st()
    local enabled = E.isEnabled()
    if s.frame or enabled then setWatch(enabled) end
    if not enabled then
        E.Relay.stop()
        stopSendSide()
        E.Capture.disable()
        s.standDown = false
        return
    end
    E.Coexist.rescan()
    s.standDown = E.Coexist.shouldStandDown()
    if s.standDown or E.Relay.isTripped() then
        E.Relay.stop()
        stopSendSide()
        E.Capture.disable()
        return
    end
    if not E.Capture.isEnabled() then E.Capture.enable() end
    E.Relay.start()
    if E.Persist then guarded("persist start", E.Persist.start) end
    if E.SendWindow then guarded("send window start", E.SendWindow.start) end
end

function E.evaluate()
    apply()
    if E.UI and E.UI.refresh then guarded("ui refresh", E.UI.refresh) end
end

-- E.SetEnabled(on): persists and applies. Enabling also clears the session taint breaker (manual re-enable).
function E.SetEnabled(on)
    on = on and true or false
    cfg(true).enabled = on
    if on then E.Relay.clearTrip() end
    E.evaluate()
    return on
end

local function onTrip(addon, func)
    local c = cfg(true)
    c.tainted = dateStamp()
    say("Enrichment relay disabled for this session: the client reported a blocked action (" .. tostring(func)
        .. "). Re-enable with /wla enrich on.")
    E.evaluate()
end

local function onStandDown()
    E.evaluate()
end

-- E.Init(): PLAYER_LOGIN. Builds the options panel and, when the setting is on, starts everything.
function E.Init()
    st()
    E.Relay.hooks.onTrip = onTrip
    E.Relay.hooks.onStandDown = onStandDown
    E.Relay.hooks.onLanded = function(kind)
        if E.Drain and E.Drain.onLanded then guarded("drain landed", E.Drain.onLanded, kind) end
    end
    if E.UI and E.UI.init then guarded("ui init", E.UI.init) end
    if E.isEnabled() then guarded("evaluate", E.evaluate) end
end

-- E.status() -> { state, text, enabled, standDown, queue = n, ... }
-- state: off | on | standing_down | no_combat_log | relay_disabled
function E.status()
    local s = st()
    local enabled = E.isEnabled()
    local out = { enabled = enabled, standDown = s.standDown, alc = E.Coexist.alcPresent(), errors = s.errors }
    local q = E.Queue.stats()
    out.queue = 0
    for _, n in pairs(q.sizes) do out.queue = out.queue + n end
    out.sizes = q.sizes
    out.landed = q.landed
    out.messagesLanded = q.messagesLanded
    out.landedByKind = q.landedByKind
    out.loadout = E.Loadout and E.Loadout.stats() or nil
    out.guild = E.GuildScan and E.GuildScan.stats() or nil
    out.positions = E.Positions and E.Positions.stats() or nil
    out.pets = E.Pets and E.Pets.stats() or nil
    out.loot = E.Loot and E.Loot.stats() or nil
    if out.loot and E.LootShare then out.loot.share = E.LootShare.stats() end
    out.relay = E.Relay.stats()
    out.drain = E.Drain and E.Drain.stats() or nil
    out.sendWindow = E.SendWindow and E.SendWindow.stats() or nil
    out.persist = E.Persist and E.Persist.stats() or nil
    out.capture = E.Capture.stats()
    if not enabled then
        out.state, out.text = "off", "Off"
    elseif E.Relay.isTripped() then
        out.state, out.text = "relay_disabled", "Relay disabled for this session (taint)"
    elseif s.standDown then
        out.state, out.text = "standing_down", "Standing down (Frostmourne Logs Companion detected)"
    elseif not out.relay.logging then
        out.state, out.text = "no_combat_log", "On, but combat logging is off (/combatlog)"
    else
        out.state, out.text = "on", "On"
    end
    return out
end

function E.statusLine()
    local st_ = E.status()
    local z = st_.sizes
    return string.format("%s | queue %.0f (E %.0f, C %.0f, G %.0f, D %.0f, L %.0f, H %.0f, N %.0f, P %.0f) | landed %.0f chunks, %.0f messages",
        st_.text, st_.queue, z.E, z.C, z.G, z.D or 0, z.L, z.H, z.N, z.P, st_.landed, st_.messagesLanded)
end

local USAGE = "Usage: /wla enrich on | off | status | config | positions on|off | drain (opens the main window, which has the Send button)"

-- E.recordLines(x) -> the five status lines for L (gear and talents), G (guild), P (positions), N (pet pairs) and D (boss drops): what was
-- built (queued) and what has landed in the combat log. Shown by /wla enrich status and the settings panel.
function E.recordLines(x)
    local cap, lk = x.capture.captured, x.landedByKind or {}
    local l, g, p, n, d = x.loadout or {}, x.guild or {}, x.positions or {}, x.pets or {}, x.loot or {}
    return {
        string.format("L gear+talents: built %.0f, in log %.0f | own %.0f, inspects %.0f, unchanged %.0f, out of range %.0f, timeouts %.0f, items not loaded %.0f",
            cap.L or 0, lk.L or 0, l.ownSent or 0, l.inspects or 0, l.skippedUnchanged or 0, l.outOfRange or 0, l.timeouts or 0, l.incompleteItems or 0),
        string.format("G guild: built %.0f, in log %.0f | members sent %.0f (guildless %.0f), still unresolved %.0f",
            cap.G or 0, lk.G or 0, g.rows or 0, g.guildless or 0, g.unresolved or 0),
        string.format("P positions (%s): built %.0f, in log %.0f | samples %.0f, skipped (map open %.0f, no map data %.0f), dropped old %.0f",
            (p.enabled == false) and "off" or "on", cap.P or 0, lk.P or 0, p.samples or 0, p.mapOpenSkips or 0, p.noMap or 0, p.dropped or 0),
        string.format("N pet pairs (capture only): built %.0f, in log %.0f | pairs %.0f, events %.0f, sweeps %.0f, no pet %.0f, unchanged %.0f, outside instance %.0f, dropped old %.0f",
            cap.N or 0, lk.N or 0, n.pairs or 0, n.events or 0, n.sweeps or 0, n.noPet or 0, n.unchanged or 0, n.outside or 0, n.dropped or 0),
        string.format("D boss drops: built %.0f, in log %.0f | chat items %.0f, window items %.0f, deduped windows %.0f, not epic %.0f, emblems %.0f, unknown recipient %.0f, dropped old %.0f",
            cap.D or 0, lk.D or 0, d.items or 0, d.windowItems or 0, d.deduped or 0, d.notEpic or 0, d.excluded or 0, d.unknownRecipient or 0, d.dropped or 0),
    }
end

-- E.HandleCommand(rest): the text after "/wla enrich".
function E.HandleCommand(rest)
    local arg = lower((string.gsub(rest or "", "^%s*(.-)%s*$", "%1")))
    if arg == "on" then
        E.SetEnabled(true)
        say("Enrichment: " .. E.status().text)
    elseif arg == "off" then
        E.SetEnabled(false)
        say("Enrichment: Off")
    elseif arg == "status" or arg == "" then
        local x = E.status()
        say("Enrichment: " .. E.statusLine())
        say("  records captured C " .. x.capture.captured.C .. ", H " .. x.capture.captured.H .. ", E "
            .. x.capture.captured.E .. "; relay chunks applied " .. x.relay.applied .. ", restored "
            .. x.relay.restored .. " (eager " .. x.relay.eagerRestores .. "), re-applied " .. x.relay.reapplied
            .. ", late landings " .. x.relay.lateLanding .. ", keepalives " .. x.relay.keepalives
            .. "; ALC " .. (x.alc and "detected" or "not detected") .. "; errors " .. (x.errors + x.relay.errors + x.capture.errors))
        local lines = E.recordLines(x)
        for i = 1, #lines do say("  " .. lines[i]) end
        local d = x.drain
        if d then
            say("  send button: waiting " .. d.waiting .. ", records queued " .. d.offered .. ", clicks " .. d.clicks
                .. ", E/D chunks landed " .. d.landed .. ", fishing learned " .. (d.fishing and "yes" or "no"))
        end
        local w, p = x.sendWindow, x.persist
        if w and p and d then
            say("  send window: shown " .. w.shown .. " (leaving an instance " .. w.shownExit .. ", logout " .. w.shownLogout
                .. ", after being dead " .. w.shownAlive .. "), closed by you " .. w.closedByPlayer .. "; combat logging switched on by Send "
                .. d.loggingOn .. "x, off " .. d.loggingOff .. "x; saved across relog: saved " .. p.saved .. ", restored " .. p.restored
                .. ", too old " .. p.droppedTtl .. ", other character " .. p.otherChar .. ", bad " .. p.droppedBad)
        end
        local k = x.capture.kill
        say("  kill evidence (Hodir, Thorim, Freya, Mimiron, Algalon): settle reads " .. k.settleReads .. ", amendments "
            .. k.amendments .. ", chest opens " .. k.lootOpens .. " (matched " .. k.lootMatched .. ", source "
            .. tostring(k.lootSource) .. ", last name " .. tostring(k.lastLootName) .. "), UNIT_FACTION " .. k.factionEvents)
    elseif arg == "positions" or arg == "positions on" or arg == "positions off" then
        if arg == "positions" then
            say("Positions: " .. (E.positionsEnabled() and "on" or "off") .. " (/wla enrich positions on | off)")
        else
            E.SetPositions(arg == "positions on")
            say("Positions: " .. (E.positionsEnabled() and "on" or "off"))
        end
    elseif arg == "drain" or arg:find("^drain ") then
        -- the automatic prompt is gone (owner decision 2026-12-18); this only opens the main window's Send button
        local n = E.Drain and E.Drain.pendingMessages and E.Drain.pendingMessages() or 0
        if _G.WowLogsUI and _G.WowLogsUI.Open then _G.WowLogsUI.Open() end
        say("The Send button is in the main window (/wla): " .. (n > 0 and (n .. " message(s) waiting.") or "nothing waiting."))
    elseif arg == "config" or arg == "options" or arg == "settings" then
        if E.UI and E.UI.open then E.UI.open() else say("Settings panel not available.") end
    else
        say(USAGE)
    end
end

-- E.reset(): drops orchestrator state and the module states below it (tests).
function E.reset()
    if S and S.watching then setWatch(false) end
    S = nil
end
