#!/usr/bin/env bash
# compact-notify.sh – records that a context compaction happened and can notify you about it.
#
# Event:  PreCompact.
# Input:  hook JSON on stdin (not used).
# Exit:   0 always. Prints nothing: stdout of a PreCompact hook would become
#         instructions for the compaction summary.
# Env:    COMPACT_NOTIFY_CMD  shell command run in the background, e.g. your own
#                             notification script.
#         COMPACT_LOG         default <project>/.claude/logs/hooks.log
# Needs:  bash.
set -euo pipefail

LOG="${COMPACT_LOG:-${CLAUDE_PROJECT_DIR:-$PWD}/.claude/logs/hooks.log}"
mkdir -p "$(dirname "$LOG")" 2>/dev/null || true

cat >/dev/null || true

{ echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] compact-notify: ts=$(date +%s)" >> "$LOG"; } 2>/dev/null || true

if [[ -n "${COMPACT_NOTIFY_CMD:-}" ]]; then
  ( bash -c "$COMPACT_NOTIFY_CMD" >/dev/null 2>&1 < /dev/null & ) || true
fi

exit 0
