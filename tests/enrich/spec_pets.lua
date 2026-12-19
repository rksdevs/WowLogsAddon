-- Pet pairs (record N, capture only): triggers, dedupe, batching, lane order, off/stand-down behaviour, status.
-- Fake 3.3.5a client with a group and pet unit slots. Run with tests/enrich/run.js.

dofile("tests/enrich/load.lua")
local Fake = dofile("tests/enrich/fakeclient.lua")
local E = WowLogsEnrich
local Cap, Q, P = E.Capture, E.Queue, E.Pets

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

local function petGuid(i) return string.format("0xF14000%04X0000%02X", 1000 + i, i) end

-- boot(n): n group members, Capture enabled (Pets started by it), records seen through the onRecord hook.
local function boot(n)
    local W = Fake.install()
    Fake.resetModules()
    local ns, all = {}, {}
    Cap.hooks.onRecord = function(kind, rec)
        all[#all + 1] = kind
        if kind == "N" then ns[#ns + 1] = rec end
    end
    W.setGroup(n)
    Cap.enable()
    return W, ns, all
end

local function pull(W)
    W.inCombat = true
    W.fire("PLAYER_REGEN_DISABLED")
end

-- OnUpdate scripts currently set (other modules have their own timers inside an instance)
local function timers(W)
    local n = 0
    for _, fr in ipairs(W.frames) do if fr.scripts.OnUpdate then n = n + 1 end end
    return n
end

local function ownerOf(W, tok) return W.members[tok].guid end

------------------------------------------------------------------ inert until needed
do
    local W = boot(4)
    check(P.isRunning(), "started with Capture")
    local base = timers(W)
    local ev = W.calls.RegisterEvent
    W.advance(30)
    eq(timers(W), base, "no OnUpdate of its own while idle")
    eq(W.calls.RegisterEvent, ev, "no further events registered")
    eq(Q.size("N"), 0, "nothing queued with no pets")
    local registered = {}
    for _, fr in ipairs(W.frames) do
        for e in pairs(fr.events) do
            if e == "UNIT_PET" or e == "RAID_ROSTER_UPDATE" or e == "PARTY_MEMBERS_CHANGED" then registered[e] = true end
        end
    end
    check(registered.UNIT_PET and registered.RAID_ROSTER_UPDATE and registered.PARTY_MEMBERS_CHANGED, "the Companion's events are registered")
end

------------------------------------------------------------------ pull start: full sweep, one message, correct values
do
    local W, ns = boot(5)
    W.setPet("player", petGuid(0), "Ownerpet Zero")
    W.setPet("raid1", petGuid(1), "Pet One")
    W.setPet("raid3", petGuid(3), "Pet Three")
    pull(W)
    eq(#ns, 1, "one message for the whole sweep")
    local r = ns[1]
    eq(r.t, "N", "type")
    eq(r.v, 1, "version")
    eq(r.obs, W.playerGuid, "obs")
    eq(#r.pp, 3, "three pairs")
    eq(r.pp[1][1], W.playerGuid, "owner GUID (player first)")
    eq(r.pp[1][2], petGuid(0), "pet GUID")
    eq(r.pp[1][3], "Ownerpet Zero", "pet name")
    eq(r.pp[2][1], ownerOf(W, "raid1"), "second owner")
    eq(r.pp[3][2], petGuid(3), "third pet")
    check(r.wallMs ~= nil, "wallMs set by the hub")
    local s = P.stats()
    eq(s.pairs, 3, "pairs counted")
    eq(s.messages, 1, "messages counted")
    eq(Cap.stats().captured.N, 1, "Capture counts N")
    eq(Q.size("N"), 1, "queued on lane N")

    -- the next pull: nothing new, nothing sent
    pull(W)
    eq(#ns, 1, "same pairs are not sent again")
    check(P.stats().unchanged >= 3, "counted as unchanged")

    -- a pet change of one owner is sent again, alone
    W.setPet("raid1", petGuid(11), "Other Pet")
    pull(W)
    eq(#ns, 2, "changed pair sent")
    eq(#ns[2].pp, 1, "only the changed one")
    eq(ns[2].pp[1][2], petGuid(11), "new pet GUID")
    -- and back to the first pet: that is a change too
    W.setPet("raid1", petGuid(1), "Pet One")
    pull(W)
    eq(#ns, 3, "going back is a change")
end

------------------------------------------------------------------ UNIT_PET: only group tokens, debounced, deduped
do
    local W, ns = boot(5)
    local base = timers(W)
    W.setPet("raid2", petGuid(2), "Pet Two")
    W.setPet("raid4", petGuid(4), "Pet Four")
    W.fire("UNIT_PET", "target")
    W.fire("UNIT_PET", "mouseover")
    W.fire("UNIT_PET", "raid2pet")
    W.fire("UNIT_PET", nil)
    W.advance(5)
    eq(#ns, 0, "other tokens are ignored")
    W.fire("UNIT_PET", "raid2")
    W.fire("UNIT_PET", "raid4")
    W.fire("UNIT_PET", "raid2")
    eq(timers(W), base + 1, "debounce timer exists while something is pending")
    eq(#ns, 0, "not sent before the debounce")
    W.advance(3)
    eq(#ns, 1, "burst becomes one message")
    eq(#ns[1].pp, 2, "two owners (raid2 once)")
    eq(timers(W), base, "timer removed after the flush")
    W.fire("UNIT_PET", "raid2")
    W.advance(3)
    eq(#ns, 1, "same pair again: not sent")
    W.setPet("raid2", petGuid(22), "Pet Two B")
    W.fire("UNIT_PET", "raid2")
    W.advance(3)
    eq(#ns, 2, "changed pet: sent")
    -- a dismissed pet sends nothing
    W.setPet("raid2", nil)
    W.fire("UNIT_PET", "raid2")
    W.advance(3)
    eq(#ns, 2, "no pet: nothing")
    check(P.stats().noPet >= 1, "counted as no pet")
end

------------------------------------------------------------------ roster change: debounced sweep
do
    local W, ns = boot(6)
    W.setPet("raid5", petGuid(5), "Pet Five")
    W.fire("RAID_ROSTER_UPDATE")
    W.fire("RAID_ROSTER_UPDATE")
    W.fire("PARTY_MEMBERS_CHANGED")
    eq(#ns, 0, "sweep waits for the debounce")
    W.advance(3)
    eq(#ns, 1, "three roster events, one message")
    eq(ns[1].pp[1][2], petGuid(5), "pet found by the sweep")
    eq(P.stats().sweeps, 1, "one sweep")
end

------------------------------------------------------------------ party: party tokens
do
    local W, ns = boot(1)
    W.members.party1 = { guid = "0x0600000000000B01", name = "Partymate" }
    W.members.party2 = { guid = "0x0600000000000B02", name = "Partymate2" }
    W.raidMembers, W.partyMembers = 0, 2
    W.setPet("player", petGuid(0), "Mine")
    W.setPet("party1", petGuid(7), "Party Pet")
    pull(W)
    eq(#ns, 1, "party sweep")
    eq(#ns[1].pp, 2, "player and party1 pets")
    eq(ns[1].pp[2][1], "0x0600000000000B01", "party owner")
end

------------------------------------------------------------------ outside an instance nothing is sent or remembered
do
    local W, ns = boot(3)
    W.setPet("raid1", petGuid(1), "Pet One")
    W.instance.type = "none"
    pull(W)
    W.fire("UNIT_PET", "raid1")
    W.advance(3)
    eq(#ns, 0, "no message outside raid/party instances")
    check(P.stats().outside >= 1, "counted as outside")
    W.instance.type = "raid"
    pull(W)
    eq(#ns, 1, "sent at the first pull inside (not remembered as sent before)")
end

------------------------------------------------------------------ names: unknown, empty, long
do
    local W, ns = boot(4)
    W.setPet("raid1", petGuid(1), "Unknown")
    W.setPet("raid2", petGuid(2), "")
    W.setPet("raid3", petGuid(3), string.rep("x", 200))
    pull(W)
    eq(ns[1].pp[1][3], "", "Unknown is sent as empty")
    eq(ns[1].pp[2][3], "", "empty stays empty")
    eq(#ns[1].pp[3][3], P.NAME_MAX, "long name cut to the cap")
end

------------------------------------------------------------------ refresh: a pair that is old is sent again
do
    local W, ns = boot(3)
    W.setPet("raid1", petGuid(1), "Pet One")
    pull(W)
    eq(#ns, 1, "first")
    W.advance(P.REFRESH_SEC - 60)
    pull(W)
    eq(#ns, 1, "not yet")
    W.advance(120)
    pull(W)
    eq(#ns, 2, "after the refresh interval")
end

------------------------------------------------------------------ batches, chunk limit, nothing lost
do
    local W, ns = boot(40)
    for i = 0, 39 do
        local tok = (i == 0) and "player" or ("raid" .. i)
        W.setPet(tok, petGuid(i), "Pet number " .. i .. " of the raid")
    end
    pull(W)
    local total = 0
    for _, r in ipairs(ns) do
        total = total + #r.pp
        check(#r.pp <= P.BATCH, "batch size respected")
    end
    eq(total, 40, "all 40 pairs sent")
    check(#ns >= 3, "split in batches (" .. #ns .. " messages)")
    eq(P.stats().notSent, 0, "none refused")
    local owners = {}
    for _, r in ipairs(ns) do for _, row in ipairs(r.pp) do owners[row[1]] = (owners[row[1]] or 0) + 1 end end
    local n = 0
    for _, c in pairs(owners) do n = n + 1; eq(c, 1, "each owner once") end
    eq(n, 40, "40 distinct owners")
end

------------------------------------------------------------------ cost: failed casts needed for a 25-man with 10 pets
do
    local orig, chunks, msgs = E.Codec.build, 0, 0
    E.Codec.build = function(sid, mid, rec, caps)
        local ch, err = orig(sid, mid, rec, caps)
        if ch and rec.t == "N" then chunks, msgs = chunks + #ch, msgs + 1 end
        return ch, err
    end
    local W, ns = boot(25)
    for i = 0, 24, 5 do W.setPet(i == 0 and "player" or ("raid" .. i), petGuid(i), "Typical Pet Name") end
    W.setPet("raid2", petGuid(2), "Another Pet"); W.setPet("raid7", petGuid(7), "Pet"); W.setPet("raid12", petGuid(12), "Pet Twelve")
    W.setPet("raid17", petGuid(17), "Pet 17"); W.setPet("raid22", petGuid(22), "Pet 22")
    pull(W)
    E.Codec.build = orig
    local pairs_ = 0
    for _, r in ipairs(ns) do pairs_ = pairs_ + #r.pp end
    print(string.format("N pets: 25-man, %.0f pairs = %.0f message(s), %.0f chunks = failed casts, once per session", pairs_, msgs, chunks))
    check(chunks <= 4, "a 25-man with ten pets costs at most 4 failed casts")
end

------------------------------------------------------------------ lane N: below E, C, G, L and H, above P; its own overflow only
do
    local order = {}
    for i, k in ipairs(Q.ORDER) do order[k] = i end
    check(order.E < order.N and order.C < order.N and order.G < order.N and order.L < order.N and order.H < order.N, "N below E, C, G, L, H")
    check(order.N < order.P, "N above P")
    Q.reset()
    local function msg(t) return { "[[WLOG_E1_s_" .. t .. "_1/1_00000000]]x" } end
    for i = 1, 6 do Q.push("N", msg("n" .. i), 0) end
    eq(Q.size("N"), 4, "lane N holds 4")
    eq(Q.stats().droppedByKind.N, 2, "two oldest N dropped")
    Q.push("E", msg("e"), 0)
    local c = Q.peek()
    check(c:find("_e_", 1, true) ~= nil, "E goes before N")
    Q.push("H", msg("h"), 0)
    Q.ack()
    check(Q.peek():find("_h_", 1, true) ~= nil, "H goes before N")
    Q.reset()
end

------------------------------------------------------------------ E is never starved by a pet flood (real relay path)
do
    local W, ns = boot(40)
    for i = 0, 39 do
        local tok = (i == 0) and "player" or ("raid" .. i)
        W.setPet(tok, petGuid(i), "Pet number " .. i)
    end
    pull(W)
    check(Q.size("N") >= 3, "N queued")
    Cap.pushRecord("E", { v = 1, t = "E", obs = W.playerGuid, g = "0xF130008063000101", name = "Boss", startMs = 1, hpPm = 0, ps = 1 })
    local _, e = Q.peek()
    eq(e.kind, "E", "E is first in line behind a pet backlog")
end

------------------------------------------------------------------ off, disable and stand-down: nothing registered, state dropped
do
    local W, ns = boot(3)
    W.setPet("raid1", petGuid(1), "Pet One")
    W.fire("RAID_ROSTER_UPDATE")
    Cap.disable()
    check(not P.isRunning(), "Capture.disable stops Pets")
    for _, fr in ipairs(W.frames) do
        check(not fr.events.UNIT_PET and not fr.events.RAID_ROSTER_UPDATE and not fr.events.PARTY_MEMBERS_CHANGED
            and not fr.events.PLAYER_REGEN_DISABLED, "no pet event left registered")
        check(fr.scripts.OnUpdate == nil, "no timer left")
    end
    W.advance(10)
    eq(#ns, 0, "nothing flushed after disable")
    eq(Q.size("N"), 0, "lane cleared")
    -- re-enabled: remembered pairs were dropped, so the pair is sent again
    Cap.enable()
    pull(W)
    eq(#ns, 1, "sent again after a re-enable")

    -- never registered while enrichment is off
    local W2 = Fake.install()
    Fake.resetModules()
    W2.setGroup(3)
    P.start()
    P.stop()
    local n = 0
    for _, fr in ipairs(W2.frames) do for _ in pairs(fr.events) do n = n + 1 end end
    eq(n, 0, "start/stop leaves no event registered")
    local W3 = Fake.install()
    Fake.resetModules()
    eq(W3.calls.RegisterEvent, 0, "a fresh client has none registered before enable")
end

------------------------------------------------------------------ reads only group pet slots; errors are contained
do
    local W, ns = boot(4)
    local seen = {}
    local orig = _G.UnitGUID
    _G.UnitGUID = function(tok) seen[tok] = true return orig(tok) end
    W.setPet("raid1", petGuid(1), "Pet One")
    pull(W)
    W.fire("UNIT_PET", "raid1")
    W.advance(3)
    for tok in pairs(seen) do
        check(tok == "player" or tok == "pet" or tok:find("^raid%d+$") ~= nil or tok:find("^raid%d+pet$") ~= nil,
            "only group tokens read (" .. tostring(tok) .. ")")
    end
    local base = P.stats().errors
    _G.UnitGUID = function() error("boom") end
    W.fire("UNIT_PET", "raid1")
    W.fire("PLAYER_REGEN_DISABLED")
    check(P.stats().errors > base, "an error is counted, not raised")
    _G.UnitGUID = orig
    check(P.isRunning(), "still running")
end

------------------------------------------------------------------ status
do
    local W = boot(3)
    W.setPet("raid1", petGuid(1), "Pet One")
    pull(W)
    local x = E.status()
    check(x.pets ~= nil and x.pets.pairs == 1, "status.pets")
    local lines = E.recordLines(x)
    check(#lines == 5 and lines[4]:find("^N pet pairs") ~= nil, "N status line")
    check(E.statusLine():find("N %d") ~= nil, "N in the status line")
    check(lines[4]:find("pairs 1") ~= nil, "pairs shown")
end

print(string.format("pets spec: %d checks, %d failures", checks, failures))
if failures > 0 then error("pets spec failed") end
