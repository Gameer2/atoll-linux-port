# Atoll → Linux port (unofficial)

This repository is the starting point for bringing a **customised build of [Atoll](https://github.com/Ebullioscopic/Atoll)** to Linux (GNOME, e.g. Zorin OS or Ubuntu). Atoll is a macOS app that turns the MacBook notch into a "Dynamic Island".

It is **not** the official Atoll project, and it is not affiliated with or endorsed by its authors or by Apple.

## What's in here

| Path | What it is |
|---|---|
| `DynamicIsland/`, `DynamicIsland.xcodeproj/`, … | The macOS source the port starts from: upstream Atoll 3.1.0 plus four custom commits that add the **agent notch** (live Claude Code and Codex status, Approve/Deny, done alerts, keep-awake, usage warning). Read it as the spec; it builds only on macOS. |
| `AGENTS.md` | **Instructions for the coding agent** doing the port. Start here. |
| `docs/linux/PORTING.md` | The porting brief: every feature, its Linux replacement, the architecture and the order of work. |
| `docs/linux/TESTING.md` | The tests the port must pass, from unit tests to a manual checklist on a real desktop. |
| `docs/linux/fixtures/` | Sample hook events from Claude Code and Codex, for tests. |
| `linux/` | Where the Linux port goes; it doesn't exist yet. |
| `README-ATOLL.md` | The original Atoll README. |

## How to use it

1. Clone it on the Linux machine.
2. Open it with your coding agent (Claude Code, Codex, …). The agent reads `AGENTS.md` on its own; if it doesn't, tell it: *"Read AGENTS.md and follow it."*
3. Review the agent's work against `docs/linux/TESTING.md` before you trust the Approve button.

## License

GPL-3.0-or-later, the same as Atoll (see `LICENSE`, `NOTICE`, `TRADEMARKS`). If you distribute the Linux port, publish its source under the same license.
