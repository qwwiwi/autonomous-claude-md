#!/usr/bin/env bash
# pre-push-review.sh – blocks "git push" while there are edits without code review.
#
# Event:  PreToolUse, matcher "Bash".
# Input:  hook JSON on stdin (.tool_input.command). Only real "git push"
#         commands are gated, everything else passes.
# Exit:   0 = allow, 2 = blocked (reason on stderr).
# Env:    REVIEW_STATE_FILE (written by review-reminder.sh), REVIEW_GATE_DISABLED=1.
# Needs:  bash, python3, grep.
set -euo pipefail

[[ "${REVIEW_GATE_DISABLED:-0}" == "1" ]] && exit 0
export REVIEW_STATE_FILE="${REVIEW_STATE_FILE:-${CLAUDE_PROJECT_DIR:-$PWD}/.claude/state/review-state.json}"

HOOK_INPUT="$(cat 2>/dev/null || true)"
CMD="$(printf '%s' "$HOOK_INPUT" | python3 -c '
import json, sys
try:
    print(json.load(sys.stdin).get("tool_input", {}).get("command", ""))
except Exception:
    print("")
' 2>/dev/null || true)"

# Only gate genuine "git push" commands.
if ! grep -Eq '(^|[;&| ])git[[:space:]]+push' < <(printf '%s\n' "$CMD"); then
    exit 0
fi

python3 -c '
import json, os, sys
from pathlib import Path

try:
    state = json.loads(Path(os.environ["REVIEW_STATE_FILE"]).read_text(encoding="utf-8"))
    edits = int(state.get("edits_since_review", 0))
except (OSError, ValueError, TypeError, AttributeError):
    sys.exit(0)

if edits > 0:
    print("BLOCKED: правок без code-review – {}. Нельзя пушить без ревью. Запусти субагент code-reviewer."
          .format(edits), file=sys.stderr)
    sys.exit(2)
sys.exit(0)
'
