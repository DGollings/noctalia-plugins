--!nonstrict
-- Niri Workspace Sidebar: follows niri's windows, workspaces and overview,
-- publishes them for the sidebar, and opens the sidebar with the overview.
--
-- State keys (shared with sidebar.luau):
--   MODEL  { overview = bool, outputs = { [connector] = { width, height,
--            workspaces = { ws, ... } } } }, workspaces in niri's order,
--            each with its tiled columns and floating windows. A window's
--            `thumb` is the path of its latest preview, when there is one,
--            `prevThumb` the one before it, kept for a round (the sidebar
--            draws it under the latest, see sidebar.luau's preview).
--   OPEN   true while the sidebar is open; the sidebar sets it.
--   MODEL.drag  id of a window niri is dragging (a niri patch, see
--            below); the model holds still meanwhile.
--   DROP   { id, seq }: niri says that window was dropped on a Noctalia panel.
--   MODEL.canPlace  the running niri has `move-column-to-index --window-id`
--            (a local patch for now), so the sidebar can drop a window at a
--            column position. Asked of the compositor's own binary, found
--            through the pid in $NIRI_SOCKET: the `niri` on PATH can be newer
--            than the running compositor, and an older one would ignore the
--            unknown `window_id` and move the focused column instead.
--   MODEL.canDrag  the running niri has `interactive-move-window` (another
--            local patch), so a tile dragged in the sidebar becomes niri's
--            own drag of its window (see sidebar.luau's handOff).
--
-- Previews: while the overview is open, `grim -T <window id>` captures each
-- window (niri's toplevel identifiers are its window ids) as a small JPEG in
-- $XDG_RUNTIME_DIR. That needs a niri with the ext-image-copy-capture
-- toplevel source (newer than 26.04); without it, or without grim, the
-- sidebar shows app icons.
--
-- Drags: niri drags every window, whether from the overview or from a tile
-- (handed over, see MODEL.canDrag). A niri patch (WindowDragChanged and
-- WindowDroppedOnLayer events, niri-patches/2-window-drop-on-layer.patch)
-- lets the window reach the sidebar: it gets the pointer over it, and a
-- window let go there goes back where it was, for the sidebar to move.
-- The model stays as it was when the drag started, so the sidebar shows,
-- and drops into, the layout the window goes back to (niri takes the
-- window out while dragging it, and removes a workspace it leaves empty).
local MODEL = "niri-workspace-sidebar.model"
local OPEN = "niri-workspace-sidebar.open"
local DROP = "niri-workspace-sidebar.drop"
local PANEL = "dgollings/niri-workspace-sidebar:sidebar"

local BATCH_MS = 33 -- coalesces bursts of layout events into one publish
local IDLE_MS = 1000
local RETOGGLE_MS = 500 -- a toggle the panel hasn't answered yet is retried after this
local OUTPUTS_MS = 2000
local THUMB_REFRESH_MS = 3000 -- previews are retaken this often while the overview is open
local THUMB_MISSING_MS = 400 -- a window without a preview gets one this soon
local THUMB_SPAN = 960 -- a whole output's width in preview pixels (twice the sidebar's)

local windows, workspaces, outputs = {}, {}, {}
local overview = false
local pending = false
local lastToggle = -RETOGGLE_MS
local lastOutputs = -OUTPUTS_MS
local outputsWanted = true
local outputsInFlight = false
local enabled = noctalia.compositor.name() == "niri"

local thumbDir = nil
local thumbs = {} -- window id -> preview path
local prevThumbs = {} -- window id -> the preview before that, still on disk
local thumbSeq = 0
local captureInFlight = false
local lastCapture = -THUMB_REFRESH_MS
local captureFailed = false -- the last round produced nothing: retry on the next overview
local canCapture = enabled and noctalia.commandExists("grim")
local canPlace = false
local canDrag = false
local dragId = nil -- a window niri is dragging (the model holds still meanwhile)
local dropSeq = 0

local function finite(v)
  return type(v) == "number" and v == v and math.abs(v) < math.huge
end

local function pair(v)
  if type(v) == "table" and finite(v[1]) and finite(v[2]) then return v[1], v[2] end
  return nil, nil
end

local function window(v)
  local layout = type(v.layout) == "table" and v.layout or {}
  local col, row = pair(layout.pos_in_scrolling_layout)
  local w, h = pair(layout.tile_size)
  -- niri main (PR #4711) reports where tiles in view sit; null off screen,
  -- and always null on niri 26.04.
  local viewX = pair(layout.tile_pos_in_workspace_view)
  return {
    id = v.id,
    workspace_id = v.workspace_id,
    title = type(v.title) == "string" and v.title or "",
    app_id = type(v.app_id) == "string" and v.app_id or "",
    floating = v.is_floating == true,
    focused = v.is_focused == true,
    urgent = v.is_urgent == true,
    column = col,
    row = row,
    w = w,
    h = h,
    in_view = viewX ~= nil,
  }
end

local function workspace(v)
  return {
    id = v.id,
    idx = v.idx,
    name = type(v.name) == "string" and v.name or nil,
    output = v.output,
    active = v.is_active == true,
    focused = v.is_focused == true,
    urgent = v.is_urgent == true,
  }
end

local function changed()
  if not pending then
    pending = true
    noctalia.setUpdateInterval(BATCH_MS)
  end
end

-- Opens the sidebar with the overview; the sidebar closes itself when the
-- overview closes (a toggle from here could cross its close and reopen it).
-- The panel reports its state through OPEN; until it has answered a
-- toggle, don't send another.
local function reconcile(now)
  local open = noctalia.state.get(OPEN) == true
  if overview and not open and now - lastToggle >= RETOGGLE_MS then
    lastToggle = now
    noctalia.togglePanel(PANEL)
  end
end

local function buildOutput(name, out)
  local list = {}
  for _, ws in pairs(workspaces) do
    if ws.output == name then
      list[#list + 1] = { id = ws.id, idx = ws.idx, name = ws.name, active = ws.active,
        focused = ws.focused, urgent = ws.urgent, columns = {}, floating = {} }
    end
  end
  table.sort(list, function(a, b) return a.idx < b.idx end)
  local byId = {}
  for _, ws in ipairs(list) do byId[ws.id] = ws end

  for _, win in pairs(windows) do
    local ws = byId[win.workspace_id]
    if ws then
      local tile = { id = win.id, app_id = win.app_id, title = win.title, w = win.w or 0,
        h = win.h or 0, focused = win.focused, urgent = win.urgent, in_view = win.in_view, row = win.row or 0,
        thumb = thumbs[win.id], prevThumb = prevThumbs[win.id] }
      if win.floating or not win.column then
        ws.floating[#ws.floating + 1] = tile
      else
        local col = ws.columns[win.column]
        if not col then
          col = { index = win.column, w = 0, wins = {} }
          ws.columns[win.column] = col
        end
        col.w = math.max(col.w, tile.w)
        col.wins[#col.wins + 1] = tile
      end
    end
  end

  -- Columns keyed by niri's index become a dense, ordered list.
  for _, ws in ipairs(list) do
    local cols = {}
    for _, col in pairs(ws.columns) do cols[#cols + 1] = col end
    table.sort(cols, function(a, b) return a.index < b.index end)
    for _, col in ipairs(cols) do
      table.sort(col.wins, function(a, b) return a.row < b.row end)
    end
    ws.columns = cols
    table.sort(ws.floating, function(a, b) return a.id < b.id end)
  end
  return { width = out.width, height = out.height, workspaces = list }
end

local function publish()
  local shown = noctalia.state.get(MODEL)
  if dragId and type(shown) == "table" and shown.drag == dragId then return end -- holding still
  local model = { overview = overview, canPlace = canPlace, canDrag = canDrag, drag = dragId, outputs = {} }
  for name, out in pairs(outputs) do
    model.outputs[name] = buildOutput(name, out)
  end
  noctalia.state.set(MODEL, model)
end

local function fetchOutputs(now)
  if outputsInFlight then return end
  outputsInFlight = true
  outputsWanted = false
  lastOutputs = now
  local ok = noctalia.runAsync("niri msg -j outputs", function(result)
    outputsInFlight = false
    if result.exitCode ~= 0 then return end
    local decoded, data = pcall(noctalia.json.decode, result.stdout)
    if not decoded or type(data) ~= "table" then return end
    local next = {}
    for name, out in pairs(data) do
      local logical = type(out) == "table" and out.logical or nil
      if type(logical) == "table" and finite(logical.width) and finite(logical.height) then
        next[name] = { width = logical.width, height = logical.height }
      end
    end
    outputs = next
    changed()
  end, 3000)
  if ok == false then outputsInFlight = false end
end

local function quote(s)
  return "'" .. string.gsub(s, "'", "'\\''") .. "'"
end

-- See MODEL.canPlace and MODEL.canDrag above. A binary gone from the store
-- (after a GC) can't run, which reads as "no".
local function detectFeatures()
  local pid = string.match(noctalia.getenv("NIRI_SOCKET") or "", "%.(%d+)%.sock$")
  if not pid then return end
  local cmd = string.format(
    "exe=$(readlink /proc/%s/exe) || exit 1; "
      .. "\"$exe\" msg action move-column-to-index --help 2>/dev/null | grep -q -- --window-id && echo place; "
      .. "\"$exe\" msg action interactive-move-window --help >/dev/null 2>&1 && echo drag; true",
    pid
  )
  noctalia.runAsync(cmd, function(result)
    local out = result.exitCode == 0 and result.stdout or ""
    canPlace = string.find(out, "place", 1, true) ~= nil
    canDrag = string.find(out, "drag", 1, true) ~= nil
    changed()
  end, 5000)
end

-- ── Previews ──────────────────────────────────────────────────────────────

local function dropThumb(id)
  for _, t in ipairs({ thumbs, prevThumbs }) do
    if t[id] then
      noctalia.removeFile(t[id])
      t[id] = nil
    end
  end
end

-- One round: every window at once, in parallel. Files are numbered per round,
-- so the sidebar never shows a half-written one and each new path reloads.
local function capture(now)
  if captureInFlight or not thumbDir then return end
  thumbSeq += 1
  local jobs, cmd = {}, {}
  for id, win in pairs(windows) do
    local ws = workspaces[win.workspace_id]
    local out = ws and outputs[ws.output]
    if out then
      local file = string.format("%s/%d-%d.jpg", thumbDir, id, thumbSeq)
      local scale = math.min(0.5, THUMB_SPAN / math.max(1, out.width))
      jobs[#jobs + 1] = { id = id, file = file }
      cmd[#cmd + 1] = string.format("grim -T %d -s %.3f -t jpeg -q 85 %s 2>/dev/null &", id, scale, quote(file))
    end
  end
  if #jobs == 0 then return end
  captureInFlight = true
  lastCapture = now
  local ok = noctalia.runAsync(table.concat(cmd, " ") .. " wait", function()
    captureInFlight = false
    local any = false
    for _, job in ipairs(jobs) do
      if noctalia.fileExists(job.file) then
        if windows[job.id] then
          if prevThumbs[job.id] then noctalia.removeFile(prevThumbs[job.id]) end
          prevThumbs[job.id] = thumbs[job.id]
          thumbs[job.id] = job.file
          any = true
        else
          noctalia.removeFile(job.file) -- closed meanwhile
        end
      end
    end
    captureFailed = not any
    if any then changed() end
  end, 8000)
  if ok == false then captureInFlight = false end
end

local function wantsCapture(now)
  if not canCapture or not overview or captureInFlight or captureFailed then return false end
  if now - lastCapture >= THUMB_REFRESH_MS then return true end
  if now - lastCapture < THUMB_MISSING_MS then return false end
  for id in pairs(windows) do
    if not thumbs[id] then return true end
  end
  return false
end

local function onEvent(event, data)
  if event == "reset" then
    -- The connection dropped; a fresh snapshot follows.
    windows, workspaces = {}, {}
    changed()
    return
  end
  if type(data) ~= "table" then return end
  if event == "WindowsChanged" then
    windows = {}
    for _, v in ipairs(data.windows or {}) do windows[v.id] = window(v) end
    for id in pairs(thumbs) do
      if not windows[id] then dropThumb(id) end
    end
  elseif event == "WorkspacesChanged" then
    workspaces = {}
    for _, v in ipairs(data.workspaces or {}) do workspaces[v.id] = workspace(v) end
    outputsWanted = true -- covers hotplug and workspaces moving between outputs
  elseif event == "WindowOpenedOrChanged" then
    local win = window(data.window or {})
    if win.id == nil then return end
    if win.focused then
      for _, other in pairs(windows) do other.focused = false end
    end
    windows[win.id] = win
  elseif event == "WindowClosed" then
    windows[data.id] = nil
    dropThumb(data.id)
  elseif event == "WindowFocusChanged" then
    for id, win in pairs(windows) do win.focused = id == data.id end
  elseif event == "WindowUrgencyChanged" then
    local win = windows[data.id]
    if not win then return end
    win.urgent = data.urgent == true
  elseif event == "WindowLayoutsChanged" then
    for _, change in ipairs(data.changes or {}) do
      local win = windows[change[1]]
      if win then
        local next = window({ id = win.id, workspace_id = win.workspace_id, title = win.title,
          app_id = win.app_id, is_floating = win.floating, is_focused = win.focused,
          is_urgent = win.urgent, layout = change[2] })
        windows[win.id] = next
      end
    end
  elseif event == "WorkspaceActivated" then
    local target = workspaces[data.id]
    if not target then return end
    for _, ws in pairs(workspaces) do
      if ws.output == target.output then ws.active = ws.id == data.id end
      if data.focused then ws.focused = ws.id == data.id end
    end
  elseif event == "WorkspaceUrgencyChanged" then
    local ws = workspaces[data.id]
    if not ws then return end
    ws.urgent = data.urgent == true
  elseif event == "WindowDragChanged" then
    -- A drag starts: published at once, from the layout as it was before,
    -- as niri reports the window leaving it only after this event. A drag
    -- ends: published with the next batch, which has niri's report of
    -- where the window went (back, for a drop on the sidebar).
    dragId = type(data.id) == "number" and data.id or nil
    if dragId then
      publish()
      return
    end
  elseif event == "WindowDroppedOnLayer" then
    if data.namespace == "noctalia-panel" and type(data.id) == "number" then
      dropSeq += 1
      noctalia.state.set(DROP, { id = data.id, seq = dropSeq })
    end
    return
  elseif event == "OverviewOpenedOrClosed" then
    overview = data.is_open == true
    publish() -- right away: the sidebar closes itself on this
    local now = noctalia.nowMs()
    reconcile(now)
    if overview then
      captureFailed = false -- each overview tries again (niri may have been upgraded)
      if canCapture then capture(now) end
    end
    noctalia.setUpdateInterval(BATCH_MS)
    return
  else
    return
  end
  changed()
end

function update()
  if not enabled then return end
  local now = noctalia.nowMs()
  if outputsWanted and now - lastOutputs >= OUTPUTS_MS then fetchOutputs(now) end
  if wantsCapture(now) then capture(now) end
  if pending then
    pending = false
    publish()
  end
  reconcile(now)
  -- Poll quickly only while the sidebar hasn't caught up with the overview.
  local open = noctalia.state.get(OPEN) == true
  noctalia.setUpdateInterval(((overview and not open) or pending) and BATCH_MS or IDLE_MS)
end

if enabled then
  noctalia.state.set(OPEN, false) -- a reload closes the panel
  local runtime = noctalia.getenv("XDG_RUNTIME_DIR")
  if canCapture and runtime and runtime ~= "" then
    thumbDir = runtime .. "/noctalia-niri-workspace-sidebar"
    noctalia.mkdirAll(thumbDir)
    for _, name in ipairs(noctalia.listDir(thumbDir) or {}) do
      -- an earlier run's previews
      noctalia.removeFile(string.sub(name, 1, 1) == "/" and name or (thumbDir .. "/" .. name))
    end
  end
  noctalia.setUpdateInterval(BATCH_MS)
  detectFeatures()
  if not noctalia.compositor.subscribe(nil, onEvent) then
    noctalia.notifyError(noctalia.tr("name"), noctalia.tr("errors.no_events"))
  end
else
  noctalia.setUpdateInterval(60000)
end
