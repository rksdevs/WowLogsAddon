-- WowLogsEnrich.Queue: outbound lanes for encoded messages (the relay in E8.3 drains it one chunk at a time).
--
-- An entry is one whole message: its already-encoded chunk list, the index of the next chunk to send,
-- a kind (lane) and createdAt (GetTime). Lanes, highest priority first:
--   E  FIFO, cap 8, ttl 30 min  (rarest and most valuable)
--   C  FIFO, cap 4, ttl 10 min
--   G  FIFO, cap 4, ttl 30 min  (guild rows of the group; what makes a guild claimable)
--   D  FIFO, cap 6, ttl 30 min  (boss drops from group loot chat / the loot window; a chest is opened once per boss)
--   L  FIFO, cap 40, ttl 30 min (one loadout per player; a newer one for the same GUID replaces an unsent one)
--   H  latest-wins (newer replaces an unsent older one), ttl 60 s (a stale boss HP is useless)
--   N  FIFO, cap 4, ttl 10 min  (pet owner/pet pairs, capture only; rare, a message per pull at most)
--   P  FIFO, cap 4, ttl 2 min   (positions; when full the OLDEST position message goes, never another lane)
-- A lane's overflow only ever drops that lane's own oldest unsent message, so a flood in D, L, G, N or P cannot push
-- E or C out. Later phases add lanes with Queue.defineLane, which ranks them below these.
-- A message that has started (its first chunk landed) is finished before any other is started: the
-- decoder drops a message whose chunks do not all arrive within 10 minutes of log time.
-- Lua 5.1 only: no goto, no // , no bit operators. State is created on first use, nothing runs at load.

WowLogsEnrich = WowLogsEnrich or {}
WowLogsEnrich.Queue = WowLogsEnrich.Queue or {}
local Q = WowLogsEnrich.Queue

Q.LANES = Q.LANES or {
    E = { cap = 8, ttl = 1800 },
    C = { cap = 4, ttl = 600 },
    G = { cap = 4, ttl = 1800 },
    D = { cap = 6, ttl = 1800 },
    L = { cap = 40, ttl = 1800 },
    H = { cap = 1, ttl = 60, latest = true },
    N = { cap = 4, ttl = 600 },
    P = { cap = 4, ttl = 120 },
}
Q.ORDER = Q.ORDER or { "E", "C", "G", "D", "L", "H", "N", "P" }

local state

local function st()
    if not state then
        state = {
            lanes = {},
            current = nil,
            counters = { queued = 0, droppedOverflow = 0, droppedTtl = 0, replaced = 0, landed = 0, messagesLanded = 0, reapplied = 0, droppedStuck = 0 },
            byKind = {}, dropByKind = {},
        }
    end
    return state
end

local function clock()
    if type(GetTime) == "function" then return GetTime() end
    return 0
end

local function dropAt(list, i)
    local e = table.remove(list, i)
    if e then
        e.dead = true
        if state and state.current == e then state.current = nil end
    end
end

-- Q.defineLane(kind, { cap = n, ttl = seconds, latest = bool }): appends a lane below the existing ones.
function Q.defineLane(kind, spec)
    if Q.LANES[kind] then return false end
    Q.LANES[kind] = { cap = spec.cap or 4, ttl = spec.ttl or 600, latest = spec.latest and true or false }
    Q.ORDER[#Q.ORDER + 1] = kind
    return true
end

-- Q.push(kind, chunks [, now [, key]]) -> true, or false for an unknown lane or an empty chunk list.
-- key (optional): an unsent message of the same lane with the same key is replaced by this one.
function Q.push(kind, chunks, now, key)
    local lane = Q.LANES[kind]
    if not lane or type(chunks) ~= "table" or #chunks == 0 then return false end
    local s = st()
    now = now or clock()
    local list = s.lanes[kind]
    if not list then
        list = {}
        s.lanes[kind] = list
    end
    if key ~= nil then
        for i = #list, 1, -1 do
            if list[i].key == key and list[i] ~= s.current then
                dropAt(list, i)
                s.counters.replaced = s.counters.replaced + 1
            end
        end
    end
    while #list >= lane.cap do
        -- the oldest message that has not started; a started one is only dropped when it is the only one
        local at = 1
        if list[1] == s.current and #list > 1 then at = 2 end
        dropAt(list, at)
        s.dropByKind[kind] = (s.dropByKind[kind] or 0) + 1
        if lane.latest then
            s.counters.replaced = s.counters.replaced + 1
        else
            s.counters.droppedOverflow = s.counters.droppedOverflow + 1
        end
    end
    list[#list + 1] = { kind = kind, chunks = chunks, idx = 1, createdAt = now, key = key }
    s.counters.queued = s.counters.queued + 1
    return true
end

-- Q.peek() -> chunkString, entry  (nil when empty). Does not evict: call Q.evict(now) first.
function Q.peek()
    if not state then return nil end
    local cur = state.current
    if cur and not cur.dead then return cur.chunks[cur.idx], cur end
    for i = 1, #Q.ORDER do
        local list = state.lanes[Q.ORDER[i]]
        local e = list and list[1]
        if e then return e.chunks[e.idx], e end
    end
    return nil
end

-- Q.ack([entry]): a chunk landed. Without an argument it is the head chunk; the relay passes the entry whose chunk
-- it actually applied (a higher-priority message may have been queued meanwhile). A finished message leaves the
-- queue; an unfinished one stays current.
function Q.ack(entry)
    local e = entry
    if not e then
        local _, h = Q.peek()
        e = h
    end
    if not e or e.dead then return false end
    local s = state
    s.counters.landed = s.counters.landed + 1
    e.idx = e.idx + 1
    if e.idx > #e.chunks then
        local list = s.lanes[e.kind]
        for i = 1, #list do
            if list[i] == e then
                dropAt(list, i)
                break
            end
        end
        s.current = nil
        s.counters.messagesLanded = s.counters.messagesLanded + 1
        s.byKind[e.kind] = (s.byKind[e.kind] or 0) + 1
    else
        s.current = e
    end
    return true
end

-- Q.dropHead(): drops the whole head message (the relay gives up on a chunk that never lands).
function Q.dropHead()
    local _, e = Q.peek()
    if not e then return false end
    local list = state.lanes[e.kind]
    for i = 1, #list do
        if list[i] == e then
            dropAt(list, i)
            break
        end
    end
    state.current = nil
    state.counters.droppedStuck = state.counters.droppedStuck + 1
    return true
end

function Q.noteReapply()
    local s = st()
    s.counters.reapplied = s.counters.reapplied + 1
end

-- Q.evict(now) -> number dropped for age.
function Q.evict(now)
    if not state then return 0 end
    now = now or clock()
    local n = 0
    for kind, list in pairs(state.lanes) do
        local ttl = Q.LANES[kind].ttl
        local i = 1
        while i <= #list do
            if now - list[i].createdAt > ttl then
                dropAt(list, i)
                state.dropByKind[kind] = (state.dropByKind[kind] or 0) + 1
                n = n + 1
            else
                i = i + 1
            end
        end
    end
    state.counters.droppedTtl = state.counters.droppedTtl + n
    return n
end

-- Q.clear(): drops every queued message (counters stay). Q.reset(): drops everything including counters.
function Q.clear()
    if not state then return end
    for _, list in pairs(state.lanes) do
        for i = #list, 1, -1 do dropAt(list, i) end
    end
    state.current = nil
end

function Q.reset()
    state = nil
end

-- Q.export(kinds, now) -> list of { kind, chunks, idx, age } for the queued messages of those lanes (a list of lane
-- letters), in lane order then queue order. age is in seconds (GetTime clock). Expired messages are evicted first.
-- Used to keep lanes E and D across a relog (Persist.lua); the chunk tables are shared, never modified.
function Q.export(kinds, now)
    local out = {}
    if not state then return out end
    now = now or clock()
    Q.evict(now)
    for i = 1, #kinds do
        local list = state.lanes[kinds[i]]
        if list then
            for j = 1, #list do
                local e = list[j]
                out[#out + 1] = { kind = e.kind, chunks = e.chunks, idx = e.idx, age = now - e.createdAt }
            end
        end
    end
    return out
end

-- Q.pushRestored(kind, chunks, createdAt, idx): queues a message that existed before (createdAt on the GetTime
-- clock, idx = first chunk still to send). Same lane rules as Q.push.
function Q.pushRestored(kind, chunks, createdAt, idx)
    if not Q.push(kind, chunks, createdAt) then return false end
    local list = state.lanes[kind]
    local e = list[#list]
    if type(idx) == "number" and idx >= 1 and idx <= #chunks then e.idx = idx end
    return true
end

-- Q.size([kind]) -> number of queued messages (all lanes, or one).
function Q.size(kind)
    if not state then return 0 end
    local n = 0
    for k, list in pairs(state.lanes) do
        if not kind or kind == k then n = n + #list end
    end
    return n
end

function Q.stats()
    local s = st()
    local out = { sizes = {} }
    for k, v in pairs(s.counters) do out[k] = v end
    out.landedByKind, out.droppedByKind = {}, {}
    for k, v in pairs(s.dropByKind) do out.droppedByKind[k] = v end
    for k, v in pairs(s.byKind) do out.landedByKind[k] = v end
    for i = 1, #Q.ORDER do
        local list = s.lanes[Q.ORDER[i]]
        out.sizes[Q.ORDER[i]] = list and #list or 0
    end
    return out
end
