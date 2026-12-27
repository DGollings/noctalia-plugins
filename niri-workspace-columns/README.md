# Niri Workspace Columns

The workspace pills of Noctalia's built-in workspaces widget, with a strip
beneath the active one that shows its columns: the focused column in the
accent color, the other columns on screen in grey, and the ones scrolled off
screen hollow. Three windows side by side plus one off to the right read as
■ ■ ■ □, so you can see at a glance what is hidden on niri's scrolling row.

## Plugin

| Field | Value |
| --- | --- |
| ID | `dgollings/niri-workspace-columns` |
| Entries | Bar widget: `workspaces`; service: `compositor` |

## Requirements

Runs on niri only: it needs `niri` on `PATH`, and reads `niri msg -j`
snapshots and niri's event stream.

## Usage

Add the **Niri Workspace Columns** widget to a horizontal bar, in place of the
built-in **Workspaces** widget, for example:

```toml
[bar.default]
start = ["launcher", "niri_workspaces"]

[widget.niri_workspaces]
type = "dgollings/niri-workspace-columns:workspaces"
```

- Click a pill to switch to that workspace.
- Click a segment of the strip to scroll its column into view; hover one for
  the titles of its windows.
- Scroll over the widget: vertically to switch workspaces, horizontally to
  move between columns.

Actions run on the bar's own output, so each monitor's bar controls its own
workspaces.

## Settings

niri 26.04 and older don't report where columns sit on screen, so the widget
then estimates it the way niri scrolls. These settings tell it how your niri
layout is configured. With a newer niri, which reports the positions, they
are unused.

| Setting | Type | Default | Description |
| --- | --- | --- | --- |
| `gaps` | `int` | `16` | niri's `layout { gaps }`, in logical pixels. |
| `center_focused_column` | `select` | `never` | niri's `center-focused-column`: `never`, `always` or `on-overflow`. |
| `always_center_single_column` | `bool` | `false` | niri's `always-center-single-column`. |

## Notes

- Processes: one `niri msg -j event-stream` for as long as the shell runs
  (restarted after two seconds if it ends), plus `niri msg -j windows`,
  `workspaces` and `outputs` at startup, once a minute, and after output
  changes. Clicks and scrolling run `niri msg action ...`.
- Horizontal bars only: on a vertical bar the pills would still lay out in a
  row.
- Floating windows aren't shown in the strip.
- The compositor service is adapted from the Niri Ribbon plugin
  (`luochen1990/niri-ribbon`) by luochen1990 and thatonecalculator, MIT.
