-- Positions (record P): sampling during boss encounters, unknown (0,0), the world map rule, the compact
-- format, backlog behaviour and the switch. Fake 3.3.5a client with a group. Run with tests/enrich/run.js.

dofile("tests/enrich/load.lua")
local Fake = dofile("tests/enrich/fakeclient.lua")
local E = WowLogsEnrich
local Cap, Q, P, N = E.Capture, E.Queue, E.Positions, E.Encounter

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

local BOSS = "0xF130008063000101"

-- boot(n): n group members, Capture enabled with the L/G modules skipped, P started by hand.
local function boot(n, noStart)
    local W = Fake.install()
    Fake.resetModules()
    Cap.skipModules = true
    local ps, es = {}, {}
    Cap.hooks.onRecord = function(kind, rec)
        if kind == "P" then ps[#ps + 1] = rec elseif kind == "E" then es[#es + 1] = rec end
    end
    W.setGroup(n)
    Cap.enable()
    if not noStart then P.start() end
    return W, ps, es
end

local function pull(W)
    W.inCombat = true
    W.setUnit("boss1", { guid = BOSS, hp = 1000000, max = 1000000, name = "Test Boss" })
    W.fire("PLAYER_REGEN_DISABLED")
    W.fire("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
end

local function endPull(W)
    W.inCombat = false
    W.fire("PLAYER_REGEN_ENABLED")
end

-- Inverts the delta encoding of one record -> rows of absolute cells (-1 = unknown).
local function decode(rec)
    local rows, ref = {}, {}
    for k, row in ipairs(rec.c) do
        local out = {}
        for i = 1, #row do
            local v = row[i]
            if v == P.UNKNOWN then out[i] = -1
            else
                ref[i] = (ref[i] or 0) + v
                out[i] = ref[i]
            end
        end
        rows[k] = out
    end
    return rows
end

------------------------------------------------------------------ inert: no frame, no event, no script
do
    local W = boot(3, true)
    local before = W.calls.CreateFrame
    check(P.start(), "start")
    eq(W.calls.CreateFrame, before, "started but idle: no frame of its own")
    for _, fr in ipairs(W.frames) do check(fr.scripts.OnUpdate == nil, "no OnUpdate between encounters") end
    local ev = W.calls.RegisterEvent
    W.advance(30)
    eq(W.calls.RegisterEvent, ev, "no event registered by Positions")
    check(not P.stats().active, "not sampling")
end

------------------------------------------------------------------ an encounter: samples every 2.5 s, format, identity
do
    local W, ps, es = boot(5)
    pull(W)
    check(P.stats().active, "sampling during the encounter")
    local scripts = 0
    for _, fr in ipairs(W.frames) do if fr.scripts.OnUpdate then scripts = scripts + 1 end end
    check(scripts >= 1, "OnUpdate while active")
    W.advance(10)                       -- 4 samples (immediately, 2.5, 5, 7.5, 10 -> 5)
    local st = P.stats()
    check(st.samples >= 4 and st.samples <= 5, "about one sample per 2.5 s (" .. st.samples .. ")")
    -- move one member between samples
    W.members.raid1.pos = { 0.61, 0.52 }
    W.advance(5)
    W.setUnit("boss1", { hp = 0, dead = true })
    W.advance(5)
    endPull(W)
    check(#es == 1, "the E was produced")
    check(#ps >= 1, "a P message was produced when the encounter ended")
    local r = ps[#ps]
    eq(r.t, "P", "type")
    eq(r.v, 1, "version")
    eq(r.obs, W.playerGuid, "obs")
    eq(r.m, "TestRaidMap", "map file name")
    eq(r.lv, 0, "dungeon level")
    eq(r.ps, es[1].ps, "same pull serial as the E")
    eq(r.startMs, es[1].startMs, "same start as the E")
    eq(r.dl, 1, "delta format flag")
    eq(#r.us, 5, "unit table once: 5 units")
    eq(r.us[1], W.playerGuid, "player first")
    eq(#r.dt, #r.c, "one time offset per row")
    eq(r.dt[1], 0, "first offset is 0")
    for k = 2, #r.dt do check(r.dt[k] > r.dt[k - 1], "offsets increase") end
    check(r.dt[2] >= 2400 and r.dt[2] <= 2600, "rows 2.5 s apart (" .. tostring(r.dt[2]) .. " ms)")
    local rows = decode(r)
    eq(#rows[1], 10, "two numbers per unit")
    eq(rows[1][1], 500, "player x quantised to 1/1000")
    eq(rows[1][3], 510, "raid1 x")
    eq(rows[#rows][3], 610, "moved member's new x")
    eq(rows[#rows][4], 520, "moved member's new y")
    -- a still member costs zeros in delta form
    eq(r.c[#r.c][1], 0, "unmoved player: delta 0")
    check(r.c[1][1] == 500, "first row is the absolute value (delta from 0)")
    check(Q.size("P") >= 1, "queued in lane P")
    eq(Cap.stats().captured.P, #ps, "captured counter")
end

------------------------------------------------------------------ (0,0) is unknown and never sent; all unknown = no row
do
    local W, ps = boot(4)
    W.members.raid2.pos = nil           -- no position: GetPlayerMapPosition gives 0,0
    W.members.raid3.dead = true
    pull(W)
    W.advance(8)
    W.setUnit("boss1", { hp = 0, dead = true })
    W.advance(5)
    endPull(W)
    local r = ps[#ps]
    local rows = decode(r)
    eq(rows[1][5], -1, "member without position: x unknown")
    eq(rows[1][6], -1, "member without position: y unknown")
    eq(r.c[1][5], P.UNKNOWN, "sent as the unknown marker, not as 0")
    eq(r.c[1][7], P.UNKNOWN, "dead member unknown too")
    check(rows[1][1] ~= -1 and rows[1][3] ~= -1, "the others are known")
    check(P.stats().unknownCells > 0, "counted")
    -- nobody known: no row, no message
    local W2, ps2 = boot(3)
    for _, m in pairs(W2.members) do m.pos = nil end
    pull(W2)
    W2.advance(20)
    endPull(W2)
    eq(#ps2, 0, "no message without a single known position")
end

------------------------------------------------------------------ the world map is never touched while open
do
    local W, ps = boot(3)
    W.map.worldMapShown = true
    W.map.file = "Other"                -- selected map is not the player's: we would have to change it
    pull(W)
    W.advance(30)
    eq(W.map.setCalls, 0, "world map open: SetMapToCurrentZone never called")
    eq(W.map.restores or 0, 0, "world map open: SetMapZoom never called")
    eq(W.map.file, "Other", "selection untouched")
    check(P.stats().mapOpenSkips >= 10, "skips counted (" .. P.stats().mapOpenSkips .. ")")
    eq(P.stats().samples, 0, "nothing sampled")
    W.map.worldMapShown = false
    W.advance(5)
    check(P.stats().samples >= 1, "sampling resumes when the map is closed")
end

------------------------------------------------------------------ a map selection that is not the player's: set, read, restore
do
    local W, ps = boot(3)
    W.map.cont, W.map.zone, W.map.level, W.map.file = 2, 7, 0, "SomeOtherZone"
    pull(W)
    W.advance(3)
    check(W.map.setCalls >= 1, "map set to the current zone for the read")
    check((W.map.restores or 0) >= 1, "and put back")
    eq(W.map.cont, 2, "continent restored")
    eq(W.map.zone, 7, "zone restored")
    check(P.stats().samples >= 1, "the read worked")
    W.setUnit("boss1", { hp = 0, dead = true })
    W.advance(5)
    endPull(W)
    eq(ps[#ps].m, "TestRaidMap", "positions carry the map they were read on")
    -- aligned selection: no map call at all
    local W2 = boot(3)
    pull(W2)
    W2.advance(20)
    eq(W2.map.setCalls, 0, "selection already right: map never changed")
    eq(W2.map.restores or 0, 0, "and never restored")
end

------------------------------------------------------------------ no map data for this place
do
    local W = boot(3)
    W.mapTarget.file = "NoSuchMap"      -- even the current zone gives nothing
    W.members.player.pos = nil
    for _, m in pairs(W.members) do m.pos = nil end
    pull(W)
    W.advance(10)
    check(P.stats().noMap >= 3, "counted as no map data")
    eq(P.stats().rows, 0, "no rows")
end

------------------------------------------------------------------ enemies and strangers are never read
do
    local W = boot(4)
    local tokens = {}
    local orig = _G.GetPlayerMapPosition
    _G.GetPlayerMapPosition = function(tok) tokens[tok] = true return orig(tok) end
    W.setUnit("target", { guid = BOSS, hp = 1, max = 1, name = "Test Boss" })
    pull(W)
    W.advance(15)
    for tok in pairs(tokens) do
        check(tok == "player" or tok:match("^raid[0-9]+$") or tok:match("^party[0-9]+$"), "only group units are read: " .. tok)
    end
    check(not tokens.target and not tokens.boss1 and not tokens.focus and not tokens.mouseover, "no enemy token")
    _G.GetPlayerMapPosition = orig
end

------------------------------------------------------------------ roster change mid-encounter starts a new unit table
do
    local W, ps = boot(4)
    pull(W)
    W.advance(10)
    W.setGroup(5)
    W.advance(10)
    W.setUnit("boss1", { hp = 0, dead = true })
    W.advance(5)
    endPull(W)
    check(#ps >= 2, "message per roster")
    eq(#ps[1].us, 4, "first unit table")
    eq(#ps[#ps].us, 5, "second unit table")
end

------------------------------------------------------------------ rows per message and size limits
do
    local W, ps = boot(25)
    -- everyone moves every sample (worst case): messages stay within 2 chunks, split when they would not
    local t = 0
    local ticker = W.advance
    pull(W)
    for step = 1, 130 do          -- 325 s
        for i = 0, 24 do
            local m = W.members[i == 0 and "player" or ("raid" .. i)]
            m.pos = { 0.1 + ((step * (3 + i % 5) + i * 17) % 800) / 1000, 0.1 + ((step * (2 + i % 7) + i * 31) % 800) / 1000 }
        end
        W.advance(2.5)
    end
    endPull(W)
    check(#ps >= 5, "several messages over 5 minutes (" .. #ps .. ")")
    local chunks = 0
    local lane = Q.stats().sizes.P
    check(lane >= 1 and lane <= 4, "lane P holds at most 4 (" .. lane .. "): the oldest messages were dropped or expired")
    check(Q.stats().droppedByKind.P >= #ps - lane, "drops counted for P only (" .. tostring(Q.stats().droppedByKind.P) .. ")")
    check(P.stats().dropped >= 1, "status shows dropped")
    while Q.peek() do
        local _, e = Q.peek()
        check(#e.chunks <= P.MAX_CHUNKS, "message within " .. P.MAX_CHUNKS .. " chunks (" .. #e.chunks .. ")")
        chunks = chunks + #e.chunks
        Q.ack()
        while Q.peek() and select(2, Q.peek()) == e do Q.ack() chunks = chunks + 1 end
    end
    for _, r in ipairs(ps) do check(#r.c <= P.MAX_ROWS, "rows per message") end
end

------------------------------------------------------------------ the switch: off stops sampling, on resumes, default on
do
    local W = boot(3)
    check(E.positionsEnabled(), "default: on")
    pull(W)
    W.advance(6)
    local before = P.stats().samples
    E.SetPositions(false)
    check(not E.positionsEnabled(), "off")
    eq(_G.WowLogsAddonDB.meta.enrich.positions, false, "persisted")
    W.advance(20)
    eq(P.stats().samples, before, "no samples while off")
    E.SetPositions(true)
    W.advance(6)
    check(P.stats().samples > before, "samples again after on")
    -- off before the pull: nothing even starts
    local W2 = boot(3)
    E.SetPositions(false)
    pull(W2)
    check(not P.stats().active, "off: encounter does not start sampling")
    W2.advance(20)
    eq(P.stats().samples, 0, "off: no sample")
end

------------------------------------------------------------------ commands
do
    local W = boot(3)
    local said = {}
    E.hooks.say = function(t) said[#said + 1] = t end
    E.HandleCommand("positions off")
    check(not E.positionsEnabled(), "/wla enrich positions off")
    E.HandleCommand("positions on")
    check(E.positionsEnabled(), "/wla enrich positions on")
    E.HandleCommand("positions")
    check(said[#said]:find("Positions: on", 1, true) ~= nil, "bare command prints the state")
end

------------------------------------------------------------------ stop / disable remove the timer; errors never escape
do
    local W = boot(3)
    pull(W)
    W.advance(3)
    P.stop()
    local n = P.stats().samples
    W.advance(20)
    eq(P.stats().samples, n, "no sampling after stop")
    local W2 = boot(3)
    local orig = _G.GetPlayerMapPosition
    _G.GetPlayerMapPosition = function() error("boom") end
    pull(W2)
    W2.advance(10)
    check(P.stats().errors > 0, "errors counted, not raised")
    _G.GetPlayerMapPosition = orig
    -- Capture.disable stops the module
    local W3 = boot(3)
    pull(W3)
    W3.advance(3)
    Cap.skipModules = false
    Cap.disable()
    check(not P.isRunning(), "Capture.disable stops Positions")
end

------------------------------------------------------------------ numbers for the report (real module, 25 and 10 players)
do
    for _, n in ipairs({ 10, 25 }) do
        for _, hectic in ipairs({ false, true }) do
            local W, ps = boot(n)
            local bytes, chunks, msgs = 0, 0, 0
            local origBuild = E.Codec.build
            E.Codec.build = function(sid, mid, rec, caps)
                local ch, err = origBuild(sid, mid, rec, caps)
                if ch and rec.t == "P" then
                    msgs = msgs + 1
                    chunks = chunks + #ch
                    for _, c in ipairs(ch) do bytes = bytes + #c end
                end
                return ch, err
            end
            pull(W)
            local x, y = {}, {}
            for i = 0, n - 1 do x[i], y[i] = 300 + (i * 37) % 400, 300 + (i * 53) % 400 end
            local seed = 99 + n
            local function rnd(k) seed = (seed * 1103515245 + 12345) % 2147483648 return math.floor(seed / 65536) % k end
            local minutes = 5
            for step = 1, minutes * 24 do
                for i = 0, n - 1 do
                    local r = rnd(100)
                    local idle = hectic and 30 or 70
                    local small = hectic and 30 or 20
                    local dx, dy = 0, 0
                    if r >= idle and r < idle + small then dx, dy = rnd(7) - 3, rnd(7) - 3
                    elseif r >= idle + small then dx, dy = rnd(25) - 12, rnd(25) - 12 end
                    x[i] = math.max(0, math.min(1000, x[i] + dx))
                    y[i] = math.max(0, math.min(1000, y[i] + dy))
                    W.members[i == 0 and "player" or ("raid" .. i)].pos = { x[i] / 1000, y[i] / 1000 }
                end
                W.advance(2.5)
            end
            endPull(W)
            E.Codec.build = origBuild
            print(string.format("P real module: %2d players, %-6s: %5.0f bytes/min, %.1f chunks/min = failed casts/min, %.1f messages/min",
                n, hectic and "hectic" or "calm", bytes / minutes, chunks / minutes, msgs / minutes))
        end
    end
end

print(string.format("positions spec: %d checks, %d failures", checks, failures))
if failures > 0 then error("positions spec failed") end
