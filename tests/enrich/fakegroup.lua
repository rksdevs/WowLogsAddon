-- Group, inspect, talent, guild and map additions to the fake 3.3.5a client (tests/enrich/fakeclient.lua).
-- Fake.install() calls install(W) at its end. Synthetic names and GUIDs only.
--
--   W.members[token] = { guid, name, class, race, level, guild = {name, rank, idx} | nil, connected, visible,
--     inspectable, near, gear = { [slot] = link }, ids = { [slot] = itemId }, unloaded = { [slot] = true },
--     talents = { active, groups = { { {rank,...} x3 }, ... } }, pos = {x, y}, dead }
--   W.setGroup(n [, fn]) builds "player" plus raid1..raid(n-1) (GetNumRaidMembers = n-1... see below), fn(i, m)
--   may edit each member. W.link(id, ench, g1, g2, g3, g4, suffix) builds an item link.
--   Inspect: NotifyInspect(unit) is logged in W.inspects and remembered in W.inspectUnit; W.completeInspect()
--   fires INSPECT_TALENT_READY (the "server answered"); W.autoInspect = seconds makes advance() do it.
--   W.foreignInspect(unit) is someone else's NotifyInspect (through the hooked global, so post-hooks run).
local F = {}

local function link(id, ench, g1, g2, g3, g4, suffix)
    return string.format("|cff1eff00|Hitem:%.0f:%.0f:%.0f:%.0f:%.0f:%.0f:%.0f:0:80|h[Test Item %.0f]|h|r",
        id, ench or 0, g1 or 0, g2 or 0, g3 or 0, g4 or 0, suffix or 0, id)
end

local function digits(s)
    local t = {}
    for i = 1, #s do t[i] = tonumber(s:sub(i, i)) end
    while #t < 30 do t[#t + 1] = 0 end
    return t
end

function F.install(W)
    W.members, W.inspects, W.itemInfoCalls, W.inspectTimes = {}, {}, {}, {}
    W.inspectUnit, W.inspectReady, W.inspectAt = nil, false, nil
    W.autoInspect, W.cleared, W.itemsLoadOnQuery = nil, 0, true
    W.hooks = {}
    W.link = link
    W.inspectFrameShown = false
    W.glyphs = { 45743, 45744 }
    W.partyMembers = 0
    W.lockdown = false

    local oldUnitExists, oldUnitGUID, oldUnitName = _G.UnitExists, _G.UnitGUID, _G.UnitName

    local function member(tok) return W.members[tok] end
    _G.UnitExists = function(tok) if member(tok) then return 1 end return oldUnitExists(tok) end
    _G.UnitGUID = function(tok) local m = member(tok) if m then return m.guid end return oldUnitGUID(tok) end
    _G.UnitName = function(tok) local m = member(tok) if m then return m.name end return oldUnitName(tok) end
    -- pet unit slots: W.setPet(ownerToken, guid [, name]) (nil guid = no pet); W.pets[petToken] = { guid, name }
    W.pets = {}
    function W.setPet(owner, guid, name)
        local tok = (owner == "player") and "pet" or (owner .. "pet")
        W.pets[tok] = guid and { guid = guid, name = name or "Testpet" } or nil
    end
    local petGUID, petName, petExists = _G.UnitGUID, _G.UnitName, _G.UnitExists
    _G.UnitGUID = function(tok) local p = W.pets[tok] if p then return p.guid end return petGUID(tok) end
    _G.UnitName = function(tok) local p = W.pets[tok] if p then return p.name end return petName(tok) end
    _G.UnitExists = function(tok) if W.pets[tok] then return 1 end return petExists(tok) end
    _G.UnitClass = function(tok) local m = member(tok) if m then return m.class:sub(1, 1) .. m.class:sub(2):lower(), m.class end end
    _G.UnitRace = function(tok) local m = member(tok) if m then return m.race, m.race end end
    _G.UnitLevel = function(tok) local m = member(tok) if m then return m.level end return nil end
    _G.UnitIsConnected = function(tok) local m = member(tok) return (m and m.connected) and 1 or nil end
    _G.UnitIsVisible = function(tok) local m = member(tok) return (m and m.visible) and 1 or nil end
    _G.InCombatLockdown = function() return W.lockdown and 1 or nil end
    _G.GetNumPartyMembers = function() return W.partyMembers end
    _G.IsInGuild = function() local m = member("player") return (m and m.guild) and 1 or nil end
    _G.GetGuildInfo = function(tok)
        local m = member(tok)
        if not m or not m.guild then return nil end
        return m.guild.name, m.guild.rank, m.guild.idx
    end
    _G.CanInspect = function(tok) local m = member(tok) return (m and m.inspectable) and 1 or nil end
    _G.CheckInteractDistance = function(tok, kind)
        local m = member(tok)
        return (m and m.near) and 1 or nil
    end

    -- inventory
    _G.GetInventoryItemLink = function(tok, slot)
        local m = member(tok)
        if not m or m.unloaded[slot] then return nil end
        return m.gear[slot]
    end
    _G.GetInventoryItemID = function(tok, slot)
        local m = member(tok)
        if not m then return nil end
        return m.ids[slot]
    end
    _G.GetItemInfo = function(id)
        W.itemInfoCalls[#W.itemInfoCalls + 1] = id
        if W.itemsLoadOnQuery then
            for _, m in pairs(W.members) do
                for slot, sid in pairs(m.ids) do
                    if sid == id then m.unloaded[slot] = nil end
                end
            end
        end
        return "Test Item"
    end

    -- inspect
    local realNotify = function(tok)
        local m = member(tok)
        W.inspects[#W.inspects + 1] = tok
        W.inspectTimes[#W.inspectTimes + 1] = W.now
        W.inspectUnit, W.inspectReady, W.inspectAt = m, false, W.now
    end
    _G.NotifyInspect = realNotify
    _G.ClearInspectPlayer = function()
        W.cleared = W.cleared + 1
        W.inspectUnit, W.inspectReady = nil, false
    end
    _G.hooksecurefunc = function(name, fn)
        local orig = _G[name]
        _G[name] = function(...)
            local r = orig(...)
            fn(...)
            return r
        end
    end
    _G.InspectFrame = { IsShown = function() return W.inspectFrameShown end }
    function W.completeInspect()
        if not W.inspectUnit then return false end
        W.inspectReady = true
        W.fire("INSPECT_TALENT_READY")
        return true
    end
    function W.foreignInspect(tok)
        _G.NotifyInspect(tok)
    end

    -- talents: reading with isInspect reads the global inspect state (the last NotifyInspect), as the client does
    local function talentOwner(inspect)
        if inspect then
            if not W.inspectReady or not W.inspectUnit then return nil end
            return W.inspectUnit
        end
        return member("player")
    end
    _G.GetNumTalentTabs = function(inspect) local m = talentOwner(inspect) return (m and m.talents) and 3 or 0 end
    _G.GetNumTalentGroups = function(inspect) local m = talentOwner(inspect) return (m and m.talents) and #m.talents.groups or 1 end
    _G.GetActiveTalentGroup = function(inspect) local m = talentOwner(inspect) return (m and m.talents) and m.talents.active or 1 end
    _G.GetNumTalents = function(tab, inspect)
        local m = talentOwner(inspect)
        if not m or not m.talents then return 0 end
        return #m.talents.groups[1][tab]
    end
    _G.GetTalentInfo = function(tab, i, inspect, pet, group)
        local m = talentOwner(inspect)
        if not m or not m.talents then return nil end
        local g = m.talents.groups[group or m.talents.active]
        return "Talent", "icon", 1, 1, g[tab][i] or 0, 5
    end
    _G.GetNumGlyphSockets = function() return 6 end
    _G.GetGlyphSocketInfo = function(i)
        local sp = W.glyphs[i]
        return true, 1, sp, "icon"
    end

    -- loot: W.itemLink(id, color [, ench, ...]) builds a link of any colour; W.setLootWindow({ {link=, qty=, coin=},.. })
    -- sets what GetNumLootItems / GetLootSlotLink / GetLootSlotInfo / LootSlotIsCoin answer; W.chatLoot(msg) fires
    -- CHAT_MSG_LOOT. Colours: epic "ffa335ee", legendary "ffff8000", rare "ff0070dd", uncommon "ff1eff00".
    W.lootSlots = {}
    function W.itemLink(id, color, ench, g1, g2, g3, g4, suffix)
        return string.format("|c%s|Hitem:%.0f:%.0f:%.0f:%.0f:%.0f:%.0f:%.0f:0:80|h[Test Item %.0f]|h|r",
            color or "ffa335ee", id, ench or 0, g1 or 0, g2 or 0, g3 or 0, g4 or 0, suffix or 0, id)
    end
    function W.setLootWindow(slots) W.lootSlots = slots or {} end
    _G.GetNumLootItems = function() return #W.lootSlots end
    _G.LootSlotIsCoin = function(i) local s = W.lootSlots[i] return (s and s.coin) and 1 or nil end
    _G.GetLootSlotLink = function(i) local s = W.lootSlots[i] return s and s.link or nil end
    _G.GetLootSlotInfo = function(i)
        local s = W.lootSlots[i]
        if not s then return nil end
        return "icon", "Test Item", s.qty or 1, 4, false
    end
    function W.chatLoot(msg) W.fire("CHAT_MSG_LOOT", msg) end
    -- group loot rolls: W.startRoll(id, link [, count]) sets what GetLootRollItemLink / GetLootRollItemInfo answer and
    -- fires START_LOOT_ROLL. Addon messages: SendAddonMessage logs to W.addonSent = { { prefix, text, channel }, .. };
    -- W.addonMsg(sender, text [, channel [, prefix]]) fires CHAT_MSG_ADDON (default RAID, prefix WLOGSD).
    W.rolls, W.addonSent = {}, {}
    function W.startRoll(id, link, count)
        W.rolls[id] = { link = link, count = count or 1 }
        W.fire("START_LOOT_ROLL", id, 60000)
    end
    _G.GetLootRollItemLink = function(id) local r = W.rolls[id] return r and r.link or nil end
    _G.GetLootRollItemInfo = function(id)
        local r = W.rolls[id]
        if not r then return nil end
        return "icon", "Test Item", r.count, 4, true, true, true
    end
    _G.SendAddonMessage = function(prefix, text, channel)
        W.addonSent[#W.addonSent + 1] = { prefix = prefix, text = text, channel = channel }
    end
    function W.addonMsg(sender, text, channel, prefix)
        W.fire("CHAT_MSG_ADDON", prefix or "WLOGSD", text, channel or "RAID", sender)
    end

    -- map
    W.map = { cont = 4, zone = 12, level = 0, file = "TestRaidMap", worldMapShown = false, calls = {}, setCalls = 0 }
    W.mapTarget = { cont = 4, zone = 12, level = 0, file = "TestRaidMap" }   -- what SetMapToCurrentZone selects
    _G.WorldMapFrame = { IsShown = function() return W.map.worldMapShown end }
    _G.GetCurrentMapContinent = function() return W.map.cont end
    _G.GetCurrentMapZone = function() return W.map.zone end
    _G.GetCurrentMapDungeonLevel = function() return W.map.level end
    _G.GetMapInfo = function() return W.map.file, 1 end
    _G.SetMapToCurrentZone = function()
        W.map.setCalls = W.map.setCalls + 1
        W.map.cont, W.map.zone, W.map.level, W.map.file = W.mapTarget.cont, W.mapTarget.zone, W.mapTarget.level, W.mapTarget.file
    end
    _G.SetMapZoom = function(c, z)
        W.map.restores = (W.map.restores or 0) + 1
        W.map.cont, W.map.zone = c, z or 0
        W.map.file = "Other" .. tostring(c)
    end
    _G.SetDungeonMapLevel = function(l) W.map.level = l end
    -- positions are valid only while the selected map is the one the player is on
    _G.GetPlayerMapPosition = function(tok)
        local m = member(tok)
        if not m or not m.pos or m.dead then return 0, 0 end
        if W.map.file ~= W.mapTarget.file or W.map.level ~= W.mapTarget.level then return 0, 0 end
        return m.pos[1], m.pos[2]
    end

    -- Group builder: "player" plus raid1..raidN-1 (the player is also counted in GetNumRaidMembers).
    function W.setGroup(n, edit)
        W.members = {}
        for i = 0, n - 1 do
            local tok = (i == 0) and "player" or ("raid" .. i)
            local g = string.format("0x06000000000C%02X", i + 1)
            if i == 0 then g = W.playerGuid end
            local m = {
                guid = g, name = "Testplayer" .. i, class = (i % 2 == 0) and "PALADIN" or "MAGE", race = "Human",
                level = 80, connected = true, visible = true, inspectable = true, near = true,
                gear = {}, ids = {}, unloaded = {},
                talents = { active = 1, groups = { { digits("35002"), digits(""), digits("0001") }, { digits(""), digits("5000300"), digits("") } } },
                pos = { 0.5 + i * 0.01, 0.5 },
            }
            for _, slot in ipairs({ 1, 2, 3, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18 }) do
                local id = 40000 + i * 100 + slot
                m.ids[slot] = id
                m.gear[slot] = link(id, slot % 3 == 0 and 3000 + slot or 0, slot % 2 == 1 and 3200 + slot or 0, 0, 0, 0, 0)
            end
            if edit then edit(i, m) end
            W.members[tok] = m
        end
        W.raidMembers = n
        W.partyMembers = 0
        return W.members
    end
    function W.setRanks(m, a, b, c, d)
        m.talents.groups = { { digits(a), digits(b), digits(c) } }
        if d then m.talents.groups[2] = { digits(d[1]), digits(d[2]), digits(d[3]) } end
    end

    -- advance(): finer slices so 0.5 s ticks run, and the fake server answers inspects after autoInspect seconds
    local base = W.advance
    W.advance = function(sec)
        while sec > 0 do
            local dt = sec > 0.5 and 0.5 or sec
            sec = sec - dt
            base(dt)
            if W.autoInspect and W.inspectUnit and not W.inspectReady and W.inspectAt and W.now - W.inspectAt >= W.autoInspect then
                W.completeInspect()
            end
        end
    end
end

return F
