# Hook fixtures

Sample payloads, as Claude Code and Codex send them on stdin to the hook. They are used by `docs/linux/TESTING.md` §1–§2.

- The field names match what `DynamicIsland/ClaudeNotch/ClaudeNotchStore.swift` reads.
- Paths and IDs are fake.
- `permission_request_bidi.json` contains U+202E (right-to-left override) on purpose: it must **never** be approvable.

If a newer Claude Code or Codex version changes a field, update the fixture **and** the store code, and note it in the commit.
