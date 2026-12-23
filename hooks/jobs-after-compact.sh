#!/usr/bin/env bash
# jobs-after-compact.sh – after a compaction, tells the agent about its background jobs.
# "Job done" lines that arrive during a compaction are lost, so the hook injects the
# jobs still running and the jobs finished in the last 24 h without an outcome.
#
# Event:  SessionStart, matcher "compact|resume".
# Input:  hook JSON on stdin (not used).
# Exit:   0 always; silent when there is no database or nothing to report.
# Env:    AJ_JOBS_DB  database path; else ~/.agent-jobs/<AJ_AGENT>/jobs.db,
#                     else every ~/.agent-jobs/*/jobs.db.
#         LIMIT_HOOK_STATE  state of limit-tier-hook.sh, removed so that its full
#                     rule text is sent again after the compaction.
# Needs:  bash, python3 with sqlite3; agent-jobs (github.com/qwwiwi/agent-jobs).
set -uo pipefail
cat >/dev/null 2>&1 || true

rm -f "${LIMIT_HOOK_STATE:-${CLAUDE_PROJECT_DIR:-$PWD}/.claude/state/limit-hook-state.json}" 2>/dev/null || true

python3 - <<'PY' 2>/dev/null || true
import json
import os
import sqlite3
from pathlib import Path

root = Path.home() / ".agent-jobs"
agent = os.environ.get("AJ_AGENT", "")
if os.environ.get("AJ_JOBS_DB"):
    databases = [Path(os.environ["AJ_JOBS_DB"])]
elif agent:
    databases = [root / agent / "jobs.db"]
else:
    databases = sorted(root.glob("*/jobs.db"))

QUERY = """
  SELECT CASE WHEN status IN ('running','queued') THEN '- '||status ELSE '- FINISHED, NO OUTCOME: '||status END
         ||' '||id||' '||title
  FROM jobs
  WHERE (:agent = '' OR agent = :agent) AND (status IN ('running','queued')
     OR (status NOT IN ('stopped') AND coalesce(outcome,'')='' AND finished_at > strftime('%Y-%m-%dT%H:%M:%SZ','now','-24 hours')))
  ORDER BY created_at DESC LIMIT 30
"""
rows = []
for db in databases:
    if not db.is_file():
        continue
    con = sqlite3.connect(f"{db.resolve().as_uri()}?mode=ro", uri=True, timeout=1)
    try:
        rows += [str(r[0]) for r in con.execute(QUERY, {"agent": agent})]
    except sqlite3.Error:
        pass
    finally:
        con.close()

if rows:
    message = (
        "agent-jobs state after compaction (job-done lines may have been lost):\n"
        + "\n".join(rows[:30])
        + "\nAct on every FINISHED line now: job_result, job_outcome, next pipeline step."
    )
    print(json.dumps({"hookSpecificOutput": {"hookEventName": "SessionStart", "additionalContext": message}}))
PY
exit 0
