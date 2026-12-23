#!/usr/bin/env bash
# prepush-secret-scan.sh – blocks "git push" when the pushed commits add a secret.
#
# Event:  git hook "pre-push" (not a Claude Code hook: it also stops a human).
#         Install: install.sh --git-hook
# Input:  git pre-push protocol on stdin: <local_ref> <local_sha> <remote_ref> <remote_sha>
# Exit:   0 = push allowed, 1 = secrets found, push blocked.
# Env:    SECRET_SCAN_DISABLED=1  pass-through.
#         SECRET_SCAN_PATHS       space-separated git pathspecs (default ".").
#         SECRET_SCAN_FILTER      path to redact-secrets.py.
# Needs:  bash, git, awk, python3.
#
# Defense-in-depth net: every commit of the push is scanned, so a secret added
# in one commit and removed in the next is still caught.

set -uo pipefail

FILTER="${SECRET_SCAN_FILTER:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/redact-secrets.py}"

if [[ "${SECRET_SCAN_DISABLED:-0}" == "1" ]]; then
    exit 0
fi
if [[ ! -f "$FILTER" ]]; then
    echo "prepush-secret-scan: filter not found at $FILTER, allowing push" >&2
    exit 0
fi

read -r -a SCAN_PATHS <<< "${SECRET_SCAN_PATHS:-.}"
ZERO='^0+$'

# Added lines of every commit in the range.
added_lines() {
    git log -p -m --no-color --no-ext-diff --no-textconv --pretty=format: --unified=0 "$@" -- "${SCAN_PATHS[@]}" \
        < /dev/null 2>/dev/null \
        | awk '/^\+\+\+ (b\/|\/dev\/null)/ {next} /^\+/ {print substr($0, 2)}'
}

BAD=0
while read -r local_ref local_sha remote_ref remote_sha; do
    # A deleted branch pushes nothing.
    [[ -z "$local_sha" || "$local_sha" =~ $ZERO ]] && continue
    if [[ -n "$remote_sha" && ! "$remote_sha" =~ $ZERO ]] && git cat-file -e "$remote_sha^{commit}" 2>/dev/null < /dev/null; then
        added="$(added_lines "$remote_sha..$local_sha")"
    else
        # New branch, or the remote commit is unknown here: everything no remote has yet.
        added="$(added_lines "$local_sha" --not --remotes)"
    fi
    [[ -z "$added" ]] && continue
    hits="$(printf '%s' "$added" | python3 "$FILTER" --scan-only 2>/dev/null)"
    if [[ -n "$hits" ]]; then
        echo "prepush-secret-scan: BLOCKED, secrets found in the commits of $local_ref" >&2
        echo "  kinds: $hits" >&2
        echo "  Remove the secret from the history (not only from the last commit) and rotate it." >&2
        BAD=1
    fi
done

[[ "$BAD" == "0" ]] || exit 1
exit 0
