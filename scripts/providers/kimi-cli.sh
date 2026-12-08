#!/bin/bash
# ABOUTME: Queries the Kimi Code CLI in headless mode using subscription auth
# ABOUTME: Availability is gated on the kimi binary being on PATH, not an API key

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/verbosity.sh"
source "$SCRIPT_DIR/../lib/deadline.sh"
source "$SCRIPT_DIR/../lib/cli-stderr.sh"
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

if ! command -v kimi >/dev/null 2>&1; then
    echo "Error: kimi CLI not found on PATH" >&2
    exit 1
fi

SYSTEM="${VERBOSITY_PREFIX:+$VERBOSITY_PREFIX }$BASE_SYSTEM_PROMPT"
FULL_PROMPT="${SYSTEM}

${PROMPT}"

# --output-format stream-json, not the default text: the text renderer prefixes
# every line with "• ", interleaves the model's visible reasoning with the
# answer, and appends a "To resume this session: …" footer. All three would end
# up quoted verbatim in the council's synthesis. The JSONL stream separates them
# cleanly — role "assistant" is the answer, role "meta" is the session hint.
# Restrict the agent to no tools at all. This matters more here than for the
# other CLIs: `kimi -p` runs under the auto permission policy, so every tool
# call — file writes, shell — is approved with no prompt. codex merely
# inherited whatever ~/.codex/config.toml defaulted to; this grants execution
# unconditionally, on a prompt that can carry --file contents or, in debate
# mode, another provider's answer. Same intent as codex's -s read-only and
# grok-cli's --sandbox read-only.
#
# --agent-file rather than --plan: kimi's read-only plan mode is the obvious
# candidate but the CLI rejects it outright here — "error: Cannot combine
# --prompt with --plan" (verified against kimi-code 0.31.1). An agent file is
# the mechanism that does compose with -p, and its tools/disallowedTools are
# enforced before execution rather than only shaping what the model is offered.
AGENT_FILE="$SCRIPT_DIR/../../prompts/kimi-cli-agent.md"
ARGS=(--output-format stream-json)
# -m only on an explicit override, so an unset KIMI_CLI_MODEL defers to the
# CLI's own default_model in config.toml (mirrors codex.sh and grok-cli.sh).
[[ -n "${KIMI_CLI_MODEL:-}" ]] && ARGS+=(-m "$KIMI_CLI_MODEL")
# The agent file is the whole system prompt, so no AGENTS.md, skill or
# directory listing reaches it; the scratch working directory
# (lib/seat-isolation.sh) still keeps a project's .mcp.json servers from
# starting. The hooks in the user's config.toml (in KIMI_CODE_HOME, else
# ~/.kimi-code) still run: that file also holds the login, so the seat's kimi
# home links to it (below).

# USER_KIMI_HOME is resolved before the seat changes directory, so a relative
# KIMI_CODE_HOME still names the user's kimi home. A Windows drive path (C:\ or
# C:/) is absolute too.
USER_KIMI_HOME="${KIMI_CODE_HOME:-$HOME/.kimi-code}"
if [[ "$USER_KIMI_HOME" != /* && ! "$USER_KIMI_HOME" =~ ^[A-Za-z]:[\\/] ]]; then
    USER_KIMI_HOME="$(pwd -P)/$USER_KIMI_HOME"
fi
seat_enter_scratch || exit 1

# Bound the CLI the way API providers are bounded by curl --max-time:
# run_with_deadline ends it after COUNCIL_TIMEOUT seconds, surfacing as exit
# 143 (128 + SIGTERM).
# One attempt, where the API providers retry — see COUNCIL_CLI_TIMEOUT in
# docs/ARCHITECTURE.md for why the two defaults differ.
COUNCIL_TIMEOUT="${COUNCIL_TIMEOUT:-${COUNCIL_CLI_TIMEOUT:-1200}}"

ERR_TMP=$(mktemp "${TMPDIR:-/tmp}/council-kimi-cli-err.XXXXXX")
OUT_TMP=$(mktemp "${TMPDIR:-/tmp}/council-kimi-cli-out.XXXXXX")
SPILL_DIR=""
RUN_KIMI_HOME=""
trap 'rm -rf "$ERR_TMP" "$OUT_TMP" ${SPILL_DIR:+"$SPILL_DIR"} ${RUN_KIMI_HOME:+"$RUN_KIMI_HOME"}' EXIT

# kimi saves every run as a session in its home, the prompt in
# sessions/wd_<dir>_<hash>/session_<id>/agents/main/wire.jsonl, and has no
# command to delete one (kimi 2.9.0), so each council question and its --file
# text would stay on disk. The seat runs kimi under a KIMI_CODE_HOME of its own
# for this run, removed with it, that links only what carries the user's login
# and identity: config.toml (the provider and the hooks), credentials (the
# OAuth tokens kimi refreshes in place, so a refresh lands in the user's
# login), device_id and region. rm -rf removes the links, never their targets.
# On Windows a link can come out as a copy, which would strand a refreshed
# token in the copy, so there kimi keeps the user's home and its sessions.
if [[ "$(seat_platform)" != windows ]]; then
    RUN_KIMI_HOME=$(mktemp -d "${TMPDIR:-/tmp}/council-kimi-home.XXXXXX")
    for entry in config.toml credentials device_id region; do
        [[ -e "$USER_KIMI_HOME/$entry" ]] || continue
        if ! ln -s "$USER_KIMI_HOME/$entry" "$RUN_KIMI_HOME/$entry"; then
            echo "Error: could not link $USER_KIMI_HOME/$entry into the seat's kimi home $RUN_KIMI_HOME" >&2
            exit 1
        fi
    done
    export KIMI_CODE_HOME="$RUN_KIMI_HOME"
elif [[ -n "${KIMI_CODE_HOME:-}" ]]; then
    export KIMI_CODE_HOME="$USER_KIMI_HOME"
fi

# kimi takes its prompt only as the value of -p: it reads no stdin and has no
# prompt-file flag (`kimi -p -` answers the literal "-"). That puts the whole
# prompt on the command line, which Linux caps at 128 KiB per argument and
# Windows at 32k in all, so a --file-sized prompt would fail exec before kimi
# ever started. Past COUNCIL_ARGV_LIMIT the question goes instead into the body
# of a per-run copy of the agent file, which keeps its tools: [] header; -p then
# carries only the council's own instructions and a pointer to it. A file kimi
# reads with its Read tool would not do: Read opens any path, and --add-dir does
# not confine it, so the question could steer the seat into the user's files.
ARGV_LIMIT="${COUNCIL_ARGV_LIMIT:-24000}"
# A character count invites values like "24k", which `-gt` cannot compare: that
# would put the whole prompt back on argv with nothing on stderr to say so.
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
    SPILL_DIR=$(mktemp -d "${TMPDIR:-/tmp}/council-kimi.XXXXXX")
    SPILL_AGENT="$SPILL_DIR/council-kimi-agent.md"
    # Only the question goes to the file; the system prompt and the verbosity
    # directive stay on argv, so the file adds exactly the untrusted half.
    # kimi renders an agent file's body as a template: ${cwd}, ${os} and its
    # other known names are replaced, ${agents_md} and ${skills} among them,
    # with no escape syntax. A zero-width space after every $ keeps a question's
    # own ${...} literal; it comes out of the answer again below. sed runs
    # byte-wise so a question that is not valid UTF-8 passes through unchanged.
    ZWSP=$(printf '\342\200\213')
    {
        cat "$AGENT_FILE"
        printf '\n%s\n\n---\n\n' \
            "The question is too long for the prompt, so it follows here, after the line. Answer it."
        printf '%s' "$PROMPT" | LC_ALL=C sed "s/[\$][{]/\$${ZWSP}{/g"
    } > "$SPILL_AGENT"
    AGENT_FILE="$SPILL_AGENT"
    PROMPT_ARG="${SYSTEM}

${MATERIAL_GUARD}

The question is at the end of your instructions, after the line. Answer it
directly, without pausing to confirm."
fi
ARGS+=(-p "$PROMPT_ARG" --agent-file "$AGENT_FILE")

if run_with_deadline "$COUNCIL_TIMEOUT" kimi "${ARGS[@]}" >"$OUT_TMP" 2>"$ERR_TMP"; then rc=0; else rc=$?; fi
if [[ $rc -eq 0 ]]; then
    # Concatenate every assistant chunk; a long answer may arrive in several.
    # Read line by line (-nR + inputs) rather than slurping: `jq -s` parses the
    # whole stream as one value sequence, so a single unstructured line — an
    # upgrade notice, a warning — aborts the parse and discards a complete
    # answer. `fromjson?` drops what won't parse and keeps the rest.
    #
    # Two shapes beyond the plain string chunk have to be handled, because both
    # fail silently: content may arrive as a [{type,text}] array, and adding an
    # array to a string is a jq type error that the `|| true` below swallows
    # into "no content"; and an assistant message carrying tool_calls narrates
    # the call rather than answering, so its text would otherwise be spliced
    # into the synthesis — the very interleaving reading stream-json avoids.
    RESPONSE=$(jq -rnR '
        [ inputs
          | fromjson?
          | select(type == "object" and .role == "assistant" and (has("tool_calls") | not))
          | .content
          | if   type == "array"  then map(select(.type == "text") | .text // empty) | join("")
            elif type == "string" then .
            else empty end
        ] | join("")' "$OUT_TMP" 2>/dev/null || true)
    if [[ ! "$RESPONSE" =~ [^[:space:]] ]]; then
        echo "Error from kimi CLI: no assistant content in response" >&2
        exit 1
    fi
    # An answer that quotes the escaped question carries the zero-width space
    # too; code copied from the answer must not. A $, zero-width space, { that
    # the question already held comes back as ${ as well: telling the two apart
    # would take a second escape for a sequence nobody types.
    if [[ -n "$SPILL_DIR" ]]; then
        RESPONSE=$(printf '%s\n' "$RESPONSE" | LC_ALL=C sed "s/[\$]${ZWSP}[{]/\${/g")
    fi
    echo "$RESPONSE"
else
    cli_failure_message "kimi" "$rc" "$COUNCIL_TIMEOUT" "$ERR_TMP" >&2
    exit 1
fi
