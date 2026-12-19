-- Builds the Lua-encoded WLOG fixtures from FIXED inputs (synthetic values from the Go testdata
-- README only: no real names or GUIDs). Called by gen_fixtures.js, which supplies emit(name, json, chunks).
dofile("tests/enrich/load.lua")
local E = WowLogsEnrich

local SID = "luasess1"
local WALL = 1765700000000
local OBS = "0x0600000000000A01"

local function guid(npc, serial)
    return string.format("Creature-0-1-2-3-%d-%010X", npc, serial)
end

local fixtures = {}

local function add(name, mid, record)
    local chunks, err = E.Codec.build(SID, mid, record)
    assert(chunks, name .. ": " .. tostring(err))
    fixtures[#fixtures + 1] = { name = name, json = E.Json.encode(record, E.Codec.CAPS), chunks = chunks }
    return chunks
end

-- C: what the 3.3.5a client can provide (GetInstanceInfo has no mapId/areaId, so they are absent).
add("lua_c_basic", "c1", {
    v = 1, t = "C", wallMs = WALL, obs = OBS,
    inst = "Test Raid", itype = "raid", zone = "Test Zone",
    diffIdx = 2, diffName = "25 Player", maxPl = 25, plDiff = 2, dyn = false,
})

-- C with non-ASCII text: the encoder must \u-escape it and the decoder must restore it.
add("lua_c_unicode", "c2", {
    v = 1, t = "C", wallMs = WALL, obs = OBS,
    inst = "T\195\169st Ra\195\175d", itype = "raid", zone = "Z\195\182ne \226\130\172",
    diffIdx = 1, diffName = "10 Player (Heroic)", maxPl = 10, plDiff = 1, dyn = true,
})

add("lua_h_two_units", "h1", {
    v = 1, t = "H", wallMs = WALL, obs = OBS,
    u = {
        { g = "0xF1500081590001F4", hp = 123, max = 456 },
        { g = "Creature-0-1-2-3-34567-0000ABCDEF", hp = 900, max = 800 },
    },
})

local units = {}
for i = 1, 8 do
    units[i] = { g = guid(33000 + i, 0xA000 + i), hp = i * 1000, max = 10000 + i * 100000 }
end
add("lua_h_eight_units", "h2", { v = 1, t = "H", wallMs = WALL + 5000, obs = OBS, u = units })

add("lua_e_kill_signals", "e1", {
    v = 1, t = "E", wallMs = WALL + 90000, obs = OBS, startMs = WALL,
    g = "0xF130008063000101", npc = 1, name = "Test Boss", hpPm = 31, hm = true, ps = 12,
    sig = {
        { n = "DEFEAT_YELL", ms = WALL + 88000, g = "0xF130008063000101", npc = 32867 },
        { n = "BOGUS", ms = 5 },
    },
})

-- E with 16 signals (the decoder cap) and an over-long name (cut to 64 bytes by the encoder): the
-- varied GUIDs keep the deflate output large enough to need at least two chunks.
local names = { "ENGAGE_UNIT", "DEFEAT_YELL", "TURNED_FRIENDLY", "LOOT_CACHE", "ALL_DEAD", "OUT_OF_COMBAT", "DBM_KILL", "DBM_WIPE" }
local sigs = {}
for i = 1, 16 do
    local npc = 30000 + i * 137
    sigs[i] = { n = names[(i - 1) % 8 + 1], ms = WALL + i * 4321, g = guid(npc, 0x1F2E3D + i * 7919), npc = npc }
end
local chunks = add("lua_e_multichunk", "e2", {
    v = 1, t = "E", wallMs = WALL + 120000, obs = OBS, startMs = WALL + 3000,
    g = guid(33113, 0xBEEF01), npc = 33113,
    name = "Test Boss With An Intentionally Very Long Name That Exceeds The Sixty Four Byte Cap",
    hpPm = 0, hm = false, ps = 3, sig = sigs,
})
assert(#chunks >= 2, "lua_e_multichunk must need at least 2 chunks, got " .. #chunks)

-- Capture-produced fixtures: the records and chunks come out of Capture itself (fake 3.3.5a client,
-- synthetic values), proving the whole capture -> Codec path against the Go decoder.
do
    local Fake = dofile("tests/enrich/fakeclient.lua")
    local W = Fake.install()
    Fake.resetModules()
    local log = {}
    local origBuild = E.Codec.build
    E.Codec.build = function(sid, mid, rec, caps)
        local ch, err = origBuild(sid, mid, rec, caps)
        assert(ch, "capture record failed to encode: " .. tostring(err))
        log[#log + 1] = { rec = rec, chunks = ch }
        return ch
    end
    E.Encounter.DEFEAT_YELLS["Synthetic defeat yell"] = 32867
    E.Capture.skipModules = true   -- C, H and E only: the L/G/P modules have their own scenarios below
    E.Capture.enable()
    W.inCombat = true
    W.setUnit("boss1", { guid = "0xF130008063000101", hp = 4000000, max = 4000000, name = "Test Boss" })
    W.setUnit("boss2", { guid = "0xF130008064000102", hp = 900000, max = 1000000, name = "Second Boss" })
    W.fire("PLAYER_REGEN_DISABLED")
    W.fire("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
    W.setUnit("boss1", { hp = 2500000 })
    W.advance(5)
    W.fire("CHAT_MSG_MONSTER_YELL", "Synthetic defeat yell")
    W.setUnit("boss1", { hp = 124000 })
    W.setUnit("boss2", { hp = 310000 })
    W.advance(5)
    W.inCombat = false
    W.fire("PLAYER_REGEN_ENABLED")
    E.Codec.build = origBuild
    local firstC, lastH, theE
    for _, item in ipairs(log) do
        local t = item.rec.t
        if t == "C" and not firstC then firstC = item end
        if t == "H" then lastH = item end
        if t == "E" then theE = item end
    end
    assert(firstC and lastH and theE, "capture scenario produced no C, H or E")
    assert(#lastH.rec.u == 2 and theE.rec.hpPm == 31 and #theE.rec.sig == 4, "capture scenario drifted")
    for _, p in ipairs({ { "lua_cap_c", firstC }, { "lua_cap_h", lastH }, { "lua_cap_e", theE } }) do
        fixtures[#fixtures + 1] = { name = p[1], json = E.Json.encode(p[2].rec, E.Codec.CAPS), chunks = p[2].chunks }
    end
end

-- Phase K: kill evidence produced by Capture (stock AzerothCore enUS yell texts, synthetic GUIDs): a Hodir kill
-- with its LOOT_CACHE amendment (same obs/ps/g/startMs, later wallMs), and an Algalon wipe (WIPE_YELL + BOSS_GONE).
do
    local Fake = dofile("tests/enrich/fakeclient.lua")
    local function run(scenario)
        local W = Fake.install()
        Fake.resetModules()
        E.Kill.installStockYells()
        local log = {}
        local origBuild = E.Codec.build
        E.Codec.build = function(sid, mid, rec, caps)
            local ch, err = origBuild(sid, mid, rec, caps)
            assert(ch, "capture record failed to encode: " .. tostring(err))
            if rec.t == "E" then log[#log + 1] = { rec = rec, chunks = ch } end
            return ch
        end
        E.Capture.skipModules = true
        E.Capture.enable()
        scenario(W)
        E.Codec.build = origBuild
        E.Capture.disable()
        return log
    end
    local function pull(W, npc, name)
        W.inCombat = true
        W.setUnit("boss1", { guid = string.format("0xF130%06X%06X", npc, 1), hp = 8120000, max = 8120000, name = name })
        W.fire("PLAYER_REGEN_DISABLED")
        W.fire("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
    end
    local kill = run(function(W)
        pull(W, 32845, "Hodir")
        W.advance(5)
        W.setUnit("boss1", { friendly = true, attackable = false })
        W.fireYell("I... I am released from his grasp... at last.", "Hodir")
        W.advance(5)
        W.inCombat = false
        W.fire("PLAYER_REGEN_ENABLED")
        W.advance(11)
        -- stands in for the own-loadout record that used to be built in this gap: keeps the message number of
        -- the amendment (the number is arbitrary to the decoder)
        E.Capture.pushRecord("C", { v = 1, t = "C", obs = "x", inst = "Test Raid" })
        W.tooltip.shown, W.tooltip.text = true, "Cache of Winter"
        W.fire("LOOT_OPENED")
    end)
    assert(#kill == 2, "kill scenario must produce the E and one amendment, got " .. #kill)
    local main, amend = kill[1], kill[2]
    assert(#main.rec.sig == 5 and main.rec.mp == 25 and main.rec.rn == 25, "kill E drifted")
    assert(#amend.rec.sig == 1 and amend.rec.sig[1].n == "LOOT_CACHE" and amend.rec.wallMs > main.rec.wallMs
        and amend.rec.ps == main.rec.ps and amend.rec.g == main.rec.g and amend.rec.startMs == main.rec.startMs,
        "kill amendment drifted")
    local wipe = run(function(W)
        pull(W, 32871, "Algalon the Observer")
        W.advance(5)
        W.fireYell("You are out of time.", "Algalon the Observer")
        W.units.boss1 = nil
        W.inCombat = false
        W.fire("PLAYER_REGEN_ENABLED")
    end)
    assert(#wipe == 1, "wipe scenario must produce one E")
    local ws = {}
    for _, sg in ipairs(wipe[1].rec.sig) do ws[#ws + 1] = sg.n end
    assert(table.concat(ws, ",") == "ENGAGE_UNIT,WIPE_YELL,OUT_OF_COMBAT,BOSS_GONE", "wipe E drifted: " .. table.concat(ws, ","))
    for _, p in ipairs({ { "lua_cap_kill_e", main }, { "lua_cap_kill_amend", amend }, { "lua_cap_algalon_wipe_e", wipe[1] } }) do
        fixtures[#fixtures + 1] = { name = p[1], json = E.Json.encode(p[2].rec, E.Codec.CAPS), chunks = p[2].chunks }
    end
end

-- L and G produced by Loadout and GuildScan themselves (fake group, synthetic names and GUIDs): the own character
-- with two talent groups, glyphs, a gem and a negative random suffix, an inspected member, and a guild message
-- with two guilds and one guildless member.
do
    local Fake = dofile("tests/enrich/fakeclient.lua")
    local W = Fake.install()
    Fake.resetModules()
    E.Capture.skipModules = true
    local log = {}
    local origBuild = E.Codec.build
    E.Codec.build = function(sid, mid, rec, caps)
        local ch, err = origBuild(sid, mid, rec, caps)
        assert(ch, "record failed to encode: " .. tostring(err))
        log[#log + 1] = { rec = rec, chunks = ch }
        return ch
    end
    W.setGroup(4, function(i, m)
        m.guild = { name = (i == 2) and "Test Guild B" or "Test Guild A", rank = (i == 0) and "Guild Master" or "Raider", idx = (i == 0) and 0 or 3 }
        if i == 3 then m.guild = nil end
    end)
    W.autoInspect = 0.3
    W.members.player.talents.active = 2
    W.members.player.gear[3] = W.link(40003, 3003, 3203, 3303, 0, 0, -37)
    W.members.raid1.gear[1] = W.link(40101, 3004, 3204, 0, 0, 0, 0)
    -- members come into range after the own character was read (3 s), as the fixtures were first recorded:
    -- the record times and message numbers depend on it, the wire format does not
    for _, m in pairs(W.members) do m.near = false end
    E.Loadout.start()
    E.GuildScan.start()
    W.advance(3)
    for _, m in pairs(W.members) do m.near = true end
    W.advance(27)
    E.Codec.build = origBuild
    E.Loadout.stop()
    E.GuildScan.stop()
    local ownL, otherL, theG, lateG
    for _, item in ipairs(log) do
        local r = item.rec
        if r.t == "L" and r.g == W.playerGuid then ownL = item end
        if r.t == "L" and r.g == W.members.raid1.guid then otherL = item end
        if r.t == "G" then
            if not theG then theG = item elseif not lateG then lateG = item end
        end
    end
    assert(ownL and otherL and theG and lateG, "L/G scenario produced no records")
    -- the guildless member is only sent once its empty answer repeated: first message 3 rows, follow-up 1 row
    assert(#theG.rec.p == 3 and #theG.rec.names == 2 and #lateG.rec.p == 1 and lateG.rec.p[1][2] == -1, "G scenario drifted")
    for _, p in ipairs({ { "lua_cap_l_own", ownL }, { "lua_cap_l_inspected", otherL }, { "lua_cap_g", theG }, { "lua_cap_g_guildless", lateG } }) do
        fixtures[#fixtures + 1] = { name = p[1], json = E.Json.encode(p[2].rec, E.Codec.CAPS), chunks = p[2].chunks }
    end
end

-- P produced by Positions itself during a synthetic boss encounter: four group members, one of them without a
-- position (unknown), one that runs, delta format. Also a message from a second map level.
do
    local Fake = dofile("tests/enrich/fakeclient.lua")
    local W = Fake.install()
    Fake.resetModules()
    E.Capture.skipModules = true
    local log = {}
    local origBuild = E.Codec.build
    E.Codec.build = function(sid, mid, rec, caps)
        local ch, err = origBuild(sid, mid, rec, caps)
        assert(ch, "record failed to encode: " .. tostring(err))
        if rec.t == "P" then log[#log + 1] = { rec = rec, chunks = ch } end
        return ch
    end
    W.setGroup(4)
    W.members.raid2.pos = nil
    E.Capture.enable()
    E.Positions.start()
    W.inCombat = true
    W.setUnit("boss1", { guid = "0xF130008063000101", hp = 1000000, max = 1000000, name = "Test Boss" })
    W.fire("PLAYER_REGEN_DISABLED")
    W.fire("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
    W.advance(5)
    W.members.raid1.pos = { 0.58, 0.52 }
    W.advance(2.5)
    W.members.raid1.pos = { 0.62, 0.55 }
    W.members.raid3.pos = { 0.40, 0.45 }
    W.advance(5)
    W.inCombat = false
    W.fire("PLAYER_REGEN_ENABLED")
    E.Codec.build = origBuild
    E.Capture.disable()
    assert(#log == 1, "positions scenario must produce one message, got " .. #log)
    local rec = log[1].rec
    assert(#rec.us == 4 and #rec.c >= 4 and rec.dl == 1 and rec.c[1][5] == -9999, "positions scenario drifted")
    fixtures[#fixtures + 1] = { name = "lua_cap_p", json = E.Json.encode(rec, E.Codec.CAPS), chunks = log[1].chunks }
end

-- N produced by Pets itself at a pull: a fake group of four, three pets (one without a name yet, one with a
-- long name that the encoder cuts), then the second pull with a changed pet.
do
    local Fake = dofile("tests/enrich/fakeclient.lua")
    local W = Fake.install()
    Fake.resetModules()
    E.Capture.skipModules = true
    local log = {}
    local origBuild = E.Codec.build
    E.Codec.build = function(sid, mid, rec, caps)
        local ch, err = origBuild(sid, mid, rec, caps)
        assert(ch, "record failed to encode: " .. tostring(err))
        if rec.t == "N" then log[#log + 1] = { rec = rec, chunks = ch } end
        return ch
    end
    W.setGroup(4)
    E.Capture.enable()
    E.Pets.start()
    W.setPet("player", "0xF140005A3C0000A1", "Testpet One")
    W.setPet("raid1", "0xF14000C8120000B2", "")
    W.setPet("raid3", "0xF130001B580000C3", "Testpet With A Long Name That Goes On And On Past The Cap")
    W.inCombat = true
    W.fire("PLAYER_REGEN_DISABLED")
    W.setPet("raid1", "0xF14000C8130000B3", "Testpet Two")
    W.fire("PLAYER_REGEN_DISABLED")
    E.Codec.build = origBuild
    E.Capture.disable()
    assert(#log == 2, "pets scenario must produce two messages, got " .. #log)
    assert(#log[1].rec.pp == 3 and #log[2].rec.pp == 1 and log[1].rec.t == "N", "pets scenario drifted")
    fixtures[#fixtures + 1] = { name = "lua_cap_n", json = E.Json.encode(log[1].rec, E.Codec.CAPS), chunks = log[1].chunks }
    fixtures[#fixtures + 1] = { name = "lua_cap_n_change", json = E.Json.encode(log[2].rec, E.Codec.CAPS), chunks = log[2].chunks }
end

-- D produced by Loot itself in a fake raid group: a chat message (self, a quantity of 3, a group member, a recipient
-- the roster does not know, a realm suffix) and a loot window (coin, green, emblem and non-item slots left out).
do
    local Fake = dofile("tests/enrich/fakeclient.lua")
    local W = Fake.install()
    Fake.resetModules()
    E.Capture.skipModules = true
    local log = {}
    local origBuild = E.Codec.build
    E.Codec.build = function(sid, mid, rec, caps)
        local ch, err = origBuild(sid, mid, rec, caps)
        assert(ch, "record failed to encode: " .. tostring(err))
        if rec.t == "D" then log[#log + 1] = { rec = rec, chunks = ch } end
        return ch
    end
    W.setGroup(4)
    E.Capture.enable()
    E.Loot.start()
    local EPIC = "ffa335ee"
    W.chatLoot("You receive loot: " .. W.itemLink(50274, EPIC, 3004, 3200, 3201) .. "x3.")
    W.chatLoot("Testplayer2-Testrealm receives loot: " .. W.itemLink(45038, "ffff8000") .. ".")
    W.chatLoot("Testplayer1 receives loot: " .. W.itemLink(40752, EPIC) .. "x5.")
    W.chatLoot("Testplayer3 receives loot: " .. W.itemLink(1001, "ff1eff00") .. ".")
    W.advance(1)
    W.chatLoot("Visitor receives loot: " .. W.itemLink(47242, EPIC, 0, 0, 0, 0, 0, -37) .. ".")
    W.advance(3)
    W.tooltip.shown, W.tooltip.text = true, "Test Boss Remains"
    W.setLootWindow({
        { coin = true },
        { link = W.itemLink(50274, EPIC), qty = 1 },
        { link = W.itemLink(1001, "ff1eff00"), qty = 2 },
        { link = W.itemLink(40753, EPIC), qty = 2 },
        { link = W.itemLink(43102, EPIC), qty = 3 },
        { },
    })
    W.fire("LOOT_OPENED")
    E.Codec.build = origBuild
    E.Capture.disable()
    assert(#log == 2, "loot scenario must produce a chat and a window message, got " .. #log)
    local chat, win = log[1].rec, log[2].rec
    assert(chat.k == "C" and #chat.d == 3 and chat.d[1].q == 3 and chat.d[2].g == W.members.raid2.guid and chat.d[3].g == nil
        and chat.d[2].n == "Testplayer2" and chat.d[3].o == 1000, "loot chat scenario drifted")
    assert(win.k == "W" and #win.d == 2 and win.src == "Test Boss Remains" and win.d[2].q == 3, "loot window scenario drifted")
    fixtures[#fixtures + 1] = { name = "lua_cap_d_chat", json = E.Json.encode(chat, E.Codec.CAPS), chunks = log[1].chunks }
    fixtures[#fixtures + 1] = { name = "lua_cap_d_window", json = E.Json.encode(win, E.Codec.CAPS), chunks = log[2].chunks }
end

for _, f in ipairs(fixtures) do
    local lines = {}
    for i, c in ipairs(f.chunks) do lines[i] = '"' .. c .. '"' end
    emit(f.name, f.json, table.concat(lines, "\n") .. "\n")
end
