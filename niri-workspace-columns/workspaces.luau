--!nonstrict
-- Niri Workspace Columns: the workspace pills, and beneath the active one a strip
-- with a segment per column of its row: the focused column in the accent
-- color, the other columns on screen grey, those scrolled off screen hollow.
-- So three windows edge to edge plus one off to the right read as ■ ■ ■ □
-- under the workspace's number.
--
-- Click a pill to switch to that workspace, a segment to scroll its column
-- into view (hover one for its window titles). Wheel over the widget:
-- vertical switches workspace, horizontal moves between columns.

-- ── Look ──────────────────────────────────────────────────────────────────
-- Pill sizes as Noctalia's built-in workspaces widget draws them (16 px,
-- radius 6, 4 px apart, the active one at least 35 px wide).
local PILL = 16
local PILL_RADIUS = 6
local PILL_GAP = 4
local ACTIVE_MIN = 35
local LABEL_SIZE = 11
local ACTIVE_COLOR = "primary"
local OCCUPIED_COLOR = "secondary"
local EMPTY_COLOR = "secondary/0.55" -- as the built-in draws empty workspaces
local URGENT_COLOR = "error"

-- The strip: whole pixels throughout, so edges stay crisp. One screen width
-- of columns is 30 px, so three columns edge to edge fit a 40 px pill.
local SCREEN_PX = 30
local STRIP_MAX = 160 -- longer rows are scaled down to fit
local SEG_H = 4
local SEG_GAP = 2
local SEG_RADIUS = 1.5
local SEG_MIN = 3
local STRIP_INSET = 3 -- strip ends stay inside the pill's rounded ends
local STRIP_DROP = 2 -- space between pill and strip
local BAND = 8 -- height below the pill (the strip's click area) and above it
local ON_COLOR = "outline_variant"
local OFF_COLOR = "on_surface_variant"

-- ── niri layout, for the scroll estimate ──────────────────────────────────
-- niri 26.04 and older don't report where tiles sit in the view (niri PR
-- #4711 added it), so the strip then estimates which columns are on screen
-- the way niri scrolls. The widget settings should match niri's layout.
local function layoutSettings()
  local gaps = tonumber(noctalia.getConfig("gaps")) or 16
  local center = noctalia.getConfig("center_focused_column")
  if center ~= "always" and center ~= "on-overflow" then center = "never" end
  return gaps, center, noctalia.getConfig("always_center_single_column") == true
end

-- ── State ─────────────────────────────────────────────────────────────────
local snapshot = nil
-- Per workspace id: { pos = estimated view offset, col = focused column index }
local estimates = {}

local function quote(s)
  return "'" .. string.gsub(s, "'", "'\\''") .. "'"
end

-- Run a niri action on this bar's output. focus-workspace and focus-column
-- act on the focused output, so focus this one first when it isn't.
local function act(action)
  local out = barWidget.outputName()
  local focused = noctalia.focusedOutputName()
  local prefix = ""
  if out and focused and out ~= focused then
    prefix = "niri msg action focus-monitor " .. quote(out) .. " && "
  end
  noctalia.runAsync(prefix .. "niri msg action " .. action)
end

-- ── Columns and the estimated view ────────────────────────────────────────
-- Returns the active workspace's columns, sorted, each with x/w (workspace
-- pixels), wins (top to bottom), onScreen, and active (holds focus).
local function columns(view, ws)
  local cols, byIndex = {}, {}
  for _, win in ipairs(view.windows or {}) do
    local c = byIndex[win.column]
    if not c then
      c = { index = win.column, w = win.width or 0, wins = {} }
      byIndex[win.column] = c
      cols[#cols + 1] = c
    end
    c.wins[#c.wins + 1] = win
  end
  if #cols == 0 then
    estimates[ws.id] = nil
    return cols
  end
  table.sort(cols, function(a, b) return a.index < b.index end)
  local GAPS, CENTER, CENTER_SINGLE = layoutSettings()
  -- A niri with PR #4711 reports where each tile in view sits (null for
  -- tiles off screen); then the strip is exact.
  local x, focusedCol, anchor = 0, nil, nil
  for _, c in ipairs(cols) do
    table.sort(c.wins, function(a, b) return (a.row or 0) < (b.row or 0) end)
    c.x = x
    x = x + c.w + GAPS
    for _, win in ipairs(c.wins) do
      if win.id == ws.active_window_id then focusedCol = c end
      if c.viewX == nil and win.view_x then c.viewX = win.view_x end
    end
    if c.viewX and not anchor then anchor = c end
  end

  local W = view.width or 1920
  local prev = estimates[ws.id]
  if anchor then
    for _, c in ipairs(cols) do
      local mid = c.viewX and c.viewX + c.w / 2
      c.onScreen = mid ~= nil and mid >= 0 and mid <= W
      c.active = c == focusedCol
    end
    -- Kept as the starting point should positions stop being reported.
    estimates[ws.id] = { pos = anchor.x - anchor.viewX,
      col = focusedCol and focusedCol.index or (prev and prev.col) }
    return cols
  end

  local pos
  if not focusedCol then
    pos = prev and prev.pos or 0 -- a floating window has focus: the row stays
  else
    -- What niri does when focus moves to a column: scroll just enough to
    -- show it, unless it doesn't fit on screen together with the previously
    -- focused column; then center it.
    local f = focusedCol
    local centered = f.x + f.w / 2 - W / 2
    local pad = math.min(math.max(0, (W - f.w) / 2), GAPS)
    local left, right = f.x - pad, f.x + f.w + pad - W
    pos = prev and prev.pos or 0
    if f.w >= W then pos = f.x
    elseif left < pos then pos = left
    elseif right > pos then pos = right end
    local p = prev and prev.col ~= f.index and byIndex[prev.col]
    if CENTER == "on-overflow" and p then
      local span = math.max(p.x + p.w, f.x + f.w) - math.min(p.x, f.x) + 2 * GAPS
      if span > W then pos = centered end
    end
    if CENTER == "always" and f.w < W then pos = centered end
    if CENTER_SINGLE and #cols == 1 then pos = centered end
  end
  estimates[ws.id] = { pos = pos, col = focusedCol and focusedCol.index or (prev and prev.col) }

  for _, c in ipairs(cols) do
    local mid = c.x + c.w / 2
    c.onScreen = mid >= pos and mid <= pos + W
    c.active = c == focusedCol
  end
  return cols
end


-- ── Animation ─────────────────────────────────────────────────────────────
-- Pill widths, segment widths and the strip's opacity ease toward their
-- targets (exponential ease-out, settled in about a quarter second): the
-- active pill grows and the previous one shrinks when switching workspace, a
-- new column's segment grows in, and the strip fades in under its pill.
-- Keys: "p<ws id>" pill width, "s<ws id>:<window id>" segment width (keyed
-- by the column's top window, so it follows the column when it moves),
-- "f<ws id>" strip opacity.
local ANIM_TAU_MS = 60
local cur, tgt = {}, {}
local animating, lastMs = false, 0
local drawn = false -- no animation for the first frame

local function step()
  local now = noctalia.nowMs()
  local k = 1 - math.exp(-math.min(64, math.max(0, now - lastMs)) / ANIM_TAU_MS)
  lastMs = now
  local moving = false
  for key, t in pairs(tgt) do
    local v = cur[key] or t
    v = v + (t - v) * k
    if math.abs(t - v) < (string.sub(key, 1, 1) == "f" and 0.01 or 0.3) then v = t else moving = true end
    cur[key] = v
  end
  return moving
end

local function settled()
  for key, t in pairs(tgt) do
    if cur[key] ~= t then return false end
  end
  return true
end

-- ── Layout (on every compositor change) ───────────────────────────────────
-- items: { ws, color, segs = { key, w, fill, border, index, tooltip } (active only) }
local items = {}

local function segments(ws, cols, viewWidth)
  local scale = SCREEN_PX / math.max(1, viewWidth)
  local natural = 0
  for _, c in ipairs(cols) do natural = natural + c.w * scale end
  local gaps = SEG_GAP * math.max(0, #cols - 1)
  local fit = math.min(1, (STRIP_MAX - gaps) / math.max(1, natural))
  local segs, width = {}, gaps
  for _, c in ipairs(cols) do
    local w = math.max(SEG_MIN, math.floor(c.w * scale * fit + 0.5))
    local titles = {}
    for _, win in ipairs(c.wins) do
      titles[#titles + 1] = win.title ~= "" and win.title or win.app_id
    end
    segs[#segs + 1] = {
      key = "s" .. ws.id .. ":" .. c.wins[1].id, w = w, index = c.index,
      fill = c.active and ACTIVE_COLOR or c.onScreen and ON_COLOR or nil,
      border = not (c.active or c.onScreen) and OFF_COLOR or nil,
      tooltip = table.concat(titles, "\n"),
    }
    width = width + w
  end
  return segs, width
end

local function layout()
  local live = {}
  for _, ws in ipairs(snapshot and snapshot.workspaces or {}) do live[ws.id] = true end
  for id in pairs(estimates) do
    if not live[id] then estimates[id] = nil end
  end
  items, tgt = {}, {}
  for _, ws in ipairs(snapshot and snapshot.workspaces or {}) do
    local item = { ws = ws }
    if ws.is_active then
      local segs, stripWidth = segments(ws, columns(snapshot, ws), snapshot.width or 1920)
      item.color, item.segs = ACTIVE_COLOR, segs
      tgt["p" .. ws.id] = math.max(ACTIVE_MIN, stripWidth + 2 * STRIP_INSET)
      tgt["f" .. ws.id] = 1
      for _, s in ipairs(segs) do
        tgt[s.key] = s.w
        if cur[s.key] == nil and drawn then cur[s.key] = 0 end
      end
      if cur["f" .. ws.id] == nil and drawn then cur["f" .. ws.id] = 0 end
    else
      item.color = ws.is_urgent and URGENT_COLOR or ws.occupied and OCCUPIED_COLOR or EMPTY_COLOR
      if not ws.name then tgt["p" .. ws.id] = PILL end -- named pills keep their text width
    end
    if cur["p" .. ws.id] == nil and drawn and tgt["p" .. ws.id] then cur["p" .. ws.id] = PILL end
    items[#items + 1] = item
  end
  for key in pairs(cur) do
    if tgt[key] == nil then cur[key] = nil end
  end
  if not drawn then
    for key, t in pairs(tgt) do cur[key] = t end
  end
end

-- ── Drawing (every animation frame) ───────────────────────────────────────
local function pill(ws, width, color)
  local label = ws.name or tostring(ws.idx)
  local idx = ws.idx
  local name = ws.name
  return ui.row({
    width = width, minWidth = PILL, height = PILL, radius = PILL_RADIUS, fill = color,
    paddingH = 4, align = "center", justify = "center",
    onClick = function() act("focus-workspace " .. (name and quote(name) or tostring(idx))) end,
  }, {
    ui.label({ text = label, fontSize = LABEL_SIZE, baseline = "inkCentered",
      color = color == ACTIVE_COLOR and "on_primary" or color == URGENT_COLOR and "on_error" or "on_secondary" }),
  })
end

local function value(key)
  local v = cur[key] or tgt[key]
  return v and math.floor(v + 0.5)
end

local function draw()
  local nodes = {}
  for _, item in ipairs(items) do
    local ws = item.ws
    if item.segs then
      local children, stripWidth = {}, SEG_GAP * math.max(0, #item.segs - 1)
      for _, s in ipairs(item.segs) do
        local w = math.max(0, value(s.key) or s.w)
        local index = s.index
        -- The whole band under the pill is the click target, not just the 4 px.
        children[#children + 1] = ui.column({
          width = w, height = BAND, gap = 0, padding = 0,
          onClick = function() act("focus-column " .. index) end,
          tooltip = s.tooltip,
        }, {
          ui.box({ width = w, height = STRIP_DROP, opacity = 0 }),
          ui.box({ width = w, height = SEG_H, radius = SEG_RADIUS, fill = s.fill,
            border = s.border, borderWidth = s.border and 1 or nil }),
        })
        stripWidth = stripWidth + w
      end
      -- The pill always encloses the strip, even while both are growing.
      local width = math.max(value("p" .. ws.id) or ACTIVE_MIN, stripWidth + 2 * STRIP_INSET)
      nodes[#nodes + 1] = ui.column({ width = width, gap = 0, padding = 0, align = "center" }, {
        ui.box({ width = width, height = BAND, opacity = 0 }),
        pill(ws, width, item.color),
        ui.row({ width = math.max(1, stripWidth), height = BAND, gap = SEG_GAP, padding = 0,
          opacity = cur["f" .. ws.id] or 1 }, children),
      })
    else
      nodes[#nodes + 1] = pill(ws, value("p" .. ws.id), item.color)
    end
  end
  if #nodes == 0 then
    barWidget.render(ui.row({ width = 1, height = PILL, gap = 0, padding = 0 }, {}))
    return
  end
  barWidget.render(ui.row({ gap = PILL_GAP, padding = 0, align = "center" }, nodes))
  drawn = true
end

function update()
  if not animating then return end
  animating = step()
  draw()
  if not animating then noctalia.setUpdateInterval(60000) end
end

-- ── Input ─────────────────────────────────────────────────────────────────
function onScroll(axis, steps, _startsGesture)
  if steps == 0 then return end
  if axis == "horizontal" then
    act(steps < 0 and "focus-column-left" or "focus-column-right")
  else
    act(steps < 0 and "focus-workspace-up" or "focus-workspace-down")
  end
end

-- ── Wiring ────────────────────────────────────────────────────────────────
local function apply(snap)
  snapshot = type(snap) == "table" and snap or nil
  layout()
  if not settled() and not animating then
    animating = true
    lastMs = noctalia.nowMs()
    noctalia.setUpdateInterval(16)
  end
  draw()
end

noctalia.setUpdateInterval(60000) -- state watches deliver the updates
local connector = barWidget.outputName()
local key = connector and ("output:" .. connector) or "focused"
noctalia.state.watch(key, apply)
apply(noctalia.state.get(key))
