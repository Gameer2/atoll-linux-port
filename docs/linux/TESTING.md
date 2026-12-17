# Testing the Linux port

Every check has an ID. AGENTS.md says which IDs close each milestone.

- **Automated** checks (§1–§3) live in `linux/tests/` and run with `python -m pytest -q linux/tests`.
- **Integration** checks (§4) need a real Claude Code or Codex on the machine.
- **Desktop** checks (§5) are done by a human on a real GNOME session. The agent writes down the steps and the human ticks them off.

Sample hook payloads are in `docs/linux/fixtures/`. Each one is the JSON an agent sends on stdin.

---

## §1 Unit tests (daemon)

### U1 · HTTP request parser
Feed raw bytes to the parser; no socket is needed.

| Input | Expected |
|---|---|
| Valid `POST /claude HTTP/1.1` with correct `Content-Length` and a JSON body | request |
| Same, but split over 3 chunks | `incomplete`, `incomplete`, then request |
| `GET /claude`, `POST /other`, `POST /claudeX` | invalid |
| The same header twice (any header, any case) | invalid |
| Any `Transfer-Encoding` header | invalid |
| `Content-Length`: missing, `-1`, `+5`, `1e3`, `٥` (Arabic-Indic digit), ` 5x` | invalid |
| `Content-Length` > 1 000 000 | invalid |
| No `\r\n\r\n` after 8 192 bytes | invalid |
| A header line without `:` | invalid |
| Body shorter than `Content-Length` | `incomplete` |

### U2 · Token and files
- The token is 64 lowercase hex characters, from `secrets`/`getrandom`. Two fresh installs produce different tokens.
- An existing valid token is reused, and an invalid one (wrong length, non-hex) is replaced.
- Token file and header file: mode `0600`. Directory: `0700`. Socket: `0600`.
- If the directory is a **symlink** or a regular file → the bridge refuses to start and logs one line without the token.
- If the random source raises → the bridge stays off (fail closed).
- Token comparison uses `hmac.compare_digest`. Assert this by inspection, or by patching it.

### U3 · Event handling
Replay the fixtures through `store.receive()` and check the state:

| Fixture | Expected |
|---|---|
| `session_start.json` | session exists, not working |
| `user_prompt_submit.json` | working = true, keep-awake requested |
| `pre_tool_use_bash.json` | working, **no banner** (ordinary tool) |
| `notification_idle.json` | banner kind `waiting`, "Claude needs you", subtitle = project, 5 s |
| `stop.json` | working = false, banner `done` "‹project› done", 4 s, usage refresh triggered |
| `session_end.json` | session removed, keep-awake released if none left |
| `codex_agent_turn_complete.json` with agent=codex | banner "Codex done" |
| unknown `hook_event_name` | empty reply, no state change |

Also check:
- A `status` banner arriving while a `done`/`waiting`/`warning` banner is showing is **ignored**.
- A banner clears after its time, unless a newer one replaced it. Use a fake clock.
- The project name is the last path component of `cwd`. A missing or empty `cwd` gives `Claude`.

### U4 · Plan steps

| Input sequence | Expected banners |
|---|---|
| `pre_tool_use_todowrite.json` (3 items, #2 in_progress) | one: "‹activeForm of #2›", "2/3" |
| Same fixture again | **none** (unchanged) |
| Same list, #3 now in_progress | "…#3", "3/3" |
| Codex `update_plan` (`plan[].step`, `status`) | same rules |
| `TaskCreate` ×3, then `TaskUpdate {taskId:"2", status:"in_progress"}` | "‹subject 2›", "2/3" |
| A tool named `mcp__x__update_plan` with `items[]`, then `{advance:true}`, then `{start:1}` | steps 1 → 2 → 1 |
| `TaskUpdate` with taskId 0 or > count | none |
| Step text containing `‮` or `\n` | shown with `·` in their place |

### U5 · Approvals (the most important unit tests)

| Case | Expected |
|---|---|
| `permission_request_bash_short.json` (`ls -la`, no coding app focused) | card added, `canApproveHere = true`, sound "Ping" |
| A command of exactly 100 characters | approvable |
| 101 characters | **not** approvable (Deny / Ask in app only) |
| Contains `\n`, `\t`, `\r`, U+202E (RLO), U+2066 (LRI), U+200B (ZWSP), U+FEFF | **not** approvable, and shown with `·` |
| The shown text is capped at 160 characters with `…` | yes |
| `approve()` 0.5 s after the card appeared | ignored |
| `approve()` at 0.8 s or later | reply = the exact allow JSON (PORTING.md §3.1) |
| `approve()` on the second card while a first card is pending | ignored |
| `deny()` | reply = the exact deny JSON |
| `askInApp()` | empty reply |
| No answer for 100 s (fake clock) | empty reply, card removed |
| Focused window is a coding app when the request arrives (gnome-terminal, kgx, ptyxis, kitty, alacritty, wezterm, ghostty, tilix, code, cursor, jetbrains-*, zed) | empty reply at once, no card |
| Focus moves to a coding app while 2 cards are pending | both get empty replies |
| Tool names: Bash, Edit, MultiEdit, Write, NotebookEdit, WebFetch, WebSearch, Foo | "Run a command", "Change a file" ×4, "Open a web page", "Search the web", "Use Foo" |
| Detail priority: `command` > `file_path`/`notebook_path` > `url` > `query` > tool name | yes |

### U6 · Keep-awake
- The first working session takes an inhibitor with reason "AI agent is working". A second one doesn't take another.
- The last session stopping releases it.
- A session silent for 20 minutes is marked not working (fake clock), which releases the inhibitor.

### U7 · Usage warning

| Snapshot | Expected |
|---|---|
| Claude 5-hour at 0.79 | nothing |
| Claude 5-hour at 0.80 | banner `warning` "Claude 80%", "5h limit", 6 s, sound "Funk" |
| Same window again at 0.95 | nothing (already warned) |
| New `resetsAt` at 0.85 | warns again |
| Codex weekly at 0.9 | "Codex 90%", "week limit" |

### U8 · Credentials
- Claude: reads `~/.claude/.credentials.json` → `claudeAiOauth.accessToken`, from a temp HOME in the test. Codex: `$CODEX_HOME/auth.json`, then `~/.codex/auth.json`, then `~/.config/codex/auth.json`.
- Missing, unreadable or invalid file → the provider reports "not detected" and nothing crashes.
- **No secret in logs:** run a full usage refresh with `caplog` at DEBUG and assert that the fake token string appears nowhere in the log output.

---

## §2 Hook script tests

Run against a throwaway fake server on a temp socket. Use bats or pytest with `subprocess`.

| ID | Case | Expected |
|---|---|---|
| H1 | No socket, or no header file | exit 0, **empty stdout**, returns in < 200 ms |
| H2 | `PermissionRequest`, server returns the exact allow JSON | that JSON on stdout |
| H3 | Server returns the exact deny JSON | that JSON on stdout |
| H4 | Server returns anything else (`{"behavior":"allow"}`, the allow JSON + a space, HTML, an empty body) | **empty stdout** |
| H5 | Any other event, even if the server returns the allow JSON | empty stdout |
| H6 | While the hook is running, read `/proc/<pid>/cmdline` of curl | the token is **not** in it |
| H7 | Second argument `codex` | server sees `X-Atoll-Agent: codex`; with no argument it sees `claude` |

Also run `shellcheck linux/hook/*.sh` with zero warnings.

---

## §3 Security tests

| ID | Check | How |
|---|---|---|
| S1 | Another user can't connect | `sudo -u nobody curl --unix-socket $XDG_RUNTIME_DIR/atoll/agent.sock …` → permission denied |
| S2 | Peer uid is checked | a unit test with a mocked `SO_PEERCRED` of uid+1 → connection closed, no reply |
| S3 | Wrong or missing token | 403, no state change |
| S4 | Fuzz the parser | `hypothesis` over random bytes: never an exception and never a hang; result ∈ {incomplete, invalid, request} |
| S5 | Connection cap | open 33 idle connections → the 33rd is closed at once |
| S6 | Slow client | send one byte per second → dropped at 10 s |
| S7 | Daemon killed while a card is pending | the hook returns empty within its timeout, and Claude Code shows its own prompt |
| S8 | Nothing is approvable unseen | for every case in U5 marked "not approvable", clicking Approve in the real extension does nothing |

---

## §4 Integration with real agents (Linux machine, daemon + extension running)

Run Claude Code with the hooks installed by `install.sh`. Repeat the relevant rows for Codex.

| ID | Do | Expect |
|---|---|---|
| I1 | Start a session and give it a 3-step task, so it makes a todo list | pills "Step 1/3 · …", "2/3", "3/3", each for ~4 s; nothing for ordinary reads and edits |
| I2 | Let it finish | "‹project› done" pill + sound |
| I3 | Leave it waiting for input | "Claude needs you" pill |
| I4 | Focus a non-coding window (e.g. Files) and ask it to run `ls` | Approve/Deny card under the pill |
| I5 | Click Approve | the command runs in Claude Code |
| I6 | Ask again and click Deny | Claude Code reports "The user denied this from the … notch." |
| I7 | Keep a terminal or VS Code focused and ask again | no card; Claude Code's own prompt appears |
| I8 | Ask for a long multi-line command | the card shows only Deny / Ask in app |
| I9 | While it works: `systemd-inhibit --list` | "AI agent is working" listed; gone after Stop |
| I10 | `systemctl --user stop atolld`, then use Claude Code normally | no delay, no errors, normal prompts |
| I11 | `./uninstall.sh` | `~/.claude/settings.json` is back to the backup, apart from your own later edits |

---

## §5 Desktop checks (human, real GNOME session)

Do each on **Wayland** and on **X11** (choose at the login screen), and note the GNOME Shell version.

| ID | Check |
|---|---|
| E1 | The pill sits top-center on the primary monitor, above the top bar, on every workspace |
| E2 | It stays above a full-screen app (a video in Firefox or Brave, full screen) |
| E3 | When idle, clicks pass through it to the top bar and windows below |
| E4 | It never takes keyboard focus; typing in another app is never interrupted |
| E5 | Hover or click opens the 690 px panel; moving away closes it |
| E6 | `journalctl --user -b -g atoll` and `journalctl -b /usr/bin/gnome-shell` show no errors or warnings from the extension |
| E7 | Spotify playing: title, artist, artwork and controls work; it follows another MPRIS player when Spotify closes |
| E8 | Lyrics: they sync, and stay pinned with the notch closed |
| E9 | Volume, brightness and Caps Lock keys show inside the pill instead of GNOME's OSD; an approval card hides while they show |
| E10 | Waveform moves with the music and stops on pause |
| E11 | Clipboard history: copy 3 texts, open with the shortcut, paste an older one |
| E12 | Colour picker returns the right hex value for a known colour |
| E13 | Timer counts down, alerts at zero, and survives closing the panel |
| E14 | Stats: CPU, memory and battery match `top` and `upower -d` within a few % |
| E15 | Bluetooth headphones: battery % appears when they connect |
| E16 | Drop-down terminal toggles with its shortcut and keeps its session |
| E17 | Mirror shows the webcam and releases it when closed (the camera light goes off) |
| E18 | Lock screen shows the weather inline |
| E19 | The idle animation plays without pushing gnome-shell CPU up |
| E20 | Unplugging or adding a monitor moves the pill correctly |
| E21 | Disabling the extension in the Extensions app removes everything at once, with no leftovers drawn |

---

## §6 Resources (every milestone)

- `atolld` RSS < 80 MB, and idle CPU ≈ 0 % over 5 minutes (`pidstat -p <pid> 5`).
- gnome-shell CPU with the extension idle is no higher than with it disabled (±1 %).
- gnome-shell memory doesn't grow over one hour of normal use with the extension on (check `ps -o rss`).
- Usage polling runs no more often than once a minute; check the daemon's debug log.

---

## §7 Definition of done

- All of §1–§3 green in CI (`pytest`, `shellcheck`, and `ruff` if Python).
- §4 I1–I11 done by the human with Claude Code, and I1–I8 with Codex.
- §5 all rows ticked on Wayland and on X11, or the reason a row can't pass written down.
- §6 within limits.
- `install.sh` and `uninstall.sh` tested on a fresh user account.
