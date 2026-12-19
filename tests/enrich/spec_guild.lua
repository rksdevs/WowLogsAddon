-- GuildScan (record G): who is in which guild, guildless members included. Fake 3.3.5a client with a group.
-- Run with tests/enrich/run.js.

dofile("tests/enrich/load.lua")
local Fake = dofile("tests/enrich/fakeclient.lua")
local E = WowLogsEnrich
local Cap, Q, G = E.Capture, E.Queue, E.GuildScan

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

local function boot(n, edit)
    local W = Fake.install()
    Fake.resetModules()
    Cap.skipModules = true
    local recs = {}
    Cap.hooks.onRecord = function(kind, rec) if kind == "G" then recs[#recs + 1] = rec end end
    W.setGroup(n, function(i, m)
        m.guild = { name = "Test Guild A", rank = (i == 0) and "Guild Master" or "Raider", idx = (i == 0) and 0 or 3 }
        if edit then edit(i, m) end
    end)
    return W, recs
end

-- rows of all messages by player guid -> { name, rankIdx, rankName } (nil name = guildless)
local function rowsOf(recs)
    local t = {}
    for _, r in ipairs(recs) do
        for _, p in ipairs(r.p) do
            t[p[1]] = { name = (p[2] >= 0) and r.names[p[2] + 1] or nil, idx = p[2], rankIdx = p[3], rankName = p[4], n = (t[p[1]] and t[p[1]].n or 0) + 1 }
        end
    end
    return t
end

------------------------------------------------------------------ nothing exists while off
do
    local W = boot(3)
    eq(W.calls.CreateFrame, 0, "not started: no frame")
    eq(W.calls.RegisterEvent, 0, "not started: no event")
    check(not G.stop(), "stop while stopped is a no-op")
end

------------------------------------------------------------------ zone-in: guilded and guildless, record shape
do
    local W, recs = boot(10, function(i, m)
        if i == 4 then m.guild = nil end                              -- guildless
        if i == 5 then m.guild = { name = "Test Guild B", rank = "Officer", idx = 1 } end
    end)
    G.start()
    W.advance(3)
    eq(#recs, 0, "nothing before the scan delay")
    W.advance(3)
    eq(#recs, 1, "one message for 10 members")
    local r = recs[1]
    eq(r.t, "G", "type")
    eq(r.v, 1, "version")
    eq(r.obs, W.playerGuid, "obs")
    eq(#r.names, 2, "two distinct guild names")
    eq(#r.p, 9, "guildless member is held back until confirmed (9 of 10 so far)")
    local rows = rowsOf(recs)
    eq(rows[W.playerGuid].name, "Test Guild A", "own guild")
    eq(rows[W.playerGuid].rankIdx, 0, "rank index 0 = guild master")
    eq(rows[W.playerGuid].rankName, "Guild Master", "rank name")
    eq(rows[W.members.raid5.guid].name, "Test Guild B", "second guild")
    eq(rows[W.members.raid5.guid].rankName, "Officer", "its rank")
    check(rows[W.members.raid4.guid] == nil, "unconfirmed guildless not sent yet")
    W.advance(8)                          -- rescan, the empty answer repeated >= 4 s later
    rows = rowsOf(recs)
    check(rows[W.members.raid4.guid] ~= nil, "guildless member sent after confirmation")
    eq(rows[W.members.raid4.guid].idx, -1, "name index -1 = guildless")
    eq(rows[W.members.raid4.guid].rankName, "", "empty rank name")
    eq(#recs, 2, "follow-up message carries only the new row")
    eq(#recs[2].p, 1, "one row")
    eq(rows[W.playerGuid].n, 1, "members already sent are not repeated")
    eq(G.stats().guildless, 1, "counter")
    eq(Q.size("G"), 2, "queued in lane G")
end

------------------------------------------------------------------ the local player: IsInGuild decides at once
do
    local W, recs = boot(2, function(i, m) if i == 0 then m.guild = nil end end)
    G.start()
    W.advance(6)
    local rows = rowsOf(recs)
    check(rows[W.playerGuid] ~= nil and rows[W.playerGuid].idx == -1, "own guildless row sent at the first scan")
end

------------------------------------------------------------------ out of range / not loaded: left out, sent when visible
do
    local W, recs = boot(6, function(i, m) if i >= 4 then m.visible = false end end)
    G.start()
    W.advance(10)
    eq(#rowsOf(recs)[W.playerGuid] and 1 or 0, 1, "visible ones sent")
    local rows = rowsOf(recs)
    check(rows[W.members.raid4.guid] == nil and rows[W.members.raid5.guid] == nil, "invisible members left out (not guildless)")
    eq(G.stats().unresolved, 2, "two unresolved")
    W.members.raid4.visible = true
    W.advance(8)
    check(rowsOf(recs)[W.members.raid4.guid] ~= nil, "sent once visible")
    -- a member that never shows up: the rescans stop after the window
    local scans = G.stats().scans
    W.advance(G.WINDOW_SEC + 30)
    local after = G.stats().scans
    W.advance(60)
    eq(G.stats().scans, after, "rescans stop after the window")
    check(after > scans, "rescanned during the window")
end

------------------------------------------------------------------ roster change: debounced, only the newcomer
do
    local W, recs = boot(5)
    G.start()
    W.advance(10)
    eq(#recs, 1, "first message")
    W.setGroup(6, function(i, m)
        m.guild = { name = "Test Guild A", rank = (i == 0) and "Guild Master" or "Raider", idx = (i == 0) and 0 or 3 }
    end)
    for _ = 1, 5 do W.fire("RAID_ROSTER_UPDATE") end
    W.advance(2)
    eq(#recs, 1, "debounced: nothing yet")
    W.advance(3)
    eq(#recs, 2, "one scan for the burst")
    eq(#recs[2].p, 1, "only the newcomer")
    eq(recs[2].p[1][1], W.members.raid5.guid, "the new member")
    -- a rank change is a change
    W.members.raid1.guild.rank, W.members.raid1.guild.idx = "Officer", 1
    W.fire("RAID_ROSTER_UPDATE")
    W.advance(5)
    eq(#recs, 3, "rank change sent")
    eq(recs[3].p[1][4], "Officer", "new rank name")
    eq(recs[3].p[1][3], 1, "new rank index")
end

------------------------------------------------------------------ baseline resend every 60 minutes
do
    local W, recs = boot(4)
    G.start()
    W.advance(10)
    eq(#recs, 1, "first")
    W.advance(G.BASELINE_SEC - 20)
    eq(#recs, 1, "nothing in between")
    W.advance(30)
    eq(#recs, 2, "baseline: everybody again")
    eq(#recs[2].p, 4, "all rows")
    W.advance(G.BASELINE_SEC + 10)
    eq(#recs, 3, "and again an hour later")
end

------------------------------------------------------------------ zone-in resend; outside an instance nothing runs
do
    local W, recs = boot(4)
    G.start()
    W.advance(10)
    eq(#recs, 1, "first")
    W.fire("PLAYER_ENTERING_WORLD")
    W.advance(10)
    eq(#recs, 2, "zone-in sends everything again")
    W.instance.type = "none"
    W.fire("ZONE_CHANGED_NEW_AREA")
    for _, fr in ipairs(W.frames) do check(fr.scripts.OnUpdate == nil, "no OnUpdate outside an instance") end
    W.fire("RAID_ROSTER_UPDATE")
    W.advance(30)
    eq(#recs, 2, "nothing outside an instance")
end

------------------------------------------------------------------ a party instance works with party tokens
do
    local W, recs = boot(1)
    W.instance.type = "party"
    W.raidMembers = 0
    W.partyMembers = 2
    for i = 1, 2 do
        W.members["party" .. i] = { guid = "0x06000000000D0" .. i, name = "Party" .. i, class = "MAGE", race = "Human", level = 80,
            connected = true, visible = true, inspectable = true, near = true, gear = {}, ids = {}, unloaded = {},
            guild = { name = "Test Guild A", rank = "Raider", idx = 3 } }
    end
    G.start()
    W.advance(10)
    eq(#rowsOf(recs)[W.members.party2.guid] and 1 or 0, 1, "party member sent")
    eq(#recs[1].p, 3, "player plus two party members")
end

------------------------------------------------------------------ scanned in combat too (the only time the relay can carry it)
do
    local W, recs = boot(4)
    W.inCombat = true
    G.start()
    W.advance(30)
    eq(#recs, 1, "scanned in combat as well")
end

------------------------------------------------------------------ limits: names cut to 48 bytes, 40 members split, chunk size
do
    local long = string.rep("A", 60)
    local W, recs = boot(4, function(i, m) m.guild = { name = long, rank = string.rep("R", 60), idx = i } end)
    G.start()
    W.advance(10)
    eq(#recs[1].names[1], 48, "guild name cut to 48")
    eq(#recs[1].p[1][4], 48, "rank name cut to 48")
    local W2, recs2 = boot(25, function(i, m) m.guild = { name = "Test Guild " .. string.char(65 + i % 3), rank = "Rank" .. (i % 5), idx = i % 5 } end)
    G.start()
    W2.advance(10)
    eq(#recs2, 2, "25 members -> 2 messages of at most 20 rows")
    check(#recs2[1].p <= G.BATCH and #recs2[2].p <= G.BATCH, "batch size")
    eq(#recs2[1].p + #recs2[2].p, 25, "all 25 rows")
    local total = 0
    while Q.peek() do
        local _, e = Q.peek()
        check(#e.chunks <= 2, "G message within 2 chunks (" .. #e.chunks .. ")")
        total = total + #e.chunks
        Q.ack()
        while Q.peek() and select(2, Q.peek()) == e do Q.ack() end
    end
    print(string.format("guild size: 25-man G = %.0f chunks", total))
    -- UTF-8 names stay valid
    local W3, recs3 = boot(2, function(i, m) m.guild = { name = "G\195\188ild", rank = "R\195\164nk", idx = 1 } end)
    G.start()
    W3.advance(10)
    check(Q.size("G") == 1, "UTF-8 names encode")
end

------------------------------------------------------------------ own guild change is resent
do
    local W, recs = boot(2)
    G.start()
    W.advance(10)
    eq(#recs, 1, "first")
    W.members.player.guild = { name = "Test Guild B", rank = "Raider", idx = 3 }
    W.fire("PLAYER_GUILD_UPDATE")
    W.advance(5)
    eq(#recs, 2, "own change sent")
    eq(#recs[2].p, 1, "only the player")
end

------------------------------------------------------------------ errors never escape; stop removes everything
do
    local W = boot(3)
    local orig = _G.GetGuildInfo
    _G.GetGuildInfo = function() error("boom") end
    G.start()
    W.advance(10)
    check(G.stats().errors > 0, "errors counted")
    _G.GetGuildInfo = orig
    G.stop()
    for _, fr in ipairs(W.frames) do
        for ev in pairs(fr.events) do check(false, "event still registered: " .. ev) end
        check(fr.scripts.OnUpdate == nil, "OnUpdate removed")
    end
end

print(string.format("guild spec: %d checks, %d failures", checks, failures))
if failures > 0 then error("guild spec failed") end
