-- Offline tests of src/Enrich/Relay.lua (chunk relay through SPELL_FAILED_* globals) on fengari against the
-- fake 3.3.5a client. Run with tests/enrich/run.js.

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

local function msg(tag, n)
    local out = {}
    for i = 1, n or 1 do out[i] = "[[WLOG_E1_s_" .. tag .. "_" .. i .. "/" .. (n or 1) .. "_00000000]]body" .. tag .. i end
    return out
end
local function chunkOf(tag, i, n)
    return "[[WLOG_E1_s_" .. tag .. "_" .. (i or 1) .. "/" .. (n or 1) .. "_00000000]]body" .. tag .. (i or 1)
end

-- boot(): fresh client, instance = raid, logging on, in combat, relay started with an empty queue.
local function boot()
    local W = Fake.install()
    Fake.resetModules()
    W.logging = true
    W.inCombat = true
    W.snap = W.sf()
    R.start()
    W.fire("PLAYER_REGEN_DISABLED")
    return W
end

local function relayFrame(W)
    return W.frames[1]
end

------------------------------------------------------------------ the list: the Companion's 43 names, in its order
do
    eq(#R.GLOBALS, 43, "43 fail-reason globals")
    eq(R.GLOBALS[1], "SPELL_FAILED_NOT_READY", "NOT_READY ('Not yet recovered') is first")
    eq(R.GLOBALS[#R.GLOBALS], "SPELL_FAILED_EQUIPPED_ITEM_CLASS", "EQUIPPED_ITEM_CLASS (fishing without a pole) is last")
    local seen, dup = {}, false
    for _, n in ipairs(R.GLOBALS) do
        if seen[n] then dup = true end
        seen[n] = true
    end
    check(not dup, "no name twice")
    for _, n in ipairs({ "SPELL_FAILED_INTERRUPTED_COMBAT", "SPELL_FAILED_MOREPOWERFULSPELLACTIVE", "SPELL_FAILED_CUSTOM_ERROR_32",
        "SPELL_FAILED_NOT_HERE", "SPELL_FAILED_CASTER_AURASTATE", "SPELL_FAILED_SPELL_IN_PROGRESS", "SPELL_FAILED_STUNNED" }) do
        check(seen[n], n .. " is on the list")
    end
end

------------------------------------------------------------------ not started: nothing happens
do
    local W = Fake.install()
    Fake.resetModules()
    W.logging = true
    W.inCombat = true
    local snap = W.sf()
    Q.push("E", msg("e"), W.now)
    W.fire("PLAYER_REGEN_DISABLED")
    W.advance(30)
    W.castFail()
    eq(#W.sfWrites, 0, "never started: no global written")
    eq(W.calls.CreateFrame, 0, "never started: no frame")
    eq(W.calls.RegisterEvent, 0, "never started: no event registered")
    check(not R.stop(), "stop without start is a no-op")
    eq(W.calls.CreateFrame, 0, "stop without start creates nothing")
end

------------------------------------------------------------------ scope: logging + (raid/party instance, in or out of combat), nothing else
-- Changed 2026-12-18 (owner decision): the in-combat requirement is gone, so "party instance + logging but out of
-- combat: not active" became "active", and "combat over: scope exit at once" became "still active".
do
    local W = Fake.install()
    Fake.resetModules()
    local snap = W.sf()
    W.instance.type = "none"   -- start outside an instance (a later exit with data queued would open the 120 s window)
    Q.push("E", msg("e"), W.now)
    R.start()
    local fr = relayFrame(W)
    check(fr.events.PLAYER_REGEN_DISABLED and fr.events.ADDON_ACTION_BLOCKED, "scope + taint events registered")
    check(fr.events.PLAYER_ENTERING_WORLD and fr.events.ZONE_CHANGED_NEW_AREA, "zone events registered (the scope is re-read there)")
    check(not fr.events.COMBAT_LOG_EVENT_UNFILTERED, "CLEU not registered outside the scope")
    eq(fr.scripts.OnUpdate, nil, "no OnUpdate outside the scope")

    W.inCombat = true
    W.fire("PLAYER_REGEN_DISABLED")
    check(not R.isActive(), "logging off: not active")

    W.logging = true
    W.fire("PLAYER_REGEN_DISABLED")
    check(not R.isActive(), "outside an instance, in combat: not active")
    W.inCombat = false
    W.fire("PLAYER_REGEN_ENABLED")
    check(not R.isActive(), "outside an instance, out of combat: not active")
    eq(R.keepaliveLeft(), 0, "outside an instance with no keepalive: none was opened")

    W.instance.type = "party"
    W.fire("ZONE_CHANGED_NEW_AREA")
    check(R.isActive(), "party instance + logging, OUT of combat: active")
    check(fr.events.COMBAT_LOG_EVENT_UNFILTERED, "CLEU registered while active")
    eq(fr.scripts.OnUpdate, nil, "no OnUpdate while active (no timer)")
    check(not R.isDirty() and W.sfEqual(snap), "activation writes nothing: the first failed cast does")
    eq(#W.sfWrites, 0, "no global written at activation")

    W.inCombat = true
    W.fire("PLAYER_REGEN_DISABLED")
    check(R.isActive(), "party instance + logging + combat: still active")

    -- the first failed cast carries the client's own text and only applies the head
    local r1 = W.castFail("SPELL_FAILED_NOT_READY")
    eq(r1, "orig:SPELL_FAILED_NOT_READY", "first failed cast of the scope carries the original text")
    check(R.isDirty(), "first failed cast applies the chunk")
    for _, n in ipairs(R.GLOBALS) do
        eq(_G[n], chunkOf("e"), n .. " carries the chunk")
    end
    eq(_G.SPELL_FAILED_NOT_STANDING, "orig:SPELL_FAILED_NOT_STANDING", "unlisted global untouched")

    -- combat ends: the scope does NOT change (regen events are harmless), the chunk stays applied
    W.inCombat = false
    W.fire("PLAYER_REGEN_ENABLED")
    check(R.isActive() and R.isDirty(), "combat over: still active, chunk still applied")
    eq(R.keepaliveLeft(), 0, "no keepalive involved")
    local landed = W.castFail("SPELL_FAILED_NOT_READY")
    eq(landed, chunkOf("e"), "an out-of-combat failed cast carries the chunk")
    eq(Q.size("E"), 0, "E landed out of combat")
    check(W.sfEqual(snap), "queue empty: restored at once")

    -- logging off ends it even inside the instance
    W.logging = false
    W.fire("PLAYER_REGEN_ENABLED")
    check(not R.isActive(), "logging off: inactive in the instance")
    check(not fr.events.COMBAT_LOG_EVENT_UNFILTERED, "CLEU unregistered on scope exit")
end

------------------------------------------------------------------ leaving the instance: 120 s keepalive only when data is queued
do
    local W = boot()
    local snap = W.snap
    W.inCombat = false
    W.fire("PLAYER_REGEN_ENABLED")
    check(R.isActive(), "inside the instance, out of combat: active")
    Q.push("E", msg("e"), W.now)
    W.castFail("SPELL_FAILED_NOT_READY")
    check(R.isDirty(), "chunk applied")
    W.instance.type = "none"
    W.fire("ZONE_CHANGED_NEW_AREA")
    local left = R.keepaliveLeft()
    check(left > 119 and left <= 120, "left the instance with E queued: keepalive of 120 s (" .. tostring(left) .. ")")
    check(R.isActive(), "still active right after leaving")
    check(relayFrame(W).scripts.OnUpdate ~= nil, "expiry pump installed")
    W.advance(100)
    check(R.isActive(), "active 100 s after leaving")
    local landed = W.castFail("SPELL_FAILED_NOT_READY")
    eq(landed, chunkOf("e"), "data goes out after leaving (outside the instance)")
    W.advance(30)
    check(not R.isActive(), "inactive after the 120 s")
    check(W.sfEqual(snap), "restored")
    eq(relayFrame(W).scripts.OnUpdate, nil, "pump removed itself")
    -- going back in works again, and the next exit is judged afresh
    W.instance.type = "raid"
    W.fire("PLAYER_ENTERING_WORLD")
    check(R.isActive(), "back inside: active")
    W.instance.type = "none"
    W.fire("ZONE_CHANGED_NEW_AREA")
    eq(R.keepaliveLeft(), 0, "left again with an empty queue: no keepalive")
    check(not R.isActive(), "and inactive at once")
end
do
    -- empty queue: no keepalive, inactive at once
    local W = boot()
    W.inCombat = false
    check(R.isActive(), "in the instance")
    W.instance.type = "none"
    W.fire("ZONE_CHANGED_NEW_AREA")
    eq(R.keepaliveLeft(), 0, "queue empty when leaving: no keepalive")
    check(not R.isActive(), "inactive at once")
    eq(R.stats().keepalives, 0, "no keepalive counted")
    eq(relayFrame(W).scripts.OnUpdate, nil, "no pump")
end
do
    -- leaving through a loading screen (leaving world, then entering the new zone)
    local W = boot()
    Q.push("D", msg("d"), W.now)
    W.fire("PLAYER_LEAVING_WORLD")
    W.instance.type = "none"
    W.fire("PLAYER_ENTERING_WORLD")
    check(R.keepaliveLeft() > 119, "zoning out with a drop record queued: 120 s keepalive")
    check(R.isActive(), "active outside")
end
do
    -- a stand-down never gets a keepalive
    local W = boot()
    W.setAlc(true, true)
    W.fire("ZONE_CHANGED_NEW_AREA")
    Q.push("E", msg("e"), W.now)
    W.instance.type = "none"
    W.fire("ZONE_CHANGED_NEW_AREA")
    eq(R.keepaliveLeft(), 0, "standing down: no leave keepalive")
end

------------------------------------------------------------------ landing: ack, next chunk applied at once, restore when empty
do
    local W = boot()
    local snap = W.snap
    Q.push("E", msg("e"), W.now)
    Q.push("C", msg("c"), W.now)
    W.castFail("SPELL_FAILED_OUT_OF_RANGE")                  -- applies e
    check(R.isDirty(), "applied on the first failed cast")
    local landed = W.castFail("SPELL_FAILED_OUT_OF_RANGE")
    eq(landed, chunkOf("e"), "the chunk is what the client logs")
    eq(W.log[#W.log], chunkOf("e"), "log carries the chunk byte for byte")
    eq(Q.stats().landed, 1, "landed counter")
    check(R.isDirty(), "next chunk applied in the same step, no pause")
    eq(_G.SPELL_FAILED_NOT_READY, chunkOf("c"), "the next message is the one applied")
    local c = W.castFail("SPELL_FAILED_NOT_READY")
    eq(c, chunkOf("c"), "second message lands")
    eq(Q.size(), 0, "queue empty")
    check(not R.isDirty() and W.sfEqual(snap), "queue empty: restored at once, byte-identical")
    eq(R.stats().eagerRestores, 1, "eager restore counted")

    -- noise events pass without effect
    W.cleuNoise(500)
    eq(Q.size(), 0, "noise ignored")
    check(W.sfEqual(snap), "noise leaves the globals alone")

    -- UIErrorsFrame: chunk text is hidden, other text shown
    local before = #W.uiShown
    _G.UIErrorsFrame:AddMessage("Out of range")
    eq(#W.uiShown, before + 1, "normal error text still shown")
    for _, m in ipairs(W.uiShown) do check(m:sub(1, 7) ~= "[[WLOG_", "no chunk text reached UIErrorsFrame") end
end

------------------------------------------------------------------ SPELL_FAILED_NOT_READY ("Not yet recovered") lands
do
    local W = boot()
    Q.push("E", msg("e"), W.now)
    W.castFail("SPELL_FAILED_NOT_READY")
    local landed = W.castFail("SPELL_FAILED_NOT_READY")
    eq(landed, chunkOf("e"), "a cooldown failure carries the chunk")
    eq(Q.stats().landed, 1, "and counts as landed")
end

------------------------------------------------------------------ the drain cast's global lands
do
    local W = boot()
    Q.push("E", msg("e"), W.now)
    W.castFail("SPELL_FAILED_EQUIPPED_ITEM_CLASS")
    local landed = W.castFail("SPELL_FAILED_EQUIPPED_ITEM_CLASS")
    eq(landed, chunkOf("e"), "fishing without a pole carries the chunk")
end

------------------------------------------------------------------ C-built strings cannot be overwritten: re-applied, never dropped
do
    local W = boot()
    Q.push("E", msg("e"), W.now)
    Q.push("C", msg("c"), W.now)
    W.castFail("SPELL_FAILED_NOT_READY")
    for _ = 1, 150 do W.castFail(nil, nil, "Not enough rage") end
    eq(Q.stats().reapplied, 150, "every eaten failed cast is a re-apply")
    check(R.isDirty() and Q.size("E") == 1, "150 misses: the chunk is still the head, nothing dropped")
    eq(_G.SPELL_FAILED_NOT_READY, chunkOf("e"), "still applied")
    W.castFail("SPELL_FAILED_NOT_READY")
    eq(Q.size("E"), 0, "a covered failure lands it at last")
    eq(_G.SPELL_FAILED_NOT_READY, chunkOf("c"), "then the lane moves on")
end

------------------------------------------------------------------ any source counts, a landing needs only the prefix
do
    local W = boot()
    Q.push("E", msg("e"), W.now)
    W.castFail("SPELL_FAILED_NOT_READY", "0xF130008063000101")
    local landed = W.castFail("SPELL_FAILED_NOT_READY", "0x0600000000000B02")
    eq(landed, chunkOf("e"), "a pet's or another unit's failed cast carries it too")
    eq(Q.size(), 0, "and lands it")
end

------------------------------------------------------------------ multi-chunk completes before anything new; order E, C, H
do
    local W = boot()
    local snap = W.snap
    Q.push("H", msg("h"), W.now)
    Q.push("C", msg("c"), W.now)
    Q.push("E", msg("e", 2), W.now)
    local order = {}
    W.castFail("SPELL_FAILED_MOVING")
    for i = 1, 6 do
        local r = W.castFail("SPELL_FAILED_MOVING")
        if r:sub(1, 7) == "[[WLOG_" then order[#order + 1] = r:match("_s_(%a%d?)_") or r end
        if i == 1 then Q.push("E", msg("n"), W.now) end   -- a later E must not cut in on the running message
    end
    eq(table.concat(order, ","), "e,e,n,c,h", "multi-chunk completes first; then E, C, H")
    eq(Q.size(), 0, "queue drained")
    check(W.sfEqual(snap), "originals restored after the whole run")
end

------------------------------------------------------------------ a higher-priority message queued mid-flight: the applied chunk lands first
do
    local W = boot()
    Q.push("H", msg("h"), W.now)
    W.castFail("SPELL_FAILED_MOVING")
    eq(_G.SPELL_FAILED_MOVING, chunkOf("h"), "H applied")
    Q.push("E", msg("e"), W.now)
    local r = W.castFail("SPELL_FAILED_MOVING")
    eq(r, chunkOf("h"), "the chunk that was applied is the one that lands")
    eq(Q.size("H"), 0, "and it is H that leaves the queue, not E")
    eq(Q.size("E"), 1, "E is still waiting")
    eq(_G.SPELL_FAILED_MOVING, chunkOf("e"), "E is applied next")
end

------------------------------------------------------------------ a chunk expiring in the queue while applied: restore
do
    local W = boot()
    Q.push("H", msg("h"), W.now)
    W.castFail("SPELL_FAILED_MOVING")
    check(R.isDirty(), "H applied")
    W.advance(61)
    W.castFail("SPELL_FAILED_MOVING")
    check(not R.isDirty() and W.sfEqual(W.snap), "H expired (ttl 60 s): restored on the next failed cast")
    eq(Q.size(), 0, "gone from the queue")
end

------------------------------------------------------------------ keepalive: active out of combat and outside an instance, never without logging
-- (changed 2026-12-18: the test first leaves the instance, since out of combat inside it the relay is now active anyway)
do
    local W = boot()
    local snap = W.snap
    W.inCombat = false
    W.instance.type = "none"
    W.fire("ZONE_CHANGED_NEW_AREA")
    check(not R.isActive(), "out of combat and outside an instance: inactive")
    Q.push("E", msg("e"), W.now)
    check(R.requestKeepalive(45), "keepalive accepted while running")
    check(R.isActive(), "keepalive: active out of combat")
    check(relayFrame(W).scripts.OnUpdate ~= nil, "expiry pump installed")
    W.instance.type = "none"
    W.fire("ZONE_CHANGED_NEW_AREA")
    check(R.isActive(), "keepalive: active outside an instance")
    W.castFail("SPELL_FAILED_EQUIPPED_ITEM_CLASS")
    local landed = W.castFail("SPELL_FAILED_EQUIPPED_ITEM_CLASS")
    eq(landed, chunkOf("e"), "a click-made failed cast carries the chunk out of combat")
    check(W.sfEqual(snap), "restored after it")
    W.advance(30)
    check(R.isActive(), "still inside the 45 s window")
    W.advance(20)
    check(not R.isActive(), "window over: scope exit")
    eq(relayFrame(W).scripts.OnUpdate, nil, "pump removed itself")

    -- never with logging off
    R.requestKeepalive(45)
    check(R.isActive(), "keepalive again")
    W.logging = false
    W.castFail("SPELL_FAILED_NOT_READY")
    check(not R.isActive(), "logging off ends it at the next failed cast")
    W.logging = true
    R.stop()
    check(not R.requestKeepalive(45), "keepalive refused while not running")
end

------------------------------------------------------------------ keepalive without logging never activates
do
    local W = Fake.install()
    Fake.resetModules()
    R.start()
    R.requestKeepalive(45)
    check(not R.isActive(), "logging off: keepalive cannot activate")
    eq(R.canCarry(), "logging", "canCarry says why")
end

------------------------------------------------------------------ logging turned off mid-fight
do
    local W = boot()
    Q.push("E", msg("e"), W.now)
    W.castFail("SPELL_FAILED_NOT_READY")
    check(R.isDirty(), "applied")
    W.logging = false
    W.castFail("SPELL_FAILED_NOT_READY")
    check(not R.isActive(), "logging off: scope exit on the next failed cast")
    check(W.sfEqual(W.snap), "originals restored")
    check(not relayFrame(W).events.COMBAT_LOG_EVENT_UNFILTERED, "CLEU unregistered on scope exit")
end

------------------------------------------------------------------ stand-down covers every global of the list, drain included
do
    for _, mode in ipairs({ "present at start", "appears mid-fight" }) do
        local W = Fake.install()
        Fake.resetModules()
        W.logging = true
        W.inCombat = true
        local snap = W.sf()
        if mode == "present at start" then W.setAlc(true, true) end
        Q.push("E", msg("e"), W.now)
        R.start()
        W.fire("PLAYER_REGEN_DISABLED")
        if mode == "appears mid-fight" then
            W.castFail("SPELL_FAILED_NOT_READY")
            check(R.isDirty(), mode .. ": was relaying")
            W.setAlc(true, true)
        end
        for _ = 1, 5 do W.castFail("SPELL_FAILED_NOT_READY") end
        check(not R.isActive() and not R.isDirty(), mode .. ": not active")
        for _, n in ipairs(R.GLOBALS) do
            eq(_G[n], "orig:" .. n, mode .. ": " .. n .. " back to the original")
        end
        check(W.sfEqual(snap), mode .. ": nothing left rewritten")
        R.requestKeepalive(45)
        check(not R.isActive(), mode .. ": keepalive cannot wake it")
        eq(R.canCarry(), "standdown", mode .. ": canCarry says stand-down")
        if mode == "present at start" then eq(#W.sfWrites, 0, mode .. ": not one write") end
    end
end

------------------------------------------------------------------ logout / leaving world / stop restore
do
    for _, ev in ipairs({ "PLAYER_LOGOUT", "PLAYER_LEAVING_WORLD" }) do
        local W = boot()
        Q.push("E", msg("e"), W.now)
        W.castFail("SPELL_FAILED_NOT_READY")
        check(R.isDirty(), ev .. ": applied first")
        W.fire(ev)
        check(not R.isDirty() and W.sfEqual(W.snap), ev .. ": restored")
        W.fire("PLAYER_ENTERING_WORLD")
        check(R.isActive(), ev .. ": scope re-evaluated on entering world")
    end
    local W = boot()
    Q.push("E", msg("e"), W.now)
    W.castFail("SPELL_FAILED_NOT_READY")
    R.stop()
    check(not R.isDirty() and W.sfEqual(W.snap), "stop restores")
    local fr = relayFrame(W)
    local n = 0
    for _ in pairs(fr.events) do n = n + 1 end
    eq(n, 0, "stop unregisters every event")
    eq(fr.scripts.OnUpdate, nil, "stop clears OnUpdate")
    W.fire("PLAYER_REGEN_DISABLED")
    check(W.sfEqual(W.snap), "events after stop do nothing")
end

------------------------------------------------------------------ errors never strand a dirty set
do
    local W = boot()
    Q.push("E", msg("e"), W.now)
    W.castFail("SPELL_FAILED_NOT_READY")
    local orig = Q.ack
    Q.ack = function() error("boom") end
    W.castFail("SPELL_FAILED_NOT_READY")
    Q.ack = orig
    eq(R.stats().errors, 1, "handler error counted, not propagated")
    W.castFail("SPELL_FAILED_NOT_READY")
    W.castFail("SPELL_FAILED_NOT_READY")
    eq(Q.size(), 0, "the next failed casts recover and land it")
    check(not R.isDirty() and W.sfEqual(W.snap), "and the set is clean again")
end

------------------------------------------------------------------ taint breaker
do
    local W = boot()
    local tripped
    R.hooks.onTrip = function(a, f) tripped = a .. ":" .. f end
    Q.push("E", msg("e"), W.now)
    W.castFail("SPELL_FAILED_NOT_READY")
    W.fire("ADDON_ACTION_BLOCKED", "SomeOtherAddon", "Func")
    check(R.isDirty() and not R.isTripped(), "other addon's taint event is ignored")
    W.fire("ADDON_ACTION_FORBIDDEN", "WowLogsAddon", "TargetUnit()")
    check(R.isTripped(), "taint naming us trips the breaker")
    check(not R.isDirty() and W.sfEqual(W.snap), "tripped: restored")
    check(not R.isStarted(), "tripped: relay stopped")
    eq(tripped, "WowLogsAddon:TargetUnit()", "onTrip hook called")
    W.fire("PLAYER_REGEN_DISABLED")
    check(W.sfEqual(W.snap), "tripped: stays off")
    R.clearTrip()
    check(not R.isTripped(), "clearTrip")
end

------------------------------------------------------------------ landed hook
do
    local W = boot()
    local kinds = {}
    R.hooks.onLanded = function(k) kinds[#kinds + 1] = k end
    Q.push("E", msg("e"), W.now)
    Q.push("C", msg("c"), W.now)
    for _ = 1, 3 do W.castFail("SPELL_FAILED_NOT_READY") end
    eq(table.concat(kinds, ","), "E,C", "onLanded called once per landed chunk with its lane")
end

------------------------------------------------------------------ allow-list filtering at start
do
    local W = Fake.install()
    Fake.resetModules()
    W.sfStore.SPELL_FAILED_NO_TARGETS = nil
    W.sfStore.SPELL_FAILED_MOVING = 42   -- not a string
    W.logging = true
    W.inCombat = true
    R.start()
    eq(R.stats().names, 41, "non-string and missing globals are filtered out")
    Q.push("E", msg("e"), W.now)
    W.fire("PLAYER_REGEN_DISABLED")
    W.castFail("SPELL_FAILED_NOT_READY")
    eq(_G.SPELL_FAILED_MOVING, 42, "a non-string global is never touched")
    R.stop()
    eq(_G.SPELL_FAILED_MOVING, 42, "and never restored over")
end

print(string.format("relay spec: %d checks, %d failures", checks, failures))
if failures > 0 then error("relay spec failed") end
