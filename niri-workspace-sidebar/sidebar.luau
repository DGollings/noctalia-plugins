--!nonstrict
-- Niri Workspace Sidebar: a thumbnail per workspace of this output, in
-- niri's order, with a tile per window: its icon and title over a preview
-- of the window (the app icon alone where there is no preview). Click a
-- thumbnail to go to its workspace, a tile to focus its window. Drag a tile:
--   - anywhere onto a workspace with windows, its label included: the
--     nearest gap between its columns lights up, and the window becomes a
--     column at that spot, also on its own workspace (reordering). That needs
--     a niri with `move-column-to-index --window-id` (MODEL.canPlace, see
--     service.luau);
--   - onto an empty workspace, or any workspace with a niri without that
--     action: its frame lights up, and the window moves there, where niri
--     puts it;
--   - into the gap between two workspaces: onto a new workspace right there
--     (niri's empty last workspace is the "new workspace" at the end).
-- So what lights up is where the window lands. Spots where a drop would
-- change nothing (the window's own workspace and column, the gaps beside
-- a workspace it is alone on) light nothing, and letting go there does
-- nothing (see dropFilter).
--
-- The thumbnails keep the screen's shape. A row wider than the screen is
-- scaled down to fit, so every window stays visible.
local MODEL = "niri-workspace-sidebar.model"
local OPEN = "niri-workspace-sidebar.open"
local DRAG = "niri-window"

-- ── Look ──────────────────────────────────────────────────────────────────
local CARD_W = 424 -- a thumbnail frame's width: the 480 px panel (plugin.toml) leaves ~440
local PAD = 5 -- inside a thumbnail's frame, around its label and windows
local LABEL_H = 16 -- a thumbnail's label strip, inside its frame
local LABEL_GAP = 3 -- between a thumbnail's label strip and its windows
local CARD_GAP = 14 -- between workspaces: the new-workspace drop gap
-- Column gaps: the nearest one takes the drop. The host caps a zone's reach
-- (hitSlop) at 128 px, measured in the zone's own coordinates, so a gap half
-- as wide, painted twice as wide (scaleX), looks the same and reaches twice
-- as far sideways: from any spot of a frame, the middle of a maximized
-- window included (about 210 px from a gap), to the nearest gap.
local COLUMN_SLOP = 128
local GAP_SCALE = 2
local TILE_GAP = 4
local GAP_W = TILE_GAP / GAP_SCALE -- a column gap's layout width
local GAP_SIDE = (TILE_GAP - GAP_W) / 2 -- around it, so columns stay TILE_GAP apart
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

-- ── Drop filter ───────────────────────────────────────────────────────────
-- The host tells a drop zone only the dragged tile's drag type, and lights
-- up every zone that accepts it. So a tile's drag type says where its
-- window sits, and each zone accepts the types of the windows a drop there
-- would actually move:
--   - a window's own workspace doesn't take it;
--   - a window alone on its workspace: nor do the gaps just above and below
--     that workspace, nor the empty last workspace when it's alone on the
--     one before (it would end up where it is, or leave an empty one);
--   - a window alone in its column: nor do the column gaps on either side.
-- And over its own column, a window is caught by the column's invisible
-- zone (see thumbnail), so no gap further away lights up there, and letting go
-- where the drag started does nothing.
-- The host caps `accepts` at 16 types. With more, the types get coarser:
-- one per workspace (column gaps then take every window of a workspace
-- unless it's alone, and columns don't catch), then one for all windows
-- (everything takes every window). The drop handlers skip no-op drops
-- either way.
local MAX_ACCEPTS = 16

-- Returns tile types by window id, and the distinct kinds: { type, ws
-- (index), alone, col (the window's column), single (alone in it) }.
local function dragKinds(out, fine)
  local types, kinds, seen = {}, {}, {}
  local function add(win, t, ws, alone, col, single)
    types[win.id] = t
    if not seen[t] then
      seen[t] = true
      kinds[#kinds + 1] = { type = t, ws = ws.idx, alone = alone, col = col, single = single }
    end
  end
  for _, ws in ipairs(out.workspaces) do
    local alone = windowCount(ws) == 1
    for c, col in ipairs(ws.columns) do
      for _, win in ipairs(col.wins) do
        if fine then
          add(win, string.format("w%dc%d", ws.idx, c), ws, alone, c, #col.wins == 1)
        else
          add(win, "w" .. ws.idx, ws, alone, alone and 1 or nil, alone)
        end
      end
    end
    for _, win in ipairs(ws.floating) do
      add(win, fine and string.format("w%df", ws.idx) or ("w" .. ws.idx), ws, alone, nil, false)
    end
  end
  return types, kinds
end

local function dropFilter(out)
  local fine = true
  local types, kinds = dragKinds(out, true)
  if #kinds > MAX_ACCEPTS then
    fine = false
    types, kinds = dragKinds(out, false)
  end
  if #kinds > MAX_ACCEPTS then
    local all = {}
    for id in pairs(types) do all[id] = DRAG end
    local everything = function() return { DRAG } end
    return { fine = false, tile = all, card = everything, gap = everything, column = everything }
  end
  local function accepting(rejects)
    local list = {}
    for _, k in ipairs(kinds) do
      if not rejects(k) then list[#list + 1] = k.type end
    end
    return list
  end
  local last = out.workspaces[#out.workspaces]
  return {
    fine = fine, -- one type per column: columns can catch their own windows' drags
    tile = types,
    card = function(ws)
      return accepting(function(k)
        return k.ws == ws.idx or (ws == last and k.alone and k.ws == ws.idx - 1)
      end)
    end,
    gap = function(pos) -- a new workspace at `pos`
      return accepting(function(k) return k.alone and (k.ws == pos or k.ws == pos - 1) end)
    end,
    column = function(ws, gap) -- before the gap-th column of `ws`
      return accepting(function(k)
        return k.ws == ws.idx and k.single and (k.col == gap or k.col == gap - 1)
      end)
    end,
  }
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
    -- Alone on the workspace before the empty last one: moving it there
    -- would leave it where it is, or this one empty.
    local last = out.workspaces[#out.workspaces]
    if last and a == last.idx and from.ws.idx == a - 1 and windowCount(from.ws) == 1 then return end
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

-- A window's preview, drawn over the one before it. Each capture round gives
-- every preview a new file, and an image whose path changes draws nothing
-- until the new file is decoded, a frame or so later (Noctalia's
-- Image::setSourceFile clears first), so every preview used to blink at once.
-- The previous preview is still decoded, so it fills that frame. The latest
-- is laid out below it and moved back up over it.
local function preview(win, w, h)
  local function layer(key, path, dy)
    return ui.image({ key = key, path = path, width = w, height = h, fit = "cover", radius = 3, translateY = dy })
  end
  return ui.column({ key = "preview", width = w, height = h }, {
    layer("prev", win.prevThumb or win.thumb, 0),
    layer("now", win.thumb, -h),
  })
end

local function tile(win, w, h, dragType)
  local title = win.title ~= "" and win.title or win.app_id
  local innerW, innerH = w - 2 * TILE_PAD, h - 2 * TILE_PAD
  local roomy = w >= HEADER_MIN_W and h >= HEADER_MIN_H
  local body
  if win.thumb and roomy then
    body = ui.column({ gap = 2 }, {
      header(win, title, innerW),
      preview(win, innerW, innerH - HEADER_H - 2),
    })
  elseif win.thumb then
    body = preview(win, innerW, innerH)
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
    dragType = dragType,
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
local function columnGap(ws, gap, h, accepts)
  return ui.dropZone({
    key = "gap-" .. gap,
    accepts = accepts,
    value = string.format("col:%d:%d", ws.idx, gap),
    onDrop = "onWindowDropped",
    width = GAP_W,
    height = h,
    scaleX = GAP_SCALE,
    radius = 2,
    hitSlop = COLUMN_SLOP,
  }, {})
end

-- The row of a workspace's windows. It spans the whole frame (see card), so
-- that wherever the pointer is on a workspace with windows, over its label
-- too, the nearest column gap is in reach and lights up: a drop lands where
-- a bar shows, never just "somewhere on this workspace". Returns the row and
-- whether it has column gaps.
local function thumbnail(out, ws, innerW, innerH, frameH, placing, drops)
  -- Tiled columns, then floating windows, left to right.
  local tiled, floating = {}, {}
  for _, col in ipairs(ws.columns) do tiled[#tiled + 1] = { w = col.w, wins = col.wins } end
  for _, win in ipairs(ws.floating) do floating[#floating + 1] = { w = win.w, wins = { win } } end
  local groups = #tiled + #floating
  -- An empty workspace takes a drop on its thumbnail as a whole.
  placing = placing and groups > 0

  -- Placing: a gap before every column and after the last, then the
  -- floating windows, GAP_SIDE around everything. Otherwise TILE_GAP
  -- between groups.
  local between
  if placing then
    local gaps = #tiled + 1 + math.max(0, #floating - 1) -- column gaps and float spacers
    between = gaps * GAP_W + (gaps + groups - 1) * GAP_SIDE
  else
    between = math.max(0, groups - 1) * TILE_GAP
  end
  local total = 0
  for _, g in ipairs(tiled) do total += g.w end
  for _, g in ipairs(floating) do total += g.w end
  local scale = (innerW - between) / math.max(out.width, total, 1)

  -- A column of tiles, as tall as the frame's content (label strip and
  -- windows), the tiles at the bottom. With `catch`, it has a catcher: an
  -- invisible drop zone for the column's own windows that does nothing, so
  -- that over its own column a window lights nothing (no gap further away)
  -- and letting go where the drag started changes nothing (see dropFilter).
  -- It fills the strip above the tiles in layout, is spread over the whole
  -- column by scale (the host hit-tests what it paints), and sits under the
  -- tiles, so their clicks and drags still reach them.
  local groupH = frameH - 2 * PAD
  local capH = groupH - innerH
  local catch = placing and drops.fine
  local function group(key, g, tiledGroup)
    local w = math.max(TILE_MIN, math.floor(g.w * scale))
    local tiles = {}
    local rowGaps = TILE_GAP * (#g.wins - 1)
    for _, win in ipairs(g.wins) do
      local h = math.floor(win.h * scale - rowGaps / #g.wins)
      tiles[#tiles + 1] = tile(win, w, math.max(TILE_MIN, math.min(innerH, h)), drops.tile[win.id] or DRAG)
    end
    local parts = {}
    if catch and tiledGroup and capH > 0 then
      parts[1] = ui.dropZone({
        key = "catch",
        accepts = { drops.tile[g.wins[1].id] or DRAG },
        value = "stay",
        onDrop = "onWindowDropped",
        width = w,
        height = capH,
        opacity = 0,
        scaleY = groupH / capH,
        translateY = (groupH - capH) / 2,
        hitSlop = 0.01, -- any reach makes it compete with the gaps; inside itself it wins
      }, {})
    end
    parts[#parts + 1] = ui.column({ key = "tiles", height = innerH, gap = TILE_GAP, justify = "center" }, tiles)
    return ui.column({ key = key, height = groupH, justify = "end" }, parts)
  end

  local children = {}
  if placing then
    children[1] = columnGap(ws, 1, innerH, drops.column(ws, 1))
    for pos, g in ipairs(tiled) do
      children[#children + 1] = group("col-" .. pos, g, true)
      children[#children + 1] = columnGap(ws, pos + 1, innerH, drops.column(ws, pos + 1))
    end
    for i, g in ipairs(floating) do
      if i > 1 then children[#children + 1] = ui.row({ key = "space-" .. i, width = GAP_W }, {}) end
      children[#children + 1] = group("float-" .. i, g)
    end
  else
    for pos, g in ipairs(tiled) do children[#children + 1] = group("col-" .. pos, g) end
    for i, g in ipairs(floating) do children[#children + 1] = group("float-" .. i, g) end
  end

  -- The frame's full size; the windows sit at the bottom, under the label.
  return ui.row({
    key = "thumb-" .. ws.id,
    width = CARD_W,
    height = frameH,
    paddingH = PAD,
    paddingV = PAD,
    gap = placing and GAP_SIDE or TILE_GAP,
    align = "end",
    justify = "center",
    onClick = function() niri("focus-workspace " .. ws.idx) end,
  }, children), placing
end

-- The drop spot between two workspaces (a new one at `pos`). While a window
-- hovers it, it opens to the window's height, like a new workspace making room.
-- No reach beyond itself: inside a frame, its column gaps take the drop.
local function workspaceGap(pos, w, accepts)
  return ui.dropZone({
    key = "new-" .. pos,
    accepts = accepts,
    value = "new:" .. pos,
    onDrop = "onWindowDropped",
    width = w,
    height = CARD_GAP,
    radius = THUMB_RADIUS,
    expandOnDrag = true,
  }, {})
end

-- A workspace: one frame, its label strip at the top and its windows below.
-- The host shows a targeted zone by swapping its fill and border for a tint
-- and ring, so a frame that is itself a drop zone lights up as one
-- rectangle. It is one only where no spot can be picked: on an empty
-- workspace, or with a niri that can't place columns. Otherwise the column
-- gaps take every drop (see thumbnail). The active workspace's frame is a
-- softer ring than the drop ring, so a drop onto it still shows.
--
-- The windows' row fills the frame so that the column gaps are in reach
-- over the label too: the label is laid out after it and painted over its
-- top (translateY), where the row leaves room.
local function card(out, ws, isLast, innerW, innerH, placing, drops)
  local empty = #ws.columns == 0 and #ws.floating == 0
  local text = tostring(ws.idx)
  if ws.name then text = text .. "  " .. ws.name end
  if isLast and empty then text = text .. "  ·  " .. noctalia.tr("sidebar.new_workspace") end
  local frameH = PAD + LABEL_H + LABEL_GAP + innerH + PAD
  local row, places = thumbnail(out, ws, innerW, innerH, frameH, placing, drops)
  local focus = function() niri("focus-workspace " .. ws.idx) end
  return ui.dropZone({
    key = "ws-" .. ws.id,
    accepts = places and {} or drops.card(ws),
    value = "ws:" .. ws.idx,
    onDrop = "onWindowDropped",
    direction = "column",
    width = CARD_W,
    height = frameH,
    radius = THUMB_RADIUS,
    fill = "surface_container",
    border = ws.active and "primary/0.5" or "outline_variant",
    borderWidth = ws.active and 2 or 1,
  }, {
    row,
    ui.column({
      key = "label",
      width = CARD_W,
      height = LABEL_H,
      align = "center",
      justify = "center",
      translateY = PAD - frameH,
      onClick = focus,
    }, {
      ui.label({
        text = text,
        fontSize = LABEL_SIZE,
        fontWeight = ws.active and "bold" or "normal",
        color = ws.urgent and "error" or (ws.active and "primary" or "on_surface_variant"),
        width = innerW,
      }),
    }),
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
  local drops = dropFilter(out)
  local children, activeKey = {}, nil
  for i, ws in ipairs(out.workspaces) do
    -- A new workspace here would take this one's index.
    children[#children + 1] = workspaceGap(ws.idx, CARD_W, drops.gap(ws.idx))
    children[#children + 1] = card(out, ws, i == #out.workspaces, innerW, innerH, placing, drops)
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
