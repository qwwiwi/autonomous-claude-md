#!/usr/bin/env python3
"""redact-secrets.py – stream filter that redacts known secret patterns.

Not wired to any event by itself: the other hooks call it.

Input:  text on stdin.
Exit:   0 (the filter never changes the status of the command it filters).
Env:    LEAK_GUARD_DISABLED=1  pass-through (identity).
        LEAK_GUARD_LOG_PATH    hit counts log (default ../logs/leak-guard.log
                               next to the hooks directory).
Needs:  python3 (3.9+), POSIX (macOS, Linux).

Modes:
    default   read stdin → write redacted stdout, log hit counts
    --scan-only
              read stdin → write the list of hit kinds (comma-joined),
              no rewrite, no log. Used by the leak alarm and the pre-push scan.

Streaming (default mode). Input is read as it arrives and every finished line is
written and flushed at once, so the output printed so far survives a tool
timeout. Bytes that are not UTF-8 become U+FFFD instead of ending the filter.
What is held back, and why:
  - the last line while it has no newline yet: a secret that arrives in two
    writes is matched as a whole, never written in halves;
  - everything from a `BEGIN … PRIVATE KEY` line up to its `END` line: the block
    comes out as one [REDACTED:pem-block]. When the END line never comes, the
    held text is written at the end of the input with the header line redacted
    only. That is exactly the guarantee of the earlier whole-input filter: for
    any complete UTF-8 input the output is byte-for-byte what it was.

Main-done signal. It is out of band: bash-leak-guard.sh opens a pipe of its own,
passes it as --main-done-fd=N and writes one byte to it when the command itself
has finished. The command runs with that descriptor closed, and nothing in the
data stream is ever read as a signal: bytes the command prints cannot change
where a line or a word ends for the filter. If the input does not end right
after the signal, a background process still holds the data pipe (`server & echo
started`). Then the unfinished last line is written after the redaction a
finished line gets (the same code, _redact_text; nothing else writes held text).
Two ends of it stay held, they may be the first part of a secret: a value that
waits for the characters that end it (the closing quote of a secret-named JSON
key, the `@` of a credential URI, the end of a BEGIN header) and the last word
from its first piece of 12+ characters that matched no pattern.
Then this process exits, so the shell and the tool call return, and a detached copy keeps
reading and filtering until the last writer is gone. A line finished later is
matched as a whole: when a secret reaches into the part already written, the
rest of that line comes out as [REDACTED:split-line]. Without the option, or
with a descriptor that is not a pipe, the filter simply reads to the end.

Used by:
    bash-leak-guard.sh      (PreToolUse: wraps Bash stdout+stderr)
    bash-leak-alarm.sh      (PostToolUse: scan-only on the tool response)
    prepush-secret-scan.sh  (git pre-push: scan-only on added lines)
    failure-to-episode.sh, write-handoff.sh (redact what they store)
"""

from __future__ import annotations

import datetime as _dt
import os
import re
import select
import stat
import sys
import time

LOG_PATH = os.environ.get("LEAK_GUARD_LOG_PATH") or os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "logs", "leak-guard.log"
)

# Key names of the JSON-style kv pattern; _OPEN_QUOTED_VALUE uses the same list.
_JSON_SECRET_KEYS = (
    r"password|passwd|pwd|api[_-]?key|auth[_-]?token|access[_-]?key|secret[_-]?key|bearer|token|secret"
)

# Ordered — more specific patterns first so they claim the match.
# Each tuple: (kind, regex, value_group_index).
# value_group_index: which group is the secret value (for kv patterns where
# we want to keep the key name). 0 = whole match.
PATTERNS: list[tuple[str, re.Pattern[str], int]] = [
    ("openai-proj",  re.compile(r"sk-proj-[A-Za-z0-9_\-]{20,}"), 0),
    ("openai-svc",   re.compile(r"sk-svcacct-[A-Za-z0-9_\-]{20,}"), 0),
    ("anthropic",    re.compile(r"sk-ant-[A-Za-z0-9_\-]{20,}"), 0),
    ("openrouter",   re.compile(r"sk-or-v1-[A-Za-z0-9]{20,}"), 0),
    ("openai",       re.compile(r"\bsk-[A-Za-z0-9]{32,}\b"), 0),
    ("github-pat",   re.compile(r"\bgithub_pat_[A-Za-z0-9_]{60,}\b"), 0),
    ("github",       re.compile(r"gh[pousr]_[A-Za-z0-9]{30,}"), 0),
    ("slack",        re.compile(r"xox[abprs]-[A-Za-z0-9\-]{10,}"), 0),
    ("tailscale",    re.compile(r"\btskey-(?:auth|api|client)-[A-Za-z0-9]{8,}-[A-Za-z0-9]{20,}\b"), 0),
    ("aws-akid",     re.compile(r"\bAKIA[0-9A-Z]{16}\b"), 0),
    ("aws-secret",   re.compile(
        r"(?i)(aws[_-]?secret[_-]?access[_-]?key)[\s=:\"']+([A-Za-z0-9/+=]{40})"), 2),
    ("do-spaces",    re.compile(
        r"(?i)\b(do[_-]?spaces[_-]?(?:key|secret)|spaces[_-]?(?:key|secret))[\s]*[=:][\s]*[\"']?([A-Za-z0-9/+=]{20,})[\"']?"), 2),
    ("restic-repo",  re.compile(r"\bs3:https?://[A-Za-z0-9]{16,}:[^@\s]+@"), 0),
    ("stripe",       re.compile(r"sk_(?:test|live)_[A-Za-z0-9]{24,}"), 0),
    ("hf",           re.compile(r"\bhf_[A-Za-z0-9]{30,}\b"), 0),
    ("google",       re.compile(r"\bAIza[0-9A-Za-z_\-]{35}\b"), 0),
    ("jwt",          re.compile(r"\beyJ[A-Za-z0-9_\-]{10,}\.eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\b"), 0),
    ("supabase",     re.compile(r"\b(?:sbp|sbsec)_[A-Za-z0-9]{20,}\b"), 0),
    ("fcm",          re.compile(r"AAAA[A-Za-z0-9_\-]{7}:APA91b[A-Za-z0-9_\-]{100,}"), 0),
    # Telegram bot tokens always start the secret half with "AA" (varint of bot id).
    ("tg-bot",       re.compile(r"\b\d{9,10}:AA[A-Za-z0-9_\-]{33}\b"), 0),
    ("pem",          re.compile(r"-----BEGIN[A-Z ]+PRIVATE KEY-----"), 0),
    ("npm",          re.compile(r"\bnpm_[A-Za-z0-9]{36}\b"), 0),
    # Bearer headers and bare Bearer tokens (non-JWT opaque).
    ("bearer-header", re.compile(
        r"(?i)\bBearer\s+([A-Za-z0-9_\-\.=+/]{16,})\b"), 1),
    # Credential URIs: userinfo with a password before the host (bare http[s] URLs do not match).
    ("cred-uri",     re.compile(
        r"\b([a-z][a-z0-9+\-.]{1,20}?)://([^:/@\s]{1,64}):([^@\s]{4,})@"), 3),
    # JSON-style kv: "password":"..." and friends, tolerant of whitespace.
    ("json-secret-kv", re.compile(
        r"(?i)\"(" + _JSON_SECRET_KEYS + r")\"\s*:\s*\"([^\"\n]{6,})\""), 2),
    # Prose: `password is X`, `the password: X`, etc.
    ("prose-password", re.compile(
        r"(?i)\b(password|passwd)\s+(?:is|=|:)\s+([^\s\n\"']{6,})"), 2),
    ("password-kv",  re.compile(
        r"(?i)\b(password|passwd|pwd)\b[\s]*[=:][\s]*[\"']?([^\s\"'\n]{6,})[\"']?"), 2),
    # Broadened to cover access_key/secret_key (DO Spaces / S3 / generic).
    ("token-kv",     re.compile(
        r"(?i)\b(api[_-]?key|auth[_-]?token|bearer|access[_-]?key|secret[_-]?key|spaces[_-]?key)\b[\s]*[=:][\s]*[\"']?([A-Za-z0-9_\-\.]{16,})[\"']?"), 2),
]

# Multi-line patterns — applied to the entire stream before line-by-line.
# Required for PEM private-key bodies and other multi-line blobs.
MULTILINE_PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    ("pem-block", re.compile(
        r"-----BEGIN[A-Z ]+PRIVATE KEY-----[\s\S]+?-----END[A-Z ]+PRIVATE KEY-----")),
]

# Placeholders we should NOT treat as real secrets — common in tests/docs.
_PLACEHOLDER_RE = re.compile(
    r"^(?:test|example|sample|placeholder|secret|changeme|your[_\-]?(?:key|token|secret|password)[_\-]?here|xxx+|\.\.\.|<.*>|\$\{.*\}|[A-Z_]{3,})$",
    re.IGNORECASE,
)


def _looks_like_placeholder(value: str) -> bool:
    """Heuristic: a kv value with no entropy or matching obvious placeholder is FP."""
    if _PLACEHOLDER_RE.match(value):
        return True
    has_digit = any(c.isdigit() for c in value)
    has_alpha = any(c.isalpha() for c in value)
    if not (has_digit and has_alpha):
        return True
    return False


_KV_KINDS = {
    "password-kv",
    "token-kv",
    "do-spaces",
    "aws-secret",
    "json-secret-kv",
    "prose-password",
    "bearer-header",
}


def _redact_line(line: str) -> tuple[str, list[str]]:
    hits: list[str] = []
    for kind, pat, grp in PATTERNS:
        def repl(m: re.Match[str], k: str = kind, g: int = grp) -> str:
            # FP guard for kv-style patterns: skip obvious placeholders.
            if k in _KV_KINDS and g and m.lastindex and m.lastindex >= g:
                value = m.group(g)
                if value and _looks_like_placeholder(value):
                    return m.group(0)
            hits.append(k)
            if g == 0 or not m.lastindex:
                return f"[REDACTED:{k}]"
            prefix = line[m.start():m.start(g)]
            return prefix + f"[REDACTED:{k}]"
        line = pat.sub(repl, line)
    return line, hits


def _log(hits: list[str]) -> None:
    if not hits:
        return
    ts = _dt.datetime.now(_dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    kinds = sorted(set(hits))
    try:  # the log is best effort
        os.makedirs(os.path.dirname(LOG_PATH), exist_ok=True)
        with open(LOG_PATH, "a") as f:
            f.write(f"[{ts}] redacted kinds={','.join(kinds)} count={len(hits)}\n")
    except OSError:
        pass


def _apply_multiline(data: str) -> tuple[str, list[str]]:
    """Run multi-line regex pass first (PEM blocks etc.)."""
    hits: list[str] = []
    for kind, pat in MULTILINE_PATTERNS:
        def repl(_m: re.Match[str], k: str = kind) -> str:
            hits.append(k)
            return f"[REDACTED:{k}]"
        data = pat.sub(repl, data)
    return data, hits


# How long the input may take to end after the main-done signal before the caller is released.
MAIN_DONE_GRACE_SECONDS = 0.3
MAIN_DONE_FD_OPTION = "--main-done-fd="
READ_SIZE = 65536
# A piece of the unfinished last word that no pattern matched is not written when the caller
# is released and it is at least this long (nor is anything after it): it may be a part of a
# secret that a background process is still printing.
HELD_WORD_MIN_LENGTH = 12
# Written in place of the rest of a line whose first part is already out, when the whole
# line turned out to hold a secret across the two parts.
SPLIT_LINE = "[REDACTED:split-line]"

# Start and end of a multi-line block: text from an open start is held back.
_BLOCK_BEGIN = re.compile(r"-----BEGIN[A-Z ]+PRIVATE KEY-----")
_BLOCK_END = re.compile(r"-----END[A-Z ]+PRIVATE KEY-----")
_LAST_WORD = re.compile(r"\S+\Z")
# A redaction as it stands in redacted text.
_REDACTION = re.compile(r"\[REDACTED:[a-z0-9-]+\]")
# Text of a pattern that is still waiting for the characters that end it: the closing quote of
# json-secret-kv (its value may hold spaces, so the last-word rule would let a whole value out
# word by word), the `@` of cred-uri (its password may be shorter than the last-word rule
# holds), and the end of a `BEGIN … PRIVATE KEY` header.
_OPEN_VALUES = (
    re.compile(r"(?i)\"(?:" + _JSON_SECRET_KEYS + r")\"\s*:\s*\"(?P<value>[^\"\n]*)\Z"),
    re.compile(r"\b[a-z][a-z0-9+\-.]{1,20}?://[^:/@\s]{1,64}:(?P<value>[^@\s]*)\Z"),
    re.compile(r"(?P<value>-----BEGIN[A-Z ]*)\Z"),
)


def _redact_text(data: str, final: bool) -> tuple[str, str, list[str]]:
    """The one redaction that every written text passes: the multi-line pass, then each line.

    Args:
        data: Text to redact.
        final: Nothing follows: an open multi-line block is not held back.

    Returns:
        The redacted text that is safe to write, the text held back (from the line of an open
        multi-line block on), and the kinds of the redactions made.
    """
    data, hits = _apply_multiline(data)
    cut = len(data)
    if not final:
        still_open = _BLOCK_BEGIN.search(data)
        if still_open:
            cut = data.rfind("\n", 0, still_open.start()) + 1
    ready, held = data[:cut], data[cut:]
    out: list[str] = []
    for line in ready.splitlines(keepends=True):
        redacted, line_hits = _redact_line(line)
        out.append(redacted)
        hits.extend(line_hits)
    return "".join(out), held, hits


class StreamRedactor:
    """Redacts text that arrives in pieces, with the result of one pass over the whole text.

    Attributes:
        hits: Kinds of every redaction made so far.
    """

    def __init__(self, enabled: bool = True) -> None:
        self.enabled = enabled
        self.hits: list[str] = []
        self._held = ""  # whole lines, starting at the line of an open multi-line block

    @property
    def holding(self) -> bool:
        """Whether lines of an open multi-line block are held back."""
        return bool(self._held)

    def feed(self, text: str, final: bool = False) -> str:
        """Take the next piece and return what can be written now.

        Args:
            text: Whole lines (each ends with a newline), or any rest when final.
            final: The input is over: nothing is held back any more.

        Returns:
            The redacted text that is safe to write.
        """
        if not self.enabled:
            return text
        if self._held and not final and not _BLOCK_END.search(text):
            self._held += text  # still inside the block: no reason to scan it all again
            return ""
        out, self._held, hits = _redact_text(self._held + text, final)
        self.hits.extend(hits)
        return out

    def as_complete_line(self, text: str) -> str:
        """Redact an unfinished line exactly as a finished one, keeping no state.

        The line is fed again when it is complete, so no hit is counted and nothing is held
        here. Text from the line of an open multi-line block on is left out, as feed holds it.
        """
        if not self.enabled:
            return text
        return _redact_text(text, final=False)[0]


class _Output:
    """Writes to stdout and flushes; after a failed write it only swallows.

    The filter must go on reading even when nobody takes its output: a filter
    that dies leaves the command it filters with a broken pipe.
    """

    def __init__(self) -> None:
        self._broken = False

    def write(self, data: bytes) -> None:
        if self._broken or not data:
            return
        try:
            sys.stdout.buffer.write(data)
            sys.stdout.buffer.flush()
        except OSError:
            self._broken = True


def _detach() -> None:
    """Let the caller go: the parent exits, a child in its own session keeps filtering."""
    try:
        if os.fork() > 0:
            os._exit(0)
    except OSError:
        return  # cannot fork: stay attached, the caller waits for the end of the input
    try:
        os.setsid()  # the filter must outlive the shell: its writers still need the pipe read
    except OSError:
        pass


def _main_done_fd(argv: list[str]) -> int | None:
    """Return the descriptor named by --main-done-fd=N when it is an open pipe, else None."""
    for arg in argv:
        if not arg.startswith(MAIN_DONE_FD_OPTION):
            continue
        value = arg[len(MAIN_DONE_FD_OPTION):]
        if not value.isdigit() or int(value) < 3:
            return None
        try:
            return int(value) if stat.S_ISFIFO(os.fstat(int(value)).st_mode) else None
        except OSError:
            return None
    return None


def _decode_unfinished(raw: bytes) -> str:
    """Decode an unfinished line, leaving out a multi-byte character that is cut at its end."""
    for cut in range(4):
        try:
            return raw[: len(raw) - cut].decode("utf-8")
        except UnicodeDecodeError:
            continue
    return raw.decode("utf-8", errors="replace")


def _unfinished_line_to_show(redactor: StreamRedactor, raw: bytes) -> str:
    """Return the part of an unfinished line that is written when the caller is released.

    The line gets the redaction of a finished line (StreamRedactor.as_complete_line): this is
    the only way held text reaches the output here. Two ends are then left out, because a
    background process may be in the middle of printing a secret that no pattern matches yet:
    a value that still waits for the character that ends it (_OPEN_VALUES), and the last word
    from its first long piece that no pattern matched.
    """
    if not raw or redactor.holding:
        return ""
    text = _decode_unfinished(raw)
    if not redactor.enabled:
        return text  # kill-switch: the identity, nothing is held
    whole = redactor.as_complete_line(text)
    # Both rules apply and the shorter result is written. An open value is looked for in the
    # redacted text: a redaction holds no quote and no `@`, so the value is found even when a
    # part of it is already redacted.
    end = len(whole)
    for pattern in _OPEN_VALUES:
        open_value = pattern.search(whole)
        if open_value:
            end = min(end, open_value.start("value"))
    last_word = _LAST_WORD.search(whole)
    if last_word:
        # The pieces of the last word between its redactions came through unchanged. From the
        # first long one on nothing is written: text after a redaction may be the first part of
        # another secret (`<redaction>/sk-abc…`), and text before one may be a part of a longer
        # secret that takes the whole word once the line is complete (`api_key=<long text>.<key>`
        # followed by `_x`: the key is no key any more and the whole value is a token).
        start = last_word.start()
        for piece in _REDACTION.split(last_word.group(0)):
            if len(piece) >= HELD_WORD_MIN_LENGTH:
                end = min(end, start)
                break
            redaction = _REDACTION.match(whole, start + len(piece))
            start = redaction.end() if redaction else len(whole)
    return whole[:end]


def _without_shown(text: str, shown: str) -> str:
    """Drop from a finished line the part of it that was written while it was unfinished.

    When the finished line no longer starts with that part, a redaction reaches into it:
    the rest of the line is replaced by SPLIT_LINE.
    """
    if text.startswith(shown):
        return text[len(shown):]
    _first, newline, later = text.partition("\n")
    return SPLIT_LINE + newline + later


def _filter_stream(enabled: bool, done_fd: int | None = None) -> list[str]:
    """Copy stdin to stdout through the redactor, line by line, and return the hit kinds.

    Args:
        enabled: False makes the filter the identity (kill-switch).
        done_fd: Pipe on which the wrapper writes one byte when the command itself is over.
    """
    fd = sys.stdin.fileno()
    redactor = StreamRedactor(enabled)
    out = _Output()
    rest = bytearray()  # the unfinished last line
    shown = ""  # the part of `rest` already written (when the caller was released)
    release_at: float | None = None  # set when main-done was read and the caller still waits
    while True:
        wait: float | None = None
        if release_at is not None:
            wait = release_at - time.monotonic()
            if wait <= 0:
                # Everything the command itself printed has been read by now.
                shown = _unfinished_line_to_show(redactor, bytes(rest))
                out.write(shown.encode("utf-8"))
                _detach()
                release_at = None
                continue
        if done_fd is not None or wait is not None:
            ready = select.select([fd] if done_fd is None else [fd, done_fd], [], [], wait)[0]
            if done_fd is not None and done_fd in ready:
                done_fd = None  # one signal per run; the byte itself carries nothing
                release_at = time.monotonic() + MAIN_DONE_GRACE_SECONDS
            if fd not in ready:
                continue
        chunk = os.read(fd, READ_SIZE)
        if not chunk:
            break
        end = chunk.rfind(b"\n") + 1
        rest += chunk[:end]
        if not end:
            rest += chunk
            continue
        text = redactor.feed(bytes(rest).decode("utf-8", errors="replace"))
        rest = bytearray(chunk[end:])
        if shown and text:
            text, shown = _without_shown(text, shown), ""
        out.write(text.encode("utf-8"))
    text = redactor.feed(bytes(rest).decode("utf-8", errors="replace"), final=True)
    if shown:
        text = _without_shown(text, shown)
    out.write(text.encode("utf-8"))
    return redactor.hits


def main() -> int:
    scan_only = "--scan-only" in sys.argv[1:]
    disabled = os.environ.get("LEAK_GUARD_DISABLED", "0") == "1"

    if scan_only:
        # Scan only: do not rewrite, do not log. Just report kinds.
        if disabled:
            return 0
        redactor = StreamRedactor()
        redactor.feed(sys.stdin.buffer.read().decode("utf-8", errors="replace"), final=True)
        if redactor.hits:
            sys.stdout.write(",".join(sorted(set(redactor.hits))))
        return 0

    _log(_filter_stream(enabled=not disabled, done_fd=_main_done_fd(sys.argv[1:])))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
