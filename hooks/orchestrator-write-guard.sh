#!/usr/bin/env bash
# orchestrator-write-guard.sh – keeps the orchestrator from writing code in job worktrees.
#
# Event:  PreToolUse, matcher "Bash".
# Input:  hook JSON on stdin (.tool_input.command, .cwd).
# Exit:   0 always; a refusal is JSON permissionDecision "deny".
#         Fails OPEN: any error -> no output, exit 0.
# Env:    ORCH_WORKTREE_RE     regex of a job worktree path
#                              (default: ~/.agent-jobs/<agent>/jobs/<id>/work)
#         ORCH_DEPLOY_DIR      deploy target for rsync (default /var/www)
#         ORCH_GUARD_DISABLED=1
# Needs:  bash, jq, awk.
#
# Denies:
#   - "git push ... --no-verify" (bypasses the pre-push checks), anywhere;
#   - "git commit", "sed -i", "rsync ... /var/www" when the command or the shell
#     cwd is inside a job worktree, unless the command carries the
#     "# oneline-fix" marker (edit of up to 5 lines).
# Install it for the orchestrator only: a job that loads these project hooks
# would be refused its own commit.
set -euo pipefail
trap 'exit 0' ERR

[[ "${ORCH_GUARD_DISABLED:-0}" == "1" ]] && exit 0

INPUT="$(cat)"
CMD="$(printf '%s' "$INPUT" | jq -r 'if type == "object" and (.tool_input | type) == "object" then (.tool_input.command // "") else "" end' 2>/dev/null || true)"
[ -n "$CMD" ] || exit 0

deny() {
  jq -cn --arg r "$1" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
  exit 0
}

# Split the command into simple segments on ; && || | and newlines.
SEGMENTS="$(printf '%s\n' "$CMD" | awk '{ gsub(/&&|\|\||;|\|/, "\n"); print }')"

RE_PUSH='(^|[[:space:]])git([[:space:]].*)?[[:space:]]push([[:space:]]|$)'
RE_COMMIT='(^|[[:space:]])git([[:space:]].*)?[[:space:]]commit([[:space:]]|$)'
RE_SED='(^|[[:space:]])sed[[:space:]](.*[[:space:]])?(-[a-zA-Z]*i|--in-place)'
RE_RSYNC='(^|[[:space:]])rsync[[:space:]]'
RE_JOB_WORK="${ORCH_WORKTREE_RE:-\.agent-jobs/[^/[:space:]]+/jobs/[^/[:space:]]+/work}"
DEPLOY_DIR="${ORCH_DEPLOY_DIR:-/var/www}"

while IFS= read -r seg; do
  if [[ "$seg" =~ $RE_PUSH ]] && [[ "$seg" == *--no-verify* ]]; then
    deny "git push --no-verify запрещён: pre-push запускает проверки. Почини их и пушь без --no-verify."
  fi
done <<< "$SEGMENTS"

# The shell cwd persists between Bash calls, so a job worktree as cwd counts too.
CWD="$(printf '%s' "$INPUT" | jq -r 'if type == "object" then (.cwd // "") else "" end' 2>/dev/null || true)"
[[ "$CMD" =~ $RE_JOB_WORK ]] || [[ "$CWD" =~ $RE_JOB_WORK ]] || exit 0
[[ "$CMD" == *"# oneline-fix"* ]] && exit 0

while IFS= read -r seg; do
  what=""
  if [[ "$seg" =~ $RE_COMMIT ]]; then
    what="git commit"
  elif [[ "$seg" =~ $RE_SED ]]; then
    what="sed -i"
  elif [[ "$seg" =~ $RE_RSYNC ]] && [[ "$seg" == *"$DEPLOY_DIR"* ]]; then
    what="rsync в $DEPLOY_DIR"
  fi
  if [ -n "$what" ]; then
    deny "$what в worktree джобы запрещён: оркестратор не пишет код и деплоит только из закоммиченной и запушенной ветки. Правка – job_resume или новая джоба; правка до 5 строк – добавь маркер «# oneline-fix»."
  fi
done <<< "$SEGMENTS"
exit 0
