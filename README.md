# noctalia-plugins

Plugins for the [Noctalia](https://noctalia.dev) shell, in Noctalia's plugin
source layout: one directory per plugin and a generated `catalog.toml`.

| Plugin | Description |
| --- | --- |
| [Quick Settings](quick-settings/) | GNOME-style quick settings: sliders, toggles with submenus, media, and optional upcoming events and system graphs. |
| [Niri Workspace Columns](niri-workspace-columns/) | Workspace pills with the active workspace's columns beneath: focused, on screen, or scrolled off screen. |
| [Niri Workspace Sidebar](niri-workspace-sidebar/) | GNOME-style workspace thumbnails beside niri's overview: drag a window to any workspace, a new one in between, or between columns. |

## Install

Add this repository as a plugin source, then enable a plugin from it:

```sh
noctalia msg plugins source add dgollings git https://github.com/DGollings/noctalia-plugins
noctalia msg plugins enable dgollings/quick-settings
```

### NixOS / Home Manager

Pin the repository as a flake input and add it as a read-only `path` source,
so plugin versions follow your `flake.lock`:

```nix
inputs.dgollings-noctalia-plugins = {
  url = "github:DGollings/noctalia-plugins";
  flake = false;
};
```

```nix
programs.noctalia.settings.plugins = {
  enabled = [ "dgollings/quick-settings" ];
  source = [
    { name = "official"; kind = "git"; location = "https://github.com/noctalia-dev/official-plugins"; enabled = true; }
    { name = "community"; kind = "git"; location = "https://github.com/noctalia-dev/community-plugins"; enabled = true; }
    { name = "dgollings"; kind = "path"; location = "${inputs.dgollings-noctalia-plugins}"; enabled = true; }
  ];
};
```

An explicit source list replaces Noctalia's defaults, so keep the official
and community sources in it.

## Development

Point a `path` source at your checkout to hot-reload while editing:

```sh
noctalia msg plugins source add dgollings-dev path ~/git/noctalia-plugins
```

Before pushing, run the checks CI runs:

```sh
noctalia plugins lint .
```

CI also runs the plugin store's manifest validator, and regenerates
`catalog.toml` on every push to `main` with the store's generator, so don't
edit the catalog by hand.

## License

[MIT](LICENSE)
