#!/usr/bin/env python3
"""subagent-gate.py – subagents are a rare exception: daily limit and a reason marker.

Event:  PreToolUse, matcher "Agent|Task".
Input:  hook JSON on stdin (.tool_input: model, run_in_background, prompt, ...).
Exit:   0 always; a refusal is JSON permissionDecision "deny". Fails open.
Needs:  python3 (3.9+). Env: see below.

The default worker is a background job (agent-jobs). A subagent is allowed only
when the answer is needed inside the current turn: every background subagent
completion wakes the long-running main session with its whole context.

Order of rules (first match wins):
  1. background subagent                                   -> deny (always)
  2. no `[subagent-ok: <reason>]` marker in the prompt     -> deny (job hint)
  3. model opus/fable (explicit or inherited), unless
     subagent_type is in SUBAGENT_GATE_HEAVY_OK            -> deny (sonnet only)
  4. daily budget exhausted (SUBAGENT_GATE_DAILY_LIMIT)    -> deny, unless the
     prompt carries `[subagent-ok!: <reason>]`             -> allow ("over-budget")
  5. otherwise                                             -> allow

The `!` marker also satisfies rule 2 but never bypasses rules 1 and 3.

Defaults for fields Claude Code may omit:
  * `model` missing -> inherits the main session model, SUBAGENT_GATE_INHERIT_MODEL
    (default "fable").
  * `run_in_background` missing -> the OLD gate treated it as background
    ("a missing `run_in_background` means background"). In current Claude Code a
    missing value may mean foreground for ordinary agent types; this cannot be
    verified offline, so it is configurable: SUBAGENT_GATE_DEFAULT_BACKGROUND
    (default "0" = missing means foreground; "1" restores the old behaviour).

Environment:
  SUBAGENT_GATE_LOG            JSONL decision log
                               (default <project>/.claude/logs/subagent-gate.jsonl)
  SUBAGENT_GATE_STATE          daily counter JSON
                               (default <project>/.claude/state/subagent-gate-count.json)
  SUBAGENT_GATE_JOB_HINT       your own hint instead of the agent-jobs one
  SUBAGENT_GATE_DAILY_LIMIT    allowed subagents per local calendar day (default 10)
  SUBAGENT_GATE_INHERIT_MODEL  model assumed when `model` is missing (default "fable")
  SUBAGENT_GATE_HEAVY_OK       comma-separated subagent_type values allowed on
                               opus/fable (default "code-reviewer")
  SUBAGENT_GATE_DEFAULT_BACKGROUND  see above (default "0")

Every decision is appended as JSONL to the log. Fails OPEN: any internal error
-> no output, exit 0 (allow).
"""

from __future__ import annotations

import json
import os
import re
import sys
from contextlib import contextmanager
from dataclasses import asdict, dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Iterator, Optional, Tuple

try:  # POSIX only; the lock is best effort
    import fcntl
except ImportError:  # pragma: no cover
    fcntl = None  # type: ignore[assignment]

DEFAULT_LIMIT = 10
TRUE_VALUES = ("1", "true", "yes", "on")

PROJECT_DIR = Path(os.environ.get("CLAUDE_PROJECT_DIR") or os.getcwd())
LOG_PATH = Path(
    os.environ.get("SUBAGENT_GATE_LOG") or PROJECT_DIR / ".claude/logs/subagent-gate.jsonl"
)
STATE_PATH = Path(
    os.environ.get("SUBAGENT_GATE_STATE") or PROJECT_DIR / ".claude/state/subagent-gate-count.json"
)
INHERIT_MODEL = os.environ.get("SUBAGENT_GATE_INHERIT_MODEL", "fable")
HEAVY_OK = frozenset(
    t.strip().lower()
    for t in os.environ.get("SUBAGENT_GATE_HEAVY_OK", "code-reviewer").split(",")
    if t.strip()
)
DEFAULT_BACKGROUND = os.environ.get("SUBAGENT_GATE_DEFAULT_BACKGROUND", "0").strip().lower() in TRUE_VALUES

# Group 1 is "!" for the emergency marker `[subagent-ok!: <reason>]`.
MARKER_RE = re.compile(r"\[subagent-ok(!?):\s*[^\]\s][^\]]*\]")
HEAVY_MODEL_RE = re.compile(r"opus|fable", re.IGNORECASE)


def _daily_limit() -> int:
    """Read the daily limit from the environment.

    Returns:
        The configured limit, or DEFAULT_LIMIT when unset or not a non-negative integer.
    """
    raw = os.environ.get("SUBAGENT_GATE_DAILY_LIMIT", "").strip()
    try:
        value = int(raw)
    except ValueError:
        return DEFAULT_LIMIT
    return value if value >= 0 else DEFAULT_LIMIT


@dataclass
class Decision:
    """One gate decision, also the JSONL log record."""

    ts: str
    decision: str
    rule: str
    model: str
    background: bool
    subagent_type: str
    description: str
    matched: str = ""
    session_id: str = ""
    count_today: int = 0
    limit: int = DEFAULT_LIMIT


def _job_hint(kind: str = "general") -> str:
    """Build the Russian hint that points to agent-jobs.

    Args:
        kind: Job kind to suggest in the example call.

    Returns:
        The hint text appended to deny reasons.
    """
    custom = os.environ.get("SUBAGENT_GATE_JOB_HINT", "").strip()
    job = custom or (
        f"Это джоба, а не сабагент: mcp__agent-jobs__job_start(kind={kind}, model=…, repo=…). "
        "Сабагент – редкое исключение для ответа в этом же ходе; "
        "исследование, просмотр картинок, оценка, ревью, приёмка серии – одной джобой на всю пачку."
    )
    return job + " Если сабагент действительно нужен в этом ходе – добавь в prompt маркер [subagent-ok: <причина>]."


def _is_true(value: Any) -> bool:
    """Interpret a tool_input flag that may arrive as bool or string."""
    return value is True or str(value).lower() == "true"


def decide(payload: dict[str, Any], count_today: int, limit: int) -> Tuple[Decision, str]:
    """Apply the gate rules.

    Args:
        payload: Claude Code PreToolUse hook JSON.
        count_today: Subagents already allowed today (local calendar day).
        limit: Daily limit.

    Returns:
        The decision record and the deny reason ("" when allowed). For an allow
        the record's `count_today` is the count BEFORE this call; the caller
        increments it.
    """
    tool_input = payload.get("tool_input")
    if not isinstance(tool_input, dict):
        tool_input = {}
    model = str(tool_input.get("model") or INHERIT_MODEL)
    bg_raw = tool_input.get("run_in_background")
    background = DEFAULT_BACKGROUND if bg_raw is None else _is_true(bg_raw)
    description = str(tool_input.get("description") or "")
    prompt = str(tool_input.get("prompt") or "")
    subagent_type = str(tool_input.get("subagent_type") or "")

    def make(decision: str, rule: str, matched: str = "") -> Decision:
        return Decision(
            ts=datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            decision=decision,
            rule=rule,
            model=model,
            background=background,
            subagent_type=subagent_type,
            description=description[:200],
            matched=matched,
            session_id=str(payload.get("session_id") or ""),
            count_today=count_today,
            limit=limit,
        )

    # Rule 1: background subagents are always denied, marker or not.
    if background:
        return make("deny", "background"), (
            "Фоновые сабагенты запрещены: каждый при завершении будит главную сессию "
            "с огромным контекстом. Либо джоба (agent-jobs), либо foreground-сабагент "
            "(run_in_background=false). " + _job_hint()
        )

    # Rule 2: a marker is required (either `[subagent-ok: …]` or `[subagent-ok!: …]`).
    marker = MARKER_RE.search(prompt)
    if marker is None:
        return make("deny", "no-marker"), _job_hint()
    emergency = marker.group(1) == "!"

    # Rule 3: only sonnet, except allow-listed subagent types.
    if HEAVY_MODEL_RE.search(model) and subagent_type.lower() not in HEAVY_OK:
        return make("deny", "heavy-model", model), (
            f"Сабагент на {model} запрещён: для сабагентов разрешён только sonnet "
            "(model=\"sonnet\"). Исключение – subagent_type из SUBAGENT_GATE_HEAVY_OK "
            f"({', '.join(sorted(HEAVY_OK)) or 'пусто'}). Тяжёлая работа – джоба."
        )

    # Rule 4: daily budget.
    if count_today >= limit:
        if emergency:
            return make("allow", "over-budget", "subagent-ok!"), ""
        return make("deny", "daily-limit"), (
            f"Дневной лимит сабагентов исчерпан: {count_today} из {limit} за сегодня. "
            "Либо джоба, либо маркер [subagent-ok!: <причина>] (с восклицательным знаком) "
            "для реальной аварии. " + _job_hint()
        )

    # Rule 5.
    return make("allow", "ok"), ""


def _today() -> str:
    """Return the local calendar day as YYYY-MM-DD."""
    return datetime.now().strftime("%Y-%m-%d")


def load_count(path: Path) -> Tuple[int, bool]:
    """Read today's count from the state file.

    Args:
        path: State JSON path (`{"date": "YYYY-MM-DD", "count": N}`).

    Returns:
        (count for today, corrupt flag). A missing file or another day's date
        gives (0, False); an unreadable or malformed file gives (0, True), so
        the next write repairs it.
    """
    try:
        raw = path.read_text(encoding="utf-8")
    except FileNotFoundError:
        return 0, False
    except OSError:
        return 0, True
    try:
        data = json.loads(raw)
        date = data["date"]
        count = data["count"]
        if not isinstance(date, str) or isinstance(count, bool) or not isinstance(count, int) or count < 0:
            return 0, True
    except (ValueError, KeyError, TypeError):
        return 0, True
    return (count if date == _today() else 0), False


def save_count(path: Path, count: int) -> None:
    """Atomically write today's count (tmp file + replace).

    Args:
        path: State JSON path.
        count: Count to store for the current local day.
    """
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f"{path.name}.{os.getpid()}.tmp")
    try:
        tmp.write_text(json.dumps({"date": _today(), "count": count}), encoding="utf-8")
        os.replace(tmp, path)
    finally:
        if tmp.exists():
            tmp.unlink()


@contextmanager
def _state_lock(path: Path) -> Iterator[None]:
    """Serialize read-modify-write of the state (parallel Agent calls). Best effort."""
    handle = None
    try:
        if fcntl is not None:
            path.parent.mkdir(parents=True, exist_ok=True)
            handle = open(path.with_name(path.name + ".lock"), "a")
            fcntl.flock(handle, fcntl.LOCK_EX)
    except Exception:  # noqa: BLE001 - no lock is better than no gate
        handle = None
    try:
        yield
    finally:
        if handle is not None:
            handle.close()  # closing releases the flock


def log(record: Decision) -> None:
    """Append the decision to the JSONL log; errors are swallowed.

    Args:
        record: The decision to write.
    """
    try:
        LOG_PATH.parent.mkdir(parents=True, exist_ok=True)
        with LOG_PATH.open("a", encoding="utf-8") as fh:
            fh.write(json.dumps(asdict(record), ensure_ascii=False) + "\n")
    except Exception:  # noqa: BLE001 - logging must never block the gate
        pass


def _read_payload() -> Optional[dict[str, Any]]:
    """Parse stdin; return None unless it is a hook payload with a dict tool_input."""
    payload = json.loads(sys.stdin.read())
    if not isinstance(payload, dict) or not isinstance(payload.get("tool_input"), dict):
        return None
    return payload


def main() -> None:
    """Run the gate: read the payload, decide, count, log, print a deny if needed."""
    try:
        payload = _read_payload()
        if payload is None:
            return
        limit = _daily_limit()
        with _state_lock(STATE_PATH):
            count, corrupt = load_count(STATE_PATH)
            record, reason = decide(payload, count, limit)
            if corrupt:
                record.matched = (record.matched + " state-reset").strip()
            if record.decision == "allow":
                record.count_today = count + 1
                try:
                    save_count(STATE_PATH, count + 1)
                except Exception:  # noqa: BLE001 - fail open on state errors
                    record.matched = (record.matched + " state-write-failed").strip()
    except Exception:  # noqa: BLE001 - fail open
        return
    log(record)
    if record.decision == "deny":
        print(
            json.dumps(
                {
                    "hookSpecificOutput": {
                        "hookEventName": "PreToolUse",
                        "permissionDecision": "deny",
                        "permissionDecisionReason": reason,
                    }
                },
                ensure_ascii=False,
            )
        )


if __name__ == "__main__":
    try:
        main()
    except Exception:  # noqa: BLE001 - fail open
        pass
    sys.exit(0)
