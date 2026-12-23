#!/usr/bin/env bash
# session-bootstrap.sh – loads memory, learnings and the last handoff at session start.
#
# Event:  SessionStart (startup, resume, clear, compact).
# Input:  hook JSON on stdin (.source).
# Exit:   0 always; adds additionalContext when there is something to load.
# Reads:  <core>/MEMORY.md, the last 100 lines of <core>/LEARNINGS.md,
#         the last 10 entries of <core>/hot/recent.md, or else <core>/hot/handoff.md
#         (written by write-handoff.sh).
# Env:    AGENT_CORE_DIR  default <project>/core
# Needs:  bash, python3.
set -euo pipefail

export HOOK_INPUT
HOOK_INPUT="$(cat || echo '{}')"
export AGENT_CORE_DIR="${AGENT_CORE_DIR:-${CLAUDE_PROJECT_DIR:-$PWD}/core}"

python3 - <<'PY' || true
import json
import os
import re
from pathlib import Path

CORE = Path(os.environ["AGENT_CORE_DIR"])


def read(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8", errors="replace").strip()
    except OSError:
        return ""


def hot_entries(text: str) -> str:
    """Last 10 '### ' entries of the hot context."""
    entries = [e.strip() for e in re.split(r"(?m)(?=^### )", text) if e.strip().startswith("### ")]
    return "\n\n".join(entries[-10:])


# Claude Code keeps at most 10 000 characters of a hook's context: each part has its share.
parts = []
memory = read(CORE / "MEMORY.md")
if memory:
    parts.append("## MEMORY\n\n" + memory[:4000])
learnings = "\n".join(read(CORE / "LEARNINGS.md").splitlines()[-100:])
if learnings:
    parts.append("## RECENT LEARNINGS\n\n" + learnings[-3000:])
hot = hot_entries(read(CORE / "hot/recent.md"))
if hot:
    parts.append("## HOT CONTEXT\n\n" + hot[-2500:])
else:
    handoff = read(CORE / "hot/handoff.md")
    if handoff:
        parts.append("## LAST SESSION HANDOFF\n\n" + handoff[:2500])

if parts:
    print(json.dumps({"hookSpecificOutput": {
        "hookEventName": "SessionStart",
        "additionalContext": "\n\n".join(parts),
    }}, ensure_ascii=False))
PY
exit 0
