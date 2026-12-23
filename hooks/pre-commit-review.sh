#!/usr/bin/env bash
# pre-commit-review.sh – blocks "git commit" while there are edits without code review.
#
# Event:  PreToolUse, matcher "Bash".
# Input:  hook JSON on stdin (.tool_input.command). Only real "git commit"
#         commands are gated, everything else passes.
# Exit:   0 = allow, 2 = blocked (reason on stderr).
# Env:    REVIEW_STATE_FILE, REVIEW_SECOND_PATTERN (see review-reminder.sh, which
#         writes the state), REVIEW_GATE_DISABLED=1.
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

# Only gate genuine "git commit" commands.
if ! grep -Eq '(^|[;&| ])git[[:space:]]+commit' < <(printf '%s\n' "$CMD"); then
    exit 0
fi

python3 -c '
import json, os, sys
from pathlib import Path

try:
    state = json.loads(Path(os.environ["REVIEW_STATE_FILE"]).read_text(encoding="utf-8"))
    edits = int(state.get("edits_since_review", 0))
except (OSError, ValueError, TypeError, AttributeError):
    sys.exit(0)  # no state or a broken one: nothing tracked, nothing to block

if edits <= 0:
    sys.exit(0)

second = os.environ.get("REVIEW_SECOND_PATTERN") or ""
missing = []
if not state.get("primary_reviewed"):
    missing.append("субагент code-reviewer")
if second and not state.get("second_reviewed"):
    missing.append("второе ревью (" + second + ")")
print("BLOCKED: правок без ревью – {}. Не пройдено: {}. Запусти ревью перед коммитом."
      .format(edits, " и ".join(missing) or "ревью"), file=sys.stderr)
sys.exit(2)
'
