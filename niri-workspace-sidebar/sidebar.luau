--!nonstrict
-- Niri Workspace Sidebar: a thumbnail per workspace of this output, in
-- niri's order, with a tile per window: its icon and title over a preview
-- of the window (the app icon alone where there is no preview). Click a
-- thumbnail to go to its workspace, a tile to focus its window.
--
-- Dragging is niri's, with a patched niri (see "Drags"): a tile dragged
-- here becomes niri's own drag of its window, like a window dragged in the
-- overview. Over the overview, the window itself follows the pointer and
-- drops as niri drops it. Over the sidebar, the window's tile follows the
-- pointer, and letting go:
--   - anywhere on a workspace with windows, its label included: the window
--     becomes a column at the nearest gap between its columns, which lights
--     up, also on its own workspace (reordering);
--   - on an empty workspace: its frame lights up, and the window moves there;
--   - in the gap between two workspaces: onto a new workspace right there
--     (niri's empty last workspace is the "new workspace" at the end).
-- So what lights up is where the window lands. Spots where a drop would
-- change nothing (the window's own workspace and column, the gaps beside
-- a workspace it is alone on) light nothing, and letting go there does
-- nothing (see spots).
--
-- The thumbnails keep the screen's shape. A row wider than the screen is
-- scaled down to fit, so every window stays visible.
local MODEL = "niri-workspace-sidebar.model"
local OPEN = "niri-workspace-sidebar.open"
local DROP = "niri-workspace-sidebar.drop"
local DRAG = "niri-window"

-- ── Look ──────────────────────────────────────────────────────────────────
local CARD_W = 424 -- a thumbnail frame's width: the 480 px panel (plugin.toml) leaves ~440
local PAD = 5 -- inside a thumbnail's frame, around its label and windows
local LABEL_H = 16 -- a thumbnail's label strip, inside its frame
local LABEL_GAP = 3 -- between a thumbnail's label strip and its windows
local CARD_GAP = 14 -- between workspaces: the new-workspace drop gap
local TILE_GAP = 4 -- between columns, and a column gap's width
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
-- A window niri is dragging (see service.luau): { id, hover, mark, px, py,
-- tile } (see pointerAt, ghost), and `ended` once niri ends the drag, until
-- its drop arrives.
local drag = nil
-- The last tile drag handed to niri: { id, rx, ry }, where the tile was
-- grabbed as a fraction of its size (see handOff, ghost).
local handoff = nil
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

-- ── Spots ─────────────────────────────────────────────────────────────────
-- Where a drop of window `id` would move it. Not:
--   - onto its own workspace (as a whole);
--   - alone on its workspace: into the gaps just above and below that
--     workspace, nor onto the empty last workspace when it's alone on the
--     one before (it would end up where it is, or leave an empty one);
--   - alone in its column: into the column gaps on either side;
--   - anywhere over its own column (see card): letting go where the drag
--     started does nothing.
-- The drop handlers skip no-op drops too (see dropWindow).
local function spots(out, id)
  local from = id and locate(out, id) or nil
  if not from then
    local any = function() return true end
    return { card = any, gap = any, column = any }
  end
  local alone = windowCount(from.ws) == 1
  local single = not from.floating and not from.stacked
  local last = out.workspaces[#out.workspaces]
  return {
    from = from,
    card = function(ws)
      return not (ws.idx == from.ws.idx or (ws == last and alone and from.ws.idx == ws.idx - 1))
    end,
    gap = function(pos) -- a new workspace at `pos`
      return not (alone and (from.ws.idx == pos or from.ws.idx == pos - 1))
    end,
    column = function(ws, gap) -- before the gap-th column of `ws`
      return not (ws.idx == from.ws.idx and single and (from.col == gap or from.col == gap - 1))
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

-- value (from our render): "ws:<idx>", "new:<pos>" or "col:<idx>:<gap>".
local function dropWindow(out, id, value)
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

-- ── Drags ─────────────────────────────────────────────────────────────────
-- niri does all the dragging (niri patches, see service.luau), whether a
-- window is dragged in the overview or from a tile here: a tile's drag is
-- handed to niri as soon as it starts (handOff), and the host's own drag
-- ends there. While niri drags a window, the sidebar gets the pointer over
-- it, and niri hides the window there. An invisible graph over the whole
-- list reports where the pointer is (graphs are the one control that
-- does), the sidebar picks the spot under it, lights it, and draws the
-- window's tile under the pointer (see "Drag layers"). niri puts a window
-- let go over the sidebar back where it was and says so (DROP); then the
-- sidebar moves it there (dropWindow).

local function dragging()
  return drag and not drag.ended and drag or nil
end

-- A tile's drag started (the host's onDragStart, with where the tile was
-- grabbed as a fraction of its size): niri takes over the press, the host
-- gets a pointer leave, which ends its drag, and the window moves as if
-- grabbed at the same spot.
local function handOff(id, rx, ry)
  rx, ry = tonumber(rx) or 0.5, tonumber(ry) or 0.5
  handoff = { id = id, rx = rx, ry = ry }
  niri(string.format("interactive-move-window --id %d --ratio-x %.4f --ratio-y %.4f", id, rx, ry))
end

-- The pointer at (x, y) in the list, or gone (no regions): the drop value
-- there, the mark that shows it, and where the ghost goes. `regions` are
-- the list's workspaces and the gaps between them, top to bottom (see render).
local function pointerAt(regions, x, y)
  local d = dragging()
  if not d then return end
  local value, mark = nil, nil
  for i, r in ipairs(regions or {}) do
    if y >= r.top and (y < r.top + r.height or i == #regions) then
      value = r.pick(x, y - r.top)
      mark = value and r.mark(value) or nil
      if mark then mark.y += r.top end
      break
    end
  end
  d.hover, d.mark = value, mark
  if regions then d.px, d.py = x, y else d.px, d.py = nil, nil end
  render()
end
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

local function windowTitle(win)
  return win.title ~= "" and win.title or win.app_id
end

-- What a window's tile shows, and its fill and border, for `tile` and for
-- the ghost of a window dragged from the overview.
local function tileLook(win, w, h)
  local title = windowTitle(win)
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
  local look = {
    width = w,
    height = h,
    padding = TILE_PAD,
    radius = TILE_RADIUS,
    fill = win.focused and "surface_bright" or "surface_container_highest",
    borderWidth = 0,
    align = "center",
    justify = "center",
  }
  if win.urgent then
    look.border, look.borderWidth = "error", 2
  elseif win.focused then
    look.border, look.borderWidth = "primary", 2
  end
  return body, look
end

-- A window's tile. With a niri that can take over drags (MODEL.canDrag), a
-- drag source only for its start: the drag becomes niri's (handOff), so no
-- drop zone ever sees it. Otherwise just a button.
local function tile(win, w, h)
  local body, props = tileLook(win, w, h)
  props.key = "win-" .. win.id
  props.tooltip = windowTitle(win)
  props.onClick = function() niri("focus-window --id " .. win.id) end
  local d = dragging()
  if d and d.id == win.id then
    -- A window niri is dragging shows as a drag source does, and its
    -- ghost takes this size (see ghost).
    props.opacity = 0.4
    d.tile = { win = win, w = w, h = h }
  end
  if not (model and model.canDrag) then return ui.column(props, { body }) end
  props.dragType = DRAG
  props.payload = tostring(win.id)
  props.grabCursor = false
  props.onDragStart = function(rx, ry) handOff(win.id, rx, ry) end
  return ui.dragSource(props, { body })
end

-- The spot between two columns, as wide as the gap they leave anyway.
local function columnGap(gap, h, lit)
  return ui.column({ key = "gap-" .. gap, width = TILE_GAP, height = h, radius = 2, fill = lit and "primary" or nil }, {})
end

-- The row of a workspace's windows. It spans the whole frame (see card), so
-- that wherever the pointer is on a workspace with windows, over its label
-- too, a column gap is picked: a drop lands where a bar shows, never just
-- "somewhere on this workspace". Returns the row, whether it has column
-- gaps (`placing`: a niri that can place columns, and windows to place
-- between), and where they are: { gaps = { x of each gap's middle },
-- own = { x range of the column of the window niri is dragging } }.
local function thumbnail(out, ws, innerW, innerH, frameH, placing, sp, hover)
  -- Tiled columns, then floating windows, left to right.
  local tiled, floating = {}, {}
  for _, col in ipairs(ws.columns) do tiled[#tiled + 1] = { w = col.w, wins = col.wins } end
  for _, win in ipairs(ws.floating) do floating[#floating + 1] = { w = win.w, wins = { win } } end
  local groups = #tiled + #floating
  -- An empty workspace takes a drop on its thumbnail as a whole.
  placing = placing and groups > 0

  -- Placing: a gap before every column and after the last, then the
  -- floating windows, TILE_GAP apart. Otherwise TILE_GAP between groups.
  local between
  if placing then
    between = (#tiled + 1 + math.max(0, #floating - 1)) * TILE_GAP -- column gaps and float spacers
  else
    between = math.max(0, groups - 1) * TILE_GAP
  end
  local total = 0
  for _, g in ipairs(tiled) do total += g.w end
  for _, g in ipairs(floating) do total += g.w end
  local scale = (innerW - between) / math.max(out.width, total, 1)

  -- A column of tiles, as tall as the frame's content (label strip and
  -- windows), the tiles at the bottom.
  local groupH = frameH - 2 * PAD
  local function group(key, g)
    local w = math.max(TILE_MIN, math.floor(g.w * scale))
    local tiles = {}
    local rowGaps = TILE_GAP * (#g.wins - 1)
    for _, win in ipairs(g.wins) do
      local h = math.floor(win.h * scale - rowGaps / #g.wins)
      tiles[#tiles + 1] = tile(win, w, math.max(TILE_MIN, math.min(innerH, h)))
    end
    return ui.column({ key = key, height = groupH, justify = "end" }, {
      ui.column({ key = "tiles", height = innerH, gap = TILE_GAP, justify = "center" }, tiles),
    }), w
  end

  local children, widths = {}, {}
  local gapAt, colAt = {}, {} -- by gap or column: child index
  local function add(node, w)
    children[#children + 1] = node
    widths[#children] = w
  end
  if placing then
    local function gap(pos)
      add(columnGap(pos, innerH, hover == string.format("col:%d:%d", ws.idx, pos)), TILE_GAP)
      gapAt[pos] = #children
    end
    gap(1)
    for pos, g in ipairs(tiled) do
      add(group("col-" .. pos, g))
      colAt[pos] = #children
      gap(pos + 1)
    end
    for i, g in ipairs(floating) do
      if i > 1 then add(ui.row({ key = "space-" .. i, width = TILE_GAP }, {}), TILE_GAP) end
      add(group("float-" .. i, g))
    end
  else
    for pos, g in ipairs(tiled) do children[#children + 1] = group("col-" .. pos, g) end
    for i, g in ipairs(floating) do children[#children + 1] = group("float-" .. i, g) end
  end

  -- Where the gaps are, as the row lays its children out: centered, side by side.
  local geo = nil
  if placing then
    local width = 0
    for _, w in ipairs(widths) do width += w end
    local xs, x = {}, PAD + math.max(0, (CARD_W - 2 * PAD - width) / 2)
    for i, w in ipairs(widths) do
      xs[i] = x
      x += w
    end
    geo = { gaps = {} }
    for pos, i in pairs(gapAt) do geo.gaps[pos] = xs[i] + TILE_GAP / 2 end
    local from = sp and sp.from
    if from and from.ws.id == ws.id and from.col then
      local i = colAt[from.col]
      geo.own = { xs[i], xs[i] + widths[i] }
    end
  end

  -- The frame's full size; the windows sit at the bottom, under the label.
  return ui.row({
    key = "thumb-" .. ws.id,
    width = CARD_W,
    height = frameH,
    paddingH = PAD,
    paddingV = PAD,
    gap = placing and 0 or TILE_GAP,
    align = "end",
    justify = "center",
    onClick = function() niri("focus-workspace " .. ws.idx) end,
  }, children), placing, geo
end

-- The spot between two workspaces (a new one at `pos`). Also returns what
-- it picks for a dragged window (the gap or nothing) and its mark, in its
-- own pixels (see pointerAt).
local function workspaceGap(pos, sp)
  local value = "new:" .. pos
  local d = dragging()
  local lit = d and d.hover == value
  local pick = function() return sp.gap(pos) and value or nil end
  local mark = function()
    return { x = 0, y = 0, w = CARD_W, h = CARD_GAP, radius = THUMB_RADIUS, fill = "primary/0.12", border = "primary" }
  end
  return ui.column({
    key = "new-" .. pos,
    width = CARD_W,
    height = CARD_GAP,
    radius = THUMB_RADIUS,
    fill = lit and "primary/0.12" or nil,
    border = lit and "primary" or nil,
    borderWidth = lit and 2 or nil,
  }, {}), pick, mark
end

-- A workspace: one frame, its label strip at the top and its windows below.
-- A window dropped on it moves to the nearest column gap (see thumbnail),
-- or onto the workspace as a whole where there are none: an empty
-- workspace, or a niri that can't place columns. Then the frame lights up
-- as one rectangle, tinted and ringed. The active workspace's frame is a
-- softer ring than that, so a drop onto it still shows.
--
-- The windows' row fills the frame so that its column gaps line up with
-- the frame: the label is laid out after it and painted over its top
-- (translateY), where the row leaves room.
--
-- Also returns the frame's height, and what it picks for a dragged window
-- at a spot and the mark that shows it, in its own pixels (see pointerAt).
local function card(out, ws, isLast, innerW, innerH, placing, sp)
  local empty = #ws.columns == 0 and #ws.floating == 0
  local text = tostring(ws.idx)
  if ws.name then text = text .. "  " .. ws.name end
  if isLast and empty then text = text .. "  ·  " .. noctalia.tr("sidebar.new_workspace") end
  local frameH = PAD + LABEL_H + LABEL_GAP + innerH + PAD
  local d = dragging()
  local value = "ws:" .. ws.idx
  local row, places, geo = thumbnail(out, ws, innerW, innerH, frameH, placing, sp, d and d.hover)
  local focus = function() niri("focus-workspace " .. ws.idx) end
  -- The nearest gap the window would move to, nothing over its own column,
  -- else the frame.
  local pick = function(x)
    if not places then return sp.card(ws) and value or nil end
    if geo.own and x >= geo.own[1] and x <= geo.own[2] then return nil end
    local best, bestDist = nil, math.huge
    for pos, gx in pairs(geo.gaps) do
      local dist = math.abs(x - gx)
      if dist < bestDist and sp.column(ws, pos) then best, bestDist = pos, dist end
    end
    return best and string.format("col:%d:%d", ws.idx, best) or nil
  end
  -- The frame's ring, or a column gap's bar, as tall as the windows, at the
  -- frame's bottom.
  local mark = function(picked)
    if picked == value then
      return { x = 0, y = 0, w = CARD_W, h = frameH, radius = THUMB_RADIUS, border = "primary" }
    end
    local gx = geo and geo.gaps[tonumber(picked:match("^col:%d+:(%d+)$"))]
    return gx and { x = gx - TILE_GAP / 2, y = frameH - PAD - innerH, w = TILE_GAP, h = innerH, radius = 2, fill = "primary" }
      or nil
  end
  local lit = d and d.hover == value
  return ui.column({
    key = "ws-" .. ws.id,
    width = CARD_W,
    height = frameH,
    radius = THUMB_RADIUS,
    fill = lit and "primary/0.12" or "surface_container",
    border = lit and "primary" or (ws.active and "primary/0.5" or "outline_variant"),
    borderWidth = (lit or ws.active) and 2 or 1,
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
  }), frameH, pick, mark
end

-- ── Drag layers ───────────────────────────────────────────────────────────
-- Over the list while niri drags a window: the window's tile under the
-- pointer (its ghost), the mark of the spot it would drop on, and the
-- tracker, in that order. The host hit-tests whatever it paints, so the
-- tracker must be on top: a ghost over it would take the pointer away.
-- The ghost would also hide the thin bar of a column gap next to the
-- pointer, so the mark is drawn again over it. Each layer is a 1 px slot
-- at the end of the list, its content moved up over the list (translateY)
-- from where the slot starts (`base`), so the layers share the list's
-- coordinates. A slot can't be 0 px high: a flex of height 0 takes its
-- content's height (Flex::setSize), which would push the next slot down.

local GHOST_OPACITY = 0.96 -- as the host's preview of a dragged tile
local SLOT_H = 1

local function overlay(key, child)
  return ui.column({ key = key, width = CARD_W, height = SLOT_H }, { child })
end

-- The dragged window's tile under the pointer, held where its tile was
-- grabbed (a drag from the overview: by its middle), and kept inside the
-- list, as the host keeps its drag preview inside the panel.
local function ghost(d, listH, base)
  local t = d.tile
  if not (t and d.px) then return nil end
  local rx, ry = 0.5, 0.5
  if handoff and handoff.id == d.id then rx, ry = handoff.rx, handoff.ry end
  local body, props = tileLook(t.win, t.w, t.h)
  props.key = "ghost"
  props.opacity = GHOST_OPACITY
  props.translateX = math.clamp(d.px - rx * t.w, 0, math.max(0, CARD_W - t.w))
  props.translateY = math.clamp(d.py - ry * t.h, 0, math.max(0, listH - t.h)) - base
  return ui.column(props, { body })
end

local function markOver(d, base)
  local m = d.mark
  if not m then return nil end
  return ui.column({
    key = "mark",
    width = m.w,
    height = m.h,
    radius = m.radius,
    fill = m.fill,
    border = m.border,
    borderWidth = m.border and 2 or 0,
    translateX = m.x,
    translateY = m.y - base,
  }, {})
end

local function tracker(listH, regions, base)
  return ui.graph({
    key = "track",
    values = {},
    width = CARD_W,
    height = listH,
    lineWidth = 0,
    fillOpacity = 0,
    translateY = -base,
    onPointerMove = function(nx, ny)
      pointerAt(regions, (tonumber(nx) or 0) * CARD_W, (tonumber(ny) or 0) * listH)
    end,
    onPointerLeave = function() pointerAt(nil) end,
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
  local d = dragging()
  -- Spots for the dragged window, in the layout it goes back to when let
  -- go here (see syncDrag).
  local sp = spots(out, d and d.id)
  if d then d.tile = nil end
  -- The list, and where each workspace and gap sits in it, top to bottom.
  local children, regions, y, activeKey = {}, {}, 0, nil
  local function add(node, h, pick, mark)
    children[#children + 1] = node
    regions[#regions + 1] = { top = y, height = h, pick = pick, mark = mark }
    y += h
  end
  for i, ws in ipairs(out.workspaces) do
    -- A new workspace here would take this one's index.
    local gap, gapPick, gapMark = workspaceGap(ws.idx, sp)
    add(gap, CARD_GAP, gapPick, gapMark)
    local frame, frameH, framePick, frameMark = card(out, ws, i == #out.workspaces, innerW, innerH, placing, sp)
    add(frame, frameH, framePick, frameMark)
    if ws.active then activeKey = "ws-" .. ws.id end
  end
  if d then
    children[#children + 1] = overlay("ghost-layer", ghost(d, y, y))
    children[#children + 1] = overlay("mark-layer", markOver(d, y + SLOT_H))
    children[#children + 1] = overlay("track-layer", tracker(y, regions, y + 2 * SLOT_H))
  end
  panel.render(ui.scroll({
    flexGrow = 1,
    paddingH = 4,
    paddingV = 8,
    align = "center",
    justify = "center",
    revealKey = activeKey,
  }, {
    ui.column({ key = "list", width = CARD_W, gap = 0 }, children),
  }))
end

-- ── Lifecycle ─────────────────────────────────────────────────────────────
-- Follows niri's drag (model.drag). The model holds still during it, so
-- `out` is the layout the window goes back to when dropped here.
local function syncDrag()
  local id = type(model) == "table" and model.drag or nil
  if id then
    if not drag or drag.id ~= id or drag.ended then drag = { id = id, out = currentOutput() } end
  elseif drag then
    drag.ended = true -- its drop, if any, is on its way
    handoff = nil
  end
end

noctalia.state.watch(MODEL, function(value)
  model = value
  syncDrag()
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
  syncDrag()
  -- Opened just after the overview closed again: follow it.
  if type(model) == "table" and model.overview == false then
    panel.close()
    return
  end
  render()
end

-- niri put a window let go over a Noctalia panel back where it was: if it
-- was over a spot here, it goes there.
noctalia.state.watch(DROP, function(value)
  if type(value) ~= "table" or not drag or drag.id ~= value.id then return end
  local hover, out = drag.hover, drag.out
  drag = nil
  if not isOpen then return end
  if hover and out then dropWindow(out, value.id, hover) end
  render()
end)

function onClose()
  isOpen = false
  handoff = nil
  noctalia.state.set(OPEN, false)
end
