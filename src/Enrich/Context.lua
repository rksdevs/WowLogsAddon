-- WowLogsEnrich.Context: record C (instance context). Raid and party instances only, to keep volume tiny.
--
-- 3.3.5a GetInstanceInfo returns 7 values (name, type, difficultyIndex, difficultyName, maxPlayers,
-- dynamicDifficulty, isDynamic): there is no map or area id, so mapId/areaId are omitted (the decoder
-- tolerates absence). diffIdx/diffName are sent RAW: what they mean on a custom-difficulty server
-- (e.g. Whitemane FM S2 heroic Ulduar) is unverified; the server interprets them, the addon never maps.
-- plDiff is GetRaidDifficulty() in raids and GetDungeonDifficulty() elsewhere (probe-unverified).
-- Lua 5.1 only: no goto, no // , no bit operators. State is created on first use, nothing runs at load.

WowLogsEnrich = WowLogsEnrich or {}
WowLogsEnrich.Context = WowLogsEnrich.Context or {}
local Ctx = WowLogsEnrich.Context

Ctx.DEDUPE_SEC = 120

local lastSig, lastAt

local function callNum(name)
    local fn = _G[name]
    if type(fn) ~= "function" then return nil end
    local v = fn()
    if type(v) == "number" then return v end
    return nil
end

-- Ctx.instanceType() -> "raid" | "party" | nil
function Ctx.instanceType()
    local _, itype = GetInstanceInfo()
    if itype == "raid" or itype == "party" then return itype end
    return nil
end

-- Ctx.snapshot() -> C record without wallMs (so it can be compared), or nil outside raid/party instances.
function Ctx.snapshot()
    local name, itype, diffIdx, diffName, maxPl, _, isDyn = GetInstanceInfo()
    if itype ~= "raid" and itype ~= "party" then return nil end
    local plDiff
    if itype == "raid" then plDiff = callNum("GetRaidDifficulty") else plDiff = callNum("GetDungeonDifficulty") end
    return {
        v = 1, t = "C",
        obs = UnitGUID("player"),
        inst = name, itype = itype, zone = GetRealZoneText(),
        diffIdx = diffIdx, diffName = diffName, maxPl = maxPl, plDiff = plDiff,
        dyn = (isDyn and isDyn ~= 0) and true or false,
    }
end

local function signature(rec)
    return tostring(rec.obs) .. "#" .. tostring(rec.inst) .. "#" .. tostring(rec.itype) .. "#" .. tostring(rec.zone)
        .. "#" .. tostring(rec.diffIdx) .. "#" .. tostring(rec.diffName) .. "#" .. tostring(rec.maxPl)
        .. "#" .. tostring(rec.plDiff) .. "#" .. tostring(rec.dyn)
end

-- Ctx.shouldEmit(rec, now, force): false when every field equals the last emitted C less than DEDUPE_SEC
-- ago. force (encounter start) always emits, once per pull. An emit refreshes the dedupe window.
function Ctx.shouldEmit(rec, now, force)
    local sig = signature(rec)
    if not force and sig == lastSig and lastAt and now - lastAt < Ctx.DEDUPE_SEC then return false end
    lastSig, lastAt = sig, now
    return true
end

function Ctx.reset()
    lastSig, lastAt = nil, nil
end
