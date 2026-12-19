-- WowLogsEnrich.Drain: the manual "Send" button of the main window (UI.lua). A boss record (E) is created when a
-- fight ends, usually with nobody left to fail a cast, and the boss drops (lane D, built by Loot.lua) are handed
-- out 30 s to 2 min after the kill. Both ride the player's next failed casts (the relay is in scope in a raid/party
-- instance, in or out of combat, see Relay.lua), but after the last boss nothing may fail for a long time. The
-- button makes the client fail a cast on demand, so the waiting chunks go into the combat log. Same idea as the
-- Companion's keystone drain prompt (docs/companion-parity.md); the code is our own.
--
-- Owner decision 2026-12-18: nothing opens by itself any more. The old pop-up opened after every boss (five or six
-- messages per kill) and once on top of the Release Spirit dialog of a dead player, so it is gone; this button
-- lives in the main window and is disabled whenever sending would be unsafe or useless.
--
-- How it works:
--   * The button is a SecureActionButtonTemplate that casts Fishing. Casting from addon code is protected and
--     would taint; a hardware click on a secure button is not. Without a fishing pole the cast fails at once
--     ("Must have a Fishing Pole equipped", SPELL_FAILED_EQUIPPED_ITEM_CLASS, which the relay rewrites), with a
--     pole but no water it fails with SPELL_FAILED_NOT_HERE (also rewritten). Either way the failed cast carries
--     the chunk. Nothing is ever cast by the addon itself.
--   * A character that has not learned Fishing gets no cast from the button (nothing fails, nothing is logged).
--     The tooltip then asks for the player's own failing cast instead: any ability on cooldown ("Not yet
--     recovered", SPELL_FAILED_NOT_READY, which every class can produce out of combat and which the relay
--     rewrites). The addon never picks or casts such an ability itself: one whose cooldown ended could succeed.
--   * Secure-frame rules (a protected frame in the main window's tree would make that window restricted in combat,
--     so opening or closing it in combat would be blocked and trip our own taint breaker):
--       - the secure button is parented to UIParent, never to the main window or one of its children, and has its
--         own strata above it;
--       - the main window holds only a plain placeholder button ("Send", greyed) that reserves the slot in the row;
--       - the secure button is shown only while the main window is shown AND the player is out of combat: it is
--         anchored to the placeholder and shown then, and hidden with its points cleared at PLAYER_REGEN_DISABLED
--         (that handler still runs before lockdown) and when the main window hides. In combat the placeholder
--         shows ("In combat" in its tooltip) so the row does not jump;
--       - Show/Hide/SetPoint/ClearAllPoints/SetAttribute/Enable/Disable on the secure button only when
--         InCombatLockdown() is false; attributes are set once, at creation;
--       - its events (PLAYER_REGEN_DISABLED/ENABLED) are registered only while the main window is shown.
--   * A click asks for the relay keepalive (45 s, renewed per click) in PreClick, before the cast, so it works
--     outside the instance too.
--   * "N waiting" counts queued messages of lanes E and D. It is refreshed when a record is queued, when a chunk
--     lands, on the window's OnShow and by a 2 Hz OnUpdate on a child frame of the main window (a child frame's
--     OnUpdate only runs while the window is shown, so nothing runs while it is hidden).
--   * Owner rule 2026-12-19 (combat logging): a Send click (PreClick, on either Send button, before the cast) turns
--     combat logging on when it is off and remembers that WE did; when the waiting E/D queue is empty, the window it
--     was clicked in is closed, the keepalive lapses or 10 minutes pass, it is turned off again, once, and only if
--     we turned it on. If it was already on, it is never touched. See D.onSendClick / D.releaseLogging.
-- Lua 5.1 only: no goto, no // , no bit operators. State is created on first use, nothing runs at load.

WowLogsEnrich = WowLogsEnrich or {}
WowLogsEnrich.Drain = WowLogsEnrich.Drain or {}
local D = WowLogsEnrich.Drain

D.SPELL_ID = 7620            -- Apprentice Fishing; every rank shares the name
D.SPELL_FALLBACK = "Fishing"
D.CLICK_PACE_SEC = 1         -- length of the pacing swipe on the button
D.REFRESH_SEC = 0.5          -- 2 Hz, only while the main window is shown
D.CLICK_KEEPALIVE_SEC = 45   -- relay keepalive requested by every click
D.LOGGING_MAX_SEC = 600      -- longest we keep combat logging on after a click turned it on
D.LOGGING_CHECK_SEC = 1      -- how often the release conditions are looked at (only while we own logging)

local sub = string.sub
local S

local function st()
    if not S then
        S = { ui = nil, seq = 0, weOn = false, c = { offered = 0, clicks = 0, landed = 0, errors = 0, loggingOn = 0, loggingOff = 0 } }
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

local function inCombat()
    if UnitAffectingCombat and UnitAffectingCombat("player") then return true end
    if type(InCombatLockdown) == "function" and InCombatLockdown() then return true end
    return false
end

-- The localized name of Fishing (the secure attribute needs the name the spellbook uses).
function D.spellName()
    if type(GetSpellInfo) == "function" then
        local n = GetSpellInfo(D.SPELL_ID)
        if type(n) == "string" and n ~= "" then return n end
    end
    return D.SPELL_FALLBACK
end

-- Before 6.0 GetSpellInfo(name) only answers for spells in the spellbook, so a nil means Fishing is not learned.
function D.knowsFishing()
    if type(GetSpellInfo) ~= "function" then return true end
    return GetSpellInfo(D.spellName()) ~= nil
end

local function laneSizes()
    local Q = WowLogsEnrich.Queue
    return Q.size("E"), Q.size("D")
end

local function pendingCount()
    local e, d = laneSizes()
    return e + d
end

---------------------------------------------------------------------------------------------------- enable state

-- D.sendState(inp) -> { waiting, enabled, reason }. Pure (no client API), so the tests can drive it.
-- inp: pending (queued E + D messages), dead, ghost, selfCombat, groupCombat, encounter (all booleans).
-- reason (set when disabled) is a plain sentence for the tooltip; the first matching rule wins.
function D.sendState(inp)
    local waiting = inp.pending or 0
    local out = { waiting = waiting, enabled = false }
    if waiting <= 0 then
        out.reason = "Nothing is waiting to be sent."
    elseif inp.dead or inp.ghost then
        out.reason = "You are dead. Send after you are alive again."
    elseif inp.selfCombat then
        out.reason = "You are in combat. Send after the fight."
    elseif inp.groupCombat then
        out.reason = "Someone in your group is in combat. Send after the fight."
    elseif inp.encounter then
        out.reason = "A boss fight is going on. Send after it."
    else
        out.enabled = true
    end
    return out
end

local function groupInCombat()
    if type(UnitAffectingCombat) ~= "function" then return false end
    local raid = type(GetNumRaidMembers) == "function" and GetNumRaidMembers() or 0
    if raid > 0 then
        for i = 1, (raid > 40 and 40 or raid) do
            if UnitAffectingCombat("raid" .. i) then return true end
        end
        return false
    end
    local party = type(GetNumPartyMembers) == "function" and GetNumPartyMembers() or 0
    for i = 1, (party > 4 and 4 or party) do
        if UnitAffectingCombat("party" .. i) then return true end
    end
    return false
end

-- D.readInputs() -> the table D.sendState wants, from the client.
function D.readInputs()
    local E = WowLogsEnrich
    return {
        pending = pendingCount(),
        dead = type(UnitIsDeadOrGhost) == "function" and UnitIsDeadOrGhost("player") and true or false,
        ghost = type(UnitIsGhost) == "function" and UnitIsGhost("player") and true or false,
        selfCombat = inCombat(),
        groupCombat = groupInCombat(),
        encounter = E.Encounter and E.Encounter.isActive and E.Encounter.isActive() and true or false,
    }
end

function D.currentState()
    return D.sendState(D.readInputs())
end

function D.pendingMessages() return pendingCount() end

---------------------------------------------------------------------------------------------------- the button

local GREY = { 0.6, 0.6, 0.6 }
local GOLD = { 1, 0.82, 0 }

local function locked()
    return type(InCombatLockdown) == "function" and InCombatLockdown() and true or false
end

-- D.tooltipLines(state, knowsFishing, e, d, note) -> list of { text, kind } (kind: nil white, "grey", "warn").
-- Pure; the buttons' OnEnter prints it.
function D.tooltipLines(state, knowsFishing, e, d, note)
    local out = { { "Send to combat log", "title" } }
    if state.waiting > 0 then
        out[#out + 1] = { string.format("Waiting: %.0f boss result(s), %.0f drop(s).", e or 0, d or 0), "grey" }
        out[#out + 1] = { "Click about once a second until it says nothing waiting.", "grey" }
        if not knowsFishing then
            out[#out + 1] = { "This character hasn't learned Fishing: press any ability on cooldown instead.", "warn" }
        end
    else
        out[#out + 1] = { "Nothing is waiting. Boss results and drops go out by themselves on failed casts in a raid or party instance.", "grey" }
    end
    if note then out[#out + 1] = { note, "warn" } end
    if not state.enabled and state.waiting > 0 and state.reason then out[#out + 1] = { state.reason, "warn" } end
    return out
end

local NOTE = {
    logging = "Combat logging is off. Turn it on with /combatlog.",
    standdown = "Another addon (the Frostmourne Logs Companion) is sending your data.",
    off = "Enrichment is off or paused. Turn it on with /wla enrich on.",
}

-- Tooltip of either button. The placeholder is only what the player sees when the secure button is hidden, i.e. in
-- combat (or while it is being brought back), so its reason is "In combat".
local function showTooltip(self)
    if type(GameTooltip) ~= "table" or not GameTooltip.SetOwner then return end
    local s = S
    local ui = s and s.ui
    if not ui then return end
    local R = WowLogsEnrich.Relay
    local why = R and R.canCarry and R.canCarry() or nil
    local e, d = laneSizes()
    local state = ui.state or D.currentState()
    if self == ui.slot and not ui.secureShown then
        state = { waiting = state.waiting, enabled = false, reason = "In combat. Send after the fight." }
    end
    local lines = D.tooltipLines(state, D.knowsFishing(), e, d, why and NOTE[why] or nil)
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    for i = 1, #lines do
        local text, kind = lines[i][1], lines[i][2]
        if kind == "title" then
            GameTooltip:SetText(text, 1, 1, 1)
        elseif kind == "warn" then
            GameTooltip:AddLine(text, 1, 0.5, 0.2, true)
        else
            GameTooltip:AddLine(text, 0.8, 0.8, 0.8, true)
        end
    end
    GameTooltip:Show()
end

local function hideTooltip()
    if type(GameTooltip) == "table" and GameTooltip.Hide then GameTooltip:Hide() end
end

---------------------------------------------------------------------------------------------------- combat logging

local function loggingIsOn()
    if type(LoggingCombat) ~= "function" then return false end
    local v = LoggingCombat()
    return (v and v ~= 0) and true or false
end

-- D.releaseLogging(why): turns combat logging off again, but only when a Send click turned it on and only once.
-- Safe to call at any time.
function D.releaseLogging(why)
    local s = S
    if not s or not s.weOn then return false end
    s.weOn, s.weOnAt = false, nil
    if s.logFrame then s.logFrame:SetScript("OnUpdate", nil) end
    if type(LoggingCombat) == "function" and loggingIsOn() then
        LoggingCombat(false)
        s.c.loggingOff = s.c.loggingOff + 1
    end
    s.lastRelease = why
    return true
end

-- D.checkRelease(): the release conditions that need no event: nothing waiting, keepalive lapsed, 10 minutes.
function D.checkRelease()
    local s = S
    if not s or not s.weOn then return end
    local R = WowLogsEnrich.Relay
    if pendingCount() == 0 then
        D.releaseLogging("empty")
    elseif R and R.keepaliveLeft and R.keepaliveLeft() <= 0 then
        D.releaseLogging("keepalive")
    elseif s.weOnAt and now() - s.weOnAt >= D.LOGGING_MAX_SEC then
        D.releaseLogging("timeout")
    end
end

-- D.onSurfaceClosed(): a window with a Send button was closed (the main window or the send window). Logging is
-- released unless the other one is still open.
function D.onSurfaceClosed()
    local s = S
    if not s or not s.weOn then return end
    local ui = s.ui
    local mainOpen = ui and ui.parent and ui.parent:IsShown()
    local W = WowLogsEnrich.SendWindow
    local winOpen = W and W.isShown and W.isShown()
    if not mainOpen and not winOpen then D.releaseLogging("closed") end
end

-- D.onSendClick(): PreClick of every Send button, before the secure cast. Owner rule 2026-12-19 (see header).
function D.onSendClick()
    local s = st()
    s.c.clicks = s.c.clicks + 1
    local R = WowLogsEnrich.Relay
    local why = R and R.canCarry and R.canCarry() or "off"
    if (why == nil or why == "logging") and type(LoggingCombat) == "function" then
        if not loggingIsOn() then
            LoggingCombat(true)
            s.c.loggingOn = s.c.loggingOn + 1
            s.weOn, s.weOnAt = true, now()
        elseif s.weOn then
            s.weOnAt = s.weOnAt or now()
        end
        if s.weOn and not s.logFrame then
            s.logFrame = CreateFrame("Frame")
            s.logFrame.acc = 0
        end
        if s.weOn and s.logFrame then
            s.logFrame:SetScript("OnUpdate", function(self, elapsed)
                self.acc = (self.acc or 0) + elapsed
                if self.acc < D.LOGGING_CHECK_SEC then return end
                self.acc = 0
                guarded("logging check", D.checkRelease)
            end)
        end
    end
    if R and R.requestKeepalive then guarded("click keepalive", R.requestKeepalive, D.CLICK_KEEPALIVE_SEC) end
end

-- D.createSendButton(name, parent, strata) -> a secure button that casts Fishing. Only out of combat lockdown
-- (callers check); attributes are set here, once.
function D.createSendButton(name, parent, strata)
    local button = CreateFrame("Button", name, parent, "SecureActionButtonTemplate,UIPanelButtonTemplate")
    if strata then button:SetFrameStrata(strata) end
    button:SetWidth(60); button:SetHeight(22)
    button:SetText("Send")
    button:RegisterForClicks("AnyUp")
    button:SetAttribute("type", "spell")
    button:SetAttribute("spell", D.spellName())
    -- PreClick (insecure, runs before the secure cast): logging on if needed, and the relay must be in scope when
    -- the cast fails.
    button:SetScript("PreClick", function() guarded("click", D.onSendClick) end)
    -- pacing swipe: cosmetic, a Cooldown sweep
    local cd = CreateFrame("Cooldown", nil, button, "CooldownFrameTemplate")
    cd:SetAllPoints(button)
    button:SetScript("PostClick", function()
        if type(CooldownFrame_SetTimer) == "function" then
            guarded("swipe", CooldownFrame_SetTimer, cd, now(), D.CLICK_PACE_SEC, 1)
        end
    end)
    return button
end

-- ensureSecure(ui): creates the main window's secure button (out of combat only; callers check). Parent UIParent,
-- own strata.
local function ensureSecure(ui)
    if ui.button then return ui.button end
    local button = D.createSendButton("WowLogsEnrichSendButton", UIParent, "FULLSCREEN_DIALOG")
    button:SetScript("OnEnter", showTooltip)
    button:SetScript("OnLeave", hideTooltip)
    button:Disable()
    button:Hide()
    ui.button = button
    return button
end

-- D.hideSecure(): hides the secure button and clears its points. Never touches it in lockdown.
function D.hideSecure()
    local ui = S and S.ui
    if not ui or not ui.button or locked() then return end
    if ui.secureShown then
        ui.button:Hide()
        ui.button:ClearAllPoints()
        ui.secureShown = false
    end
end

-- D.syncSecure(): shows the secure button (anchored to the placeholder) while the main window is shown and the
-- player is out of combat, hides it otherwise. A no-op in lockdown.
function D.syncSecure()
    local ui = S and S.ui
    if not ui or locked() then return end
    if ui.parent:IsShown() and not inCombat() then
        if not ui.secureShown then
            local b = ensureSecure(ui)
            b:ClearAllPoints()
            b:SetPoint("TOPLEFT", ui.slot, "TOPLEFT", 0, 0)
            b:SetPoint("BOTTOMRIGHT", ui.slot, "BOTTOMRIGHT", 0, 0)
            b:Show()
            ui.secureShown = true
            ui.enabled = nil   -- re-apply Enable/Disable below
        end
    else
        D.hideSecure()
    end
end

-- D.refreshUi(): redraws "N waiting" and the button state. Cheap; does nothing without the UI or while the main
-- window is hidden (OnShow redraws).
function D.refreshUi()
    local s = S
    local ui = s and s.ui
    if not ui or not ui.parent:IsShown() then return end
    local state = D.currentState()
    ui.state = state
    if state.waiting > 0 then
        ui.text:SetText(string.format("%.0f waiting", state.waiting))
        ui.text:SetTextColor(GOLD[1], GOLD[2], GOLD[3])
    else
        ui.text:SetText("Nothing waiting")
        ui.text:SetTextColor(GREY[1], GREY[2], GREY[3])
    end
    D.syncSecure()
    -- Enable/Disable only out of combat lockdown, and only when it changes.
    if ui.secureShown and not locked() and ui.enabled ~= state.enabled then
        ui.enabled = state.enabled
        if state.enabled then ui.button:Enable() else ui.button:Disable() end
    end
end

local function onEvent(self, event)
    if event == "PLAYER_REGEN_DISABLED" then
        guarded("hide secure", D.hideSecure)
    elseif event == "PLAYER_REGEN_ENABLED" then
        guarded("refresh", D.refreshUi)
    end
end

-- D.attach(parent, onReady): builds "N waiting" and the plain placeholder button on the main window. onReady(text,
-- placeholder) is called once they exist; UI.lua puts both in the row. The secure button is created later, lazily,
-- out of combat, the first time the window is shown. Safe to repeat.
function D.attach(parent, onReady)
    local s = st()
    if s.ui then return end
    local text = parent:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    text:SetWidth(100)
    text:SetJustifyH("LEFT")
    text:SetText("Nothing waiting")

    local slot = CreateFrame("Button", "WowLogsEnrichSendSlot", parent, "UIPanelButtonTemplate")
    slot:SetWidth(60); slot:SetHeight(22)
    slot:SetText("Send")
    slot:Disable()
    slot:SetScript("OnEnter", showTooltip)
    slot:SetScript("OnLeave", hideTooltip)

    -- Plain frames only. The tick is a child of the main window: its OnUpdate/OnShow/OnHide run only with the window.
    local ctl = CreateFrame("Frame")
    ctl:SetScript("OnEvent", onEvent)
    local tick = CreateFrame("Frame", nil, parent)
    tick.acc = 0
    tick:SetScript("OnUpdate", function(self, elapsed)
        self.acc = (self.acc or 0) + elapsed
        if self.acc < D.REFRESH_SEC then return end
        self.acc = 0
        guarded("refresh", D.refreshUi)
    end)
    tick:SetScript("OnShow", function()
        ctl:RegisterEvent("PLAYER_REGEN_DISABLED")
        ctl:RegisterEvent("PLAYER_REGEN_ENABLED")
        guarded("refresh", D.refreshUi)
    end)
    tick:SetScript("OnHide", function()
        ctl:UnregisterEvent("PLAYER_REGEN_DISABLED")
        ctl:UnregisterEvent("PLAYER_REGEN_ENABLED")
        guarded("hide secure", D.hideSecure)
        guarded("surface closed", D.onSurfaceClosed)
    end)

    s.ui = { parent = parent, text = text, slot = slot, ctl = ctl, tick = tick, secureShown = false }
    if parent:IsShown() then
        ctl:RegisterEvent("PLAYER_REGEN_DISABLED")
        ctl:RegisterEvent("PLAYER_REGEN_ENABLED")
    end
    if onReady then guarded("onReady", onReady, text, slot) end
    D.refreshUi()
end

function D.ui() return S and S.ui or nil end

---------------------------------------------------------------------------------------------------- hooks

-- D.onEnqueue(kind): an E or D record was queued. Keeps the relay awake for the keepalive window (harmless) and
-- redraws the count. Never opens or schedules anything.
function D.onEnqueue(kind)
    local s = st()
    local R = WowLogsEnrich.Relay
    if not R.isStarted() then return end
    s.c.offered = s.c.offered + 1
    s.seq = s.seq + 1
    if R.requestKeepalive then R.requestKeepalive(R.KEEPALIVE_SEC) end
    guarded("refresh", D.refreshUi)
    local W = WowLogsEnrich.SendWindow
    if W and W.onQueued then guarded("send window", W.onQueued) end
end

-- D.enqueueSeq(): how many E/D messages were queued this session (the send window uses it to tell batches apart).
function D.enqueueSeq()
    return S and S.seq or 0
end

-- D.onLanded(kind): from the relay for every landed chunk.
function D.onLanded(kind)
    local s = S
    if not s then return end
    if kind == "E" or kind == "D" then
        s.c.landed = s.c.landed + 1
        guarded("refresh", D.refreshUi)
        guarded("logging check", D.checkRelease)
        local W = WowLogsEnrich.SendWindow
        if W and W.onLanded then guarded("send window", W.onLanded) end
    end
end

-- D.stop(): enrichment off, stand-down, taint. The button stays (it is a frame; it just shows nothing waiting).
function D.stop()
    local s = S
    if not s then return end
    guarded("release logging", D.releaseLogging, "stop")
    guarded("refresh", D.refreshUi)
end

function D.reset()
    D.stop()
    S = nil
end

function D.stats()
    local s = st()
    local out = { waiting = pendingCount(), lastError = s.lastError, fishing = D.knowsFishing(), hasButton = s.ui ~= nil and s.ui.button ~= nil, weTurnedLoggingOn = s.weOn and true or false }
    for k, v in pairs(s.c) do out[k] = v end
    return out
end
