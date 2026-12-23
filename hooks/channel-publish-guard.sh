#!/usr/bin/env bash
# channel-publish-guard.sh – posts to your public channel go only through your publish script.
# Blocks raw Telegram Bot API content sends to the channel that bypass it.
#
# Event:  PreToolUse, matcher "Bash".
# Input:  hook JSON on stdin (.tool_input.command).
# Exit:   0 = allow, 2 = blocked (reason on stderr).
# Env:    PUBLISH_CHANNEL_RE  regex of the channel id or name, e.g.
#                             "@my_channel|-100<id>". NOT SET = the hook does nothing.
#         PUBLISH_GATE_RE     regex of your publish script (default "post\.sh")
#         PUBLISH_GUARD_LOG   default <project>/.claude/logs/hooks.log
# Needs:  bash, jq, grep.
set -euo pipefail

[[ -n "${PUBLISH_CHANNEL_RE:-}" ]] || exit 0

LOG="${PUBLISH_GUARD_LOG:-${CLAUDE_PROJECT_DIR:-$PWD}/.claude/logs/hooks.log}"
mkdir -p "$(dirname "$LOG")" 2>/dev/null || true
INPUT="$(cat)"
CMD="$(printf '%s' "$INPUT" | jq -r '.tool_input.command // ""')"
GATE_RE="${PUBLISH_GATE_RE:-post\\.sh}"

has() { grep -q "$@" < <(printf '%s\n' "$CMD"); }

targets_channel() { has -E -e "$PUBLISH_CHANNEL_RE"; }
content_send()    { has -iE 'send(Message|Photo|Poll|Animation|Video|Document|MediaGroup|Voice)|editMessage(Text|Caption)|copyMessage'; }
via_gate()        { has -E -e "$GATE_RE"; }

if targets_channel && content_send && ! via_gate; then
  { echo "[$(date -u +%FT%TZ)] channel-publish-guard BLOCK: raw channel send | cmd=$CMD" >> "$LOG"; } 2>/dev/null || true
  echo "channel-publish-guard: публикация в канал – только через ваш скрипт публикации (проверки до отправки: секреты, политика, оформление). Прямой send/edit в канал заблокирован." >&2
  exit 2
fi
exit 0
