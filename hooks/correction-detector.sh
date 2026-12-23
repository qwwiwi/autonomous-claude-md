#!/usr/bin/env bash
# correction-detector.sh – notices the owner's correction and reminds the agent to record a learning.
#
# Event:  UserPromptSubmit.
# Input:  hook JSON on stdin (.prompt).
# Exit:   0 always; on a match prints a reminder (added to the context).
# Env:    CORRECTION_PATTERNS_EXTRA  extra regex alternatives, e.g. "wrong|don't do"
#         LEARNINGS_FILE             where to record (default core/LEARNINGS.md)
# Needs:  bash, python3. The patterns are Russian.
set -euo pipefail

export HOOK_INPUT
HOOK_INPUT="$(cat)"

python3 - <<'PY' || true
import json
import os
import re

PATTERNS = [
    # Direct corrections
    "не надо", "не нужно", "неправильно", "не так", "не делай", "перестань",
    # Accusatory questions
    "почему ты", "зачем ты", "ты не", "ты забыл", "ты опять",
    # Broken state
    "сломал", "сломано", "не работает",
    # Repeated instructions
    "я же говорил", "я уже говорил", "сколько раз",
]

try:
    prompt = str(json.loads(os.environ["HOOK_INPUT"]).get("prompt") or "")
except (ValueError, AttributeError):
    prompt = ""

regex = "|".join(PATTERNS)
extra = os.environ.get("CORRECTION_PATTERNS_EXTRA")
if extra:
    regex += "|" + extra

if prompt and re.search(regex, prompt, re.IGNORECASE):
    target = os.environ.get("LEARNINGS_FILE") or "core/LEARNINGS.md"
    print("КОРРЕКЦИЯ ОБНАРУЖЕНА. После ответа владельцу ОБЯЗАТЕЛЬНО запиши learning в " + target + ": "
          "дата, контекст, ошибка, правило на будущее, слова владельца.")
PY
exit 0
