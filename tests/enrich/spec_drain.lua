-- Drain (the manual Send button of the main window): enable state, creation rules for the secure button, counting,
-- clicks, and the guarantee that no window ever opens by itself. Real relay and queue on the fake client.
-- Rewritten 2026-12-18 (owner decision): the automatic "Send to combat log" pop-up, its timers, sound, setting and
-- /wla enrich drain on|off are gone; every assertion about them was removed. Run with tests/enrich/run.js.

dofile("tests/enrich/load.lua")
local Fake = dofile("tests/enrich/fakeclient.lua")
local E = WowLogsEnrich
local Cap, Q, R, D = E.Capture, E.Queue, E.Relay, E.Drain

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

-- boot(): relay running in a raid, combat logging on, out of combat, Drain wired to the relay.
local function boot()
    local W = Fake.install()
    Fake.resetModules()
    Cap.skipModules = true
    W.logging = true
    W.inCombat = false
    W.snap = W.sf()
    R.hooks.onLanded = function(kind) D.onLanded(kind) end
    R.start()
    return W
end

local function pushE() return Cap.pushRecord("E", { v = 1, t = "E", obs = "x", sig = {} }) end
local function pushD() return Cap.pushRecord("D", { v = 1, t = "D", obs = "x", items = {} }) end

local function shownFrames(W)
    local n = 0
    for _, fr in ipairs(W.frames) do if fr.shown then n = n + 1 end end
    return n
end

-- attach(W): a main window stand-in (shown) with "N waiting" and the placeholder built on it; the secure button
-- (on UIParent) appears at the first refresh, out of combat.
local function attach(W)
    local parent = CreateFrame("Frame")
    parent:Show()
    local got = {}
    D.attach(parent, function(text, slot) got.text, got.slot = text, slot end)
    return parent, got
end

------------------------------------------------------------------ the pure enable-state function
do
    local function st(over)
        local inp = { pending = 2, dead = false, ghost = false, selfCombat = false, groupCombat = false, encounter = false }
        for k, v in pairs(over or {}) do inp[k] = v end
        return D.sendState(inp)
    end
    local s = st()
    check(s.enabled and s.reason == nil, "all clear with something waiting: enabled")
    eq(s.waiting, 2, "waiting carried")
    s = st({ pending = 0 })
    check(not s.enabled and s.reason:find("Nothing", 1, true) ~= nil, "nothing waiting: disabled, says so")
    s = st({ dead = true })
    check(not s.enabled and s.reason:find("dead", 1, true) ~= nil, "dead: disabled with a reason")
    s = st({ ghost = true })
    check(not s.enabled and s.reason:find("dead", 1, true) ~= nil, "ghost: disabled with a reason")
    s = st({ selfCombat = true })
    check(not s.enabled and s.reason:find("in combat", 1, true) ~= nil, "self in combat: disabled")
    s = st({ groupCombat = true })
    check(not s.enabled and s.reason:find("group", 1, true) ~= nil, "group member in combat: disabled")
    s = st({ encounter = true })
    check(not s.enabled and s.reason:find("boss fight", 1, true) ~= nil, "encounter active: disabled")
    s = st({ dead = true, selfCombat = true, groupCombat = true, encounter = true })
    check(not s.enabled and s.reason:find("dead", 1, true) ~= nil, "several at once: dead is the reason given")
    s = D.sendState({})
    check(not s.enabled and s.waiting == 0, "empty input: nothing waiting, disabled")
end

------------------------------------------------------------------ readInputs from the client API
do
    local W = boot()
    local i = D.readInputs()
    check(not i.dead and not i.ghost and not i.selfCombat and not i.groupCombat and not i.encounter, "all clear on the fake client")
    W.playerDead = true
    check(D.readInputs().dead, "dead read from UnitIsDeadOrGhost")
    W.playerDead = false
    _G.UnitIsGhost = function() return 1 end
    check(D.readInputs().ghost, "ghost read from UnitIsGhost")
    _G.UnitIsGhost = nil
    W.inCombat = true
    check(D.readInputs().selfCombat, "self in combat read")
    W.inCombat = false
    W.raidMembers = 25
    W.setUnit("raid17", { combat = true })
    check(D.readInputs().groupCombat, "raid17 in combat read")
    W.units.raid17 = nil
    check(not D.readInputs().groupCombat, "and clear again")
    W.raidMembers = 0
    _G.GetNumPartyMembers = function() return 4 end
    W.setUnit("party4", { combat = true })
    check(D.readInputs().groupCombat, "party4 in combat read (not in a raid)")
    _G.GetNumPartyMembers = nil
    local real = E.Encounter.isActive
    E.Encounter.isActive = function() return true end
    check(D.readInputs().encounter, "encounter active read")
    E.Encounter.isActive = real
    pushE(); pushD(); pushD()
    eq(D.readInputs().pending, 3, "pending = E + D messages")
end

------------------------------------------------------------------ nothing exists until the main window attaches it
do
    local W = boot()
    eq(W.calls.CreateFrame, 1, "only the relay frame exists")
    check(D.ui() == nil, "no button yet")
    pushE()
    eq(W.calls.CreateFrame, 1, "queueing an E record creates no frame")
    eq(D.stats().offered, 1, "counted")
    check(R.keepaliveLeft() > 40, "the keepalive request is kept")
end

------------------------------------------------------------------ secure button: UIParent child, never in the main window's tree
local function isDescendant(fr, root)
    local p = fr.parent
    local n = 0
    while p and n < 20 do
        if p == root then return true end
        p = p.parent
        n = n + 1
    end
    return false
end
do
    local W = boot()
    local parent, got = attach(W)
    local ui = D.ui()
    check(ui ~= nil and got.slot == ui.slot and got.text == ui.text, "built, onReady got text and placeholder")
    local b = ui.button
    check(b ~= nil and b.template:find("SecureActionButtonTemplate", 1, true) ~= nil, "the secure button exists (out of combat, window shown)")
    check(b.parent == _G.UIParent, "secure button is parented to UIParent")
    eq(b.attrs.type, "spell", "secure button casts a spell")
    eq(b.attrs.spell, "Fishing", "fishing (fallback name without GetSpellInfo)")
    eq(ui.text.text, "Nothing waiting", "nothing waiting: text")
    check(b.disabled, "nothing waiting: button disabled")
    check(b.shown and #b.points == 2 and b.points[1][2] == ui.slot, "shown, anchored to the plain placeholder")
    check(not got.slot.template:find("Secure", 1, true), "the placeholder is not secure")
    check(got.slot.parent == parent, "the placeholder lives in the main window")
    check(ui.tick.scripts.OnUpdate ~= nil and ui.tick.scripts.OnShow ~= nil and ui.tick.scripts.OnHide ~= nil, "refresh runs from a child frame of the main window")
    -- no frame in the main window's tree is secure, none has the secure button as an anchor target or child
    local bad = 0
    for _, fr in ipairs(W.frames) do
        if fr ~= parent and isDescendant(fr, parent) then
            if fr.template and fr.template:find("Secure", 1, true) then bad = bad + 1 end
            if fr.parent == b then bad = bad + 1 end
        end
    end
    eq(bad, 0, "no secure frame among the main window's descendants")
    check(not b.scripts.OnUpdate, "the secure button has no OnUpdate")
    -- hiding the main window (out of combat): the secure button hides and has no points
    parent:Hide()
    ui.tick.scripts.OnHide(ui.tick)
    check(not b.shown and #b.points == 0, "main window hidden: secure button hidden, no points")
    check(b.parent == _G.UIParent, "still parented to UIParent")
    check(not ui.ctl.events.PLAYER_REGEN_ENABLED and not ui.ctl.events.PLAYER_REGEN_DISABLED, "events unregistered while the window is hidden")
    W.fire("PLAYER_REGEN_ENABLED")
    check(not b.shown, "a regen event while the window is hidden does nothing")
    parent:Show()
    ui.tick.scripts.OnShow(ui.tick)
    check(b.shown and #b.points == 2, "main window shown again: anchored and shown")
    check(ui.ctl.events.PLAYER_REGEN_ENABLED and ui.ctl.events.PLAYER_REGEN_DISABLED, "events registered while it is shown")
    -- attach twice builds once
    local n = W.calls.CreateFrame
    D.attach(parent)
    eq(W.calls.CreateFrame, n, "attach is idempotent")
end

------------------------------------------------------------------ opened in combat: no secure button; REGEN_ENABLED brings it
do
    local W = boot()
    W.inCombat = true
    W.lockdown = true
    local parent, got = attach(W)
    local ui = D.ui()
    check(ui.button == nil, "window opened in combat: the secure button is not created")
    check(got.slot ~= nil, "the placeholder is there, so the row does not jump")
    pushE()
    eq(ui.text.text, "1 waiting", "the count still works in combat")
    W.fire("PLAYER_REGEN_DISABLED")
    check(ui.button == nil, "still none")
    W.inCombat = false
    W.lockdown = false
    W.fire("PLAYER_REGEN_ENABLED")
    check(ui.button ~= nil and ui.button.shown, "combat ends with the window shown: created, anchored, shown")
    eq(ui.button.attrs.spell, "Fishing", "attributes set out of combat")
    check(not ui.button.disabled, "and enabled (something waits, all clear)")
end

------------------------------------------------------------------ REGEN_DISABLED hides it and clears points; REGEN_ENABLED restores only when the window is shown
do
    local W = boot()
    local parent = attach(W)
    local ui = D.ui()
    local b = ui.button
    pushE()
    check(b.shown and #b.points == 2, "out of combat: shown and anchored")
    W.inCombat = true          -- the event handler runs before lockdown starts
    W.fire("PLAYER_REGEN_DISABLED")
    W.lockdown = true
    check(not b.shown and #b.points == 0, "REGEN_DISABLED: hidden and points cleared")
    -- nothing touches it in lockdown
    local n = #b.callLog
    D.refreshUi()
    W.advance(3)
    W.castFail("SPELL_FAILED_NOT_READY"); W.castFail("SPELL_FAILED_NOT_READY")
    ui.tick.scripts.OnHide(ui.tick)            -- the main window closed in combat
    parent:Hide()
    parent:Show()
    ui.tick.scripts.OnShow(ui.tick)            -- and opened again in combat
    D.onEnqueue("E")
    D.hideSecure(); D.syncSecure()
    eq(#b.callLog, n, "no method of the secure button is called in lockdown (window shown, hidden, shown, refreshes)")
    W.inCombat = false
    W.lockdown = false
    W.fire("PLAYER_REGEN_ENABLED")
    check(b.shown and #b.points == 2, "REGEN_ENABLED with the window shown: anchored and shown again")
    -- window hidden when combat ends: stays hidden
    W.inCombat = true
    W.fire("PLAYER_REGEN_DISABLED")
    W.lockdown = true
    ui.tick.scripts.OnHide(ui.tick)
    parent:Hide()
    W.inCombat = false
    W.lockdown = false
    W.fire("PLAYER_REGEN_ENABLED")
    check(not b.shown and #b.points == 0, "REGEN_ENABLED with the window hidden: stays hidden")
end

------------------------------------------------------------------ count and enable state follow the queue and the situation
do
    local W = boot()
    local parent, got = attach(W)
    local ui = D.ui()
    pushE()
    eq(ui.text.text, "1 waiting", "an E record: 1 waiting at once")
    check(not ui.button.disabled, "all clear: enabled")
    pushD(); pushD()
    eq(ui.text.text, "3 waiting", "E + 2 D: 3 waiting")

    W.playerDead = true
    D.refreshUi()
    check(ui.button.disabled and ui.button.shown, "dead: disabled (out of combat, so Disable is allowed)")
    check(ui.state.reason:find("dead", 1, true) ~= nil, "dead: reason kept for the tooltip")
    W.playerDead = false
    D.refreshUi()
    check(not ui.button.disabled, "alive: enabled again")

    W.inCombat = true
    D.refreshUi()
    check(not ui.button.shown, "self in combat: the secure button is hidden (the placeholder is greyed)")
    check(not ui.state.enabled and ui.state.reason:find("in combat", 1, true) ~= nil, "self in combat: state disabled")
    W.inCombat = false
    D.refreshUi()
    check(ui.button.shown and not ui.button.disabled, "out of combat: back, enabled")
    W.setUnit("raid5", { combat = true })
    D.refreshUi()
    check(ui.button.disabled, "group member in combat: disabled")
    W.units.raid5 = nil
    local real = E.Encounter.isActive
    E.Encounter.isActive = function() return true end
    D.refreshUi()
    check(ui.button.disabled, "encounter active: disabled")
    E.Encounter.isActive = real
    D.refreshUi()
    check(not ui.button.disabled, "all clear again: enabled")

    -- land everything: nothing waiting, disabled and grey
    for _ = 1, 8 do W.castFail("SPELL_FAILED_NOT_READY") end
    eq(Q.size("E") + Q.size("D"), 0, "all landed")
    eq(ui.text.text, "Nothing waiting", "landing refreshed the text at once")
    check(ui.button.disabled, "nothing waiting: disabled")
    eq(D.stats().landed, 3, "E/D landings counted")
    -- other lanes do not count
    Cap.pushRecord("C", { v = 1, t = "C", obs = "x" })
    eq(ui.text.text, "Nothing waiting", "a C record is not counted")
end

------------------------------------------------------------------ hidden window: nothing is redrawn; OnShow catches up; 2 Hz
do
    local W = boot()
    local parent = attach(W)
    local ui = D.ui()
    parent:Hide()
    pushE()
    eq(ui.text.text, "Nothing waiting", "window hidden: no redraw")
    parent:Show()
    ui.tick.scripts.OnShow(ui.tick)
    eq(ui.text.text, "1 waiting", "OnShow redraws")
    Q.push("D", { "[[WLOG_E1_s_x_1/1_00000000]]y" }, W.now)   -- not through Capture: no hook, only the 2 Hz tick can see it
    ui.tick.scripts.OnUpdate(ui.tick, 0.2)
    eq(ui.text.text, "1 waiting", "0.2 s: below the 0.5 s step, no redraw")
    ui.tick.scripts.OnUpdate(ui.tick, 0.4)
    eq(ui.text.text, "2 waiting", "0.6 s: redrawn (2 Hz)")
    check(D.REFRESH_SEC >= 0.5, "refresh step is at most 2 Hz")
end

------------------------------------------------------------------ a click: keepalive 45 s before the cast, works outside the instance
do
    local W = boot()
    local parent = attach(W)
    local ui = D.ui()
    pushE()
    W.advance(60)   -- the record's own keepalive is over
    W.instance.type = "none"
    W.fire("ZONE_CHANGED_NEW_AREA")   -- (queue not empty: the 120 s leave window opens here, then lapses below)
    W.advance(130)
    check(not R.isActive(), "outside the instance, no keepalive: relay inactive")
    ui.button.scripts.PreClick(ui.button)
    check(R.isActive(), "PreClick put the relay in scope before the cast")
    local left = R.keepaliveLeft()
    check(left > 44 and left <= 45, "keepalive of 45 s (" .. tostring(left) .. ")")
    eq(D.stats().clicks, 1, "click counted")
    W.advance(30)
    ui.button.scripts.PreClick(ui.button)
    check(R.keepaliveLeft() > 44, "renewed per click")
    -- the click's failed cast (fishing without a pole) twice: first applies, second lands
    W.castFail("SPELL_FAILED_EQUIPPED_ITEM_CLASS")
    W.castFail("SPELL_FAILED_EQUIPPED_ITEM_CLASS")
    eq(Q.size("E"), 0, "E landed through the button's failed cast, outside the instance")
    eq(ui.text.text, "Nothing waiting", "nothing waiting afterwards")
    check(W.sfEqual(W.snap), "globals restored")
end

------------------------------------------------------------------ never a window by itself: E/D enqueued while dead and in combat
do
    local W = boot()
    W.playerDead = true
    W.inCombat = true
    W.fire("PLAYER_REGEN_DISABLED")
    local frames = W.calls.CreateFrame
    check(pushE(), "E queued while dead in combat")
    check(pushD(), "D queued while dead in combat")
    W.advance(60)
    eq(shownFrames(W), 0, "no frame shown (dead, in combat, no main window)")
    eq(W.calls.CreateFrame, frames, "no frame created")
    eq(W.calls.PlaySound, nil, "no sound")
    W.inCombat = false
    W.fire("PLAYER_REGEN_ENABLED")
    W.advance(60)
    eq(shownFrames(W), 0, "still nothing after combat ends and a minute passes")
    W.playerDead = false
    W.advance(120)
    eq(shownFrames(W), 0, "nothing alive and out of combat either")
    eq(W.calls.CreateFrame, frames, "still no frame created")
end
do
    -- with the main window present, only it (and, out of combat, the secure button) is shown, never a second window
    local W = boot()
    local parent = attach(W)
    W.playerDead = true
    W.inCombat = true
    W.fire("PLAYER_REGEN_DISABLED")
    W.lockdown = true
    pushE(); pushD()
    W.advance(60)
    eq(shownFrames(W), 1, "only the main window itself is shown (secure button hidden in combat)")
    check(not D.ui().button.shown, "button hidden while dead in combat")
    check(D.panel == nil and D.show == nil and D.hide == nil and D.isShown == nil, "the pop-up API is gone")
end

------------------------------------------------------------------ tooltip text
do
    local W = boot()
    local s = D.sendState({ pending = 3 })
    local lines = D.tooltipLines(s, true, 1, 2, nil)
    local all = {}
    for _, l in ipairs(lines) do all[#all + 1] = l[1] end
    local txt = table.concat(all, "\n")
    check(txt:find("1 boss result", 1, true) ~= nil and txt:find("2 drop", 1, true) ~= nil, "says what is waiting")
    check(txt:find("about once a second until it says nothing waiting", 1, true) ~= nil, "click-rate hint")
    check(txt:find("Fishing", 1, true) == nil, "learned: no fishing fallback line")
    lines = D.tooltipLines(s, false, 1, 2, nil)
    all = {}
    for _, l in ipairs(lines) do all[#all + 1] = l[1] end
    txt = table.concat(all, "\n")
    check(txt:find("hasn't learned Fishing: press any ability on cooldown instead", 1, true) ~= nil, "no Fishing: fallback line")
    s = D.sendState({ pending = 3, dead = true })
    lines = D.tooltipLines(s, true, 1, 2, "Combat logging is off. Turn it on with /combatlog.")
    all = {}
    for _, l in ipairs(lines) do all[#all + 1] = l[1] end
    txt = table.concat(all, "\n")
    check(txt:find("You are dead", 1, true) ~= nil, "disabled: the reason is in the tooltip")
    check(txt:find("/combatlog", 1, true) ~= nil, "logging-off note shown")
    lines = D.tooltipLines(D.sendState({ pending = 0 }), true, 0, 0, nil)
    check(lines[2][1]:find("Nothing is waiting", 1, true) ~= nil, "nothing waiting text")
end

------------------------------------------------------------------ Fishing: localized name, and a character that has not learned it
do
    local W = boot()
    _G.GetSpellInfo = function(x)
        if x == D.SPELL_ID or x == "Angeln" then return "Angeln" end
        return nil
    end
    attach(W)
    eq(D.ui().button.attrs.spell, "Angeln", "the spellbook's name of Fishing is used")
    check(D.knowsFishing(), "learned")
    _G.GetSpellInfo = function(x) if x == D.SPELL_ID then return "Angeln" end return nil end
    check(not D.knowsFishing(), "the by-name lookup answers nil: not learned")
    _G.GetSpellInfo = nil
end

------------------------------------------------------------------ a character without Fishing finishes with its own failed casts
do
    local W = boot()
    _G.GetSpellInfo = function(x) if x == D.SPELL_ID then return "Fishing" end return nil end
    attach(W)
    pushE()
    W.instance.type = "none"
    W.fire("ZONE_CHANGED_NEW_AREA")
    W.advance(200)
    R.requestKeepalive(45)
    W.castFail("SPELL_FAILED_NOT_READY")
    W.castFail("SPELL_FAILED_NOT_READY")
    eq(Q.size("E"), 0, "landed on the player's own failed casts")
    eq(D.ui().text.text, "Nothing waiting", "done")
    _G.GetSpellInfo = nil
end

------------------------------------------------------------------ stand-down: nothing is offered, the keepalive is refused
do
    local W = boot()
    W.setAlc(true, true)
    W.fire("ZONE_CHANGED_NEW_AREA")
    R.stop()
    D.onEnqueue("E")
    eq(D.stats().offered, 0, "relay stopped: nothing offered")
    check(not R.requestKeepalive(45), "no keepalive")
end

------------------------------------------------------------------ the old saved setting is tolerated and ignored
do
    local W = boot()
    _G.WowLogsAddonDB = { meta = { enrich = { enabled = true, drain = false } } }
    attach(W)
    check(pushE(), "E queued with an old drain = false saved")
    eq(D.ui().text.text, "1 waiting", "the old value changes nothing")
    check(E.drainEnabled == nil and E.SetDrain == nil, "the setting API is gone")
    check(D.isEnabled == nil and D.setEnabled == nil, "and the module's too")
    local said = {}
    E.hooks.say = function(t) said[#said + 1] = t end
    local opened = 0
    _G.WowLogsUI = { Open = function() opened = opened + 1 end }
    E.HandleCommand("drain")
    eq(opened, 1, "/wla enrich drain opens the main window")
    check(said[#said]:find("1 message", 1, true) ~= nil, "and says what is waiting")
    E.HandleCommand("drain on")
    E.HandleCommand("drain off")
    eq(opened, 3, "drain on|off are aliases too")
    _G.WowLogsUI = nil
    E.HandleCommand("drain")   -- no main window module: no error
    check(E.status().drain ~= nil, "status has the drain stats")
    check(E.statusLine ~= nil and E.statusLine():find("queue", 1, true) ~= nil, "status line fine")
    _G.WowLogsAddonDB = nil
end

------------------------------------------------------------------ stop (enrichment off) is harmless and leaves the button
do
    local W = boot()
    attach(W)
    pushE()
    D.stop()
    check(D.ui() ~= nil, "the button stays")
    E.Queue.clear()
    D.refreshUi()
    eq(D.ui().text.text, "Nothing waiting", "queue cleared: nothing waiting")
    D.reset()
    check(D.ui() == nil, "reset forgets it (tests)")
end

print(string.format("drain spec: %d checks, %d failures", checks, failures))
if failures > 0 then error("drain spec failed") end
