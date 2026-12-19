-- Main window top row: width-measured layout with wrapping (src/ButtonRow.lua) and the "Enrich logs" checkbox
-- state / sync hook (WowLogsEnrich.UI.onRefresh). Pure logic only; UI.lua frame code itself is not run here.
-- Run with tests/enrich/run.js.

dofile("tests/enrich/load.lua")
dofile("src/ButtonRow.lua")
local Fake = dofile("tests/enrich/fakeclient.lua")
local E = WowLogsEnrich
local B = WowLogsButtonRow

local failures, checks = 0, 0
local function check(ok, label)
    checks = checks + 1
    if not ok then
        failures = failures + 1
        print("FAIL: " .. label)
    end
end
local function eq(a, b, label)
    check(a == b, label .. " (got " .. tostring(a) .. ", want " .. tostring(b) .. ")")
end

-- Current minimum widths of the seven buttons, in row order; the checkbox adds 30 px (box + gap) to its label.
local MIN = { 70, 100, 72, 86, 96, 108, 96 }
local function withCheck(minw) local t = { unpack(minw) }; t[#t + 1] = 1; return t end
local OPTS = { contentWidth = 684 }   -- 720 window - 2 * 18

local function xs(r) local t = {} for i, s in ipairs(r.slots) do t[i] = s.x end return table.concat(t, ",") end
local function ys(r) local t = {} for i, s in ipairs(r.slots) do t[i] = s.y end return table.concat(t, ",") end
local function ws(r) local t = {} for i, s in ipairs(r.slots) do t[i] = s.w end return table.concat(t, ",") end

-- narrow font (labels measured at or below what the fixed widths assumed): same x positions as the old chain
local narrow = { 30, 70, 40, 60, 68, 80, 62 }
local r = B.Layout(narrow, MIN, OPTS)
eq(xs(r), "0,76,182,260,352,454,568", "narrow: x positions identical to the old fixed chain")
eq(ws(r), "70,100,72,86,96,108,96", "narrow: widths are the old minimums")
eq(r.rows, 1, "narrow: one row"); eq(r.extra, 0, "narrow: no extra height")
eq(ys(r), "0,0,0,0,0,0,0", "narrow: all on row 0")

-- with the checkbox: 568 + 96 + 6 = 670, 670 + 85 > 684, so it takes a second row
local narrowC = { unpack(narrow) }; narrowC[8] = 55
local rc = B.Layout(narrowC, withCheck(MIN), { contentWidth = 684, pads = { [8] = 30 } })
eq(rc.slots[8].w, 85, "checkbox width = label 55 + 30")
eq(rc.slots[8].row, 1, "checkbox wraps to row 2"); eq(rc.slots[8].x, 0, "checkbox starts row 2 at x 0")
eq(rc.slots[8].y, 28, "row 2 is 22 + 6 below"); eq(rc.extra, 28, "extra height 28")
eq(xs(rc):sub(1, 24), "0,76,182,260,352,454,568", "the seven buttons keep their positions")

-- wide font (owner's client: export / rankings labels wider than assumed)
local wide = { 30, 70, 45, 62, 100, 118, 90 }
local rw = B.Layout(wide, MIN, OPTS)
eq(ws(rw), "70,100,72,86,120,138,110", "wide: widths follow the labels (text + 20, min kept)")
eq(xs(rw), "0,76,182,260,352,478,0", "wide: last button wraps")
eq(ys(rw), "0,0,0,0,0,0,28", "wide: last button one row down")
eq(rw.rows, 2, "wide: two rows"); eq(rw.extra, 28, "wide: extra 28")
local wideC = { unpack(wide) }; wideC[8] = 55
local rwc = B.Layout(wideC, withCheck(MIN), { contentWidth = 684, pads = { [8] = 30 } })
eq(rwc.slots[8].x, 116, "wide + checkbox: checkbox follows Guild Rankings on row 2 (110 + 6)")
eq(rwc.slots[8].row, 1, "wide + checkbox: still two rows")

-- very wide: three rows
local huge = {}
for i = 1, 8 do huge[i] = 200 end
local rh = B.Layout(huge, withCheck(MIN), { contentWidth = 684, pads = { [8] = 30 } })
eq(rh.rows, 3, "very wide: three rows"); eq(rh.extra, 56, "very wide: extra 56")
eq(xs(rh), "0,226,452,0,226,452,0,226", "very wide: three per row")
eq(ys(rh), "0,0,0,28,28,28,56,56", "very wide: row offsets")

-- an item wider than the content still gets placed (alone on its row); fractional widths round up
local one = B.Layout({ 800, 40.2 }, { 70, 70 }, OPTS)
eq(one.slots[1].x, 0, "oversized item stays at x 0"); eq(one.slots[2].row, 1, "next item wraps after it")
eq(B.Layout({ 40.2 }, { 10 }, OPTS).slots[1].w, 61, "ceil(40.2) + 20")
eq(B.Layout({ 0 }, { 70 }, OPTS).slots[1].w, 70, "unmeasured label (0 before show) keeps the minimum")

-- checkbox state
local st = B.EnrichCheckState(nil)
check(not st.enabled and not st.checked and st.reason, "module not loaded: disabled with a reason")
st = B.EnrichCheckState({ SetEnabled = function() end, isEnabled = function() return true end,
    status = function() return { standDown = true } end })
check(st.checked and not st.enabled and st.reason and st.reason:find("Companion"), "stand-down: disabled, reason names the Companion, still shows the setting")
st = B.EnrichCheckState({ SetEnabled = function() end, isEnabled = function() return false end,
    status = function() return { standDown = false } end })
check(not st.checked and st.enabled and st.reason == nil, "normal: enabled, unchecked, no reason")

-- sync through the real Enrich module: every state change reaches U.onRefresh (what UI.lua hooks)
do
    local W = Fake.install()
    Fake.resetModules()
    _G.WowLogsAddonDB = nil
    E.hooks.say = function() end
    local seen
    E.UI.onRefresh = function() seen = B.EnrichCheckState(E) end
    E.Init()
    E.SetEnabled(true)   -- "toggle in the main window" ends in this call
    check(seen and seen.checked and seen.enabled, "SetEnabled(true) refreshes the main checkbox state")
    seen = nil
    E.HandleCommand("off")   -- /wla enrich off
    check(seen and not seen.checked, "/wla enrich off refreshes the main checkbox state")
    seen = nil
    E.UI.refresh()   -- what the main window calls after its own toggle
    check(seen ~= nil, "UI.refresh runs the hook even with no settings panel")
    E.UI.onRefresh = function() error("boom") end
    E.SetEnabled(true)
    check(E.isEnabled(), "a failing hook does not break SetEnabled")
    E.UI.onRefresh = nil
end

print(string.format("buttonrow spec: %d checks, %d failures", checks, failures))
if failures > 0 then error("buttonrow spec failed") end
