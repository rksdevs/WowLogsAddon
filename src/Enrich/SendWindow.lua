-- WowLogsEnrich.SendWindow: a small window with a Send button that appears at the moments when queued boss results
-- (lane E) and drops (lane D) have the best chance to be sent by hand, and nowhere else. Owner decision 2026-12-19,
-- replacing the per-boss pop-up that was removed on 2026-12-18 (docs/companion-parity.md 1.5).
--
-- Evidence (a real 25-man ToC log, Fury warrior): between bosses the logger failed no casts out of combat, so drops
-- left only at the next pull; the last boss's drops never left because the player logged out within a minute.
--
-- When it is shown (never in combat, never while dead or a ghost, never when nothing is waiting, never again for
-- the same batch after the player closed it, never when the Companion has taken over):
--   * leaving a raid/party instance (inside -> outside, seen at PLAYER_ENTERING_WORLD / ZONE_CHANGED_NEW_AREA)
--     with E or D messages waiting. Dead or a ghost at that moment: nothing now; when PLAYER_ALIVE / PLAYER_UNGHOST
--     later finds the player alive, still outside an instance and data still waiting, it is shown then;
--   * after it was closed or auto-closed in this outside stint, when new E/D messages are queued;
--   * PLAYER_CAMPING (logout countdown) and PLAYER_QUITING (quit countdown) with data waiting, inside or outside an
--     instance. Unverified in game: whether a click on Send cancels the countdown;
--   * coming out of combat (PLAYER_REGEN_ENABLED) when it was hidden by combat and the rules above still hold.
-- It is hidden at PLAYER_REGEN_DISABLED (that handler runs before lockdown), on re-entering an instance, 3 s after
-- "All sent", and by its Close button. Re-entering the instance means the relay drains by itself, so it never shows.
--
-- Secure-frame rules (same as Drain.lua): the window and its secure Send button are built only out of combat lockdown
-- and only shown, hidden or moved out of lockdown; the window is parented to UIParent and has no OnUpdate other than
-- its own 2 Hz refresh (a child frame, which runs only while the window is shown). It sits below the centre of the
-- screen so it never covers Blizzard's StaticPopup dialogs (top centre). No sound.
-- The Send button is Drain.createSendButton (same PreClick: combat logging on if needed, relay keepalive).
-- Lua 5.1 only: no goto, no // , no bit operators. State is created on first use, nothing runs at load.

WowLogsEnrich = WowLogsEnrich or {}
WowLogsEnrich.SendWindow = WowLogsEnrich.SendWindow or {}
local W = WowLogsEnrich.SendWindow

W.REFRESH_SEC = 0.5       -- 2 Hz, only while the window is shown
W.DONE_CLOSE_SEC = 3      -- how long "All sent" stays before the window closes
W.WIDTH, W.HEIGHT = 330, 190
W.OFFSET_Y = -140         -- below the screen centre; Blizzard's StaticPopups sit at the top

local EVENTS = {
    "PLAYER_ENTERING_WORLD", "ZONE_CHANGED_NEW_AREA", "PLAYER_ALIVE", "PLAYER_UNGHOST", "PLAYER_CAMPING",
    "PLAYER_QUITING", "PLAYER_REGEN_DISABLED", "PLAYER_REGEN_ENABLED", "PLAYER_LOGOUT",
}

local sub = string.sub
local S

local function st()
    if not S then
        S = {
            started = false, frame = nil, win = nil, shown = false, mode = nil,
            wasInInstance = false, awaitAlive = false, armed = false, suspended = false,
            closedSeq = -1, doneAt = nil,
            c = { shown = 0, shownExit = 0, shownLogout = 0, shownAlive = 0, closedByPlayer = 0, autoClosed = 0, hiddenByCombat = 0, errors = 0 },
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

local function now()
    return GetTime()
end

local function locked()
    return type(InCombatLockdown) == "function" and InCombatLockdown() and true or false
end

local function inCombat()
    if locked() then return true end
    if type(UnitAffectingCombat) == "function" and UnitAffectingCombat("player") then return true end
    return false
end

local function inGroupInstance()
    if type(IsInInstance) ~= "function" then return false end
    local _, itype = IsInInstance()
    return itype == "raid" or itype == "party"
end

local function isDeadOrGhost()
    return type(UnitIsDeadOrGhost) == "function" and UnitIsDeadOrGhost("player") and true or false
end

local function counts()
    local Q = WowLogsEnrich.Queue
    return Q.size("E"), Q.size("D")
end

local function waiting()
    local e, d = counts()
    return e + d
end

local function loggingOn()
    if type(LoggingCombat) ~= "function" then return false end
    local v = LoggingCombat()
    return (v and v ~= 0) and true or false
end

local function seq()
    local D = WowLogsEnrich.Drain
    return D and D.enqueueSeq and D.enqueueSeq() or 0
end

---------------------------------------------------------------------------------------------------- text

local function plural(n, one, many)
    if n == 1 then return string.format("%.0f %s", n, one) end
    return string.format("%.0f %s", n, many)
end

-- W.textLines(e, d, knowsFishing, loggingIsOn, reason) -> list of { text, kind } (kind: nil white, "grey", "warn",
-- "good", "title"). Pure, so the tests can read it.
function W.textLines(e, d, knowsFishing, loggingIsOn, reason)
    local out = { { "WoW Logs: send to combat log", "title" } }
    if e + d <= 0 then
        out[#out + 1] = { "All sent.", "good" }
        return out
    end
    local parts = {}
    if e > 0 then parts[#parts + 1] = plural(e, "boss result", "boss results") end
    if d > 0 then parts[#parts + 1] = plural(d, "drop", "drops") end
    out[#out + 1] = { table.concat(parts, " and ") .. " not in your combat log yet.", nil }
    out[#out + 1] = { "Click Send about once a second until it says all sent.", "grey" }
    if not knowsFishing then
        out[#out + 1] = { "This character hasn't learned Fishing: press any ability on cooldown instead.", "warn" }
    end
    if not loggingIsOn then
        out[#out + 1] = { "Combat logging is off - it will be switched on just for this and off again afterwards.", "warn" }
    end
    if reason then out[#out + 1] = { reason, "warn" } end
    return out
end

local COLORS = {
    title = { 1, 0.82, 0 }, grey = { 0.7, 0.7, 0.7 }, warn = { 1, 0.5, 0.2 }, good = { 0.4, 1, 0.4 }, white = { 1, 1, 1 },
}

---------------------------------------------------------------------------------------------------- the window

local MAX_LINES = 6

local function build(s)
    if s.win then return s.win end
    local D = WowLogsEnrich.Drain
    local win = CreateFrame("Frame", "WowLogsEnrichSendWindow", UIParent)
    win:SetFrameStrata("DIALOG")
    win:SetWidth(W.WIDTH); win:SetHeight(W.HEIGHT)
    win:SetPoint("CENTER", UIParent, "CENTER", 0, W.OFFSET_Y)
    if win.SetBackdrop then
        win:SetBackdrop({
            bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
            edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
            tile = true, tileSize = 32, edgeSize = 32,
            insets = { left = 11, right = 12, top = 12, bottom = 11 },
        })
    end
    win.lines = {}
    for i = 1, MAX_LINES do
        local fs = win:CreateFontString(nil, "OVERLAY", i == 1 and "GameFontNormal" or "GameFontHighlightSmall")
        fs:SetWidth(W.WIDTH - 50)
        fs:SetJustifyH("LEFT")
        if i == 1 then
            fs:SetPoint("TOPLEFT", win, "TOPLEFT", 22, -22)
        else
            fs:SetPoint("TOPLEFT", win.lines[i - 1], "BOTTOMLEFT", 0, -6)
        end
        win.lines[i] = fs
    end
    local send = D.createSendButton("WowLogsEnrichSendWindowButton", win)
    send:SetWidth(90); send:SetHeight(24)
    send:SetPoint("BOTTOMLEFT", win, "BOTTOMLEFT", 22, 18)
    win.send = send
    local close = CreateFrame("Button", "WowLogsEnrichSendWindowClose", win, "UIPanelButtonTemplate")
    close:SetWidth(70); close:SetHeight(24)
    close:SetText("Close")
    close:SetPoint("BOTTOMRIGHT", win, "BOTTOMRIGHT", -22, 18)
    close:SetScript("OnClick", function() guarded("close", W.close) end)
    win.close = close
    local tick = CreateFrame("Frame", nil, win)
    tick.acc = 0
    tick:SetScript("OnUpdate", function(self, elapsed)
        self.acc = (self.acc or 0) + elapsed
        if self.acc < W.REFRESH_SEC then return end
        self.acc = 0
        guarded("refresh", W.refresh)
    end)
    win.tick = tick
    win:Hide()
    s.win = win
    return win
end

local function draw(s)
    local win = s.win
    if not win then return end
    local D = WowLogsEnrich.Drain
    local e, d = counts()
    local state = D.currentState()
    local reason = (state.waiting > 0 and not state.enabled) and state.reason or nil
    local lines = W.textLines(e, d, D.knowsFishing(), loggingOn(), reason)
    for i = 1, MAX_LINES do
        local fs = win.lines[i]
        local l = lines[i]
        if l then
            local c = COLORS[l[2] or "white"]
            fs:SetText(l[1])
            fs:SetTextColor(c[1], c[2], c[3])
            fs:Show()
        else
            fs:SetText("")
            fs:Hide()
        end
    end
    if not locked() and win.sendEnabled ~= state.enabled then
        win.sendEnabled = state.enabled
        if state.enabled then win.send:Enable() else win.send:Disable() end
    end
    return e + d
end

local function hideWindow(s)
    if not s.win or not s.shown then return true end
    if locked() then return false end
    s.win:Hide()
    s.suspendedMode = s.mode   -- so REGEN_ENABLED reopens the same kind
    s.shown, s.mode, s.doneAt = false, nil, nil
    local D = WowLogsEnrich.Drain
    if D and D.onSurfaceClosed then guarded("surface closed", D.onSurfaceClosed) end
    return true
end

-- W.refresh(): redraws the text, enables/disables Send, runs the "All sent" countdown and drops the window when its
-- reason is gone. Does nothing while the window is not shown.
function W.refresh()
    local s = S
    if not s or not s.shown or not s.win then return end
    if locked() then return end
    if inCombat() then
        -- combat without a REGEN_DISABLED seen (should not happen): get out of the way
        s.suspended = s.mode ~= nil
        s.c.hiddenByCombat = s.c.hiddenByCombat + 1
        hideWindow(s)
        return
    end
    if s.mode == "exit" and inGroupInstance() then
        hideWindow(s)
        s.armed, s.awaitAlive = false, false
        return
    end
    local n = draw(s)
    if n == 0 then
        if not s.doneAt then s.doneAt = now() end
        if now() - s.doneAt >= W.DONE_CLOSE_SEC then
            s.c.autoClosed = s.c.autoClosed + 1
            hideWindow(s)
        end
    else
        s.doneAt = nil
    end
end

-- canShow(s, mode) -> true when every condition holds right now. mode "exit" also needs: outside a group instance.
local function canShow(s, mode)
    if not s.started or s.shown then return false end
    local E = WowLogsEnrich
    if not E.isEnabled() then return false end
    local R = E.Relay
    local why = R.canCarry()
    if why == "off" or why == "standdown" then return false end
    if waiting() <= 0 then return false end
    if isDeadOrGhost() then return false end
    if inCombat() then return false end
    if seq() <= s.closedSeq then return false end
    if mode == "exit" and inGroupInstance() then return false end
    return true
end

local function show(s, mode)
    local win = build(s)
    win.sendEnabled = nil
    s.shown, s.mode, s.doneAt = true, mode, nil
    draw(s)
    win:Show()
    s.c.shown = s.c.shown + 1
    if mode == "exit" then s.c.shownExit = s.c.shownExit + 1 elseif mode == "logout" then s.c.shownLogout = s.c.shownLogout + 1 end
end

-- W.tryShow(mode, reason) -> true when the window was shown.
function W.tryShow(mode, reason)
    local s = S
    if not s or not canShow(s, mode) then return false end
    s.suspended = false
    show(s, mode)
    if mode == "exit" then s.armed, s.awaitAlive = true, false end
    if reason == "alive" then s.c.shownAlive = s.c.shownAlive + 1 end
    return true
end

-- W.close(): the Close button. The batch is not offered again unless new E/D messages are queued.
function W.close()
    local s = S
    if not s or not s.shown then return end
    if hideWindow(s) then
        s.closedSeq = seq()
        s.suspended = false
        s.c.closedByPlayer = s.c.closedByPlayer + 1
    end
end

function W.isShown() return S ~= nil and S.shown end
function W.window() return S and S.win or nil end

-- Drain.onEnqueue: a new E/D message. Reopens the window in the same outside stint (after a close or an auto close)
-- and keeps the text current while it is open.
function W.onQueued()
    local s = S
    if not s or not s.started then return end
    if s.shown then
        s.doneAt = nil
        guarded("draw", draw, s)
    elseif s.armed and not s.awaitAlive and not inGroupInstance() then
        W.tryShow("exit")
    end
end

-- Drain.onLanded (E or D chunk landed): redraw at once so "All sent" does not wait for the 2 Hz step.
function W.onLanded()
    local s = S
    if s and s.shown then guarded("refresh", W.refresh) end
end

---------------------------------------------------------------------------------------------------- events

local handlers = {}

-- Called for ENTERING_WORLD and ZONE_CHANGED_NEW_AREA: compares the instance state with the previous one.
local function onZone(s)
    local inInst = inGroupInstance()
    local was = s.wasInInstance
    s.wasInInstance = inInst
    if inInst then
        -- (re-)entered: the relay drains by itself; the exit window never shows and an open one goes away
        s.armed, s.awaitAlive = false, false
        if s.shown and s.mode == "exit" then
            hideWindow(s)
            s.suspended = false
        end
        return
    end
    if was and not inInst then
        s.armed = false
        if waiting() > 0 then
            if isDeadOrGhost() then
                s.awaitAlive = true
            else
                W.tryShow("exit")
            end
        end
    end
end

handlers.PLAYER_ENTERING_WORLD = onZone
handlers.ZONE_CHANGED_NEW_AREA = onZone

local function onAlive(s, event)
    if not s.awaitAlive then return end
    if inGroupInstance() then
        s.awaitAlive = false
        return
    end
    if isDeadOrGhost() then return end
    W.tryShow("exit", "alive")
end
handlers.PLAYER_ALIVE = onAlive
handlers.PLAYER_UNGHOST = onAlive

local function onLogoutCountdown(s)
    W.tryShow("logout")
end
handlers.PLAYER_CAMPING = onLogoutCountdown
handlers.PLAYER_QUITING = onLogoutCountdown

handlers.PLAYER_REGEN_DISABLED = function(s)
    if s.shown then
        s.suspended = true
        s.c.hiddenByCombat = s.c.hiddenByCombat + 1
        hideWindow(s)
    end
end

handlers.PLAYER_REGEN_ENABLED = function(s)
    if not s.suspended then return end
    local mode = s.suspendedMode or "exit"
    s.suspended = false
    W.tryShow(mode)
end

handlers.PLAYER_LOGOUT = function(s)
    local D = WowLogsEnrich.Drain
    if D and D.releaseLogging then D.releaseLogging("logout") end
end

local function onEvent(self, event, ...)
    local s = S
    if not s or not s.started then return end
    local h = handlers[event]
    if h then guarded(event, h, s, event, ...) end
end

-- W.start(): registers the events (enrichment on, relay started). Idempotent.
function W.start()
    local s = st()
    if s.started then return false end
    s.started = true
    s.wasInInstance = inGroupInstance()
    if not s.frame then
        s.frame = CreateFrame("Frame")
        s.frame:SetScript("OnEvent", onEvent)
    end
    for i = 1, #EVENTS do s.frame:RegisterEvent(EVENTS[i]) end
    return true
end

-- W.stop(): enrichment off, stand-down, taint. Hides the window when it can, unregisters, forgets the batch state.
function W.stop()
    local s = S
    if not s or not s.started then return false end
    s.started = false
    for i = 1, #EVENTS do s.frame:UnregisterEvent(EVENTS[i]) end
    hideWindow(s)
    s.armed, s.awaitAlive, s.suspended = false, false, false
    return true
end

function W.reset()
    W.stop()
    S = nil
end

function W.stats()
    local s = st()
    local out = { started = s.started, shown = s.shown, mode = s.mode, armed = s.armed, awaitAlive = s.awaitAlive, lastError = s.lastError }
    for k, v in pairs(s.c) do out[k] = v end
    return out
end
