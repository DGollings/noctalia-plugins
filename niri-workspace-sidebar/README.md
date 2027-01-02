# Niri Workspace Sidebar

GNOME-style workspace thumbnails beside niri's overview. While the overview
is open, a sidebar on the left shows every workspace of the output as a small
rendering of its columns, with a preview and title per window. Windows drag
between the sidebar and the overview both ways: a tile dragged out of the
sidebar is the window itself, which drops in the overview as usual, and a
window dragged onto the sidebar drops onto any workspace, however far away,
into the gap between two workspaces for a new one there, or between two
columns to place it exactly. Dragging needs a patched niri and Noctalia (see
Requirements).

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
- Dragging needs patches that no release has yet. The niri ones apply in
  order, against niri main e311cec; the Noctalia one against 5.6.0:
  - [`niri-patches/2-window-drop-on-layer.patch`](niri-patches/2-window-drop-on-layer.patch):
    while niri drags a window in the overview, it gives the sidebar the
    pointer and reports a drop there over IPC (`WindowDragChanged`,
    `WindowDroppedOnLayer`);
  - [`niri-patches/3-interactive-move-window.patch`](niri-patches/3-interactive-move-window.patch):
    niri takes over a drag that starts on a tile
    (`interactive-move-window`);
  - [`noctalia-patches/1-drag-source-on-drag-start.patch`](noctalia-patches/1-drag-source-on-drag-start.patch):
    Noctalia tells the plugin when a tile's drag starts (`onDragStart` on
    `ui.dragSource`).

  Without the third niri patch, tiles can only be clicked (windows dragged
  in the overview still drop onto the sidebar with the second). With it
  but an unpatched Noctalia, a tile's drag goes nowhere.
- Dropping a window between columns needs a niri whose
  `move-column-to-index` action takes `--window-id`:
  [`niri-patches/1-move-column-to-index-by-id.patch`](niri-patches/1-move-column-to-index-by-id.patch)
  adds it. Without it, the column gaps stay hidden and a whole workspace
  takes a drop: the window moves there, where niri puts it.
- None of the patches is upstream yet. For niri,
  [discussion #4804](https://github.com/niri-wm/niri/discussions/4804) asks
  for the drag takeover (patch 3), and
  [#4633](https://github.com/niri-wm/niri/discussions/4633) for moving a
  column by id; niri v26.12 gave columns IDs, which should replace patch 1.
  Each patch's header says where it stands.

## Usage

Enable the plugin. The `overview` service opens the sidebar whenever niri's
overview opens and closes it with the overview. The sidebar takes no keyboard
focus, so typing and arrow keys still go to the overview.

- Click a thumbnail to go to its workspace, a window tile to focus it.
- Drag a window tile out of the sidebar, or a window in the overview: either
  way, niri drags the window itself. Over the overview, the window follows
  the pointer and drops as niri drops any window. Over the sidebar, the
  window hides and its tile follows the pointer instead, with its own tile
  dimmed. Letting go there:
  - anywhere on a workspace with windows, its label included: the nearest
    gap between two columns lights up, and the window becomes a column at
    that spot, also within its own workspace. Stacked windows leave their
    column, floating windows are tiled;
  - on an empty workspace: it lights up, and the window moves there;
  - in the gap between two workspaces, to move it onto a new workspace
    right there (the empty last workspace is the new one at the end).

What lights up is where the window lands. Where a drop would change nothing
(the window's own workspace and column, the gaps around a workspace it is
alone on) nothing lights up, and letting go there leaves the window where it
was.

The sidebar is meant to open with the overview, but it can also be toggled
by hand:

```sh
noctalia msg panel-toggle dgollings/niri-workspace-sidebar:sidebar
```

## Notes

- niri does all the dragging. A stock niri gives other clients no pointer
  input while it drags a window, and no client can start such a drag. With
  the patches, a tile's drag is handed to niri as it starts, and niri passes
  the pointer to the sidebar while a dragged window is over it. On a drop
  there, niri puts the window back where it was and reports the drop; the
  plugin then moves it with `niri msg action`. While a drag lasts, the
  sidebar keeps showing the workspaces as they were when it started.
- Processes: `niri msg -j outputs` at startup and after output changes,
  `niri msg action ...` for clicks and drops, and one check of the running
  compositor's binary at startup. While the overview is open, one `grim` per
  window every 3 seconds, writing small JPEGs to
  `$XDG_RUNTIME_DIR/noctalia-niri-workspace-sidebar`.
- A new workspace in between gets a temporary name,
  `niri-workspace-sidebar-new`, while it's moved into place; it's unset right
  after.
- Windows can't yet be reordered within a column (vertically).
