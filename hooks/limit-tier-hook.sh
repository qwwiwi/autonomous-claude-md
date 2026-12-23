#!/usr/bin/env bash
# limit-tier-hook.sh – tells the agent which weekly-limit tier it is in and how to route work.
#
# Event:  UserPromptSubmit.
# Input:  hook JSON on stdin (.prompt); the limits cache file (written by
#         statusline-limits.sh): {"updated_at": epoch, "rate_limits":
#         {"seven_day": {"used_percentage", "resets_at"}, "five_hour": {...}}}
# Exit:   0 always; prints one JSON object (additionalContext), or nothing while
#         the limits file does not exist yet.
# Env:    LIMITS_FILE        default ~/.claude/usage/rate-limits.json
#         LIMIT_HOOK_STATE   default <project>/.claude/state/limit-hook-state.json
#         LIMIT_TIER_TEXTS   JSON file {"T80": "your routing rule", ...}
#         LIMIT_WAKE_MARKER  marker of an unattended wake-up prompt
#                            (default "PROACTIVE WAKE"): such a prompt gets a
#                            gate that protects the owner's reserve.
# Needs:  bash, python3. Codex limits are added when ~/.codex/sessions exists.
#
# Tiers by used weekly percent: <40 normal, 40 T40, 60 T60, 80 T80, 90 T90.
# Spending faster than the week passes (+15 points) raises the tier by one.
# The full rule text is repeated only when it changed or every 30 minutes.
set -euo pipefail

# Keep the hook payload: the wake gate needs the prompt text.
HOOK_INPUT="$(cat 2>/dev/null || true)"
export HOOK_INPUT

export LIMITS_FILE="${LIMITS_FILE:-$HOME/.claude/usage/rate-limits.json}"
export LIMIT_HOOK_STATE="${LIMIT_HOOK_STATE:-${CLAUDE_PROJECT_DIR:-$PWD}/.claude/state/limit-hook-state.json}"

# Never fed (no status line, or no subscription limits): say nothing on every prompt.
[[ -f "$LIMITS_FILE" ]] || exit 0

python3 - <<'PY' || true
import hashlib
import json
import os
import time
from datetime import datetime, timezone
from pathlib import Path

WEEK = 604800
STALE = 2 * 3600
REPEAT = 1800
STATE_FILE = Path(os.environ["LIMIT_HOOK_STATE"])
TIERS = ["normal", "T40", "T60", "T80", "T90"]
CODEX = ("move jobs to Codex: code, scripts, docs, research and ordinary review; "
         "keep Claude (Opus) for money/auth/prod-DB review. "
         "Save the Claude limit by cutting reviews of ordinary work and fix loops first.")
TEXT = {
    "normal": "normal mode.",
    "T40": "mechanics on Sonnet; research only on the owner's request; code still Opus.",
    "T60": "code still Opus; one reviewer except critical changes; fewer parallel jobs.",
    "T80": CODEX,
    "T90": CODEX,
    "unknown": "limit data is stale or missing – check that the status line writes it (statusline-limits.sh).",
}
try:
    TEXT.update({str(k): str(v) for k, v in json.loads(Path(os.environ["LIMIT_TIER_TEXTS"]).read_text(encoding="utf-8")).items()})
except (KeyError, OSError, ValueError, AttributeError):
    pass


def fmt(x: float) -> str:
    return f"{x:.1f}".rstrip("0").rstrip(".")


def when(ts: float) -> str:
    """Local time of the machine."""
    return datetime.fromtimestamp(ts).strftime("%d.%m %H:%M")


def emit(text: str) -> None:
    print(json.dumps({"hookSpecificOutput": {
        "hookEventName": "UserPromptSubmit", "additionalContext": text}},
        ensure_ascii=False))


def codex_limits(now: float) -> str:
    """Latest Codex weekly limit from the newest session file (Codex writes it on every call)."""
    base = Path.home() / ".codex/sessions"
    if not base.is_dir():
        return ""
    try:
        files = []
        for back in range(8):
            day = datetime.fromtimestamp(now - back * 86400, timezone.utc).strftime("%Y/%m/%d")
            files += list(base.glob(f"{day}/*.jsonl"))
        files.sort(key=lambda p: p.stat().st_mtime, reverse=True)
        for path in files[:5]:
            with path.open("rb") as f:
                f.seek(0, 2)
                f.seek(max(0, f.tell() - 262144))
                tail = f.read().decode("utf-8", "ignore").splitlines()
            for line in reversed(tail):
                if '"rate_limits"' not in line:
                    continue
                try:
                    obj = json.loads(line)
                except ValueError:
                    continue
                stack = [obj]
                while stack:
                    cur = stack.pop()
                    if isinstance(cur, dict):
                        rl = cur.get("rate_limits")
                        if isinstance(rl, dict) and rl.get("primary"):
                            pr = rl["primary"]
                            age = (now - path.stat().st_mtime) / 3600
                            hit = " LIMIT REACHED" if rl.get("rate_limit_reached_type") else ""
                            if float(pr["resets_at"]) < now:
                                hit += " STALE: reset already passed, real value is lower; refresh before gating"
                            return (f" Codex: {pr.get('window_minutes', 0) // 1440}d window {fmt(float(pr['used_percent']))}% used{hit}, "
                                    f"reset {when(float(pr['resets_at']))} (as of {fmt(round(age, 1))}h ago; refreshes on any Codex call).")
                        stack.extend(cur.values())
                    elif isinstance(cur, list):
                        stack.extend(cur)
        return " Codex: no limit data in recent sessions."
    except Exception:
        return " Codex: limit read failed."


try:
    now = float(os.environ.get("NOW_OVERRIDE") or time.time())
    with open(os.environ["LIMITS_FILE"], encoding="utf-8") as f:
        d = json.load(f)
    updated = float(d["updated_at"])
    if now - updated > STALE:
        raise ValueError("stale")
    rl = d["rate_limits"]
    u = float(rl["seven_day"]["used_percentage"])
    reset = float(rl["seven_day"]["resets_at"])
    e = (now - (reset - WEEK)) / WEEK * 100
    e = max(0.0, min(100.0, e))
    h5 = (rl.get("five_hour") or {}).get("used_percentage")

    idx = 0 if u < 40 else 1 if u < 60 else 2 if u < 80 else 3 if u < 90 else 4
    if u > e + 15:
        idx = min(idx + 1, 4)
    tier = TIERS[idx]

    pace = f"{u / e:.1f}x" if e > 0 else "n/a"
    h5s = f", 5h {fmt(float(h5))}%" if h5 is not None else ""
    # An unattended wake-up must never eat the owner's reserve.
    gate = ""
    try:
        prompt = str(json.loads(os.environ.get("HOOK_INPUT") or "{}").get("prompt", ""))
    except (ValueError, AttributeError):
        prompt = ""
    marker = os.environ.get("LIMIT_WAKE_MARKER") or "PROACTIVE WAKE"
    if marker in prompt:
        reasons = []
        if u > e:
            reasons.append(f"week {fmt(u)}% is above even pace {fmt(e)}%")
        if u >= 85:
            reasons.append("week >= 85% (owner reserve)")
        if h5 is not None and float(h5) >= 60:
            reasons.append(f"5h window {fmt(float(h5))}% >= 60%")
        if reasons:
            gate = (" PROACTIVE GATE: CLOSED (" + "; ".join(reasons) + "). No NEW Claude-spending initiatives on this wake. "
                    "Allowed: finish running work and work the owner already ordered. Owner reserve comes first.")
        else:
            gate = " PROACTIVE GATE: OPEN. Small low-risk work is allowed; keep the week under even pace."
    head = (f"Limits: week {fmt(u)}% used vs {fmt(e)}% of week elapsed (pace {pace}){h5s}. "
            f"Weekly reset {when(reset)}.{codex_limits(now)} Tier {tier}")
    # The static rule text would repeat on every prompt of a burst: send it in full only
    # when it changed or every 30 min, otherwise a one-line pointer.
    digest = hashlib.sha256((tier + TEXT[tier]).encode()).hexdigest()
    try:
        st = json.loads(STATE_FILE.read_text(encoding="utf-8"))
        same = st.get("hash") == digest and now - float(st.get("ts", 0)) < REPEAT
    except (OSError, ValueError, TypeError, AttributeError):
        st, same = {}, False
    if same:
        ago = int((now - float(st["ts"])) // 60)
        emit(f"{head} (routing unchanged since the full text {ago} min ago).{gate}")
    else:
        emit(f"{head}: {TEXT[tier]}{gate}")
        try:
            STATE_FILE.parent.mkdir(parents=True, exist_ok=True)
            tmp = STATE_FILE.with_name(STATE_FILE.name + ".tmp")
            tmp.write_text(json.dumps({"hash": digest, "ts": now}), encoding="utf-8")
            os.replace(tmp, STATE_FILE)
        except OSError:
            pass
except Exception:
    emit(f"Limits: tier unknown. {TEXT['unknown']}{codex_limits(time.time())}")
PY
exit 0
