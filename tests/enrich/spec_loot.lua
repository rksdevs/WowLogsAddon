-- Boss drops (record D, capture only): chat patterns (English and a German-shaped global set), quantity, the epic
-- filter and the emblem exclusion, roster name -> GUID, the loot window (coin and non-item slots, dedupe), batching and
-- splitting, lane D (order, own overflow), off/disable behaviour, status. Fake 3.3.5a client with a group. Synthetic
-- names and ids only. Run with tests/enrich/run.js.

dofile("tests/enrich/load.lua")
local Fake = dofile("tests/enrich/fakeclient.lua")
local E = WowLogsEnrich
local Cap, Q, L, K = E.Capture, E.Queue, E.Loot, E.Kill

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

local EPIC, LEGEND, RARE, GREEN = "ffa335ee", "ffff8000", "ff0070dd", "ff1eff00"

-- boot(n): n group members, Capture enabled (Loot started by it), D records seen through the onRecord hook.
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

local function timers(W)
    local n = 0
    for _, fr in ipairs(W.frames) do if fr.scripts.OnUpdate then n = n + 1 end end
    return n
end

local function selfMsg(link, qty)
    if qty then return "You receive loot: " .. link .. "x" .. qty .. "." end
    return "You receive loot: " .. link .. "."
end
local function otherMsg(name, link, qty)
    if qty then return name .. " receives loot: " .. link .. "x" .. qty .. "." end
    return name .. " receives loot: " .. link .. "."
end

------------------------------------------------------------------ inert until needed
do
    local W = boot(4)
    check(L.isRunning(), "started with Capture")
    local base = timers(W)
    local ev = W.calls.RegisterEvent
    W.advance(30)
    eq(timers(W), base, "no OnUpdate of its own while idle")
    eq(W.calls.RegisterEvent, ev, "no further events registered")
    eq(Q.size("D"), 0, "nothing queued")
    local on = false
    for _, fr in ipairs(W.frames) do if fr.events.CHAT_MSG_LOOT then on = true end end
    check(on, "CHAT_MSG_LOOT is registered while enabled")
end

------------------------------------------------------------------ English patterns: self, other, quantity
do
    local W, ds = boot(5)
    local base = timers(W)
    local me = W.members.player.name
    W.chatLoot(selfMsg(W.itemLink(50274, EPIC)))
    W.chatLoot(selfMsg(W.itemLink(43102, EPIC), 3))
    W.chatLoot(otherMsg("Testplayer2", W.itemLink(45038, LEGEND)))
    W.chatLoot(otherMsg("Testplayer3", W.itemLink(47242, EPIC), 2))
    eq(#ds, 0, "nothing before the debounce")
    eq(timers(W), base + 1, "debounce timer exists while something is pending")
    W.advance(1)
    eq(#ds, 0, "still waiting after 1 s")
    W.advance(1.5)
    eq(#ds, 1, "one message for the burst")
    eq(timers(W), base, "timer removed after the flush")
    local r = ds[1]
    eq(r.t, "D", "type")
    eq(r.k, "C", "kind chat")
    eq(r.v, 1, "version")
    eq(r.obs, W.playerGuid, "obs")
    check(r.wallMs ~= nil, "wallMs set")
    eq(#r.d, 4, "four items")
    local a, b, c, d = r.d[1], r.d[2], r.d[3], r.d[4]
    eq(a.i, 50274, "item id")
    eq(a.s, "item:50274:0:0:0:0:0:0:0", "item string: nine fields, no level")
    eq(a.q, 1, "qty 1")
    eq(a.g, W.playerGuid, "self guid")
    eq(a.n, me, "self name")
    eq(b.q, 3, "self multiple qty")
    eq(c.i, 45038, "legendary kept")
    eq(c.n, "Testplayer2", "other recipient")
    eq(c.g, W.members.raid2.guid, "recipient GUID from the roster")
    eq(d.q, 2, "other multiple qty")
    eq(d.g, W.members.raid3.guid, "second recipient GUID")
    check(a.o >= 0 and a.o <= 5000, "offset is relative and small")
    eq(a.o, 0, "first item offset 0")
    eq(Cap.stats().captured.D, 1, "Capture counts D")
    eq(Q.size("D"), 1, "queued on lane D")
    eq(L.stats().items, 4, "items counted")
end

------------------------------------------------------------------ quality filter and the emblem exclusion
do
    local W, ds = boot(4)
    W.chatLoot(selfMsg(W.itemLink(1001, GREEN)))
    W.chatLoot(selfMsg(W.itemLink(1002, RARE)))
    W.chatLoot(selfMsg(W.itemLink(1003, "ff9d9d9d")))
    W.chatLoot(selfMsg(W.itemLink(1004, "ffffffff")))
    for _, id in ipairs({ 40752, 40753, 45624, 47241, 49426 }) do W.chatLoot(selfMsg(W.itemLink(id, EPIC), 12)) end
    -- epic tokens and currencies that are not emblems are kept
    for _, id in ipairs({ 40610, 34057, 50274, 47242, 49643, 49644 }) do W.chatLoot(selfMsg(W.itemLink(id, EPIC))) end
    W.chatLoot(selfMsg("garbage without a link"))
    W.advance(3)
    eq(#ds, 1, "one message")
    local got = {}
    for _, it in ipairs(ds[1].d) do got[#got + 1] = it.i end
    eq(table.concat(got, ","), "40610,34057,50274,47242,49643,49644", "only epic non-emblem items, in order")
    local s = L.stats()
    eq(s.excluded, 5, "five emblem lines counted")
    eq(s.notEpic, 4, "four non-epic lines counted")
    eq(s.badLink, 1, "link-less loot line counted")
    check(L.EXCLUDED_ITEMS[40752] and L.EXCLUDED_ITEMS[40753] and L.EXCLUDED_ITEMS[45624] and L.EXCLUDED_ITEMS[47241]
        and L.EXCLUDED_ITEMS[49426], "exclusion table lists the five emblems")
end

------------------------------------------------------------------ lines that are not loot: rolls, created, pushed, other chat
do
    local W, ds = boot(4)
    local lk = W.itemLink(50274, EPIC)
    W.chatLoot("Testplayer1 won: " .. lk)
    W.chatLoot("Need Roll - 87 for " .. lk .. " by Testplayer1")
    W.chatLoot("Testplayer1 has selected Need for: " .. lk)
    W.chatLoot("You receive item: " .. lk .. ".")
    W.chatLoot("You create: " .. lk .. ".")
    W.chatLoot("Testplayer1 creates: " .. lk .. ".")
    W.chatLoot("Testplayer1 receives item: " .. lk .. ".")
    W.chatLoot("You receive loot: " .. lk)
    W.chatLoot(nil)
    W.chatLoot(42)
    W.advance(3)
    eq(#ds, 0, "none of them is a drop")
    eq(L.stats().matched, 0, "none matched")
    check(L.stats().noMatch >= 7, "counted as not matching")
end

------------------------------------------------------------------ German-shaped globals, magic characters, positional arguments
do
    local W, ds = boot(4)
    local saved = {}
    local function setG(k, v) saved[k] = true; _G[k] = v end
    setG("LOOT_ITEM_SELF", "Ihr erhaltet (Beute): %s.")
    setG("LOOT_ITEM_SELF_MULTIPLE", "Ihr erhaltet (Beute): %sx%d.")
    setG("LOOT_ITEM", "%s erh\195\164lt Beute: %s.")
    setG("LOOT_ITEM_MULTIPLE", "%s erh\195\164lt Beute: %sx%d.")
    L.stop(); L.start()                       -- patterns are built at start
    W.chatLoot("Ihr erhaltet (Beute): " .. W.itemLink(50274, EPIC) .. ".")
    W.chatLoot("Ihr erhaltet (Beute): " .. W.itemLink(43102, EPIC) .. "x4.")
    W.chatLoot("Testplayer2 erh\195\164lt Beute: " .. W.itemLink(45038, EPIC) .. ".")
    W.chatLoot("Testplayer3 erh\195\164lt Beute: " .. W.itemLink(47242, EPIC) .. "x2.")
    -- the English text does not match any more (the global replaced it)
    W.chatLoot(selfMsg(W.itemLink(99999, EPIC)))
    W.advance(3)
    eq(#ds, 1, "one message")
    eq(#ds[1].d, 4, "four German lines parsed")
    eq(ds[1].d[1].i, 50274, "self, German")
    eq(ds[1].d[2].q, 4, "self multiple, German")
    eq(ds[1].d[3].g, W.members.raid2.guid, "other, German")
    eq(ds[1].d[4].q, 2, "other multiple, German")

    -- positional arguments in another order: %2$s first
    setG("LOOT_ITEM", "%2$s geht an %1$s.")
    L.stop(); L.start()
    W.chatLoot(W.itemLink(51111, EPIC) .. " geht an Testplayer1.")
    W.advance(3)
    eq(#ds, 2, "positional message")
    eq(ds[2].d[1].i, 51111, "positional: link argument")
    eq(ds[2].d[1].n, "Testplayer1", "positional: name argument")

    -- a global with the wrong number of arguments falls back to English
    setG("LOOT_ITEM_SELF", "broken %s %s")
    L.stop(); L.start()
    W.chatLoot(selfMsg(W.itemLink(52222, EPIC)))
    W.advance(3)
    eq(#ds, 3, "English fallback for a broken global")
    for k in pairs(saved) do _G[k] = nil end
end

------------------------------------------------------------------ missing globals: English fallback
do
    local W, ds = boot(3)
    check(_G.LOOT_ITEM == nil and _G.LOOT_ITEM_SELF == nil, "the fake client defines no loot globals")
    W.chatLoot(otherMsg("Testplayer1", W.itemLink(50274, EPIC)))
    W.advance(3)
    eq(#ds, 1, "English text used")
end

------------------------------------------------------------------ roster names: realm suffix, unknown, cache per signature
do
    local W, ds = boot(4)
    W.chatLoot(otherMsg("Testplayer1-Somerealm", W.itemLink(50274, EPIC)))
    W.chatLoot(otherMsg("Nobodyknown", W.itemLink(50275, EPIC)))
    W.advance(3)
    eq(ds[1].d[1].n, "Testplayer1", "realm suffix stripped from the name")
    eq(ds[1].d[1].g, W.members.raid1.guid, "GUID found")
    eq(ds[1].d[2].n, "Nobodyknown", "unknown recipient: name kept")
    check(ds[1].d[2].g == nil, "unknown recipient: no guid")
    eq(L.stats().unknownRecipient, 1, "unknown recipient counted")

    -- the roster changes: a new member is found at the next flush
    W.members.raid4 = { guid = "0x0600000000000C77", name = "Latecomer", class = "MAGE", race = "Human", level = 80, connected = true, visible = true }
    W.raidMembers = 5
    W.chatLoot(otherMsg("Latecomer", W.itemLink(50276, EPIC)))
    W.advance(3)
    eq(ds[2].d[1].g, "0x0600000000000C77", "new member resolved after the roster changed")

end

-- the name map is cached while the roster stays the same (the other modules are left out so only Loot lists the roster)
do
    local W = Fake.install()
    Fake.resetModules()
    local ds = {}
    Cap.hooks.onRecord = function(kind, rec) if kind == "D" then ds[#ds + 1] = rec end end
    Cap.skipModules = true
    W.setGroup(4)
    Cap.enable()
    L.start()
    W.chatLoot(otherMsg("Testplayer1", W.itemLink(50277, EPIC)))
    W.advance(3)
    local calls = 0
    local orig = E.Roster.list
    E.Roster.list = function() calls = calls + 1 return orig() end
    W.chatLoot(otherMsg("Testplayer1", W.itemLink(50278, EPIC)))
    W.advance(3)
    W.chatLoot(otherMsg("Testplayer2", W.itemLink(50279, EPIC)))
    W.advance(3)
    E.Roster.list = orig
    Cap.skipModules = false
    eq(#ds, 3, "three messages")
    eq(ds[3].d[1].g, W.members.raid2.guid, "resolved from the cached map")
    eq(calls, 2, "one roster read per flush (the signature), no map rebuild")
end

------------------------------------------------------------------ only inside a raid or party instance
do
    local W, ds = boot(4)
    W.instance.type = "none"
    W.chatLoot(selfMsg(W.itemLink(50274, EPIC)))
    W.advance(3)
    eq(#ds, 0, "nothing outside an instance")
    check(L.stats().outside >= 1, "counted as outside")
    W.instance.type = "party"
    W.chatLoot(selfMsg(W.itemLink(50274, EPIC)))
    W.advance(3)
    eq(#ds, 1, "party instance counts")
end

------------------------------------------------------------------ batching: 10 per message, nothing lost
do
    local W, ds = boot(6)
    for i = 1, 25 do W.chatLoot(otherMsg("Testplayer" .. (i % 5 + 1), W.itemLink(60000 + i, EPIC))) end
    W.advance(3)
    local total = 0
    for _, r in ipairs(ds) do
        check(#r.d <= L.CHAT_BATCH, "chat batch size respected")
        total = total + #r.d
    end
    eq(#ds, 3, "25 items: 10 + 10 + 5")
    eq(total, 25, "all items sent")
    eq(L.stats().notSent, 0, "none refused")
    -- offsets are relative to each message's own wallMs
    for _, r in ipairs(ds) do eq(r.d[1].o, 0, "first offset of each message is 0") end
end

------------------------------------------------------------------ offsets span seconds
do
    local W, ds = boot(3)
    W.chatLoot(selfMsg(W.itemLink(50274, EPIC)))
    W.advance(1)
    W.chatLoot(selfMsg(W.itemLink(50275, EPIC)))
    W.advance(3)
    eq(#ds, 1, "one message")
    eq(ds[1].d[1].o, 0, "first")
    check(ds[1].d[2].o >= 1000 and ds[1].d[2].o <= 2000, "second one second later (" .. tostring(ds[1].d[2].o) .. ")")
end

------------------------------------------------------------------ chunk limit: a message that needs too many chunks is split
do
    local W, ds = boot(6)
    L.MAX_CHUNKS = 1
    local oldChunk = E.Codec.MAX_CHUNK
    E.Codec.MAX_CHUNK = 250                   -- small chunks: ten items cannot fit one
    local seed = 7
    local function rnd(n) seed = (seed * 1103515245 + 12345) % 2147483648 return math.floor(seed / 65536) % n end
    for i = 1, 10 do
        W.chatLoot(otherMsg("Testplayer" .. (i % 5 + 1), W.itemLink(40000 + rnd(9000), EPIC, 3000 + rnd(900), 3200 + rnd(700), 3200 + rnd(700), 3200 + rnd(700), 3200 + rnd(700), -(1 + rnd(250)))))
    end
    W.advance(3)
    L.MAX_CHUNKS = 2
    E.Codec.MAX_CHUNK = oldChunk
    -- the onRecord hook sees every attempt, including the ones refused for their size: count what was queued
    check(L.stats().splits >= 1, "split happened (" .. L.stats().splits .. ")")
    eq(L.stats().items, 10, "all ten items still sent")
    eq(L.stats().notSent, 0, "none refused")
end

------------------------------------------------------------------ pending backlog is bounded
do
    local W, ds = boot(3)
    for i = 1, L.MAX_PENDING + 5 do W.chatLoot(selfMsg(W.itemLink(70000 + i, EPIC))) end
    eq(L.stats().pending, L.MAX_PENDING, "pending capped")
    eq(L.stats().pendingDropped, 5, "oldest dropped")
    W.advance(3)
    eq(ds[1].d[1].i, 70006, "the oldest five are the ones gone")
end

------------------------------------------------------------------ loot window
do
    local W, ds = boot(5)
    W.tooltip.shown, W.tooltip.text = true, "|cffffffffTest Boss Remains|r"
    W.setLootWindow({
        { coin = true },
        { link = nil },                                          -- not an item (money slot without the flag, currency)
        { link = W.itemLink(50274, EPIC), qty = 1 },
        { link = W.itemLink(1001, GREEN), qty = 2 },
        { link = W.itemLink(40752, EPIC), qty = 2 },             -- emblem
        { link = W.itemLink(43102, EPIC), qty = 3 },
        { link = W.itemLink(45038, LEGEND), qty = 1 },
        { link = "|cffa335ee|Hspell:1234|h[Not an item]|h|r" },
    })
    W.fire("LOOT_OPENED")
    eq(#ds, 1, "one window message")
    local r = ds[1]
    eq(r.k, "W", "kind window")
    eq(r.src, "Test Boss Remains", "container name, colour codes removed")
    eq(r.obs, W.playerGuid, "obs")
    eq(#r.d, 3, "coin, non-item, green and emblem slots left out")
    eq(r.d[1].i, 50274, "first epic")
    eq(r.d[1].s, "item:50274:0:0:0:0:0:0:0", "item string")
    eq(r.d[2].q, 3, "qty from the slot")
    eq(r.d[3].i, 45038, "legendary kept")
    check(r.d[1].g == nil and r.d[1].n == nil and r.d[1].o == nil, "no recipient or offset on a window item")
    eq(Cap.stats().captured.D, 1, "counted")
    eq(L.stats().windowItems, 3, "window items counted")

    -- the same container and set again: nothing; 60 s later: again
    W.fire("LOOT_OPENED")
    eq(#ds, 1, "same window again within 60 s: deduped")
    eq(L.stats().deduped, 1, "dedupe counted")
    W.advance(30)
    W.fire("LOOT_OPENED")
    eq(#ds, 1, "still within 60 s")
    W.advance(31)
    W.fire("LOOT_OPENED")
    eq(#ds, 2, "after 60 s it is sent again")

    -- a different item set from the same container is a new window
    W.setLootWindow({ { link = W.itemLink(50274, EPIC), qty = 1 } })
    W.fire("LOOT_OPENED")
    eq(#ds, 3, "different set of the same container")
    -- the same set from another container is new too
    W.tooltip.text = "Other Chest"
    W.fire("LOOT_OPENED")
    eq(#ds, 4, "same set, other container")
    eq(ds[4].src, "Other Chest", "second container name")

    -- the order of the slots does not matter
    W.setLootWindow({ { link = W.itemLink(43102, EPIC), qty = 3 }, { link = W.itemLink(50274, EPIC), qty = 1 } })
    W.fire("LOOT_OPENED")
    W.setLootWindow({ { link = W.itemLink(50274, EPIC), qty = 1 }, { link = W.itemLink(43102, EPIC), qty = 3 } })
    W.fire("LOOT_OPENED")
    eq(#ds, 5, "the same set in another order is deduped")
end

------------------------------------------------------------------ window: nothing worth sending, no container name, long name, split above 16
do
    local W, ds = boot(4)
    W.tooltip.shown = false
    W.setLootWindow({ { coin = true }, { link = W.itemLink(1001, GREEN), qty = 1 } })
    W.fire("LOOT_OPENED")
    eq(#ds, 0, "only coin and green: nothing")
    W.setLootWindow({ { link = W.itemLink(50274, EPIC), qty = 1 } })
    W.fire("LOOT_OPENED")
    eq(#ds, 1, "sent without a container name")
    check(ds[1].src == nil, "src omitted when unknown")

    W.tooltip.shown, W.tooltip.text = true, string.rep("\195\169", 100)
    W.setLootWindow({ { link = W.itemLink(50275, EPIC), qty = 1 } })
    W.fire("LOOT_OPENED")
    eq(#ds, 2, "long name")
    eq(ds[2].src, string.rep("\195\169", 100), "the hook sees the full name; the encoder cuts it (caps)")
    check(E.Codec.CAPS.src == 64 and E.Codec.CAPS.s == 120, "Codec caps: src 64, s 120")
    local js = E.Json.encode(ds[2], E.Codec.CAPS)
    check(not js:find(string.rep("\\u00e9", 33), 1, true) and js:find(string.rep("\\u00e9", 32), 1, true) ~= nil, "src cut to 64 bytes on whole characters")

    local slots = {}
    for i = 1, 20 do slots[i] = { link = W.itemLink(80000 + i, EPIC), qty = 1 } end
    W.setLootWindow(slots)
    W.tooltip.text = "Big Chest"
    W.fire("LOOT_OPENED")
    eq(#ds, 4, "20 items: two messages")
    eq(#ds[3].d, 16, "first has 16")
    eq(#ds[4].d, 4, "second has 4")
    eq(L.stats().windowItems, 1 + 1 + 20, "window items counted")
end

------------------------------------------------------------------ the window needs an instance and a running module
do
    local W, ds = boot(4)
    W.setLootWindow({ { link = W.itemLink(50274, EPIC), qty = 1 } })
    W.instance.type = "none"
    W.fire("LOOT_OPENED")
    eq(#ds, 0, "no window record outside an instance")
    W.instance.type = "raid"
    Cap.disable()
    W.fire("LOOT_OPENED")
    eq(#ds, 0, "nothing after disable")
    -- Capture on, module not running (skipModules): the handler is a no-op
    local W2 = Fake.install()
    Fake.resetModules()
    local seen = 0
    Cap.hooks.onRecord = function(kind) if kind == "D" then seen = seen + 1 end end
    Cap.skipModules = true
    W2.setGroup(3)
    Cap.enable()
    W2.setLootWindow({ { link = W2.itemLink(50274, EPIC), qty = 1 } })
    W2.fire("LOOT_OPENED")
    eq(seen, 0, "Loot not running: no record")
    eq(Cap.stats().errors, 0, "and no error")
    Cap.skipModules = false
end

------------------------------------------------------------------ LOOT_OPENED: Kill and Loot are guarded separately
do
    local W, ds = boot(4)
    W.setLootWindow({ { link = W.itemLink(50274, EPIC), qty = 1 } })
    local orig = K.onLoot
    K.onLoot = function() error("kill boom") end
    W.fire("LOOT_OPENED")
    K.onLoot = orig
    eq(#ds, 1, "Loot still ran after Kill failed")
    eq(Cap.stats().errors, 1, "Kill's error counted by Capture")

    local called = 0
    K.onLoot = function() called = called + 1 return false end
    local origW = L.onWindow
    L.onWindow = function() error("loot boom") end
    W.fire("LOOT_OPENED")
    L.onWindow = origW
    K.onLoot = orig
    eq(called, 1, "Kill still ran after Loot failed")
    eq(Cap.stats().errors, 2, "Loot's error counted by Capture")
end

------------------------------------------------------------------ Kill behaviour is unchanged by the extension
do
    local W, ds = boot(4)
    local calls = 0
    local orig = K.onLoot
    K.onLoot = function(now, wall) calls = calls + 1 check(type(now) == "number" and type(wall) == "number", "Kill.onLoot arguments") return false end
    W.fire("LOOT_OPENED")
    K.onLoot = orig
    eq(calls, 1, "Kill.onLoot called once per LOOT_OPENED with (now, wall)")
end

------------------------------------------------------------------ lane D: below E, C, G; above L, H, N, P; its own overflow only
do
    local order = {}
    for i, k in ipairs(Q.ORDER) do order[k] = i end
    eq(table.concat(Q.ORDER, ""), "ECGDLHNP", "lane order E, C, G, D, L, H, N, P")
    check(order.E < order.D and order.C < order.D and order.G < order.D, "D below E, C, G")
    check(order.D < order.L and order.D < order.H and order.D < order.N and order.D < order.P, "D above L, H, N, P")
    eq(Q.LANES.D.cap, 6, "cap 6")
    eq(Q.LANES.D.ttl, 1800, "ttl 30 min")
    Q.reset()
    local function msg(t) return { "[[WLOG_E1_s_" .. t .. "_1/1_00000000]]x" } end
    for i = 1, 9 do Q.push("D", msg("d" .. i), 0) end
    eq(Q.size("D"), 6, "lane D holds 6")
    eq(Q.stats().droppedByKind.D, 3, "three oldest D dropped")
    Q.push("L", msg("l"), 0)
    Q.push("E", msg("e"), 0)
    Q.push("G", msg("g"), 0)
    eq(Q.size("L") + Q.size("E") + Q.size("G"), 3, "other lanes untouched by D's overflow")
    check(Q.peek():find("_e_", 1, true) ~= nil, "E first")
    Q.ack()
    check(Q.peek():find("_g_", 1, true) ~= nil, "then G")
    Q.ack()
    check(Q.peek():find("_d4_", 1, true) ~= nil, "then the oldest surviving D")
    for _ = 1, 6 do Q.ack() end
    check(Q.peek():find("_l_", 1, true) ~= nil, "L after all of D")
    -- ttl
    Q.reset()
    Q.push("D", msg("old"), 0)
    eq(Q.evict(1801), 1, "D expires after 30 min")
    Q.reset()
end

------------------------------------------------------------------ E is never starved by a drop flood (real hub)
do
    local W, ds = boot(6)
    for i = 1, 60 do W.chatLoot(otherMsg("Testplayer" .. (i % 5 + 1), W.itemLink(90000 + i, EPIC))) end
    W.advance(3)
    check(Q.size("D") >= 3, "D queued")
    Cap.pushRecord("E", { v = 1, t = "E", obs = W.playerGuid, g = "0xF130008063000101", name = "Boss", startMs = 1, hpPm = 0, ps = 1 })
    local _, e = Q.peek()
    eq(e.kind, "E", "E is first in line behind a drop backlog")
end

------------------------------------------------------------------ cost: failed casts for a typical 25-man boss
do
    local orig, chunks, msgs = E.Codec.build, 0, 0
    E.Codec.build = function(sid, mid, rec, caps)
        local ch, err = orig(sid, mid, rec, caps)
        if ch and rec.t == "D" then chunks, msgs = chunks + #ch, msgs + 1 end
        return ch, err
    end
    local W, ds = boot(25)
    W.tooltip.shown, W.tooltip.text = true, "Test Boss Remains"
    local slots = {}
    for i = 1, 6 do slots[i] = { link = W.itemLink(50270 + i, EPIC), qty = 1 } end
    W.setLootWindow(slots)
    W.fire("LOOT_OPENED")
    local winChunks = chunks
    for i = 1, 6 do W.chatLoot(otherMsg("Testplayer" .. (i + 3), W.itemLink(50270 + i, EPIC))) end
    W.advance(3)
    E.Codec.build = orig
    print(string.format("D drops: 25-man boss, 6 epics: window %.0f chunk(s) + chat %.0f chunk(s) = %.0f failed casts, %.0f message(s)",
        winChunks, chunks - winChunks, chunks, msgs))
    check(chunks <= 4, "a boss with six epics costs at most 4 failed casts (" .. chunks .. ")")
end

------------------------------------------------------------------ off, disable and stand-down: nothing registered, state dropped
do
    local W, ds = boot(3)
    W.chatLoot(selfMsg(W.itemLink(50274, EPIC)))
    Cap.disable()
    check(not L.isRunning(), "Capture.disable stops Loot")
    for _, fr in ipairs(W.frames) do
        check(not fr.events.CHAT_MSG_LOOT and not fr.events.LOOT_OPENED, "no loot event left registered")
        check(fr.scripts.OnUpdate == nil, "no timer left")
    end
    W.advance(10)
    eq(#ds, 0, "nothing flushed after disable")
    eq(Q.size("D"), 0, "lane cleared")
    W.chatLoot(selfMsg(W.itemLink(50274, EPIC)))
    W.advance(3)
    eq(#ds, 0, "events after disable are ignored")
    Cap.enable()
    W.chatLoot(selfMsg(W.itemLink(50274, EPIC)))
    W.advance(3)
    eq(#ds, 1, "works again after a re-enable")

    local W2 = Fake.install()
    Fake.resetModules()
    W2.setGroup(3)
    L.start()
    L.stop()
    local n = 0
    for _, fr in ipairs(W2.frames) do for _ in pairs(fr.events) do n = n + 1 end end
    eq(n, 0, "start/stop leaves no event registered")
    local W3 = Fake.install()
    Fake.resetModules()
    eq(W3.calls.RegisterEvent, 0, "a fresh client has none registered before enable")
end

------------------------------------------------------------------ errors are contained
do
    local W, ds = boot(4)
    W.chatLoot(otherMsg("Testplayer1", W.itemLink(50274, EPIC)))
    local orig = _G.UnitGUID
    _G.UnitGUID = function() error("boom") end
    local base = L.stats().errors
    W.advance(3)
    _G.UnitGUID = orig
    check(L.stats().errors > base, "an error is counted, not raised")
    check(L.isRunning(), "still running")
    W.chatLoot(otherMsg("Testplayer1", W.itemLink(50275, EPIC)))
    W.advance(3)
    eq(#ds, 1, "works afterwards")
end

------------------------------------------------------------------ status
do
    local W = boot(3)
    W.chatLoot(selfMsg(W.itemLink(50274, EPIC)))
    W.advance(3)
    local x = E.status()
    check(x.loot ~= nil and x.loot.items == 1, "status.loot")
    local lines = E.recordLines(x)
    check(#lines == 5 and lines[5]:find("^D boss drops") ~= nil, "D status line")
    check(lines[5]:find("chat items 1") ~= nil, "chat items shown")
    check(E.statusLine():find("D %d") ~= nil, "D in the status line")
end

print(string.format("loot spec: %d checks, %d failures", checks, failures))
if failures > 0 then error("loot spec failed") end
