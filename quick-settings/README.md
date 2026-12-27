# Quick Settings

A GNOME-style quick-settings menu for the bar's status area: volume and
brightness sliders, toggle pills whose submenus open in place (Wi-Fi networks,
Bluetooth devices, power profiles, sound outputs), the current media player,
and optionally your next calendar events and live system graphs. It covers the
everyday toggles in one click, so the control center is only needed for the
details.

## Plugin

| Field | Value |
| --- | --- |
| ID | `dgollings/quick-settings` |
| Entries | Panel: `panel`; service: `sampler` |

## Requirements

Each part works on its own: when a command is missing, only the part that
needs it disappears or shows as off.

- `wpctl` (WirePlumber): the volume slider, mute, and the sound output submenu.
- `nmcli` (NetworkManager): the Wi-Fi / Wired pill and its network submenu.
- `bluetoothctl` (BlueZ): the device list in the Bluetooth submenu (the pill
  itself uses Noctalia's Bluetooth service).
- `powerprofilesctl` (power-profiles-daemon): the Power Mode pill and its
  submenu.
- `xdg-open` (xdg-utils): the join button on events with a meeting link.

Brightness uses the first device in `/sys/class/backlight` and the battery
uses `/sys/class/power_supply/BAT*`. Without them, the brightness slider and
the battery button are hidden, as on a desktop. The plugin makes no
compositor-specific calls.

## Usage

Open the panel from IPC, a keybind, or a bar widget action:

```sh
noctalia msg panel-toggle dgollings/quick-settings:panel
```

To open it with a submenu already expanded, pass `network`, `bluetooth`,
`power` or `audio`:

```sh
noctalia msg panel-toggle dgollings/quick-settings:panel bluetooth
```

To make the bar's status icons open it, as in GNOME, set their click action in
`config.toml`:

```toml
[widget.volume.actions]
left = "panel-toggle dgollings/quick-settings:panel"

[widget.network.actions]
left = "panel-toggle dgollings/quick-settings:panel"

[widget.bluetooth.actions]
left = "panel-toggle dgollings/quick-settings:panel"

[widget.battery.actions]
left = "panel-toggle dgollings/quick-settings:panel"
```

The panel opens next to the click and closes on an outside click.

- **Header:** battery (opens the control center's power page), screenshot,
  settings, lock, and the session menu.
- **Sliders:** volume (the icon mutes; the arrow lists sound outputs) and
  brightness, when a backlight exists.
- **Pills:** clicking a pill toggles it. Its arrow opens a submenu under the
  row:
  - **Wi-Fi / Wired:** wired connections with their address, then Wi-Fi
    networks. Saved and open networks connect from the list. Networks that
    need a password open the control center's network page.
  - **Bluetooth:** paired devices with their battery level. Clicking one
    connects or disconnects it.
  - **Power Mode:** the power profiles.

  Night Light, Do Not Disturb and Caffeine are plain toggles. Each submenu
  ends in a "… Settings" row that opens the matching control center page.
- **Up Next** (setting): the next two events of the coming week from
  Noctalia's calendar sync. An event with a meeting link gets a join button.
  Clicking an event opens the control center's calendar.
- **Media:** cover, title, artist and transport buttons while a player
  exists.
- **System Graphs** (setting): the last minute of CPU, memory, GPU and network
  activity. Clicking a graph opens the control center's system page. The
  graphs make room while a submenu is open, so the panel stays within a laptop
  screen.

## Settings

| Setting | Type | Default | Description |
| --- | --- | --- | --- |
| `show_events` | `bool` | `false` | Shows the next two calendar events of the coming week under the toggles. It needs a calendar account set up in Noctalia, and hides itself when nothing is coming up. |
| `show_system` | `bool` | `false` | Shows CPU, memory, GPU and network graphs of the last minute at the bottom. While on, the `sampler` service reads Noctalia's system stats once a second and turns on GPU monitoring, so the graphs are already filled when the panel opens. |

## Notes

- **Processes:** the commands listed under Requirements, and `noctalia msg …`
  for Noctalia's own actions: Bluetooth, Do Not Disturb, power profile,
  brightness, Caffeine, media, screenshot, lock, session menu, and opening
  control center pages.
  - Polls run while the panel is open: every three seconds, plus one when it
    opens.
  - Connecting or disconnecting runs `bluetoothctl connect|disconnect`,
    `nmcli connection up` or `nmcli device wifi connect`.
  - Opening the network submenu runs one `nmcli device wifi rescan`.
- **Network:** when a player reports an `http(s)` cover URL, the cover is
  downloaded into the plugin's data directory. Nothing else goes over the
  network.
- **Files:** the downloaded cover is the only file written. Each new cover
  replaces the previous one.
- **Reads:** `/sys/class/backlight` and `/sys/class/power_supply`.
