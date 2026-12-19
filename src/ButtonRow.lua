-- Pure helpers for the main window's top row, no WoW API here (so they are unit-testable); UI.lua feeds them
-- measured widths / state and applies the results.
WowLogsButtonRow = {}

-- Lays out a row of items sized from their label widths, wrapping to extra rows.
-- textWidths[i]: measured label width; minWidths[i]: smallest width item i may have.
-- opts: contentWidth (row width available), gap (between items), height, rowGap, pad (horizontal padding added to
-- the label), pads (optional per-item override of pad, by index).
-- Returns { slots = { {x=, y=, w=, row=} ... }, rows = n, extra = height added below the first row }.
-- x is from the row's left edge, y is the downward offset from the first row's top.
function WowLogsButtonRow.Layout(textWidths, minWidths, opts)
  local contentWidth = opts.contentWidth
  local gap = opts.gap or 6
  local height = opts.height or 22
  local rowGap = opts.rowGap or 6
  local pad = opts.pad or 20
  local pads = opts.pads or {}

  local slots = {}
  local x, row = 0, 0
  for i = 1, #minWidths do
    local w = math.ceil(textWidths[i] or 0) + (pads[i] or pad)
    if w < minWidths[i] then w = minWidths[i] end
    if x > 0 and x + w > contentWidth then
      row = row + 1
      x = 0
    end
    slots[i] = { x = x, y = row * (height + rowGap), w = w, row = row }
    x = x + w + gap
  end
  return { slots = slots, rows = row + 1, extra = row * (height + rowGap) }
end

-- State of the "Enrich logs" checkbox from the Enrich module (E may be nil when it is not loaded).
-- Returns { checked, enabled, reason }: reason is set when the box is disabled.
function WowLogsButtonRow.EnrichCheckState(E)
  if type(E) ~= "table" or type(E.SetEnabled) ~= "function" or type(E.isEnabled) ~= "function" then
    return { checked = false, enabled = false, reason = "Not available: the enrichment module is not loaded." }
  end
  local st = type(E.status) == "function" and E.status() or nil
  if st and st.standDown then
    return { checked = E.isEnabled() and true or false, enabled = false,
      reason = "Not available right now: the Frostmourne Logs Companion is active and handles this instead." }
  end
  return { checked = E.isEnabled() and true or false, enabled = true }
end
