#!/usr/bin/env bash
# statusline-limits.sh – status line command that caches the usage limits for limit-tier-hook.sh.
# A small helper written for this kit, not a hook: hooks do not receive the
# limits, the status line does (rate_limits in its JSON input).
#
# Event:  settings.json "statusLine" (install.sh --statusline).
# Input:  status line JSON on stdin.
# Exit:   0 always; prints one status line.
# Env:    LIMITS_FILE  default ~/.claude/usage/rate-limits.json
# Needs:  bash, jq. rate_limits exists only for Claude subscribers and only after
#         the first answer of a session.
set -uo pipefail

INPUT="$(cat)"
FILE="${LIMITS_FILE:-$HOME/.claude/usage/rate-limits.json}"

CACHE="$(printf '%s' "$INPUT" | jq -c 'select(.rate_limits.seven_day.used_percentage != null)
    | {updated_at: (now | floor), rate_limits: .rate_limits}' 2>/dev/null || true)"
if [[ -n "$CACHE" ]]; then
    mkdir -p "$(dirname "$FILE")" 2>/dev/null && printf '%s\n' "$CACHE" > "$FILE.$$" 2>/dev/null \
        && mv "$FILE.$$" "$FILE" 2>/dev/null
fi

printf '%s' "$INPUT" | jq -r '
    "\(.model.display_name // "Claude")"
    + (if .rate_limits.seven_day.used_percentage != null
       then " | week \(.rate_limits.seven_day.used_percentage | floor)%" else "" end)
    + (if .rate_limits.five_hour.used_percentage != null
       then " | 5h \(.rate_limits.five_hour.used_percentage | floor)%" else "" end)' 2>/dev/null || true
exit 0
