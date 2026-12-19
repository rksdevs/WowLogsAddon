-- Lane priority and starvation: E and C first, then G, D (boss drops) and L, then H, then P; a flood of L, G or P can neither
-- push E/C out of the queue nor delay them by more than the rest of one started message. Also the drain cost of
-- a 25-man loadout baseline. Real relay, fake client. Run with tests/enrich/run.js.

dofile("tests/enrich/load.lua")
local Fake = dofile("tests/enrich/fakeclient.lua")
local E = WowLogsEnrich
local Cap, Q, R = E.Capture, E.Queue, E.Relay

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

-- deterministic pseudo-random numbers (no math.random: the sequence must not change between runs)
local seed = 12345
local function rnd(n)
    seed = (seed * 1103515245 + 12345) % 2147483648
    return math.floor(seed / 65536) % n
end

local function loadoutRecord(i, entropy)
    local rows = {}
    for _, slot in ipairs({ 1, 2, 3, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18 }) do
        local gems = { 0, 0, 0, 0 }
        for k = 1, (entropy and 3 or 2) do gems[k] = 3200 + rnd(entropy and 700 or 12) end
        rows[#rows + 1] = { slot, 40000 + rnd(12000), entropy and (3000 + rnd(900)) or (3000 + rnd(40)),
            gems[1], gems[2], gems[3], gems[4], (rnd(8) == 0) and -(1 + rnd(250)) or 0 }
    end
    local function ranks(n)
        local t = {}
        for k = 1, n do t[k] = string.format("%.0f", rnd(4)) end
        return table.concat(t)
    end
    return {
        v = 1, t = "L", obs = "0x0600000000000A01", g = string.format("0x06000000000C%02X", i), n = "Testplayer" .. i,
        cl = "PALADIN", rc = "Human", lv = 80, gear = rows,
        tal = { a = 1, g = { { r = { ranks(25), ranks(26), ranks(25) }, p = { 20, 21, 20 } }, { r = { ranks(25), ranks(26), ranks(25) }, p = { 20, 21, 20 } } } },
        gl = { 45743, 45744, 45745, 45746, 45747, 45748 }, h = "0badf00d",
    }
end

local function boot()
    local W = Fake.install()
    Fake.resetModules()
    Cap.skipModules = true
    W.logging, W.inCombat = true, true
    R.start()
    W.fire("PLAYER_REGEN_DISABLED")
    return W
end

-- Lands chunks one failed cast per second until the queue is empty or max seconds; returns the kinds in order.
local function drain(W, max)
    local order = {}
    for _ = 1, max do
        W.advance(1)
        local kind
        if R.isDirty() then
            local _, e = Q.peek()
            kind = e and e.kind
        end
        W.castFail("SPELL_FAILED_OUT_OF_RANGE")   -- the first one of a scope only applies the head
        if kind then order[#order + 1] = kind end
        if Q.size() == 0 then break end
    end
    return order
end

------------------------------------------------------------------ priority order of the lanes
do
    local W = boot()
    local function one(kind, mid, rec)
        rec.t = kind
        return Cap.pushRecord(kind, rec)
    end
    one("P", "p", { v = 1, obs = "x", c = {} })
    one("H", "h", { v = 1, obs = "x", u = {} })
    one("L", "l", loadoutRecord(1, false))
    one("G", "g", { v = 1, obs = "x", names = {}, p = {} })
    one("D", "d", { v = 1, obs = "x", k = "W", d = {} })
    one("C", "c", { v = 1, obs = "x", inst = "Test Raid" })
    one("E", "e", { v = 1, obs = "x", sig = {} })
    local order = drain(W, 40)
    local seen = {}
    local kinds = {}
    for _, k in ipairs(order) do
        if not seen[k] then seen[k] = true; kinds[#kinds + 1] = k end
    end
    eq(table.concat(kinds, ""), "ECGDLHP", "lane order E, C, G, D, L, H, P")
    eq(Q.size(), 0, "all drained")
end

------------------------------------------------------------------ a flood of L, G and P cannot starve or evict E and C
do
    local W = boot()
    for i = 1, 60 do Cap.pushRecord("L", loadoutRecord(i, true), { key = string.format("0x06000000000C%02X", i) }) end
    for i = 1, 20 do Cap.pushRecord("P", { v = 1, t = "P", obs = "x", c = { { i, i } } }) end
    for i = 1, 10 do Cap.pushRecord("G", { v = 1, t = "G", obs = "x", names = { "Test Guild" }, p = { { "0x0600000000000C01", 0, 1, "Raider" } } }) end
    local sizes = Q.stats().sizes
    eq(sizes.L, 40, "L lane capped at 40 (oldest dropped)")
    eq(sizes.P, 4, "P lane capped at 4 (oldest dropped)")
    eq(sizes.G, 4, "G lane capped at 4")
    -- start an L message (first chunk lands), then E and C arrive
    W.castFail("SPELL_FAILED_OUT_OF_RANGE")
    check(R.isDirty(), "armed")
    local _, head = Q.peek()
    eq(head.kind, "G", "G first of the flood")
    W.castFail("SPELL_FAILED_OUT_OF_RANGE")
    -- drain until an L message is started and mid-way
    local safety = 0
    while safety < 30 do
        safety = safety + 1
        W.advance(1)
        local _, e = Q.peek()
        if e and e.kind == "L" and e.idx >= 2 then break end
        W.castFail("SPELL_FAILED_OUT_OF_RANGE")
    end
    local _, cur = Q.peek()
    check(cur and cur.kind == "L" and cur.idx >= 2 and cur.idx <= #cur.chunks, "an L message is started")
    local remaining = #cur.chunks - cur.idx + 1
    Cap.pushRecord("E", { v = 1, t = "E", obs = "x", sig = {} })
    Cap.pushRecord("C", { v = 1, t = "C", obs = "x", inst = "Test Raid" })
    local landedKinds = {}
    for _ = 1, 20 do
        W.advance(1)
        local _, e = Q.peek()
        landedKinds[#landedKinds + 1] = e.kind
        W.castFail("SPELL_FAILED_OUT_OF_RANGE")
        if #landedKinds >= remaining + 2 then break end
    end
    local posE
    for i, k in ipairs(landedKinds) do if k == "E" and not posE then posE = i end end
    check(posE ~= nil and posE <= remaining + 1, "E lands after at most the rest of the started message (position "
        .. tostring(posE) .. ", rest " .. remaining .. ")")
    eq(landedKinds[posE + 1], "C", "then C")
    local st = Q.stats()
    eq(st.sizes.E + st.sizes.C, 0, "E and C were never evicted or dropped")
    print(string.format("starvation: E waited %.0f failed cast(s) behind a started L message of %.0f chunk(s)", posE - 1, #cur.chunks))
end

------------------------------------------------------------------ E and C are not displaced by overflow of other lanes
do
    local W = boot()
    for i = 1, 8 do Cap.pushRecord("E", { v = 1, t = "E", obs = "x", ps = i, sig = {} }) end
    for i = 1, 200 do
        Cap.pushRecord("L", loadoutRecord(i, true), { key = "k" .. i })
        Cap.pushRecord("P", { v = 1, t = "P", obs = "x", c = { { i } } })
    end
    eq(Q.stats().sizes.E, 8, "all 8 E messages still queued after 400 pushes into L and P")
    eq(Q.stats().droppedOverflow, 160 + 196, "the overflow came out of L and P only")
end

------------------------------------------------------------------ same-key L replaces the unsent one
do
    local W = boot()
    for _ = 1, 5 do Cap.pushRecord("L", loadoutRecord(7, true), { key = "same" }) end
    eq(Q.size("L"), 1, "one message per player")
    eq(Q.stats().replaced, 4, "four replaced")
end

------------------------------------------------------------------ cost of a 25-man loadout baseline
do
    for _, entropy in ipairs({ false, true }) do
        local W = boot()
        local chunksTotal, worst = 0, 0
        for i = 1, 25 do
            Cap.pushRecord("L", loadoutRecord(i, entropy), { key = "k" .. i })
        end
        for _, e in ipairs({}) do end
        local n = 0
        local s = Q.stats()
        eq(s.sizes.L, 25, "25 messages queued")
        -- count chunks by draining
        local casts = 0
        local order = drain(W, 400)
        casts = #order
        eq(Q.size(), 0, "baseline fully landed")
        print(string.format("25-man L baseline (%s data): %.0f failed casts = %.0f chunks, %.1f per player",
            entropy and "high-entropy" or "typical", casts, casts, casts / 25))
        check(casts <= 60, "25-man baseline needs at most 60 failed casts (" .. casts .. ")")
    end
end

print(string.format("lanes spec: %d checks, %d failures", checks, failures))
if failures > 0 then error("lanes spec failed") end
