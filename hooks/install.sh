#!/usr/bin/env bash
# install.sh – copies the hooks into a project and wires them in .claude/settings.json.
#
# Usage: install.sh [options] [project-dir]      (default: current directory)
#   --dry-run       show what would change, write nothing
#   --skip a,b      do not wire these hooks (file names without extension);
#                   already wired ones are removed from settings.json
#   --no-jobs       skip the hooks that only make sense with agent-jobs
#   --git-hook      also install the git pre-push secret scan
#   --statusline    set statusline-limits.sh as the status line (limit hook data);
#                   an existing statusLine is left alone
# Safe to run again: unchanged files are not touched, the wiring is not doubled,
# every file that gets changed is backed up first.
# Needs: bash, python3 (3.9+), jq (used by the hooks).
set -euo pipefail

SOURCE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

for tool in python3 jq; do
  command -v "$tool" >/dev/null 2>&1 || { echo "install: '$tool' is required and not found" >&2; exit 1; }
done

exec python3 -I - "$SOURCE_DIR" "$@" <<'PY'
from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import time
from pathlib import Path

source = Path(sys.argv[1])
parser = argparse.ArgumentParser(prog="install.sh", description="Install the hooks into a project.")
parser.add_argument("project", nargs="?", default=".")
parser.add_argument("--dry-run", action="store_true")
parser.add_argument("--skip", action="append", default=[])
parser.add_argument("--no-jobs", action="store_true")
parser.add_argument("--git-hook", action="store_true")
parser.add_argument("--statusline", action="store_true")
args = parser.parse_args(sys.argv[2:])

NOT_HOOKS = {"install.sh", "check.sh"}
# subagent-gate sends work to background jobs, so it belongs here too.
JOB_HOOKS = {"prefer-jobs-reminder", "subagent-gate", "opus-route-guard", "orchestrator-write-guard",
             "aj-outcome-debt", "jobs-after-compact"}

files = sorted(p for p in source.iterdir() if p.suffix in (".sh", ".py") and p.name not in NOT_HOOKS)
names = {p.stem for p in files}
skip = {s.strip() for item in args.skip for s in item.split(",") if s.strip()}
if skip - names:
    sys.exit(f"install: unknown hook in --skip: {', '.join(sorted(skip - names))}")
if args.no_jobs:
    skip |= JOB_HOOKS

project = Path(args.project).resolve()
if not project.is_dir():
    sys.exit(f"install: no such directory: {project}")
if project == Path.home().resolve():
    sys.exit("install: this is the home directory, its .claude/settings.json is global; give a project directory")
target = project / ".claude" / "hooks"
if target.resolve() == source:
    sys.exit("install: the project is the source itself")
settings_path = project / ".claude" / "settings.json"
stamp = time.strftime("%Y%m%d-%H%M%S") + f"-{time.time_ns() % 1000000:06d}"
prefix = "DRY-RUN: " if args.dry_run else ""


def say(message: str) -> None:
    print(prefix + message)


# 1. Read and check the settings before anything is written.
settings: dict = {}
if settings_path.exists():
    try:
        settings = json.loads(settings_path.read_text(encoding="utf-8"))
        assert isinstance(settings, dict) and isinstance(settings.get("hooks", {}), dict)
        for groups in settings.get("hooks", {}).values():
            assert isinstance(groups, list) and all(isinstance(g, dict) for g in groups)
    except (ValueError, AssertionError):
        sys.exit(f"install: {settings_path} is not a valid settings file; fix it first, nothing was changed")
before = json.dumps(settings, sort_keys=True)
wiring = json.loads((source / "settings.example.json").read_text(encoding="utf-8"))["hooks"]


def hook_name(command: str) -> str | None:
    """Name of a hook of this kit that a command runs from the project, else None."""
    for path in files:
        if re.search(r"\$\{?CLAUDE_PROJECT_DIR\}?\"?/\.claude/hooks/" + re.escape(path.name) + r"(?![\w.-])", command):
            return path.stem
    return None


hooks = settings.setdefault("hooks", {})

# 2. Remove the wiring of skipped hooks.
for event in list(hooks):
    groups = []
    for group in hooks[event]:
        entries = group.get("hooks", [])
        kept = [h for h in entries if hook_name(str(h.get("command", ""))) not in skip]
        if kept or not entries:
            groups.append({**group, "hooks": kept} if "hooks" in group else group)
    if groups:
        hooks[event] = groups
    else:
        del hooks[event]

# 3. Add the missing wiring.
added = 0
for event, groups in wiring.items():
    for group in groups:
        matcher = group.get("matcher", "")
        existing = hooks.get(event, [])
        present = {h.get("command") for g in existing if g.get("matcher", "") == matcher for h in g.get("hooks", [])}
        new = [h for h in group["hooks"] if h["command"] not in present and hook_name(h["command"]) not in skip]
        if not new:
            continue
        added += len(new)
        same = next((g for g in existing if g.get("matcher", "") == matcher and isinstance(g.get("hooks"), list)
                     and any(hook_name(str(h.get("command", ""))) for h in g["hooks"])), None)
        if same:
            same["hooks"].extend(new)
        else:
            entry = {"matcher": matcher} if "matcher" in group else {}
            entry["hooks"] = new
            hooks.setdefault(event, []).append(entry)

def has_statusline(path: Path) -> bool:
    try:
        return "statusLine" in json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError, TypeError):
        return False


if args.statusline:
    elsewhere = [Path.home() / ".claude" / "settings.json", project / ".claude" / "settings.local.json"]
    if "statusLine" in settings or any(has_statusline(p) for p in elsewhere):
        say("statusLine already set, left as is (see README.md to feed the limit hook from it)")
    else:
        # An absolute path: CLAUDE_PROJECT_DIR is documented for hooks, not for the status line.
        settings["statusLine"] = {"type": "command",
                                  "command": shlex.quote(str(target / "statusline-limits.sh"))}
if not hooks:
    del settings["hooks"]

# 4. Copy the files. A changed local copy is saved before it is replaced.
backup_dir = target / f".backup-{stamp}"
copied = 0
for path in files:
    destination = target / path.name
    if destination.exists() and destination.read_bytes() == path.read_bytes():
        if not args.dry_run:
            destination.chmod(0o755)
        continue
    copied += 1
    say(f"{'update' if destination.exists() else 'copy'} .claude/hooks/{path.name}")
    if args.dry_run:
        continue
    target.mkdir(parents=True, exist_ok=True)
    if destination.exists():
        backup_dir.mkdir(exist_ok=True)
        shutil.copy2(destination, backup_dir / path.name)
    shutil.copyfile(path, destination)
    destination.chmod(0o755)

# Logs and state hold commands and conversation data: keep them out of git.
for folder in ("logs", "state"):
    ignore = project / ".claude" / folder / ".gitignore"
    if not args.dry_run and not ignore.exists():
        ignore.parent.mkdir(parents=True, exist_ok=True)
        ignore.write_text("*\n", encoding="utf-8")

# 5. Write the settings.
if json.dumps(settings, sort_keys=True) == before:
    say("settings.json: no changes")
else:
    say(f"settings.json: {added} hook entries added" + (f", skipped: {', '.join(sorted(skip))}" if skip else ""))
    if args.dry_run:
        print(json.dumps(settings, indent=2, ensure_ascii=False))
    else:
        settings_path.parent.mkdir(parents=True, exist_ok=True)
        real = settings_path.resolve()  # a symlinked settings file stays a symlink
        tmp = real.with_name(real.name + ".tmp")
        tmp.write_text(json.dumps(settings, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        if real.exists():
            backup = settings_path.with_name(f"settings.json.bak-{stamp}")
            shutil.copy2(real, backup)
            say(f"backup: .claude/{backup.name}")
            shutil.copymode(real, tmp)
        os.replace(tmp, real)

# 6. Git pre-push hook.
def git(*arguments: str) -> str | None:
    found = subprocess.run(["git", "-C", str(project), *arguments], capture_output=True, text=True)
    return found.stdout.strip() if found.returncode == 0 else None


def install_pre_push() -> None:
    top, hooks_dir, common = git("rev-parse", "--show-toplevel"), git("rev-parse", "--git-path", "hooks"), git("rev-parse", "--git-common-dir")
    if top is None or hooks_dir is None or common is None:
        say("git hook skipped: the project is not a git repository")
        return
    scan = target / "prepush-secret-scan.sh"
    pre_push = (project / hooks_dir).resolve() / "pre-push"
    inside = [Path(top).resolve(), (project / common).resolve()]
    if not any(root in pre_push.parents for root in inside):
        say(f"git hook skipped: core.hooksPath points outside this repository ({pre_push.parent}), "
            f"it is shared with other projects. Call the scan yourself: {scan}")
        return
    if pre_push.exists():
        if "prepush-secret-scan.sh" in pre_push.read_text(encoding="utf-8", errors="replace"):
            say("git pre-push: already installed")
        else:
            say(f"git pre-push exists, left as is. Add the scan to {pre_push} yourself (it reads stdin): {scan}")
        return
    # The project may be a subdirectory of the repository; a worktree may lack the files.
    relative = scan.relative_to(Path(top).resolve()).as_posix()
    body = ("#!/usr/bin/env bash\n"
            f"scan=\"$(git rev-parse --show-toplevel)\"/{shlex.quote(relative)}\n"
            f"[[ -f \"$scan\" ]] || scan={shlex.quote(str(scan))}\n"
            "[[ -f \"$scan\" ]] || { echo \"pre-push: secret scan not found, this push is NOT scanned\" >&2; exit 0; }\n"
            "exec bash \"$scan\"\n")
    say(f"install git pre-push: {pre_push}")
    if not args.dry_run:
        pre_push.parent.mkdir(parents=True, exist_ok=True)
        pre_push.write_text(body, encoding="utf-8")
        pre_push.chmod(0o755)


if args.git_hook:
    try:
        install_pre_push()
    except (OSError, ValueError) as error:
        say(f"git hook NOT installed ({error}); everything else is in place")

say(f"done: {copied} files to copy or update" if args.dry_run else f"done: {copied} files copied or updated")
PY
