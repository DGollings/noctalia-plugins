--!nonstrict
-- Niri Workspace Columns: one compositor cache shared by every widget
-- instance.
--
-- Adapted from the compositor service of the Niri Ribbon plugin
-- (luochen1990/niri-ribbon in noctalia-dev/community-plugins), MIT License,
-- Copyright (c) luochen1990, thatonecalculator; the MIT permission notice is
-- in this repository's LICENSE.
--
-- niri's event stream updates the cache, a full snapshot is fetched at
-- startup and once a minute. Publishes, per output,
-- its workspaces (in niri's order) and the tiled windows of its active
-- workspace, under the state key "output:<connector>" ("focused" for the
-- focused output).
local RESYNC_MS = 60000
local BATCH_MS = 33
local IDLE_MS = 1000

local windows, workspaces, outputs = nil, nil, nil
local revision = { windows = 0, workspaces = 0, outputs = 0 }
local published = {}
local pending = false -- a layout change waits for the next batch tick
local titlePending = false -- a title change waits for the next idle tick
local inFlight = false
local refreshOutputs = false
local lastSnapshot = -RESYNC_MS
local lastOutputFetch = -RESYNC_MS
local enabled = noctalia.commandExists("niri")

local function finite(value)
  return type(value) == "number" and value == value and math.abs(value) < math.huge
end

local function equal(a, b)
  if type(a) ~= type(b) then return false end
  if type(a) ~= "table" then return a == b end
  for k, v in pairs(a) do if not equal(v, b[k]) then return false end end
  for k in pairs(b) do if a[k] == nil then return false end end
  return true
end

local function window(value)
  local layout = type(value.layout) == "table" and value.layout or {}
  local pos = type(layout.pos_in_scrolling_layout) == "table" and layout.pos_in_scrolling_layout or {}
  local size = type(layout.tile_size) == "table" and layout.tile_size or {}
  -- Where the tile sits in the view. niri 26.04 reports null for tiled
  -- windows (fixed upstream by PR #4711); the widget then estimates.
  local viewPos = type(layout.tile_pos_in_workspace_view) == "table" and layout.tile_pos_in_workspace_view or {}
  return {
    id = value.id,
    workspace_id = value.workspace_id,
    floating = value.is_floating == true,
    title = type(value.title) == "string" and value.title or "",
    app_id = type(value.app_id) == "string" and value.app_id or "",
    column = finite(pos[1]) and pos[1] or nil,
    row = finite(pos[2]) and pos[2] or nil,
    width = finite(size[1]) and size[1] or nil,
    view_x = finite(viewPos[1]) and viewPos[1] or nil,
  }
end

local function workspace(value)
  return {
    id = value.id,
    idx = value.idx,
    name = type(value.name) == "string" and value.name or nil,
    output = value.output,
    is_active = value.is_active == true,
    is_focused = value.is_focused == true,
    is_urgent = value.is_urgent == true,
    active_window_id = finite(value.active_window_id) and value.active_window_id or nil,
  }
end

local function normalize(key, data)
  local result = {}
  if key == "windows" then
    for _, value in ipairs(data) do result[value.id] = window(value) end
  elseif key == "workspaces" then
    for _, value in ipairs(data) do result[value.id] = workspace(value) end
  else
    for name, value in pairs(data) do
      if type(value.logical) == "table" and finite(value.logical.width) then
        result[name] = { width = value.logical.width }
      end
    end
  end
  return result
end

local function changed(key)
  revision[key] = revision[key] + 1
  if not pending then
    pending = true
    noctalia.setUpdateInterval(BATCH_MS)
  end
end

local function replace(key, data)
  local next = normalize(key, data)
  local old = key == "windows" and windows or key == "workspaces" and workspaces or outputs
  if equal(old, next) then return end
  if key == "windows" then windows = next
  elseif key == "workspaces" then workspaces = next
  else outputs = next end
  changed(key)
end

local function publish()
  if not windows or not workspaces or not outputs then return end
  local views, focusedOutput = {}, nil
  for name, output in pairs(outputs) do
    views[name] = { width = output.width, workspaces = {}, windows = {} }
  end
  local count = {}
  for _, win in pairs(windows) do
    -- A window being dragged belongs to no workspace until it is dropped.
    local id = win.workspace_id
    if id ~= nil then count[id] = (count[id] or 0) + 1 end
  end
  for _, ws in pairs(workspaces) do
    local view = views[ws.output]
    if view then
      view.workspaces[#view.workspaces + 1] = { id = ws.id, idx = ws.idx, name = ws.name,
        is_active = ws.is_active, is_urgent = ws.is_urgent, occupied = (count[ws.id] or 0) > 0,
        active_window_id = ws.active_window_id }
      if ws.is_focused then focusedOutput = ws.output end
    end
  end
  for _, view in pairs(views) do
    table.sort(view.workspaces, function(a, b) return a.idx < b.idx end)
  end
  for _, win in pairs(windows) do
    local ws = workspaces[win.workspace_id]
    local view = ws and views[ws.output]
    if view and ws.is_active and not win.floating and win.column then
      view.windows[#view.windows + 1] = { id = win.id, column = win.column, row = win.row,
        width = win.width, view_x = win.view_x, title = win.title, app_id = win.app_id }
    end
  end
  for _, view in pairs(views) do
    table.sort(view.windows, function(a, b) return a.id < b.id end)
  end
  local nextPublished = { focused = views[focusedOutput] or {} }
  for name, view in pairs(views) do nextPublished["output:" .. name] = view end
  for key, value in pairs(nextPublished) do
    if not equal(published[key], value) then noctalia.state.set(key, value) end
  end
  for key in pairs(published) do
    if nextPublished[key] == nil then noctalia.state.set(key, {}) end
  end
  published = nextPublished
end

local function fetch(keys)
  if inFlight then return end
  inFlight = true
  lastOutputFetch = noctalia.nowMs()
  if #keys > 1 then lastSnapshot = lastOutputFetch end
  local remaining = #keys
  for _, key in ipairs(keys) do
    local atRevision = revision[key]
    local function onResult(result)
      if result.exitCode == 0 and result.stdout ~= "" then
        local ok, data = pcall(noctalia.json.decode, result.stdout)
        -- An event received after this query began owns the newer state.
        if ok and type(data) == "table" and revision[key] == atRevision then replace(key, data) end
      end
      remaining = remaining - 1
      if remaining == 0 then inFlight = false end
    end
    if noctalia.runAsync("niri msg -j " .. key, onResult, 3000) == false then
      onResult({ exitCode = -1, stdout = "" })
    end
  end
end

local function onEventLine(line)
  local ok, event = pcall(noctalia.json.decode, line)
  if not ok or type(event) ~= "table" then return end
  if event.WindowsChanged then
    replace("windows", event.WindowsChanged.windows or {})
  elseif event.WorkspacesChanged then
    replace("workspaces", event.WorkspacesChanged.workspaces or {})
    refreshOutputs = true -- covers output hotplug and workspace migration
  elseif event.WindowOpenedOrChanged and windows then
    local next = window(event.WindowOpenedOrChanged.window)
    local old = windows[next.id]
    if not equal(old, next) then
      windows[next.id] = next
      if old and old.title ~= next.title then
        -- Terminals retitle constantly; only the tooltips show titles, so
        -- a retitle alone waits for the idle tick.
        old.title = next.title
        if equal(old, next) then
          titlePending = true
          return
        end
      end
      changed("windows")
    end
  elseif event.WindowClosed and windows then
    local id = event.WindowClosed.id
    if windows[id] then windows[id] = nil; changed("windows") end
  elseif event.WindowLayoutsChanged and windows then
    local any = false
    for _, pair in ipairs(event.WindowLayoutsChanged.changes or {}) do
      local win = windows[pair[1]]
      if win then
        local next = window({ id = win.id, workspace_id = win.workspace_id, is_floating = win.floating,
          title = win.title, app_id = win.app_id, layout = pair[2] })
        if not equal(win, next) then windows[win.id] = next; any = true end
      end
    end
    if any then changed("windows") end
  elseif event.WorkspaceActiveWindowChanged and workspaces then
    local value = event.WorkspaceActiveWindowChanged
    local ws = workspaces[value.workspace_id]
    local id = finite(value.active_window_id) and value.active_window_id or nil
    if ws and ws.active_window_id ~= id then
      ws.active_window_id = id
      changed("workspaces")
    end
  elseif event.WorkspaceActivated and workspaces then
    local value = event.WorkspaceActivated
    local active = workspaces[value.id]
    if active then
      for _, ws in pairs(workspaces) do
        if ws.output == active.output then ws.is_active = ws.id == value.id end
        if value.focused then ws.is_focused = ws.id == value.id end
      end
      changed("workspaces")
    end
  elseif event.WorkspaceUrgencyChanged and workspaces then
    local ws = workspaces[event.WorkspaceUrgencyChanged.id]
    if ws then
      ws.is_urgent = event.WorkspaceUrgencyChanged.urgent == true
      changed("workspaces")
    end
  elseif event.ConfigLoaded then
    refreshOutputs = true
  end
end

function update()
  if not enabled then return end
  local now = noctalia.nowMs()
  if not inFlight then
    if now - lastSnapshot >= RESYNC_MS then
      refreshOutputs = false
      fetch({ "windows", "workspaces", "outputs" })
    elseif refreshOutputs and now - lastOutputFetch >= IDLE_MS then
      refreshOutputs = false
      fetch({ "outputs" })
    end
  end
  if pending then
    pending = false
    titlePending = false
    publish()
    noctalia.setUpdateInterval(IDLE_MS)
  elseif titlePending then
    titlePending = false
    publish()
  end
end

noctalia.setUpdateInterval(IDLE_MS)
if enabled then
  fetch({ "windows", "workspaces", "outputs" })
  -- The host owns this process group. Reconnect after EOF; the new stream
  -- starts with full windows/workspaces snapshots.
  if not noctalia.runStream("while :; do niri msg -j event-stream; sleep 2; done", onEventLine) then
    noctalia.notifyError(noctalia.tr("name"), noctalia.tr("errors.no_events"))
  end
else
  noctalia.notifyError(noctalia.tr("name"), noctalia.tr("errors.no_niri"))
end
