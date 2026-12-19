-- WowLogsEnrich.Roster: who is in the group right now. Shared by Loadout (L), GuildScan (G) and
-- Positions (P). Reads only; registers nothing and keeps no state.
--
-- 3.3.5a has no GROUP_ROSTER_UPDATE: a raid is raid1..raidN (GetNumRaidMembers > 0), otherwise party1..partyN
-- (GetNumPartyMembers) plus "player". "player" is always listed first, and a GUID is listed once even when
-- the same person is both "player" and raidK. Unit tokens move when the roster changes, so callers key by GUID.
-- Lua 5.1 only: no goto, no // , no bit operators. Nothing runs at load.

WowLogsEnrich = WowLogsEnrich or {}
WowLogsEnrich.Roster = WowLogsEnrich.Roster or {}
local R = WowLogsEnrich.Roster

R.MAX_MEMBERS = 40

local function count(name)
    local fn = _G[name]
    if type(fn) ~= "function" then return 0 end
    local n = fn()
    if type(n) ~= "number" or n ~= n or n < 0 then return 0 end
    if n > R.MAX_MEMBERS then n = R.MAX_MEMBERS end
    return n
end

-- R.list() -> { { unit = "player" | "raidK" | "partyK", guid = "..." }, ... }
function R.list()
    local out, seen = {}, {}
    local function add(tok)
        if not UnitExists(tok) then return end
        local g = UnitGUID(tok)
        if type(g) ~= "string" or g == "" or seen[g] then return end
        seen[g] = true
        out[#out + 1] = { unit = tok, guid = g }
    end
    add("player")
    local raid = count("GetNumRaidMembers")
    if raid > 0 then
        for i = 1, raid do add("raid" .. i) end
    else
        for i = 1, count("GetNumPartyMembers") do add("party" .. i) end
    end
    return out
end

-- R.expected() -> how many members the client says the group has (the player included); R.list() is shorter
-- while some slot has no GUID yet.
function R.expected()
    local raid = count("GetNumRaidMembers")
    if raid > 0 then return raid end
    return count("GetNumPartyMembers") + 1
end

-- R.unitFor(guid) -> the unit token that currently has this GUID, or nil (left the group / not loaded).
function R.unitFor(guid)
    local list = R.list()
    for i = 1, #list do
        if list[i].guid == guid then return list[i].unit end
    end
    return nil
end

-- R.signature() -> one string that changes when someone joins or leaves.
function R.signature()
    local list = R.list()
    local parts = {}
    for i = 1, #list do parts[i] = list[i].guid end
    table.sort(parts)
    return table.concat(parts, ",")
end

-- R.inGroupInstance() -> true inside a raid or party instance (the only place the writer works).
function R.inGroupInstance()
    local _, itype = GetInstanceInfo()
    return itype == "raid" or itype == "party"
end
