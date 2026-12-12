# Spaceman Cheat Sheet

Quick reference for every keyboard shortcut, overlay control, menu action, and AppleScript / CLI command in Spaceman.

---

## Global Keyboard Shortcuts

*(All customizable in **Preferences → General**, `⌃⌥⌘P`)*

| Shortcut | Action |
|----------|--------|
| **`⌃⌥⌘K`** | **Workspace Picker** (Browse mode — preview & switch Spaces) |
| **`⌃⌥⌘M`** | **Move Window Picker** (preview & send focused window to any Space) |
| **`⌃⌥⌘N`** | **Bulk Rename Workspaces** (rename & color all Spaces at once) |
| **`⌃⌥⌘T`** | **Remote Tmux Launcher** (SSH host → pick tmux sessions → tile on any monitor) |
| **`⌃⌥⌘L`** | **Tile Monitor Windows** — auto-tile focused monitor (press again within 8s to cycle *Auto Grid → Master + Stack → Columns → Rows*) |
| **`⌃⌥⌘Z`** | **Zoom / Unzoom Window** — fill monitor, press again to restore previous tile |
| **`⌃⌘⌫`** | **Switch Back** — jump to previously active Space |
| **`⌃⌘↑`** / **`⌃⌘↓`** | **Switch Up / Down** one row (when grid columns are configured) |
| **`⌃⌥⌘R`** | **Refresh** Spaces & menu bar icons |
| **`⌃⌥⌘P`** | **Preferences…** |

### Fast Workspace Hotkeys *(enable in Preferences → General → Workspace hotkeys)*

| Shortcut | Action |
|----------|--------|
| **`⌥1` – `⌥9`** | Jump directly to Space 1–9 |
| **`⌥⇧1` – `⌥⇧9`** | Move focused window to Space 1–9 (stay on current Space) |
| **`⌥Tab`** | Cycle to the next desktop on the focused display |

---

## Inside Overlays

### Workspace Preview & Move (`⌃⌥⌘K` / `⌃⌥⌘M`)

| Input | Browse Mode (`⌃⌥⌘K`) | Move Window Mode (`⌃⌥⌘M`) |
|-------|----------------------|---------------------------|
| **Type** | Filter by Space name, number, or running app (`dev`, `ghostty`, `safari`) | Same |
| **`↑` `↓` `←` `→`** / **`Tab`** | Move selection | Same |
| **`↩`** or **click** | Switch to Space | Move window & **stay** |
| **`⇧↩`** or **`⇧`-click** | Move window & **stay** | Move window & **follow** |
| **`⌥↩`** | Switch to Space | Move window & **follow** |
| **`1` – `9`** *(empty search)* | Quick-switch to Space 1–9 | Quick-move to Space 1–9 (`⇧1`–`9` to follow) |
| **`⌘M`** | Switch to Move mode | Switch to Browse mode |
| **`Esc`** | Close | Close |

### Bulk Rename (`⌃⌥⌘N`)

| Input | Action |
|-------|--------|
| **`↩`** | Move to next Space row |
| **`⌘↩`** | Save all names & colors |
| **Rows / Quick List** | Switch between per-row editing and pasteable line/comma list |
| **Presets ▾** | Apply name/color presets or **Clear All Colors / Names** |
| **`Esc`** | Cancel |

### Remote Tmux Launcher (`⌃⌥⌘T`)

| Action | What it does |
|--------|--------------|
| **Click host chip** or type host + **`↩`** | Query tmux sessions, pane commands & working folders via SSH |
| **All / Active / Stale** tabs | Filter sessions (auto-selects recent active sessions up to Top 6; stale > 7d) |
| **Sliders icon (`⚙`)** | Adjust auto-select cap (`Top 4 / 6 / 9 / All`) and stale threshold (`24h`–`30d`) |
| **Eye icon** on a row | Toggle inline live `tmux capture-pane` preview |
| **Arrow icon** *(Stale)* | **Peek** — open that single session without closing the panel |
| **Trash icon** *(Stale)* | **Kill** — run `tmux kill-session` on the remote host (with confirmation) |
| **Monitor / Space / Layout** | Pick destination monitor, Space, and layout *(remembered per host)* |
| **Transport (`Auto (et → ssh)`)** | Defaults to Eternal Terminal (`et`) with automatic cached per-host fallback to `ssh` (and a **Retry et** link if cached as unavailable) |
| **Close N Open** | Close local `[host:*]` terminal windows (remote tmux sessions stay alive) |
| **`↩`** (**Open & Tile / Re-tile**) | Open missing sessions, reuse open ones, and tile on target monitor |

---

## Menu Bar Mouse Controls

| Action | Result |
|--------|--------|
| **Left-click a Space icon** | Switch directly to that Space |
| **Right-click menu bar icon** | Open Spaceman menu (Spaces list, icon style, Remote Tmux, Tile, Preferences, Updates) |
| **Scroll wheel on menu bar icon** | Resize menu bar icon |

---

## AppleScript / Terminal Commands

### Spaces & Window Moving

```bash
# Switch to a Space by number or name (optional: on display N, using smooth|fast|instant)
osascript -e 'tell application "Spaceman" to switch to space 2'
osascript -e 'tell application "Spaceman" to switch to space "Dev" using instant'
osascript -e 'tell application "Spaceman" to switch to space 1 on display 2'

# Relative & history switching
osascript -e 'tell application "Spaceman" to switch left'
osascript -e 'tell application "Spaceman" to switch right'
osascript -e 'tell application "Spaceman" to switch up'
osascript -e 'tell application "Spaceman" to switch down'
osascript -e 'tell application "Spaceman" to switch back'

# Move focused window to a Space (following true = jump along with it)
osascript -e 'tell application "Spaceman" to move window to space 5'
osascript -e 'tell application "Spaceman" to move window to space "Dev" following true'
osascript -e 'tell application "Spaceman" to move window to space 1 on display 2'

# Inspect Spaces & displays
osascript -e 'tell application "Spaceman" to get {current space number, current space name, display count, current display number}'
osascript -e 'tell application "Spaceman" to get space names'
```

### Local Window Tiling

```bash
# Cycle layouts on the focused monitor (Auto Grid -> Master + Stack -> Columns -> Rows)
osascript -e 'tell application "Spaceman" to tile windows'

# Apply a specific layout: grid | master | columns | rows
osascript -e 'tell application "Spaceman" to tile windows using layout "master"'
```

### Remote Tmux Sessions

```bash
# Open & tile recent active sessions on a monitor (by partial name or 1-based display number)
osascript -e 'tell application "Spaceman" to open remote tmux "p26" on display "LG"'
osascript -e 'tell application "Spaceman" to open remote tmux "a24" on display "GP27" using layout "rows"'

# Open specific comma-separated sessions
osascript -e 'tell application "Spaceman" to open remote tmux "p26" on display "LG" using layout "grid" sessions "11,19,23"'

# Close all local terminal windows tagged for a host (remote tmux sessions stay alive)
osascript -e 'tell application "Spaceman" to close remote tmux "p26"'
```

### Utilities

```bash
osascript -e 'tell application "Spaceman" to refresh'
osascript -e 'tell application "Spaceman" to open preferences'
```

---

## Troubleshooting One-Liners

```bash
# Reset stale Accessibility hash after reinstalling an ad-hoc build (then re-add in System Settings)
tccutil reset Accessibility dev.ruittenb.Spaceman

# Keep macOS from auto-rearranging Spaces by most recent use
defaults write com.apple.dock mru-spaces -bool false && killall Dock

# View Spaceman diagnostic logs from the last 5 minutes
/usr/bin/log show --last 5m --predicate 'subsystem == "dev.ruittenb.Spaceman"' --style compact
```
