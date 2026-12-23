#!/usr/bin/env bash
# bash-leak-alarm.sh – warns when a tool result contains something that looks like a secret.
#
# Event:  PostToolUse, matcher "Bash|Read"; PostToolUseFailure, matcher "Bash".
# Input:  hook JSON on stdin (.tool_response, or .error on failure).
# Exit:   0 always. A hit adds a warning to the context (additionalContext).
# Env:    LEAK_GUARD_DISABLED=1  switches the alarm off.
#         LEAK_ALARM_LOG_PATH    log (default <project>/.claude/logs/leaks.log).
# Needs:  bash, jq, python3; redact-secrets.py in the same directory.
#
# This is a canary, not a barrier: the PreToolUse rewrite (bash-leak-guard.sh)
# is the actual filter. The alarm catches leaks through the Read tool and
# through commands that were not wrapped (kill switch, skip list).

set -uo pipefail

if [[ "${LEAK_GUARD_DISABLED:-0}" == "1" ]]; then
    exit 0
fi

INPUT="$(cat)"

# The shape of tool_response differs by tool: scan every string inside it.
OUTPUT="$(printf '%s' "$INPUT" | jq -r '
    [ (.tool_response | .. | strings), (.error | strings) ] | join("\n")
' 2>/dev/null || true)"

if [[ -z "$OUTPUT" ]]; then
    exit 0
fi

FILTER="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/redact-secrets.py"
if [[ ! -f "$FILTER" ]]; then
    exit 0
fi

HITS="$(printf '%s' "$OUTPUT" | python3 "$FILTER" --scan-only 2>/dev/null || true)"

if [[ -z "$HITS" ]]; then
    exit 0
fi

TOOL="$(printf '%s' "$INPUT" | jq -r '.tool_name // "unknown"' 2>/dev/null || echo unknown)"
EVENT="$(printf '%s' "$INPUT" | jq -r '.hook_event_name // "PostToolUse"' 2>/dev/null || echo PostToolUse)"
TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
LOG="${LEAK_ALARM_LOG_PATH:-${CLAUDE_PROJECT_DIR:-$PWD}/.claude/logs/leaks.log}"
mkdir -p "$(dirname "$LOG")" 2>/dev/null || true
{ echo "[$TS] ALARM tool=$TOOL kinds=$HITS" >> "$LOG"; } 2>/dev/null || true

jq -n --arg e "$EVENT" --arg msg "leak-guard alarm: tool $TOOL emitted $HITS. The secret is now in the transcript: do not repeat it, tell the owner it should be rotated. Log: $LOG" '{
    hookSpecificOutput: {
        hookEventName: $e,
        additionalContext: $msg
    }
}'

exit 0
