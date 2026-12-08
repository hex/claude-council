#!/bin/bash
# ABOUTME: Queries the OpenAI Codex CLI in headless mode using subscription auth
# ABOUTME: Availability is gated on the codex binary being on PATH, not an API key

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/verbosity.sh"
source "$SCRIPT_DIR/../lib/deadline.sh"
source "$SCRIPT_DIR/../lib/cli-stderr.sh"
source "$SCRIPT_DIR/../lib/providers.sh"
source "$SCRIPT_DIR/../lib/codex-home.sh"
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

if ! command -v codex >/dev/null 2>&1; then
    echo "Error: codex CLI not found on PATH" >&2
    exit 1
fi

SYSTEM="${VERBOSITY_PREFIX:+$VERBOSITY_PREFIX }$BASE_SYSTEM_PROMPT"
FULL_PROMPT="${SYSTEM}

${PROMPT}"

# CODEX_TOOLS_OFF (lib/codex-home.sh): the read-only sandbox still lets some
# tools read any file or reach the web, so those tools are switched off.
# --skip-git-repo-check: codex refuses to run from non-trusted dirs as a
# safety guard for interactive sessions; for headless `exec` we only read
# stdout, so the check is pure friction.
# -s read-only: the council only reads stdout, so pin a read-only sandbox
# rather than inherit a permissive ~/.codex/config.toml default — a defense
# against model-generated shell from an adversarial prompt (mirrors agy's
# --sandbox guard).
ARGS=(exec --skip-git-repo-check -s read-only "${CODEX_TOOLS_OFF[@]}")
# -m only on an explicit override: a pinned id would override the model the
# user configured in ~/.codex/config.toml, so an unset CODEX_MODEL defers to
# the CLI's own resolution (mirrors grok-cli.sh).
[[ -n "${CODEX_MODEL:-}" ]] && ARGS+=(-m "$CODEX_MODEL")
# A final - reads the prompt from stdin, which keeps it off argv: Linux caps one
# argument at 128 KiB, and a --file-sized prompt would fail exec before codex
# ever started.
ARGS+=(-)

# Bound the CLI the way API providers are bounded by curl --max-time:
# run_with_deadline ends it after COUNCIL_TIMEOUT seconds, surfacing as exit
# 143 (128 + SIGTERM).
# One attempt, where the API providers retry — see COUNCIL_CLI_TIMEOUT in
# docs/ARCHITECTURE.md for why the two defaults differ.
COUNCIL_TIMEOUT="${COUNCIL_TIMEOUT:-${COUNCIL_CLI_TIMEOUT:-1200}}"

# codex runs under a CODEX_HOME of its own (lib/codex-home.sh), so none of
# the user's plugins, hooks, AGENTS.md, skills, memories or MCP servers ride
# along, with their login linked in and their model and effort copied. One
# home per run, removed with it: codex saves each session there, and the
# prompt can carry --file contents. The scratch working directory
# (lib/seat-isolation.sh) keeps a project's AGENTS.md and skills out too.
USER_CODEX_HOME="${CODEX_HOME:-$HOME/.codex}"
ERR_TMP=$(mktemp "${TMPDIR:-/tmp}/council-codex-err.XXXXXX")
SEAT_CODEX_HOME=""
trap 'rm -rf "$ERR_TMP" ${SEAT_CODEX_HOME:+"$SEAT_CODEX_HOME"}' EXIT

# A login in the system keyring cannot follow codex into a home of its own
# (keyring_store says why), so that seat runs under the user's own home, where
# codex reads it, and says so on stderr, which the council shows above the
# answer. Any other missing login is refused below.
if keyring_store "$USER_CODEX_HOME" > /dev/null; then
    echo "note: codex: login is in the system keyring, which a separate CODEX_HOME cannot read; running under your own ${USER_CODEX_HOME} (personal config loads, more tokens). Set cli_auth_credentials_store = \"file\" and run codex login again to isolate this seat." >&2
else
    SEAT_CODEX_HOME=$(mktemp -d "${TMPDIR:-/tmp}/council-codex-home.XXXXXX")
    if ! REASON=$(codex_seat_home "$SEAT_CODEX_HOME" "$USER_CODEX_HOME" "$ERR_TMP" stderr_excerpt); then
        echo "Error: $REASON" >&2
        exit 1
    fi
    export CODEX_HOME="$SEAT_CODEX_HOME"
fi
seat_enter_scratch || exit 1

# The prompt is the whole of codex's stdin, so the caller's stdin never reaches
# the CLI and codex never waits on one left open. A here-string rather than a
# pipe: bash writes it in full before codex starts, so a codex that exits
# without reading it leaves no writer to fail on a broken pipe, which pipefail
# would turn into the seat's failure.
if RESPONSE=$(run_with_deadline "$COUNCIL_TIMEOUT" codex "${ARGS[@]}" 2>"$ERR_TMP" <<< "$FULL_PROMPT"); then
    echo "$RESPONSE"
else
    rc=$?
    cli_failure_message "codex" "$rc" "$COUNCIL_TIMEOUT" "$ERR_TMP" >&2
    exit 1
fi
