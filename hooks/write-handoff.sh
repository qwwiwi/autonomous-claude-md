#!/usr/bin/env bash
# write-handoff.sh – writes a short handoff for the next session when the agent stops.
# Deterministic: no LLM call, no network.
#
# Event:  Stop.
# Input:  hook JSON on stdin (.transcript_path, .last_assistant_message).
# Exit:   0 always.
# Source: <core>/hot/recent.md (entries "### topic" with "**Owner:**" and
#         "**Agent:**" lines, if your channel gateway writes one), otherwise the
#         session transcript.
# Writes: <core>/hot/handoff.md (max 4 KB, secrets redacted). Does nothing when
#         <core> does not exist.
# Env:    AGENT_CORE_DIR        default <project>/core
#         HANDOFF_OWNER_LABEL   default "Owner"
#         HANDOFF_AGENT_LABEL   default "Agent"
# Needs:  bash, python3; redact-secrets.py in the same directory.
set -euo pipefail

export HOOK_INPUT
HOOK_INPUT="$(cat 2>/dev/null || true)"
export AGENT_CORE_DIR="${AGENT_CORE_DIR:-${CLAUDE_PROJECT_DIR:-$PWD}/core}"
export HOOKS_DIR
HOOKS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

[[ -d "$AGENT_CORE_DIR" ]] || exit 0

PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY' >/dev/null || true
import importlib.util
import json
import os
import re
from datetime import datetime, timezone
from pathlib import Path

core = Path(os.environ["AGENT_CORE_DIR"])
hot_path = core / "hot/recent.md"
handoff_path = core / "hot/handoff.md"
owner_label = f"**{os.environ.get('HANDOFF_OWNER_LABEL') or 'Owner'}:**"
agent_label = f"**{os.environ.get('HANDOFF_AGENT_LABEL') or 'Agent'}:**"
MAX_SIZE = 4096

try:
    payload = json.loads(os.environ.get("HOOK_INPUT") or "{}")
except ValueError:
    payload = {}


def text_of(record: dict) -> str:
    content = (record.get("message") or {}).get("content")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(c.get("text", "") for c in content if isinstance(c, dict) and c.get("type") == "text")
    return ""


def from_transcript(path: str) -> str:
    """Build hot-context entries from the session transcript."""
    entries: list = []
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                try:
                    record = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(record, dict) or record.get("isMeta"):
                    continue
                text = " ".join(text_of(record).split())
                if not text:
                    continue
                if record.get("type") == "user":
                    entries.append({"topic": text[:80], "owner": text, "agent": "", "files": []})
                elif record.get("type") == "assistant" and entries:
                    entries[-1]["agent"] = text
                    entries[-1]["files"] += re.findall(r"(?:~/|/Users/|/root/|/home/|/var/|/opt/)[\w./_-]+", text)
    except OSError:
        return ""
    last = str(payload.get("last_assistant_message") or "")
    if last and entries:
        entries[-1]["agent"] = " ".join(last.split())
    return "\n".join(
        f"### {e['topic']}\n{owner_label} {e['owner'][:200]}\n{agent_label} {e['agent'][:300]}\n{' '.join(e['files'][:10])}"
        for e in entries[-5:]
    )


try:
    hot = hot_path.read_text(encoding="utf-8", errors="replace")
except OSError:
    hot = ""
if not hot.strip():
    hot = from_transcript(str(payload.get("transcript_path") or ""))
if not hot.strip():
    raise SystemExit(0)

entries: list = []
current: list = []
for line in hot.strip().split("\n"):
    if line.startswith("### ") and current:
        entries.append(current)
        current = [line]
    else:
        current.append(line)
if current:
    entries.append(current)
last_entries = entries[-5:]

topics = [line[4:].strip() for e in last_entries for line in e if line.startswith("### ")]
all_text = "\n".join("\n".join(e) for e in last_entries)
files = list(dict.fromkeys(re.findall(r"(?:~/|/Users/|/root/|/home/|/var/|/opt/)[\w./_-]+", all_text)))[:10]


def labelled(label: str) -> list:
    found = [line[len(label):].strip()[:200] for e in last_entries for line in e if line.startswith(label)]
    return [m for m in found if m]


owner_msgs = labelled(owner_label)
agent_msgs = labelled(agent_label)

now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M")
parts = ["---", f"session: {now}", "status: stopped", "---", "", "## Последние темы"]
parts += [f"- {t}" for t in topics[-5:]]
if owner_msgs:
    parts += ["", "## Последнее от владельца"] + [f"- {m}" for m in owner_msgs[-3:]]
if files:
    parts += ["", "## Файлы в контексте"] + [f"- `{f}`" for f in files[:8]]
if agent_msgs:
    parts += ["", "## Последний ответ", agent_msgs[-1][:300]]
content = "\n".join(parts)

# Redact before storing; without the filter nothing is written.
spec = importlib.util.spec_from_file_location("redact", os.path.join(os.environ["HOOKS_DIR"], "redact-secrets.py"))
redact = importlib.util.module_from_spec(spec)
spec.loader.exec_module(redact)
content = redact._redact_text(content, final=True)[0]

# UTF-8 aware truncation
if len(content.encode("utf-8")) > MAX_SIZE:
    while len(content.encode("utf-8")) > MAX_SIZE:
        content = content[: len(content) - 100]
    last_newline = content.rfind("\n")
    if last_newline > 0:
        content = content[:last_newline]

handoff_path.parent.mkdir(parents=True, exist_ok=True)
ignore = handoff_path.parent / ".gitignore"
if not ignore.exists():
    ignore.write_text("*\n", encoding="utf-8")  # conversation extracts do not belong in git
handoff_path.write_text(content, encoding="utf-8")
PY
exit 0
