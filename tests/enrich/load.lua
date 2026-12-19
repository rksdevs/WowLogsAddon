-- Shared by spec_codec.lua and gen_fixtures.lua: test shim + loads the Enrich modules in TOC order.
-- The VM is fengari (Lua 5.3); the game client is Lua 5.1. The only shim is unpack.
if not unpack then unpack = table.unpack end
date = date or os.date

local FILES = { "Json", "Crc32", "Base64Url", "Deflate", "WallClock", "Codec", "Queue", "Context", "Encounter", "Kill", "Roster", "Loadout", "GuildScan", "Positions", "Pets", "Loot", "LootShare", "Capture", "Coexist", "Relay", "Drain", "SendWindow", "Persist", "EnrichUI", "Enrich" }
for _, name in ipairs(FILES) do
    dofile("src/Enrich/" .. name .. ".lua")
end
