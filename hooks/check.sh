#!/usr/bin/env bash
# check.sh – syntax checks and integration tests of the hooks. No network, temp directories only.
# Needs: bash, python3 (3.9+), jq, git; zsh is tested too when present.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"
export PYTHONDONTWRITEBYTECODE=1

echo "== bash syntax"
for file in ./*.sh; do
  bash -n "$file"
done

echo "== python syntax"
python3 -c 'import pathlib, sys
for path in [*pathlib.Path(".").glob("*.py"), *pathlib.Path("tests").glob("*.py")]:
    compile(path.read_text(encoding="utf-8"), str(path), "exec")'

echo "== settings.example.json"
jq -e '.hooks' settings.example.json >/dev/null

echo "== tests"
python3 -m unittest discover -s tests -q

echo "OK"
