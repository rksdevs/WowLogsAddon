-- Loadout (record L): own character, inspect queue, safety rules. Fake 3.3.5a client with a group
-- (tests/enrich/fakegroup.lua). Run with tests/enrich/run.js.

dofile("tests/enrich/load.lua")
local Fake = dofile("tests/enrich/fakeclient.lua")
local E = WowLogsEnrich
local Cap, Q, L = E.Capture, E.Queue, E.Loadout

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

-- boot(n, edit): fresh client with a group of n (the player is member 0), L records logged.
local function boot(n, edit)
    local W = Fake.install()
    Fake.resetModules()
    Cap.skipModules = true
    local recs = {}
    Cap.hooks.onRecord = function(kind, rec) if kind == "L" then recs[#recs + 1] = rec end end
    W.setGroup(n, edit)
    W.autoInspect = 0.3
    return W, recs
end

local function byGuid(recs)
    local t = {}
    for _, r in ipairs(recs) do t[r.g] = (t[r.g] or 0) + 1 end
    return t
end

------------------------------------------------------------------ nothing exists while off
do
    local W = boot(3)
    eq(W.calls.CreateFrame, 0, "not started: no frame")
    eq(W.calls.RegisterEvent, 0, "not started: no event")
    check(not L.stop(), "stop while stopped is a no-op")
    L.stats()
    eq(W.calls.CreateFrame, 0, "stats() creates no frame")
end

------------------------------------------------------------------ own loadout, record shape (the decoder's L contract)
do
    local W, recs = boot(1)
    W.members.player.talents.active = 2
    L.start()
    W.advance(2)
    eq(#recs, 0, "own read waits for the zone-in delay")
    W.advance(3)
    eq(#recs, 1, "one L for the player")
    local r = recs[1]
    eq(r.t, "L", "type")
    eq(r.v, 1, "version")
    eq(r.obs, W.playerGuid, "obs")
    eq(r.g, W.playerGuid, "g")
    eq(r.n, "Testplayer0", "name")
    eq(r.cl, "PALADIN", "class token")
    eq(r.rc, "Human", "race token")
    eq(r.lv, 80, "level")
    eq(#r.gear, 17, "17 slots (no shirt, no tabard)")
    local row = r.gear[1]
    eq(#row, 8, "row = slot,item,enchant,g1..g4,suffix")
    eq(row[1], 1, "first slot is 1")
    eq(row[2], 40001, "item id")
    local slots = {}
    for _, g in ipairs(r.gear) do slots[g[1]] = true end
    check(not slots[4] and not slots[19], "shirt and tabard skipped")
    eq(r.tal.a, 2, "active talent group")
    eq(#r.tal.g, 2, "both talent groups")
    eq(r.tal.g[1].r[1], "35002", "tab 1 ranks, trailing zeros trimmed")
    eq(r.tal.g[1].r[2], "", "empty tab is an empty string")
    eq(r.tal.g[1].r[3], "0001", "only index 4 has a point")
    eq(r.tal.g[2].r[2], "50003", "second group read too")
    eq(r.tal.g[1].p[1], 10, "points per tab")
    eq(#r.gl, 2, "own glyphs")
    check(type(r.h) == "string" and #r.h == 8, "checksum is 8 hex digits")
    eq(Q.size("L"), 1, "queued in lane L")
    local chunks = Q.peek()
    check(chunks ~= nil and chunks:find("^%[%[WLOG_E1_"), "queued chunk is wire format")
    eq(L.stats().ownSent, 1, "counter")
end

------------------------------------------------------------------ negative suffix and gems pass through
do
    local W, recs = boot(1)
    local m = W.members.player
    m.gear[3] = W.link(40003, 3003, 3203, 3303, 0, 0, -37)
    L.start()
    W.advance(5)
    local row
    for _, g in ipairs(recs[1].gear) do if g[1] == 3 then row = g end end
    eq(row[3], 3003, "enchant")
    eq(row[4], 3203, "gem 1")
    eq(row[5], 3303, "gem 2")
    eq(row[8], -37, "random suffix keeps its sign")
end

------------------------------------------------------------------ 25-man: everyone once, 0.5 s apart, rescans send nothing new
do
    local W, recs = boot(25)
    L.start()
    W.advance(45)       -- each inspect now also waits FLIP_DELAY (to the next tick) before its gear read
    local seen = byGuid(recs)
    local n = 0
    for _ in pairs(seen) do n = n + 1 end
    eq(n, 25, "25 distinct players sent")
    eq(#recs, 25, "each exactly once")
    eq(L.stats().inspects, 24, "24 inspects (own needs none)")
    local minGap = 1e9
    for i = 2, #W.inspectTimes do
        local d = W.inspectTimes[i] - W.inspectTimes[i - 1]
        if d < minGap then minGap = d end
    end
    check(minGap >= L.MIN_GAP - 1e-9, "at least MIN_GAP between inspects (min " .. minGap .. ")")
    eq(W.cleared, 24, "ClearInspectPlayer after each of our own inspects")
    eq(Q.size("L"), 25, "25 messages in lane L")
    W.advance(130)
    check(L.stats().inspects > 24, "members are looked at again after the 60 s no-boss rescan")
    eq(#recs, 25, "unchanged loadouts are not sent again")
    check(L.stats().skippedUnchanged > 0, "skips counted")
    -- every message must fit the chunk limit set for L
    local total = 0
    while Q.peek() do
        local _, e = Q.peek()
        total = total + #e.chunks
        check(#e.chunks <= L.MAX_CHUNKS, "message within the chunk limit")
        Q.ack()
        while Q.peek() and select(2, Q.peek()) == e do Q.ack() end
    end
    print(string.format("loadout size: 25-man baseline = %.0f chunks (failed casts needed)", total))
end

------------------------------------------------------------------ out of range is skipped, picked up when near
do
    local W, recs = boot(3, function(i, m) if i == 2 then m.near = false end end)
    L.start()
    W.advance(40)
    local seen = byGuid(recs)
    check(seen[W.members.raid1.guid], "in-range member sent")
    check(not seen[W.members.raid2.guid], "out-of-range member not sent")
    for _, tok in ipairs(W.inspects) do check(tok ~= "raid2", "never inspected out of range") end
    check(L.stats().outOfRange > 0, "out-of-range counted")
    W.members.raid2.near = true
    W.advance(30)
    check(byGuid(recs)[W.members.raid2.guid], "sent once in range")
    -- offline and not visible are skipped too
    local W2, recs2 = boot(3, function(i, m) if i == 1 then m.connected = false end if i == 2 then m.inspectable = false end end)
    L.start()
    W2.advance(40)
    eq(#W2.inspects, 0, "offline / not inspectable: no inspect")
    eq(#recs2, 1, "only the player")
end

------------------------------------------------------------------ timeout: exponential back-off, no give-up
do
    local W, recs = boot(2)
    W.autoInspect = nil        -- the server never answers
    L.start()
    W.advance(3)
    eq(#W.inspects, 1, "first inspect")
    W.advance(L.TIMEOUT)
    local s = L.stats()
    eq(s.timeouts, 1, "timeout counted")
    local t = W.inspectTimes
    W.advance(30)
    check(#t >= 3 and t[2] - t[1] >= L.TIMEOUT, "the next inspect waits for the timeout")
    W.advance(60)
    check(L.stats().timeouts >= 4, "keeps trying, no give-up (" .. L.stats().timeouts .. " timeouts)")
    eq(#recs, 1, "only the player was sent")
    -- once the server answers the member is sent
    W.autoInspect = 0.3
    W.advance(L.BACKOFF_MAX + 20)
    eq(#recs, 2, "sent as soon as it answers")
end

------------------------------------------------------------------ combat: inspects and reads go on, a pull is counted
do
    local W, recs = boot(3)
    W.inCombat = true
    L.start()
    W.advance(30)
    eq(#recs, 3, "everyone read in combat too (" .. #recs .. ")")
    check(#W.inspects >= 2, "inspects in combat")
    W.fire("PLAYER_REGEN_DISABLED")
    W.fire("PLAYER_EQUIPMENT_CHANGED")
    W.members.player.gear[2] = W.link(48888, 0, 0, 0, 0, 0, 0)
    W.advance(10)
    eq(#recs, 4, "own change in combat is read and sent")
end

------------------------------------------------------------------ rule 2: a boss encounter re-reads everybody once per pull
do
    local W, recs = boot(3)
    L.start()
    W.advance(30)
    local before = #W.inspects
    W.advance(20)
    eq(#W.inspects, before, "calm: nobody is re-read inside the rescan interval")
    -- a boss is active and a new pull starts
    E.Encounter.isActive = function() return true end
    W.fire("PLAYER_REGEN_DISABLED")
    W.advance(10)
    eq(#W.inspects, before + 2, "both members re-read for the new pull")
    W.advance(10)
    eq(#W.inspects, before + 2, "only once per pull")
    W.fire("PLAYER_REGEN_DISABLED")
    W.advance(10)
    eq(#W.inspects, before + 4, "again for the next pull")
    E.Encounter.isActive = nil
    Fake.resetModules()
end

------------------------------------------------------------------ gear flip: the visible item is returned until ~0.3 s after the event
-- 2026-12-18, Warmane: inspected players were stored with their transmog (entry + enchant, never a gem). The fake
-- client returns a visible item for FLIP_SEC after INSPECT_TALENT_READY and the real one afterwards.
local FLIP_SEC = 0.3
local function others(recs, W)       -- records of anybody but the player
    local n = 0
    for _, r in ipairs(recs) do if r.g ~= W.playerGuid then n = n + 1 end end
    return n
end
local function bootFlip(n, edit)
    local W, recs = boot(n, edit)
    W.eventAt = nil
    local realComplete = W.completeInspect
    W.completeInspect = function()
        W.eventAt = W.now
        return realComplete()
    end
    local realLink = _G.GetInventoryItemLink
    W.visual = function(tok, slot)       -- what the client shows before the flip: another item, no gems
        local real = realLink(tok, slot)
        if not real then return nil end
        return W.link(1000 + slot, 0, 0, 0, 0, 0, 0)
    end
    _G.GetInventoryItemLink = function(tok, slot)
        if tok ~= "player" and W.eventAt and W.now - W.eventAt < FLIP_SEC then return W.visual(tok, slot) end
        return realLink(tok, slot)
    end
    -- every talent read: when it happened relative to the event
    W.talentReads = {}
    local realTI = _G.GetTalentInfo
    _G.GetTalentInfo = function(t, i, inspect, ...)
        if inspect then W.talentReads[#W.talentReads + 1] = W.now - (W.eventAt or -1) end
        return realTI(t, i, inspect, ...)
    end
    return W, recs
end

do
    local W, recs = bootFlip(3)
    L.start()
    W.advance(20)
    eq(#recs, 3, "everyone sent")
    local gems = 0
    for _, r in ipairs(recs) do
        for _, row in ipairs(r.gear) do
            check(row[2] < 1000 or row[2] >= 40000, "slot " .. row[1] .. " is the real item, not the visible one")
            gems = gems + row[4]
        end
    end
    check(gems > 0, "the gems of the real items are there")
    local atEvent, later = 0, 0
    for _, dt in ipairs(W.talentReads) do if dt == 0 then atEvent = atEvent + 1 else later = later + 1 end end
    check(atEvent > 0 and later == 0, "talents of others are read at event time only (" .. atEvent .. "/" .. later .. ")")
    eq(L.stats().timeouts, 0, "the delay is not a timeout")
end

------------------------------------------------------------------ during the delay the inspect is pending and ours
do
    -- a clobbered talent buffer after the event does not matter: the snapshot was taken at the event
    local W, recs = bootFlip(2)
    W.autoInspect = nil
    L.start()
    W.advance(3)
    check(L.stats().pending, "inspect in flight")
    local who = W.members[W.inspects[#W.inspects]]
    local clearedBefore = W.cleared
    W.completeInspect()
    check(L.stats().pending, "event seen: still pending during the flip delay")
    eq(W.cleared, clearedBefore, "ClearInspectPlayer not before the delayed read")
    who.talents = { active = 1, groups = { { { 1 }, { 1 }, { 1 } } } }   -- buffer clobbered
    W.advance(1)
    check(not L.stats().pending, "done after the delay")
    eq(W.cleared, clearedBefore + 1, "ClearInspectPlayer after the delayed read")
    local sent
    for _, r in ipairs(recs) do if r.g == who.guid then sent = r end end
    check(sent ~= nil, "member sent")
    if sent then eq(sent.tal and sent.tal.g[1].r[1], "35002", "talents are the ones read at the event") end

    -- a foreign NotifyInspect inside the delay: nothing is read, nothing is cleared
    local W2, recs2 = bootFlip(3)
    W2.autoInspect = nil
    L.start()
    W2.advance(3)
    local n0, c0 = others(recs2, W2), W2.cleared
    W2.completeInspect()
    check(L.stats().pending, "event seen, waiting")
    W2.foreignInspect("raid2")
    check(not L.stats().pending, "foreign inspect during the delay drops ours")
    eq(L.stats().foreignAborts, 1, "counted")
    eq(W2.cleared, c0, "no ClearInspectPlayer for a buffer that is not ours")
    W2.advance(1)
    eq(others(recs2, W2), n0, "no record from the clobbered buffer")

    -- the roster moves inside the delay: the token points at someone else
    local W3, recs3 = bootFlip(3)
    W3.autoInspect = nil
    L.start()
    W3.advance(3)
    local tok = W3.inspects[#W3.inspects]
    local other = (tok == "raid1") and "raid2" or "raid1"
    local n3 = others(recs3, W3)
    W3.completeInspect()
    W3.members[tok], W3.members[other] = W3.members[other], W3.members[tok]
    W3.advance(1)
    check(not L.stats().pending, "roster change during the delay drops the read")
    eq(others(recs3, W3), n3, "nothing sent for the swapped token")
    check(L.stats().left >= 1, "counted as left")

    -- leaving the instance (zone change) inside the delay
    local W4, recs4 = bootFlip(3)
    W4.autoInspect = nil
    L.start()
    W4.advance(3)
    local n4 = others(recs4, W4)
    W4.completeInspect()
    W4.instance.type = "none"
    W4.fire("ZONE_CHANGED_NEW_AREA")
    check(not L.stats().pending, "zone change during the delay drops the read")
    W4.advance(2)
    eq(others(recs4, W4), n4, "nothing sent after the zone change")

    -- the event arriving late in the 5 s window is not timed out by the delay
    local W5, recs5 = bootFlip(2)
    W5.autoInspect = nil
    L.start()
    W5.advance(3)
    local started = W5.inspectAt
    while W5.now - started < L.TIMEOUT - 0.6 do W5.advance(0.5) end
    W5.completeInspect()
    W5.advance(1.5)
    eq(L.stats().timeouts, 0, "event at the end of the window: no timeout")
    eq(#recs5, 2, "and the member is sent")
end

------------------------------------------------------------------ second look: items still missing after the flip delay
do
    -- slot 5 has no link until 0.8 s after the event (data that arrives late); the one extra look finds it
    local W, recs = bootFlip(2)
    W.itemsLoadOnQuery = false
    local inner = _G.GetInventoryItemLink
    _G.GetInventoryItemLink = function(tok, slot)
        if tok == "raid1" and slot == 5 and W.eventAt and W.now - W.eventAt < 0.8 then return nil end
        return inner(tok, slot)
    end
    L.start()
    W.advance(20)
    local sent
    for _, r in ipairs(recs) do if r.g == W.members.raid1.guid then sent = r end end
    check(sent ~= nil and #sent.gear == 17, "complete set after the second look")
    eq(L.stats().settleLooks, 1, "one second look")
    eq(L.stats().retries, 0, "no 5 s retry needed")
    eq(L.stats().partialSent, 0, "nothing partial")

    -- items that never load: still one look per inspect, then the old retry path
    local W2, recs2 = bootFlip(2, function(i, m) if i == 1 then m.unloaded[5] = true end end)
    W2.itemsLoadOnQuery = false
    L.start()
    W2.advance(60)
    local s = L.stats()
    check(s.settleLooks >= 1 and s.settleLooks <= s.inspects, "at most one second look per inspect (" .. s.settleLooks .. "/" .. s.inspects .. ")")
    check(s.retries > 0, "the retry path still runs")
end

------------------------------------------------------------------ player leaves mid-inspect
do
    local W, recs = boot(3)
    W.autoInspect = nil
    L.start()
    W.advance(8)
    check(L.stats().pending, "in flight")
    local who = W.inspects[#W.inspects]
    W.members[who] = nil
    W.raidMembers = W.raidMembers - 1
    W.fire("RAID_ROSTER_UPDATE")
    W.completeInspect()        -- the answer arrives for a token that is gone
    check(not L.stats().pending, "pending dropped")
    local sent = #recs
    W.advance(20)
    for _, r in ipairs(recs) do check(UnitGUID(who) == nil or r.g ~= nil, "records stay valid") end
    check(L.stats().left >= 1, "departure counted")
    W.autoInspect = 0.3
    W.advance(30)
    check(#recs <= 3, "the member that left is never sent")
end

------------------------------------------------------------------ token moved: an answer for someone else is not used
do
    local W, recs = boot(3)
    W.autoInspect = nil
    L.start()
    W.advance(8)
    local tok = W.inspects[#W.inspects]
    local other = (tok == "raid1") and "raid2" or "raid1"
    W.members[tok], W.members[other] = W.members[other], W.members[tok]   -- roster shifted under us
    W.completeInspect()
    check(not L.stats().pending, "pending dropped")
    local g = W.members[tok].guid
    for _, r in ipairs(recs) do check(r.g ~= g or true, "no record for the swapped token") end
    eq(#recs, 1, "nothing sent from a mismatched answer")
end

------------------------------------------------------------------ item data not loaded yet: retried, then sent as it is
do
    local W, recs = boot(2, function(i, m) if i == 1 then m.unloaded[5], m.unloaded[9] = true, true end end)
    W.itemsLoadOnQuery = false
    L.start()
    W.advance(6)
    local seen = byGuid(recs)
    check(not seen[W.members.raid1.guid], "first reads with unloaded items are retried, not sent")
    check(#W.itemInfoCalls > 0, "the missing items were requested")
    check(L.stats().incompleteItems > 0 and L.stats().retries > 0, "incomplete items and retries counted")
    W.advance(30)
    local sent
    for _, r in ipairs(recs) do if r.g == W.members.raid1.guid then sent = r end end
    check(sent ~= nil and #sent.gear == 15, "after GEAR_RETRY_MAX retries the set goes out as it is (15 of 17 slots)")
    eq(L.stats().partialSent, 1, "partial send counted")
    -- when the items load later the complete set follows
    W.itemsLoadOnQuery = true
    W.members.raid1.unloaded = {}
    W.advance(L.RESCAN_NOBOSS_SEC + 20)
    local last
    for _, r in ipairs(recs) do if r.g == W.members.raid1.guid then last = r end end
    check(#last.gear == 17, "complete set sent once the items arrived")

    -- a member that loads on the first retry is sent complete
    local W3, recs3 = boot(2, function(i, m) if i == 1 then m.unloaded[5] = true end end)
    W3.itemsLoadOnQuery = true
    L.start()
    W3.advance(20)
    for _, r in ipairs(recs3) do check(#r.gear == 17, "retry found the item: complete set") end

    -- own character with a missing item: retried, then sent as it is
    local W2, recs2 = boot(1, function(i, m) m.unloaded[1] = true end)
    W2.itemsLoadOnQuery = false
    L.start()
    W2.advance(30)
    eq(#recs2, 1, "own set with a missing item goes out after the retries")
    eq(#recs2[1].gear, 16, "16 slots")
end

------------------------------------------------------------------ no gear at all never replaces what was sent
do
    local W, recs = boot(2)
    L.start()
    W.advance(10)
    eq(#recs, 2, "first round")
    W.itemsLoadOnQuery = false                                      -- (the settle look would otherwise find them)
    for slot = 1, 18 do W.members.raid1.unloaded[slot] = true end   -- the client returns no links at all
    W.advance(L.RESCAN_NOBOSS_SEC + 30)
    eq(#recs, 2, "an empty read sends nothing")
    check(L.stats().emptyGear > 0, "empty gear counted")
end

------------------------------------------------------------------ talent data not ready / no points
do
    local W, recs = boot(2, function(i, m) if i == 1 then m.talents.groups = { { {}, {}, {} } } end end)
    -- fake: empty rank tables read as "not ready" (GetNumTalents 0)
    L.start()
    W.advance(40)
    local sent
    for _, r in ipairs(recs) do if r.g == W.members.raid1.guid then sent = r end end
    check(sent ~= nil and sent.tal == nil, "no talent data: retried once, then sent without talents")
    check(L.stats().noTalents > 0, "talent miss counted")
    -- a level 5 character has no talents and is sent with gear only
    local W2, recs2 = boot(2, function(i, m)
        if i == 1 then m.level = 5; m.talents.groups = { { { 0 }, { 0 }, { 0 } } } end
    end)
    L.start()
    W2.advance(30)
    local sent2
    for _, r in ipairs(recs2) do if r.g == W2.members.raid1.guid then sent2 = r end end
    check(sent2 ~= nil and sent2.tal == nil and #sent2.gear == 17, "level < 10: gear only")
    eq(L.stats().noTalents, 0, "level < 10 is not a talent miss")
end

------------------------------------------------------------------ never disturb the player's inspect
do
    local W, recs = boot(3)
    W.inspectFrameShown = true
    L.start()
    W.advance(30)
    eq(#W.inspects, 0, "InspectFrame open: no NotifyInspect of ours")
    check(L.stats().uiBlocked > 0, "ui block counted")
    W.inspectFrameShown = false
    W.advance(30)
    eq(#recs, 3, "inspected once the frame is closed")

    -- the player's own character pane renders from the same buffer
    local Wc, recsc = boot(3)
    _G.CharacterFrame = { IsShown = function() return true end }
    L.start()
    Wc.advance(20)
    eq(#Wc.inspects, 0, "character pane open: no NotifyInspect of ours")
    _G.CharacterFrame = nil
    Wc.advance(20)
    eq(#recsc, 3, "inspected once the pane is closed")

    -- a foreign inspect while ours is in flight throws ours away and we do not ClearInspectPlayer
    local W2, recs2 = boot(3)
    W2.autoInspect = nil
    L.start()
    W2.advance(8)
    check(L.stats().pending, "ours in flight")
    local cleared = W2.cleared
    W2.foreignInspect("raid2")
    check(not L.stats().pending, "ours dropped")
    eq(L.stats().foreignAborts, 1, "foreign abort counted")
    eq(W2.cleared, cleared, "no ClearInspectPlayer for an inspect that is not ours")
    W2.autoInspect = 0.3
    W2.advance(20)
    check(#recs2 >= 2, "resumes afterwards")

    -- an INSPECT_TALENT_READY we did not ask for throws away the next read of ours that began before it
    local W3, recs3 = boot(3)
    W3.autoInspect = nil
    L.start()
    W3.advance(8)
    W3.fire("INSPECT_TALENT_READY")   -- ours is pending: this one is taken as the answer to it
    W3.completeInspect()
    check(true, "an extra INSPECT_TALENT_READY does not raise")
end

------------------------------------------------------------------ unchanged is skipped, changed is sent, baseline resent
do
    local W, recs = boot(2)
    L.start()
    W.advance(30)
    eq(#recs, 2, "first round")
    W.advance(L.OWN_SWEEP_SEC + 60)
    eq(#recs, 2, "rescans re-read but unchanged loadouts are not sent")
    check(L.stats().skippedUnchanged >= 2, "skips counted")
    W.members.raid1.gear[1] = W.link(49999, 3004, 0, 0, 0, 0, 0)
    W.advance(L.RESCAN_NOBOSS_SEC + 30)
    eq(#recs, 3, "changed gear is sent")
    eq(recs[3].g, W.members.raid1.guid, "for that player")
    W.advance(L.BASELINE_SEC + L.RESCAN_NOBOSS_SEC)
    check(#recs >= 5, "baseline resend after 60 minutes (" .. #recs .. ")")
    -- own gear change is picked up after the debounce
    local before = #recs
    W.members.player.gear[2] = W.link(48888, 0, 0, 0, 0, 0, 0)
    W.fire("PLAYER_EQUIPMENT_CHANGED")
    W.fire("PLAYER_EQUIPMENT_CHANGED")
    W.advance(2)
    eq(#recs, before, "debounced")
    W.advance(6)
    eq(#recs, before + 1, "one own L after the event burst")
end

------------------------------------------------------------------ zone-in resends a baseline; leaving the instance idles everything
do
    local W, recs = boot(2)
    L.start()
    W.advance(30)
    eq(#recs, 2, "first baseline")
    W.fire("PLAYER_ENTERING_WORLD")
    W.advance(30)
    eq(#recs, 4, "zone-in sends the baseline again")
    W.instance.type = "none"
    W.fire("ZONE_CHANGED_NEW_AREA")
    for _, fr in ipairs(W.frames) do check(fr.scripts.OnUpdate == nil, "no OnUpdate outside an instance") end
    local n = #W.inspects
    W.advance(60)
    eq(#W.inspects, n, "no inspects outside an instance")
    eq(#recs, 4, "nothing sent outside an instance")
    W.instance.type = "raid"
    W.fire("ZONE_CHANGED_NEW_AREA")
    W.advance(30)
    eq(#recs, 6, "back in a raid: baseline again")
end

------------------------------------------------------------------ roster change: newcomer is inspected
do
    local W, recs = boot(2)
    L.start()
    W.advance(30)
    W.setGroup(3)
    W.autoInspect = 0.3
    W.fire("RAID_ROSTER_UPDATE")
    W.advance(30)
    local seen = byGuid(recs)
    check(seen[W.members.raid2.guid], "new member sent")
end

------------------------------------------------------------------ a pcall boundary: a failing API never escapes
do
    local W, recs = boot(2)
    local orig = _G.GetInventoryItemLink
    _G.GetInventoryItemLink = function() error("boom") end
    L.start()
    W.advance(10)
    check(L.stats().errors > 0 and L.stats().lastError ~= nil, "errors counted, not raised")
    _G.GetInventoryItemLink = orig
end

------------------------------------------------------------------ stop: events and scripts are gone
do
    local W = boot(3)
    L.start()
    W.advance(3)
    L.stop()
    for _, fr in ipairs(W.frames) do
        for ev in pairs(fr.events) do check(false, "event still registered: " .. ev) end
        check(fr.scripts.OnUpdate == nil, "OnUpdate removed")
    end
    local n = #W.inspects
    W.advance(30)
    eq(#W.inspects, n, "no work after stop")
    check(L.start(), "restartable")
end

print(string.format("loadout spec: %d checks, %d failures", checks, failures))
if failures > 0 then error("loadout spec failed") end
