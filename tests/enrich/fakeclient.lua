-- Fake 3.3.5a client API for the Enrich capture tests and fixture generator. F.install() replaces the
-- globals the capture code reads and returns the controller W:
--   W.now (GetTime), W.wallSec (PC clock, read as UTC), W.units[token] = { guid, hp, max, dead, friendly,
--   combat, class, name }, W.inCombat, W.playerDead, W.instance, W.frames, W.calls (counters),
--   W.fire(event, ...), W.advance(sec) (steps the OnUpdate scripts), W.setUnit(token, fields).
-- Phase K additions: units also take attackable (default true; UnitCanAttack) and reaction (UnitReaction, default
-- 2 hostile / 5 friendly); W.raidMembers (GetNumRaidMembers); W.tooltip = { shown, text } behind GameTooltip /
-- GameTooltipTextLeft1; W.lootSource (nil, or a function returning the GUID for GetLootSourceInfo, which does not
-- exist on 3.3.5a by default); W.fireYell(msg, speaker); W.setZone(name).
-- Group additions (members, inspect, talents, guild, map) live in tests/enrich/fakegroup.lua.
-- Relay / coexistence additions: SPELL_FAILED_* globals live in a store behind _G's metatable so every write
-- is logged (W.sfWrites) and W.sf() snapshots them; W.logging (LoggingCombat), W.castFail(globalName) (a failed
-- player cast: the reason string is whatever the global holds, it is fired as CLEU arg 12 and appended to
-- W.log), W.setAlc(present, hijack), W.addons (addon list), UIErrorsFrame, W.options (InterfaceOptions).
local F = {}

function F.install()
    local E_RELAY = WowLogsEnrich and WowLogsEnrich.Relay
    local W = {
        now = 1000.5, wallSec = 1765700000, inCombat = false, playerDead = false,
        playerGuid = "0x0600000000000A01",
        units = {}, frames = {},
        calls = { CreateFrame = 0, RegisterEvent = 0, UnregisterEvent = 0, SetScript = 0 },
        instance = { name = "Test Raid", type = "raid", diffIdx = 2, diffName = "25 Player", maxPl = 25, dyn = false },
        zone = "Test Zone", raidDiff = 2, dungeonDiff = 1,
        raidMembers = 25, tooltip = { shown = false, text = nil },
    }

    function W.setUnit(tok, f)
        local u = W.units[tok] or { hp = 1000, max = 1000, dead = false, friendly = false, combat = true, class = "elite", name = "Test Boss" }
        for k, v in pairs(f) do u[k] = v end
        W.units[tok] = u
    end

    function W.fire(event, ...)
        for _, fr in ipairs(W.frames) do
            if fr.events[event] and fr.scripts.OnEvent then fr.scripts.OnEvent(fr, event, ...) end
        end
    end

    -- Steps in <= 1 s slices, like frames; each slice advances GetTime and the PC clock together.
    function W.advance(sec)
        while sec > 0 do
            local dt = sec > 1 and 1 or sec
            sec = sec - dt
            W.now = W.now + dt
            W.wallSec = W.wallSec + dt
            for _, fr in ipairs(W.frames) do
                if fr.scripts.OnUpdate then fr.scripts.OnUpdate(fr, dt) end
            end
        end
    end

    local function unit(tok)
        if tok == "player" then return nil end
        return W.units[tok]
    end

    _G.GetTime = function() return W.now end
    _G.time = function() return math.floor(W.wallSec) end
    _G.date = function(fmt)
        assert(fmt == "*t", "fake date only supports *t")
        return os.date("!*t", math.floor(W.wallSec))
    end
    -- Frames and font strings accept any CamelCase method as a no-op (the options panel calls many);
    -- the ones the tests look at are explicit.
    local function newObj()
        local o = { scripts = {}, events = {}, text = "", checked = false, callLog = {}, points = {} }
        setmetatable(o, { __index = function(_, k)
            if type(k) == "string" and k:match("^%u") then
                return function(self) self.callLog[#self.callLog + 1] = k; return self end
            end
        end })
        function o:SetPoint(...) self.callLog[#self.callLog + 1] = "SetPoint"; self.points[#self.points + 1] = { ... } end
        function o:ClearAllPoints() self.callLog[#self.callLog + 1] = "ClearAllPoints"; self.points = {} end
        function o:SetScript(name, fn)
            W.calls.SetScript = W.calls.SetScript + 1
            self.scripts[name] = fn
        end
        function o:RegisterEvent(e)
            W.calls.RegisterEvent = W.calls.RegisterEvent + 1
            self.events[e] = true
        end
        function o:UnregisterEvent(e)
            W.calls.UnregisterEvent = W.calls.UnregisterEvent + 1
            self.events[e] = nil
        end
        function o:Show() self.callLog[#self.callLog + 1] = "Show"; self.shown = true end
        function o:Hide() self.callLog[#self.callLog + 1] = "Hide"; self.shown = false end
        function o:IsShown() return self.shown and true or false end
        function o:SetAttribute(k, v) self.callLog[#self.callLog + 1] = "SetAttribute"; self.attrs = self.attrs or {}; self.attrs[k] = v end
        function o:Enable() self.callLog[#self.callLog + 1] = "Enable"; self.disabled = false end
        function o:Disable() self.callLog[#self.callLog + 1] = "Disable"; self.disabled = true end
        function o:SetText(t) self.text = t end
        function o:GetText() return self.text end
        function o:SetChecked(v) self.checked = v and true or false end
        function o:GetChecked() return self.checked and 1 or nil end
        function o:CreateFontString() return newObj() end
        return o
    end
    W.lockdown = false   -- InCombatLockdown(); tests set it separately from W.inCombat (REGEN_DISABLED fires before lockdown)
    _G.InCombatLockdown = function() return W.lockdown end
    _G.CreateFrame = function(ftype, name, parent, template)
        W.calls.CreateFrame = W.calls.CreateFrame + 1
        local fr = newObj()
        fr.ftype, fr.name, fr.parent, fr.template = ftype, name, parent, template
        W.frames[#W.frames + 1] = fr
        return fr
    end
    _G.UIParent = newObj()
    _G.GetInstanceInfo = function()
        local i = W.instance
        return i.name, i.type, i.diffIdx, i.diffName, i.maxPl, 0, i.dyn
    end
    _G.GetRealZoneText = function() return W.zone end
    _G.GetRaidDifficulty = function() return W.raidDiff end
    _G.GetDungeonDifficulty = function() return W.dungeonDiff end
    _G.UnitGUID = function(tok)
        if tok == "player" then return W.playerGuid end
        local u = unit(tok)
        return u and u.guid or nil
    end
    _G.UnitExists = function(tok)
        if tok == "player" then return 1 end
        return unit(tok) and 1 or nil
    end
    _G.UnitHealth = function(tok) local u = unit(tok) return u and u.hp or 0 end
    _G.UnitHealthMax = function(tok) local u = unit(tok) return u and u.max or 0 end
    _G.UnitIsDead = function(tok) local u = unit(tok) return (u and u.dead) and 1 or nil end
    _G.UnitIsDeadOrGhost = function(tok)
        if tok == "player" then return W.playerDead and 1 or nil end
        local u = unit(tok)
        return (u and u.dead) and 1 or nil
    end
    _G.UnitIsFriend = function(_, tok) local u = unit(tok) return (u and u.friendly) and 1 or nil end
    _G.UnitAffectingCombat = function(tok)
        if tok == "player" then return W.inCombat and 1 or nil end
        local u = unit(tok)
        return (u and u.combat) and 1 or nil
    end
    _G.UnitCanAttack = function(a, tok)
        local u = unit(tok)
        if not u then return nil end
        if u.attackable == nil then return (not u.friendly) and 1 or nil end
        return u.attackable and 1 or nil
    end
    _G.UnitReaction = function(a, b)
        local u = unit(a == "player" and b or a)
        if not u then return nil end
        return u.reaction or (u.friendly and 5 or 2)
    end
    _G.GetNumRaidMembers = function() return W.raidMembers end
    _G.GameTooltip = { IsShown = function() return W.tooltip.shown end }
    _G.GameTooltipTextLeft1 = { GetText = function() return W.tooltip.text end }
    _G.GetLootSourceInfo = nil
    function W.setLootSource(fn) _G.GetLootSourceInfo = fn end
    function W.fireYell(msg, speaker) W.fire("CHAT_MSG_MONSTER_YELL", msg, speaker) end
    _G.UnitClassification = function(tok) local u = unit(tok) return u and u.class or "normal" end
    _G.UnitName = function(tok) local u = unit(tok) return u and u.name or nil end

    -- SPELL_FAILED_* globals behind _G's metatable: every write is logged.
    W.sfStore, W.sfWrites, W.log = {}, {}, {}
    W.sfNames = { "SPELL_FAILED_NOT_STANDING" }   -- a global the relay never touches
    for _, n in ipairs((E_RELAY and E_RELAY.GLOBALS) or {}) do W.sfNames[#W.sfNames + 1] = n end
    for k in pairs(_G) do
        if type(k) == "string" and k:match("^SPELL_FAILED_") then rawset(_G, k, nil) end
    end
    for _, n in ipairs(W.sfNames) do W.sfStore[n] = "orig:" .. n end
    local mt = getmetatable(_G) or {}
    setmetatable(_G, mt)
    mt.__index = function(_, k)
        if type(k) == "string" and k:match("^SPELL_FAILED_") then return W.sfStore[k] end
    end
    mt.__newindex = function(t, k, v)
        if type(k) == "string" and k:match("^SPELL_FAILED_") then
            W.sfWrites[#W.sfWrites + 1] = k
            W.sfStore[k] = v
        else
            rawset(t, k, v)
        end
    end
    function W.sf()
        local out = {}
        for k, v in pairs(W.sfStore) do out[k] = v end
        return out
    end
    function W.sfEqual(snap)
        for k, v in pairs(snap) do if W.sfStore[k] ~= v then return false, k end end
        for k in pairs(W.sfStore) do if snap[k] == nil then return false, k end end
        return true
    end

    W.logging = false
    W.loggingSets = {}   -- every LoggingCombat(v) call with an argument, in order
    _G.LoggingCombat = function(v)
        if v ~= nil then
            W.loggingSets[#W.loggingSets + 1] = v and true or false
            W.logging = v and true or false
        end
        return W.logging and 1 or nil
    end
    _G.IsInInstance = function() return (W.instance.type ~= "none") and 1 or nil, W.instance.type end

    -- A failed player cast: the reason is the current text of `name` (or `reason`), as the client would log it.
    function W.castFail(name, guid, reason)
        reason = reason or _G[name or "SPELL_FAILED_OUT_OF_RANGE"]
        W.log[#W.log + 1] = reason
        W.fire("COMBAT_LOG_EVENT_UNFILTERED", W.now, "SPELL_CAST_FAILED", guid or W.playerGuid, "Player", 0x511,
            "0x0000000000000000", "", 0, 2, "Test Spell", 1, reason)
        _G.UIErrorsFrame:AddMessage(reason)
        return reason
    end
    function W.cleuNoise(n)
        for _ = 1, n do
            W.fire("COMBAT_LOG_EVENT_UNFILTERED", W.now, "SPELL_DAMAGE", W.playerGuid, "Player", 0x511,
                "0xF130008063000101", "Boss", 0x10a48, 1, "Hit", 1)
        end
    end

    W.uiShown = {}
    _G.UIErrorsFrame = setmetatable({}, { __index = { AddMessage = function(_, m) W.uiShown[#W.uiShown + 1] = m end } })

    W.addons = {}
    _G.GetNumAddOns = function() return #W.addons end
    _G.GetAddOnInfo = function(i) return W.addons[i] and W.addons[i].name or nil end
    _G.IsAddOnLoaded = function(i) return W.addons[i] and W.addons[i].loaded and 1 or nil end
    _G.ALC, _G.ALC_Config = nil, nil
    function W.setAlc(present, hijack)
        _G.ALC = present and { Transport = { SpellFailedRelay = { active = false } } } or nil
        if hijack == nil then _G.ALC_Config = nil else _G.ALC_Config = { hijack_enabled = hijack } end
    end

    _G.WowLogsAddonDB = nil
    _G.InterfaceOptions_AddCategory, _G.InterfaceOptionsFrame_OpenToCategory = nil, nil
    W.options = { added = {}, opened = 0 }
    function W.enableOptionsPanel()
        _G.InterfaceOptions_AddCategory = function(p) W.options.added[#W.options.added + 1] = p end
        _G.InterfaceOptionsFrame_OpenToCategory = function() W.options.opened = W.options.opened + 1 end
    end
    _G.DBM = nil
    dofile("tests/enrich/fakegroup.lua").install(W)
    return W
end

-- Resets every Enrich module's runtime state (a fresh scenario).
function F.resetModules()
    local E = WowLogsEnrich
    if E.SendWindow then E.SendWindow.reset() end
    if E.Persist then E.Persist.reset() end
    if E.Drain then E.Drain.reset() end
    if E.Relay then
        E.Relay.reset()
        E.Relay.hooks = {}
    end
    E.hooks = {}
    if E.reset then E.reset() end
    if E.Coexist then E.Coexist.reset() end
    if E.UI then E.UI.reset() end
    E.Capture.reset()
    if E.Loadout then E.Loadout.reset() end
    if E.GuildScan then E.GuildScan.reset() end
    if E.Positions then E.Positions.reset() end
    if E.Pets then E.Pets.reset() end
    if E.Loot then E.Loot.reset() end
    if E.LootShare then E.LootShare.reset() end
    E.Queue.reset()
    E.Context.reset()
    E.Encounter.resetAll()
    E.Encounter.DEFEAT_YELLS = {}
    E.Encounter.WIPE_YELLS = {}
    if E.Kill then E.Kill.resetAll() end
    E.Encounter.hooks = {}
    E.Capture.hooks = {}
end

return F
