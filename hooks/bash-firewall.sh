#!/usr/bin/env bash
# bash-firewall.sh – blocks destructive shell commands.
#
# Event:  PreToolUse, matcher "Bash".
# Input:  hook JSON on stdin (.tool_input.command).
# Exit:   0 = no objection (no permission decision is emitted), 2 = blocked
#         (reason on stderr), 1 = the input cannot be read, the command is NOT
#         checked (fail open: blocking here would also block the repair of jq).
# Env (all optional):
#   FIREWALL_PROTECTED_SERVICES  ERE alternation of your agent's own service,
#                                process and tmux names, e.g. "my-agent|my-gateway".
#                                Stopping or killing them is blocked.
#   FIREWALL_PROD_HOSTS          ERE of production hosts. Direct rsync/scp to
#                                them and "sed -i" over ssh are blocked.
#   FIREWALL_PROD_PATH           ERE of the protected path on those hosts
#                                (default /var/www).
#   BASH_FIREWALL_LOG            log file (default <project>/.claude/logs/hooks.log).
# Needs:  bash, jq, grep.
set -euo pipefail

LOG="${BASH_FIREWALL_LOG:-${CLAUDE_PROJECT_DIR:-$PWD}/.claude/logs/hooks.log}"
# The log is best effort: a full disk or an unwritable path must never change a verdict.
mkdir -p "$(dirname "$LOG")" 2>/dev/null || true

INPUT="$(cat)"
if ! CMD="$(jq -r '.tool_input.command // ""' 2>/dev/null < <(printf '%s' "$INPUT"))"; then
  echo "bash-firewall: cannot read the hook input (malformed JSON or jq missing); the command is NOT checked" >&2
  exit 1
fi

block() {
  local reason="$1"
  { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] bash-firewall BLOCK: $reason | cmd=$CMD" >> "$LOG"; } 2>/dev/null || true
  # exit 2 + stderr is the official block mechanism for PreToolUse
  echo "bash-firewall: $reason" >&2
  exit 2
}

# matches TEXT GREP_OPTIONS...: true when a line of TEXT matches. The text reaches grep
# through a redirection, never through a pipeline: under pipefail `echo … | grep -q`
# reports «no match» when grep exits at the first hit and echo dies of SIGPIPE (large input).
matches() {
  local text="$1"
  shift
  grep -q "$@" < <(printf '%s\n' "$text")
}

# Destructive rm patterns (matches -rf, -fr, --force -r, -r --force, etc.)
RM_RE='(^|[;|&[:space:]])(sudo[[:space:]]+)?(/usr/bin/|/bin/)?rm[[:space:]]+.*(-[a-z]*[rf][a-z]*[fr]|--recursive.*--force|--force.*--recursive)[[:space:]]+'
if matches "$CMD" -E "$RM_RE"'/($|[[:space:]*"])'; then
  block "rm -rf / pattern"
fi
if matches "$CMD" -E "$RM_RE"'~($|[[:space:]/])'; then
  block "rm -rf ~ pattern"
fi
if matches "$CMD" -E "$RM_RE"'/\*'; then
  block "rm -rf /* pattern"
fi

# Disk destruction
if matches "$CMD" -E '(^|[[:space:]])dd[[:space:]]+.*of=/dev/'; then
  block "dd to /dev/*"
fi
if matches "$CMD" -E '(^|[[:space:]])(mkfs[. ]|fdisk|parted)[[:space:]]'; then
  block "disk formatting/partitioning"
fi

# chmod open-world on root
if matches "$CMD" -E '(^|[[:space:]])chmod[[:space:]]+.*-R.*777[[:space:]]+/($|[[:space:]])'; then
  block "chmod -R 777 /"
fi

# Download + exec
if matches "$CMD" -E '(curl|wget)[[:space:]]+.*[|][[:space:]]*(bash|sh|zsh)([[:space:]]|$)'; then
  block "download | shell exec (supply-chain risk)"
fi

# sudo destructive
if matches "$CMD" -E '(^|[[:space:]])sudo[[:space:]]+(rm|dd|mkfs|fdisk|parted)'; then
  block "sudo + destructive"
fi

# Modification of SSH authorized_keys
if matches "$CMD" -E '>[[:space:]]*[^;|&<>[:space:]]*\.ssh/authorized_keys'; then
  block "modify .ssh/authorized_keys"
fi

# Tailscale exit-node disable (breaks VPN connectivity)
if matches "$CMD" -E 'tailscale[[:space:]]+set[[:space:]]+.*--exit-node=""'; then
  block "disable Tailscale exit-node (breaks VPN connectivity)"
fi

# Any force push, any branch. Only the "git push" part of the command is looked at.
# Line continuations are joined and "2>&1" is dropped first, so neither hides a flag.
CONTINUATION=$'\\\n'
JOINED="${CMD//"$CONTINUATION"/ }"
JOINED="${JOINED//2>&1/ }"
PUSH_SEGS="$(grep -oE 'git([[:space:]]+[^[:space:];&|]+)*[[:space:]]+push([^;&|]*)' < <(printf '%s\n' "$JOINED") || true)"
if [[ -n "$PUSH_SEGS" ]] \
   && matches "$PUSH_SEGS" -E '(--force(-with-lease|-if-includes)?([=[:space:]]|$)|[[:space:]]-[a-zA-Z]*f[a-zA-Z]*([[:space:]]|$)|[[:space:]]\+[^[:space:]]+)'; then
  block "git force push (any form) is forbidden"
fi

# Self-preservation: the agent must not stop its own channel
if [[ -n "${FIREWALL_PROTECTED_SERVICES:-}" ]]; then
  OWN="(${FIREWALL_PROTECTED_SERVICES})"
  if matches "$CMD" -E "systemctl([[:space:]]+--[a-z-]+)*[[:space:]]+(stop|restart|kill|disable|mask|reload|try-restart|reload-or-restart|isolate)[[:space:]].*$OWN"; then
    block "stopping/restarting the agent's own service is forbidden; ask the owner"
  fi
  if matches "$CMD" -E "(^|[;|&[:space:]])(pkill|killall)[[:space:]].*$OWN"; then
    block "killing the agent's own processes is forbidden; ask the owner"
  fi
  if matches "$CMD" -E 'tmux[[:space:]]+.*kill-(session|server)' && matches "$CMD" -E "($OWN|kill-server)"; then
    block "killing the agent's own tmux session is forbidden; ask the owner"
  fi
fi

# No manual production edits: deploy goes through the deploy script
if [[ -n "${FIREWALL_PROD_HOSTS:-}" ]]; then
  HOSTS="(${FIREWALL_PROD_HOSTS})"
  if matches "$CMD" -E "(rsync|scp)[[:space:]]+.*$HOSTS.*(${FIREWALL_PROD_PATH:-/var/www})"; then
    block "direct rsync/scp to a production path is forbidden; use your deploy script"
  fi
  if matches "$CMD" -E "ssh[[:space:]]+.*$HOSTS.*sed[[:space:]]+-i"; then
    block "sed -i on production is forbidden; edit the source, rebuild, deploy"
  fi
fi

# No objection: emit NO permission decision (exit 0, empty stdout).
# An explicit "allow" here would pre-approve every command; staying silent hands
# the command to the normal permission pipeline.
exit 0
