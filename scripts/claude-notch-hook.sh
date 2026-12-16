#!/bin/sh
# Claude Code hook -> custom Atoll notch.
# Reads the hook's JSON on stdin and posts it to Atoll on this Mac only.
# If Atoll is not running, or anything fails, it prints nothing and exits 0,
# so Claude Code carries on exactly as it would without the notch.
#
# Usage in ~/.claude/settings.json:  "$HOME/.atoll/claude-notch-hook.sh <EventName>"
# Codex (~/.codex/config.toml):       notify = ["/Users/<you>/.atoll/claude-notch-hook.sh", "codex"]

TOKEN_FILE="$HOME/.atoll/claude-token"
[ -r "$TOKEN_FILE" ] || exit 0
TOKEN=$(cat "$TOKEN_FILE")

EVENT="$1"
case "$EVENT" in
  PermissionRequest) WAIT=110 ;;
  *) WAIT=2 ;;
esac

if [ "$EVENT" = "codex" ]; then
  # Codex passes its JSON as the last argument instead of on stdin.
  BODY="$2"
  [ -n "$BODY" ] || exit 0
  printf '%s' "$BODY" | curl -s --max-time 2 -X POST \
    -H "X-Atoll-Token: $TOKEN" -H "Content-Type: application/json" \
    --data-binary @- "http://127.0.0.1:47823/claude" >/dev/null 2>&1
  exit 0
fi

REPLY=$(curl -s --max-time "$WAIT" -X POST \
  -H "X-Atoll-Token: $TOKEN" -H "Content-Type: application/json" \
  --data-binary @- "http://127.0.0.1:47823/claude" 2>/dev/null) || exit 0

if [ "$EVENT" = "PermissionRequest" ] && [ -n "$REPLY" ]; then
  printf '%s' "$REPLY"
fi
exit 0
