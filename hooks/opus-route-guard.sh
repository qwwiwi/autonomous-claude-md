#!/usr/bin/env bash
# opus-route-guard.sh – an expensive model for a background job needs a written reason.
#
# Event:  PreToolUse, matcher "mcp__agent-jobs__job_start".
# Input:  hook JSON on stdin (.tool_input.model, .tool_input.brief).
# Exit:   0 = allow, 2 = blocked (reason on stderr).
#         Fails open (exit 0) on malformed JSON or missing jq.
# Env:    ROUTE_GUARD_TOOL      tool to guard (default mcp__agent-jobs__job_start;
#                               change the matcher in settings.json too)
#         ROUTE_GUARD_MODEL_RE  expensive models (default "^(opus|claude-opus.*)$")
#         ROUTE_GUARD_REASONS   accepted reasons
#                               (default "escalation|money|auth|prod-db|trading|infra|large")
# Needs:  bash, jq.
#
# An expensive model is allowed only when the brief has a line
#   opus-reason: money|auth|prod-db|trading|infra|large|escalation <why>
set -euo pipefail

if ! command -v jq >/dev/null 2>&1; then
  echo "opus-route-guard: jq not found, skipping check (fail open)" >&2
  exit 0
fi

GUARD_TOOL="${ROUTE_GUARD_TOOL:-mcp__agent-jobs__job_start}"
MODEL_RE="${ROUTE_GUARD_MODEL_RE:-^(opus|claude-opus.*)$}"
REASONS="${ROUTE_GUARD_REASONS:-escalation|money|auth|prod-db|trading|infra|large}"

input="$(cat || true)"

# One jq call: prints "allow" or "block". Non-zero jq exit means malformed input.
if ! verdict="$(printf '%s' "$input" | jq -r --arg tool "$GUARD_TOOL" --arg model "$MODEL_RE" --arg reasons "$REASONS" '
  def s: if type == "string" then . else "" end;
  if (.tool_name | s) != $tool then "allow"
  else
    ((.tool_input.model | s | ascii_downcase | gsub("^\\s+|\\s+$"; ""))) as $m
    | ((.tool_input.brief | s)) as $b
    | if ($m | test($model)) then
        if ($b | test("(^|\\n)[ \\t]*opus-reason:[ \\t]*(" + $reasons + ")\\b"; "i"))
        then "allow" else "block" end
      else "allow" end
  end' 2>/dev/null)"; then
  echo "opus-route-guard: malformed JSON input, skipping check (fail open)" >&2
  exit 0
fi

if [ "$verdict" = "block" ]; then
  echo "Дорогая модель без причины. Для малых и средних задач бери model=sonnet; Opus – только со строкой в брифе «opus-reason: ${REASONS} <почему>»." >&2
  exit 2
fi
exit 0
