#!/usr/bin/env bash
# activity-logger.sh – logs every tool call to a local JSONL file. No network, no LLM.
#
# Event:  PostToolUse and PostToolUseFailure.
# Input:  hook JSON on stdin.
# Exit:   0 always.
# Output: <project>/.claude/logs/activity/YYYY-MM-DD.jsonl, mode 600.
#         Schema: {ts, session, event, tool, detail, error, cwd}.
#         Bash commands are logged as they are: keep the log out of git.
# Env:    ACTIVITY_LOG_DIR  other directory
# Needs:  bash, jq.

LOG_DIR="${ACTIVITY_LOG_DIR:-${CLAUDE_PROJECT_DIR:-$PWD}/.claude/logs/activity}"
umask 077
mkdir -p "$LOG_DIR" 2>/dev/null
LOG_FILE="$LOG_DIR/$(date -u +%Y-%m-%d).jsonl"

INPUT="$(cat)"

jq -c --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --arg cwd "$(pwd)" \
      '{
        ts: $ts,
        session: (.session_id // "unknown"),
        event: (.hook_event_name // "PostToolUse"),
        tool: (.tool_name // "unknown"),
        detail: (
          if .tool_name == "Bash" then {command: .tool_input.command, description: .tool_input.description}
          elif .tool_name == "Read" then {file_path: .tool_input.file_path, offset: .tool_input.offset, limit: .tool_input.limit}
          elif (.tool_name == "Edit" or .tool_name == "Write") then {file_path: .tool_input.file_path}
          elif .tool_name == "Grep" then {pattern: .tool_input.pattern, path: .tool_input.path, glob: .tool_input.glob}
          elif .tool_name == "Glob" then {pattern: .tool_input.pattern, path: .tool_input.path}
          elif .tool_name == "Agent" then {description: .tool_input.description, subagent_type: .tool_input.subagent_type, model: .tool_input.model}
          elif .tool_name == "Skill" then {skill: .tool_input.skill, args: .tool_input.args}
          else {raw: (.tool_input | keys)}
          end
        ),
        error: (.error // .tool_input.error // null),
        cwd: (.cwd // $cwd)
      }' <<< "$INPUT" >> "$LOG_FILE" 2>/dev/null || \
  printf '%s' "$INPUT" | jq -c --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg cwd "$(pwd)" \
    '{ts:$ts,session:(.session_id//"unknown"),event:(.hook_event_name//"PostToolUse"),tool:(.tool_name//"unknown"),detail:null,error:null,cwd:$cwd}' \
    >> "$LOG_FILE" 2>/dev/null || {
  echo "{\"ts\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\",\"session\":\"unknown\",\"event\":\"log_error\",\"tool\":\"unknown\"}" >> "$LOG_FILE"
}

chmod 600 "$LOG_FILE" 2>/dev/null
exit 0
