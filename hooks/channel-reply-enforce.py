#!/usr/bin/env python3
"""channel-reply-enforce.py – a message from a chat channel must get a reply through the channel.

Terminal text is never seen by the owner who writes from a messenger.

Event:  Stop.
Input:  hook JSON on stdin (.transcript_path, .stop_hook_active,
        .last_assistant_message).
Exit:   0 always; a refusal is {"decision": "block", "reason": ...}. Fails open.
Env:    CHANNEL_MARKER_RE  regex of a channel message in the prompt
                           (default '<channel source=')
        REPLY_TOOL_RE      regex of the reply tool name (default '^mcp__.*__reply$')
Needs:  python3 (3.9+).

Blocks the stop when, in the current turn, a channel message came in, the agent
wrote visible text and called no reply tool. Blocks once per stop chain.
Without a channel the hook does nothing.

Privacy: never echoes transcript content.
"""

from __future__ import annotations

import json
import os
import re
import sys
from pathlib import Path

MARKER_RE = re.compile(os.environ.get("CHANNEL_MARKER_RE") or r"<channel source=")
REPLY_RE = re.compile(os.environ.get("REPLY_TOOL_RE") or r"^mcp__.*__reply$")
REASON = (
    "Канальный turn без reply: ответ не доставлен в чат. "
    "Перед завершением вызови reply-инструмент канала (chat_id берётся "
    "из последнего <channel> тега). Обычный текст пользователь не увидит."
)


def blocks(record: dict) -> list:
    """Content of a transcript record as a list of blocks."""
    content = (record.get("message") or {}).get("content")
    if isinstance(content, str):
        return [{"type": "text", "text": content}]
    return [b for b in content if isinstance(b, dict)] if isinstance(content, list) else []


def is_prompt(record: dict) -> bool:
    """A user record that is a real message, not the result of a tool call."""
    return record.get("type") == "user" and not any(b.get("type") == "tool_result" for b in blocks(record))


def turn_window(records: list) -> list:
    """Records from the last message (and the ones queued right before it) to the end."""
    records = [r for r in records if isinstance(r, dict) and r.get("type") in ("user", "assistant")]
    for i in range(len(records) - 1, -1, -1):
        if is_prompt(records[i]):
            while i > 0 and is_prompt(records[i - 1]):
                i -= 1
            return records[i:]
    return []


def main() -> None:
    payload = json.load(sys.stdin)
    if payload.get("stop_hook_active") is True:
        return  # already blocked once: avoid a loop
    records = []
    with Path(payload["transcript_path"]).open(encoding="utf-8") as fh:
        for line in fh:
            try:
                records.append(json.loads(line))
            except ValueError:
                continue
    window = turn_window(records)

    channel_in = any(
        is_prompt(r) and any(MARKER_RE.search(str(b.get("text") or "")) for b in blocks(r)) for r in window
    )
    replied = any(
        b.get("type") == "tool_use" and REPLY_RE.search(str(b.get("name") or ""))
        for r in window if r.get("type") == "assistant" for b in blocks(r)
    )
    if not channel_in or replied:
        return
    wrote = any(
        b.get("type") == "text" and b.get("text")
        for r in window if r.get("type") == "assistant" for b in blocks(r)
    ) or bool(payload.get("last_assistant_message"))
    if wrote:
        print(json.dumps({"decision": "block", "reason": REASON}, ensure_ascii=False))


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:  # noqa: BLE001 - never block because of our own bug
        print(f"channel-reply-enforce: {exc.__class__.__name__}", file=sys.stderr)
    sys.exit(0)
