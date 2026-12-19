-- WowLogsEnrich.UI: the settings panel (Interface -> AddOns -> "WoW Logs"). The addon had no options panel,
-- so this adds one: the enrichment checkbox, a warning, and a live status line. The checkbox and the
-- /wla enrich command both go through WowLogsEnrich.SetEnabled. The panel frame carries no events; its
-- 1 s refresh script exists only while the panel is shown.
-- Lua 5.1 only: no goto, no // , no bit operators. State is created on first use, nothing runs at load.

WowLogsEnrich = WowLogsEnrich or {}
WowLogsEnrich.UI = WowLogsEnrich.UI or {}
local U = WowLogsEnrich.UI

local panel

local function statusText()
    local E = WowLogsEnrich
    local x = E.status()
    local lines = E.recordLines(x)
    return "Status: " .. x.text .. "\n" .. string.format("Queue: %.0f   Landed: %.0f chunks, %.0f messages",
        x.queue, x.landed, x.messagesLanded) .. "\n" .. table.concat(lines, "\n")
end

-- U.onRefresh: optional callback (the main window's "Enrich logs" checkbox); runs on every refresh, panel or not.
function U.refresh()
    if U.onRefresh then pcall(U.onRefresh) end
    if not panel then return end
    if panel.check then panel.check:SetChecked(WowLogsEnrich.isEnabled()) end
    if panel.statusText then panel.statusText:SetText(statusText()) end
end

local function onShowTick(self, elapsed)
    self.acc = (self.acc or 0) + elapsed
    if self.acc < 1 then return end
    self.acc = 0
    pcall(U.refresh)
end

function U.init()
    if panel or type(InterfaceOptions_AddCategory) ~= "function" then return false end
    panel = CreateFrame("Frame", "WowLogsEnrichOptions", UIParent)
    panel.name = "WoW Logs"

    local title = panel:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", 16, -16)
    title:SetText("WoW Logs - combat log enrichment")

    local check = CreateFrame("CheckButton", "WowLogsEnrichCheck", panel, "InterfaceOptionsCheckButtonTemplate")
    check:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -12)
    local label = _G["WowLogsEnrichCheckText"]
    if label then label:SetText("Enrich combat log (boss data, gear, talents, guild, positions, pets) for WoW Logs") end
    check:SetScript("OnClick", function(self)
        WowLogsEnrich.SetEnabled(self:GetChecked() and true or false)
    end)
    panel.check = check

    local note = panel:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    note:SetPoint("TOPLEFT", check, "BOTTOMLEFT", 4, -8)
    note:SetWidth(540)
    note:SetJustifyH("LEFT")
    note:SetText("Writes extra data into your combat log so the website can use it: boss health and how each fight "
        .. "ended, the gear, talents and glyphs of your character and of the players in your raid or party "
        .. "(read by inspecting them), their character names, classes, guild name and guild rank, "
        .. "where your group members stand on the map during boss fights (never enemies), "
        .. "and which pet belongs to which group member (read for comparison only). "
        .. "No chat, no whispers, no bag contents. Positions can be switched off alone with /wla enrich positions off. Off by default. Only active while /combatlog is on, inside raid or party instances. "
        .. "The data stays in your log file until you upload it.\n\n"
        .. "How it gets into the log: while you are in a raid or party instance (in combat or not), a long list of game error texts "
        .. "(the 'Spell failed' reasons such as 'Not yet recovered', 'Out of range', 'Interrupted', 'Can't do that while stunned', "
        .. "'Must have a fishing pole equipped') is replaced by the data, so your next failed cast writes it into the log. "
        .. "The red error text on screen is hidden for those messages, the originals are put back when nothing is left to send, "
        .. "and everything is restored when you leave the instance (after up to 2 minutes if data is still waiting) or turn this off. Nothing else is changed.\n\n"
        .. "The Send button: after a boss fight the last records can wait for your next failed cast. The Send button in the "
        .. "main window (/wla), next to 'Enrich logs', casts Fishing, which fails at once (take off a fishing pole first) and carries the data. "
        .. "You click it about once a second until it says nothing waiting; it never casts anything by itself, and it is greyed "
        .. "out while you are dead, you or your group are in combat, or a boss fight is going on.\n\n"
        .. "Warning: if you ever see an 'action blocked' popup naming this addon, turn it off. "
        .. "It stands down automatically while the Frostmourne Logs Companion is active.")

    local status = panel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
    status:SetPoint("TOPLEFT", note, "BOTTOMLEFT", 0, -16)
    status:SetWidth(540)
    status:SetJustifyH("LEFT")
    panel.statusText = status

    panel.refresh = U.refresh
    panel.okay = function() end
    panel.cancel = function() end
    panel.default = function() end
    panel:SetScript("OnShow", function(self)
        self.acc = 0
        self:SetScript("OnUpdate", onShowTick)
        pcall(U.refresh)
    end)
    panel:SetScript("OnHide", function(self) self:SetScript("OnUpdate", nil) end)

    InterfaceOptions_AddCategory(panel)
    U.refresh()
    return true
end

function U.open()
    if not panel or type(InterfaceOptionsFrame_OpenToCategory) ~= "function" then return false end
    InterfaceOptionsFrame_OpenToCategory(panel)
    InterfaceOptionsFrame_OpenToCategory(panel)   -- first call only opens the frame on 3.3.5a
    return true
end

function U.panel() return panel end

function U.reset() panel = nil end
