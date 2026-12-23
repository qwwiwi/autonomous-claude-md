#!/usr/bin/env bash
# prefer-jobs-reminder.sh – reminds the orchestrator that long work goes to background jobs.
#
# Event:  PreToolUse, matcher "Agent|Task".
# Input:  hook JSON on stdin (not used).
# Exit:   0 always (never blocks; only adds context to the model's view of the call).
# Env:    JOBS_REMINDER_TEXT  your own reminder text.
# Needs:  bash, jq.
set -euo pipefail
cat >/dev/null || true

TEXT="${JOBS_REMINDER_TEXT:-Jobs first: you are the orchestrator. Coding, fix loops, reviews, research and anything longer than a few minutes go to a background job (agent-jobs: mcp__agent-jobs__job_start), not a subagent. Use this subagent only if its result is needed inside this turn and the work takes minutes. If that is not the case, cancel this call and queue a job instead.}"
jq -cn --arg c "$TEXT" '{hookSpecificOutput:{hookEventName:"PreToolUse",additionalContext:$c}}'
