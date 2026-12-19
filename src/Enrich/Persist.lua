-- WowLogsEnrich.Persist: keeps the waiting boss results (lane E) and boss drops (lane D) through a disconnect, a
-- reload or a relog. Owner decision 2026-12-19. Evidence: a momentary disconnect after Faction Champions in a real
-- 25-man ToC log wiped the in-memory queue, and that boss's drops were lost.
--
--   * Only lanes E and D are saved. L, G, H, P, N and C are cheap to rebuild or worthless later and never persisted.
--   * Saved at PLAYER_LEAVING_WORLD and PLAYER_LOGOUT (the client writes saved variables at logout or reload) into
--     the per-character table WowLogsAddonCharDB.pending (## SavedVariablesPerCharacter in the .toc):
--       { v = 1, guid = <character GUID>, savedAt = time(), msgs = { { k = "E"|"D", age = <seconds>, idx = <n>,
--         c = { <chunk>, ... } }, ... } }
--     savedAt is the PC wall clock (GetTime does not survive a client restart); age is how old the message was in
--     GetTime seconds at save time. Chunks are the encoded strings as queued, so the message id is unchanged.
--     Nothing queued (or enrichment off / stood down): the entry is removed.
--   * Restored once per Lua session, at the first PLAYER_ENTERING_WORLD after the module starts, and only for the same
--     character GUID. A message is kept while age + (time() - savedAt) is within its lane's ttl (Queue.LANES);
--     older ones and malformed ones are dropped. The entry is cleared after the restore.
--   * A partly sent message resumes at its first unsent chunk when the save is at most RESUME_SEC old (still well
--     inside the decoder's 10-minute window for one message); after that the whole message is sent again from chunk 1
--     (the decoder tolerates duplicate chunks).
-- Lua 5.1 only: no goto, no // , no bit operators. State is created on first use, nothing runs at load.

WowLogsEnrich = WowLogsEnrich or {}
WowLogsEnrich.Persist = WowLogsEnrich.Persist or {}
local P = WowLogsEnrich.Persist

P.KINDS = { "E", "D" }
P.RESUME_SEC = 120
P.MAX_MESSAGES = 16         -- sanity cap on a restored list (lane caps are 8 and 6)
P.MAX_CHUNKS = 8
P.MAX_CHUNK_LEN = 1100

local EVENTS = { "PLAYER_ENTERING_WORLD", "PLAYER_LEAVING_WORLD", "PLAYER_LOGOUT" }
local sub = string.sub
local S

local function st()
    if not S then S = { started = false, restoredOnce = false, c = { saved = 0, cleared = 0, restored = 0, droppedTtl = 0, droppedBad = 0, otherChar = 0, errors = 0 } } end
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

local function wall()
    return time()
end

local function db(create)
    local d = _G.WowLogsAddonCharDB
    if type(d) ~= "table" then
        if not create then return nil end
        d = {}
        _G.WowLogsAddonCharDB = d
    end
    return d
end

-- P.save(): writes lanes E and D (or removes the entry when there is nothing to keep).
function P.save()
    local s = S
    if not s or not s.started then return false end
    local Q = WowLogsEnrich.Queue
    local list = Q.export(P.KINDS, GetTime())
    if #list == 0 then
        local d = db(false)
        if d and d.pending ~= nil then
            d.pending = nil
            s.c.cleared = s.c.cleared + 1
        end
        return false
    end
    local msgs = {}
    for i = 1, #list do
        local m = list[i]
        local c = {}
        for j = 1, #m.chunks do c[j] = m.chunks[j] end
        msgs[i] = { k = m.kind, age = m.age, idx = m.idx, c = c }
    end
    db(true).pending = { v = 1, guid = UnitGUID("player"), savedAt = wall(), msgs = msgs }
    s.c.saved = s.c.saved + 1
    return true
end

local function validMessage(m)
    if type(m) ~= "table" or (m.k ~= "E" and m.k ~= "D") then return false end
    if type(m.age) ~= "number" or type(m.c) ~= "table" then return false end
    local n = #m.c
    if n < 1 or n > P.MAX_CHUNKS then return false end
    local prefix = WowLogsEnrich.Relay and WowLogsEnrich.Relay.PREFIX or "[[WLOG_"
    for i = 1, n do
        local c = m.c[i]
        if type(c) ~= "string" or #c > P.MAX_CHUNK_LEN or sub(c, 1, #prefix) ~= prefix then return false end
    end
    return true
end

-- P.restore() -> number of messages queued. Clears the saved entry either way.
function P.restore()
    local s = S
    if not s or not s.started then return 0 end
    local d = db(false)
    local p = d and d.pending
    if p == nil then return 0 end
    d.pending = nil
    if type(p) ~= "table" or p.v ~= 1 or type(p.msgs) ~= "table" or type(p.savedAt) ~= "number" then
        s.c.droppedBad = s.c.droppedBad + 1
        return 0
    end
    local g = UnitGUID("player")
    if not g or p.guid ~= g then
        s.c.otherChar = s.c.otherChar + 1
        return 0
    end
    local E = WowLogsEnrich
    local Q, D = E.Queue, E.Drain
    local elapsed = wall() - p.savedAt
    if elapsed < 0 then elapsed = 0 end
    local t = GetTime()
    local n = 0
    for i = 1, #p.msgs do
        if i > P.MAX_MESSAGES then
            s.c.droppedBad = s.c.droppedBad + 1
        else
            local m = p.msgs[i]
            if not validMessage(m) then
                s.c.droppedBad = s.c.droppedBad + 1
            else
                local age = m.age + elapsed
                local lane = Q.LANES[m.k]
                if age > lane.ttl then
                    s.c.droppedTtl = s.c.droppedTtl + 1
                else
                    local idx = (elapsed <= P.RESUME_SEC and type(m.idx) == "number") and m.idx or 1
                    if Q.pushRestored(m.k, m.c, t - age, idx) then
                        n = n + 1
                        -- same bookkeeping as a freshly queued message: batch counter, keepalive, count on the button
                        if D and D.onEnqueue then guarded("restored enqueue", D.onEnqueue, m.k) end
                    end
                end
            end
        end
    end
    s.c.restored = s.c.restored + n
    return n
end

local function onEvent(self, event)
    local s = S
    if not s or not s.started then return end
    if event == "PLAYER_ENTERING_WORLD" then
        if not s.restoredOnce then
            s.restoredOnce = true
            guarded("restore", P.restore)
        end
    else
        guarded("save", P.save)
    end
end

-- P.start(): enrichment on and the relay started. Idempotent.
function P.start()
    local s = st()
    if s.started then return false end
    s.started = true
    if not s.frame then
        s.frame = CreateFrame("Frame")
        s.frame:SetScript("OnEvent", onEvent)
    end
    for i = 1, #EVENTS do s.frame:RegisterEvent(EVENTS[i]) end
    return true
end

-- P.stop(): enrichment off or stood down (the queue is dropped with it), so the saved entry goes too.
function P.stop()
    local s = S
    if not s or not s.started then return false end
    for i = 1, #EVENTS do s.frame:UnregisterEvent(EVENTS[i]) end
    s.started = false
    local d = db(false)
    if d and d.pending ~= nil then d.pending = nil end
    return true
end

function P.reset()
    P.stop()
    S = nil
end

function P.stats()
    local s = st()
    local out = { started = s.started, lastError = s.lastError }
    for k, v in pairs(s.c) do out[k] = v end
    return out
end
