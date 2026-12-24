-- Main window table layout (src/UI.lua): after any sequence of view switches the shown cells of a row must sit where
-- the headers sit and hold the value of that header. Has its own small recording stub for the frame API
-- (fakeclient.lua drops widths). Run with tests/enrich/run.js.

if not unpack then unpack = table.unpack end

-- ---------------------------------------------------------------- frame stub: only what the loaded files call
local created -- every region of the current load, in creation order

local Region = {}
Region.__index = Region
local function newRegion(kind, parent, template)
    local r = setmetatable({ kind = kind, parent = parent, template = template, shown = true, text = "",
        justify = "CENTER", points = {}, scripts = {} }, Region)
    created[#created + 1] = r
    return r
end
function Region:SetPoint(point, rel, relPoint, x, y) self.points[point] = { rel = rel, relPoint = relPoint, x = x, y = y } end
function Region:ClearAllPoints() self.points = {} end
function Region:SetAllPoints() end
function Region:SetSize(w, h) self.width, self.height = w, h end
function Region:SetWidth(w) self.width = w end
function Region:GetWidth() return self.width or 0 end
function Region:SetHeight(h) self.height = h end
function Region:Show()
    local was = self.shown
    self.shown = true
    if not was and self.scripts.OnShow then self.scripts.OnShow(self) end
end
function Region:Hide() self.shown = false end
function Region:IsShown() return self.shown end
function Region:SetParent(p) self.parent = p end
function Region:SetText(t)
    self.text = t
    if self.kind == "EditBox" and self.scripts.OnTextChanged then self.scripts.OnTextChanged(self) end
end
function Region:GetText() return self.text end
function Region:GetStringWidth() return 40 end
function Region:GetFontString() return nil end
function Region:SetTextColor(r, g, b, a) self.color = { r, g, b, a } end
function Region:SetJustifyH(j) self.justify = j end
function Region:SetJustifyV() end
function Region:SetTexture() end
function Region:SetTexCoord() end
function Region:SetBlendMode() end
function Region:SetVertexColor() end
function Region:SetScript(name, fn) self.scripts[name] = fn end
function Region:SetFrameStrata() end
function Region:SetMovable() end
function Region:EnableMouse() end
function Region:RegisterForDrag() end
function Region:StartMoving() end
function Region:StopMovingOrSizing() end
function Region:SetBackdrop() end
function Region:SetBackdropColor() end
function Region:SetBackdropBorderColor() end
function Region:Enable() self.disabled = false end
function Region:Disable() self.disabled = true end
function Region:SetChecked(v) self.checked = v end
function Region:GetChecked() return self.checked end
function Region:SetAutoFocus() end
function Region:SetFontObject() end
function Region:SetTextInsets() end
function Region:ClearFocus() end
function Region:SetHighlightTexture() self.highlight = newRegion("Texture", self) end
function Region:GetHighlightTexture() return self.highlight end
function Region:CreateFontString() return newRegion("FontString", self) end
function Region:CreateTexture() return newRegion("Texture", self) end

local function installClient()
    created = {}
    _G.UIParent = newRegion("Frame")
    _G.CreateFrame = function(kind, name, parent, template)
        local f = newRegion(kind, parent, template)
        if name then _G[name] = f end
        if name and template == "InterfaceOptionsCheckButtonTemplate" then _G[name .. "Text"] = newRegion("FontString", f) end
        return f
    end
    _G.FauxScrollFrame_Update = function() end
    _G.FauxScrollFrame_GetOffset = function(f) return f.offset or 0 end
    _G.FauxScrollFrame_OnVerticalScroll = function(f, value, step, fn) f.offset = math.floor(value / step + 0.5); fn(f) end
    _G.strsplit = function(sep, s)
        local out = {}
        for part in (s .. sep):gmatch("([^" .. sep .. "]*)" .. sep) do out[#out + 1] = part end
        return unpack(out)
    end
    _G.time, _G.date = os.time, os.date
    _G.ReloadUI = function() end
    _G.CLASS_ICON_TCOORDS = { MAGE = { 0.25, 0.5, 0, 0.25 } }
end

-- ---------------------------------------------------------------- fixtures
local DICT = { [1] = "Mage", [2] = "Fire", [3] = "DPS", [4] = "Full", [5] = "TWENTY_FIVE_HC",
    [6] = "TEN_NM", [7] = "TWENTY_FIVE_NM", [8] = "TEN_HC" }

-- key,name,class,spec,role,ladder,raidId,raidName,bossId,bossName,difficulty,amount,percentile,rank,followed,trend,date
local PERF = {
    "k3,Cyra,1,2,3,4,1,x,1,x,7,7000.5,50.2,3,false,0,2026-12-03",
    "k1,Alba,1,2,3,4,1,x,1,x,5,9123.4,99.5,1,false,2.5,2026-12-01",
    "k5,Elke,1,2,3,4,1,x,1,x,8,100,10,5,false,4,2026-12-05",
    "k2,Brom,1,2,3,4,1,x,1,x,6,8000,76,2,false,-1.2,2026-12-02",
    "k4,Dorn,1,2,3,4,1,x,1,x,6,,,4,false,,",
}
-- key,name,class,spec,role,points,specPct,classPct,rolePct,rank,followed
local V2 = {
    "k2,Brom,1,2,3,70,,40,20,2,false",
    "k1,Alba,1,2,3,88.12,99.1,80,60.5,1,false",
    "k3,Cyra,1,2,3,55.5,51,31,11,3,false",
}
-- key,name,class,spec,raidId,raidName,bossId,bossName,difficulty,points,percentile,rank,followed
local OLD = {
    "k2,Brom,1,2,1,x,1,x,6,41.5,50,2,false",
    "k1,Alba,1,2,1,x,1,x,5,77.25,90,1,false",
}

local function perfRow(rank, name, diff, amount, pct, trend, latest)
    return { ["#"] = rank, Player = name, Role = "DPS", Ladder = "Full", Difficulty = diff, Amount = amount,
        ["%Best"] = pct, Trend = trend, Latest = latest }
end
local PERF_PREMIUM = {
    perfRow("1", "Alba", "25H", "9123.4", "99.5", "+2.5", "2026-12-01"),
    perfRow("2", "Brom", "10N", "8000.0", "76.0", "-1.2", "2026-12-02"),
    perfRow("3", "Cyra", "25N", "7000.5", "50.2", "~", "2026-12-03"),
    perfRow("4", "Dorn", "10N", "0.0", "0.0", "N/A", "-"),
    perfRow("5", "Elke", "10H", "100.0", "10.0", "+4.0", "2026-12-05"),
}
local PERF_FREE = {}
for i, r in ipairs(PERF_PREMIUM) do
    local c = {}
    for k, v in pairs(r) do c[k] = v end
    c.Trend, c.Latest = "DNA", "DNA"
    PERF_FREE[i] = c
end

local function v2Row(rank, name, points, sp, cp, rp)
    return { ["#"] = rank, Player = name, Role = "DPS", Points = points, ["Spec %"] = sp, ["Class %"] = cp, ["Role %"] = rp }
end
local V2_ROWS = {
    v2Row("1", "Alba", "88.12", "99.1%", "80.0%", "60.5%"),
    v2Row("2", "Brom", "70.00", "0.0%", "40.0%", "20.0%"),
    v2Row("3", "Cyra", "55.50", "51.0%", "31.0%", "11.0%"),
}
local OLD_ROWS = {
    { ["#"] = "1", Player = "Alba", Difficulty = "25H", Points = "77.25" },
    { ["#"] = "2", Player = "Brom", Difficulty = "10N", Points = "41.50" },
}

local HEADS = {
    perf = "#,Player,Role,Ladder,Difficulty,Amount,%Best,Trend,Latest",
    v2 = "#,Player,Role,Points,Spec %,Class %,Role %",
    old = "#,Player,Difficulty,Points",
}

local function payload(opts)
    local p = { updatedAt = 1000, dict = DICT, isPremium = true, pointsV2 = true, rows = V2, performanceRows = PERF }
    for k, v in pairs(opts or {}) do p[k] = v end
    return p
end

-- ---------------------------------------------------------------- driving
-- A fresh load of the addon files (the selected view is a local of UI.lua), window opened on the default Points view.
local function open(p)
    installClient()
    _G.WowLogsAddonDB = nil
    _G.WowLogsRankingsPayload = p or payload()
    for _, name in ipairs({ "Config", "DataStore", "Bridge", "ButtonRow", "UI" }) do
        dofile("src/" .. name .. ".lua")
    end
    WowLogsUI.Toggle()
end

local function find(pred)
    local out = {}
    for _, r in ipairs(created) do
        if pred(r) then out[#out + 1] = r end
    end
    return out
end
local function main() return _G.WowLogsRankFrame end
local function button(text) return find(function(r) return r.kind == "Button" and r.text == text end)[1] end
local function click(text) local b = button(text); b.scripts.OnClick(b) end
local function search(text) _G.WowLogsRankSearchBox:SetText(text) end
local function tableRows()
    return find(function(r) return r.kind == "Button" and not r.template and r.parent ~= main() end)
end
local function fontStringsOf(owner)
    return find(function(r) return r.kind == "FontString" and r.parent == owner end)
end
local function headerBar()
    return find(function(r) return r.kind == "Frame" and r.parent and r.parent.parent == main() end)[1]
end
local function shownHeaders()
    local out = {}
    for _, fs in ipairs(fontStringsOf(headerBar())) do
        local label = (fs.text:gsub("%s+$", ""))
        if fs.shown and label ~= "" then
            out[#out + 1] = { x = fs.points.LEFT.x, w = fs.width, justify = fs.justify, label = label }
        end
    end
    table.sort(out, function(a, b) return a.x < b.x end)
    return out
end
local function shownCells(row)
    local out = {}
    for _, fs in ipairs(fontStringsOf(row)) do
        if fs.shown then
            local n = 0
            for _ in pairs(fs.points) do n = n + 1 end
            local a = fs.points.LEFT
            out[#out + 1] = { x = a and a.x, w = fs.width, justify = fs.justify, text = fs.text, color = fs.color,
                anchored = n == 1 and a ~= nil and a.rel == row and a.relPoint == "LEFT" and a.y == 0 }
        end
    end
    table.sort(out, function(a, b) return (a.x or -1) < (b.x or -1) end)
    return out
end

-- ---------------------------------------------------------------- checks
local failures, checks, current, printed = 0, 0, "", 0
local function case(name) current, printed = name, 0 end
local function check(ok, label)
    checks = checks + 1
    if not ok then
        failures = failures + 1
        printed = printed + 1
        if printed <= 3 then print("FAIL [" .. current .. "] " .. label) end
    end
end
local function eq(a, b, label)
    check(a == b, label .. " (got " .. tostring(a) .. ", want " .. tostring(b) .. ")")
end

-- The invariant: header labels are those of the view; every shown row's cells match the headers one to one in
-- x / width / justify, hold that header's value and do not overlap. Rows past the expected ones are hidden.
local function verify(view, expected, step)
    local heads = shownHeaders()
    local labels = {}
    for i, h in ipairs(heads) do labels[i] = h.label end
    eq(table.concat(labels, ","), HEADS[view], step .. ": headers")
    local rows = tableRows()
    eq(#rows, 13, step .. ": row count")
    for i, row in ipairs(rows) do
        local want = expected[i]
        local at = step .. " row " .. i
        eq(row.shown, want ~= nil, at .. " shown")
        if want and row.shown then
            local cells = shownCells(row)
            eq(#cells, #heads, at .. ": number of shown cells")
            local right = -1
            for j, c in ipairs(cells) do
                local h = heads[j]
                check(c.anchored, at .. ": cell " .. j .. " has one LEFT anchor on its row")
                check(c.x and c.x >= right, at .. ": cell " .. j .. " at x " .. tostring(c.x) .. " overlaps the one before")
                right = (c.x or 0) + (c.w or 0)
                if h then
                    eq(c.x, h.x, at .. " " .. h.label .. ": x")
                    eq(c.w, h.w, at .. " " .. h.label .. ": width")
                    eq(c.justify, h.justify, at .. " " .. h.label .. ": justify")
                    eq(c.text, want[h.label], at .. " " .. h.label .. ": value")
                end
            end
        end
    end
end

local function colorOf(rowIndex, x)
    for _, c in ipairs(shownCells(tableRows()[rowIndex])) do
        if c.x == x and c.color then return string.format("%.3f,%.3f,%.3f", c.color[1], c.color[2], c.color[3]) end
    end
    return "none"
end
local TEXT, MUTED, PINK = "0.940,0.950,0.980", "0.760,0.800,0.870", "0.886,0.408,0.659"
local GREEN, RED, ACCENT = "0.310,0.880,0.470", "0.950,0.330,0.330", "0.390,0.580,0.950"

-- ---------------------------------------------------------------- cases
case("first Performance click after default Points")
open()
verify("v2", V2_ROWS, "points")
click("Performance")
verify("perf", PERF_PREMIUM, "performance")
eq(colorOf(1, 395), TEXT, "amount colour")
eq(colorOf(1, 450), PINK, "%Best colour")
eq(colorOf(1, 495), GREEN, "rising trend colour")
eq(colorOf(2, 495), RED, "falling trend colour")
eq(colorOf(1, 232), MUTED, "role colour")

case("V2 -> Performance -> V2 -> Performance")
open()
click("Performance")
verify("perf", PERF_PREMIUM, "performance 1")
click("Points")
verify("v2", V2_ROWS, "points 2")
eq(colorOf(1, 258), MUTED, "V2 role colour")
eq(colorOf(1, 302), PINK, "V2 points colour follows spec %")
eq(colorOf(1, 378), PINK, "V2 spec % colour")
click("Performance")
verify("perf", PERF_PREMIUM, "performance 2")

case("fewer V2 rows than Performance rows")
open(payload({ rows = { V2[2] } }))
verify("v2", { V2_ROWS[1] }, "points")
click("Performance")
verify("perf", PERF_PREMIUM, "performance")
click("Points")
verify("v2", { V2_ROWS[1] }, "points again")

case("search narrowed on Points, switch, search cleared")
open()
search("brom")
verify("v2", { V2_ROWS[2] }, "points narrowed")
click("Performance")
verify("perf", { PERF_PREMIUM[2] }, "performance narrowed")
search("")
verify("perf", PERF_PREMIUM, "performance cleared")
search("zzz")
verify("perf", {}, "no match")
search("")
click("Points")
verify("v2", V2_ROWS, "points cleared")

case("old (non-V2) points")
open(payload({ pointsV2 = false, rows = OLD }))
verify("old", OLD_ROWS, "points")
eq(colorOf(1, 494), ACCENT, "old points colour")
click("Performance")
verify("perf", PERF_PREMIUM, "performance")
click("Points")
verify("old", OLD_ROWS, "points again")

case("V2 -> old points in one session")
open()
_G.WowLogsRankingsPayload = payload({ pointsV2 = false, rows = OLD, updatedAt = 2000 })
click("Points")
verify("old", OLD_ROWS, "old points")
_G.WowLogsRankingsPayload = payload({ updatedAt = 3000 })
click("Points")
verify("v2", V2_ROWS, "V2 again")

case("free account")
open(payload({ isPremium = false }))
verify("v2", V2_ROWS, "points")
click("Performance")
verify("perf", PERF_FREE, "performance")
click("Points")
verify("v2", V2_ROWS, "points again")
click("Performance")
verify("perf", PERF_FREE, "performance again")

case("missing percentile / amount / trend only")
open(payload({ performanceRows = { PERF[5] } }))
click("Performance")
verify("perf", { PERF_PREMIUM[4] }, "premium")
open(payload({ performanceRows = { PERF[5] }, isPremium = false }))
click("Performance")
verify("perf", { PERF_FREE[4] }, "free")

case("empty payload")
open({ updatedAt = 0, players = {} })
verify("old", {}, "shipped placeholder, points")
click("Performance")
verify("perf", {}, "shipped placeholder, performance")
open({ updatedAt = 1000 })
verify("old", {}, "no row lists, points")
click("Performance")
verify("perf", {}, "no row lists, performance")
open(payload({ rows = {}, performanceRows = {} }))
verify("v2", {}, "empty lists, points")
click("Performance")
verify("perf", {}, "empty lists, performance")
open()
_G.WowLogsRankingsPayload = payload({ rows = {}, performanceRows = {}, updatedAt = 2000 })
click("Performance")
verify("perf", {}, "rows emptied after being shown")

case("close and reopen")
open()
WowLogsUI.Toggle()
check(not main():IsShown(), "closed")
WowLogsUI.Toggle()
check(main():IsShown(), "reopened")
verify("v2", V2_ROWS, "points reopened")
click("Performance")
WowLogsUI.Toggle()
WowLogsUI.Toggle()
verify("perf", PERF_PREMIUM, "performance reopened")

print(string.format("ui layout spec: %d checks, %d failures", checks, failures))
if failures > 0 then error("ui layout spec failed") end
