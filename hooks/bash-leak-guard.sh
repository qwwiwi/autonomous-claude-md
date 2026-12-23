#!/usr/bin/env bash
# bash-leak-guard.sh – redacts secrets in Bash output before the model sees it.
#
# Event:  PreToolUse, matcher "Bash".
# Input:  hook JSON on stdin (.tool_input.command).
# Exit:   0 = allow (the command is rewritten through updatedInput, or left as
#         is), 2 = blocked because the filtered command cannot be built.
# Env:    LEAK_GUARD_DISABLED=1  switches the guard off.
# Needs:  bash, jq, python3, mktemp, mkfifo; redact-secrets.py in the same
#         directory. The rewritten command runs in bash or zsh.
#
# Wraps the original Bash command so its combined stdout+stderr is piped
# through redact-secrets.py before reaching the Claude Code transcript.
#
# Note: Claude Code evaluates permission rules against the REWRITTEN command,
# so allow/ask/deny rules written for the original Bash command may stop
# matching. See README.md, «Фильтр секретов и правила разрешений».
#
# Mechanism: emit JSON with hookSpecificOutput.updatedInput.command.
# The runtime replaces tool_input.command with our wrapped version.
# The original command's exit code is preserved via PIPESTATUS[0] (bash) or
# pipestatus[1] (zsh, the default shell of the Bash tool on macOS).
#
# Wrapper form:
#   <open the main-done pipe on fd 9>; { ( eval -- '<command>'
#   ) 9>&-; __lg_rc=$?; <write one byte to fd 9>; exit "$__lg_rc"; } 2>&1 | python3 <filter> --main-done-fd=9; exit <status of the first part>
#
# The command is data. It is passed to `eval` as ONE single-quoted word (every
# `'` in it written as `'\''`), so no text in it can close the group or the
# subshell and run outside the filter. A command with a syntax error fails
# inside `eval`: Bash's error message, which quotes the command, is filtered too.
#
# Main-done signal: out of band. The wrapper makes a FIFO, opens it on fd 9 and
# removes its name; the command runs with fd 9 closed (`9>&-`), the filter
# inherits it. Once the command has finished, the wrapper writes one byte to
# fd 9. When a background process of the command still holds the output pipe
# (`server & echo started`), the filter then lets the shell go and keeps
# filtering detached, so the call returns at once and later output of that
# process is still redacted. Nothing the command prints is read as a signal.
# When the FIFO cannot be made (no writable temp directory), the filter gets no
# descriptor and reads to the end of the output, as it did before.
#
# Cost of wrapping that cannot be removed: the command runs in a subshell, so a
# `cd` inside a compound command does not outlive the call.
#
# Idempotency: a command is «already wrapped» only when it is exactly that
# wrapper from the first character to the last, around one properly quoted
# word. A command that merely mentions redact-secrets.py is wrapped like any other.
#
# Skip-list: a closed list of literal forms; the WHOLE command must be one of them,
# from its first character to its last (no leading or trailing blank, one space
# between words). The test for each form: can Bash print anything except the text
# of the command itself? Left alone:
#   cd /abs/path          one space, an absolute path of [A-Za-z0-9_./-] only
#   true  false  :  exit  exit N
#   unset NAME…  unset -f NAME…  unalias NAME…  unalias -a   (words of [A-Za-z0-9_.-])
# and none of them when its first word is a function exported through the environment.
# Everything else is wrapped, in particular: `cd ~`, `cd ~user`, a bare `cd` and
# `cd -` (they print HOME, a home directory or OLDPWD), a relative `cd` (CDPATH
# makes it print the directory it found), a quoted path, `pwd` (it prints the
# directory), `NAME=value` and `export …` (an integer variable such as RANDOM or
# OPTIND evaluates its value as arithmetic and Bash quotes the value of the
# variable named there), `alias`, `source`, `.`, and any command with `~`, a quote,
# a backslash, `$`, a glob or a second command.
#
# Failure behaviour: input that cannot be read and a filter that is not
# deployed pass the command through unchanged; a wrapper that cannot be emitted
# blocks the command (exit 2).
#
# Reference:
#   PreToolUse hookSpecificOutput.updatedInput is the documented mechanism
#   for tool input mutation (PostToolUse cannot mutate tool_response).

set -euo pipefail

if [[ "${LEAK_GUARD_DISABLED:-0}" == "1" ]]; then
    exit 0
fi

# Text reaches jq and bash through a redirection, never as an argument: one
# argument is limited to 128 KiB, and a longer command used to end this hook
# with «Argument list too long», a non-blocking error that left it unfiltered.
INPUT="$(cat)"
CMD="$(jq -r '.tool_input.command // ""' 2>/dev/null < <(printf '%s' "$INPUT") || true)"

if [[ -z "$CMD" ]]; then
    exit 0
fi

# The skip-list is an allowlist: the whole command must be one of the literal forms
# below. Each form is anchored at both ends and made of a closed set of characters,
# so nothing that starts an expansion, a redirection or a second command (`~`, `$`,
# a quote, a backslash, a backtick, `;`, `&`, `|`, a newline, `<`, `>`, a parenthesis,
# a bracket, a brace, `*`, `?`, `#`, `!`) can be part of an exempt command. What Bash
# can print for such a command is its own text only:
#   cd /abs/path   the path in «No such file or directory». Not exempt: `cd ~`,
#                  `cd ~user`, a bare `cd` (HOME), `cd -` (OLDPWD; it also prints the
#                  directory on success), a relative path (CDPATH makes cd print the
#                  directory it found).
#   exit N         nothing. `exit ~` prints HOME in «numeric argument required».
#   unset, unalias the names in «not found» / «not a valid identifier». `unalias ~`
#                  prints HOME.
# Not on the list at all: `pwd` (it prints the directory) and `NAME=value` /
# `export NAME=value` (RANDOM, OPTIND, SRANDOM, HISTCMD and other integer variables
# evaluate the value as arithmetic: `RANDOM=NAME` prints the value of NAME in the
# error message). Shell variables do not outlive a call anyway; only the directory does.
is_literal_exempt() {
    # Byte-wise matching: `[A-Z]` must not follow the collation of the session's locale.
    local LC_ALL=C
    local safe_path='^cd /[A-Za-z0-9_./-]*$'
    local safe_exit='^exit( [0-9]+)?$'
    local safe_names='^(unset|unalias)( [A-Za-z0-9_.-]+)+$'
    # A function of that name replaces the builtin and prints what it likes. One exported
    # through the environment is visible here; one that only the session's own shell
    # defines (profile, shell snapshot) is not.
    if declare -F -- "${1%% *}" > /dev/null; then
        return 1
    fi
    case "$1" in
        true|false|:) return 0 ;;
    esac
    [[ "$1" =~ $safe_path || "$1" =~ $safe_exit || "$1" =~ $safe_names ]]
}

if is_literal_exempt "$CMD"; then
    exit 0
fi

FILTER="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/redact-secrets.py"
if [[ ! -f "$FILTER" ]] || ! command -v python3 >/dev/null 2>&1; then
    # Filter not deployed — fail open (do not block the user's command).
    exit 0
fi

# %q keeps a project path with spaces or quotes one word.
printf -v FILTER_Q '%q' "$FILTER"
# `$` stays literal text in both parts: it is expanded when the wrapped command runs.
# shellcheck disable=SC2016
WRAP_PREFIX='__lg_ok=; __lg_c=$(mktemp -u 2>/dev/null) && mkfifo -m 600 "$__lg_c" 2>/dev/null && exec 9<>"$__lg_c" && __lg_ok=1; rm -f "$__lg_c" 2>/dev/null; { ( eval -- '
# shellcheck disable=SC2016
WRAP_SUFFIX=$'\n'') 9>&-; __lg_rc=$?; [[ -z "$__lg_ok" ]] || printf . >&9; exit "$__lg_rc"; } 2>&1 | python3 '"$FILTER_Q"' ${__lg_ok:+--main-done-fd=9}; exit ${PIPESTATUS[0]:-${pipestatus[1]}}'

# The filter is deployed, so from here on the command either runs wrapped or
# does not run: an error while emitting the rewrite must not let it through.
#
# jq builds the wrapped command. `@sh` turns the original command into one
# single-quoted word, so it is data for `eval` and cannot end the wrapper.
#
# Idempotency: do not double-wrap. A command is «already wrapped» only when it
# is exactly prefix + one single-quoted word + suffix, and that word is what
# `@sh` gives for the text it quotes. Look-alikes such as
# `<prefix>'a'; leak; eval -- 'b'<suffix>` fail the last check. Any doubt means
# «not wrapped», so the command gets the filter (an earlier wrapper form is
# simply wrapped once more).
# updatedInput replaces the whole tool input, so every other field (timeout,
# run_in_background, description) is carried over.
OUTPUT="$(jq -Rs --arg pre "$WRAP_PREFIX" --arg suf "$WRAP_SUFFIX" --arg q "'" \
    --slurpfile ti <(jq -c '.tool_input // {}' < <(printf '%s' "$INPUT")) '
    . as $cmd
    | ($pre | length) as $p
    | ($suf | length) as $s
    | ($cmd | length) as $n
    | if $n >= $p + $s + 2 and ($cmd | startswith($pre)) and ($cmd | endswith($suf))
         and ($cmd[$p:$n - $s] as $word
              | ($word | startswith($q)) and ($word | endswith($q))
                and (($word[1:-1] | split($q + "\\" + $q + $q) | join($q) | @sh) == $word))
      then "already-wrapped"
      else {
          hookSpecificOutput: {
              hookEventName: "PreToolUse",
              updatedInput: ($ti[0] + { command: ($pre + ($cmd | @sh) + $suf) })
          }
      }
      end
' 2>/dev/null < <(printf '%s' "$CMD") || true)"

if [[ -z "$OUTPUT" ]]; then
    echo "bash-leak-guard: cannot build the filtered command, so it is blocked instead of running unfiltered." \
         "Check jq; the owner can switch the guard off with LEAK_GUARD_DISABLED=1 (session restart)." >&2
    exit 2
fi

if [[ "$OUTPUT" == '"already-wrapped"' ]]; then
    exit 0
fi

printf '%s\n' "$OUTPUT"
exit 0
