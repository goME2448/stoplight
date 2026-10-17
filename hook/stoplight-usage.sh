#!/bin/bash
# Claude Code's status line command (wired as statusLine in ~/.claude/settings.json).
# Its input is the only place Claude Code hands out the plan's 5-hour and 7-day usage,
# so this saves that block for Stoplight.app and prints nothing, leaving the
# terminal's status line empty. The limits are account-wide, so whichever session
# refreshed last is current for all of them.
root="$HOME/.claude/stoplight"
mkdir -p "$root"
tmp="$root/.usage.$$"
# Written then renamed, so the app never reads a half-written file.
if jq -ce '.rate_limits | select(.five_hour or .seven_day)' > "$tmp" 2>/dev/null; then
  mv "$tmp" "$root/usage.json"
else
  rm -f "$tmp"
fi
exit 0
