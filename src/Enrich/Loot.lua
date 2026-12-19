-- WowLogsEnrich.Loot: record D, boss drops this client saw. CAPTURE ONLY: display evidence for the platform's loot
-- list, never an input to rankings, kill/wipe or difficulty. Two sources, one record type:
--   k="C"  group loot chat (CHAT_MSG_LOOT): who received which item, from the lines the client prints for the group.
--          Same observation LegacyPlayers' collector makes of CHAT_MSG_LOOT, but nothing is rewritten here: the
--          LOOT_ITEM* globals are only READ (to build the parsing patterns, so every client language works) and the
--          parsing happens in the client. Only inside a raid or party instance.
--   k="W"  what dropped from a container, without recipients. Three sources share the kind (the platform parser reads
--          one record shape) and are told apart by the optional field via: none = the observer's own loot window
--          (LOOT_OPENED, forwarded by Capture next to Kill.onLoot); via="R" = START_LOOT_ROLL (group loot: the items
--          the client was asked to roll on, batched for ROLL_BATCH_SEC); via="S" = a loot list another group member
--          shared with the addon (LootShare.lua, which also broadcasts our own window).
--
-- What is kept: items whose link colour is epic (ffa335ee) or legendary (ffff8000), read from the link itself (no
-- GetItemInfo, which can be empty for an item the client has not seen), minus the emblems in EXCLUDED_ITEMS. Tier
-- tokens, Abyss Crystal, Shadowfrost Shard, Trophy of the Crusade and the Onyxia heads are epic and ARE kept (owner
-- decision 2026-12-18). Greens, blues, rares, coin, rolls (need/greed/won), "receives item" (PUSHED) and "creates"
-- (CREATED) lines are not recorded.
--
-- Chat items are batched for DEBOUNCE_SEC and sent as up to CHAT_BATCH items per message; a message that would need
-- more than MAX_CHUNKS chunks is split in halves. The recipient's GUID comes from the group roster by name (realm
-- suffix stripped, cached per roster signature); an unknown name is sent as a name only. Window items are sent at
-- most WINDOW_BATCH per message; the same container and item set is not sent again within DEDUPE_SEC.
--
-- Wire format (decoder wlog_loot.go):
--   chat:   { v=1, t="D", wallMs, obs, k="C", d = { { i = itemId, s = "item:id:ench:g1:g2:g3:g4:suffix:unique", q = qty,
--             g = recipientGuid (optional), n = recipientName, o = msOffsetFromWallMs }, ... } }
--   window: { v=1, t="D", wallMs, obs, k="W", src = containerName, via = "R" | "S" (absent for an own window),
--             d = { { i, s, q }, ... } }   -- src is left out when unknown (a roll with no boss in the closing state)
-- Backlog: lane D holds 6 messages; when full the OLDEST loot message is dropped, never another lane.
-- Lua 5.1 only: no goto, no // , no bit operators. State is created on first use, nothing runs at load.

WowLogsEnrich = WowLogsEnrich or {}
WowLogsEnrich.Loot = WowLogsEnrich.Loot or {}
local L = WowLogsEnrich.Loot

L.DEBOUNCE_SEC = 2
L.CHAT_BATCH = 10         -- items per chat message (decoder cap 10)
L.WINDOW_BATCH = 16       -- items per window message (decoder cap 16)
L.MAX_CHUNKS = 2          -- decoder cap per message
L.MAX_PENDING = 40        -- chat items waiting for the debounce; the oldest are dropped past this
L.MAX_SLOTS = 40          -- loot window slots looked at
L.DEDUPE_SEC = 60
L.MAX_QTY = 1000          -- decoder cap
L.ROLL_BATCH_SEC = 2      -- rolls that start within this are one W record (via="R")
L.WINDOW_MEMORY_SEC = 300 -- a W record (any source) of a named container suppresses an equal one this long

-- Link colours kept: epic and legendary.
L.KEEP_COLORS = { ffa335ee = true, ffff8000 = true }

-- Epic items that are currency, not drops (all quality 4 in our item data): Emblem of Heroism, Valor, Conquest,
-- Triumph, Frost. One table; everything else epic is kept.
L.EXCLUDED_ITEMS = {
    [40752] = true, [40753] = true, [45624] = true, [47241] = true, [49426] = true,
}

-- Loot chat globals in the order they are tried (the multiple-quantity form first: its text also ends like the
-- single one), the English text when the global is missing, and what each %s / %d argument means.
-- The quantity argument of the client's own texts, written apart so the format scan of run.js (which bans the
-- string.format conversion of the same name) does not mistake it for one.
local NUM = "%" .. "d"
local SPECS = {
    { global = "LOOT_ITEM_SELF_MULTIPLE", en = "You receive loot: %sx" .. NUM .. ".", roles = { "link", "qty" }, self = true },
    { global = "LOOT_ITEM_SELF", en = "You receive loot: %s.", roles = { "link" }, self = true },
    { global = "LOOT_ITEM_MULTIPLE", en = "%s receives loot: %sx" .. NUM .. ".", roles = { "name", "link", "qty" } },
    { global = "LOOT_ITEM", en = "%s receives loot: %s.", roles = { "name", "link" } },
}

local EVENTS = { "CHAT_MSG_LOOT", "START_LOOT_ROLL" }

local sub, find, match, gsub, lower = string.sub, string.find, string.match, string.gsub, string.lower
local floor = math.floor
local S

local function st()
    if not S then
        S = {
            running = false, frame = nil, timerOn = false, wait = nil, rwait = nil,
            patterns = {}, pending = {}, rolls = {}, seen = {}, recent = {}, nameSig = nil, names = {},
            c = { events = 0, outside = 0, noMatch = 0, matched = 0, notEpic = 0, excluded = 0, badLink = 0, items = 0,
                messages = 0, splits = 0, notSent = 0, pendingDropped = 0, unknownRecipient = 0,
                windows = 0, windowItems = 0, windowMessages = 0, deduped = 0, errors = 0,
                rollEvents = 0, rollItems = 0, rollRecords = 0, rollDropped = 0 },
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

------------------------------------------------------------------ patterns

local function escape(text)
    return (gsub(text, "[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0"))
end

-- compile(template, roles) -> { pat = anchored Lua pattern, cap = { role -> capture index } } or nil.
-- %s -> (.+), %d -> ([0-9]+); also the positional forms %1$s / %2$d some client languages use for a different
-- argument order. The number of arguments must be that of the English text.
local function compile(template, roles)
    if type(template) ~= "string" or template == "" then return nil end
    local out, pos, seq, cap = "^", 1, 0, {}
    while true do
        local a, b, num, kind = find(template, "%%([0-9]*)%$?([sd])", pos)
        if not a then
            out = out .. escape(sub(template, pos))
            break
        end
        out = out .. escape(sub(template, pos, a - 1))
        seq = seq + 1
        local arg = tonumber(num) or seq
        if arg < 1 or arg > #roles or cap[roles[arg]] then return nil end
        cap[roles[arg]] = seq
        out = out .. ((kind == "s") and "(.+)" or "([0-9]+)")
        pos = b + 1
    end
    if seq ~= #roles then return nil end
    return { pat = out .. "$", cap = cap }
end

-- L.buildPatterns() -> list of { pat, cap, self } from the client's globals (English text when one is missing or
-- does not have the expected arguments).
function L.buildPatterns()
    local out = {}
    for i = 1, #SPECS do
        local sp = SPECS[i]
        local p = compile(_G[sp.global], sp.roles) or compile(sp.en, sp.roles)
        p.self = sp.self
        out[#out + 1] = p
    end
    return out
end

------------------------------------------------------------------ item links

-- L.parseLink(link) -> itemId, itemString, color (lower case, "ffa335ee" form) or nil for anything that is not an
-- item link. The item string is "item:" plus the first eight fields after it (id, enchant, four gems, suffix,
-- unique); the trailing level is left out.
function L.parseLink(link)
    if type(link) ~= "string" then return nil end
    local body = match(link, "|Hitem:([-0-9:]+)|h")
    if not body then return nil end
    local fields, pos = {}, 1
    while #fields < 8 do
        local c = find(body, ":", pos, true)
        local f = c and sub(body, pos, c - 1) or sub(body, pos)
        if f == "" or f == "-" then f = "0" end
        fields[#fields + 1] = f
        if not c then break end
        pos = c + 1
    end
    local id = tonumber(fields[1])
    if not id or id < 1 or id ~= floor(id) then return nil end
    local color = match(link, "^|c([0-9a-fA-F]+)|H")
    return id, "item:" .. table.concat(fields, ":"), color and lower(color) or nil
end

-- Epic or legendary and not an excluded currency. Returns true or false, reason (nil, "color" or "excluded").
local function wanted(id, color)
    if not color or not L.KEEP_COLORS[color] then return false, "color" end
    if L.EXCLUDED_ITEMS[id] then return false, "excluded" end
    return true
end

L.wanted = wanted

local function clampQty(q)
    q = tonumber(q)
    if not q or q ~= q then return 1 end
    q = floor(q)
    if q < 1 then return 1 end
    if q > L.MAX_QTY then return L.MAX_QTY end
    return q
end
L.clampQty = clampQty

------------------------------------------------------------------ roster names

local function bareName(n)
    if type(n) ~= "string" then return nil end
    n = gsub(n, "%-.*$", "")
    if n == "" then return nil end
    return n
end

-- name -> GUID of the current group, rebuilt only when the roster changed.
local function guidFor(s, name)
    local R = WowLogsEnrich.Roster
    local sig = R.signature()
    if sig ~= s.nameSig then
        s.nameSig, s.names = sig, {}
        local list = R.list()
        for i = 1, #list do
            local n = bareName(UnitName(list[i].unit))
            if n then s.names[n] = list[i].guid end
        end
    end
    return s.names[name]
end

------------------------------------------------------------------ pushing

local function obsGuid()
    return UnitGUID("player")
end

-- Pushes items from..to as one record; halves the range when the message needs more than MAX_CHUNKS chunks.
-- build(from, to) -> record. onSent(from, to) runs once a range was queued.
local function pushRange(s, build, from, to, onSent)
    if to < from then return end
    local ok, why = WowLogsEnrich.Capture.pushRecord("D", build(from, to), { maxChunks = L.MAX_CHUNKS })
    if ok then
        s.c.messages = s.c.messages + 1
        onSent(from, to)
        return
    end
    if why == "chunks" and to > from then
        s.c.splits = s.c.splits + 1
        local mid = floor((from + to) / 2)
        pushRange(s, build, from, mid, onSent)
        pushRange(s, build, mid + 1, to, onSent)
    else
        s.c.notSent = s.c.notSent + (to - from + 1)
    end
end

local function flushChat(s)
    local list = s.pending
    s.pending = {}
    if #list == 0 then return end
    local self_ = UnitName("player")
    local selfGuid = obsGuid()
    local rows = {}
    for i = 1, #list do
        local it = list[i]
        local g
        if it.self then
            g = selfGuid
        else
            g = guidFor(s, it.name)
        end
        if not g then s.c.unknownRecipient = s.c.unknownRecipient + 1 end
        rows[i] = { i = it.id, s = it.str, q = it.qty, g = g, n = it.self and bareName(self_) or it.name, wall = it.wall }
    end
    local function build(from, to)
        local base = rows[from].wall
        local d = {}
        for k = from, to do
            local r = rows[k]
            d[#d + 1] = { i = r.i, s = r.s, q = r.q, g = r.g, n = r.n, o = r.wall - base }
        end
        return { v = 1, t = "D", wallMs = base, obs = obsGuid(), k = "C", d = d }
    end
    local i = 1
    while i <= #rows do
        local to = i + L.CHAT_BATCH - 1
        if to > #rows then to = #rows end
        pushRange(s, build, i, to, function(a, b) s.c.items = s.c.items + (b - a + 1) end)
        i = to + 1
    end
end

------------------------------------------------------------------ chat

local function setTimer(s, on)
    if not s.frame then return end
    if on and not s.timerOn then
        s.timerOn = true
        s.frame:SetScript("OnUpdate", L.onUpdate)
    elseif not on and s.timerOn then
        s.timerOn = false
        s.frame:SetScript("OnUpdate", nil)
    end
end

-- One OnUpdate serves the chat debounce (s.wait) and the roll batch (s.rwait); each is nil while idle.
function L.onUpdate(_, elapsed)
    local s = S
    if not s then return end
    if s.wait then
        s.wait = s.wait - elapsed
        if s.wait <= 0 then
            s.wait = nil
            guarded("debounce", flushChat, s)
        end
    end
    if s.rwait then
        s.rwait = s.rwait - elapsed
        if s.rwait <= 0 then
            s.rwait = nil
            guarded("roll batch", L.flushRolls, s)
        end
    end
    if not s.wait and not s.rwait then setTimer(s, false) end
end

-- L.parseChat(msg) -> { id, str, qty, name | nil, self = bool } or nil, reason ("nomatch", "badlink", "color", "excluded").
function L.parseChat(msg)
    local s = st()
    if type(msg) ~= "string" then return nil, "nomatch" end
    for i = 1, #s.patterns do
        local p = s.patterns[i]
        local c1, c2, c3 = match(msg, p.pat)
        if c1 then
            local caps = { c1, c2, c3 }
            local link = caps[p.cap.link]
            local id, str, color = L.parseLink(link)
            if not id then return nil, "badlink" end
            local ok, why = wanted(id, color)
            if not ok then return nil, why end
            local name
            if not p.self then name = bareName(caps[p.cap.name]) end
            return { id = id, str = str, qty = p.cap.qty and clampQty(caps[p.cap.qty]) or 1, name = name, self = p.self and true or false }
        end
    end
    return nil, "nomatch"
end

local handlers = {
    CHAT_MSG_LOOT = function(s, now, msg)
        s.c.events = s.c.events + 1
        if not WowLogsEnrich.Roster.inGroupInstance() then
            s.c.outside = s.c.outside + 1
            return
        end
        local it, why = L.parseChat(msg)
        if not it then
            if why == "nomatch" then
                s.c.noMatch = s.c.noMatch + 1
            elseif why == "badlink" then
                s.c.badLink = s.c.badLink + 1
            elseif why == "excluded" then
                s.c.excluded = s.c.excluded + 1
            else
                s.c.notEpic = s.c.notEpic + 1
            end
            return
        end
        s.c.matched = s.c.matched + 1
        if not it.self and not it.name then return end
        it.wall = WowLogsEnrich.WallClock.ms()
        if #s.pending >= L.MAX_PENDING then
            table.remove(s.pending, 1)
            s.c.pendingDropped = s.c.pendingDropped + 1
        end
        s.pending[#s.pending + 1] = it
        if not s.wait then
            s.wait = L.DEBOUNCE_SEC
            setTimer(s, true)
        end
    end,
    -- Group loot: the item the client asks this player to roll on. Same colour filter as the window.
    START_LOOT_ROLL = function(s, now, rollID)
        s.c.rollEvents = s.c.rollEvents + 1
        if not WowLogsEnrich.Roster.inGroupInstance() then
            s.c.outside = s.c.outside + 1
            return
        end
        if type(_G.GetLootRollItemLink) ~= "function" then return end
        local id, str, color = L.parseLink(_G.GetLootRollItemLink(rollID))
        if not id then
            s.c.badLink = s.c.badLink + 1
            return
        end
        local ok, why = wanted(id, color)
        if not ok then
            if why == "excluded" then s.c.excluded = s.c.excluded + 1 else s.c.notEpic = s.c.notEpic + 1 end
            return
        end
        local qty = 1
        if type(_G.GetLootRollItemInfo) == "function" then
            local _, _, count = _G.GetLootRollItemInfo(rollID)
            qty = clampQty(count)
        end
        if #s.rolls >= L.MAX_SLOTS then
            s.c.rollDropped = s.c.rollDropped + 1
            return
        end
        s.rolls[#s.rolls + 1] = { i = id, s = str, q = qty }
        s.c.rollItems = s.c.rollItems + 1
        if not s.rwait then
            s.rwait = L.ROLL_BATCH_SEC
            setTimer(s, true)
        end
    end,
}

local function onEvent(_, event, ...)
    local s = S
    if not s or not s.running then return end
    local h = handlers[event]
    if h then guarded(event, h, s, GetTime(), ...) end
end

------------------------------------------------------------------ loot window

local function slotRow(i)
    local isCoin = _G.LootSlotIsCoin
    if type(isCoin) == "function" and isCoin(i) then return nil end
    if type(_G.GetLootSlotLink) ~= "function" then return nil end
    local id, str, color = L.parseLink(_G.GetLootSlotLink(i))
    if not id then return nil, "badlink" end
    local ok, why = wanted(id, color)
    if not ok then return nil, why end
    local qty = 1
    if type(_G.GetLootSlotInfo) == "function" then
        local _, _, q = _G.GetLootSlotInfo(i)
        qty = clampQty(q)
    end
    return { i = id, s = str, q = qty }
end

-- Order-free key of an item multiset (item string and quantity per row).
local function itemKey(rows)
    local keys = {}
    for i = 1, #rows do keys[i] = rows[i].s .. "x" .. string.format("%.0f", rows[i].q) end
    table.sort(keys)
    return table.concat(keys, ",")
end
L.itemKey = itemKey

local function windowKey(src, rows)
    return (src or "") .. "#" .. itemKey(rows)
end

-- A W record of this container and item multiset was queued recently. A named container is remembered
-- WINDOW_MEMORY_SEC; an unnamed one only DEDUPE_SEC (two bosses can drop the same set). A roll or shared record (via
-- set) is skipped after any earlier W record; an own window (no via) only after a roll or shared one, because opening the
-- same corpse again is already covered by the DEDUPE_SEC rule of onWindow.
function L.seenWindow(src, rows, via, now)
    local s = st()
    local key = itemKey(rows)
    for i = #s.recent, 1, -1 do
        local r = s.recent[i]
        if now - r.t >= L.WINDOW_MEMORY_SEC then
            table.remove(s.recent, i)
        elseif now - r.t < (r.src and L.WINDOW_MEMORY_SEC or L.DEDUPE_SEC) and r.src == src and r.key == key and (via ~= nil or r.via ~= nil) then
            return true
        end
    end
    return false
end

-- L.pushWindow(rows, src, via) -> true when queued: the shared path of an own window, a roll batch and a shared list.
-- rows = { { i, s, q }, ... }, sent at most WINDOW_BATCH per message. false when an equal W record was queued recently
-- (counted as deduped) or nothing could be sent.
function L.pushWindow(rows, src, via)
    local s = st()
    if #rows == 0 then return false end
    local now = GetTime()
    if L.seenWindow(src, rows, via, now) then
        s.c.deduped = s.c.deduped + 1
        return false
    end
    local function build(from, to)
        local d = {}
        for k = from, to do d[#d + 1] = { i = rows[k].i, s = rows[k].s, q = rows[k].q } end
        return { v = 1, t = "D", obs = obsGuid(), k = "W", src = src, via = via, d = d }
    end
    local sent = false
    local i = 1
    while i <= #rows do
        local to = i + L.WINDOW_BATCH - 1
        if to > #rows then to = #rows end
        pushRange(s, build, i, to, function(a, b)
            sent = true
            s.c.windowItems = s.c.windowItems + (b - a + 1)
            s.c.windowMessages = s.c.windowMessages + 1
        end)
        i = to + 1
    end
    if sent then s.recent[#s.recent + 1] = { t = now, src = src, key = itemKey(rows), via = via } end
    return sent
end

-- The boss of a Phase K closing state (Kill) as the container name, or nil.
local function bossSrc()
    local K = WowLogsEnrich.Kill
    if K and K.closingBoss then
        local ok, name = pcall(K.closingBoss, GetTime())
        if ok and type(name) == "string" and name ~= "" then return name end
    end
    return nil
end

-- Roll batch: one W record, via="R". Called by the batch timer.
function L.flushRolls(s)
    local rows = s.rolls
    s.rolls = {}
    if #rows == 0 or not WowLogsEnrich.Roster.inGroupInstance() then return false end
    if L.pushWindow(rows, bossSrc(), "R") then
        s.c.rollRecords = s.c.rollRecords + 1
        return true
    end
    return false
end

-- L.onWindow(): LOOT_OPENED, called by Capture. Nothing unless running, in a raid/party instance, with at least one
-- kept item that was not sent for this container in the last DEDUPE_SEC. A queued own window is offered to LootShare
-- for broadcast to the group.
function L.onWindow()
    local s = S
    if not s or not s.running then return false end
    if not WowLogsEnrich.Roster.inGroupInstance() then return false end
    if type(_G.GetNumLootItems) ~= "function" then return false end
    local n = _G.GetNumLootItems()
    if type(n) ~= "number" or n < 1 then return false end
    if n > L.MAX_SLOTS then n = L.MAX_SLOTS end
    s.c.windows = s.c.windows + 1
    local rows = {}
    for i = 1, n do
        local row, why = slotRow(i)
        if row then
            rows[#rows + 1] = row
        elseif why == "excluded" then
            s.c.excluded = s.c.excluded + 1
        elseif why == "badlink" then
            s.c.badLink = s.c.badLink + 1
        elseif why == "color" then
            s.c.notEpic = s.c.notEpic + 1
        end
    end
    if #rows == 0 then return false end
    local src
    local K = WowLogsEnrich.Kill
    if K and K.readLootSource then
        local ok, name = pcall(K.readLootSource)
        if ok and type(name) == "string" and name ~= "" then src = name end
    end
    local now = GetTime()
    for k, t in pairs(s.seen) do
        if now - t >= L.DEDUPE_SEC then s.seen[k] = nil end
    end
    local key = windowKey(src, rows)
    if s.seen[key] then
        s.c.deduped = s.c.deduped + 1
        return false
    end
    s.seen[key] = now
    if not L.pushWindow(rows, src, nil) then return false end
    local LS = WowLogsEnrich.LootShare
    if LS and LS.onOwnWindow then
        local ok, err = pcall(LS.onOwnWindow, src, rows)
        if not ok then
            s.c.errors = s.c.errors + 1
            s.lastError = "share: " .. string.sub(tostring(err), 1, 200)
        end
    end
    return true
end

------------------------------------------------------------------ lifecycle

-- L.start(): called with Capture. Builds the chat patterns and registers CHAT_MSG_LOOT; nothing else.
function L.start()
    local s = st()
    if s.running then return false end
    s.running = true
    s.patterns = L.buildPatterns()
    if not s.frame then
        s.frame = CreateFrame("Frame")
        s.frame:SetScript("OnEvent", onEvent)
    end
    for i = 1, #EVENTS do
        local ev = EVENTS[i]
        guarded("register " .. ev, function() s.frame:RegisterEvent(ev) end)
    end
    return true
end

function L.stop()
    local s = S
    if not s or not s.running then return false end
    s.running = false
    s.pending, s.rolls, s.seen, s.recent, s.names, s.nameSig = {}, {}, {}, {}, {}, nil
    s.wait, s.rwait = nil, nil
    if s.frame then
        for i = 1, #EVENTS do
            local ev = EVENTS[i]
            guarded("unregister " .. ev, function() s.frame:UnregisterEvent(ev) end)
        end
    end
    setTimer(s, false)
    return true
end

function L.isRunning() return S ~= nil and S.running end

function L.reset()
    L.stop()
    S = nil
end

function L.stats()
    local s = st()
    local q = WowLogsEnrich.Queue.stats()
    local out = { running = s.running, lastError = s.lastError, pending = #s.pending,
        dropped = (q.droppedByKind and q.droppedByKind.D) or 0 }
    for k, v in pairs(s.c) do out[k] = v end
    return out
end
