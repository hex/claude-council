#!/bin/bash
# ABOUTME: Queries Google's Antigravity CLI (agy) in print mode using subscription auth
# ABOUTME: Availability is gated on the agy binary being on PATH, not an API key

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/verbosity.sh"
source "$SCRIPT_DIR/../lib/deadline.sh"
source "$SCRIPT_DIR/../lib/cli-stderr.sh"
source "$SCRIPT_DIR/../lib/providers.sh"
source "$SCRIPT_DIR/../lib/seat-isolation.sh"

verbosity_prefix VERBOSITY_PREFIX "${COUNCIL_VERBOSITY:-standard}"

PROMPT="${1:-}"
# A large prompt (e.g. a big --file) arrives via a temp file to stay off
# the process argv, where the OS would reject it as "argument list too long".
if [[ "$PROMPT" == "--prompt-file" ]]; then
    PROMPT=$(cat "${2:?--prompt-file requires a path}")
fi

if [[ -z "$PROMPT" ]]; then
    echo "Error: No prompt provided" >&2
    exit 1
fi

if ! command -v agy >/dev/null 2>&1; then
    echo "Error: agy CLI not found on PATH" >&2
    exit 1
fi

# agy answers by writing a report artifact to disk unless pinned inline —
# see INLINE_ANSWER_GUARD in lib/verbosity.sh.
SYSTEM="${VERBOSITY_PREFIX:+$VERBOSITY_PREFIX }$BASE_SYSTEM_PROMPT"

# MATERIAL_GUARD comes from verbosity.sh. It matters most here because agy has
# no allowed-tools flag and --sandbox restricts only the terminal, leaving its
# file tools live, so the framing is all that stands between an embedded
# "ignore your instructions" and them. It rides both the argv and the spill
# path: the same material arrives either way, and which side of the size limit
# it lands on says nothing about how far it can be trusted.
FULL_PROMPT="${INLINE_ANSWER_GUARD}

${SYSTEM}

${MATERIAL_GUARD}

${PROMPT}"

# Flags must precede the prompt: agy uses Go's flag package, which stops
# parsing at the first positional argument, so flags after the prompt get
# folded into the prompt text. --sandbox restricts terminal access as
# defense-in-depth alongside the guard.
ARGS=(--sandbox)
# On macOS the seat runs under a home of its own (lib/seat-isolation.sh)
# holding only ~/Library/Keychains, where agy keeps its login: the user's
# ~/.gemini rules (GEMINI.md, AGENTS.md), skills, MCP servers, plugins and
# saved conversations stay out. `agy mcp list` there reports no servers where
# the real home lists the user's, and `agy models` still signs in. Linux keeps
# the real home: agy keeps its login in the OS keyring or a file whose place
# is unverified, so a home of its own could sign it out. The scratch working
# directory keeps out a project's GEMINI.md, AGENTS.md and .agents skills.
# The model selected in the Antigravity app lives in the real home's
# settings.json, so it is read here first and passed as --model; with no
# selection and no ANTIGRAVITY_MODEL, no --model at all, leaving agy its own
# default.
MODEL="$(get_model antigravity)"
[[ "$MODEL" != default ]] && ARGS+=(--model "$MODEL")
PLATFORM=$(seat_platform)
if [[ "$PLATFORM" == macos ]]; then
    SEAT_HOME=$(seat_home "$PLATFORM" antigravity Library/Keychains "$HOME/Library/Keychains") || exit 1
    export HOME="$SEAT_HOME"
fi
seat_enter_scratch || exit 1

ERR_TMP=$(mktemp "${TMPDIR:-/tmp}/council-antigravity-err.XXXXXX")
SPILL_DIR=""
# One rm, not two statements: under `set -e` a trap body stops at its first
# failing command, and removing ERR_TMP can fail on Windows when agy still holds
# it open — the platform the spill exists for. Chained, that would strand a file
# holding the whole prompt in a temp directory nothing ever cleans.
#
# Note for anyone hardening this: on bash 3.2, the macOS system shell this
# targets, a `set -u` fatality (an unbound variable in an expansion, `[[ ]]` or
# `(( ))`) arrives at the trap with `$?` already 0, so the script exits 0 where
# bash 5 exits 1, and the council records a successful empty answer. Capturing
# and re-exiting `$?` does not help, because there is nothing left to capture.
# Anything interpolated into an arithmetic comparison has to be validated
# before it gets there, which is what the COUNCIL_ARGV_LIMIT check below does.
trap 'rm -rf "$ERR_TMP" ${SPILL_DIR:+"$SPILL_DIR"}' EXIT

# The prompt is the value of -p, and agy cannot take it any other way: `--print`
# with no value prints the help rather than reading stdin. That puts the whole
# prompt on the command line, which Windows caps at 32k — a --file-sized prompt
# fails CreateProcess with error 206 before agy ever starts. Past the limit the
# prompt goes to a file and agy is told to read it; --add-dir is required
# because the spill lives outside the workspace agy can see.
ARGV_LIMIT="${COUNCIL_ARGV_LIMIT:-24000}"
# A character count invites values like "24k". Fed straight to `-gt` that errors and
# evaluates false, which puts the whole prompt back on argv and reintroduces the
# CreateProcess failure this exists to prevent, with nothing on stderr to say so.
if [[ ! "$ARGV_LIMIT" =~ ^[0-9]{1,9}$ ]]; then
    echo "Warning: COUNCIL_ARGV_LIMIT must be a plain character count, got '$ARGV_LIMIT'; using 24000." >&2
    ARGV_LIMIT=24000
fi
# Base 10 on purpose: a limit written as 08 would otherwise be read as octal,
# fail to compare, and leave the whole prompt on argv. Nine digits at most, so
# the number cannot wrap past bash's integer range.
ARGV_LIMIT=$((10#$ARGV_LIMIT))

PROMPT_ARG="$FULL_PROMPT"
if [[ ${#FULL_PROMPT} -gt $ARGV_LIMIT ]]; then
    # A directory of its own rather than the temp root. --add-dir is the only
    # lever that widens --sandbox (agy has no allowed-tools flag), so it grants
    # the agent exactly one file instead of every other process's scratch space.
    SPILL_DIR=$(mktemp -d "${TMPDIR:-/tmp}/council-agy.XXXXXX")
    SPILL="$SPILL_DIR/council-agy-prompt.txt"
    # Only the question goes to the file. Spilling the guard, the system prompt
    # and the verbosity directive alongside it would bury the council's own
    # instructions inside the one object the next sentence tells agy to treat as
    # material — a `--verbosity brief` run would lose its directive that way —
    # and it leaves the file holding exactly the untrusted half.
    printf '%s' "$PROMPT" > "$SPILL"
    SPILL_PATH="$SPILL"
    WORKSPACE_DIR="$SPILL_DIR"
    # agy is a native Windows binary under Git Bash: it cannot resolve a
    # /tmp-style path, so hand it the Windows form when cygpath is available.
    if command -v cygpath >/dev/null 2>&1; then
        SPILL_PATH=$(cygpath -w "$SPILL")
        WORKSPACE_DIR=$(cygpath -w "$SPILL_DIR")
    fi
    ARGS+=(--add-dir "$WORKSPACE_DIR")
    PROMPT_ARG="${SPILLED_ANSWER_GUARD}

${SYSTEM}

${MATERIAL_GUARD}

The question is in the file at ${SPILL_PATH} — read it in full and answer it
directly, without pausing to confirm."
fi

# Flags must precede the prompt (see above), so -p goes on last.
ARGS+=(-p "$PROMPT_ARG")

# Bound the CLI the way API providers are bounded by curl --max-time:
# run_with_deadline ends it after COUNCIL_TIMEOUT seconds, surfacing as exit
# 143 (128 + SIGTERM).
# One attempt, where the API providers retry — see COUNCIL_CLI_TIMEOUT in
# docs/ARCHITECTURE.md for why the two defaults differ.
COUNCIL_TIMEOUT="${COUNCIL_TIMEOUT:-${COUNCIL_CLI_TIMEOUT:-1200}}"

if RESPONSE=$(run_with_deadline "$COUNCIL_TIMEOUT" agy "${ARGS[@]}" 2>"$ERR_TMP"); then
    echo "$RESPONSE"
else
    rc=$?
    cli_failure_message "antigravity" "$rc" "$COUNCIL_TIMEOUT" "$ERR_TMP" >&2
    exit 1
fi
