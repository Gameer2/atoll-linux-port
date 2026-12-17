# Porting brief: custom Atoll build → Linux (GNOME)

**For:** the coding agents that will build the Linux version.
**Target:** Zorin OS / Ubuntu-family Linux running GNOME on Wayland, with X11 as a fallback.
**Source of truth:** the code in this repository (the build that runs on the owner's Mac), not upstream Atoll.

| | |
|---|---|
| App | Atoll ("DynamicIsland" Xcode project), macOS, Swift + SwiftUI + AppKit |
| Version | 3.1.0, build 1637, upstream commit `1965f5d` ("Release Atoll 3.1.0 (Santorini)") |
| Custom work | The 4 commits after the snapshot in this repository ("Add Claude notch…", "Harden Claude notch bridge", "Notch: plan steps…", "Notch: agent alerts as a brief pill…"). They add the **agent notch** (Claude Code and Codex), which upstream does not have. |
| License | GPL-3.0-or-later. Your port is a derivative work: keep the license, and publish your source if you distribute it. |

This repository's first commit is the untouched upstream 3.1.0 tree, and the next four are the custom work. Treat `DynamicIsland/ClaudeNotch/` and `scripts/claude-notch-hook.sh` as the spec for the most important feature.

---

## 1. What this is, in one paragraph

On a MacBook, Atoll turns the black camera notch at the top of the screen into a live "island". When closed, it is a small pill showing glanceable things: the playing song, a volume or brightness change, Caps Lock, a timer, and in this build the step a coding agent is on. When hovered or clicked, it opens into a wider panel (690 px here) with media controls, clipboard history, a terminal, stats and so on.

**Linux has no notch, so the port draws its own pill at the top-center of the primary monitor, over GNOME's top bar.** That pill must not block clicks when idle.

---

## 2. Architecture we recommend

Two parts. Don't put everything inside the GNOME Shell process: a slow network call or a parsing bug there freezes the whole desktop.

```
┌─────────────────────────────┐   D-Bus (session bus)  ┌──────────────────────────────┐
│ atolld  (user daemon)       │ ─────────────────────▶ │ GNOME Shell extension (GJS)  │
│ Python 3 + asyncio, or Rust │ ◀───────────────────── │ draws the pill and panel     │
│ - agent bridge (Unix socket)│   signals + methods    │ - top-center overlay actor   │
│ - LLM usage polling         │                        │ - focus window check         │
│ - MPRIS, BlueZ, UPower,     │                        │ - OSD / Caps Lock hooks      │
│   weather, stats            │                        │ - keybindings, clipboard     │
│ - keep-awake inhibitor      │                        │                              │
└─────────────────────────────┘                        └──────────────────────────────┘
        ▲  Unix socket $XDG_RUNTIME_DIR/atoll/agent.sock (0600, in a 0700 dir)
        │
  claude-notch-hook.sh  ← Claude Code hooks (~/.claude/settings.json)
                        ← Codex hooks/notify (~/.codex/...)
```

- **Daemon:** a systemd **user** service (`~/.config/systemd/user/atolld.service`). It owns every piece of state and exposes it on a D-Bus interface, e.g. `org.atoll.Daemon1`. Signals: `BannerChanged`, `ApprovalsChanged`, `MediaChanged`, …. Methods: `Approve(id)`, `Deny(id)`, `AskInApp(id)`, `DismissBanner()`, ….
- **Extension:** UI only. It renders what the daemon publishes and forwards clicks. It targets the GNOME Shell version Zorin ships; check it with `gnome-shell --version`.
- **Why not GTK + layer-shell:** GNOME's Wayland compositor does not support `wlr-layer-shell`, so a normal app window cannot sit above the top bar on every workspace. Only a Shell extension can do that reliably on GNOME. On KDE or wlroots you could use GTK4 with `gtk4-layer-shell` instead, but that is out of scope.

---

## 3. Priority 1: the agent notch (custom, port this first)

This is the reason the build exists. Port its **behaviour and safety rules exactly**; the UI can be redrawn.

### 3.1 The hook script (works on Linux almost as-is)

`scripts/claude-notch-hook.sh`, installed as `~/.atoll/claude-notch-hook.sh`:

- Called by agent hooks as `claude-notch-hook.sh <EventName> [codex]`, with the event JSON on stdin.
- If the socket or the header file is missing, it exits 0 silently, so the agent behaves as if Atoll does not exist.
- It POSTs the JSON to `http://localhost/claude` over the **Unix socket**, using `curl --unix-socket`, which works the same on Linux. It sends:
  - The secret as a header **read from a 0600 file** (`-H @file`), never on the command line, where `ps` would show it.
  - `X-Atoll-Agent: claude|codex`.
- Timeouts: 110 s for `PermissionRequest`, 2 s for everything else.
- **It only ever prints back one of exactly two strings** (anything else is dropped):
  - `{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}`
  - `{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"The user denied this from the Mac notch."}}}` (change "Mac" to "Linux" or "desktop")

Linux change: move the socket and secret files from `~/.atoll/` to `$XDG_RUNTIME_DIR/atoll/` (tmpfs, per-user, 0700 by default). Keep `~/.atoll/` only for the script itself. Update the script and the daemon together.

Hook registration (`scripts/claude-notch-hooks.json`, merged into `~/.claude/settings.json`): `SessionStart`, `UserPromptSubmit`, `PreToolUse` (matcher `*`), `PermissionRequest` (matcher `*`, timeout 120), `Notification`, `Stop`, `SessionEnd`. For Codex, the same script with a second argument `codex`; Codex's `notify` sends `type: "agent-turn-complete"`.

### 3.2 The socket server (`ClaudeNotchServer.swift` → daemon)

Reproduce every one of these rules. They were added after a security review:

1. Unix socket only, no TCP port: no other process can squat a port and answer "allow". Folder 0700; refuse it if it is a symlink or not a directory. Socket 0600.
2. 32 random bytes from the OS CSPRNG (`secrets.token_hex(32)` / `getrandom`) form the token, kept as 64 hex characters in a 0600 file. Also write a 0600 header file containing `X-Atoll-Token: <token>\n`. **Fail closed:** if secure randomness is unavailable, the bridge stays off.
3. Compare the token in constant time (`hmac.compare_digest`).
4. **Linux bonus:** also check `SO_PEERCRED`, so the peer uid must equal our uid.
5. Minimal HTTP/1.1 parser that accepts only `POST /claude `. Reject:
   - Duplicate headers.
   - Any `Transfer-Encoding`.
   - A missing, non-digit or negative `Content-Length` (a negative value crashed the Mac build once).
   - Headers over 8 KiB.
   - A body over 1 MB.
6. Max 32 open connections. Drop a client that hasn't sent a full request within 10 s.
7. Body must be a JSON object, otherwise 400. Bad token: 403. The reply is `HTTP/1.1 200` with the reply body (often empty), then `Connection: close`.
8. If listening fails, retry after 3 s.

### 3.3 Event → notch state (`ClaudeNotchStore.swift` → daemon)

Sessions are keyed `"<agent>:<session_id>"`. The project name is the last path component of `cwd`.

| Event | Action |
|---|---|
| `SessionStart` | create session |
| `UserPromptSubmit` | mark working |
| `PreToolUse` | mark working. **Only plan-step changes reach the notch**, never ordinary tool calls (see 3.4). |
| `PermissionRequest` | mark working, then run the approval flow (3.5) |
| `Notification` with `notification_type == "idle_prompt"` | banner "‹Agent› needs you" + project name, 5 s, sound "Tink" |
| `Stop` | mark not working; banner "‹project› done", 4 s, sound "Glass"; force-refresh usage |
| `SessionEnd` | delete session, update keep-awake |
| `agent-turn-complete` (Codex `notify`) | banner "Codex done", 4 s, sound "Glass" |

Banner kinds: `status`, `done`, `waiting`, `warning`. **A `status` banner never replaces a more important one.** Every banner auto-clears after its duration, unless a newer banner took its place.

A watchdog runs every 60 s and marks a session that has been silent for 20 minutes as not working.

### 3.4 Plan steps, the "Step 2/5 · …" pill

Read the agent's own task list from `PreToolUse` inputs:

- `TodoWrite`: the `todos[]` list. Show `activeForm`, or `content` if there's no `activeForm`. The current step is the item with `status == "in_progress"`.
- `update_plan` (Codex): the `plan[]` list, with text in `step` and the same `status` rule.
- `TaskCreate`: append `subject`. `TaskUpdate` with `status: in_progress` and `taskId` N: current step = N−1.
- Any tool whose name **ends in** `update_plan` (the Claude desktop app's task list): `items[]` (text in `content`), or `advance: true` (go to the next step), or `start: N`.

Emit a banner only when the step index or its text actually changes. It shows a progress ring (n/total), the step text and "n/total", and it is gone after 4 s.

### 3.5 Approve / Deny card

- **If a coding app has focus, don't show the card.** Return an empty reply so the agent shows its own prompt. Under Wayland only the Shell knows which window has focus, so the extension must report it: use `global.display.focus_window.get_wm_class()`. Apps on the Mac list:
  - Claude desktop, ChatGPT/Codex
  - Terminal, iTerm2, Warp, Ghostty
  - VS Code, Cursor, Xcode

  Linux equivalents:
  - gnome-terminal, kgx (Console), ptyxis, kitty, alacritty, wezterm, ghostty, tilix, warp
  - code, cursor, jetbrains-*, zed

  When focus later moves to one of these apps, hand back **every** pending card, with an empty reply.
- Card content:
  - Agent name, project, and a friendly tool name: Bash → "Run a command"; Edit, MultiEdit, Write, NotebookEdit → "Change a file"; WebFetch → "Open a web page"; WebSearch → "Search the web"; anything else → "Use X".
  - The detail is the first of `command`, `file_path`/`notebook_path`, `url`, `query`.
- **Approve is offered only when the whole request is visible:** at most 100 characters, and no Unicode control (Cc) or format (Cf) characters, which covers newlines and bidi overrides. Otherwise the card offers only **Deny** and **Ask in app**. The displayed text replaces any such character with `·` and is capped at 160 characters.
- Approve is ignored for the first **0.8 s** after a card appears, so a click meant for something else can't approve it.
- Only the oldest card can be approved. No keyboard shortcut for Approve.
- Unanswered after 100 s → empty reply, so the agent falls back to its own prompt. Play sound "Ping" when a card appears.
- Hide the card while a volume or brightness OSD is showing; show it again afterwards.

### 3.6 Keep-awake and usage warning

- While any session is working, hold an inhibitor with the reason "AI agent is working": `org.gnome.SessionManager.Inhibit` with flags idle+suspend (8|4), or `systemd-inhibit --what=idle:sleep`. Release it when no session is working.
- **Usage warning:** when a Claude or Codex limit (5-hour or weekly) reaches ≥ 80 %, show a 6 s warning banner, e.g. "Claude 83%" + "5h limit", with sound "Funk". Warn only once per window, keyed by agent + window + reset time.
- Sounds: use `canberra-gtk-play -i <name>` or GSound with freedesktop sound-theme names (e.g. `message-new-instant`, `complete`, `dialog-warning`) mapped to Tink, Glass, Ping, Funk.
- Clicking a done, waiting or warning pill opens the agent's app through its `.desktop` file, falling back to a terminal.

### 3.7 LLM usage data (enabled: Claude ✅, Codex ✅)

- **Claude:** `GET https://api.anthropic.com/api/oauth/usage` with the OAuth access token and header `anthropic-beta: oauth-2025-04-20`. On Linux, Claude Code keeps credentials in `~/.claude/.credentials.json` under `claudeAiOauth` (`accessToken`, `refreshToken`, `expiresAt`), so read the file. There is no Keychain. Cost and token totals come from parsing `~/.claude/projects/**/*.jsonl` (see `JSONLUsageParser.swift`, `ModelPricing.swift` and `pricing.json`).
- **Codex:** `GET https://chatgpt.com/backend-api/wham/usage`. Credentials are in `auth.json`: check `$CODEX_HOME`, then `~/.codex/`, then `~/.config/codex/`. Sessions are in `~/.codex/sessions`.
- Never log tokens. Never copy credential files. Read them, use them, and keep them in memory only.
- The other providers (Copilot, Cursor, DeepSeek, OpenRouter, Antigravity, NewAPI) are **off** in this build, so skip them.

---

## 4. Priority 2: upstream features this build actually uses

These come from the user's live settings. Port the ✅ ones. Everything that is off can wait.

| Feature (setting) | On? | Mac implementation | Linux replacement |
|---|---|---|---|
| Media controls, controller = **Spotify** (`mediaController`) | ✅ | MediaRemote adapter, AppleScript | **MPRIS** over D-Bus (`org.mpris.MediaPlayer2.spotify`, or any player) |
| Lyrics, **pinned when closed** (`enableLyrics`, `pinLyricsWhenClosed`) | ✅ | see `components/Music` for the source | Same source if it's an HTTP API. LRCLIB is an open option for synced lyrics. |
| Real-time waveform | ✅ (with media) | audio capture | PipeWire monitor of the player stream + FFT (e.g. `pw-cat --record --target <node>` → numpy) |
| Music controls: right aux slot = media output (`musicAuxRightControl`) | ✅ | CoreAudio output picker | PipeWire/PulseAudio sinks (`pactl`, or `wpctl` for WirePlumber) |
| **Minimalistic UI** (`enableMinimalisticUI`) | ✅ | | default look of the port |
| **Inline HUD** for volume, brightness, Caps Lock (`inlineHUD`, Caps Lock tint white) | ✅ | replaces the macOS OSD | Extension: intercept `Main.osdWindowManager.show` to draw inside the pill. Caps Lock via `Clutter.get_default_backend().get_default_seat().get_keymap()` `state-changed`. |
| Bluetooth battery % (`showBluetoothBatteryPercentageText`) | ✅ | IOBluetooth, CoreBluetooth | BlueZ `org.bluez.Battery1` on D-Bus, or UPower devices. AirPods animations are cosmetic. |
| **Clipboard manager**, own shortcut (`enableClipboardManager`) | ✅ | NSPasteboard polling | In the extension, `St.Clipboard` (Wayland blocks clipboard polling from outside the Shell). Store history in the daemon. |
| **Color picker**, own shortcut (`enableColorPickerFeature`) | ✅ | screen sampling | `org.freedesktop.portal.Screenshot.PickColor`, or the Shell's own screenshot D-Bus |
| **Stats** (`enableStatsFeature`) | ✅ | IOKit, host stats | `/proc/stat`, `/proc/meminfo`, `/sys/class/thermal`, `/sys/class/power_supply`, network counters |
| **Terminal tab**, own shortcut (`enableTerminalFeature`) | ✅ | SwiftTerm embedded | A Shell extension can't embed VTE. Toggle a small GTK4 + VTE window under the pill with the shortcut, Quake-style. |
| **Timer**, demo-timer shortcut (`enableTimerFeature`) | ✅ | | pure logic + pill |
| **Mirror** (camera preview, `showMirror`) | ✅ | AVFoundation | GTK4 window with GStreamer `pipewiresrc` (Camera portal) or `v4l2src` |
| Lock-screen weather, inline style | ✅ | CoreLocation + weather | GeoClue for location, Open-Meteo for the forecast. The extension's `unlock-dialog` session mode is needed to draw on the lock screen. |
| Keep-awake toggle, own shortcut (`toggleCaffeinate`) | ✅ | IOPM assertion | same inhibitor as 3.6 |
| Haptics (`enableHaptics`) | ✅ | Force Touch trackpad | **drop**: no equivalent |
| Menu-bar icon (`menubarIcon`) | ✅ | NSStatusItem | `PanelMenu.Button` in the top bar |
| Custom idle animation (Lottie JSON: cat, dog, reindeer…) | ✅ | Lottie | `rlottie`, or pre-render to an animated WebP/GIF. Optional. |
| Modern close animation | ✅ | SwiftUI | Clutter `ease()` transitions |
| Global shortcuts: toggle notch, sneak peek, clipboard, color picker, terminal, caffeinate, demo timer | ✅ | KeyboardShortcuts lib | `Main.wm.addKeybinding` + a GSettings schema. **The user's actual key combos are not included:** let the user set them. |
| Open-notch width **690 px** (`openNotchWidth`) | ✅ | | default |
| External display style: "Standard Notch" | ✅ | | draw the pill on the primary monitor, with a monitor picker |
| Screen assistant (AI, mic + screen capture) | ❌ off | | skip |
| Lunar, BetterDisplay integrations | ❌ off | | skip |
| Lighting effect | ❌ off | | skip |
| Sparkle auto-update | ❌ disabled on purpose | | **drop** (ship as a git repo or package) |

Mac-only things to **delete, not port:**
- Sparkle
- AppleScript automation of Music and Notes
- MusicKit animated artwork
- Metal shaders (`default.metallib`)
- AirPods-specific .mov animations (optional cosmetic)
- Accessibility auto-prompt
- Every `NSWorkspace` bundle-ID check (replace with WM_CLASS or `.desktop` IDs)

---

## 5. Suggested order of work

1. **Daemon skeleton + D-Bus interface + extension that shows a dummy pill** at top-center, on all workspaces, over full-screen apps, click-through when idle.
2. **Agent bridge** (sections 3.1–3.3) and the step, done and waiting pills. Test with real Claude Code hooks on Linux.
3. **Approve/Deny card** (3.5) with every guard. Write tests for these: long, multi-line and bidi commands must never be approvable, and nothing can be approved in the first 0.8 s.
4. Keep-awake + usage polling + warning (3.6, 3.7).
5. MPRIS media + inline volume, brightness and Caps Lock HUD.
6. Clipboard, colour picker, timer, stats, Bluetooth battery.
7. Terminal drop-down, mirror, lock-screen weather, idle animations.

## 6. Acceptance checks

- With the daemon stopped, Claude Code and Codex behave exactly as without Atoll: the hook exits 0, prints nothing, and adds no delay.
- A second user account on the machine cannot connect to the socket.
- No secret appears in `ps aux`, in logs, or in `journalctl --user -u atolld`.
- Approving from the pill makes Claude Code run the tool. Denying makes it report "The user denied this from the … notch."
- With a terminal or editor focused, no card appears and the agent's own prompt shows.
- The pill never steals keyboard focus and never blocks clicks on the top bar when idle.
- Works on Wayland (Zorin's default) and X11.

## 7. Files to read first in the repo

- `DynamicIsland/ClaudeNotch/ClaudeNotchServer.swift`: socket and security rules
- `DynamicIsland/ClaudeNotch/ClaudeNotchStore.swift`: events, plan steps, approvals, keep-awake, usage warning
- `DynamicIsland/ClaudeNotch/AgentLiveActivity.swift`: pill layout (ring, wing sizes, 230 px max label)
- `DynamicIsland/ClaudeNotch/ClaudeNotchPanel.swift`: approval card placement (460 px wide, under the notch)
- `scripts/claude-notch-hook.sh`, `scripts/claude-notch-hooks.json`
- `DynamicIsland/managers/LLMUsage/` (Claude and Codex providers + `Quota/`)
- `DynamicIsland/components/{Music,OSD,Clipboard,ColorPicker,Stats,Timer,Webcam,LockScreen}/` for the upstream features in section 4
