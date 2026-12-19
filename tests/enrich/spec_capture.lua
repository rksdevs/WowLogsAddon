-- Offline tests of src/Enrich capture (Queue, Context, Encounter, Capture) on fengari against a fake
-- 3.3.5a client (tests/enrich/fakeclient.lua). Run with tests/enrich/run.js.

dofile("tests/enrich/load.lua")
local Fake = dofile("tests/enrich/fakeclient.lua")
local E = WowLogsEnrich
local Cap, Q, N = E.Capture, E.Queue, E.Encounter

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

local G1 = "0xF130008063000101"
local G2 = "0xF130008064000102"

-- boot() -> W, recs: fresh fake client, fresh module state, record log through Capture.hooks.onRecord.
local function boot()
    local W = Fake.install()
    Fake.resetModules()
    Cap.skipModules = true   -- this spec counts frames and events of the C/H/E path alone
    local recs = {}
    Cap.hooks.onRecord = function(kind, rec) recs[#recs + 1] = { kind = kind, rec = rec } end
    return W, recs
end

local function kinds(recs, k)
    local out = {}
    for _, r in ipairs(recs) do
        if r.kind == k then out[#out + 1] = r.rec end
    end
    return out
end

local function startPull(W, hp)
    W.inCombat = true
    W.setUnit("boss1", { guid = G1, hp = hp or 1000000, max = 1000000, name = "Test Boss" })
    W.fire("PLAYER_REGEN_DISABLED")
    W.fire("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
end

------------------------------------------------------------------ inert while disabled
do
    local W = boot()
    check(not Cap.isEnabled(), "disabled by default")
    Cap.dispatch("PLAYER_REGEN_DISABLED")
    Cap.dispatch("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
    Cap.stats()
    check(not Cap.disable(), "disable while disabled is a no-op")
    eq(W.calls.CreateFrame, 0, "disabled: no frame")
    eq(W.calls.RegisterEvent, 0, "disabled: no RegisterEvent")
    eq(W.calls.SetScript, 0, "disabled: no SetScript")
    eq(W.calls.UnregisterEvent, 0, "disabled: no UnregisterEvent")
    eq(#W.frames, 0, "disabled: frames list empty")
    eq(Q.size(), 0, "disabled: queue empty")
end

------------------------------------------------------------------ enable: frame, events, C
do
    local W, recs = boot()
    check(Cap.enable(), "enable")
    check(not Cap.enable(), "second enable is a no-op")
    eq(W.calls.CreateFrame, 1, "one frame")
    local nh = 0
    for _ in pairs(Cap.handlers) do nh = nh + 1 end
    eq(W.calls.RegisterEvent, nh, "every handler event registered once")
    eq(W.calls.SetScript, 1, "only OnEvent is scripted while idle")
    check(W.frames[1].scripts.OnUpdate == nil, "no OnUpdate while idle")
    local cs = kinds(recs, "C")
    eq(#cs, 1, "C on enable inside an instance")
    local c = cs[1]
    eq(c.v, 1, "C v")
    eq(c.t, "C", "C t")
    eq(c.wallMs, 1765700000000, "C wallMs from WallClock")
    eq(c.obs, "0x0600000000000A01", "C obs")
    eq(c.inst, "Test Raid", "C inst")
    eq(c.itype, "raid", "C itype")
    eq(c.zone, "Test Zone", "C zone")
    eq(c.diffIdx, 2, "C raw diffIdx")
    eq(c.diffName, "25 Player", "C raw diffName")
    eq(c.maxPl, 25, "C maxPl")
    eq(c.plDiff, 2, "C plDiff from GetRaidDifficulty")
    eq(c.dyn, false, "C dyn is a boolean")
    eq(c.mapId, nil, "C has no mapId (3.3.5a)")
    eq(c.areaId, nil, "C has no areaId (3.3.5a)")

    -- dedupe: same fields within 120 s do not emit again, after 120 s they do, a change always does
    W.fire("ZONE_CHANGED_NEW_AREA")
    W.fire("PLAYER_ENTERING_WORLD")
    eq(#kinds(recs, "C"), 1, "C deduped within 120 s")
    W.advance(121)
    W.fire("ZONE_CHANGED_NEW_AREA")
    eq(#kinds(recs, "C"), 2, "C re-emitted after the window")
    W.instance.diffIdx = 3
    W.fire("PLAYER_DIFFICULTY_CHANGED")
    eq(#kinds(recs, "C"), 3, "C on difficulty change")
    W.instance.type = "none"
    W.fire("ZONE_CHANGED_NEW_AREA")
    eq(#kinds(recs, "C"), 3, "no C outside raid/party")
    W.instance.type = "party"
    W.fire("ZONE_CHANGED_NEW_AREA")
    local last = kinds(recs, "C")[4]
    check(last ~= nil and last.itype == "party" and last.plDiff == 1, "party C uses GetDungeonDifficulty")
    eq(Q.size("C"), 4, "four C queued (the lane cap)")
end

------------------------------------------------------------------ not in an instance: no C, no engagement
do
    local W, recs = boot()
    W.instance.type = "none"
    Cap.enable()
    eq(#recs, 0, "no C in the open world")
    startPull(W)
    check(not N.isActive(), "no engagement outside raid/party")
    eq(#recs, 0, "no H outside raid/party")
end

------------------------------------------------------------------ engage -> H sampler -> kill -> E
do
    local W, recs = boot()
    Cap.enable()
    W.inCombat = true
    W.setUnit("boss1", { guid = G1, hp = 1000000, max = 1000000, name = "Test Boss" })
    W.fire("PLAYER_REGEN_DISABLED")
    check(not N.isActive(), "boss token without ENGAGE_UNIT does not start an attempt")
    W.fire("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
    check(N.isActive(), "ENGAGE_UNIT + boss1 + combat starts an attempt")
    eq(#kinds(recs, "C"), 2, "C forced at encounter start despite dedupe")
    local hs = kinds(recs, "H")
    eq(#hs, 1, "immediate H on engage")
    eq(#hs[1].u, 1, "H has one unit")
    eq(hs[1].u[1].g, G1, "H guid")
    eq(hs[1].u[1].hp, 1000000, "H raw hp")
    eq(hs[1].u[1].max, 1000000, "H raw max")
    check(W.frames[1].scripts.OnUpdate ~= nil, "OnUpdate installed while engaged")
    W.advance(4)
    eq(#kinds(recs, "H"), 1, "no sample before 5 s")
    for i = 1, 3 do
        W.setUnit("boss1", { hp = 1000000 - i * 200000 })
        W.advance(5)
    end
    hs = kinds(recs, "H")
    eq(#hs, 4, "engage sample + 3 ticks")
    eq(hs[4].u[1].hp, 400000, "latest H carries the latest hp")
    eq(Q.size("H"), 1, "H lane holds exactly one entry (latest wins)")
    eq(Q.stats().replaced, 3, "three H replaced")
    eq(Cap.stats().errors, 0, "no handler errors")

    -- kill: boss dies, the next tick sees ALL_DEAD and ends the attempt
    W.setUnit("boss1", { hp = 0, dead = true })
    W.advance(5)
    check(not N.isActive(), "ALL_DEAD ends the attempt")
    check(W.frames[1].scripts.OnUpdate == nil, "OnUpdate removed after the attempt")
    local es = kinds(recs, "E")
    eq(#es, 1, "exactly one E")
    local e = es[1]
    eq(e.v, 1, "E v")
    eq(e.g, G1, "E g")
    eq(e.npc, 32867, "E npc parsed from the GUID")
    eq(e.name, "Test Boss", "E name")
    eq(e.hpPm, 0, "E hpPm at a kill")
    eq(e.hm, false, "E hm default false")
    eq(e.ps, 1, "E pull serial")
    eq(e.startMs, 1765700000000, "E startMs is the engage wall time")
    check(e.wallMs > e.startMs, "E wallMs after startMs")
    eq(#e.sig, 2, "E signals")
    eq(e.sig[1].n, "ENGAGE_UNIT", "first signal ENGAGE_UNIT")
    eq(e.sig[1].g, G1, "ENGAGE_UNIT guid")
    eq(e.sig[2].n, "ALL_DEAD", "second signal ALL_DEAD")
    check(e.sig[1].ms <= e.sig[2].ms, "signals sorted by time")
    W.inCombat = false
    W.fire("PLAYER_REGEN_ENABLED")
    eq(#kinds(recs, "E"), 1, "REGEN_ENABLED after the end emits no second E")
    eq(Q.size("E"), 1, "one E queued")

    -- second pull gets the next serial
    W.units.boss1 = nil
    startPull(W)
    W.setUnit("boss1", { guid = "0xF130008063000201", hp = 5, max = 10, dead = false })
    W.advance(0)
    check(N.isActive(), "second pull active")
    W.inCombat = false
    W.fire("PLAYER_REGEN_ENABLED")
    local es2 = kinds(recs, "E")
    eq(#es2, 2, "second E")
    eq(es2[2].ps, 2, "pull serial counts up")
end

------------------------------------------------------------------ kill seen at REGEN_ENABLED: ALL_DEAD then OUT_OF_COMBAT
do
    local W, recs = boot()
    Cap.enable()
    startPull(W)
    W.advance(2)
    W.setUnit("boss1", { hp = 0, dead = true })
    W.inCombat = false
    W.fire("PLAYER_REGEN_ENABLED")
    local e = kinds(recs, "E")[1]
    check(e ~= nil, "E on out-of-combat kill")
    eq(#e.sig, 3, "ENGAGE_UNIT, ALL_DEAD, OUT_OF_COMBAT")
    eq(e.sig[2].n, "ALL_DEAD", "ALL_DEAD before OUT_OF_COMBAT (stable on equal time)")
    eq(e.sig[3].n, "OUT_OF_COMBAT", "OUT_OF_COMBAT last")
end

------------------------------------------------------------------ wipe: hpPm is the last sample when the unit vanished
do
    local W, recs = boot()
    Cap.enable()
    startPull(W)
    W.setUnit("boss1", { hp = 31000 })
    W.advance(5)
    W.units.boss1 = nil -- boss reset and despawned
    W.inCombat = false
    W.fire("PLAYER_REGEN_ENABLED")
    local e = kinds(recs, "E")[1]
    eq(e.hpPm, 31, "wipe hpPm = permille of the last sample")
    eq(e.sig[#e.sig].n, "OUT_OF_COMBAT", "wipe ends with OUT_OF_COMBAT")
    check(not N.isActive(), "attempt over")
end

------------------------------------------------------------------ dead player: the attempt waits for the boss
do
    local W, recs = boot()
    Cap.enable()
    startPull(W)
    W.playerDead = true
    W.inCombat = false
    W.fire("PLAYER_REGEN_ENABLED")
    check(N.isActive(), "dead player, boss still fighting: attempt continues")
    eq(#kinds(recs, "E"), 0, "no E yet")
    W.advance(5)
    check(N.isActive(), "still waiting while the boss fights")
    W.setUnit("boss1", { combat = false })
    W.advance(5)
    check(not N.isActive(), "boss reset ends the attempt")
    local e = kinds(recs, "E")[1]
    eq(e.sig[#e.sig].n, "OUT_OF_COMBAT", "ended with OUT_OF_COMBAT")
end

------------------------------------------------------------------ missed REGEN_ENABLED does not leave the sampler running
do
    local W, recs = boot()
    Cap.enable()
    startPull(W)
    W.inCombat = false
    W.advance(5)
    check(not N.isActive(), "tick notices the player left combat")
    eq(#kinds(recs, "E"), 1, "E emitted")
end

------------------------------------------------------------------ yells, friendly, dead units, duplicates, caps
do
    local W, recs = boot()
    Cap.enable()
    N.DEFEAT_YELLS["Synthetic defeat yell"] = 32867
    W.fire("CHAT_MSG_MONSTER_YELL", "Synthetic defeat yell")
    eq(#kinds(recs, "E"), 0, "yell outside an attempt is ignored")
    startPull(W)
    W.setUnit("boss2", { guid = G2, hp = 800, max = 1000, name = "Second Boss" })
    W.setUnit("boss3", { guid = "0xF130008065000103", hp = 0, max = 0 })
    W.setUnit("boss4", { guid = "0xF130008066000104", hp = 0, max = 500, dead = true })
    W.setUnit("target", { guid = G1, hp = 1, max = 1, class = "worldboss" })
    W.fire("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
    W.fire("CHAT_MSG_MONSTER_YELL", "Some unrelated yell")
    W.fire("CHAT_MSG_MONSTER_YELL", "Synthetic defeat yell")
    W.fire("CHAT_MSG_MONSTER_YELL", "Synthetic defeat yell")
    W.setUnit("boss2", { friendly = true })
    W.advance(5)
    W.advance(5)
    local hs = kinds(recs, "H")
    local u = hs[#hs].u
    eq(#u, 2, "H skips dead units and max <= 0, and does not repeat a GUID seen as target")
    eq(u[1].g, G1, "H unit 1")
    eq(u[2].g, G2, "H unit 2")
    W.inCombat = false
    W.fire("PLAYER_REGEN_ENABLED")
    local e = kinds(recs, "E")[1]
    local names = {}
    for _, s in ipairs(e.sig) do names[#names + 1] = s.n end
    local joined = table.concat(names, ",")
    check(string.find(joined, "DEFEAT_YELL", 1, true) ~= nil, "DEFEAT_YELL recorded: " .. joined)
    local yells, friendly = 0, 0
    for _, s in ipairs(e.sig) do
        if s.n == "DEFEAT_YELL" then
            yells = yells + 1
            eq(s.npc, 32867, "yell npc from the table")
        end
        if s.n == "TURNED_FRIENDLY" then friendly = friendly + 1 end
    end
    eq(yells, 1, "same yell recorded once per attempt")
    eq(friendly, 1, "TURNED_FRIENDLY once")
    for _, s in ipairs(e.sig) do
        check(N.TERMINAL[s.n] or s.n == "ENGAGE_UNIT" or s.n == "DEFEAT_YELL" or s.n == "TURNED_FRIENDLY", "only allow-listed signal " .. s.n)
    end
end

------------------------------------------------------------------ signal cap (16) and name truncation
do
    local W, recs = boot()
    Cap.enable()
    W.inCombat = true
    W.setUnit("boss1", { guid = G1, hp = 1000000, max = 1000000, name = string.rep("N", 100) })
    W.fire("PLAYER_REGEN_DISABLED")
    W.fire("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
    for i = 1, 20 do N.addSignal("ENGAGE_UNIT", 1765700000000 + i, "g" .. i, i) end
    W.setUnit("boss1", { hp = 0, dead = true })
    W.advance(5)
    local e = kinds(recs, "E")[1]
    eq(#e.sig, 16, "at most 16 signals")
    eq(e.sig[16].n, "ALL_DEAD", "a terminal signal displaces an older non-terminal one")
    local js = E.Json.encode(e, E.Codec.CAPS)
    local nm = string.match(js, '"name":"(N*)"')
    check(nm ~= nil and #nm <= 64, "primary name cut to 64 bytes in the JSON")
end

------------------------------------------------------------------ fallback: worldboss target without boss1..4
do
    local W, recs = boot()
    Cap.enable()
    W.inCombat = true
    W.setUnit("target", { guid = G1, hp = 500, max = 1000, class = "elite" })
    W.fire("PLAYER_TARGET_CHANGED")
    check(not N.isActive(), "an elite target is not a boss")
    W.setUnit("target", { class = "worldboss" })
    W.fire("PLAYER_TARGET_CHANGED")
    check(N.isActive(), "worldboss target in combat starts an attempt (fallback)")
    local hs = kinds(recs, "H")
    eq(hs[1].u[1].g, G1, "fallback H unit")
    W.inCombat = false
    W.fire("PLAYER_REGEN_ENABLED")
    local e = kinds(recs, "E")[1]
    eq(#e.sig, 1, "fallback attempt has no ENGAGE_UNIT signal")
    eq(e.sig[1].n, "OUT_OF_COMBAT", "fallback attempt signal")
    -- the same boss is not restarted right after the end by a target change
    W.inCombat = true
    W.fire("PLAYER_TARGET_CHANGED")
    check(not N.isActive(), "re-pull guard for the same fallback boss")
end

------------------------------------------------------------------ DBM
do
    local W, recs = boot()
    Cap.enable()
    eq(Cap.stats().errors, 0, "DBM absent: no error")

    local W2, recs2 = boot()
    local cbs = {}
    _G.DBM = { RegisterCallback = function(_, ev, fn) cbs[ev] = fn end }
    Cap.enable()
    check(cbs.kill ~= nil and cbs.wipe ~= nil, "DBM kill and wipe callbacks registered")
    startPull(W2)
    cbs.kill("kill", {})
    check(not N.isActive(), "DBM kill ends the attempt")
    local e = kinds(recs2, "E")[1]
    eq(e.sig[#e.sig].n, "DBM_KILL", "DBM_KILL signal")
    startPull(W2)
    W2.advance(10)
    cbs.wipe("wipe", {})
    eq(kinds(recs2, "E")[2].sig[#kinds(recs2, "E")[2].sig].n, "DBM_WIPE", "DBM_WIPE signal")
    Cap.disable()
    local before = #recs2
    N.hooks.onEnd = nil
    cbs.kill("kill", {})
    eq(#recs2, before, "DBM callback inert after disable")
    _G.DBM = nil
end

------------------------------------------------------------------ pcall boundary
do
    local W, recs = boot()
    Cap.enable()
    local real = GetInstanceInfo
    local boom = true
    _G.GetInstanceInfo = function(...)
        if boom then error("injected") end
        return real(...)
    end
    W.fire("ZONE_CHANGED_NEW_AREA")
    eq(Cap.stats().errors, 1, "injected error counted")
    check(Cap.stats().lastError ~= nil and string.find(Cap.stats().lastError, "injected", 1, true) ~= nil, "lastError recorded")
    boom = false
    W.instance.diffIdx = 4
    W.fire("PLAYER_DIFFICULTY_CHANGED")
    check(#kinds(recs, "C") >= 2, "other handlers keep working after an error")
    eq(Cap.stats().errors, 1, "no further errors")
    Cap.hooks.onRecord = function() error("observer boom") end
    W.instance.diffIdx = 1
    W.fire("PLAYER_DIFFICULTY_CHANGED")
    check(Q.size("C") >= 2, "a failing observer does not drop the record")
    _G.GetInstanceInfo = real
end

------------------------------------------------------------------ disable and re-enable
do
    local W, recs = boot()
    Cap.enable()
    startPull(W)
    check(N.isActive(), "active before disable")
    Cap.disable()
    check(not N.isActive(), "disable abandons the attempt")
    eq(Q.size(), 0, "disable drops the queue")
    local any = false
    for _ in pairs(W.frames[1].events) do any = true end
    check(not any, "disable unregisters every event")
    check(W.frames[1].scripts.OnUpdate == nil, "disable clears OnUpdate")
    local n = #recs
    W.fire("PLAYER_REGEN_ENABLED")
    W.fire("ZONE_CHANGED_NEW_AREA")
    Cap.dispatch("ZONE_CHANGED_NEW_AREA")
    eq(#recs, n, "nothing captured while disabled")
    W.inCombat = false
    check(Cap.enable(), "re-enable")
    eq(W.calls.CreateFrame, 1, "the frame is reused")
    check(#kinds(recs, "C") >= 3, "C again after re-enable")
end

------------------------------------------------------------------ zoning abandons an attempt silently
do
    local W, recs = boot()
    Cap.enable()
    startPull(W)
    W.fire("PLAYER_ENTERING_WORLD")
    check(not N.isActive(), "PEW abandons the attempt")
    eq(#kinds(recs, "E"), 0, "no E for an abandoned attempt")
    check(W.frames[1].scripts.OnUpdate == nil, "ticker stopped")
end

------------------------------------------------------------------ everything queued is valid wire format
do
    local W, recs = boot()
    Cap.enable()
    startPull(W)
    W.advance(10)
    W.setUnit("boss1", { hp = 0, dead = true })
    W.advance(5)
    local st = Cap.stats()
    eq(st.encodeDrops, 0, "no encode drops")
    eq(st.captured.C, #kinds(recs, "C"), "captured C count")
    eq(st.captured.H, #kinds(recs, "H"), "captured H count")
    eq(st.captured.E, #kinds(recs, "E"), "captured E count")
    local sid, mids, n = nil, {}, 0
    while true do
        local chunk, entry = Q.peek()
        if not chunk then break end
        n = n + 1
        check(#chunk <= 950, "chunk <= 950 bytes")
        local s, mid, seq, total, crc = string.match(chunk, "^%[%[WLOG_E1_([0-9A-Za-z%-]+)_([0-9a-z]+)_(%d)/(%d)_(%x%x%x%x%x%x%x%x)%]%]")
        check(s ~= nil, "chunk header parses: " .. string.sub(chunk, 1, 40))
        if s then
            sid = sid or s
            eq(s, sid, "one session id for the whole run")
            check(#s <= 24 and #mid <= 8, "id lengths")
            eq(tonumber(seq), entry.idx, "seq matches the entry position")
            eq(tonumber(total), #entry.chunks, "total matches")
            if tonumber(seq) == 1 then
                check(not mids[mid], "message ids are unique")
                mids[mid] = true
            end
        end
        Q.ack()
    end
    check(n >= 3, "drained C, H and E chunks")
    eq(sid, "00000A01" .. "t792u8", "sid = last 8 GUID chars + base36(time())")
end

------------------------------------------------------------------ npcFromGuid
eq(N.npcFromGuid("0xF130008063000101"), 32867, "npc from 3.3.5a GUID")
eq(N.npcFromGuid("0xf150008063000101"), 32867, "npc from vehicle GUID, lowercase")
eq(N.npcFromGuid("Creature-0-1-2-3-34567-0000ABCDEF"), 34567, "npc from dashed GUID")
eq(N.npcFromGuid("0x0600000000000A01"), nil, "player GUID has no npc")
eq(N.npcFromGuid(nil), nil, "nil GUID")

------------------------------------------------------------------ Queue: ordering, caps, TTL, sticky messages, lanes
do
    Q.reset()
    local function msg(tag, n)
        local c = {}
        for i = 1, n or 1 do c[i] = tag .. i end
        return c
    end
    check(not Q.push("X", msg("x")), "unknown lane rejected")
    check(not Q.push("E", {}), "empty chunk list rejected")
    eq(Q.peek(), nil, "empty queue peeks nil")
    Q.push("H", msg("h"), 0)
    Q.push("C", msg("c"), 0)
    Q.push("E", msg("e"), 0)
    eq(Q.peek(), "e1", "E first")
    Q.ack()
    eq(Q.peek(), "c1", "then C")
    Q.ack()
    eq(Q.peek(), "h1", "then H")
    Q.ack()
    eq(Q.peek(), nil, "drained")
    eq(Q.stats().landed, 3, "landed counter")
    eq(Q.stats().messagesLanded, 3, "messages landed")

    -- H latest-wins
    Q.reset()
    Q.push("H", msg("a"), 0)
    Q.push("H", msg("b"), 1)
    eq(Q.size("H"), 1, "H one slot")
    eq(Q.peek(), "b1", "H newest kept")
    eq(Q.stats().replaced, 1, "replaced counter")

    -- caps: C 4, E 8, oldest dropped
    Q.reset()
    for i = 1, 6 do Q.push("C", msg("c" .. i .. "_"), 0) end
    eq(Q.size("C"), 4, "C capped at 4")
    eq(Q.peek(), "c3_1", "oldest C dropped")
    for i = 1, 10 do Q.push("E", msg("e" .. i .. "_"), 0) end
    eq(Q.size("E"), 8, "E capped at 8")
    eq(Q.stats().droppedOverflow, 2 + 2, "overflow counter")

    -- TTL: H 60 s, C 10 min, E 30 min
    Q.reset()
    Q.push("H", msg("h"), 0)
    Q.push("C", msg("c"), 0)
    Q.push("E", msg("e"), 0)
    eq(Q.evict(60), 0, "nothing at exactly the H ttl")
    eq(Q.evict(61), 1, "H expired after 60 s")
    eq(Q.evict(600), 0, "C alive at 600 s")
    eq(Q.evict(601), 1, "C expired after 10 min")
    eq(Q.evict(1800), 0, "E alive at 30 min")
    eq(Q.evict(1801), 1, "E expired after 30 min")
    eq(Q.stats().droppedTtl, 3, "ttl counter")
    eq(Q.size(), 0, "all evicted")

    -- a started message is finished before a higher lane is started
    Q.reset()
    Q.push("C", msg("c", 2), 0)
    Q.ack()
    Q.push("E", msg("e"), 1)
    eq(Q.peek(), "c2", "in-progress C message continues before a new E")
    Q.ack()
    eq(Q.peek(), "e1", "then the E")
    -- an in-progress message that is evicted releases the stickiness
    Q.reset()
    Q.push("C", msg("c", 2), 0)
    Q.ack()
    Q.evict(601)
    Q.push("H", msg("h"), 602)
    eq(Q.peek(), "h1", "evicted in-progress message no longer blocks")

    -- extra lanes rank below the built-in ones
    Q.reset()
    check(Q.defineLane("X", { cap = 2, ttl = 100 }), "define lane X")
    check(not Q.defineLane("X", {}), "lane defined once")
    Q.push("X", msg("l"), 0)
    Q.push("H", msg("h"), 0)
    eq(Q.peek(), "h1", "X ranks below P")
    Q.ack()
    eq(Q.peek(), "l1", "X drains last")
    Q.LANES.X = nil
    Q.ORDER[#Q.ORDER] = nil
    Q.reset()

    Q.push("E", msg("e"), 0)
    Q.noteReapply()
    Q.clear()
    eq(Q.size(), 0, "clear drops messages")
    eq(Q.stats().reapplied, 1, "clear keeps counters")
end

print(string.format("capture spec: %d checks, %d failures", checks, failures))
if failures > 0 then error("capture spec failed") end
