-- Send window (src/Enrich/SendWindow.lua), the combat logging toggle of the Send buttons (Drain.onSendClick) and the
-- persistence of lanes E and D (src/Enrich/Persist.lua). Owner decisions 2026-12-19. Real relay, queue and drain on
-- the fake client. Run with tests/enrich/run.js.

dofile("tests/enrich/load.lua")
local Fake = dofile("tests/enrich/fakeclient.lua")
local E = WowLogsEnrich
local Cap, Q, R, D, SW, P = E.Capture, E.Queue, E.Relay, E.Drain, E.SendWindow, E.Persist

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

-- boot(opts): relay + send window + persistence running, enrichment enabled in the saved settings, in a raid.
local function boot(opts)
    opts = opts or {}
    local W = Fake.install()
    Fake.resetModules()
    Cap.skipModules = true
    W.logging = opts.logging ~= false
    W.inCombat = false
    _G.WowLogsAddonDB = { meta = { enrich = { enabled = true } } }
    _G.WowLogsAddonCharDB = opts.sv
    R.hooks.onLanded = function(kind) D.onLanded(kind) end
    R.start()
    SW.start()
    P.start()
    return W
end

local function pushE() return Cap.pushRecord("E", { v = 1, t = "E", obs = "x", sig = {} }) end
local function pushD() return Cap.pushRecord("D", { v = 1, t = "D", obs = "x", items = {} }) end
local function waiting() return Q.size("E") + Q.size("D") end

local function leave(W)
    W.instance.type = "none"
    W.fire("ZONE_CHANGED_NEW_AREA")
end
local function enter(W)
    W.instance.type = "raid"
    W.fire("PLAYER_ENTERING_WORLD")
end
local function shown() return SW.isShown() end
local function click(b) b.scripts.PreClick(b) end
-- lands everything E/D by failed casts (the relay needs to be in scope: keepalive or instance)
local function landAll(W)
    for _ = 1, 40 do
        if waiting() == 0 then return end
        W.castFail("SPELL_FAILED_NOT_READY")
    end
end
local function lines(win)
    local out = {}
    for _, fs in ipairs(win.lines) do if fs.text and fs.text ~= "" then out[#out + 1] = fs.text end end
    return table.concat(out, "\n")
end

------------------------------------------------------------------ leaving an instance alive with E/D waiting: shown once
do
    local W = boot()
    pushE(); pushD()
    check(not shown(), "nothing opens by itself while inside")
    leave(W)
    check(shown(), "left the instance with E and D waiting: window shown")
    eq(SW.window().parent, _G.UIParent, "the window is parented to UIParent")
    eq(SW.stats().mode, "exit", "mode exit")
    local win = SW.window()
    check(win.points[1][1] == "CENTER" and win.points[1][5] < 0, "centred horizontally, below the screen centre (clear of the StaticPopups)")
    local txt = lines(win)
    check(txt:find("1 boss result and 1 drop not in your combat log yet", 1, true) ~= nil, "says how many are waiting")
    check(txt:find("Click Send about once a second until it says all sent", 1, true) ~= nil, "click-rate hint")
    check(txt:find("Combat logging is off", 1, true) == nil, "logging is on: no logging line")
    check(win.send.template:find("SecureActionButtonTemplate", 1, true) ~= nil, "secure Send button")
    eq(win.send.attrs.spell, "Fishing", "casts Fishing")
    check(win.send.parent == win, "button is a child of the window")
    check(not win.send.disabled, "out of combat, all clear: Send enabled")
    W.fire("PLAYER_ENTERING_WORLD")
    W.fire("ZONE_CHANGED_NEW_AREA")
    eq(SW.stats().shownExit, 1, "further zone events outside do not show it again")
    eq(SW.stats().shown, 1, "shown once")
    check(SW.window().shown, "still shown")
end

------------------------------------------------------------------ the fishing fallback and the logging line
do
    local W = boot({ logging = false })
    _G.GetSpellInfo = function(x) if x == D.SPELL_ID then return "Fishing" end return nil end
    pushE()
    leave(W)
    local txt = lines(SW.window())
    check(txt:find("hasn't learned Fishing: press any ability on cooldown instead", 1, true) ~= nil, "no Fishing: fallback line")
    check(txt:find("Combat logging is off - it will be switched on just for this and off again afterwards.", 1, true) ~= nil, "logging off: the explanation")
    _G.GetSpellInfo = nil
end

------------------------------------------------------------------ nothing waiting: no window
do
    local W = boot()
    leave(W)
    check(not shown() and SW.window() == nil, "nothing waiting: no window, none built")
    -- other lanes do not count
    local W2 = boot()
    Cap.pushRecord("C", { v = 1, t = "C", obs = "x" })
    Q.push("L", { "[[WLOG_L1_s_x_1/1_00000000]]y" }, W2.now)
    leave(W2)
    check(not shown(), "only C and L waiting: no window")
end

------------------------------------------------------------------ dead or a ghost on leaving: none now, shown when alive outside
do
    local W = boot()
    pushE()
    W.playerDead = true
    leave(W)
    check(not shown(), "dead on leaving: not shown")
    check(SW.stats().awaitAlive, "waiting for the player to be alive")
    W.fire("PLAYER_ALIVE")   -- released to a graveyard: still a ghost
    check(not shown(), "PLAYER_ALIVE while still a ghost: not shown")
    W.playerDead = false
    W.fire("PLAYER_UNGHOST")
    check(shown(), "PLAYER_UNGHOST outside with data waiting: shown")
    eq(SW.stats().shownAlive, 1, "counted as shown after being alive")
end
do
    local W = boot()
    pushE()
    W.playerDead = true
    leave(W)
    W.playerDead = false
    Q.clear()
    W.fire("PLAYER_UNGHOST")
    check(not shown(), "alive but nothing waiting any more: not shown")
end
do
    -- dead on leaving, then the player re-enters the instance: never shown afterwards
    local W = boot()
    pushE()
    W.playerDead = true
    leave(W)
    enter(W)
    W.playerDead = false
    W.fire("PLAYER_ALIVE")
    check(not shown() and not SW.stats().awaitAlive, "re-entered while dead: the later alive event shows nothing")
end

------------------------------------------------------------------ re-entering the instance hides it / never shows
do
    local W = boot()
    pushE()
    leave(W)
    check(shown(), "shown outside")
    enter(W)
    check(not shown() and not SW.window().shown, "re-entered the instance: hidden")
    pushD()
    check(not shown(), "a new D inside the instance does not reopen it")
    leave(W)
    check(shown(), "leaving again with data waiting: shown again (a new exit)")
end

------------------------------------------------------------------ combat: hidden at REGEN_DISABLED, no secure calls in lockdown
do
    local W = boot()
    pushE()
    leave(W)
    local win = SW.window()
    local send = win.send
    W.inCombat = true
    W.fire("PLAYER_REGEN_DISABLED")
    W.lockdown = true
    check(not shown() and not win.shown, "REGEN_DISABLED hides the window")
    local n, nw = #send.callLog, #win.callLog
    W.advance(5)
    pushD()
    W.castFail("SPELL_FAILED_NOT_READY")
    W.fire("ZONE_CHANGED_NEW_AREA")
    W.fire("PLAYER_CAMPING")
    SW.refresh(); SW.close(); SW.tryShow("exit")
    eq(#send.callLog, n, "no method of the secure button is called in lockdown")
    eq(#win.callLog, nw, "no method of the window is called in lockdown")
    check(not shown(), "nothing reopens it in combat")
    W.inCombat = false
    W.lockdown = false
    W.fire("PLAYER_REGEN_ENABLED")
    check(shown(), "combat over, still outside with data waiting: shown again")
    -- but not when the player went back in meanwhile
    W.inCombat = true
    W.fire("PLAYER_REGEN_DISABLED")
    W.lockdown = true
    W.instance.type = "raid"
    W.lockdown = false
    W.inCombat = false
    W.fire("PLAYER_REGEN_ENABLED")
    check(not shown(), "combat over inside an instance: not shown")
end
do
    -- never shown while in combat in the first place
    local W = boot()
    pushE()
    W.inCombat = true
    leave(W)
    check(not shown() and SW.window() == nil, "leaving the instance in combat: no window, none built")
end

------------------------------------------------------------------ closing: not for the same batch, again for a new D
do
    local W = boot()
    pushE()
    leave(W)
    SW.window().close.scripts.OnClick()
    check(not shown() and not SW.window().shown, "Close hides it")
    eq(SW.stats().closedByPlayer, 1, "counted")
    W.fire("ZONE_CHANGED_NEW_AREA")
    W.fire("PLAYER_CAMPING")
    check(not shown(), "not reopened for the same batch (zone event, camping)")
    pushD()
    check(shown(), "a new D queued since: reopened")
    SW.window().close.scripts.OnClick()
    W.fire("PLAYER_QUITING")
    check(not shown(), "closed again: stays closed")
    enter(W); leave(W)
    check(not shown(), "a later exit with no new message since the close: still closed")
    enter(W)
    pushE()
    check(not shown(), "a new E inside the instance does not open it")
    leave(W)
    check(shown(), "new E since the close, leaving: shown")
end

------------------------------------------------------------------ all sent: closes after 3 s
do
    local W = boot()
    pushE()
    leave(W)
    local win = SW.window()
    landAll(W)    -- the Send click's keepalive is not needed: the leave keepalive (120 s) is open
    eq(waiting(), 0, "everything landed")
    check(lines(win):find("All sent", 1, true) ~= nil, "All sent shown")
    check(shown(), "still shown right after")
    W.advance(2)
    check(shown(), "2 s later: still shown")
    W.advance(2)
    check(not shown() and not win.shown, "closed about 3 s after all sent")
    pushD()
    check(shown(), "a new D afterwards: reopened")
end

------------------------------------------------------------------ logging toggle
do
    -- off -> on at the first click -> off when all sent
    local W = boot({ logging = false })
    pushE(); pushD()
    leave(W)
    local win = SW.window()
    check(not W.logging, "logging off before the click")
    click(win.send)
    check(W.logging, "the first click turned logging on")
    eq(#W.loggingSets, 1, "once")
    click(win.send)
    eq(#W.loggingSets, 1, "a second click does not touch it")
    check(R.keepaliveLeft() > 44, "keepalive requested by the click")
    landAll(W)
    check(not W.logging, "all sent: logging off again")
    eq(#W.loggingSets, 2, "on, then off")
    check(W.loggingSets[1] == true and W.loggingSets[2] == false, "in that order")
    W.advance(30)
    eq(#W.loggingSets, 2, "and only once")
    check(W.sfEqual(W.sf()), "globals fine")
end
do
    -- already on: never touched
    local W = boot({ logging = true })
    pushE()
    leave(W)
    click(SW.window().send)
    landAll(W)
    eq(#W.loggingSets, 0, "logging was already on: never touched")
    check(W.logging, "still on")
end
do
    -- something else turns it off between clicks: the next click turns it on again, one off at the end
    local W = boot({ logging = false })
    pushE(); pushD(); pushD()
    leave(W)
    local win = SW.window()
    click(win.send)
    W.logging = false                       -- an auto-logger WeakAura on a zone change, say
    click(win.send)
    check(W.logging, "the next click turned it on again")
    eq(#W.loggingSets, 2, "two ons")
    landAll(W)
    check(not W.logging, "off at the end")
    eq(#W.loggingSets, 3, "exactly one off")
    check(W.loggingSets[3] == false, "last call was off")
end
do
    -- closing the window early restores it
    local W = boot({ logging = false })
    pushE()
    leave(W)
    click(SW.window().send)
    check(W.logging, "on")
    SW.window().close.scripts.OnClick()
    check(not W.logging, "closing the window with data still waiting: logging off again")
    eq(#W.loggingSets, 2, "on, off")
    eq(waiting(), 1, "the data is still queued")
end
do
    -- the keepalive lapses: off
    local W = boot({ logging = false })
    pushE()
    leave(W)
    click(SW.window().send)
    W.advance(60)
    check(W.logging, "60 s after the click: still on (the 120 s leave window and the click's 45 s)")
    W.advance(70)
    check(not W.logging, "keepalive lapsed: off")
    eq(#W.loggingSets, 2, "one on, one off")
end
do
    -- 10 minutes: off, although clicks keep the keepalive alive
    local W = boot({ logging = false })
    pushE()
    leave(W)
    local send = SW.window().send
    click(send)
    for _ = 1, 26 do
        W.advance(25)
        if W.logging then click(send) end
    end
    check(not W.logging, "after 10 minutes: off")
    local offs = 0
    for _, v in ipairs(W.loggingSets) do if v == false then offs = offs + 1 end end
    eq(offs, 1, "one off")
end
do
    -- the main window's Send button follows the same rule
    local W = boot({ logging = false })
    local parent = CreateFrame("Frame")
    parent:Show()
    D.attach(parent, function() end)
    pushE()
    local b = D.ui().button
    click(b)
    check(W.logging, "main window button: logging turned on")
    parent:Hide()
    D.ui().tick.scripts.OnHide(D.ui().tick)
    check(not W.logging, "main window closed: off again")
    eq(#W.loggingSets, 2, "on, off")
    -- with the send window open as well, closing the main window leaves it on
    local W2 = boot({ logging = false })
    local parent2 = CreateFrame("Frame")
    parent2:Show()
    D.attach(parent2, function() end)
    pushE()
    leave(W2)
    click(D.ui().button)
    parent2:Hide()
    D.ui().tick.scripts.OnHide(D.ui().tick)
    check(W2.logging, "the send window is still open: logging stays on")
    SW.window().close.scripts.OnClick()
    check(not W2.logging, "and goes off when that one closes")
end
do
    -- stand-down: a click does not touch logging
    local W = boot({ logging = false })
    pushE()
    leave(W)
    local send = SW.window().send
    W.setAlc(true, true)
    click(send)
    eq(#W.loggingSets, 0, "Companion present: logging never touched")
end

------------------------------------------------------------------ logout countdown
do
    local W = boot()
    pushE()
    W.fire("PLAYER_CAMPING")
    check(shown(), "logout countdown with data waiting, inside the instance: shown")
    eq(SW.stats().mode, "logout", "mode logout")
    W.fire("ZONE_CHANGED_NEW_AREA")
    check(shown(), "a logout window does not go away because we are inside")
    local W2 = boot()
    W2.fire("PLAYER_QUITING")
    check(not shown(), "quit countdown with nothing waiting: nothing")
    local W3 = boot()
    pushD()
    leave(W3)
    SW.window().close.scripts.OnClick()
    local W4 = boot()
    pushD()
    W4.playerDead = true
    W4.fire("PLAYER_QUITING")
    check(not shown(), "dead: nothing")
    W4.playerDead = false
    W4.inCombat = true
    W4.fire("PLAYER_CAMPING")
    check(not shown(), "in combat: nothing")
    W4.inCombat = false
    W4.fire("PLAYER_QUITING")
    check(shown(), "quit countdown with data waiting: shown")
    W4.fire("PLAYER_LOGOUT")
    check(true, "logout event is harmless")
end
do
    -- outside an instance too
    local W = boot()
    W.instance.type = "none"
    pushE()
    W.fire("PLAYER_CAMPING")
    check(shown(), "logout countdown outside an instance: shown")
    W.fire("PLAYER_LOGOUT")
end
do
    -- logout releases logging we turned on
    local W = boot({ logging = false })
    pushE()
    W.fire("PLAYER_CAMPING")
    check(shown(), "shown (inside the instance, via the countdown)")
    click(SW.window().send)
    check(W.logging, "on")
    W.fire("PLAYER_LOGOUT")
    check(not W.logging, "PLAYER_LOGOUT: off again")
end

------------------------------------------------------------------ nothing while the Companion is present, or enrichment is off
do
    local W = boot()
    pushE()
    W.setAlc(true, true)
    leave(W)
    check(not shown(), "ALC present: nothing")
    local W2 = boot()
    pushE()
    _G.WowLogsAddonDB.meta.enrich.enabled = false
    leave(W2)
    check(not shown(), "enrichment off: nothing")
    local W3 = boot()
    pushE()
    SW.stop()
    leave(W3)
    check(not shown(), "stopped module: nothing")
end

------------------------------------------------------------------ events: registered only while started
do
    local W = Fake.install()
    Fake.resetModules()
    local before = W.calls.RegisterEvent
    SW.start(); P.start()
    local n = 0
    for _, fr in ipairs(W.frames) do for _ in pairs(fr.events) do n = n + 1 end end
    eq(n, 9 + 3, "9 events for the send window, 3 for persistence")
    SW.stop(); P.stop()
    n = 0
    for _, fr in ipairs(W.frames) do for _ in pairs(fr.events) do n = n + 1 end end
    eq(n, 0, "all unregistered on stop")
    -- the whole orchestrator: off registers nothing, on starts both, off again stops both
    local W2 = Fake.install()
    Fake.resetModules()
    E.evaluate()
    eq(W2.calls.RegisterEvent, 0, "enrichment off: no event registered")
    _G.WowLogsAddonDB = { meta = { enrich = { enabled = true } } }
    E.evaluate()
    check(SW.stats().started and P.stats().started, "enrichment on: both started")
    E.SetEnabled(false)
    check(not SW.stats().started and not P.stats().started, "enrichment off: both stopped")
end

------------------------------------------------------------------ persistence
local function lastDb() return _G.WowLogsAddonCharDB end
-- what the client would write to disk and read back: a deep copy (a module reset must not reach into it)
local function copy(t)
    if type(t) ~= "table" then return t end
    local o = {}
    for k, v in pairs(t) do o[k] = copy(v) end
    return o
end
do
    local W = boot()
    pushE(); pushD()
    Q.push("L", { "[[WLOG_L1_s_x_1/1_00000000]]y" }, W.now)
    Q.push("G", { "[[WLOG_G1_s_x_1/1_00000000]]y" }, W.now)
    Q.push("H", { "[[WLOG_H1_s_x_1/1_00000000]]y" }, W.now)
    Q.push("P", { "[[WLOG_P1_s_x_1/1_00000000]]y" }, W.now)
    Q.push("N", { "[[WLOG_N1_s_x_1/1_00000000]]y" }, W.now)
    Cap.pushRecord("C", { v = 1, t = "C", obs = "x" })
    local e1 = Q.export({ "E" })[1]
    W.fire("PLAYER_LEAVING_WORLD")
    local p = lastDb() and lastDb().pending
    check(p ~= nil, "saved at PLAYER_LEAVING_WORLD")
    eq(p.v, 1, "format version")
    eq(p.guid, W.playerGuid, "the character GUID")
    eq(p.savedAt, math.floor(W.wallSec), "wall-clock stamp (time())")
    eq(#p.msgs, 2, "only E and D")
    eq(p.msgs[1].k, "E", "E first"); eq(p.msgs[2].k, "D", "then D")
    check(p.msgs[1].c[1] == e1.chunks[1], "chunks unchanged (same message id)")
    local kinds = {}
    for _, m in ipairs(p.msgs) do kinds[m.k] = true end
    check(not kinds.L and not kinds.G and not kinds.H and not kinds.P and not kinds.N and not kinds.C, "L/G/H/P/N/C never persisted")

    -- a new session, 60 s later, same character: restored
    local sv = copy(lastDb())
    W.advance(60)
    local wallLater = W.wallSec
    local W2 = Fake.install()
    W2.wallSec = wallLater
    Fake.resetModules()
    Cap.skipModules = true
    W2.logging = true
    _G.WowLogsAddonDB = { meta = { enrich = { enabled = true } } }
    _G.WowLogsAddonCharDB = sv
    R.hooks.onLanded = function(kind) D.onLanded(kind) end
    R.start(); SW.start(); P.start()
    eq(waiting(), 0, "fresh session: empty before the world is entered")
    W2.fire("PLAYER_ENTERING_WORLD")
    eq(Q.size("E"), 1, "E restored"); eq(Q.size("D"), 1, "D restored")
    eq(Q.size("L") + Q.size("G"), 0, "nothing else")
    local e2 = Q.export({ "E" }, W2.now)[1]
    check(e2.chunks[1] == e1.chunks[1], "same chunks, same message id")
    check(e2.age > 59 and e2.age < 62, "age carried over: " .. tostring(e2.age))
    check(lastDb().pending == nil, "the saved entry is cleared after the restore")
    pushE()
    W2.fire("PLAYER_ENTERING_WORLD")
    eq(Q.size("E"), 2, "restored only once per session")
    eq(P.stats().restored, 2, "counted")
    check(not shown(), "restoring shows no window")
    W2.fire("PLAYER_LOGOUT")
    eq(#lastDb().pending.msgs, 3, "saved again at logout (2 E + 1 D)")
end
do
    -- within the TTL of one lane but not the other: E and D are both 1800 s here, so make the age differ
    local W = boot()
    pushE()
    W.advance(900)
    pushD()
    W.fire("PLAYER_LOGOUT")
    local sv0, wallAtSave = copy(lastDb()), W.wallSec
    local function newSession(advance)
        local Wn = Fake.install()
        Wn.wallSec = wallAtSave + advance
        Fake.resetModules()
        Cap.skipModules = true
        Wn.logging = true
        _G.WowLogsAddonDB = { meta = { enrich = { enabled = true } } }
        _G.WowLogsAddonCharDB = copy(sv0)
        R.start(); SW.start(); P.start()
        Wn.fire("PLAYER_ENTERING_WORLD")
        return Wn
    end
    newSession(10)
    eq(Q.size("E"), 1, "within the TTL: E kept (age 910 s)")
    eq(Q.size("D"), 1, "D kept")
    newSession(1000)
    eq(Q.size("E"), 0, "E (900 s old + 1000 s offline = 1900 s) is past its 30 minutes: dropped")
    eq(Q.size("D"), 1, "D (1000 s old) is within its 30 minutes: kept")
    eq(P.stats().droppedTtl, 1, "the drop is counted")
    check(lastDb().pending == nil, "entry cleared")
end
do
    -- everything past the TTL
    local W = boot()
    pushE(); pushD()
    W.fire("PLAYER_LOGOUT")
    local sv = copy(lastDb())
    local Wn = Fake.install()
    Wn.wallSec = W.wallSec + 1900
    Fake.resetModules()
    Cap.skipModules = true
    _G.WowLogsAddonDB = { meta = { enrich = { enabled = true } } }
    _G.WowLogsAddonCharDB = sv
    R.start(); SW.start(); P.start()
    Wn.fire("PLAYER_ENTERING_WORLD")
    eq(waiting(), 0, "31 minutes later: both dropped")
    check(lastDb().pending == nil, "entry cleared")
end
do
    -- another character: dropped, entry cleared
    local W = boot()
    pushE(); pushD()
    W.fire("PLAYER_LOGOUT")
    local sv = copy(lastDb())
    local Wn = Fake.install()
    Wn.wallSec = W.wallSec + 30
    Wn.playerGuid = "0x0600000000000B02"
    Fake.resetModules()
    Cap.skipModules = true
    _G.WowLogsAddonDB = { meta = { enrich = { enabled = true } } }
    _G.WowLogsAddonCharDB = sv
    R.start(); SW.start(); P.start()
    Wn.fire("PLAYER_ENTERING_WORLD")
    eq(waiting(), 0, "another character GUID: nothing restored")
    eq(P.stats().otherChar, 1, "counted")
    check(lastDb().pending == nil, "entry cleared")
end
do
    -- partly sent message: resumes at the first unsent chunk soon after, from the start later; saved entries with junk are refused
    local function session(advance, svIn, build)
        local Wn = Fake.install()
        Wn.wallSec = 1765700000 + advance
        Fake.resetModules()
        Cap.skipModules = true
        Wn.logging = true
        _G.WowLogsAddonDB = { meta = { enrich = { enabled = true } } }
        _G.WowLogsAddonCharDB = svIn
        R.start(); SW.start(); P.start()
        if build then build(Wn) end
        return Wn
    end
    local chunks = { "[[WLOG_E1_s_m_1/3_00000000]]a", "[[WLOG_E1_s_m_2/3_00000000]]b", "[[WLOG_E1_s_m_3/3_00000000]]c" }
    local W = session(0, nil, function(Wn)
        Q.push("E", chunks, Wn.now)
        Q.ack()   -- first chunk landed
    end)
    check(Q.export({ "E" })[1].idx == 2, "setup: one chunk landed")
    W.fire("PLAYER_LOGOUT")
    local sv = copy(lastDb())
    local W2 = session(30, sv)
    W2.fire("PLAYER_ENTERING_WORLD")
    local m = Q.export({ "E" })[1]
    eq(m.idx, 2, "30 s later: resumes at the first unsent chunk")
    eq(#m.chunks, 3, "all chunks kept")
    -- later than RESUME_SEC: resent whole
    local W3 = session(0, nil, function(Wn) Q.push("E", chunks, Wn.now); Q.ack() end)
    W3.fire("PLAYER_LOGOUT")
    local sv3 = copy(lastDb())
    local W4 = session(600, sv3)
    W4.fire("PLAYER_ENTERING_WORLD")
    eq(Q.export({ "E" })[1].idx, 1, "10 minutes later: the whole message again")
    -- junk
    local junk = { pending = { v = 1, guid = W.playerGuid, savedAt = 1765700000, msgs = {
        { k = "L", age = 1, idx = 1, c = { chunks[1] } },            -- wrong lane
        { k = "E", age = 1, idx = 1, c = { "not a chunk" } },        -- no prefix
        { k = "E", age = "x", idx = 1, c = { chunks[1] } },          -- bad age
        { k = "D", age = 1, idx = 1, c = {} },                       -- no chunks
        { k = "D", age = 1, idx = 99, c = { chunks[1] } },           -- idx out of range: from the start
    } } }
    local W5 = session(5, junk)
    W5.fire("PLAYER_ENTERING_WORLD")
    eq(Q.size("E"), 0, "junk E dropped")
    eq(Q.size("D"), 1, "the one valid D kept")
    eq(Q.export({ "D" })[1].idx, 1, "out-of-range idx restarts at chunk 1")
    eq(P.stats().droppedBad, 4, "four bad entries counted")
    local W6 = session(5, { pending = "garbage" })
    W6.fire("PLAYER_ENTERING_WORLD")
    eq(waiting(), 0, "a garbage entry restores nothing and does not raise")
    eq(P.stats().errors, 0, "no errors")
end
do
    -- nothing queued: the entry is removed; enrichment off: removed too
    local W = boot()
    pushE()
    W.fire("PLAYER_LEAVING_WORLD")
    check(lastDb().pending ~= nil, "saved")
    Q.clear()
    W.fire("PLAYER_LEAVING_WORLD")
    check(lastDb().pending == nil, "nothing queued: entry removed")
    pushE()
    W.fire("PLAYER_LOGOUT")
    check(lastDb().pending ~= nil, "saved at logout")
    P.stop()
    check(lastDb().pending == nil, "module stopped (enrichment off or stand-down): entry removed")
    W.fire("PLAYER_LOGOUT")
    check(lastDb().pending == nil, "and nothing is written while stopped")
end
do
    -- restored data is offered like fresh data: it rides the relay and the batch counter moves
    local W = boot()
    pushE()
    W.fire("PLAYER_LOGOUT")
    local sv = copy(lastDb())
    local Wn = Fake.install()
    Wn.wallSec = W.wallSec + 5
    Fake.resetModules()
    Cap.skipModules = true
    Wn.logging = true
    _G.WowLogsAddonDB = { meta = { enrich = { enabled = true } } }
    _G.WowLogsAddonCharDB = sv
    R.hooks.onLanded = function(kind) D.onLanded(kind) end
    R.start(); SW.start(); P.start()
    Wn.fire("PLAYER_ENTERING_WORLD")
    check(D.enqueueSeq() >= 1, "counted as a queued message")
    landAll(Wn)
    eq(waiting(), 0, "the restored message lands through failed casts")
end

print(string.format("send window spec: %d checks, %d failures", checks, failures))
if failures > 0 then error("send window spec failed") end
