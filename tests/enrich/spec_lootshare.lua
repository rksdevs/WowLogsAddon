-- Boss drops seen early (record D k="W"): group-loot roll batches (via="R", src from the Kill closing state, the epic
-- filter) and the loot list share between group members (via="S": broadcast chunking within 254 bytes, once per corpse,
-- receiver validation, out-of-order reassembly, dedupe against own windows, inert when stopped / outside an instance).
-- Fake 3.3.5a client with a group. Synthetic names and ids only. Run with tests/enrich/run.js.

dofile("tests/enrich/load.lua")
local Fake = dofile("tests/enrich/fakeclient.lua")
local E = WowLogsEnrich
local Cap, Q, L, K, LS = E.Capture, E.Queue, E.Loot, E.Kill, E.LootShare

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

local EPIC, RARE, GREEN = "ffa335ee", "ff0070dd", "ff1eff00"

local function boot(n)
    local W = Fake.install()
    Fake.resetModules()
    local ds = {}
    Cap.hooks.onRecord = function(kind, rec)
        if kind == "D" then ds[#ds + 1] = rec end
    end
    W.setGroup(n or 5)
    Cap.enable()
    return W, ds
end

local function window(W, src, ids)
    W.tooltip.shown, W.tooltip.text = src ~= nil, src
    local slots = {}
    for i, id in ipairs(ids) do slots[i] = { link = W.itemLink(id, EPIC), qty = 1 } end
    W.setLootWindow(slots)
    W.fire("LOOT_OPENED")
end

local function startKill(name)
    local def
    for _, d in pairs(K.BOSSES) do if d.name == name then def = d end end
    K.begin(def, { sig = {}, wallMs = 1 }, GetTime(), 1, nil)
end

local function itemIds(rec)
    local out = {}
    for i, it in ipairs(rec.d) do out[i] = it.i end
    return out
end

------------------------------------------------------------------ roll batching, src, quality filter
do
    local W, ds = boot(5)
    W.startRoll(1, W.itemLink(50274, EPIC), 2)
    W.advance(0.5)
    W.startRoll(2, W.itemLink(50275, EPIC))
    W.startRoll(3, W.itemLink(50276, GREEN))
    W.startRoll(4, W.itemLink(50277, RARE))
    W.startRoll(5, W.itemLink(40752, EPIC))            -- emblem: excluded
    W.advance(1)
    eq(#ds, 0, "nothing before the batch window ends")
    W.advance(1)
    eq(#ds, 1, "one record for rolls that start within 2 s")
    local r = ds[1]
    eq(r.k, "W", "window kind reused")
    eq(r.via, "R", "via R")
    eq(r.src, nil, "no src without a boss in the closing state")
    eq(#r.d, 2, "only the epics")
    eq(r.d[1].i, 50274, "first item")
    eq(r.d[1].q, 2, "quantity from GetLootRollItemInfo")
    eq(r.obs, W.playerGuid, "obs is the player")
    eq(Q.size("D"), 1, "queued on lane D")
    eq(L.stats().rollRecords, 1, "rollRecords")
    eq(L.stats().notEpic, 2, "green and rare counted")
    eq(L.stats().excluded, 1, "emblem counted")

    -- boss in the closing state names the container
    startKill("Hodir")
    W.advance(30)
    W.startRoll(6, W.itemLink(50300, EPIC))
    W.advance(3)
    eq(#ds, 2, "second batch is a second record")
    eq(ds[2].src, "Hodir", "src from the Kill closing state")
    eq(ds[2].via, "R", "via R again")

    -- the closing state ended
    W.advance(K.CLOSING_SEC + 5)
    W.startRoll(7, W.itemLink(50301, EPIC))
    W.advance(3)
    eq(#ds, 3, "third record")
    eq(ds[3].src, nil, "closing state expired: no src")
end

------------------------------------------------------------------ roll: stopped or outside an instance
do
    local W, ds = boot(5)
    W.instance.type = "none"
    W.startRoll(1, W.itemLink(50274, EPIC))
    W.advance(3)
    eq(#ds, 0, "outside an instance: nothing")
    W.instance.type = "raid"
    Cap.disable()
    W.startRoll(2, W.itemLink(50275, EPIC))
    W.advance(3)
    eq(#ds, 0, "not running: nothing")
    eq(Q.size("D"), 0, "nothing queued")
end

------------------------------------------------------------------ roll waiting when the instance is left before the flush
do
    local W, ds = boot(5)
    W.startRoll(1, W.itemLink(50274, EPIC))
    W.instance.type = "none"
    W.advance(3)
    eq(#ds, 0, "left the instance before the flush: nothing")
end

------------------------------------------------------------------ broadcast: chunking within 254 bytes
do
    local W, ds = boot(5)
    local slots = {}
    for i = 1, 16 do
        slots[i] = { link = W.itemLink(40000 + i * 137, EPIC, 3000 + i, 3200 + i, 3200 + i, 3200 + i, 3200 + i, -(100 + i)), qty = 1 }
    end
    W.tooltip.shown, W.tooltip.text = true, "Test Boss Remains"
    W.setLootWindow(slots)
    W.fire("LOOT_OPENED")
    eq(#ds, 1, "own window recorded")
    eq(ds[1].via, nil, "own window has no via")
    local sent = W.addonSent
    check(#sent >= 2 and #sent <= LS.MAX_CHUNKS, "several chunks (" .. #sent .. ")")
    local worst, total = 0, nil
    local items = 0
    for i, m in ipairs(sent) do
        eq(m.prefix, "WLOGSD", "prefix")
        eq(m.channel, "RAID", "raid channel")
        local bytes = #m.prefix + 1 + #m.text
        if bytes > worst then worst = bytes end
        local d = LS.decode(m.text)
        check(d ~= nil, "chunk " .. i .. " decodes")
        if d then
            total = d.total
            items = items + #d.rows
            eq(d.src, "Test Boss Remains", "src in every chunk")
        end
    end
    check(worst <= 254, "every message within 254 bytes (worst " .. worst .. ")")
    eq(total, #sent, "total matches the chunk count")
    eq(items, 16, "all items carried")

    -- once per corpse: opened again after the 60 s own-window rule, it is recorded again (as before) but not re-sent
    W.advance(100)
    W.fire("LOOT_OPENED")
    eq(#ds, 2, "own window again after 60 s: recorded again (existing rule)")
    eq(#W.addonSent, #sent, "same corpse within 5 min: no second broadcast")
    eq(LS.onOwnWindow("Test Boss Remains", ds[1] and { { i = 1, s = "item:1:0:0:0:0:0:0:0", q = 1 } } or {}), true, "a different item set is a different corpse")
    -- the same set directly: refused as already sent
    local before = #W.addonSent
    local rows = { { i = 1, s = "item:1:0:0:0:0:0:0:0", q = 1 } }
    eq(LS.onOwnWindow("Test Boss Remains", rows), false, "once per corpse")
    eq(#W.addonSent, before, "nothing more sent")
    W.advance(310)
    eq(LS.onOwnWindow("Test Boss Remains", rows), true, "forgotten after 5 min")
end

------------------------------------------------------------------ broadcast: party channel, no group, long names
do
    local W = boot(5)
    W.raidMembers = 0
    W.partyMembers = 3
    window(W, "Party Boss", { 50274 })
    eq(W.addonSent[1] and W.addonSent[1].channel, "PARTY", "party channel outside a raid")
    local W2 = boot(1)
    W2.raidMembers = 0
    W2.partyMembers = 0
    window(W2, "Solo Boss", { 50274 })
    eq(#W2.addonSent, 0, "alone: nothing sent")
    eq(LS.stats().noChannel, 1, "counted")
    local texts = LS.encode(string.rep("x", 200) .. ";,|\1", { { i = 50274, s = "item:50274:0:0:0:0:0:0:0", q = 1 } }, "ab12")
    local d = LS.decode(texts[1])
    check(d ~= nil and #d.src == 64 and not d.src:find("[;,|]"), "src sanitised and cut to 64")
    check(#LS.PREFIX + 1 + #texts[1] <= 254, "long src still fits")
end

------------------------------------------------------------------ receiving: reassembly out of order, via S
local function shareTexts(src, ids, batch)
    local rows = {}
    for i, id in ipairs(ids) do
        rows[i] = { i = id, s = "item:" .. id .. ":3000:3201:3202:3203:3204:-77:0", q = 1 + i % 3 }
    end
    return LS.encode(src, rows, batch), rows
end
do
    local W, ds = boot(5)
    local ids = {}
    for i = 1, 14 do ids[i] = 41000 + i * 13 end
    local texts, rows = shareTexts("Test Boss Remains", ids, "q1w2")
    check(#texts >= 2, "multi-chunk list (" .. #texts .. ")")
    for i = #texts, 1, -1 do W.addonMsg("Testplayer2", texts[i], "RAID") end
    eq(#ds, 1, "reassembled into one record")
    local r = ds[1]
    eq(r.k, "W", "kind W")
    eq(r.via, "S", "via S")
    eq(r.src, "Test Boss Remains", "src from the sender")
    eq(r.obs, W.playerGuid, "obs is the receiver")
    eq(#r.d, 14, "all items")
    eq(r.d[1].s, rows[1].s, "item string preserved")
    eq(r.d[1].q, rows[1].q, "quantity preserved")
    eq(Q.size("D"), 1, "queued on lane D")
    eq(LS.stats().accepted, 1, "accepted")
    -- the same list from a second sender: deduped, not recorded again
    for i = 1, #texts do W.addonMsg("Testplayer3", texts[i], "RAID") end
    eq(#ds, 1, "same corpse from another sender: skipped")
    eq(L.stats().deduped, 1, "deduped counted")
    -- a different corpse is recorded
    local t2 = shareTexts("Other Boss", ids, "z9y8")
    for i = 1, #t2 do W.addonMsg("Testplayer2", t2[i], "PARTY") end
    eq(#ds, 2, "other corpse recorded (party channel accepted)")
    eq(ds[2].src, "Other Boss", "its src")
end

------------------------------------------------------------------ receiving: who and what is accepted
do
    local W, ds = boot(5)
    local texts = shareTexts("Boss A", { 50274 }, "aaaa")
    local t = texts[1]
    W.addonMsg("Stranger", t)
    eq(#ds, 0, "non-member refused")
    W.addonMsg(W.members.player.name, t)
    eq(#ds, 0, "own echo refused")
    W.addonMsg("Testplayer2-SomeRealm", t, "GUILD")
    W.addonMsg("Testplayer2", t, "WHISPER")
    eq(#ds, 0, "other channels refused")
    W.addonMsg("Testplayer2", t, "RAID", "OTHERPFX")
    eq(#ds, 0, "other prefix ignored")
    eq(LS.stats().rejected, 4, "rejections counted (own echo, stranger, two channels)")
    W.addonMsg("Testplayer2-SomeRealm", t)
    eq(#ds, 1, "member with a realm suffix accepted")

    local bad = {
        "", "garbage", "2;aaaa;1;1;Boss;50274:0:0:0:0:0:0:0x1",           -- version
        "1;aaaa;0;1;Boss;50274:0:0:0:0:0:0:0x1",                           -- idx 0
        "1;aaaa;2;1;Boss;50274:0:0:0:0:0:0:0x1",                           -- idx > total
        "1;aaaa;1;9;Boss;50274:0:0:0:0:0:0:0x1",                           -- total > MAX_CHUNKS
        "1;aaaa;1;1;Boss;",                                                 -- no entries
        "1;aaaa;1;1;Boss;0:0:0:0:0:0:0:0x1",                                -- id 0
        "1;aaaa;1;1;Boss;50274:0:0:0:0:0:0x1",                              -- 7 fields
        "1;aaaa;1;1;Boss;50274:0:0:0:0:0:0:0:0x1",                          -- 9 fields
        "1;aaaa;1;1;Boss;50274:0:0:0:0:0:0:0x0",                            -- qty 0
        "1;aaaa;1;1;Boss;50274:0:0:0:0:0:0:0x1001",                         -- qty over cap
        "1;aaaa;1;1;Boss;5o274:0:0:0:0:0:0:0x1",                            -- non-numeric
        "1;aaaa;1;1;Boss;99999999:0:0:0:0:0:0:0x1",                         -- id above cap
        "1;aaaa;1;1;Boss;50274:12345678901:0:0:0:0:0:0x1",                  -- field too long
        "1;aaaa;1;1;" .. string.rep("s", 65) .. ";50274:0:0:0:0:0:0:0x1",  -- src too long
        "1;aaaa;1;1;Bo|ss;50274:0:0:0:0:0:0:0x1",                           -- pipe in src
        "1;aaaa;1;1;Boss;50274:0:0:0:0:0:0:0x1;extra",                      -- extra field
        "1;aaaa;1;1;Boss;" .. string.rep("50274:0:0:0:0:0:0:0x1,", 12) .. "50274:0:0:0:0:0:0:0x1", -- over 254 bytes
    }
    local before = LS.stats().malformed
    for i, m in ipairs(bad) do
        local ok = pcall(W.addonMsg, "Testplayer2", m)
        check(ok, "malformed " .. i .. " does not raise")
    end
    eq(LS.stats().malformed - before, #bad, "every malformed message counted")
    eq(#ds, 1, "malformed messages recorded nothing")
    check(LS.decode(nil) == nil and LS.decode(42) == nil, "non-string text refused")
    eq(LS.stats().errors, 0, "no handler errors")

    -- too many entries for one list
    local many = {}
    for i = 1, 41 do many[i] = { i = 40000 + i, s = "item:" .. (40000 + i) .. ":0:0:0:0:0:0:0", q = 1 } end
    check(LS.decode("1;aaaa;1;1;B;" .. table.concat((function()
        local e = {}
        for i = 1, 41 do e[i] = "1:0:0:0:0:0:0:0x1" end
        return e
    end)(), ",")) == nil, "over 40 entries in one chunk refused")

    -- batch bookkeeping: duplicate chunk, mismatched total, expiry, emblem filter
    local a = shareTexts("Boss B", { 50281, 50282, 50283, 50284, 50285, 50286, 50287, 50288, 50289, 50290, 50291, 50292 }, "bbbb")
    check(#a >= 2, "two or more chunks")
    W.addonMsg("Testplayer2", a[1])
    W.addonMsg("Testplayer2", a[1])
    eq(#ds, 1, "duplicate chunk does not complete a batch")
    W.advance(LS.BATCH_TTL + 1)
    W.addonMsg("Testplayer3", shareTexts("Boss C", { 50301 }, "cccc")[1])
    eq(LS.stats().expired, 1, "incomplete batch expired")
    eq(#ds, 2, "the single-chunk list from another sender was recorded")
    local em = shareTexts("Boss D", { 40752, 50302 }, "dddd")
    for i = 1, #em do W.addonMsg("Testplayer2", em[i]) end
    eq(#ds, 3, "list with an emblem recorded")
    eq(#ds[3].d, 1, "emblem dropped on receipt")
    eq(ds[3].d[1].i, 50302, "the epic stays")
    local onlyEmblem = shareTexts("Boss E", { 40752 }, "eeee")
    W.addonMsg("Testplayer2", onlyEmblem[1])
    eq(#ds, 3, "a list of only emblems records nothing")

    -- mismatched total on the same batch id drops the batch
    local m1 = "1;ffff;1;2;Boss F;50310:0:0:0:0:0:0:0x1"
    local m2 = "1;ffff;2;3;Boss F;50311:0:0:0:0:0:0:0x1"
    W.addonMsg("Testplayer2", m1)
    W.addonMsg("Testplayer2", m2)
    eq(#ds, 3, "inconsistent chunks record nothing")

    -- batch table is bounded
    for i = 1, LS.MAX_BATCHES + 5 do
        W.addonMsg("Testplayer2", "1;k" .. i .. ";1;2;Boss G;50320:0:0:0:0:0:0:0x1")
    end
    eq(LS.stats().batches, LS.MAX_BATCHES, "reassembly table capped")
end

------------------------------------------------------------------ dedupe against own window / roll
do
    local W, ds = boot(5)
    window(W, "Boss H", { 50274, 50275 })
    eq(#ds, 1, "own window")
    -- another member shares the same corpse (items in another order)
    local rows = { { i = 50275, s = "item:50275:0:0:0:0:0:0:0", q = 1 }, { i = 50274, s = "item:50274:0:0:0:0:0:0:0", q = 1 } }
    local texts = LS.encode("Boss H", rows, "hhhh")
    for i = 1, #texts do W.addonMsg("Testplayer2", texts[i]) end
    eq(#ds, 1, "same src and item multiset as the own window: skipped")
    -- different src: recorded
    texts = LS.encode("Boss I", rows, "iiii")
    for i = 1, #texts do W.addonMsg("Testplayer2", texts[i]) end
    eq(#ds, 2, "same items, other container: recorded")
    -- after 5 minutes the memory is gone
    W.advance(301)
    texts = LS.encode("Boss H", rows, "jjjj")
    for i = 1, #texts do W.addonMsg("Testplayer2", texts[i]) end
    eq(#ds, 3, "same corpse after 5 min: recorded again")

    -- shared first, own window second: the own window is skipped and not broadcast
    local W2, ds2 = boot(5)
    local t = LS.encode("Boss K", rows, "kkkk")
    for i = 1, #t do W2.addonMsg("Testplayer2", t[i]) end
    eq(#ds2, 1, "shared list recorded")
    window(W2, "Boss K", { 50274, 50275 })
    eq(#ds2, 1, "own window of an already shared corpse: skipped")
    eq(#W2.addonSent, 0, "and not broadcast back")

    -- a roll record with the same src and items is also covered
    local W3, ds3 = boot(5)
    startKill("Thorim")
    W3.startRoll(1, W3.itemLink(50274, EPIC))
    W3.startRoll(2, W3.itemLink(50275, EPIC))
    W3.advance(3)
    eq(#ds3, 1, "roll record")
    eq(ds3[1].src, "Thorim", "src Thorim")
    local t3 = LS.encode("Thorim", rows, "llll")
    for i = 1, #t3 do W3.addonMsg("Testplayer2", t3[i]) end
    eq(#ds3, 1, "shared list equal to the roll batch: skipped")

    -- an unnamed container is only remembered for 60 s (two bosses can drop the same set)
    local W4, ds4 = boot(5)
    local tn = LS.encode(nil, rows, "mmmm")
    for i = 1, #tn do W4.addonMsg("Testplayer2", tn[i]) end
    eq(#ds4, 1, "unnamed list recorded")
    eq(ds4[1].src, nil, "no src")
    W4.advance(30)
    for i = 1, #tn do W4.addonMsg("Testplayer3", tn[i]) end
    eq(#ds4, 1, "unnamed duplicate within 60 s skipped")
    W4.advance(60)
    for i = 1, #tn do W4.addonMsg("Testplayer3", tn[i]) end
    eq(#ds4, 2, "unnamed set again after 60 s recorded")
end

------------------------------------------------------------------ not running / not in an instance
do
    local W, ds = boot(5)
    local t = shareTexts("Boss L", { 50274 }, "nnnn")[1]
    W.instance.type = "none"
    W.addonMsg("Testplayer2", t)
    eq(#ds, 0, "not in an instance: refused")
    window(W, "Boss L", { 50274 })
    eq(#W.addonSent, 0, "not in an instance: nothing broadcast")
    W.instance.type = "party"
    W.addonMsg("Testplayer2", t, "PARTY")
    eq(#ds, 1, "party instance accepted")
    Cap.disable()
    local n = 0
    for _, fr in ipairs(W.frames) do if fr.events.CHAT_MSG_ADDON or fr.events.START_LOOT_ROLL then n = n + 1 end end
    eq(n, 0, "events unregistered when disabled")
    W.addonMsg("Testplayer3", shareTexts("Boss M", { 50275 }, "oooo")[1], "PARTY")
    eq(#ds, 1, "not running: nothing")
    eq(LS.isRunning(), false, "LootShare stopped with Capture")
    eq(LS.onOwnWindow("x", { { i = 1, s = "item:1:0:0:0:0:0:0:0", q = 1 } }), false, "no broadcast while stopped")
end

------------------------------------------------------------------ status carries the share counters
do
    local W = boot(3)
    local x = E.status()
    check(x.loot ~= nil and x.loot.share ~= nil and x.loot.share.running == true, "status.loot.share")
end

print(string.format("lootshare spec: %d checks, %d failures", checks, failures))
if failures > 0 then error("lootshare spec failed") end
