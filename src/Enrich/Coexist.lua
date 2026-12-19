-- WowLogsEnrich.Coexist: detects the Frostmourne Logs Companion (ALC) and decides whether we must stand down.
--
-- ALC rewrites SPELL_FAILED_* globals too and captures their "originals" at its first activation, so while
-- it is installed with its relay enabled we never touch any of those globals (a sentinel left behind by us
-- would be stored by ALC as the original). The addon folder name varies, so it is never hardcoded:
--   present        _G.ALC is a table with Transport.SpellFailedRelay, or a loaded addon whose name contains
--                  "logscompanion" (case-insensitive), seen on ADDON_LOADED or by Coexist.rescan()
--   relay enabled  ALC_Config is absent, or ALC_Config.hijack_enabled ~= false (ALC's own default is true)
-- Stand down when both hold. Reads only; nothing here writes a global or registers an event.
-- Lua 5.1 only: no goto, no // , no bit operators. State is created on first use, nothing runs at load.

WowLogsEnrich = WowLogsEnrich or {}
WowLogsEnrich.Coexist = WowLogsEnrich.Coexist or {}
local C = WowLogsEnrich.Coexist

C.NAME_FRAGMENT = "logscompanion"

local seenLoaded, scanned = false, false

local function matches(name)
    return type(name) == "string" and string.find(string.lower(name), C.NAME_FRAGMENT, 1, true) ~= nil
end

-- C.noteAddonLoaded(name): call from ADDON_LOADED (cheap string test).
function C.noteAddonLoaded(name)
    if matches(name) then seenLoaded = true end
end

-- C.rescan(): walks the addon list once (login, zone change, enable) and caches the answer.
function C.rescan()
    scanned = false
    if type(GetNumAddOns) ~= "function" or type(GetAddOnInfo) ~= "function" then return false end
    for i = 1, GetNumAddOns() do
        local name = GetAddOnInfo(i)
        if matches(name) and (type(IsAddOnLoaded) ~= "function" or IsAddOnLoaded(i)) then
            scanned = true
            break
        end
    end
    return scanned
end

function C.alcPresent()
    local a = _G.ALC
    if type(a) == "table" and type(a.Transport) == "table" and type(a.Transport.SpellFailedRelay) == "table" then
        return true
    end
    return seenLoaded or scanned
end

function C.alcRelayEnabled()
    local cfg = _G.ALC_Config
    if type(cfg) ~= "table" then return true end
    return cfg.hijack_enabled ~= false
end

function C.shouldStandDown()
    return C.alcPresent() and C.alcRelayEnabled()
end

function C.reset()
    seenLoaded, scanned = false, false
end
