# macos-show-desktop

Windows-style `Win+D` per-monitor Show Desktop toggle for macOS, written in standalone Swift.

## Problem

macOS's built-in Show Desktop pushes windows off the edges of every display and pops them back the moment you click any app or open a new window. On dual-monitor setups, you often want to toggle only the monitor where your mouse cursor currently is without touching apps on your other display.

## Features

- **Per-monitor targeting:** Uses CoreGraphics window bounds and cursor coordinates to identify apps with windows on the current display only.
- **Clean Finder handling:** Minimizes Finder windows on that display instead of hiding Finder globally.
- **Exact restore:** Tracks hidden bundle IDs, PIDs, and minimized Finder window IDs per display UUID under `~/.local/share/show-desktop/displays/<UUID>/`, restoring only what was hidden and returning frontmost focus cleanly.
- **Debounce & safety guards:** File lock prevents rapid double-trigger races; apps that refuse to hide are recorded so toggle state never gets stuck.
- **Built-in unit tests:** Includes 52 non-destructive pure-logic and lockfile tests via `--selftest`.

## Build & Test

```bash
./build.sh
# or manually:
swiftc -O show-desktop.swift -o show-desktop
./show-desktop --selftest
```

Bind the compiled binary to any shortcut (for example `Cmd+F4` via Karabiner-Elements or Raycast).

## Requirements

- macOS with Xcode Command Line Tools (`swiftc`)

## License

MIT
