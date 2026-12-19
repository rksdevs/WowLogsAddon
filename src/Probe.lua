-- B0 diagnostic (spec §B.10). Remove after the probe run.
--
-- Inert until the user types `/wla probe on`. While inert it registers no events, runs no timers and
-- scans nothing; the only code that runs for a normal user is the one-line hook in Core.lua's slash handler
-- and the one-line Resume() call in Core.lua's PLAYER_LOGIN handler (which does nothing unless the
-- persisted flag WowLogsAddonDB.probe.enabled is true; it does not even create the probe table).
--
-- Data is kept under WowLogsAddonDB.probe (same SavedVariables as the rest of the addon: a second
-- SavedVariables name would need a TOC change and a second file for the owner to send back).
-- Lua 5.1 only: no goto, no // , no bit operators.

WowLogsProbe = {}
local P = WowLogsProbe

local PREFIX = "[WoW Logs Probe] "
local RING_CAP = 400
local SECTION_CAP = { globals = 50 }
local FAIL_DISTINCT_CAP = 100
local RELAY_TTL = 15
local INSPECT_MIN_GAP = 2
local SAMPLE_EVERY = 5
local SCAN_EVERY = 2
local SECTIONS = { "instance", "boss", "failed", "globals", "relay", "taint", "inspect", "notes" }
local BOSS_UNITS = { "boss1", "boss2", "boss3", "boss4", "target", "focus" }
local EVENTS = {
  "PLAYER_ENTERING_WORLD", "ZONE_CHANGED_NEW_AREA", "PLAYER_DIFFICULTY_CHANGED",
  "INSTANCE_ENCOUNTER_ENGAGE_UNIT", "PLAYER_REGEN_DISABLED", "PLAYER_REGEN_ENABLED",
  "CHAT_MSG_MONSTER_YELL", "CHAT_MSG_RAID_BOSS_EMOTE", "UNIT_FACTION",
  "COMBAT_LOG_EVENT_UNFILTERED", "INSPECT_TALENT_READY",
  "ADDON_ACTION_BLOCKED", "ADDON_ACTION_FORBIDDEN",
}
local SELFTEST_APIS = {
  "GetTime", "time", "date", "GetInstanceInfo", "GetInstanceDifficulty", "GetRaidDifficulty",
  "GetDungeonDifficulty", "IsInInstance", "GetZoneText", "GetSubZoneText", "GetRealZoneText",
  "GetRealmName", "GetBuildInfo", "GetNumRaidMembers", "GetNumPartyMembers", "LoggingCombat",
  "GetNumAddOns", "GetAddOnInfo", "IsAddOnLoaded", "UnitExists", "UnitGUID", "UnitName",
  "UnitClassification", "UnitHealth", "UnitHealthMax", "UnitReaction", "UnitIsConnected",
  "CanInspect", "CheckInteractDistance", "NotifyInspect", "GetNumTalentGroups",
  "GetActiveTalentGroup", "GetTalentTabInfo", "GetInventoryItemLink", "GetGlyphSocketInfo",
  "InCombatLockdown", "CreateFrame",
}

local frame
local started = false
local playerGuid
local inCombat = false
local acc, sampleAcc, scanAcc = 0, 0, 0
local lastInstanceSig
local lastEventBoss = 0
local globalsPrev
local relay
local delayed = {}
local inspectState
local lastInspectAt = -100
local dumpFrame

local function say(msg)
  print(PREFIX .. msg)
end

-- Reads/creates the probe table. Only called from slash commands and from code that runs after `on`.
local function db()
  WowLogsAddonDB = WowLogsAddonDB or {}
  local d = WowLogsAddonDB.probe
  if type(d) ~= "table" then
    d = {}
    WowLogsAddonDB.probe = d
  end
  if d.enabled == nil then d.enabled = false end
  d.rings = d.rings or {}
  d.failed = d.failed or {}
  d.failedDistinct = d.failedDistinct or 0
  d.failedOverflow = d.failedOverflow or 0
  return d
end

local function push(section, rec)
  local d = db()
  local ring = d.rings[section]
  if not ring then
    ring = {}
    d.rings[section] = ring
  end
  rec.t = GetTime()
  rec.epoch = time()
  rec.wall = date("%Y-%m-%d %H:%M:%S")
  ring[#ring + 1] = rec
  local cap = SECTION_CAP[section] or RING_CAP
  while #ring > cap do
    table.remove(ring, 1)
  end
  return rec
end

local function joinvals(...)
  local n = select("#", ...)
  local out = {}
  for i = 1, n do
    out[i] = tostring((select(i, ...)))
  end
  return table.concat(out, "|")
end

-- Calls a global API under pcall. Returns every return value joined with "|", "MISSING" or "ERROR:...".
local function safe(name, ...)
  local fn = _G[name]
  if type(fn) ~= "function" then return "MISSING" end
  local function fin(ok, ...)
    if not ok then return "ERROR:" .. tostring((...)) end
    return joinvals(...)
  end
  return fin(pcall(fn, ...))
end

-- Same, but only the first return value, raw (numbers stay numbers); nil when missing or erroring.
local function safe1(name, ...)
  local fn = _G[name]
  if type(fn) ~= "function" then return nil end
  local function fin(ok, v)
    if not ok then return nil end
    return v
  end
  return fin(pcall(fn, ...))
end

local function later(sec, fn)
  delayed[#delayed + 1] = { at = GetTime() + sec, fn = fn }
end

local function sub(s, n)
  s = tostring(s or "")
  if string.len(s) > n then return string.sub(s, 1, n) end
  return s
end

---------------------------------------------------------------------------------------------------
-- 1. Instance / difficulty
---------------------------------------------------------------------------------------------------

local function loadedAddons()
  local out = {}
  local n = safe1("GetNumAddOns") or 0
  for i = 1, n do
    local name = safe1("GetAddOnInfo", i)
    if name and safe1("IsAddOnLoaded", i) then
      out[#out + 1] = name
    end
  end
  return table.concat(out, ",")
end

local function snapshot(trigger, force)
  local rec = {
    trigger = trigger,
    info = safe("GetInstanceInfo"),
    instanceDifficulty = safe("GetInstanceDifficulty"),
    raidDifficulty = safe("GetRaidDifficulty"),
    dungeonDifficulty = safe("GetDungeonDifficulty"),
    isInInstance = safe("IsInInstance"),
    zone = safe("GetZoneText"),
    subzone = safe("GetSubZoneText"),
    realZone = safe("GetRealZoneText"),
    realm = safe("GetRealmName"),
    build = safe("GetBuildInfo"),
    raidMembers = safe("GetNumRaidMembers"),
    logging = safe("LoggingCombat"),
    addons = loadedAddons(),
  }
  local sig = table.concat({
    rec.info, rec.instanceDifficulty, rec.raidDifficulty, rec.dungeonDifficulty, rec.isInInstance,
    rec.zone, rec.subzone, rec.realZone, rec.realm, rec.build, rec.raidMembers, rec.logging, rec.addons,
  }, "\31")
  if not force and sig == lastInstanceSig then return false end
  lastInstanceSig = sig
  push("instance", rec)
  return true
end

---------------------------------------------------------------------------------------------------
-- 2. Boss units / HP
---------------------------------------------------------------------------------------------------

local function unitRec(unit)
  local r = { unit = unit }
  if not safe1("UnitExists", unit) then
    r.exists = false
    return r
  end
  r.exists = true
  r.guid = safe1("UnitGUID", unit)
  r.name = safe1("UnitName", unit)
  r.class = safe1("UnitClassification", unit)
  r.hp = safe1("UnitHealth", unit)
  r.hpMax = safe1("UnitHealthMax", unit)
  r.react = safe1("UnitReaction", "player", unit)
  return r
end

local function sampleBoss(trigger, extra)
  local units = {}
  for i = 1, #BOSS_UNITS do
    units[i] = unitRec(BOSS_UNITS[i])
  end
  local rec = { trigger = trigger, inCombat = inCombat, units = units }
  if extra then
    for k, v in pairs(extra) do rec[k] = v end
  end
  push("boss", rec)
end

---------------------------------------------------------------------------------------------------
-- 3. Failed-cast strings and SPELL_FAILED_* globals
---------------------------------------------------------------------------------------------------

local function restoreRelay(reason, landedLen)
  if not relay then return end
  local r = relay
  relay = nil
  _G[r.name] = r.original
  push("relay", {
    kind = "restore", reason = reason, global = r.name, requested = r.len,
    landed = landedLen, restoredOk = (_G[r.name] == r.original),
  })
  say("Relay experiment ended (" .. reason .. "); " .. r.name .. " restored.")
end

local function noteFailed(spellId, failedType)
  local d = db()
  failedType = tostring(failedType or "")
  local len = string.len(failedType)
  local key = sub(failedType, 64) .. "#" .. len
  local e = d.failed[key]
  if e then
    e.count = e.count + 1
    e.lastSpellId = spellId
    e.lastEpoch = time()
  elseif d.failedDistinct >= FAIL_DISTINCT_CAP then
    d.failedOverflow = d.failedOverflow + 1
  else
    d.failedDistinct = d.failedDistinct + 1
    d.failed[key] = {
      sample = sub(failedType, 64), len = len, bracket = (string.sub(failedType, 1, 2) == "[["),
      spellId = spellId, lastSpellId = spellId, count = 1, firstEpoch = time(), lastEpoch = time(),
      firstT = GetTime(),
    }
    push("failed", { kind = "new", sample = sub(failedType, 64), len = len,
      bracket = (string.sub(failedType, 1, 2) == "[["), spellId = spellId })
  end
  if relay and string.sub(failedType, 1, 6) == "[[WLP_" then
    push("relay", {
      kind = "landed", global = relay.name, requested = relay.len, landed = len,
      sample = sub(failedType, 40), afterSec = GetTime() - relay.armedAt,
    })
    restoreRelay("landed", len)
  end
end

local function onCleu(timestamp, subevent, sourceGUID, sourceName, sourceFlags, destGUID, destName,
                      destFlags, spellId, spellName, spellSchool, failedType)
  if subevent ~= "SPELL_CAST_FAILED" then return end
  if not playerGuid then playerGuid = safe1("UnitGUID", "player") end
  if sourceGUID ~= playerGuid then return end
  local ok, err = pcall(noteFailed, spellId, failedType)
  if not ok then
    push("notes", { kind = "error", where = "cleu", err = sub(err, 200) })
  end
end

-- Collect SPELL_FAILED_* string globals: name -> value, count, and the names whose value starts with "[[".
local function scanGlobals()
  local map, count, brackets = {}, 0, {}
  for k, v in pairs(_G) do
    if type(k) == "string" and type(v) == "string" and string.find(k, "^SPELL_FAILED_") then
      map[k] = v
      count = count + 1
      if string.sub(v, 1, 2) == "[[" then brackets[k] = string.len(v) end
    end
  end
  return map, count, brackets
end

local function bracketList(brackets)
  local names = {}
  for k in pairs(brackets) do names[#names + 1] = k end
  table.sort(names)
  local out = {}
  for i = 1, #names do out[i] = names[i] .. "=" .. brackets[names[i]] end
  return out
end

local function countKeys(t)
  local n = 0
  for _ in pairs(t) do n = n + 1 end
  return n
end

-- Auto scan (every 2 s while enabled and LoggingCombat): records only changes against the previous scan.
local function scanChanges(trigger)
  local map, count, brackets = scanGlobals()
  local prev = globalsPrev
  globalsPrev = map
  if not prev then
    push("globals", { trigger = trigger, kind = "baseline", count = count,
      bracketCount = countKeys(brackets), brackets = bracketList(brackets) })
    return
  end
  local changes = {}
  for k, v in pairs(map) do
    if prev[k] ~= v and #changes < 20 then
      changes[#changes + 1] = { name = k, oldLen = prev[k] and string.len(prev[k]) or -1,
        newLen = string.len(v), bracket = (string.sub(v, 1, 2) == "[["), sample = sub(v, 40) }
    end
  end
  for k, v in pairs(prev) do
    if map[k] == nil and #changes < 20 then
      changes[#changes + 1] = { name = k, oldLen = string.len(v), newLen = -1, removed = true }
    end
  end
  if #changes > 0 then
    push("globals", { trigger = trigger, kind = "change", count = count,
      bracketCount = countKeys(brackets), changes = changes })
  end
end

local function manualGlobals()
  local d = db()
  local map, count, brackets = scanGlobals()
  globalsPrev = map
  local vals, rev = {}, {}
  for k, v in pairs(map) do
    vals[k] = sub(v, 100)
    local rk = sub(v, 100)
    rev[rk] = rev[rk] and (rev[rk] .. "," .. k) or k
  end
  d.globalsSnap = { epoch = time(), count = count, map = vals, rev = rev, brackets = brackets }
  push("globals", { trigger = "manual", kind = "snapshot", count = count,
    bracketCount = countKeys(brackets), brackets = bracketList(brackets) })
  say("SPELL_FAILED_* globals: " .. count .. ", starting with [[: " .. countKeys(brackets))
  local list = bracketList(brackets)
  for i = 1, math.min(#list, 15) do say("  " .. list[i]) end
  if #list > 15 then say("  ... " .. (#list - 15) .. " more (see /wla probe dump)") end
end

---------------------------------------------------------------------------------------------------
-- 4. Relay experiment
---------------------------------------------------------------------------------------------------

local function armRelay(name, len)
  if relay then
    say("Relay already armed for " .. relay.name .. "; wait for it to land/time out or run /wla probe clear.")
    return
  end
  name = string.upper(name or "")
  if not string.find(name, "^SPELL_FAILED_") or type(_G[name]) ~= "string" then
    say("Relay: " .. tostring(name) .. " is not a SPELL_FAILED_* string global.")
    return
  end
  len = tonumber(len)
  if not len or len < 1 or len > 900 then
    say("Relay: length must be 1-900.")
    return
  end
  len = math.floor(len)
  say("WARNING: relay experiment rewrites a game string. Do NOT use in progression raids.")
  relay = { name = name, original = _G[name], len = len, armedAt = GetTime(), expires = GetTime() + RELAY_TTL }
  _G[name] = "[[WLP_T_" .. string.rep("A", len)
  push("relay", { kind = "arm", global = name, requested = len, ttl = RELAY_TTL })
  say("Relay armed for " .. RELAY_TTL .. "s: fail a cast that uses " .. name .. " now.")
end

---------------------------------------------------------------------------------------------------
-- 5. Inspect timing
---------------------------------------------------------------------------------------------------

local function countItems(unit)
  local n = 0
  for slot = 1, 19 do
    local link = safe1("GetInventoryItemLink", unit, slot)
    if link and link ~= "" then n = n + 1 end
  end
  return n
end

local function pickInspectUnit()
  local raid = safe1("GetNumRaidMembers") or 0
  local list = {}
  if raid > 0 then
    for i = 1, raid do list[#list + 1] = "raid" .. i end
  else
    local party = safe1("GetNumPartyMembers") or 0
    for i = 1, party do list[#list + 1] = "party" .. i end
  end
  for i = 1, #list do
    local u = list[i]
    if safe1("UnitExists", u) and safe1("UnitIsConnected", u) and not safe1("UnitIsUnit", u, "player")
        and safe1("CanInspect", u) and safe1("CheckInteractDistance", u, 1) then
      return u
    end
  end
  return nil
end

local function startInspect()
  if safe1("InCombatLockdown") then say("Inspect: not in combat.") return end
  local now = GetTime()
  if now - lastInspectAt < INSPECT_MIN_GAP then say("Inspect: max one per " .. INSPECT_MIN_GAP .. "s.") return end
  local unit = pickInspectUnit()
  if not unit then say("Inspect: no raid/party member in range that can be inspected.") return end
  lastInspectAt = now
  inspectState = { unit = unit, name = safe1("UnitName", unit), guid = safe1("UnitGUID", unit), at = now }
  local ok, err = pcall(NotifyInspect, unit)
  push("inspect", { kind = "request", unit = unit, name = inspectState.name, ok = ok, err = (not ok) and sub(err, 100) or nil })
  say("Inspecting " .. tostring(inspectState.name) .. " (" .. unit .. ")...")
end

local function onInspectReady()
  local st = inspectState
  if not st then return end
  inspectState = nil
  local unit = st.unit
  local rec = {
    kind = "ready", unit = unit, name = st.name, delayMs = math.floor((GetTime() - st.at) * 1000),
    talentGroups = safe("GetNumTalentGroups", true), activeGroup = safe("GetActiveTalentGroup", true),
    items0 = countItems(unit),
  }
  local groups = tonumber(safe1("GetNumTalentGroups", true)) or 1
  for g = 1, math.min(groups, 2) do
    local tabs = {}
    for i = 1, 3 do
      tabs[i] = safe("GetTalentTabInfo", i, true, false, g)
    end
    rec["group" .. g] = tabs
  end
  local glyphs = {}
  for i = 1, 6 do
    glyphs[i] = safe("GetGlyphSocketInfo", i)
  end
  rec.glyphs = glyphs
  push("inspect", rec)
  later(0.5, function() push("inspect", { kind = "items", unit = unit, afterReadySec = 0.5, items = countItems(unit) }) end)
  later(2, function() push("inspect", { kind = "items", unit = unit, afterReadySec = 2, items = countItems(unit) }) end)
  say("Inspect ready for " .. tostring(st.name) .. " after " .. rec.delayMs .. " ms.")
end

---------------------------------------------------------------------------------------------------
-- Events / timers
---------------------------------------------------------------------------------------------------

local function bossUnitToken(u)
  return u and (string.find(u, "^boss%d$") or u == "target" or u == "focus")
end

local function handleEvent(event, a1, a2)
  if event == "PLAYER_ENTERING_WORLD" then
    playerGuid = safe1("UnitGUID", "player")
    snapshot(event)
    later(1.5, function() snapshot(event .. "+1.5s") end)
  elseif event == "ZONE_CHANGED_NEW_AREA" then
    snapshot(event)
  elseif event == "PLAYER_DIFFICULTY_CHANGED" then
    snapshot(event)
    later(1.5, function() snapshot(event .. "+1.5s") end)
  elseif event == "INSTANCE_ENCOUNTER_ENGAGE_UNIT" then
    sampleBoss(event)
  elseif event == "PLAYER_REGEN_DISABLED" then
    inCombat = true
    sampleBoss(event)
  elseif event == "PLAYER_REGEN_ENABLED" then
    inCombat = false
    sampleBoss(event)
  elseif event == "CHAT_MSG_MONSTER_YELL" or event == "CHAT_MSG_RAID_BOSS_EMOTE" then
    sampleBoss(event, { msg = sub(a1, 120), sender = sub(a2, 60) })
  elseif event == "UNIT_FACTION" then
    if bossUnitToken(a1) then
      local now = GetTime()
      if now - lastEventBoss >= 0.5 then
        lastEventBoss = now
        sampleBoss(event, { eventUnit = a1 })
      end
    end
  elseif event == "INSPECT_TALENT_READY" then
    onInspectReady()
  elseif event == "ADDON_ACTION_BLOCKED" or event == "ADDON_ACTION_FORBIDDEN" then
    push("taint", { event = event, addon = tostring(a1), func = tostring(a2) })
  end
end

local function onEvent(_, event, ...)
  if event == "COMBAT_LOG_EVENT_UNFILTERED" then
    onCleu(...)
    return
  end
  local ok, err = pcall(handleEvent, event, ...)
  if not ok then
    push("notes", { kind = "error", where = event, err = sub(err, 200) })
  end
end

local function tick(dt)
  local now = GetTime()
  for i = #delayed, 1, -1 do
    if delayed[i].at <= now then
      local e = table.remove(delayed, i)
      local ok, err = pcall(e.fn)
      if not ok then push("notes", { kind = "error", where = "delayed", err = sub(err, 200) }) end
    end
  end
  if relay and now >= relay.expires then
    restoreRelay("timeout")
  end
  sampleAcc = sampleAcc + dt
  if sampleAcc >= SAMPLE_EVERY then
    sampleAcc = 0
    if inCombat and safe1("IsInInstance") then sampleBoss("sampler") end
  end
  scanAcc = scanAcc + dt
  if scanAcc >= SCAN_EVERY then
    scanAcc = 0
    if safe1("LoggingCombat") then scanChanges("auto") end
  end
end

local function onUpdate(_, elapsed)
  acc = acc + elapsed
  if acc < 0.1 then return end
  local dt = acc
  acc = 0
  local ok, err = pcall(tick, dt)
  if not ok then push("notes", { kind = "error", where = "tick", err = sub(err, 200) }) end
end

local function start()
  if started then return end
  started = true
  frame = frame or CreateFrame("Frame")
  frame:SetScript("OnEvent", onEvent)
  for i = 1, #EVENTS do
    pcall(frame.RegisterEvent, frame, EVENTS[i])
  end
  acc, sampleAcc, scanAcc = 0, 0, 0
  frame:SetScript("OnUpdate", onUpdate)
  playerGuid = safe1("UnitGUID", "player")
  inCombat = safe1("UnitAffectingCombat", "player") and true or false
end

local function stop()
  restoreRelay("off")
  if started and frame then
    frame:UnregisterAllEvents()
    frame:SetScript("OnUpdate", nil)
  end
  started = false
  delayed = {}
  inspectState = nil
  globalsPrev = nil
  lastInstanceSig = nil
end

---------------------------------------------------------------------------------------------------
-- Dump
---------------------------------------------------------------------------------------------------

local function ser(v, depth)
  local tv = type(v)
  if tv == "string" then return (string.gsub(v, "[\r\n]", " ")) end
  if tv ~= "table" then return tostring(v) end
  if (depth or 0) > 4 then return "{...}" end
  local keys = {}
  for k in pairs(v) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  local parts = {}
  for i = 1, #keys do
    parts[i] = tostring(keys[i]) .. "=" .. ser(v[keys[i]], (depth or 0) + 1)
  end
  return "{" .. table.concat(parts, " ") .. "}"
end

local function flatDump()
  local d = db()
  local lines = { "# WoW Logs Probe dump  epoch=" .. time() .. "  wall=" .. date("%Y-%m-%d %H:%M:%S")
    .. "  enabled=" .. tostring(d.enabled) }
  for i = 1, #SECTIONS do
    local ring = d.rings[SECTIONS[i]] or {}
    lines[#lines + 1] = "## " .. SECTIONS[i] .. " (" .. #ring .. ")"
    for j = 1, #ring do
      lines[#lines + 1] = ser(ring[j])
    end
  end
  lines[#lines + 1] = "## failed_distinct (" .. d.failedDistinct .. ", overflow " .. d.failedOverflow .. ")"
  for k, e in pairs(d.failed) do
    lines[#lines + 1] = ser(e)
  end
  if d.globalsSnap then
    lines[#lines + 1] = "## globals_snapshot"
    lines[#lines + 1] = ser(d.globalsSnap)
  end
  return table.concat(lines, "\n")
end

local function ensureDumpFrame()
  if dumpFrame then return dumpFrame end
  local f = CreateFrame("Frame", "WowLogsProbeDumpFrame", UIParent)
  f:SetSize(620, 440)
  f:SetPoint("CENTER")
  f:SetFrameStrata("FULLSCREEN_DIALOG")
  f:Hide()
  f:SetMovable(true)
  f:EnableMouse(true)
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", f.StartMoving)
  f:SetScript("OnDragStop", f.StopMovingOrSizing)
  if f.SetBackdrop then
    f:SetBackdrop({
      bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
      edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
      tile = true, tileSize = 32, edgeSize = 32,
      insets = { left = 8, right = 8, top = 8, bottom = 8 },
    })
    f:SetBackdropColor(0, 0, 0, 0.95)
  end
  local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
  title:SetPoint("TOP", f, "TOP", 0, -16)
  title:SetText("WoW Logs Probe dump")
  local hint = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  hint:SetPoint("TOP", f, "TOP", 0, -40)
  hint:SetText("Ctrl+A, Ctrl+C. The full data is also in the SavedVariables file after /reload.")
  local closeBtn = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
  closeBtn:SetSize(100, 24)
  closeBtn:SetPoint("BOTTOM", f, "BOTTOM", 0, 12)
  closeBtn:SetText("Close")
  closeBtn:SetScript("OnClick", function() f:Hide() end)
  local scroll = CreateFrame("ScrollFrame", "WowLogsProbeDumpScroll", f, "UIPanelScrollFrameTemplate")
  scroll:SetPoint("TOPLEFT", f, "TOPLEFT", 16, -60)
  scroll:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -28, 48)
  local edit = CreateFrame("EditBox", "WowLogsProbeDumpEdit", scroll)
  edit:SetMultiLine(true)
  edit:SetAutoFocus(false)
  edit:SetFontObject(GameFontHighlightSmall)
  edit:SetWidth(560)
  edit:SetHeight(300)
  edit:SetMaxLetters(0)
  edit:SetTextInsets(8, 8, 8, 8)
  edit:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
  scroll:SetScrollChild(edit)
  f.editBox = edit
  dumpFrame = f
  return f
end

local function doDump()
  local d = db()
  for i = 1, #SECTIONS do
    local ring = d.rings[SECTIONS[i]] or {}
    say("[" .. SECTIONS[i] .. "] " .. #ring .. " records")
    for j = math.max(1, #ring - 9), #ring do
      say("  " .. sub(ser(ring[j]), 220))
    end
  end
  local text = flatDump()
  local f = ensureDumpFrame()
  f.editBox:SetText(text)
  local lines = 1
  for _ in string.gmatch(text, "\n") do lines = lines + 1 end
  f.editBox:SetHeight(math.max(300, math.min(30000, lines * 13 + 24)))
  f:Show()
  f.editBox:SetFocus()
  f.editBox:HighlightText()
  say("Dump ready (" .. string.len(text) .. " chars).")
end

---------------------------------------------------------------------------------------------------
-- Commands
---------------------------------------------------------------------------------------------------

local function status()
  local d = db()
  say("enabled=" .. tostring(d.enabled) .. " registered=" .. tostring(started)
    .. " relayArmed=" .. tostring(relay ~= nil) .. " logging=" .. safe("LoggingCombat"))
  local parts = {}
  for i = 1, #SECTIONS do
    parts[#parts + 1] = SECTIONS[i] .. "=" .. #(d.rings[SECTIONS[i]] or {})
  end
  say("records: " .. table.concat(parts, " ") .. " failedDistinct=" .. d.failedDistinct
    .. " failedOverflow=" .. d.failedOverflow)
end

local function selftest()
  local missing = 0
  for i = 1, #SELFTEST_APIS do
    local n = SELFTEST_APIS[i]
    if type(_G[n]) == "function" then
      say("OK      " .. n)
    else
      missing = missing + 1
      say("MISSING " .. n)
    end
  end
  say("selftest: " .. (#SELFTEST_APIS - missing) .. " OK, " .. missing .. " MISSING")
end

local function clear()
  local d = db()
  restoreRelay("clear")
  d.rings = {}
  d.failed = {}
  d.failedDistinct = 0
  d.failedOverflow = 0
  d.globalsSnap = nil
  lastInstanceSig = nil
  globalsPrev = nil
  say("Probe data cleared.")
end

local function help()
  say("/wla probe on | off | status | snap | boss | globals | relay <GLOBAL> <len> | inspect | note <text> | dump | selftest | clear")
end

-- args is the text after "probe", original case (global names and notes are case-sensitive input).
function P.Handle(args)
  args = args or ""
  local cmd, rest = string.match(args, "^%s*(%S*)%s*(.-)%s*$")
  cmd = string.lower(cmd or "")
  if cmd == "on" then
    local d = db()
    d.enabled = true
    start()
    snapshot("on", true)
    say("Probe ON. Registered events; /wla probe off to stop.")
  elseif cmd == "off" then
    local d = db()
    d.enabled = false
    stop()
    say("Probe OFF. Events unregistered, relay restored.")
  elseif cmd == "status" then
    status()
  elseif cmd == "snap" then
    snapshot("manual", true)
    say("Instance snapshot recorded.")
  elseif cmd == "boss" then
    sampleBoss("manual")
    say("Boss/unit sample recorded.")
  elseif cmd == "globals" then
    manualGlobals()
  elseif cmd == "relay" then
    local name, len = string.match(rest, "^(%S+)%s+(%S+)$")
    if not name then
      say("Usage: /wla probe relay <SPELL_FAILED_GLOBAL> <len 1-900>")
    elseif not started then
      say("Run /wla probe on first.")
    else
      armRelay(name, len)
    end
  elseif cmd == "inspect" then
    if not started then say("Run /wla probe on first.") else startInspect() end
  elseif cmd == "note" then
    if rest == "" then
      say("Usage: /wla probe note <text>")
    else
      push("notes", { kind = "note", text = sub(rest, 300) })
      say("Note recorded.")
    end
  elseif cmd == "dump" then
    doDump()
  elseif cmd == "selftest" then
    selftest()
  elseif cmd == "clear" then
    clear()
  else
    help()
  end
end

-- Called from Core.lua's PLAYER_LOGIN handler. Does nothing (and creates nothing) unless the probe was left on.
function P.Resume()
  local d = WowLogsAddonDB and WowLogsAddonDB.probe
  if type(d) == "table" and d.enabled then
    start()
    say("Probe is ON (left on from last session). /wla probe off to stop.")
  end
end
