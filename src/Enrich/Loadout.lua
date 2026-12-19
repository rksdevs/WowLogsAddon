-- WowLogsEnrich.Loadout: record L, one player's gear and talents (and, for the local player only, glyphs).
-- Own implementation. The inspect rules follow the Frostmourne Logs Companion's InspectLoop (docs/companion-parity.md).
--
-- Own character: read directly, no inspect. Raid/party members: an inspect queue, one NotifyInspect at a time.
-- Rules:
--   * inspects run in combat too (a failed cast can only carry data in combat, so waiting for calm wastes the
--     window); the timer exists only inside a raid or party instance;
--   * at least MIN_GAP seconds between two NotifyInspect calls of ours; a read that does not arrive in TIMEOUT
--     seconds is a failed try and the member waits 2^fails seconds (at most BACKOFF_MAX), no give-up;
--   * candidates are chosen in this order: members never inspected (their first read or failure ends this); members not yet captured for this pull while a
--     boss encounter is active; then whoever is due (RESCAN_BOSS_SEC after the last read while a boss is active,
--     RESCAN_NOBOSS_SEC otherwise). An unreachable member costs nothing and is looked at again on the next tick;
--   * reachable = visible, connected, not attackable either way, CanInspect, a class, CheckInteractDistance(unit, 4);
--   * never disturb the player's own windows: no inspect while the character pane or InspectFrame is shown, and
--     ClearInspectPlayer only after an inspect of ours that nobody else touched. A foreign NotifyInspect during
--     ours throws our read away (the single global inspect buffer would hold someone else's data);
--   * INSPECT_TALENT_READY: talents are read at once (the shared buffer is freshest then); the gear is read FLIP_DELAY
--     later, because for about 0.3 s after the event GetInventoryItemLink still returns the unit's VISIBLE (transmog)
--     item, entry and permanent enchant but never gems, and only then flips to the real item, with no event. The
--     inspect stays pending and ours during the wait, so a foreign NotifyInspect, a roster or zone change drops it
--     as before; ClearInspectPlayer comes after the read. A read that still lacks items gets one more look SETTLE_SEC later;
--   * a read with item data not loaded yet is retried (GEAR_RETRY_MAX times, RETRY_SEC apart, the items requested
--     with GetItemInfo) and then sent as it is; a read with no gear at all never replaces what was sent before;
--     missing talents are retried once and then the loadout goes without them;
--   * the roster is looked at again every ROSTER_REFRESH_SEC while a group slot has no GUID yet;
--   * dedupe by checksum of the content; a baseline is sent again on zone-in and every BASELINE_SEC.
-- Roster tokens move, so every entry is keyed by GUID and resolved to a token right before use.
-- Wire format: the L body of docs/live-logging-enrichment-recorder-spec.md Part B / enrich/testdata/wlog/README.md:
--   { v, t="L", wallMs, obs, g, n, cl, lv, rc, gear = { {slot,item,enchant,gem1..gem4,suffix}, ... },
--     tal = { a = activeGroup, g = { { r = {rank digits per tab x3}, p = {points x3} }, ... } }, gl = {...}, h }
-- Shirt (4) and tabard (19) are skipped: they carry no stats.
-- Lua 5.1 only: no goto, no // , no bit operators. State is created on first use, nothing runs at load.

WowLogsEnrich = WowLogsEnrich or {}
WowLogsEnrich.Loadout = WowLogsEnrich.Loadout or {}
local L = WowLogsEnrich.Loadout

L.TICK_SEC = 0.5
L.MIN_GAP = 0.5          -- seconds between two of our NotifyInspect calls (Companion: 0.5 s floor on stock servers)
L.TIMEOUT = 5            -- seconds to wait for INSPECT_TALENT_READY
L.BACKOFF_MAX = 60       -- longest wait after failed tries (2^fails seconds up to this)
L.FLIP_DELAY = 0.4       -- seconds from INSPECT_TALENT_READY to the gear read (the visible-item to real-item flip is ~0.3 s)
L.SETTLE_SEC = 1         -- one more look this long after a delayed read that was incomplete (bounded: once per inspect)
L.RETRY_SEC = 5          -- wait before re-reading a read that was partial
L.GEAR_RETRY_MAX = 2     -- extra reads for a set with unloaded items / no gear
L.TALENT_RETRY_MAX = 1   -- extra read for missing talents (level 10 and up)
L.RESCAN_BOSS_SEC = 300  -- a member is looked at again this long after the last read while a boss encounter is active
L.RESCAN_NOBOSS_SEC = 60 -- ... and this long otherwise
L.ROSTER_DEBOUNCE_SEC = 0
L.ROSTER_REFRESH_SEC = 5 -- recovery of group slots that had no GUID yet
L.OWN_DEBOUNCE_SEC = 5   -- equipment/talent event bursts become one read
L.OWN_SWEEP_SEC = 600    -- own character is read again (only a changed loadout is sent)
L.ZONE_DELAY_SEC = 3     -- zone-in to the own-character read (let the client settle)
L.BASELINE_SEC = 3600    -- an unchanged loadout is sent again after this long
L.SLOTS = { 1, 2, 3, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18 }
L.MAX_CHUNKS = 3         -- a loadout that needs more is not sent (the decoder test pins 2 for the worst case)

local EVENTS = {
    "PLAYER_ENTERING_WORLD", "ZONE_CHANGED_NEW_AREA", "RAID_ROSTER_UPDATE", "PARTY_MEMBERS_CHANGED",
    "PLAYER_EQUIPMENT_CHANGED", "PLAYER_TALENT_UPDATE", "ACTIVE_TALENT_GROUP_CHANGED",
    "GLYPH_ADDED", "GLYPH_REMOVED", "GLYPH_UPDATED",
    "INSPECT_TALENT_READY", "PLAYER_REGEN_DISABLED",
}

local floor, sub, concat = math.floor, string.sub, table.concat
local S
local hooked = false   -- the NotifyInspect post-hook cannot be removed; it is installed once and checks S

local function st()
    if not S then
        S = {
            running = false, inInst = false, acc = 0, entries = {}, order = {}, own = { tries = 0 }, pull = 0,
            pending = nil, lastInspectAt = -1000, ours = false, foreignAt = -1000,
            rosterDue = nil, rosterAt = 0, unresolved = 0, sweepAt = nil, timerOn = false,
            c = { sent = 0, ownSent = 0, skippedUnchanged = 0, inspects = 0, timeouts = 0, outOfRange = 0,
                incompleteItems = 0, noTalents = 0, settleLooks = 0, retries = 0, partialSent = 0, emptyGear = 0, foreignAborts = 0,
                uiBlocked = 0, left = 0, notSent = 0, errors = 0 },
        }
    end
    return S
end

local function guarded(label, fn, ...)
    local ok, err = pcall(fn, ...)
    if not ok then
        local s = st()
        s.c.errors = s.c.errors + 1
        s.lastError = label .. ": " .. sub(tostring(err), 1, 200)
    end
    return ok
end

-- The user's own character pane and any inspect window render from the single global inspect buffer.
local function bufferInUse()
    local c, i = _G.CharacterFrame, _G.InspectFrame
    if type(c) == "table" and type(c.IsShown) == "function" and c:IsShown() then return true end
    if type(i) == "table" and type(i.IsShown) == "function" and i:IsShown() then return true end
    return false
end

local function bossActive()
    local N = WowLogsEnrich.Encounter
    return N ~= nil and N.isActive ~= nil and N.isActive() and true or false
end


---------------------------------------------------------------------------------------------------- reading

local function present(unit, slot)
    if type(GetInventoryItemID) == "function" then return GetInventoryItemID(unit, slot) ~= nil end
    if type(GetInventoryItemTexture) == "function" then return GetInventoryItemTexture(unit, slot) ~= nil end
    return false
end

-- "item:id:enchant:gem1:gem2:gem3:gem4:suffix" out of a link; the gem fields are the client's own numbers
-- (gem enchant ids on 3.3.5a), passed through untouched. nil when it is not a complete item string.
local function parseLink(link)
    if type(link) ~= "string" then return nil end
    local a, b, c, d, e, f, g, h = string.match(link,
        "item:([0-9]+):(%-?[0-9]*):(%-?[0-9]*):(%-?[0-9]*):(%-?[0-9]*):(%-?[0-9]*):(%-?[0-9]*)")
    if not a then return nil end
    local function n(x) return tonumber(x) or 0 end
    return { n(a), n(b), n(c), n(d), n(e), n(f), n(g) }
end

-- L.readGearPartial(unit) -> rows, missing. rows is every slot whose item link is there; missing counts the occupied
-- slots whose item data is not loaded yet (the item is requested with GetItemInfo so the next read has it).
function L.readGearPartial(unit)
    local rows, missing = {}, 0
    for i = 1, #L.SLOTS do
        local slot = L.SLOTS[i]
        local link = GetInventoryItemLink(unit, slot)
        if link then
            local p = parseLink(link)
            if p then
                rows[#rows + 1] = { slot, p[1], p[2], p[3], p[4], p[5], p[6], p[7] }
            else
                missing = missing + 1
            end
        elseif present(unit, slot) then
            missing = missing + 1
            if type(GetItemInfo) == "function" and type(GetInventoryItemID) == "function" then
                local id = GetInventoryItemID(unit, slot)
                if id then GetItemInfo(id) end
            end
        end
    end
    return rows, missing
end

-- L.readGear(unit) -> rows, nil  |  nil, reason ("items": an occupied slot without item data yet; "empty").
function L.readGear(unit)
    local rows, missing = L.readGearPartial(unit)
    if missing > 0 then return nil, "items" end
    if #rows == 0 then return nil, "empty" end
    return rows
end

local function trimZeros(s)
    local e = #s
    while e > 0 and sub(s, e, e) == "0" do e = e - 1 end
    return sub(s, 1, e)
end

-- L.readTalents(inspect) -> { a, g = { { r = {3 strings}, p = {3 numbers} }, ... } }  |  nil, reason.
-- inspect true reads the inspected unit (GetTalentInfo's isInspect), false the local player. One digit per
-- talent index in game order; the decoder wants ranks as digits 0..5, <= 40 per tab.
function L.readTalents(inspect)
    if type(GetNumTalentTabs) ~= "function" or type(GetTalentInfo) ~= "function" then return nil, "api" end
    local tabs = GetNumTalentTabs(inspect) or 0
    if tabs < 1 then return nil, "notready" end
    if tabs > 3 then tabs = 3 end
    local groups = 1
    if type(GetNumTalentGroups) == "function" then groups = GetNumTalentGroups(inspect) or 1 end
    if groups < 1 then groups = 1 end
    if groups > 2 then groups = 2 end
    local active = 1
    if type(GetActiveTalentGroup) == "function" then active = GetActiveTalentGroup(inspect) or 1 end
    if active < 1 or active > groups then active = 1 end
    local out, total = { a = active, g = {} }, 0
    for gi = 1, groups do
        local r, p = {}, {}
        for t = 1, 3 do
            local digits, pts = "", 0
            if t <= tabs then
                local n = GetNumTalents(t, inspect) or 0
                if n < 1 then return nil, "notready" end
                if n > 40 then n = 40 end
                local buf = {}
                for i = 1, n do
                    local rank = select(5, GetTalentInfo(t, i, inspect, false, gi))
                    if type(rank) ~= "number" or rank < 0 then rank = 0 end
                    if rank > 5 then rank = 5 end
                    rank = floor(rank)
                    pts = pts + rank
                    buf[i] = string.format("%.0f", rank)
                end
                digits = trimZeros(concat(buf))
            end
            r[t], p[t] = digits, pts
            total = total + pts
        end
        out.g[gi] = { r = r, p = p }
    end
    if total == 0 then return nil, "none" end
    -- trailing groups without a point are noise; the active group always stays
    while #out.g > 1 and #out.g ~= active do
        local g = out.g[#out.g]
        if g.p[1] + g.p[2] + g.p[3] == 0 then out.g[#out.g] = nil else break end
    end
    return out
end

-- Own glyph spell ids of the active group (the client cannot read anyone else's).
function L.readGlyphs()
    local out = {}
    if type(GetNumGlyphSockets) ~= "function" or type(GetGlyphSocketInfo) ~= "function" then return out end
    local n = GetNumGlyphSockets() or 0
    if n > 6 then n = 6 end
    for i = 1, n do
        local enabled, _, spell = GetGlyphSocketInfo(i)
        if enabled and type(spell) == "number" and spell > 0 then out[#out + 1] = spell end
    end
    return out
end

local function token(fn, unit, idx)
    if type(fn) ~= "function" then return nil end
    local v = select(idx or 1, fn(unit))
    if type(v) == "string" and v ~= "" then return v end
    return nil
end

-- Canonical content string (everything that is worth a resend) and its checksum.
local function contentHash(rows, tal, glyphs)
    local parts = {}
    for i = 1, #rows do parts[#parts + 1] = concat(rows[i], ",") end
    local t = {}
    if tal then
        t[#t + 1] = string.format("a%.0f", tal.a)
        for gi = 1, #tal.g do t[#t + 1] = concat(tal.g[gi].r, "/") end
    end
    parts[#parts + 1] = concat(t, ";")
    if glyphs and #glyphs > 0 then parts[#parts + 1] = concat(glyphs, ",") end
    local s = concat(parts, "|")
    local C = WowLogsEnrich.Crc32
    return C.hex(C.crc32(s))
end

-- L.buildRecord(unit, guid, rows, tal, glyphs) -> record table (wallMs is added by Capture).
function L.buildRecord(unit, guid, rows, tal, glyphs)
    local rec = {
        v = 1, t = "L", obs = UnitGUID("player"), g = guid,
        n = UnitName(unit), cl = token(UnitClass, unit, 2), rc = token(UnitRace, unit, 2),
        lv = UnitLevel and UnitLevel(unit) or nil,
        gear = rows, tal = tal,
    }
    if type(rec.lv) ~= "number" or rec.lv < 1 then rec.lv = nil end
    if glyphs and #glyphs > 0 then rec.gl = glyphs end
    rec.h = contentHash(rows, tal, glyphs)
    return rec
end

-- Sends (or skips as unchanged) one read. who = { hash, sentAt, force }. Returns "sent" | "same" | "dropped".
local function deliver(s, who, unit, guid, rows, tal, glyphs, now)
    local rec = L.buildRecord(unit, guid, rows, tal, glyphs)
    if who.hash == rec.h and not who.force and who.sentAt and now - who.sentAt < L.BASELINE_SEC then
        s.c.skippedUnchanged = s.c.skippedUnchanged + 1
        return "same"
    end
    local ok = WowLogsEnrich.Capture.pushRecord("L", rec, { key = guid, maxChunks = L.MAX_CHUNKS })
    if not ok then
        s.c.notSent = s.c.notSent + 1
        return "dropped"
    end
    who.hash, who.sentAt, who.force = rec.h, now, false
    s.c.sent = s.c.sent + 1
    return "sent"
end

---------------------------------------------------------------------------------------------------- own character

local function readOwn(s, now)
    local o = s.own
    local rows, missing = L.readGearPartial("player")
    if #rows == 0 or (missing > 0 and o.tries < L.GEAR_RETRY_MAX) then
        s.c.incompleteItems = s.c.incompleteItems + 1
        if o.tries < L.GEAR_RETRY_MAX then
            o.tries, s.ownDue = o.tries + 1, now + L.RETRY_SEC
            s.c.retries = s.c.retries + 1
        else
            o.tries, s.ownDue = 0, nil
        end
        return
    end
    if missing > 0 then s.c.partialSent = s.c.partialSent + 1 end
    local tal = L.readTalents(false)   -- a character without talent points (below level 10) is still sent
    local glyphs = L.readGlyphs()
    o.tries, s.ownDue = 0, nil
    local r = deliver(s, o, "player", UnitGUID("player"), rows, tal, glyphs, now)
    if r == "sent" then s.c.ownSent = s.c.ownSent + 1 end
end

---------------------------------------------------------------------------------------------------- inspect queue

local function removeEntry(s, guid)
    s.entries[guid] = nil
    for i = #s.order, 1, -1 do
        if s.order[i] == guid then table.remove(s.order, i) end
    end
end

local function syncRoster(s, now)
    local list = WowLogsEnrich.Roster.list()
    local present_ = {}
    local me = UnitGUID("player")
    for i = 1, #list do
        local g = list[i].guid
        present_[g] = true
        if g ~= me and not s.entries[g] then
            s.entries[g] = { guid = g, nextAt = 0, backoffUntil = 0, fails = 0, seen = false, captured = false, pull = -1,
                gearTries = 0, talTries = 0, force = true }
            s.order[#s.order + 1] = g
        end
    end
    -- the purge is unconditional: a member that is gone must not keep being picked
    for g in pairs(s.entries) do
        if not present_[g] then
            s.c.left = s.c.left + 1
            removeEntry(s, g)
        end
    end
    s.rosterAt = now
    s.unresolved = WowLogsEnrich.Roster.expected() - #list
    if s.unresolved < 0 then s.unresolved = 0 end
end

local function clearIfOurs(s, p)
    -- ClearInspectPlayer only for an inspect that is ours and that nobody else touched meanwhile
    if p and p.ours and s.foreignAt < p.at and not bufferInUse() and type(ClearInspectPlayer) == "function" then
        ClearInspectPlayer()
    end
end

local function abortPending(s, counter)
    local p = s.pending
    if not p then return end
    s.pending = nil
    if counter then s.c[counter] = s.c[counter] + 1 end
    clearIfOurs(s, p)
end

-- A failed try (the read never arrived): wait 2^fails seconds, at most BACKOFF_MAX. There is no give-up.
local function failTry(s, e, now)
    e.seen = true
    e.fails = e.fails + 1
    local wait = 2 ^ e.fails
    if wait > L.BACKOFF_MAX then wait = L.BACKOFF_MAX end
    e.backoffUntil = now + wait
    e.nextAt = e.backoffUntil
end

local function startInspect(s, e, unit, now)
    s.ours = true
    local ok = pcall(NotifyInspect, unit)
    s.ours = false
    if not ok then
        failTry(s, e, now)
        return false
    end
    s.pending = { guid = e.guid, unit = unit, at = now, ours = true }
    s.lastInspectAt = now
    s.c.inspects = s.c.inspects + 1
    return true
end

local function reachable(unit)
    return UnitExists(unit) and UnitIsVisible(unit) and UnitIsConnected(unit)
        and not UnitCanAttack("player", unit) and not UnitCanAttack(unit, "player")
        and CanInspect(unit) and UnitClass(unit) ~= nil and CheckInteractDistance(unit, 4)
end

-- Candidate order: never captured, then not captured for this pull while a boss is active, then whoever is due
-- (smallest due time first). reachable() runs last because it is the expensive test.
local function pickTarget(s, now)
    local list = WowLogsEnrich.Roster.list()
    local unitOf = {}
    for i = 1, #list do unitOf[list[i].guid] = list[i].unit end
    local function usable(e)
        local unit = unitOf[e.guid]
        if not unit then return nil end
        if reachable(unit) then return unit end
        s.c.outOfRange = s.c.outOfRange + 1
        return nil
    end
    for i = 1, #s.order do
        local e = s.entries[s.order[i]]
        if e and not e.seen and e.backoffUntil <= now then
            local unit = usable(e)
            if unit then return e, unit end
        end
    end
    if bossActive() then
        for i = 1, #s.order do
            local e = s.entries[s.order[i]]
            if e and e.pull ~= s.pull and e.backoffUntil <= now then
                local unit = usable(e)
                if unit then return e, unit end
            end
        end
    end
    local best, bestUnit
    for i = 1, #s.order do
        local e = s.entries[s.order[i]]
        if e and e.nextAt <= now and e.backoffUntil <= now and (not best or e.nextAt < best.nextAt) then
            local unit = usable(e)
            if unit then best, bestUnit = e, unit end
        end
    end
    return best, bestUnit
end

function L.step(now)
    local s = S
    if not s or not s.running or not s.inInst then return end
    if s.rosterDue and now >= s.rosterDue then
        s.rosterDue = nil
        syncRoster(s, now)
    elseif s.unresolved > 0 and now - s.rosterAt >= L.ROSTER_REFRESH_SEC then
        syncRoster(s, now)
    end
    if s.sweepAt and now >= s.sweepAt then
        s.sweepAt = now + L.OWN_SWEEP_SEC
        s.ownDue = s.ownDue or now
    end
    local p = s.pending
    if p then
        if p.readAt then
            -- the event arrived; the gear read is due FLIP_DELAY (then SETTLE_SEC) later. The 5 s timeout is for
            -- the event, so it does not run here; a wait that somehow outlives its own plan is dropped.
            if now >= p.readAt then
                L.finishInspect(s, p, now)
            elseif now - p.evAt > L.TIMEOUT then
                local e = s.entries[p.guid]
                abortPending(s, "timeouts")
                if e then failTry(s, e, now) end
            end
            return
        end
        if now - p.at > L.TIMEOUT then
            local e = s.entries[p.guid]
            abortPending(s, "timeouts")
            if e then failTry(s, e, now) end
        end
        return
    end
    if s.ownDue and now >= s.ownDue then
        readOwn(s, now)
        return
    end
    if now - s.lastInspectAt < L.MIN_GAP then return end
    if bufferInUse() then
        s.c.uiBlocked = s.c.uiBlocked + 1
        return
    end
    local e, unit = pickTarget(s, now)
    if e then startInspect(s, e, unit, now) end
end

-- INSPECT_TALENT_READY: ours when a pending inspect of ours is waiting, someone else's otherwise. For ours the
-- talents are read now and the gear read is scheduled FLIP_DELAY out (finishInspect, run by the tick).
local function onInspectReady(s, now)
    local p = s.pending
    if not p then
        s.foreignAt = now
        return
    end
    if p.readAt then return end     -- a second event while our gear read is scheduled: nothing new to read
    if s.foreignAt >= p.at then
        abortPending(s, "foreignAborts")
        return
    end
    local e = s.entries[p.guid]
    if not e then
        abortPending(s, nil)
        return
    end
    if UnitGUID(p.unit) ~= p.guid then      -- the token now points at someone else (roster moved)
        abortPending(s, "left")
        e.nextAt = now + L.RETRY_SEC
        return
    end
    e.seen = true     -- a first read happened: from here on the member is scheduled, no longer 'never captured'
    p.tal = L.readTalents(true)
    p.evAt, p.readAt = now, now + L.FLIP_DELAY
end

-- The delayed gear read of an inspect whose event arrived (see onInspectReady). The buffer is only trusted while
-- the inspect is still pending (a foreign NotifyInspect, zone-in or stop would have dropped it) and the token still
-- points at the same player.
function L.finishInspect(s, p, now)
    local e = s.entries[p.guid]
    if not e then
        abortPending(s, nil)
        return
    end
    if UnitGUID(p.unit) ~= p.guid then
        abortPending(s, "left")
        e.nextAt = now + L.RETRY_SEC
        return
    end
    local rows, missing = L.readGearPartial(p.unit)
    -- a read that still lacks items gets one more look, SETTLE_SEC later; the fuller of the two reads is used
    if (missing > 0 or #rows == 0) and not p.settled then
        p.settled, p.rows, p.missing = true, rows, missing
        p.readAt = now + L.SETTLE_SEC
        s.c.settleLooks = s.c.settleLooks + 1
        return
    end
    if p.settled and p.rows and #p.rows > #rows then rows, missing = p.rows, p.missing end
    local tal = p.tal
    local level = UnitLevel(p.unit) or 0
    local interval = bossActive() and L.RESCAN_BOSS_SEC or L.RESCAN_NOBOSS_SEC

    -- no gear at all: never replaces what was sent; asked again a couple of times, then left until the next scan
    if #rows == 0 then
        s.c.emptyGear = s.c.emptyGear + 1
        e.gearTries = e.gearTries + 1
        abortPending(s, nil)
        if e.gearTries <= L.GEAR_RETRY_MAX then
            e.nextAt = now + L.RETRY_SEC
            s.c.retries = s.c.retries + 1
        else
            e.gearTries, e.nextAt = 0, now + interval
        end
        return
    end
    local retry = false
    if missing > 0 then
        s.c.incompleteItems = s.c.incompleteItems + 1
        if e.gearTries < L.GEAR_RETRY_MAX then e.gearTries, retry = e.gearTries + 1, true end
    end
    if not tal and level >= 10 then
        s.c.noTalents = s.c.noTalents + 1
        if e.talTries < L.TALENT_RETRY_MAX then e.talTries, retry = e.talTries + 1, true end
    end
    if retry then
        abortPending(s, nil)
        e.nextAt = now + L.RETRY_SEC
        s.c.retries = s.c.retries + 1
        return
    end
    if missing > 0 then s.c.partialSent = s.c.partialSent + 1 end
    local unit, guid = p.unit, p.guid
    deliver(s, e, unit, guid, rows, tal, nil, now)
    abortPending(s, nil)       -- also ClearInspectPlayer (ours, untouched)
    e.fails, e.gearTries, e.talTries, e.backoffUntil = 0, 0, 0, 0
    e.captured, e.pull = true, s.pull
    e.nextAt = now + interval
end

---------------------------------------------------------------------------------------------------- wiring

local function zoneIn(s, now)
    s.inInst = WowLogsEnrich.Roster.inGroupInstance()
    abortPending(s, nil)
    s.entries, s.order = {}, {}
    s.own.hash, s.own.sentAt, s.own.force, s.own.tries = nil, nil, true, 0
    if s.inInst then
        syncRoster(s, now)
        s.ownDue = now + L.ZONE_DELAY_SEC
        s.sweepAt = now + L.OWN_SWEEP_SEC
    else
        s.ownDue, s.sweepAt, s.rosterDue = nil, nil, nil
    end
    L.refreshTimer()
end

local function rosterEvent(s, now)
    if s.inInst and not s.rosterDue then s.rosterDue = now + L.ROSTER_DEBOUNCE_SEC end
end

local function ownEvent(s, now)
    if s.inInst then s.ownDue = now + L.OWN_DEBOUNCE_SEC end
end

local handlers = {
    PLAYER_ENTERING_WORLD = function(s, now) zoneIn(s, now) end,
    ZONE_CHANGED_NEW_AREA = function(s, now)
        local inst = WowLogsEnrich.Roster.inGroupInstance()
        if inst ~= s.inInst then zoneIn(s, now) end
    end,
    RAID_ROSTER_UPDATE = rosterEvent,
    PARTY_MEMBERS_CHANGED = rosterEvent,
    PLAYER_EQUIPMENT_CHANGED = ownEvent,
    PLAYER_TALENT_UPDATE = ownEvent,
    ACTIVE_TALENT_GROUP_CHANGED = ownEvent,
    GLYPH_ADDED = ownEvent,
    GLYPH_REMOVED = ownEvent,
    GLYPH_UPDATED = ownEvent,
    INSPECT_TALENT_READY = onInspectReady,
    PLAYER_REGEN_DISABLED = function(s) s.pull = s.pull + 1 end,   -- a new pull: members are read again while a boss is active
}

local function onEvent(_, event)
    local s = S
    if not s or not s.running then return end
    local h = handlers[event]
    if h then guarded(event, h, s, GetTime()) end
end

local function onUpdate(_, elapsed)
    local s = S
    s.acc = s.acc + elapsed
    if s.acc < L.TICK_SEC then return end
    s.acc = 0
    guarded("tick", L.step, GetTime())
end

-- The OnUpdate exists only while we are inside a raid or party instance.
function L.refreshTimer()
    local s = S
    if not s or not s.frame then return end
    if s.running and s.inInst and not s.timerOn then
        s.timerOn, s.acc = true, 0
        s.frame:SetScript("OnUpdate", onUpdate)
    elseif (not s.running or not s.inInst) and s.timerOn then
        s.timerOn = false
        s.frame:SetScript("OnUpdate", nil)
    end
end

-- Post-hook: an inspect that is not ours (the player's own, or another addon's) is noted, and a read of ours
-- that is in flight is thrown away. Installed once, when the module first starts; a no-op unless running.
local function installHook()
    if hooked or type(hooksecurefunc) ~= "function" or type(_G.NotifyInspect) ~= "function" then return end
    hooked = true
    hooksecurefunc("NotifyInspect", function()
        local s = S
        if not s or not s.running or s.ours then return end
        s.foreignAt = GetTime()
        if s.pending then abortPending(s, "foreignAborts") end
    end)
end

function L.start()
    local s = st()
    if s.running then return false end
    s.running = true
    if not s.frame then
        s.frame = CreateFrame("Frame")
        s.frame:SetScript("OnEvent", onEvent)
    end
    for i = 1, #EVENTS do
        local ev = EVENTS[i]
        guarded("register " .. ev, function() s.frame:RegisterEvent(ev) end)
    end
    guarded("hook", installHook)
    guarded("zone", zoneIn, s, GetTime())
    return true
end

function L.stop()
    local s = S
    if not s or not s.running then return false end
    abortPending(s, nil)
    s.running, s.inInst = false, false
    s.entries, s.order, s.rosterDue, s.sweepAt, s.ownDue = {}, {}, nil, nil, nil
    if s.frame then
        for i = 1, #EVENTS do
            local ev = EVENTS[i]
            guarded("unregister " .. ev, function() s.frame:UnregisterEvent(ev) end)
        end
    end
    L.refreshTimer()
    return true
end

function L.isRunning() return S ~= nil and S.running end

-- L.reset(): stop and forget everything including counters (tests).
function L.reset()
    L.stop()
    S = nil
    hooked = false   -- tests only: a fresh fake client has a fresh NotifyInspect to hook
end

function L.stats()
    local s = st()
    local out = { running = s.running, inInstance = s.inInst, lastError = s.lastError, pending = s.pending ~= nil,
        tracked = #s.order, hooked = hooked, unresolved = s.unresolved }
    for k, v in pairs(s.c) do out[k] = v end
    return out
end
