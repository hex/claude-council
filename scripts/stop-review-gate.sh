#!/bin/bash
# ABOUTME: Opt-in Stop hook asking a council provider to review the uncommitted diff
# ABOUTME: Emits {"decision":"block"} only when enabled, loop-guarded, and the reviewer says BLOCK

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/count.sh"

# jq drives config and event parsing; without it the gate can't function, so
# fail open (allow the stop) rather than trap the user at every turn end.
command -v jq >/dev/null 2>&1 || exit 0

EVENT=$(cat)

# Off unless the project explicitly opts in. A malformed config reads as
# disabled - the gate fails open by design.
CONFIG=".claude/council-stop-gate.json"
[[ -f "$CONFIG" ]] || exit 0
# tr strips the \r jq's Windows build appends to piped stdout: read keeps it
# on the last field, and "1\r" is not a number max_iterations can compare to.
ENABLED="" PROVIDER="" MAX_ITER=""
IFS=$'\t' read -r ENABLED PROVIDER MAX_ITER < <(
    jq -r '[(.enabled // false), (.provider // "codex"), (.max_iterations // 1)] | @tsv' "$CONFIG" 2>/dev/null | tr -d '\r'
) || true
[[ "$ENABLED" == "true" ]] || exit 0
# The config sits in the project, so a cloned repository chooses max_iterations;
# anything but plain digits is a malformed config.
MAX_ITER=$(whole_number "$MAX_ITER") || exit 0

# The provider name is interpolated into a script path and then executed, so
# constrain it to the known set — a config value like "../../evil" must never
# select an arbitrary script. Unknown provider -> fail open.
source "${SCRIPT_DIR}/lib/providers.sh"
provider_allowlisted "$PROVIDER" || exit 0

# Guard 1: never re-gate a continuation already triggered by a stop hook
SESSION_ID=""
IFS=$'\t' read -r ACTIVE SESSION_ID < <(
    echo "$EVENT" | jq -r '[(.stop_hook_active // false), (.session_id // "unknown")] | @tsv' | tr -d '\r'
) || true
[[ "$ACTIVE" == "true" ]] && exit 0
[[ -n "$SESSION_ID" ]] || SESSION_ID=unknown

# Guard 2: hard cap on blocks per session, persisted in the job state dir
source "${SCRIPT_DIR}/lib/jobs.sh"
COUNTER="$(jobs_state_dir)/stop-gate-${SESSION_ID}.count"
COUNT=0
if [[ -f "$COUNTER" ]]; then
    COUNT=$(whole_number "$(cat "$COUNTER")") || exit 0
fi
if (( COUNT >= MAX_ITER )); then
    exit 0
fi

# Nothing to review on a clean tree
DIFF=$(git diff HEAD 2>/dev/null || true)
[[ -z "$DIFF" ]] && exit 0

PROVIDER_SCRIPT="${SCRIPT_DIR}/providers/${PROVIDER}.sh"

source "${SCRIPT_DIR}/lib/prompts.sh"
TEMPLATE=$(load_prompt_template stop-review-gate)
PROMPT=$(interpolate_template "$TEMPLATE" "DIFF=$DIFF")

# Cap the reviewer under the 120s Stop-hook budget (hooks/hooks.json) so a slow
# provider fails open — allowing the stop — instead of being killed mid-review
# by the harness and stalling every turn end for the full budget.
: "${COUNCIL_TIMEOUT:=300}"
COUNCIL_TIMEOUT=$(whole_number "$COUNCIL_TIMEOUT") || exit 0
if (( COUNCIL_TIMEOUT > 90 )); then COUNCIL_TIMEOUT=90; fi
export COUNCIL_TIMEOUT

# A reviewer failure must never trap the user at the stop
REVIEW=$( ( provider_env_scrub "$PROVIDER"; exec bash "$PROVIDER_SCRIPT" "$PROMPT" ) 2>/dev/null) || exit 0

# Verdict contract: the reply's very first characters decide
if [[ "$REVIEW" == BLOCK:* ]]; then
    echo $((COUNT + 1)) > "$COUNTER"
    # Sliced in the shell: a review longer than a pipe holds would kill an
    # `echo | head` with SIGPIPE, and under pipefail the gate would exit
    # without its verdict.
    REASON="${REVIEW:0:1500}"
    jq -n --arg r "Council stop-gate reviewer (${PROVIDER}): ${REASON}" \
        '{decision: "block", reason: $r}'
fi

exit 0
