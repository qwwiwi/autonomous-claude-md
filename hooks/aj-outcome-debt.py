#!/usr/bin/env python3
"""aj-outcome-debt.py – reminds about finished agent-jobs that have no recorded outcome.

Event:  UserPromptSubmit.
Input:  hook JSON on stdin (not used).
Exit:   0 always; never blocks, fails silent, hard deadline 250 ms.
Needs:  python3 (3.9+) with sqlite3; agent-jobs (github.com/qwwiwi/agent-jobs).
        Without a jobs database the hook does nothing.

Source of truth: status and outcome live in the daemon SQLite database. The hook
opens it strictly read-only and discovers the schema at runtime:
table    AJ_JOBS_TABLE    or the first of jobs/job
  id       AJ_COL_ID        or id/job_id
  status   AJ_COL_STATUS    or status/state
  finished AJ_COL_FINISHED  or finished_at/ended_at/completed_at/done_at/updated_at
  outcome  AJ_COL_OUTCOME   or a jobs column named outcome*, else any table with
                            "outcome" in its name keyed by job_id
DB path: AJ_JOBS_DB, else ~/.agent-jobs/<AJ_AGENT>/jobs.db, else every
~/.agent-jobs/*/jobs.db.
Finished statuses: AJ_FINISHED_STATUSES (comma list).

Lists jobs finished 30 min .. 24 h ago without outcome as additionalContext.
Never blocks, fails silent, hard deadline 250 ms.
"""

from __future__ import annotations

import json
import os
import signal
import sqlite3
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from types import FrameType

FINISHED = {
    s.strip().lower()
    for s in os.environ.get(
        "AJ_FINISHED_STATUSES", "done,succeeded,success,completed,complete,finished,failed"
    ).split(",")
    if s.strip()
}
MIN_AGE_S = 30 * 60
MAX_AGE_S = 24 * 3600
MAX_LISTED = 15
DEADLINE_S = 0.25


class Deadline(Exception):
    """Raised by the alarm when the hook runs too long."""


def _on_alarm(_sig: int, _frame: FrameType | None) -> None:
    raise Deadline


def _pick(cols: list[str], env: str, candidates: tuple[str, ...]) -> str | None:
    forced = os.environ.get(env)
    if forced:
        return forced if forced in cols else None
    for name in candidates:
        if name in cols:
            return name
    return None


def _columns(con: sqlite3.Connection, table: str) -> list[str]:
    return [str(r[1]) for r in con.execute(f'PRAGMA table_info("{table}")')]


def _to_epoch(value: object) -> float | None:
    """Parse epoch seconds/milliseconds or an ISO-8601 string."""
    if value is None or value == "":
        return None
    if isinstance(value, (int, float)):
        num = float(value)
        return num / 1000 if num > 1e12 else num
    text = str(value).strip()
    try:
        num = float(text)
        return num / 1000 if num > 1e12 else num
    except ValueError:
        pass
    try:
        dt = datetime.fromisoformat(text.replace("Z", "+00:00").replace(" ", "T", 1))
    except ValueError:
        return None
    if dt.tzinfo is None:
        # Naive timestamps are treated as UTC (daemon convention unverified).
        dt = dt.replace(tzinfo=timezone.utc)
    return dt.timestamp()


def find_debt(db: Path, now: float) -> list[str]:
    """Return ids of finished jobs without outcome inside the reminder window."""
    if not db.is_file():
        return []
    con = sqlite3.connect(f"{db.resolve().as_uri()}?mode=ro", uri=True, timeout=0.05)
    try:
        tables = [str(r[0]) for r in con.execute("SELECT name FROM sqlite_master WHERE type='table'")]
        table = os.environ.get("AJ_JOBS_TABLE") or next((t for t in ("jobs", "job") if t in tables), None)
        if not table or table not in tables:
            return []
        cols = _columns(con, table)
        c_id = _pick(cols, "AJ_COL_ID", ("id", "job_id"))
        c_status = _pick(cols, "AJ_COL_STATUS", ("status", "state"))
        c_fin = _pick(
            cols, "AJ_COL_FINISHED", ("finished_at", "ended_at", "completed_at", "done_at", "updated_at")
        )
        if not (c_id and c_status and c_fin):
            return []

        c_out = os.environ.get("AJ_COL_OUTCOME") or ("outcome" if "outcome" in cols else None)
        if not c_out:
            c_out = next((c for c in cols if c.lower().startswith("outcome")), None)
        if c_out and c_out not in cols:
            return []
        if c_out:
            no_outcome = f'(j."{c_out}" IS NULL OR TRIM(CAST(j."{c_out}" AS TEXT)) = \'\')'
        else:
            out_table = next(
                (t for t in tables if "outcome" in t.lower() and "job_id" in _columns(con, t)), None
            )
            if not out_table:
                return []
            no_outcome = f'NOT EXISTS (SELECT 1 FROM "{out_table}" o WHERE o.job_id = j."{c_id}")'

        marks = ",".join("?" for _ in FINISHED)
        sql = (
            f'SELECT j."{c_id}", j."{c_fin}" FROM "{table}" j '
            f'WHERE LOWER(j."{c_status}") IN ({marks}) AND {no_outcome}'
        )
        debt: list[tuple[float, str]] = []
        for job_id, finished in con.execute(sql, sorted(FINISHED)):
            ts = _to_epoch(finished)
            if ts is None:
                continue
            age = now - ts
            if MIN_AGE_S <= age <= MAX_AGE_S:
                debt.append((ts, str(job_id)))
        return [job_id for _, job_id in sorted(debt)]
    finally:
        con.close()


def db_paths() -> list[Path]:
    """Return the job databases to check."""
    if os.environ.get("AJ_JOBS_DB"):
        return [Path(os.environ["AJ_JOBS_DB"])]
    root = Path.home() / ".agent-jobs"
    agent = os.environ.get("AJ_AGENT")
    if agent:
        return [root / agent / "jobs.db"]
    return sorted(root.glob("*/jobs.db"))


def main() -> None:
    sys.stdin.read()  # payload unused; drain stdin
    now = time.time()
    ids = [job_id for db in db_paths() for job_id in find_debt(db, now)]
    if not ids:
        return
    shown = ", ".join(ids[:MAX_LISTED])
    more = f" (+{len(ids) - MAX_LISTED})" if len(ids) > MAX_LISTED else ""
    text = (
        f"Долг outcome: {len(ids)} завершённых джоб без outcome старше 30 мин: {shown}{more}. "
        "Поставь job_outcome(id, …) – без него job_stats и cost_per_usable_result врут."
    )
    print(
        json.dumps(
            {"hookSpecificOutput": {"hookEventName": "UserPromptSubmit", "additionalContext": text}},
            ensure_ascii=False,
        )
    )


if __name__ == "__main__":
    try:
        signal.signal(signal.SIGALRM, _on_alarm)
        signal.setitimer(signal.ITIMER_REAL, DEADLINE_S)
        main()
    except BaseException:  # noqa: BLE001 - never block the prompt, fail silent
        pass
    sys.exit(0)
