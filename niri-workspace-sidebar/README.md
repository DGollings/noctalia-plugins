# Niri Workspace Sidebar

GNOME-style workspace thumbnails beside niri's overview. While the overview
is open, a sidebar on the left shows every workspace of the output as a small
rendering of its columns, with a preview and title per window. Drag a window
from it onto any workspace, however far away, into the gap between two
workspaces for a new one there, or between two columns to place it exactly.

## Plugin

| Field | Value |
| --- | --- |
| ID | `dgollings/niri-workspace-sidebar` |
| Entries | Panel: `sidebar`; service: `overview` |

## Requirements

- Runs on niri only (`niri`): it follows niri's event stream and moves
  windows with `niri msg action`.
- Window previews need `grim` on `PATH` and a niri newer than 26.04 (its
  toplevel capture source). Without them, tiles show app icons.
- Dropping a window between columns needs a niri whose
  `move-column-to-index` action takes `--window-id`. No niri release has it
  yet. Without it, the column gaps stay hidden and a whole workspace takes a
  drop: the window moves there, where niri puts it.

## Usage

Enable the plugin. The `overview` service opens the sidebar whenever niri's
overview opens and closes it with the overview. The sidebar takes no keyboard
focus, so typing and arrow keys still go to the overview.

- Click a thumbnail to go to its workspace, a window tile to focus it.
- Drag a window tile:
  - anywhere onto a workspace with windows, its label included: the nearest
    gap between two columns lights up, and the window becomes a column at
    that spot, also within its own workspace. Stacked windows leave their
    column, floating windows are tiled;
  - onto an empty workspace: it lights up, and the window moves there;
  - into the gap between two workspaces, to move it onto a new workspace
    right there (the empty last workspace is the new one at the end).

What lights up is where the window lands. Where a drop would change nothing
(the window's own workspace and column, the gaps around a workspace it is
alone on) nothing lights up, and letting go there does nothing.

The sidebar is meant to open with the overview, but it can also be toggled
by hand:

```sh
noctalia msg panel-toggle dgollings/niri-workspace-sidebar:sidebar
```

## Notes

- niri gives other clients no pointer input while it drags a window itself,
  so windows dragged in the overview can't be dropped on the sidebar. Drags
  start from the sidebar's tiles.
- Processes: `niri msg -j outputs` at startup and after output changes,
  `niri msg action ...` for clicks and drops, and one check of the running
  compositor's binary at startup. While the overview is open, one `grim` per
  window every 3 seconds, writing small JPEGs to
  `$XDG_RUNTIME_DIR/noctalia-niri-workspace-sidebar`.
- A new workspace in between gets a temporary name,
  `niri-workspace-sidebar-new`, while it's moved into place; it's unset right
  after.
- Windows can't yet be reordered within a column (vertically).
