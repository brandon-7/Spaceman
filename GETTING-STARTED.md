# Getting Started with Spaceman

A practical setup guide for running Spaceman as a fast, keyboard-driven workspace manager on macOS (inspired by AeroSpace / Omarchy), built around six fixed virtual desktops.

---

## 1. Recommended Six-Workspace Layout

Create 6 Desktops in Mission Control (press `⌃↑` and click **`+`** in the top-right Spaces Bar until you have Desktop 1 through Desktop 6), then assign each a fixed role. Keeping it to 6 keeps every shortcut within easy left-hand reach (`⌥1`–`⌥6`) and groups your core build loop (`Web` ↔ `Dev` ↔ `Agents`) on `1`–`3`:

| # | Workspace | Purpose | Typical Apps |
|---|-----------|---------|--------------|
| **1** | **Web** | Browsing, research, docs, PRs, dashboards | Safari, Chrome, Arc, documentation |
| **2** | **Dev** | Primary coding, editors, terminals | Terminal / Ghostty, Xcode, VS Code, IDE |
| **3** | **Agents** | AI coding agents, chat workspaces, long-running tasks | Antigravity, Claude, ChatGPT / Codex |
| **4** | **Comms** | Messaging, email, calendar, calls | Slack, Messages, Mail, Calendar, Zoom / Meet |
| **5** | **Ops** | Infra, monitoring, logs, databases, admin tools | Terminal / SSH, Docker, cloud consoles, DB clients |
| **6** | **Scratch** | Temporary workbench + personal/misc catch-all | Finder, PDFs, quick tests, Notes/Obsidian, Music, System Settings |

> **Tips:**
> - **Clean naming:** Name them `Web`, `Dev`, `Agents`, `Comms`, `Ops`, `Scratch` (Spaceman already shows the live `1`–`6` badge), or `1 - Web`, `2 - Dev`, etc. if you want the number inside text-only views.
> - **Clutter flick:** Use **`⌥⇧6`** (or `⌃⌥⌘M` → `6`) to send stray Finder windows, System Settings, or one-off popups straight to **Scratch** without leaving your current workspace.

---

## 2. Configure macOS Settings

Getting macOS Mission Control settings right is what makes numbered workspaces predictable and fast.

### A. Mission Control (`System Settings → Desktop & Dock → Mission Control`)

| Setting | Recommended | Why |
|---------|-------------|-----|
| **Automatically rearrange Spaces based on most recent use** | **Off** | **Critical.** Prevents macOS from shuffling Desktop 1–6 around whenever you visit a space, so `⌥1`–`⌥6` and `⌥⇧1`–`⌥⇧6` always target the same workspace. |
| **When switching to an application, switch to a Space with open windows for the application** | **On** | Lets `⌘Tab` and Spotlight jump straight to an app's home workspace. *(Turn Off only if you routinely keep separate windows of the same app on multiple spaces.)* |
| **Group windows by application** | **Off** | Shows every window as its own thumbnail in Mission Control, making visual scanning and automated window moves cleaner. |
| **Displays have separate Spaces** | **On** | Gives each monitor independent spaces. Spaceman supports moving windows both within a display and across displays. |

Terminal equivalent for disabling automatic Space rearrangement immediately:

```bash
defaults write com.apple.dock mru-spaces -bool false
killall Dock
```

### B. Mission Control Keyboard Shortcuts (`System Settings → Keyboard → Keyboard Shortcuts → Mission Control`)

1. Expand **Mission Control** in the list.
2. Enable **Switch to Desktop 1** through **Switch to Desktop 6** (macOS defaults to `⌃1`–`⌃6`).
3. Keep **Move left a space** (`⌃←`) and **Move right a space** (`⌃→`) enabled.

Spaceman uses these shortcuts for direct desktop jumps and fast fallback switching.

### C. Faster Space Transitions (Optional)

In **System Settings → Accessibility → Display**, turning **Reduce motion** **On** replaces macOS's horizontal slide animation with a quick cross-fade when switching spaces.

### D. Privacy & Security Permissions (`System Settings → Privacy & Security`)

1. **Accessibility *(Required)***
   - Add **`/Applications/Spaceman.app`** and turn its toggle **On**.
   - Needed for moving windows between spaces (via Mission Control and cross-display Accessibility), global shortcuts, and Mission Control labels.
   - *Updating an ad-hoc build:* macOS ties Accessibility trust to the binary's signature hash. When replacing `/Applications/Spaceman.app` with a newer ad-hoc release, select Spaceman and click **`−`** to remove it, then click **`+`** to re-add `/Applications/Spaceman.app`. If System Settings holds onto a stale hash, reset it first in Terminal:
     ```bash
     tccutil reset Accessibility dev.ruittenb.Spaceman
     ```
2. **Automation *(Prompted automatically)***
   - Allow Spaceman to control **System Events** (and **Ghostty** / **iTerm2** / **Terminal** when using Remote Tmux) if macOS prompts.
3. **Screen & System Audio Recording *(Optional)***
   - Enables cached `ScreenCaptureKit` desktop screenshots in the workspace preview overlay (`⌃⌥⌘K`).
   - Even without Screen Recording permission, Spaceman renders **live miniature window schematics and app icons** for every workspace automatically.

---

## 3. Configure Spaceman (`⌃⌥⌘P`)

1. **Name & color your 6 workspaces**:
   - Press **`⌃⌥⌘N`** from anywhere (or open **Spaceman Preferences → Spaces**) to open the **Bulk Workspace Editor**, where you can rename and color-code all desktops at once — either row-by-row (`↩` advances to the next space, `⌘↩` saves), via **Quick List** (paste one name per line or comma-separated), or with one click from **Presets → Dev & Agents (Web, Dev, Agents, Comms, Ops, Scratch)**.
2. **Enable Workspace Hotkeys** (**Preferences → General**):
   - Turn on **Workspace hotkeys** to enable `⌥1`–`⌥9` (switch), `⌥⇧1`–`⌥⇧9` (move focused window), and `⌥Tab` (toggle previous space).
   - Enable **Launch at login** so Spaceman starts automatically.
   - Adjust the global shortcuts if any clash with your other apps (defaults: `⌃⌥⌘K` Workspace picker, `⌃⌥⌘M` Move window picker, `⌃⌥⌘N` Quick rename, `⌃⌥⌘T` Remote Tmux launcher).
3. **Tune Appearance & Switching** (**Preferences → Appearance**):
   - Set switching speed to **Fast** or **Instant**.
   - Optionally enable **Mission Control labels** to display your workspace names directly on top of `Desktop 1`–`Desktop 6` in Mission Control.

---

## 4. Daily Keyboard Cheat Sheet

### Global Shortcuts

| Shortcut | Action |
|----------|--------|
| **`⌃⌥⌘K`** | Open **Workspace Preview Grid** (Browse mode) |
| **`⌃⌥⌘M`** | Open **Workspace Preview Grid** directly in **Move Window** mode |
| **`⌃⌥⌘N`** | Open **Bulk Workspace Rename** (rename & color all spaces at once) |
| **`⌃⌥⌘T`** | Open **Remote Tmux Launcher** (SSH into a host, pick tmux sessions, and tile them onto any monitor/Space) |
| **`⌃⌥⌘L`** | **Tile Monitor Windows** — auto-tile all visible windows on the focused monitor (press again within 8s to cycle *Auto Grid → Master + Stack → Columns → Rows*) |
| **`⌃⌥⌘Z`** | **Zoom / Unzoom Focused Window** — expand focused tile full-screen, press again to restore |
| **`⌃⌥⌘P`** | Open Spaceman Preferences |
| **`⌥1` – `⌥6`** | Jump directly to workspace 1–6 *(requires Workspace hotkeys enabled)* |
| **`⌥⇧1` – `⌥⇧6`** | Move focused window to workspace 1–6 and stay on current space *(requires Workspace hotkeys enabled)* |
| **`⌥Tab`** / **`⌃⌘⌫`** | Toggle back to your previously active workspace (MRU ping-pong) |

### Inside the Workspace Overlay (`⌃⌥⌘K` / `⌃⌥⌘M`)

| Key | Browse Mode (`⌃⌥⌘K`) | Move Window Mode (`⌃⌥⌘M`) |
|-----|----------------------|---------------------------|
| **Type** | Filter by workspace name, number, or any running app name (e.g. `dev`, `ghostty`, `safari`) | Same |
| **`↑` `↓` `←` `→` / `Tab`** | Move selection in the grid | Same |
| **`↩`** *(or click)* | Switch to selected workspace | Move focused window and **stay** on current workspace |
| **`⇧↩`** *(or `⇧`-click)* | Move focused window and **stay** | Move focused window and **follow** it |
| **`⌥↩`** | Switch to selected workspace | Move focused window and **follow** it |
| **`⇧⌥↩`** | Move focused window and **follow** it | Move focused window and **follow** it |
| **`1`–`9`** *(empty search)* | Quick-switch to workspace 1–9 | Quick-move focused window to workspace 1–9 (`⇧1`–`9` to follow) |
| **`⌘M`** | Switch to Move Window mode | Switch back to Browse mode |
| **`Esc`** | Close overlay | Close overlay |

### Remote Tmux Launcher & Tiler (`⌃⌥⌘T`)

1. Press **`⌃⌥⌘T`** (or right-click Spaceman → **Remote Tmux…**) and pick a host from your `~/.ssh/config` chips (or type any SSH host and hit `↩`).
2. Sessions are sorted by **most recent activity** with running command previews (`codex`, `python3`, `nvim`), **working folder paths** (`~/src/project`), relative ages (`5m ago`, `10d ago`), and an inline **eye** button to inspect live `tmux capture-pane` output. By default only recently active sessions (capped at Top 6, stale after 7 days — both configurable via the sliders menu) are pre-selected.
3. Use the **Stale** tab to **Peek** (open a single session without closing the panel) or **Kill** unused remote sessions over SSH.
4. Choose your target **Monitor**, **Space**, **Layout** (*Auto Grid*, *Columns*, *Rows*, *Master + Stack*), and terminal (**Ghostty** default, or iTerm2 / Terminal) — Spaceman remembers your Monitor, Space, and Layout **per host**, lets you close all open windows for a host with **Close N Open**, and reuses already-open `[host:session]` windows cleanly.

### AppleScript / Automation

```bash
# Move the focused window to workspace 5 and stay on the current space
osascript -e 'tell application "Spaceman" to move window to space 5'

# Move the focused window to "Dev" and follow it
osascript -e 'tell application "Spaceman" to move window to space "Dev" following true'

# Open and tile recent remote tmux sessions onto a specific monitor
osascript -e 'tell application "Spaceman" to open remote tmux "p26" on display "LG" using layout "grid"'

# Close all local terminal windows tagged for a host (remote tmux sessions stay alive)
osascript -e 'tell application "Spaceman" to close remote tmux "p26"'

# Tile all visible windows on the focused monitor
osascript -e 'tell application "Spaceman" to tile windows using layout "master"'

# Query current space number and all workspace names
osascript -e 'tell application "Spaceman" to get {current space number, space names}'
```
