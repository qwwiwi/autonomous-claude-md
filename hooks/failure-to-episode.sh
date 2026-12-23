#!/usr/bin/env bash
# failure-to-episode.sh – records every failed tool call, so that repeated mistakes become visible.
#
# Event:  PostToolUseFailure.
# Input:  hook JSON on stdin (.tool_name, .tool_input, .error, .is_interrupt, ...).
# Exit:   0 always (telemetry, never gets in the way).
# Output: one JSON line per failure in <project>/.claude/logs/tool-failures.jsonl,
#         secrets redacted. The same "signature" means the same mistake.
# Env:    FAILURE_CAPTURE_DISABLED=1
#         TOOL_FAILURES_FILE  other output file
# Needs:  bash, python3; redact-secrets.py in the same directory.
#
# See repeated mistakes:
#   jq -r .signature .claude/logs/tool-failures.jsonl | sort | uniq -c | sort -rn
set -uo pipefail

if [[ "${FAILURE_CAPTURE_DISABLED:-0}" == "1" ]]; then
    exit 0
fi

export HOOKS_DIR
HOOKS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export TOOL_FAILURES_FILE="${TOOL_FAILURES_FILE:-${CLAUDE_PROJECT_DIR:-$PWD}/.claude/logs/tool-failures.jsonl}"

PYTHONDONTWRITEBYTECODE=1 python3 -c '
import hashlib, importlib.util, json, os, re, sys
from datetime import datetime, timezone
from pathlib import Path

# Without the filter nothing is stored: an unredacted record is worse than none.
spec = importlib.util.spec_from_file_location("redact", os.path.join(os.environ["HOOKS_DIR"], "redact-secrets.py"))
redact = importlib.util.module_from_spec(spec)
spec.loader.exec_module(redact)


def clean(value):
    if isinstance(value, str):
        return redact._redact_text(value, final=True)[0][:4000]
    if isinstance(value, dict):
        return {k: clean(v) for k, v in value.items()}
    if isinstance(value, list):
        return [clean(v) for v in value]
    return value


data = json.load(sys.stdin)
tool = str(data.get("tool_name") or "unknown")
error = str(data.get("error") or "")
# Signature: the tool and the first telling line of the error without paths and numbers.
lines = [s.strip() for s in error.splitlines() if s.strip() and not s.startswith("Exit code")]
telling = next((s for s in lines if re.search(r"error|fatal|denied|not found|failed", s, re.I)), lines[0] if lines else error[:200])
normal = re.sub(r"\d+", "N", re.sub(r"(/[\w.@-]+)+/?", "PATH", telling.lower()))[:200]
record = {
    "ts": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "signature": hashlib.sha256((tool + "|" + normal).encode()).hexdigest()[:16],
    "tool_name": tool,
    "tool_input": clean(data.get("tool_input")),
    "error": clean(error),
    "cwd": data.get("cwd"),
    "session_id": data.get("session_id"),
    "is_interrupt": bool(data.get("is_interrupt")),
}
path = Path(os.environ["TOOL_FAILURES_FILE"])
path.parent.mkdir(parents=True, exist_ok=True)
with os.fdopen(os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600), "a", encoding="utf-8") as fh:
    fh.write(json.dumps(record, ensure_ascii=False) + "\n")
' >/dev/null 2>&1 || true

exit 0
