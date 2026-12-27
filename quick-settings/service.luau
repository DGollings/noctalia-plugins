--!nonstrict
-- Quick Settings sampler: with the show_system setting on, records the last
-- minute of system stats once a second, so the panel's graphs are already
-- filled when it opens (a panel only runs while open). The panel reads it from
-- noctalia.state "quick-settings.system":
--   { hist = { cpu, ram, gpu, vram = {0..1}, temp = {°C}, rx, tx = {bytes/s} },
--     now = {...} }
-- With the setting off it samples nothing and releases GPU monitoring.

local SAMPLES = 60 -- one minute at 1 s
local KEY = "quick-settings.system"

local hist = { cpu = {}, ram = {}, gpu = {}, vram = {}, temp = {}, rx = {}, tx = {} }
local enabled = false

local function append(list, v)
  table.insert(list, v)
  if #list > SAMPLES then
    table.remove(list, 1)
  end
end

local function pct(v)
  return type(v) == "number" and math.max(0, math.min(1, v / 100)) or nil
end

local function applySetting()
  local want = noctalia.getConfig("show_system") == true
  if want == enabled then
    return
  end
  enabled = want
  noctalia.setGpuMonitoring(enabled)
  noctalia.setUpdateInterval(enabled and 1000 or 60000)
  if not enabled then
    hist = { cpu = {}, ram = {}, gpu = {}, vram = {}, temp = {}, rx = {}, tx = {} }
    noctalia.state.set(KEY, nil)
  end
end

function update()
  if not enabled then
    return
  end
  local s = noctalia.systemStats()
  if not s then -- [system.monitor] disabled
    return
  end
  append(hist.cpu, pct(s.cpu.usagePercent) or 0)
  append(hist.ram, pct(s.ram.usagePercent) or 0)
  local gpu = pct(s.gpu.usagePercent)
  if gpu then
    append(hist.gpu, gpu)
  end
  local vramUsed, vramTotal = s.gpu.vramUsedBytes, s.gpu.vramTotalBytes
  if type(vramUsed) == "number" and type(vramTotal) == "number" and vramTotal > 0 then
    append(hist.vram, vramUsed / vramTotal)
  end
  if type(s.cpu.tempC) == "number" then
    append(hist.temp, s.cpu.tempC)
  end
  append(hist.rx, s.net.rxBytesPerSec or 0)
  append(hist.tx, s.net.txBytesPerSec or 0)
  noctalia.state.set(KEY, {
    hist = hist,
    now = {
      cpu = s.cpu.usagePercent,
      cpuTemp = s.cpu.tempC,
      ramUsedMb = s.ram.usedMb,
      ramTotalMb = s.ram.totalMb,
      gpu = s.gpu.usagePercent,
      gpuTemp = s.gpu.tempC,
      vramUsedBytes = vramUsed,
      rx = s.net.rxBytesPerSec,
      tx = s.net.txBytesPerSec,
    },
  })
end

function onConfigChanged()
  applySetting()
end

noctalia.setUpdateInterval(60000)
applySetting()
