#!/bin/sh
# Claude Code hook -> custom Atoll notch.
# Reads the hook's JSON on stdin and posts it to Atoll through a private Unix
# socket in ~/.atoll (0700). The secret goes in a 0600 header file, never on
# the command line, so it never appears in the process list.
# If Atoll is not running, or anything fails, it prints nothing and exits 0,
# so Claude Code carries on exactly as it would without the notch.
#
# Usage in ~/.claude/settings.json:  "$HOME/.atoll/claude-notch-hook.sh" <EventName>
# Usage in ~/.codex/hooks.json:        "$HOME/.atoll/claude-notch-hook.sh" <EventName> codex

DIR="$HOME/.atoll"
SOCK="$DIR/claude.sock"
HEADER="$DIR/claude-header"

[ -S "$SOCK" ] && [ -r "$HEADER" ] || exit 0

case "$1" in
  PermissionRequest) WAIT=110 ;;
  *) WAIT=2 ;;
esac

AGENT="claude"
[ "$2" = "codex" ] && AGENT="codex"

REPLY=$(curl -s --max-time "$WAIT" --unix-socket "$SOCK" -X POST \
  -H @"$HEADER" -H "X-Atoll-Agent: $AGENT" -H "Content-Type: application/json" \
  --data-binary @- "http://localhost/claude" 2>/dev/null) || exit 0

# Only a permission answer is ever passed back to Claude Code, and only if it
# is exactly one of the two answers Atoll gives.
if [ "$1" = "PermissionRequest" ]; then
  case "$REPLY" in
    '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}' | \
    '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"The user denied this from the Mac notch."}}}')
      printf '%s' "$REPLY" ;;
  esac
fi
exit 0
