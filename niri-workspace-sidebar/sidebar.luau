--!nonstrict
-- Niri Workspace Sidebar: a thumbnail per workspace of this output, in
-- niri's order, with a tile per window: its icon and title over a preview
-- of the window (the app icon alone where there is no preview). Click a
-- thumbnail to go to its workspace, a tile to focus its window. Drag a tile:
--   - onto a workspace's label: the window moves there, where niri puts it;
--   - into the gap between two workspaces: onto a new workspace right there
--     (niri's empty last workspace is the "new workspace" at the end);
--   - into a thumbnail, between its columns: it becomes a column at that
--     spot, also on its own workspace (reordering). That needs a niri with
--     `move-column-to-index --window-id` (MODEL.canPlace, see service.luau);
--     without it a thumbnail takes the window like its label does.
--
-- The thumbnails keep the screen's shape. A row wider than the screen is
-- scaled down to fit, so every window stays visible.
local MODEL = "niri-workspace-sidebar.model"
local OPEN = "niri-workspace-sidebar.open"
local DRAG = "niri-window"

-- ── Look ──────────────────────────────────────────────────────────────────
local CARD_W = 424 -- thumbnail width: the 480 px panel (plugin.toml) leaves ~440 for it and its drop ring
local PAD = 5 -- inside a thumbnail
local CARD_PAD = 4 -- around a card's label and thumbnail: room for its drop ring
local CARD_GAP = 14 -- between workspaces: the new-workspace drop gap
-- The gap's drop target reaches this far into the cards' padding, not into
-- a thumbnail, whose column gaps would otherwise compete with it.
local CARD_GAP_SLOP = CARD_PAD
local COLUMN_SLOP = 128 -- column gaps: the nearest one takes the drop (128 is the host's limit)
local TILE_GAP = 4
local TILE_MIN = 4
local TILE_PAD = 3
local TILE_RADIUS = 5
local THUMB_RADIUS = 8
local ICON_MAX = 48
local ICON_MIN = 12
local LABEL_SIZE = 12
-- A tile's header: app icon and title, above the preview.
local HEADER_H = 16
local HEADER_ICON = 13
local TITLE_SIZE = 10
local HEADER_MIN_W = 56 -- narrower or lower tiles show just the preview or icon
local HEADER_MIN_H = 44

-- ── State ─────────────────────────────────────────────────────────────────
local model = nil
local isOpen = false
local outputName = nil

-- A workspace name only for the moment it takes to put a new workspace in
-- place (see toNewWorkspace).
local SCRATCH_NAME = "niri-workspace-sidebar-new"

local function niri(action)
  noctalia.runAsync("niri msg action " .. action)
end

-- Runs actions in order, stopping at the first that fails.
local function niriChain(actions)
  local cmds = {}
  for i, action in ipairs(actions) do cmds[i] = "niri msg action " .. action end
  noctalia.runAsync(table.concat(cmds, " && "))
end

local function currentOutput()
  local outputs = model and model.outputs or {}
  if outputName and outputs[outputName] then return outputs[outputName] end
  local focused = noctalia.focusedOutputName()
  if focused and outputs[focused] then
    outputName = focused
    return outputs[focused]
  end
  for name, out in pairs(outputs) do
    outputName = name
    return out
  end
  return nil
end

-- ── Actions ───────────────────────────────────────────────────────────────
-- Workspace indices are niri's, on the focused output, which is the one the
-- sidebar shows (it opens there with the overview).

-- Where a window is: its workspace, and its column (position in the
-- workspace's list, 1-based) and whether it shares it, or that it floats.
local function locate(out, id)
  for _, ws in ipairs(out.workspaces) do
    for pos, col in ipairs(ws.columns) do
      for _, win in ipairs(col.wins) do
        if win.id == id then return { ws = ws, col = pos, stacked = #col.wins > 1 } end
      end
    end
    for _, win in ipairs(ws.floating) do
      if win.id == id then return { ws = ws, floating = true } end
    end
  end
  return nil
end

local function windowCount(ws)
  local n = #ws.floating
  for _, col in ipairs(ws.columns) do n += #col.wins end
  return n
end

local function toWorkspace(id, from, idx)
  if from.ws.idx == idx then return end
  niri(string.format("move-window-to-workspace --window-id %d --focus false %d", id, idx))
end

-- A new workspace at index `pos`. niri has no "new workspace at" action for
-- another window than the focused one, so: name the empty last workspace
-- (niri keeps a fresh one after it), move it to `pos` by that name, move the
-- window in, drop the name. Names, unlike indices, hold still while niri
-- removes a workspace the window leaves empty.
local function toNewWorkspace(out, id, from, pos)
  local last = out.workspaces[#out.workspaces]
  if not last then return end
  -- Alone on its workspace and next to it: it would end up where it is.
  if windowCount(from.ws) == 1 and (pos == from.ws.idx or pos == from.ws.idx + 1) then return end
  if pos >= last.idx then
    toWorkspace(id, from, last.idx)
    return
  end
  local name = SCRATCH_NAME
  noctalia.runAsync(table.concat({
    "niri msg action unset-workspace-name " .. name .. ";", -- left over from an interrupted drop
    string.format("niri msg action set-workspace-name --workspace %d %s", last.idx, name),
    string.format("&& niri msg action move-workspace-to-index --reference %s %d", name, pos),
    string.format("&& niri msg action move-window-to-workspace --window-id %d --focus false %s;", id, name),
    "niri msg action unset-workspace-name " .. name,
  }, " "))
end

-- Column `gap` of workspace `idx`: before its gap-th column (#columns + 1:
-- after the last). The window arrives as its own column, then its column
-- moves to the spot by window id, so focus stays where it is.
local function toColumn(out, id, from, idx, gap)
  local target = nil
  for _, ws in ipairs(out.workspaces) do
    if ws.idx == idx then target = ws end
  end
  if not target then return end
  local actions, index = {}, gap
  if from.ws.id ~= target.id then
    -- A new column on the target (+1 column: `gap` still holds).
    actions[#actions + 1] = string.format("move-window-to-workspace --window-id %d --focus false %d", id, idx)
    if from.floating then actions[#actions + 1] = "move-window-to-tiling --id " .. id end
  elseif from.floating then
    actions[#actions + 1] = "move-window-to-tiling --id " .. id
  elseif from.stacked then
    -- Out of its column into a new one just left of it, which shifts the
    -- columns from there on by one: `gap` still holds.
    actions[#actions + 1] = "consume-or-expel-window-left --id " .. id
  else
    -- Its own column moves: the gaps on either side of it are where it is,
    -- and past it everything is one to the left once it's taken out.
    if gap == from.col or gap == from.col + 1 then return end
    if gap > from.col then index = gap - 1 end
  end
  actions[#actions + 1] = string.format("move-column-to-index --window-id %d %d", id, index)
  niriChain(actions)
end

-- payload: window id; value (from our render): "ws:<idx>", "new:<pos>" or
-- "col:<idx>:<gap>".
function onWindowDropped(payload, value)
  local id = tonumber(payload)
  local out = currentOutput()
  if not id or not out then return end
  local from = locate(out, id)
  if not from then return end
  local kind, a, b = string.match(value, "^(%a+):(%d+):?(%d*)$")
  a, b = tonumber(a), tonumber(b)
  if kind == "ws" and a then
    toWorkspace(id, from, a)
  elseif kind == "new" and a then
    toNewWorkspace(out, id, from, a)
  elseif kind == "col" and a and b and model and model.canPlace then
    toColumn(out, id, from, a, b)
  end
end

-- ── Render ────────────────────────────────────────────────────────────────
local function appIcon(win, size)
  local path = win.app_id ~= "" and noctalia.appIconPath(win.app_id, size) or nil
  return path and ui.image({ path = path, width = size, height = size, fit = "contain" }) or nil
end

local function header(win, title, w)
  local children = {}
  local icon = appIcon(win, HEADER_ICON)
  if icon then children[1] = icon end
  children[#children + 1] = ui.label({
    text = title,
    fontSize = TITLE_SIZE,
    maxLines = 1,
    maxWidth = w - (icon and HEADER_ICON + 4 or 0),
    color = win.focused and "on_surface" or "on_surface_variant",
    flexGrow = 1,
  })
  return ui.row({ key = "head", height = HEADER_H, gap = 4, align = "center" }, children)
end

local function tile(win, w, h)
  local title = win.title ~= "" and win.title or win.app_id
  local innerW, innerH = w - 2 * TILE_PAD, h - 2 * TILE_PAD
  local roomy = w >= HEADER_MIN_W and h >= HEADER_MIN_H
  local body
  if win.thumb and roomy then
    body = ui.column({ gap = 2 }, {
      header(win, title, innerW),
      ui.image({ path = win.thumb, width = innerW, height = innerH - HEADER_H - 2, fit = "cover", radius = 3 }),
    })
  elseif win.thumb then
    body = ui.image({ path = win.thumb, width = innerW, height = innerH, fit = "cover", radius = 3 })
  else
    -- No preview (yet, or a niri that can't capture windows): the app icon.
    local size = math.min(ICON_MAX, math.floor(math.min(innerW, innerH - (roomy and HEADER_H or 0)) * 0.6))
    local icon = size >= ICON_MIN and appIcon(win, size) or nil
    if roomy then
      body = ui.column({ gap = 2 }, {
        header(win, title, innerW),
        ui.column({ height = innerH - HEADER_H - 2, align = "center", justify = "center" }, { icon }),
      })
    else
      body = icon
    end
  end
  local border, borderWidth = nil, 0
  if win.urgent then
    border, borderWidth = "error", 2
  elseif win.focused then
    border, borderWidth = "primary", 2
  end
  return ui.dragSource({
    key = "win-" .. win.id,
    dragType = DRAG,
    payload = tostring(win.id),
    width = w,
    height = h,
    padding = TILE_PAD,
    radius = TILE_RADIUS,
    fill = win.focused and "surface_bright" or "surface_container_highest",
    border = border,
    borderWidth = borderWidth,
    align = "center",
    justify = "center",
    tooltip = title,
    grabCursor = false,
    onClick = function() niri("focus-window --id " .. win.id) end,
  }, { body })
end

-- A drop spot between two columns, as wide as the gap they leave anyway.
-- Its reach (hitSlop) covers the tiles beside it, so anywhere on a
-- thumbnail the nearest column gap takes the drop and lights up.
local function columnGap(ws, gap, h)
  return ui.dropZone({
    key = "gap-" .. gap,
    accepts = { DRAG },
    value = string.format("col:%d:%d", ws.idx, gap),
    onDrop = "onWindowDropped",
    width = TILE_GAP,
    height = h,
    radius = 2,
    hitSlop = COLUMN_SLOP,
  }, {})
end

local function thumbnail(out, ws, innerW, innerH, placing)
  -- Tiled columns, then floating windows, left to right.
  local tiled, floating = {}, {}
  for _, col in ipairs(ws.columns) do tiled[#tiled + 1] = { w = col.w, wins = col.wins } end
  for _, win in ipairs(ws.floating) do floating[#floating + 1] = { w = win.w, wins = { win } } end
  local groups = #tiled + #floating
  -- An empty workspace takes a drop on its thumbnail as a whole.
  placing = placing and groups > 0

  -- Placing: a gap before every column and after the last, then the
  -- floating windows. Otherwise just the gaps between groups.
  local spacers = placing and (#tiled + 1 + math.max(0, #floating - 1)) or math.max(0, groups - 1)
  local total = 0
  for _, g in ipairs(tiled) do total += g.w end
  for _, g in ipairs(floating) do total += g.w end
  local scale = (innerW - TILE_GAP * spacers) / math.max(out.width, total, 1)

  local function group(key, g)
    local w = math.max(TILE_MIN, math.floor(g.w * scale))
    local tiles = {}
    local rowGaps = TILE_GAP * (#g.wins - 1)
    for _, win in ipairs(g.wins) do
      local h = math.floor(win.h * scale - rowGaps / #g.wins)
      tiles[#tiles + 1] = tile(win, w, math.max(TILE_MIN, math.min(innerH, h)))
    end
    return ui.column({ key = key, gap = TILE_GAP, justify = "center" }, tiles)
  end

  local children = {}
  if placing then
    children[1] = columnGap(ws, 1, innerH)
    for pos, g in ipairs(tiled) do
      children[#children + 1] = group("col-" .. pos, g)
      children[#children + 1] = columnGap(ws, pos + 1, innerH)
    end
    for i, g in ipairs(floating) do
      if i > 1 then children[#children + 1] = ui.row({ key = "space-" .. i, width = TILE_GAP }, {}) end
      children[#children + 1] = group("float-" .. i, g)
    end
  else
    for pos, g in ipairs(tiled) do children[#children + 1] = group("col-" .. pos, g) end
    for i, g in ipairs(floating) do children[#children + 1] = group("float-" .. i, g) end
  end

  return ui.row({
    key = "thumb-" .. ws.id,
    width = innerW + 2 * PAD,
    height = innerH + 2 * PAD,
    padding = PAD,
    gap = placing and 0 or TILE_GAP,
    align = "center",
    justify = "center",
    radius = THUMB_RADIUS,
    fill = "surface_container",
    border = ws.active and "primary" or "outline_variant",
    borderWidth = ws.active and 2 or 1,
    onClick = function() niri("focus-workspace " .. ws.idx) end,
  }, children)
end

-- The drop spot between two workspaces (a new one at `pos`). While a window
-- hovers it, it opens to the window's height, like a new workspace making room.
local function workspaceGap(pos, w)
  return ui.dropZone({
    key = "new-" .. pos,
    accepts = { DRAG },
    value = "new:" .. pos,
    onDrop = "onWindowDropped",
    width = w,
    height = CARD_GAP,
    radius = THUMB_RADIUS + CARD_PAD,
    expandOnDrag = true,
    hitSlop = CARD_GAP_SLOP,
  }, {})
end

local function card(out, ws, isLast, innerW, innerH, placing)
  local empty = #ws.columns == 0 and #ws.floating == 0
  local text = tostring(ws.idx)
  if ws.name then text = text .. "  " .. ws.name end
  if isLast and empty then text = text .. "  ·  " .. noctalia.tr("sidebar.new_workspace") end
  return ui.dropZone({
    key = "ws-" .. ws.id,
    accepts = { DRAG },
    value = "ws:" .. ws.idx,
    onDrop = "onWindowDropped",
    gap = 4,
    -- The host marks the targeted zone with a tint and ring on the zone
    -- itself; the padding keeps them visible around the opaque thumbnail.
    padding = CARD_PAD,
    radius = THUMB_RADIUS + CARD_PAD,
    align = "center",
  }, {
    ui.label({
      text = text,
      fontSize = LABEL_SIZE,
      fontWeight = ws.active and "bold" or "normal",
      color = ws.urgent and "error" or (ws.active and "primary" or "on_surface_variant"),
      width = innerW + 2 * PAD,
    }),
    thumbnail(out, ws, innerW, innerH, placing),
  })
end

function render()
  if not isOpen then return end
  local out = currentOutput()
  if not out then
    panel.render(ui.column({ flexGrow = 1 }, {}))
    return
  end
  local innerW = CARD_W - 2 * PAD
  local innerH = math.max(TILE_MIN, math.floor(innerW * out.height / math.max(1, out.width)))
  local placing = model and model.canPlace == true
  local cardW = innerW + 2 * PAD + 2 * CARD_PAD
  local children, activeKey = {}, nil
  for i, ws in ipairs(out.workspaces) do
    -- A new workspace here would take this one's index.
    children[#children + 1] = workspaceGap(ws.idx, cardW)
    children[#children + 1] = card(out, ws, i == #out.workspaces, innerW, innerH, placing)
    if ws.active then activeKey = "ws-" .. ws.id end
  end
  panel.render(ui.scroll({
    flexGrow = 1,
    paddingH = 4,
    paddingV = 8,
    align = "center",
    justify = "center",
    revealKey = activeKey,
  }, children))
end

-- ── Lifecycle ─────────────────────────────────────────────────────────────
noctalia.state.watch(MODEL, function(value)
  model = value
  if not isOpen then return end
  if type(model) == "table" and model.overview == false then
    panel.close()
    return
  end
  render()
end)

function onOpen(context)
  isOpen = true
  outputName = noctalia.focusedOutputName()
  noctalia.state.set(OPEN, true)
  model = noctalia.state.get(MODEL)
  -- Opened just after the overview closed again: follow it.
  if type(model) == "table" and model.overview == false then
    panel.close()
    return
  end
  render()
end

function onClose()
  isOpen = false
  noctalia.state.set(OPEN, false)
end
