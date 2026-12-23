#!/usr/bin/env bash
# review-reminder.sh – counts edits since the last code review and reminds the agent.
# Its state file is what pre-commit-review.sh and pre-push-review.sh check.
#
# Event:  PostToolUse, matcher "Edit|Write|MultiEdit|NotebookEdit|Bash|Agent|Task";
#         SubagentStop (a background review counts when it has finished).
# Input:  hook JSON on stdin (.tool_name, .tool_input, .tool_response; .agent_id,
#         .agent_type on SubagentStop).
# Exit:   0 always. Past the threshold it adds a reminder (additionalContext).
# Env:    REVIEW_STATE_FILE          default <project>/.claude/state/review-state.json
#         REVIEW_AGENT_PATTERN       regex found in an Agent call that counts as
#                                    the review (default "code-reviewer|code_reviewer")
#         REVIEW_SECOND_PATTERN      optional second reviewer: regex of a Bash
#                                    command, e.g. "codex review". When set, BOTH
#                                    reviews are needed (double review).
#         REVIEW_REMINDER_THRESHOLD  default 5
#         REVIEW_IGNORE_RE           edited files that need no review (default:
#                                    core/LEARNINGS.md, core/MEMORY.md, core/hot/).
#                                    Temp files outside the project never count.
#         REVIEW_COUNT_BASH=1        also count Bash calls as edits (stricter:
#                                    any command after a review re-arms the gate)
# Needs:  bash, python3.
set -euo pipefail

export REVIEW_STATE_FILE="${REVIEW_STATE_FILE:-${CLAUDE_PROJECT_DIR:-$PWD}/.claude/state/review-state.json}"

# The payload goes to python on stdin: no shell interpolation of user data.
python3 -c '
import json, os, re, sys, time
from pathlib import Path

STATE = Path(os.environ["REVIEW_STATE_FILE"])
AGENT_RE = os.environ.get("REVIEW_AGENT_PATTERN") or "code-reviewer|code_reviewer"
SECOND_RE = os.environ.get("REVIEW_SECOND_PATTERN") or ""
THRESHOLD = int(os.environ.get("REVIEW_REMINDER_THRESHOLD") or 5)
TRACKED = {"Edit", "Write", "MultiEdit", "NotebookEdit"}
if os.environ.get("REVIEW_COUNT_BASH") == "1":
    TRACKED.add("Bash")

state = {"edits_since_review": 0, "last_review_ts": 0, "primary_reviewed": False, "second_reviewed": False}
try:
    state.update(json.loads(STATE.read_text(encoding="utf-8")))
except (OSError, ValueError, TypeError):
    pass

raw = sys.stdin.read().strip()
inp = json.loads(raw) if raw else {}
tool = inp.get("tool_name", "")
tool_input = inp.get("tool_input") or {}
command = tool_input.get("command", "") if isinstance(tool_input, dict) else ""
second_run = bool(tool == "Bash" and SECOND_RE and re.search(SECOND_RE, command))

def primary_done():
    state["primary_reviewed"] = True
    state["last_review_ts"] = int(time.time())


IGNORE_RE = os.environ.get("REVIEW_IGNORE_RE") or r"(^|/)core/(LEARNINGS\.md|MEMORY\.md|hot/)"


def needs_review(path):
    if not path:
        return True
    if re.search(IGNORE_RE, path):
        return False
    project = os.environ.get("CLAUDE_PROJECT_DIR") or os.getcwd()
    real = os.path.realpath(path if os.path.isabs(path) else os.path.join(project, path))
    if real.startswith(os.path.realpath(project) + os.sep):
        return True
    temp = [os.environ.get("TMPDIR"), "/tmp", "/var/tmp", "/var/folders", inp.get("scratchpad_dir")]
    return not any(real.startswith(os.path.realpath(t) + os.sep) for t in temp if t)


pending = state.setdefault("pending_reviews", [])
if inp.get("hook_event_name") == "SubagentStop":
    if inp.get("agent_id") in pending or re.search(AGENT_RE, str(inp.get("agent_type") or ""), re.IGNORECASE):
        primary_done()
        state["pending_reviews"] = [a for a in pending if a != inp.get("agent_id")]
elif tool in ("Agent", "Task") and re.search(AGENT_RE, json.dumps(tool_input), re.IGNORECASE):
    response = inp.get("tool_response")
    if isinstance(response, dict) and response.get("status") == "async_launched":
        state["pending_reviews"] = (pending + [response.get("agentId")])[-20:]
    else:
        primary_done()
if second_run:
    state["second_reviewed"] = True
    state["last_review_ts"] = int(time.time())

# Reset the counter only when every required review is done.
if state["primary_reviewed"] and (state["second_reviewed"] or not SECOND_RE):
    state.update(edits_since_review=0, primary_reviewed=False, second_reviewed=False)

counted = tool in TRACKED and not second_run
if counted and tool != "Bash" and isinstance(tool_input, dict):
    counted = needs_review(str(tool_input.get("file_path") or tool_input.get("notebook_path") or ""))
if counted:
    state["edits_since_review"] += 1

STATE.parent.mkdir(parents=True, exist_ok=True)
STATE.write_text(json.dumps(state), encoding="utf-8")

edits = state["edits_since_review"]
if counted and edits >= THRESHOLD:
    missing = []
    if not state["primary_reviewed"]:
        missing.append("субагент code-reviewer")
    if SECOND_RE and not state["second_reviewed"]:
        missing.append("второе ревью (" + SECOND_RE + ")")
    text = ("ВНИМАНИЕ: правок без ревью – " + str(edits) + ". Не пройдено: " + " и ".join(missing)
            + ". Запусти ревью до отчёта владельцу и до коммита.")
    print(json.dumps({"hookSpecificOutput": {"hookEventName": "PostToolUse", "additionalContext": text}},
                     ensure_ascii=False))
'

exit 0
