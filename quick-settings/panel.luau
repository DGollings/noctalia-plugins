--!nonstrict
-- Quick Settings: GNOME Shell's quick-settings menu, as a Noctalia plugin panel.
--
--   [battery]                 [screenshot] [settings] [lock] [power]
--   (speaker) ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━  >   (outputs)
--   (sun)     ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━      (backlight only)
--   [ Wi-Fi / Wired     > ]  [ Bluetooth         > ]
--   [ Power Mode        > ]  [ Night Light         ]
--   [ Do Not Disturb      ]  [ Caffeine            ]
--   | Standup        Now · until 10:15     (cam) |      (setting show_events: the
--   | Dentist        Tomorrow 09:00 – 09:30      |       next events, if any)
--   [ art  title / artist          |<  >  >| ]       (only while a player exists)
--   [ CPU    ~~~~~~ ]  [ Memory  ~~~~~~ ]             (setting show_system: the
--   [ GPU    ~~~~~~ ]  [ Network ~~~~~~ ]              last minute, from service.luau)
--
-- A pill's main part toggles; its arrow opens a submenu in place, under the
-- pill's row, as GNOME does: Wi-Fi networks or wired details, paired Bluetooth
-- devices, power profiles; the volume arrow lists the sound outputs. Each
-- submenu ends in a "... Settings" item that opens the control center's page.
-- State comes from Noctalia's IPC and the usual tools (wpctl, nmcli,
-- bluetoothctl, powerprofilesctl), read when the panel opens and every few
-- seconds while it is open: the plugin API has no getters for them. Caffeine
-- has no getter at all, so its pill tracks the toggles made here
-- (noctalia.state keeps that across openings).

local PILL_H = 48
local ICON = 18
local ROW_H = 40 -- submenu item
local MAX_ROWS = 7 -- items shown per submenu; the Settings row counts the rest
local REFRESH_EVERY = 3 -- seconds between state polls while open

local tr, trp = noctalia.tr, noctalia.trp

local st = {
  open = false,
  ticks = 0,
  volume = 0,
  muted = false,
  sink = false,
  volumeHoldUntil = 0, -- ignore polled volume while the slider was just moved
  backlight = nil, -- { dir = "/sys/class/backlight/x", max = n }
  brightness = 0,
  brightnessHoldUntil = 0,
  battery = nil, -- { pct = n, charging = bool }
  net = { kind = "none", title = tr("network.title"), subtitle = tr("state.disconnected"), active = false, wifi = false },
  bt = { known = false, on = false, device = nil },
  power = nil, -- active profile name, nil when power-profiles-daemon is absent
  powerChoices = { "power-saver", "balanced", "performance" },
  dnd = false,
  night = false,
  media = nil,
  artUrl = "",
  artPath = nil,
  expanded = nil, -- open submenu: "net", "bt", "power" or "audio"
  hovered = "",
  -- submenu contents, read only while that submenu is open
  btDevices = {}, -- { mac, name, icon, connected, battery }
  wifi = {}, -- { ssid, inUse, signal, secure }, best first
  knownWifi = {}, -- saved Wi-Fi connection names
  wired = {}, -- { dev, state, conn, ip }
  sinks = {}, -- { id, name, detail, default }
  busy = {}, -- item key -> "Connecting…" while a connect runs
  note = {}, -- item key -> "Couldn't connect" after a failure
}

local render -- forward declaration

-- ── helpers ────────────────────────────────────────────────────────────────

local function cornerScale()
  local v = noctalia.getSetting("shell.corner_radius_scale")
  return type(v) == "number" and v or 1.0
end

local function radius(r)
  return r * cornerScale()
end

local function run(argv, onDone, timeoutMs)
  noctalia.runAsync(argv, function(r)
    if onDone then
      onDone(r)
    end
  end, timeoutMs or 3000)
end

-- For state polls: a call that times out (a busy machine, a slow nmcli) keeps
-- the last known state instead of reading as "disconnected" / "off".
local function poll(argv, onDone, timeoutMs)
  noctalia.runAsync(argv, function(r)
    if not r.timedOut then
      onDone(r)
    end
  end, timeoutMs or 5000)
end

local function fire(argv)
  noctalia.runAsync(argv)
end

local function msg(...)
  return { "noctalia", "msg", ... }
end

local function trim(s)
  -- parenthesized: gsub also returns a count, which tonumber() would take as its base
  return ((s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function push(list, node)
  if node ~= nil then
    table.insert(list, node)
  end
end

-- One line of `nmcli -t` output: fields split on ':', with '\:' and '\\' unescaped.
local function splitTerse(line: string)
  local fields, cur, i = {}, {}, 1
  while i <= #line do
    local c = line:sub(i, i)
    if c == "\\" and i < #line then
      table.insert(cur, line:sub(i + 1, i + 1))
      i += 2
    elseif c == ":" then
      table.insert(fields, table.concat(cur))
      cur = {}
      i += 1
    else
      table.insert(cur, c)
      i += 1
    end
  end
  table.insert(fields, table.concat(cur))
  return fields
end

-- wpctl sink descriptions are long ("Navi 31 HDMI/DP Audio Digital Stereo (HDMI)
-- [Odyssey G93SC]"): name the device (or the monitor), and move the profile
-- part to a second line, as GNOME's output list does.
local SINK_KINDS = {
  { " Digital Stereo %(IEC958%)$", tr("sound.spdif") },
  { " Digital Stereo %(HDMI%s*%d*%)$", tr("sound.hdmi") },
  { " Analog Stereo$", tr("sound.analog") },
  { " Analog Surround [%d%.]+$", tr("sound.surround") },
  { " Pro$", tr("sound.pro") },
}
local function prettySink(desc)
  local monitor = desc:match("%[([^%]]+)%]%s*$")
  local base = desc:gsub("%s*%[[^%]]+%]%s*$", "")
  local kind = nil
  for _, k in ipairs(SINK_KINDS) do
    if base:find(k[1]) then
      kind = k[2]
      base = base:gsub(k[1], "")
      break
    end
  end
  if monitor then
    return monitor, (kind and (kind .. " · ") or "") .. base
  end
  return base, kind
end

local BT_GLYPH = {
  ["input-mouse"] = "mouse",
  ["input-keyboard"] = "keyboard",
  ["input-gaming"] = "device-gamepad-2",
  ["input-tablet"] = "device-mobile",
  ["audio-headset"] = "headset",
  ["audio-headphones"] = "headphones",
  ["audio-card"] = "device-speaker",
  ["phone"] = "device-mobile",
  ["computer"] = "device-laptop",
  ["video-display"] = "device-tv",
  ["printer"] = "printer",
}

local function wifiGlyph(signal)
  if signal >= 70 then
    return "wifi"
  elseif signal >= 45 then
    return "wifi-2"
  elseif signal >= 20 then
    return "wifi-1"
  end
  return "wifi-0"
end

local function onHover(state, key)
  local next = state == "true" and key or (st.hovered == key and "" or st.hovered)
  if next ~= st.hovered then
    st.hovered = next
    render()
  end
end

local function openPage(page)
  panel.close()
  fire(msg("panel-open", "control-center", page))
end

local PROFILE_LABEL = {
  ["power-saver"] = tr("power.power_saver"),
  balanced = tr("power.balanced"),
  performance = tr("power.performance"),
}
local PROFILE_GLYPH = {
  ["power-saver"] = "leaf",
  balanced = "gauge",
  performance = "bolt",
}

-- ── state ──────────────────────────────────────────────────────────────────

local function refreshVolume()
  if noctalia.nowMs() < st.volumeHoldUntil then
    return
  end
  poll({ "wpctl", "get-volume", "@DEFAULT_AUDIO_SINK@" }, function(r)
    local v = r.exitCode == 0 and tonumber(r.stdout:match("Volume:%s*([%d%.]+)")) or nil
    st.sink = v ~= nil
    if v and noctalia.nowMs() >= st.volumeHoldUntil then
      st.volume = math.min(1.5, v)
      st.muted = r.stdout:find("MUTED", 1, true) ~= nil
    end
    render()
  end)
end

local function refreshBacklight()
  local entries = noctalia.listDir("/sys/class/backlight")
  if not entries or #entries == 0 then
    st.backlight = nil
    return
  end
  local dir = "/sys/class/backlight/" .. entries[1]
  local max = tonumber(trim(noctalia.readFile(dir .. "/max_brightness") or ""))
  local cur = tonumber(trim(noctalia.readFile(dir .. "/brightness") or ""))
  if max and max > 0 and cur then
    st.backlight = { dir = dir, max = max }
    if noctalia.nowMs() >= st.brightnessHoldUntil then
      st.brightness = cur / max
    end
  end
end

local function refreshBattery()
  local entries = noctalia.listDir("/sys/class/power_supply") or {}
  st.battery = nil
  for _, name in ipairs(entries) do
    if name:match("^BAT") then
      local dir = "/sys/class/power_supply/" .. name
      local pct = tonumber(trim(noctalia.readFile(dir .. "/capacity") or ""))
      local status = trim(noctalia.readFile(dir .. "/status") or "")
      if pct then
        st.battery = { pct = pct, charging = status == "Charging" or status == "Full" }
        return
      end
    end
  end
end

local function refreshNetwork()
  poll({ "nmcli", "-t", "-f", "TYPE,STATE,CONNECTION", "device" }, function(r)
    local wifiDev, wifiConn, wiredConn = false, nil, nil
    for line in (r.stdout or ""):gmatch("[^\n]+") do
      local typ, state, conn = line:match("^([^:]*):([^:]*):(.*)$")
      if typ == "wifi" then
        wifiDev = true
        if state == "connected" then
          wifiConn = conn:gsub("\\:", ":")
        end
      elseif typ == "ethernet" and state == "connected" then
        wiredConn = conn:gsub("\\:", ":")
      end
    end
    poll({ "nmcli", "-t", "radio", "wifi" }, function(rr)
      local radioOn = trim(rr.stdout) == "enabled"
      if wifiConn then
        st.net = { kind = "wifi", title = tr("network.wifi"), subtitle = wifiConn, active = true, wifi = true }
      elseif wiredConn then
        st.net = { kind = "wired", title = tr("network.wired"), subtitle = tr("state.connected"), active = true, wifi = false }
      elseif wifiDev then
        st.net = { kind = "wifi", title = tr("network.wifi"), subtitle = radioOn and tr("state.not_connected") or tr("state.off"), active = radioOn, wifi = true }
      else
        st.net = { kind = "none", title = tr("network.title"), subtitle = tr("state.disconnected"), active = false, wifi = false }
      end
      render()
    end)
  end)
end

local function refreshBluetooth()
  poll(msg("bluetooth-status"), function(r)
    local s = trim(r.stdout)
    st.bt.known = s == "on" or s == "off"
    st.bt.on = s == "on"
    if not st.bt.on then
      st.bt.device = nil
      render()
      return
    end
    poll({ "bluetoothctl", "devices", "Connected" }, function(rr)
      local names = {}
      for name in (rr.stdout or ""):gmatch("Device %S+ ([^\n]+)") do
        table.insert(names, name)
      end
      st.bt.device = #names == 1 and names[1] or (#names > 1 and trp("bluetooth.devices", #names, { count = #names }) or nil)
      render()
    end, 2000)
  end)
end

local function refreshPower()
  poll({ "powerprofilesctl", "list" }, function(r)
    if r.exitCode ~= 0 then
      st.power = nil
      render()
      return
    end
    local choices, active = {}, nil
    -- "* balanced:" / "  performance:" lines; the indented detail lines under
    -- each ("    CpuDriver:\t...") don't match the anchored pattern.
    for line in (r.stdout or ""):gmatch("[^\n]+") do
      local mark, name = line:match("^([%* ]) ([%w%-]+):$")
      if name then
        table.insert(choices, 1, name) -- listed performance-first; GNOME shows saver-first
        if mark == "*" then
          active = name
        end
      end
    end
    if #choices > 0 then
      st.powerChoices = choices
    end
    st.power = active
    render()
  end)
end

local function refreshDnd()
  poll(msg("notification-dnd-status"), function(r)
    st.dnd = trim(r.stdout) == "on"
    render()
  end)
end

local function refreshMedia()
  local p = noctalia.mediaPlayer()
  st.media = p
  if not p or p.artUrl == "" then
    st.artUrl, st.artPath = "", nil
    return
  end
  if p.artUrl == st.artUrl then
    return
  end
  st.artUrl = p.artUrl
  st.artPath = nil
  local fileUrl = p.artUrl:match("^file://(.+)$")
  if fileUrl then
    st.artPath = fileUrl:gsub("%%(%x%x)", function(h)
      return string.char(tonumber(h, 16))
    end)
  elseif p.artUrl:match("^https?://") then
    local dir = noctalia.pluginDataDir()
    if dir then
      local name = "art-" .. tostring(#p.artUrl) .. "-" .. p.artUrl:sub(-24):gsub("[^%w]", "_")
      local dest = dir .. "/" .. name
      local url = p.artUrl
      noctalia.download(url, dest, function(ok)
        if ok and st.artUrl == url then
          st.artPath = dest
          render()
          -- Only the current cover is kept: drop the previous tracks' downloads.
          for _, f in ipairs(noctalia.listDir(dir) or {}) do
            if f:sub(1, 4) == "art-" and f ~= name then
              noctalia.removeFile(dir .. "/" .. f)
            end
          end
        end
      end)
    end
  end
end

-- Paired devices, then `bluetoothctl info` for each (connected, icon, battery).
local function refreshBtDevices()
  poll({ "bluetoothctl", "devices", "Paired" }, function(r)
    local paired = {}
    for mac, name in (r.stdout or ""):gmatch("Device (%S+) ([^\n]+)") do
      table.insert(paired, { mac = mac, name = name })
    end
    if #paired == 0 then
      st.btDevices = {}
      render()
      return
    end
    local pending, out = #paired, {}
    for _, d in ipairs(paired) do
      poll({ "bluetoothctl", "info", d.mac }, function(ri)
        local s = ri.stdout or ""
        table.insert(out, {
          mac = d.mac,
          name = s:match("\n%s*Alias: ([^\n]+)") or d.name,
          icon = s:match("\n%s*Icon: ([^\n]+)"),
          connected = s:find("\n%s*Connected: yes") ~= nil,
          battery = tonumber(s:match("Battery Percentage: 0x%x+ %((%d+)%)") or ""),
        })
        pending -= 1
        if pending == 0 then
          table.sort(out, function(a, b)
            if a.connected ~= b.connected then
              return a.connected
            end
            return a.name:lower() < b.name:lower()
          end)
          st.btDevices = out
          render()
        end
      end)
    end
  end)
end

-- Wired devices (with their address) and, with a Wi-Fi radio, the networks in range.
local function refreshNetDetails()
  poll({ "nmcli", "-t", "-f", "DEVICE,TYPE,STATE,CONNECTION", "device" }, function(r)
    local wired = {}
    for line in (r.stdout or ""):gmatch("[^\n]+") do
      local f = splitTerse(line)
      if f[2] == "ethernet" and f[3] ~= "unmanaged" then
        table.insert(wired, { dev = f[1], state = f[3], conn = (f[4] or "") ~= "" and f[4] or nil })
      end
    end
    for _, w in ipairs(wired) do
      local prev = nil
      for _, o in ipairs(st.wired) do
        if o.dev == w.dev then
          prev = o
        end
      end
      w.ip = prev and prev.ip or nil
      if w.state == "connected" then
        poll({ "nmcli", "-g", "IP4.ADDRESS", "device", "show", w.dev }, function(ri)
          local first = trim((ri.stdout or ""):match("^[^\n|]*") or "")
          w.ip = first ~= "" and (first:gsub("/%d+$", "")) or nil
          render()
        end)
      end
    end
    st.wired = wired
    render()
  end)
  if not st.net.wifi then
    st.wifi = {}
    return
  end
  poll({ "nmcli", "-t", "-f", "NAME,TYPE", "connection", "show" }, function(rc)
    local known = {}
    for line in (rc.stdout or ""):gmatch("[^\n]+") do
      local f = splitTerse(line)
      if f[2] == "802-11-wireless" then
        known[f[1]] = true
      end
    end
    st.knownWifi = known
    poll({ "nmcli", "-t", "-f", "IN-USE,SSID,SIGNAL,SECURITY", "device", "wifi", "list", "--rescan", "no" }, function(rw)
      local bySsid, list = {}, {}
      for line in (rw.stdout or ""):gmatch("[^\n]+") do
        local f = splitTerse(line)
        local ssid = f[2] or ""
        if ssid ~= "" then
          local e = {
            ssid = ssid,
            inUse = f[1] == "*",
            signal = tonumber(f[3]) or 0,
            secure = (f[4] or "") ~= "" and f[4] ~= "--",
          }
          local prev = bySsid[ssid] -- one row per SSID (several access points)
          if prev then
            prev.inUse = prev.inUse or e.inUse
            prev.signal = math.max(prev.signal, e.signal)
          else
            bySsid[ssid] = e
            table.insert(list, e)
          end
        end
      end
      table.sort(list, function(a, b)
        if a.inUse ~= b.inUse then
          return a.inUse
        end
        local ka, kb = known[a.ssid] == true, known[b.ssid] == true
        if ka ~= kb then
          return ka
        end
        return a.signal > b.signal
      end)
      st.wifi = list
      render()
    end)
  end)
end

-- Sinks from `wpctl status` (its Audio section; "*" marks the default).
local function refreshSinks()
  poll({ "wpctl", "status" }, function(r)
    local sinks, inAudio, inSinks = {}, false, false
    for line in (r.stdout or ""):gmatch("[^\n]+") do
      if line:match("^Audio") then
        inAudio = true
      elseif line:match("^%S") then
        inAudio, inSinks = false, false
      elseif inAudio and line:find("Sinks:", 1, true) then
        inSinks = true
      elseif inSinks and (line:find("├─", 1, true) or line:find("└─", 1, true)) then
        inSinks = false
      elseif inSinks then
        local star, id, desc = line:match("(%*?)%s*(%d+)%.%s+(.-)%s*%[vol:")
        if id then
          local name, detail = prettySink(desc)
          table.insert(sinks, { id = id, name = name, detail = detail, default = star == "*" })
        end
      end
    end
    st.sinks = sinks
    render()
  end)
end

local function refreshExpanded()
  if st.expanded == "bt" then
    refreshBtDevices()
  elseif st.expanded == "net" then
    refreshNetDetails()
  elseif st.expanded == "audio" then
    refreshSinks()
  end
end

local function refreshAll()
  refreshExpanded()
  refreshBattery()
  refreshBacklight()
  refreshVolume()
  refreshNetwork()
  refreshBluetooth()
  refreshPower()
  refreshDnd()
  refreshMedia()
  st.night = noctalia.nightlight.state().enabled
end

-- ── actions ────────────────────────────────────────────────────────────────

local function volumeGlyph()
  if st.muted or st.volume <= 0.001 then
    return "volume-3" -- tabler: speaker with a cross
  end
  return st.volume < 0.5 and "volume-2" or "volume"
end

local lastVolumeSet = 0
local function setVolume(value)
  local glyphBefore = volumeGlyph()
  local v = math.max(0, math.min(100, tonumber(value) or 0)) / 100
  st.volume = v
  st.volumeHoldUntil = noctalia.nowMs() + 1500
  if st.muted then -- moving the slider unmutes, as in GNOME
    st.muted = false
    fire({ "wpctl", "set-mute", "@DEFAULT_AUDIO_SINK@", "0" })
  end
  local now = noctalia.nowMs()
  if now - lastVolumeSet >= 40 then
    lastVolumeSet = now
    fire({ "wpctl", "set-volume", "-l", "1.0", "@DEFAULT_AUDIO_SINK@", string.format("%.2f", v) })
  end
  -- Re-render only when the speaker icon changes, not on every drag step.
  if volumeGlyph() ~= glyphBefore then
    render()
  end
end

local function setVolumeFinal()
  fire({ "wpctl", "set-volume", "-l", "1.0", "@DEFAULT_AUDIO_SINK@", string.format("%.2f", st.volume) })
  st.volumeHoldUntil = noctalia.nowMs() + 800
  render()
end

local lastBrightnessSet = 0
local function setBrightness(value)
  local pct = math.max(1, math.min(100, tonumber(value) or 0))
  st.brightness = pct / 100
  st.brightnessHoldUntil = noctalia.nowMs() + 1500
  local now = noctalia.nowMs()
  if now - lastBrightnessSet >= 60 then
    lastBrightnessSet = now
    fire(msg("brightness-set", string.format("%d%%", pct)))
  end
end

local function setBrightnessFinal()
  fire(msg("brightness-set", string.format("%d%%", math.floor(st.brightness * 100 + 0.5))))
  st.brightnessHoldUntil = noctalia.nowMs() + 800
end

local function toggleMute()
  st.muted = not st.muted
  st.volumeHoldUntil = noctalia.nowMs() + 800
  fire({ "wpctl", "set-mute", "@DEFAULT_AUDIO_SINK@", "toggle" })
  render()
end

local function toggleNetwork()
  if st.net.wifi then
    local on = not st.net.active
    st.net.active = on
    st.net.subtitle = on and tr("state.not_connected") or tr("state.off")
    fire({ "nmcli", "radio", "wifi", on and "on" or "off" })
  else
    st.net.active = not st.net.active
    fire(msg("network-toggle"))
  end
  render()
end

local function toggleBluetooth()
  st.bt.on = not st.bt.on
  st.bt.device = nil
  fire(msg("bluetooth-toggle"))
  render()
end

local function setPower(profile)
  st.power = profile
  fire(msg("power-set", profile))
  render()
end

local function toggleDnd()
  st.dnd = not st.dnd
  fire(msg("notification-dnd-toggle"))
  render()
end

local function toggleNight()
  noctalia.nightlight.toggle()
end

local function toggleCaffeine()
  local on = not (noctalia.state.get("quick-settings.caffeine") == true)
  noctalia.state.set("quick-settings.caffeine", on)
  fire(msg(on and "caffeine-enable" or "caffeine-disable"))
  render()
end

-- Open one submenu (closing any other), or close it when it is already open.
local function toggleExpanded(name)
  st.expanded = st.expanded ~= name and name or nil
  st.note = {}
  if st.expanded == "net" and st.net.wifi and st.net.active then
    fire({ "nmcli", "device", "wifi", "rescan" }) -- results show on the next poll
  end
  refreshExpanded()
  render()
end

-- Runs a connect/disconnect for a submenu item, with "Connecting…" on its row
-- meanwhile and a note when it fails.
local function connectItem(key, busyText, argv, timeoutMs, succeeded, after)
  if st.busy[key] then
    return
  end
  st.busy[key] = busyText
  st.note[key] = nil
  render()
  run(argv, function(r)
    st.busy[key] = nil
    if not succeeded(r) then
      st.note[key] = tr("state.connect_failed")
    end
    after()
    render()
  end, timeoutMs)
end

local function btDeviceClick(d)
  local key = "bt-" .. d.mac
  local verb = d.connected and "disconnect" or "connect"
  connectItem(key, d.connected and tr("state.disconnecting") or tr("state.connecting"), { "bluetoothctl", "--timeout", "15", verb, d.mac }, 20000, function(r)
    local out = r.stdout or ""
    if out:find("Failed", 1, true) or out:find("not available", 1, true) then
      return false
    end
    return r.exitCode == 0 or out:find("successful", 1, true) ~= nil
  end, function()
    refreshBluetooth()
    refreshBtDevices()
  end)
end

local function wifiClick(n)
  if n.inUse then
    return
  end
  local argv
  if st.knownWifi[n.ssid] then
    argv = { "nmcli", "connection", "up", "id", n.ssid }
  elseif not n.secure then
    argv = { "nmcli", "device", "wifi", "connect", n.ssid }
  else
    -- A new secured network needs a password: the control center's page asks.
    openPage("network")
    return
  end
  connectItem("wifi-" .. n.ssid, tr("state.connecting"), argv, 30000, function(r)
    return r.exitCode == 0
  end, function()
    refreshNetwork()
    refreshNetDetails()
  end)
end

local function setSink(s)
  if s.default then
    return
  end
  for _, o in ipairs(st.sinks) do
    o.default = o == s
  end
  render()
  run({ "wpctl", "set-default", s.id }, function()
    refreshSinks()
    refreshVolume() -- the slider follows the new default output
  end)
end

-- ── view ───────────────────────────────────────────────────────────────────

local function iconButton(key, glyph, onClick, tooltip, variant)
  return ui.button({
    key = key,
    glyph = glyph,
    glyphSize = 16,
    variant = variant or "default",
    controlSize = "md",
    tooltip = tooltip,
    onClick = onClick,
  })
end

local function header()
  local items = {}
  if st.battery then
    local b = st.battery
    local glyph = b.charging and "battery-charging" or (b.pct > 60 and "battery-3" or (b.pct > 25 and "battery-2" or "battery-1"))
    push(items, ui.row({
      key = "battery",
      height = 38,
      paddingH = 12,
      gap = 6,
      align = "center",
      fill = st.hovered == "battery" and "surface_container_high/0.85" or "surface_container/0.75",
      radius = radius(19),
      onClick = function()
        openPage("power")
      end,
      onHover = onHover,
    }, {
      ui.glyph({ name = glyph, size = 16, color = "on_surface" }),
      ui.label({ text = string.format("%d%%", b.pct), fontSize = 14, fontWeight = "bold", color = "on_surface" }),
    }))
  end
  push(items, ui.spacer({ flexGrow = 1 }))
  push(items, iconButton("shot", "camera", function()
    panel.close()
    fire(msg("screenshot-region"))
  end, tr("header.screenshot")))
  push(items, iconButton("settings", "settings", function()
    panel.close()
    fire(msg("settings-open"))
  end, tr("header.settings")))
  push(items, iconButton("lock", "lock", function()
    panel.close()
    fire(msg("session", "lock"))
  end, tr("header.lock")))
  push(items, iconButton("power", "power", function()
    panel.close()
    fire(msg("panel-open", "session"))
  end, tr("header.power")))
  return ui.row({ gap = 8, align = "center" }, items)
end

local function sliderRow(key, glyph, onGlyph, value, onChange, onDragEnd, onMore, enabled, moreGlyph)
  local items = {}
  push(items, iconButton(key .. "-icon", glyph, onGlyph, nil, "ghost"))
  push(items, ui.slider({
    key = key,
    flexGrow = 1,
    min = 0,
    max = 100,
    step = 1,
    value = value,
    enabled = enabled ~= false,
    onChange = onChange,
    onDragEnd = onDragEnd,
  }))
  if onMore then
    push(items, iconButton(key .. "-more", moreGlyph or "chevron-right", onMore, nil, "ghost"))
  end
  return ui.row({ gap = 6, align = "center" }, items)
end

local function pill(p)
  local hov = st.hovered == p.key or st.hovered == p.key .. "-more"
  local fg = p.active and "on_primary" or "on_surface"
  local sub = p.active and "on_primary/0.75" or "on_surface_variant"
  local bg
  if p.active then
    bg = hov and "primary/0.88" or "primary"
  else
    bg = hov and "surface_container_high/0.85" or "surface_container/0.75"
  end

  local text = {}
  push(text, ui.label({ text = p.title, fontSize = 14, fontWeight = "bold", color = fg, maxLines = 1, maxWidth = p.textWidth }))
  if p.subtitle and p.subtitle ~= "" then
    push(text, ui.label({ text = p.subtitle, fontSize = 12, color = sub, maxLines = 1, maxWidth = p.textWidth }))
  end

  local parts = {}
  push(parts, ui.row({
    key = p.key,
    flexGrow = 1,
    gap = 10,
    paddingH = 12,
    align = "center",
    height = PILL_H,
    onClick = p.onToggle,
    onHover = onHover,
  }, {
    ui.glyph({ name = p.glyph, size = ICON, color = fg }),
    ui.column({ flexGrow = 1, gap = 0, justify = "center" }, text),
  }))
  if p.onMore then
    push(parts, ui.box({ width = 1, height = 22, fill = fg .. "/0.25" }))
    push(parts, ui.row({
      key = p.key .. "-more",
      width = 38,
      height = PILL_H,
      align = "center",
      justify = "center",
      onClick = p.onMore,
      onHover = onHover,
    }, {
      ui.glyph({ name = p.moreGlyph or "chevron-right", size = 16, color = fg }),
    }))
  end
  return ui.row({ flexGrow = 1, height = PILL_H, fill = bg, radius = radius(PILL_H / 2), align = "center", gap = 0 }, parts)
end

-- ── submenus ───────────────────────────────────────────────────────────────

-- One submenu row: { key, glyph, label, sublabel, checked, accent, right (text),
-- rightGlyph, onClick }.
local function menuItem(it)
  local hov = it.onClick ~= nil and st.hovered == it.key
  local text = {}
  push(text, ui.label({ text = it.label, fontSize = 14, color = "on_surface", maxLines = 1, maxWidth = 290 }))
  local sub = st.busy[it.key] or st.note[it.key] or it.sublabel
  if sub and sub ~= "" then
    push(text, ui.label({ text = sub, fontSize = 12, color = st.note[it.key] and "error" or "on_surface_variant", maxLines = 1, maxWidth = 290 }))
  end
  local tail = nil
  if st.busy[it.key] then
    tail = ui.glyph({ name = "loader-2", size = 16, color = "on_surface_variant" })
  elseif it.checked then
    tail = ui.glyph({ name = "check", size = 16, color = "primary" })
  elseif it.right then
    tail = ui.label({ text = it.right, fontSize = 12, color = "on_surface_variant" })
  elseif it.rightGlyph then
    tail = ui.glyph({ name = it.rightGlyph, size = 14, color = "on_surface_variant" })
  end
  local children = {
    ui.glyph({ name = it.glyph, size = 16, color = it.accent and "primary" or "on_surface" }),
    ui.column({ flexGrow = 1, gap = 0, justify = "center" }, text),
  }
  push(children, tail)
  return ui.row({
    key = it.key,
    height = ROW_H,
    paddingH = 12,
    gap = 12,
    align = "center",
    fill = hov and "on_surface/0.08" or nil,
    radius = radius(12),
    onClick = it.onClick,
    onHover = it.onClick and onHover or nil,
  }, children)
end

-- GNOME's submenu card: round icon + title, the items (or a note when there are
-- none), then "... Settings", which opens the control center on that page.
local function submenu(sm)
  local children = {}
  push(children, ui.row({ gap = 12, align = "center", paddingH = 6, paddingV = 4 }, {
    ui.row({
      width = 32,
      height = 32,
      radius = radius(16),
      fill = sm.active and "primary" or "on_surface/0.12",
      align = "center",
      justify = "center",
    }, {
      ui.glyph({ name = sm.glyph, size = 16, color = sm.active and "on_primary" or "on_surface" }),
    }),
    ui.label({ text = sm.title, fontSize = 16, fontWeight = "bold", color = "on_surface", flexGrow = 1 }),
  }))
  -- The first MAX_ROWS only (best first); the Settings row counts the rest.
  -- (A ui.scroll would grow to its content in this content-fitted panel.)
  local all = sm.items or {}
  local items = {}
  for i = 1, math.min(#all, MAX_ROWS) do
    push(items, menuItem(all[i]))
  end
  if #items == 0 then
    push(children, ui.row({ height = ROW_H, paddingH = 12, align = "center" }, {
      ui.label({ text = sm.empty or tr("submenu.empty"), fontSize = 14, color = "on_surface_variant" }),
    }))
  else
    push(children, ui.column({ gap = 2 }, items))
  end
  push(children, ui.separator({ color = "on_surface/0.1" }))
  push(children, menuItem({
    key = "settings-" .. sm.page,
    glyph = "settings",
    label = sm.settings,
    right = #all > MAX_ROWS and trp("submenu.more", #all - MAX_ROWS, { count = #all - MAX_ROWS }) or nil,
    onClick = function()
      openPage(sm.page)
    end,
  }))
  return ui.column({ gap = 4, padding = 8, fill = "surface_container/0.75", radius = radius(18) }, children)
end

local function powerMenu()
  local items = {}
  for _, name in ipairs(st.powerChoices) do
    push(items, {
      key = "power-" .. name,
      glyph = PROFILE_GLYPH[name] or "gauge",
      label = PROFILE_LABEL[name] or name,
      checked = st.power == name,
      accent = st.power == name,
      onClick = function()
        setPower(name)
      end,
    })
  end
  return submenu({
    glyph = PROFILE_GLYPH[st.power] or "gauge",
    title = tr("power.title"),
    active = st.power ~= "balanced",
    items = items,
    settings = tr("power.settings"),
    page = "power",
  })
end

local function bluetoothMenu()
  local items = {}
  if st.bt.on then
    for _, d in ipairs(st.btDevices) do
      push(items, {
        key = "bt-" .. d.mac,
        glyph = BT_GLYPH[d.icon or ""] or "bluetooth",
        label = d.name,
        sublabel = d.connected and tr("state.connected") or nil,
        accent = d.connected,
        right = d.battery and string.format("%d%%", d.battery) or nil,
        checked = d.connected and not d.battery,
        onClick = function()
          btDeviceClick(d)
        end,
      })
    end
  end
  return submenu({
    glyph = st.bt.on and "bluetooth" or "bluetooth-off",
    title = tr("bluetooth.title"),
    active = st.bt.on,
    items = items,
    empty = st.bt.on and tr("bluetooth.empty") or tr("bluetooth.off"),
    settings = tr("bluetooth.settings"),
    page = "bluetooth",
  })
end

local function networkMenu()
  local items = {}
  for _, w in ipairs(st.wired) do
    local connected = w.state == "connected"
    push(items, {
      key = "wired-" .. w.dev,
      glyph = "network",
      label = w.conn or w.dev,
      sublabel = connected and (w.ip and (w.dev .. " · " .. w.ip) or w.dev)
        or (w.state == "unavailable" and tr("state.cable_unplugged") or (w.state == "disconnected" and tr("state.disconnected") or w.state)),
      accent = connected,
      checked = connected,
    })
  end
  if st.net.wifi and st.net.active then
    for _, n in ipairs(st.wifi) do
      local known = st.knownWifi[n.ssid] == true
      push(items, {
        key = "wifi-" .. n.ssid,
        glyph = wifiGlyph(n.signal),
        label = n.ssid,
        sublabel = n.inUse and tr("state.connected") or (known and tr("state.saved") or nil),
        accent = n.inUse,
        checked = n.inUse,
        rightGlyph = (not n.inUse and n.secure and not known) and "lock" or nil,
        onClick = function()
          wifiClick(n)
        end,
      })
    end
  end
  local empty = tr("network.empty")
  if st.net.wifi then
    empty = st.net.active and tr("network.searching") or tr("network.wifi_off")
  end
  return submenu({
    glyph = st.net.kind == "wired" and "network" or (st.net.active and "wifi" or "wifi-off"),
    title = st.net.wifi and tr("network.wifi") or tr("network.wired"),
    active = st.net.active,
    items = items,
    empty = empty,
    settings = tr("network.settings"),
    page = "network",
  })
end

local function audioMenu()
  local items = {}
  for _, s in ipairs(st.sinks) do
    push(items, {
      key = "sink-" .. s.id,
      glyph = "device-speaker",
      label = s.name,
      sublabel = s.detail,
      accent = s.default,
      checked = s.default,
      onClick = function()
        setSink(s)
      end,
    })
  end
  return submenu({
    glyph = volumeGlyph(),
    title = tr("sound.title"),
    active = not st.muted and st.volume > 0.001,
    items = items,
    empty = tr("sound.empty"),
    settings = tr("sound.settings"),
    page = "audio",
  })
end

local function pills()
  local textWidth = 112
  local list = {}

  push(list, {
    key = "net",
    glyph = st.net.kind == "wired" and "network" or (st.net.active and "wifi" or "wifi-off"),
    title = st.net.title,
    subtitle = st.net.subtitle,
    active = st.net.active,
    onToggle = toggleNetwork,
    menu = "net",
  })
  if st.bt.known then
    push(list, {
      key = "bt",
      glyph = st.bt.on and "bluetooth" or "bluetooth-off",
      title = tr("bluetooth.title"),
      subtitle = st.bt.device or (st.bt.on and tr("state.on") or tr("state.off")),
      active = st.bt.on,
      onToggle = toggleBluetooth,
      menu = "bt",
    })
  end
  if st.power then
    push(list, {
      key = "pwr",
      glyph = PROFILE_GLYPH[st.power] or "gauge",
      title = tr("power.title"),
      subtitle = PROFILE_LABEL[st.power] or st.power,
      active = st.power ~= "balanced",
      onToggle = function() -- nothing to toggle: the whole pill opens the menu
        toggleExpanded("power")
      end,
      menu = "power",
    })
  end
  push(list, {
    key = "night",
    glyph = "moon",
    title = tr("night_light.title"),
    subtitle = st.night and tr("state.on") or tr("state.off"),
    active = st.night,
    onToggle = toggleNight,
  })
  push(list, {
    key = "dnd",
    glyph = st.dnd and "bell-off" or "bell",
    title = tr("dnd.title"),
    subtitle = st.dnd and tr("state.on") or tr("state.off"),
    active = st.dnd,
    onToggle = toggleDnd,
  })
  local caffeine = noctalia.state.get("quick-settings.caffeine") == true
  push(list, {
    key = "caffeine",
    glyph = caffeine and "coffee" or "coffee-off",
    title = tr("caffeine.title"),
    subtitle = caffeine and tr("caffeine.on") or tr("state.off"),
    active = caffeine,
    onToggle = toggleCaffeine,
  })

  -- A pill with a menu gets the arrow segment, pointing down while it is open.
  for _, p in ipairs(list) do
    if p.menu then
      local name = p.menu
      p.onMore = function()
        toggleExpanded(name)
      end
      p.moreGlyph = st.expanded == name and "chevron-down" or "chevron-right"
    end
    p.textWidth = p.onMore and textWidth or textWidth + 39
  end

  local MENUS = { net = networkMenu, bt = bluetoothMenu, power = powerMenu }
  local rows = {}
  for i = 1, #list, 2 do
    local a, b = list[i], list[i + 1]
    local cells = { pill(a) }
    push(cells, b and pill(b) or ui.spacer({ flexGrow = 1 }))
    push(rows, ui.row({ gap = 10 }, cells))
    -- GNOME opens a pill's menu right under its row.
    for _, p in ipairs({ a, b }) do
      if p and p.menu and st.expanded == p.menu and MENUS[p.menu] then
        push(rows, MENUS[p.menu]())
      end
    end
  end
  return ui.column({ gap = 10 }, rows)
end

local function mediaRow()
  local p = st.media
  if not p then
    return nil
  end
  local playing = p.status == "Playing"
  local artists = table.concat(p.artists or {}, ", ")
  local art
  if st.artPath then
    art = ui.image({ path = st.artPath, width = 44, height = 44, radius = radius(8), fit = "cover" })
  else
    art = ui.row({ width = 44, height = 44, align = "center", justify = "center", fill = "on_surface/0.08", radius = radius(8) }, {
      ui.glyph({ name = "disc", size = 22, color = "on_surface_variant" }),
    })
  end
  local text = {}
  push(text, ui.label({ text = p.title ~= "" and p.title or (p.identity ~= "" and p.identity or tr("media.unknown")), fontSize = 14, fontWeight = "bold", color = "on_surface", maxLines = 1, maxWidth = 190 }))
  if artists ~= "" then
    push(text, ui.label({ text = artists, fontSize = 12, color = "on_surface_variant", maxLines = 1, maxWidth = 190 }))
  end
  return ui.row({ gap = 12, padding = 10, align = "center", fill = "surface_container/0.75", radius = radius(18) }, {
    ui.row({
      key = "media",
      flexGrow = 1,
      gap = 12,
      align = "center",
      onClick = function()
        openPage("media")
      end,
    }, {
      art,
      ui.column({ flexGrow = 1, gap = 2, justify = "center" }, text),
    }),
    ui.button({ key = "prev", glyph = "player-skip-back", glyphSize = 16, variant = "ghost", controlSize = "sm", onClick = function()
      fire(msg("media", "previous"))
    end }),
    ui.button({ key = "play", glyph = playing and "player-pause" or "player-play", glyphSize = 16, variant = "primary", controlSize = "sm", onClick = function()
      fire(msg("media", "toggle"))
    end }),
    ui.button({ key = "next", glyph = "player-skip-forward", glyphSize = 16, variant = "ghost", controlSize = "sm", onClick = function()
      fire(msg("media", "next"))
    end }),
  })
end

-- ── up next (setting show_events; Noctalia's synced calendars) ─────────────

local MAX_EVENTS = 2
local EVENT_HORIZON_MS = 7 * 86400000 -- look a week ahead

-- "Now · until 10:15", "Today 14:00 – 15:00", "Tomorrow · All day", "Thu 09:30 – 10:00"
-- (the words come from the translations, weekday short names under events.weekday.1-7).
local function eventWhen(ev, now)
  local fmt = noctalia.getSetting("calendar.event_time_format")
  if type(fmt) ~= "string" or fmt == "" then
    fmt = "%H:%M"
  end
  local function hm(ms)
    return noctalia.formatTime(fmt, math.floor(ms / 1000))
  end
  local function day(ms)
    return noctalia.formatTime("%Y-%m-%d", math.floor(ms / 1000))
  end
  local ongoing = ev.startMs <= now
  local d = day(ev.startMs)
  local dayLabel
  if ongoing or d == day(now) then
    dayLabel = tr("events.today")
  elseif d == day(now + 86400000) then
    dayLabel = tr("events.tomorrow")
  else
    dayLabel = tr("events.weekday." .. noctalia.formatTime("%u", math.floor(ev.startMs / 1000)))
  end
  if ev.allDay then
    return tr("events.all_day", { day = dayLabel })
  elseif ongoing then
    return tr("events.now", { time = hm(ev.endMs) })
  end
  return tr("events.range", { day = dayLabel, from = hm(ev.startMs), to = hm(ev.endMs) })
end

-- The next events of the coming week (ongoing ones first), each with its
-- calendar's colour; a camera button joins when the event has a meeting link.
-- Clicking a row opens the control center's calendar. Hidden when nothing's up.
local function eventsCard()
  if noctalia.getConfig("show_events") ~= true then
    return nil
  end
  local events = noctalia.calendarEvents()
  if not events then
    return nil -- not synced yet
  end
  local now = noctalia.nowMs()
  local upcoming = {}
  for _, e in ipairs(events) do
    if e.endMs > now and e.startMs < now + EVENT_HORIZON_MS then
      table.insert(upcoming, e)
    end
  end
  if #upcoming == 0 then
    return nil
  end
  table.sort(upcoming, function(a, b)
    if a.startMs ~= b.startMs then
      return a.startMs < b.startMs
    end
    return a.title < b.title
  end)
  local rows = {}
  for i = 1, math.min(#upcoming, MAX_EVENTS) do
    local e = upcoming[i]
    local key = "event-" .. i
    local sub = eventWhen(e, now)
    if e.location ~= "" and e.url == "" then
      sub = sub .. " · " .. e.location
    end
    local children = {
      ui.box({ width = 3, height = 30, fill = e.colorHex ~= "" and e.colorHex or "primary", radius = 2 }),
      ui.column({ flexGrow = 1, gap = 0, justify = "center" }, {
        ui.label({
          text = e.title ~= "" and e.title or tr("events.no_title"),
          fontSize = 14,
          fontWeight = "bold",
          color = "on_surface",
          maxLines = 1,
          maxWidth = 300,
        }),
        ui.label({ text = sub, fontSize = 12, color = "on_surface_variant", maxLines = 1, maxWidth = 300 }),
      }),
    }
    if e.url ~= "" then
      local url = e.url
      push(children, ui.button({
        key = key .. "-join",
        glyph = "video",
        glyphSize = 16,
        variant = "ghost",
        controlSize = "sm",
        tooltip = tr("events.join"),
        onClick = function()
          panel.close()
          fire({ "xdg-open", url })
        end,
      }))
    end
    push(rows, ui.row({
      key = key,
      gap = 10,
      align = "center",
      paddingH = 6,
      height = 46,
      radius = radius(12),
      fill = st.hovered == key and "on_surface/0.08" or nil,
      onClick = function()
        openPage("calendar")
      end,
      onHover = onHover,
    }, children))
  end
  return ui.column({ gap = 2, padding = 6, fill = "surface_container/0.75", radius = radius(18) }, rows)
end

-- ── system graphs (setting show_system; data from service.luau) ────────────

local function fmtRate(bps)
  bps = bps or 0
  local v, unit = bps, "B/s"
  if bps >= 1e6 then
    v, unit = bps / 1e6, "MB/s"
  elseif bps >= 1e3 then
    v, unit = bps / 1e3, "kB/s"
  end
  return string.format(v >= 100 and "%.0f %s" or "%.1f %s", v, unit)
end

-- CPU temperature as a second CPU line: spread over the minute's range, but at
-- least 10 °C wide so a steady temperature doesn't draw as noise.
local function normalizeTemps(temps)
  if #temps == 0 then
    return nil
  end
  local lo, hi = math.huge, -math.huge
  for _, t in ipairs(temps) do
    lo, hi = math.min(lo, t), math.max(hi, t)
  end
  if hi - lo < 10 then
    local mid = (hi + lo) / 2
    lo, hi = mid - 5, mid + 5
  end
  local out = {}
  for i, t in ipairs(temps) do
    out[i] = (t - lo) / (hi - lo)
  end
  return out
end

-- Download and upload on one scale: the minute's peak, at least 10 kB/s (as the
-- control center's graph does).
local function normalizeRates(rx, tx)
  local peak = 10000
  for _, v in ipairs(rx) do
    peak = math.max(peak, v)
  end
  for _, v in ipairs(tx) do
    peak = math.max(peak, v)
  end
  local a, b = {}, {}
  for i, v in ipairs(rx) do
    a[i] = v / peak
  end
  for i, v in ipairs(tx) do
    b[i] = v / peak
  end
  return a, b
end

-- One card as on the control center's System page: title, graph, and a legend
-- of icon + value in each line's colour. Clicking opens that page.
local function graphTile(t)
  local legend = {}
  for _, l in ipairs(t.legend) do
    if l.text then
      push(legend, ui.row({ gap = 4, align = "center" }, {
        ui.glyph({ name = l.glyph, size = 13, color = l.color }),
        ui.label({ text = l.text, fontSize = 13, color = l.color }),
      }))
    end
  end
  return ui.column({
    key = t.key,
    flexGrow = 1,
    gap = 4,
    paddingH = 12,
    paddingV = 8,
    fill = st.hovered == t.key and "surface_container_high/0.85" or "surface_container/0.75",
    radius = radius(14),
    onClick = function()
      openPage("system")
    end,
    onHover = onHover,
  }, {
    ui.label({ text = t.title, fontSize = 16, fontWeight = "bold", color = "on_surface" }),
    ui.graph({
      height = 52,
      values = t.values or {},
      values2 = t.values2,
      color = t.color,
      color2 = t.color2,
      lineWidth = 0.75,
      fillOpacity = 0.15,
    }),
    ui.row({ gap = 8, justify = "center" }, legend),
  })
end

local function systemCard()
  if noctalia.getConfig("show_system") ~= true then
    return nil
  end
  local data = noctalia.state.get("quick-settings.system")
  if type(data) ~= "table" or type(data.hist) ~= "table" then
    return nil -- the sampler has not run yet (setting just turned on)
  end
  local h, now = data.hist, data.now or {}
  local function whole(v, fmt)
    return type(v) == "number" and string.format(fmt, math.floor(v + 0.5)) or nil
  end
  local ramText = nil
  if type(now.ramUsedMb) == "number" and type(now.ramTotalMb) == "number" and now.ramTotalMb > 0 then
    ramText = string.format("%.1f GiB · %d%%", now.ramUsedMb / 1024, math.floor(now.ramUsedMb / now.ramTotalMb * 100 + 0.5))
  end
  local rx, tx = normalizeRates(h.rx or {}, h.tx or {})
  local cpu = graphTile({
    key = "sys-cpu",
    title = tr("system.cpu"),
    values = h.cpu,
    values2 = normalizeTemps(h.temp or {}),
    color = "primary",
    color2 = "error",
    legend = {
      { glyph = "brand-speedtest", text = whole(now.cpu, "%d%%"), color = "primary" },
      { glyph = "flame", text = whole(now.cpuTemp, "%d°C"), color = "error" },
    },
  })
  local ram = graphTile({
    key = "sys-ram",
    title = tr("system.memory"),
    values = h.ram,
    color = "secondary",
    legend = { { glyph = "cpu", text = ramText, color = "secondary" } },
  })
  local gpu = graphTile({
    key = "sys-gpu",
    title = tr("system.gpu"),
    values = h.gpu,
    values2 = (h.vram and #h.vram > 0) and h.vram or nil,
    color = "primary",
    color2 = "secondary",
    legend = {
      { glyph = "device-desktop", text = whole(now.gpu, "%d%%") or "—", color = "primary" },
      {
        glyph = "cpu",
        text = type(now.vramUsedBytes) == "number" and string.format("%.1f GiB", now.vramUsedBytes / 2 ^ 30) or nil,
        color = "secondary",
      },
      { glyph = "temperature", text = whole(now.gpuTemp, "%d°C"), color = "error" },
    },
  })
  local net = graphTile({
    key = "sys-net",
    title = tr("system.network"),
    values = rx,
    values2 = tx,
    color = "tertiary",
    color2 = "secondary",
    legend = {
      { glyph = "download", text = fmtRate(now.rx), color = "tertiary" },
      { glyph = "upload", text = fmtRate(now.tx), color = "secondary" },
    },
  })
  return ui.column({ gap = 10 }, {
    ui.row({ gap = 10 }, { cpu, ram }),
    ui.row({ gap = 10 }, { gpu, net }),
  })
end

render = function()
  if not st.open then
    return
  end
  local body = {}
  push(body, header())
  local sliders = {}
  push(sliders, sliderRow("volume", volumeGlyph(), toggleMute, math.floor(st.volume * 100 + 0.5), setVolume, setVolumeFinal, function()
    toggleExpanded("audio")
  end, st.sink, st.expanded == "audio" and "chevron-down" or "chevron-right"))
  if st.expanded == "audio" then
    push(sliders, audioMenu())
  end
  if st.backlight then
    push(sliders, sliderRow("brightness", "sun", nil, math.floor(st.brightness * 100 + 0.5), setBrightness, setBrightnessFinal))
  end
  push(body, ui.column({ gap = 4 }, sliders))
  push(body, pills())
  push(body, eventsCard())
  push(body, mediaRow())
  -- An open submenu takes the graphs' place, so everything at once can't outgrow
  -- max_height or a laptop screen; they're back when it closes.
  if not st.expanded then
    push(body, systemCard())
  end
  panel.render(ui.column({ gap = 16, padding = 16 }, body))
end

-- ── lifecycle ──────────────────────────────────────────────────────────────

noctalia.nightlight.watch(function(state)
  if st.night ~= state.enabled then
    st.night = state.enabled
    render()
  end
end)

-- The open context names a submenu to start with, e.g.
-- `panel-toggle local/quick-settings:panel bluetooth`.
local CONTEXT_MENU = { network = "net", bluetooth = "bt", power = "power", audio = "audio" }

function onOpen(context)
  st.open = true
  st.ticks = 0
  st.hovered = ""
  st.busy, st.note = {}, {}
  st.expanded = CONTEXT_MENU[context or ""]
  refreshAll()
  render()
  panel.setWantsSecondTicks(true)
end

function onClose()
  st.open = false
  panel.setWantsSecondTicks(false)
end

function update()
  if not st.open then
    return
  end
  st.ticks += 1
  local before = st.media and (st.media.status .. st.media.title) or ""
  refreshMedia()
  local after = st.media and (st.media.status .. st.media.title) or ""
  if st.ticks % REFRESH_EVERY == 0 then
    refreshAll() -- renders as the results come in
  end
  -- The graphs move every second; otherwise only a media change needs a frame.
  if before ~= after or noctalia.getConfig("show_system") == true then
    render()
  end
end
