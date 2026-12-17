# Instructions for the coding agent

You are porting a customised build of Atoll, a macOS "Dynamic Island" for the MacBook notch, to **Linux with GNOME** (target: Zorin OS 18 and Ubuntu 24.04+; Wayland first, X11 must also work).

## Read first, in this order

1. `docs/linux/PORTING.md`: what to build, the architecture, every feature and its Linux replacement, and the order of work.
2. `docs/linux/TESTING.md`: what "done" means. Every milestone ends with its tests passing.
3. The macOS source it names, starting with `DynamicIsland/ClaudeNotch/` and `scripts/claude-notch-hook.sh`. **The Swift code is the spec.** When this file or PORTING.md disagrees with the code's behaviour, the code wins for the agent notch; flag the conflict to the human.

## Ground rules

- **Put all Linux code under `linux/`:**
  - `linux/daemon/`: the user service, Python 3.11+ with asyncio (or Rust if the human asks)
  - `linux/extension/`: the GNOME Shell extension (GJS, ESM, targeting the installed `gnome-shell --version`)
  - `linux/hook/`: the agent hook script
  - `linux/tests/`: all tests
  - `linux/install.sh` and `linux/uninstall.sh`

  Don't change the macOS code; read it only.
- **The agent notch's safety rules are not negotiable** (PORTING.md §3.2 and §3.5): Unix socket in a 0700 directory, a token compared in constant time, `SO_PEERCRED` uid check, strict request parsing, and Approve only when the whole request is visible, never within 0.8 s, oldest card only. Don't weaken one to make something work. If a rule seems impossible, stop and ask the human.
- **Fail open toward the agent's own prompt, never toward "allow".** Every error, timeout or missing component returns an empty reply, so Claude Code and Codex fall back to their normal permission prompt.
- **Never log, print, commit or copy secrets:** the Atoll token, `~/.claude/.credentials.json`, `~/.codex/auth.json`. Read them, use them, keep them in memory.
- **Keep GNOME Shell responsive.** No network calls, file parsing or blocking work inside the extension; that lives in the daemon. The extension renders state from D-Bus and forwards clicks.
- **Keep the license.** New files carry `SPDX-License-Identifier: GPL-3.0-or-later`.
- **Ask before you drop or redesign a feature.** Features that are *off* in the owner's build (listed in PORTING.md §4) may be skipped.
- Small commits, one milestone at a time. Don't claim a milestone is done until its tests in TESTING.md pass; paste the test output in your summary.

## Milestones (from PORTING.md §5)

| # | Milestone | Done when |
|---|---|---|
| 1 | Daemon skeleton, D-Bus interface, extension shows a dummy pill | TESTING.md §5 checks E1–E6 pass |
| 2 | Agent bridge: hook, socket server, events, plan-step pills | §1 (U1–U4) and §2 (H1–H7) pass, plus §4 I1–I3 |
| 3 | Approve/Deny card with all guards | §1 U5 and §3 S1–S8 pass, plus §4 I4–I8 |
| 4 | Keep-awake, usage polling, usage warning | §1 U6–U8 pass, plus §4 I9 |
| 5 | Media (MPRIS), lyrics, inline volume, brightness and Caps Lock HUD | §5 E7–E10 |
| 6 | Clipboard, colour picker, timer, stats, Bluetooth battery | §5 E11–E15 |
| 7 | Drop-down terminal, mirror, lock-screen weather, idle animation | §5 E16–E19 |

At every milestone, also run §6 (resources) and the full automated suite:

```bash
cd linux && python -m pytest -q tests/ && shellcheck hook/*.sh install.sh uninstall.sh
```

## Layout to create

```
linux/
  daemon/atolld/        __main__.py, bridge.py (socket+HTTP), store.py (events/approvals),
                        plan.py, keepawake.py, usage.py, media.py, dbus_api.py, …
  daemon/atolld.service systemd --user unit
  extension/atoll@<your-namespace>/   metadata.json, extension.js, prefs.js, stylesheet.css,
                        schemas/org.gnome.shell.extensions.atoll.gschema.xml
  hook/atoll-agent-hook.sh
  tests/                unit, hook, security and integration tests (TESTING.md)
  install.sh / uninstall.sh
```

## Installing the hooks (what install.sh must do)

- Copy the hook to `~/.atoll/atoll-agent-hook.sh` (mode 0755) and make sure `$XDG_RUNTIME_DIR/atoll/` is created by the daemon, not by the installer.
- **Merge** the hook entries into `~/.claude/settings.json`. Never overwrite the file. Keep a backup, and the merge must be idempotent. The events and timeouts are in PORTING.md §3.1.
- For Codex, register the same script with the second argument `codex`.
- `uninstall.sh` removes exactly what install.sh added and nothing else.

## When you finish

Report to the human:
- What works.
- What was skipped and why.
- The test output.
- Any rule from this file you could not meet.
