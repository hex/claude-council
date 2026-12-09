#!/bin/bash
# ABOUTME: Provider discovery + selection policy shared by query-council.sh
# ABOUTME: Caller must export PROVIDERS_DIR before sourcing for discover_providers

# Discover which provider scripts are available to query.
# API providers are gated on their <NAME>_API_KEY env var; subscription-auth
# CLI providers (codex, antigravity, grok-cli, kimi-cli, cursor-cli) are gated on their binary being on PATH.
discover_providers() {
    local available=()

    for script in "${PROVIDERS_DIR}"/*.sh; do
        [[ -f "$script" ]] || continue
        local name
        name=$(basename "$script" .sh)
        local is_available=false

        case "$name" in
            codex)
                command -v codex >/dev/null 2>&1 && is_available=true
                ;;
            antigravity)
                command -v agy >/dev/null 2>&1 && is_available=true
                ;;
            grok-cli)
                command -v grok >/dev/null 2>&1 && is_available=true
                ;;
            kimi-cli)
                command -v kimi >/dev/null 2>&1 && is_available=true
                ;;
            cursor-cli)
                # cursor-agent, not the bare `agent` the installer also links:
                # the grok CLI ships an `agent` too, so that name proves nothing.
                command -v cursor-agent >/dev/null 2>&1 && is_available=true
                ;;
            claude-cli)
                # Never discovered: claude is on PATH for every user of this
                # plugin, so it is seated only when named in --providers or
                # COUNCIL_PROVIDERS.
                ;;
            copilot-cli)
                # Never discovered: each question bills the Copilot plan, and a
                # copilot on PATH says nothing about wanting that, so it is
                # seated only when named in --providers or COUNCIL_PROVIDERS.
                ;;
            opencode)
                # Never discovered: each question bills whichever provider
                # opencode is logged in to, and an opencode on PATH says
                # nothing about wanting that, so it is seated only when named
                # in --providers or COUNCIL_PROVIDERS.
                ;;
            ollama)
                command -v ollama >/dev/null 2>&1 && is_available=true
                ;;
            openrouter)
                # The one script that can seat more than once. With a roster set,
                # it enlists as openrouter-1..N instead of itself, so each model
                # gets its own header, cache key and role; without one it behaves
                # like any other API seat.
                if api_key_present openrouter; then
                    local seats=() i
                    openrouter_seat_models seats
                    if (( ${#seats[@]} > 0 )); then
                        for ((i = 1; i <= ${#seats[@]}; i++)); do
                            available+=("openrouter-$i")
                        done
                        continue
                    fi
                    is_available=true
                fi
                ;;
            *)
                # API providers gate on <NAME>_API_KEY — the same check
                # api_key_present makes, so there's one definition of it.
                api_key_present "$name" && is_available=true
                ;;
        esac

        if [[ "$is_available" == true ]]; then
            available+=("$name")
        fi
    done

    echo "${available[@]+"${available[@]}"}"
}

# Single source of truth for the API↔CLI shadowing pairs, as "api:cli" tokens.
# Both shadow_origin and api_sibling derive from this list, so they cannot
# drift: adding a pair is a one-line change here that propagates to
# prefer_cli_over_api, the --list-available display, and the CLI→API fallback.
SHADOW_PAIRS="openai:codex gemini:antigravity grok:grok-cli kimi:kimi-cli"

# Returns the CLI provider that shadows the given API provider (empty if none).
shadow_origin() {
    local pair
    for pair in $SHADOW_PAIRS; do
        [[ "${pair%%:*}" == "$1" ]] && { echo "${pair#*:}"; return; }
    done
    echo ""
}

# Reverse of shadow_origin: the API provider a failed CLI provider falls back
# to (empty if none). Derived from the same SHADOW_PAIRS, so it cannot drift
# from shadow_origin.
api_sibling() {
    local pair
    for pair in $SHADOW_PAIRS; do
        [[ "${pair#*:}" == "$1" ]] && { echo "${pair%%:*}"; return; }
    done
    echo ""
}

# Env-var prefix for a provider name: uppercased, with hyphens mapped to
# underscores (grok-cli -> GROK_CLI). A hyphen kept in the name would make
# derived vars like GROK-CLI_MODEL invalid, and expanding an invalid name
# via ${!var} is fatal on bash 5.x.
provider_env_prefix() {
    echo "$1" | tr '[:lower:]-' '[:upper:]_'
}

# Unsets every exported variable a provider has no use for; called in the
# subshell that then execs the provider. A shell that loads every secret at
# start would otherwise hand each provider, and each CLI agent, every other
# vendor's key. What stays: the base a process needs, proxy and CA settings,
# the Windows variables Git Bash's node CLIs need, COUNCIL_*, CLAUDE_PLUGIN_*
# apart from CLAUDE_PLUGIN_OPTION_*, the provider's
# own vendor prefixes and exact names, and any names listed in COUNCIL_PASS_ENV
# (comma-separated). Windows keeps some of these names in mixed case, so the
# match ignores case.
# Usage: provider_env_scrub <provider>
provider_env_scrub() {
    local provider="$1" name prefix keep families pass=",${COUNCIL_PASS_ENV:-},"
    # Names a provider keeps whole, for logins that live outside its prefix.
    local exact=","
    case "$provider" in
        gemini|antigravity)         families="GEMINI_ GOOGLE_ ANTIGRAVITY_" ;;
        openai|codex)               families="OPENAI_ CODEX_" ;;
        grok|grok-cli)              families="GROK_ XAI_" ;;
        kimi|kimi-cli)              families="KIMI_ MOONSHOT_" ;;
        cursor-cli)                 families="CURSOR_" ;;
        # The two variables a setup-token or relocated login authenticates
        # through, by exact name: the driving session exports more under
        # CLAUDE_CODE_ (its session id, its messaging socket and token), and
        # none of that belongs in a seat. ANTHROPIC_API_KEY is dropped too, so
        # the seat runs on the claude.ai login rather than billing the API.
        claude-cli)                 families="CLAUDE_CLI_"
                                    exact=",CLAUDE_CODE_OAUTH_TOKEN,CLAUDE_CONFIG_DIR," ;;
        # The token, the config dirs and the host by exact name, as for
        # claude-cli: the COPILOT_ family also holds COPILOT_ALLOW_ALL, which
        # set to "true" makes the CLI trust the working directory and run its
        # hooks, and COPILOT_MODEL, which get_model never reads. GH_CONFIG_DIR
        # and the two host variables are kept because copilot finds a gh login
        # by running gh, and a relocated or GHE login lives behind them.
        # GH_TOKEN and GITHUB_TOKEN are not passed: copilot reads either ahead
        # of its stored login, and a shell exports them for gh and git, not to
        # choose the account a council question bills.
        copilot-cli)                families="COPILOT_CLI_"
                                    exact=",COPILOT_GITHUB_TOKEN,COPILOT_HOME,COPILOT_GH_HOST,GH_CONFIG_DIR,GH_HOST," ;;
        # No family: every other OPENCODE_ variable is a config or isolation
        # knob the seat sets itself, and an inherited one would undo the blind
        # run (OPENCODE_CONFIG_PROJECT_DISABLE, which the CLI reads ahead of
        # the seat's flag, or an OPENCODE_CONFIG_CONTENT that starts MCP
        # servers). COUNCIL_PASS_ENV still passes any name on purpose.
        # OPENCODE_CONFIG and OPENCODE_CONFIG_DIR stay because get_model reads the
        # user's model through them; the seat and the probe replace both after.
        opencode)                   families=""
                                    exact=",OPENCODE_MODEL,OPENCODE_CONFIG,OPENCODE_CONFIG_DIR," ;;
        openrouter|openrouter-*)    families="OPENROUTER_" ;;
        *)                          families="$(provider_env_prefix "$provider")_" ;;
    esac
    shopt -s nocasematch
    for name in $(compgen -e); do
        keep=0
        case "$name" in
            PATH|HOME|USER|LOGNAME|SHELL|TMPDIR|TERM|COLORTERM|LANG|LANGUAGE|TZ|PWD|SHLVL|PROVIDERS_DIR) keep=1 ;;
            LC_*|XDG_*|COUNCIL_*|CLAUDE_PLUGIN_*) keep=1 ;;
            HTTP_PROXY|HTTPS_PROXY|NO_PROXY|ALL_PROXY|SSL_CERT_FILE|SSL_CERT_DIR|CURL_CA_BUNDLE|REQUESTS_CA_BUNDLE|NODE_EXTRA_CA_CERTS) keep=1 ;;
            SYSTEMROOT|WINDIR|SYSTEMDRIVE|APPDATA|LOCALAPPDATA|USERPROFILE|PROGRAMDATA|PROGRAMFILES|COMMONPROGRAMFILES|PATHEXT|COMSPEC|TEMP|TMP|MSYSTEM|HOMEDRIVE|HOMEPATH|USERNAME|USERDOMAIN|COMPUTERNAME|OS|PROCESSOR_ARCHITECTURE|NUMBER_OF_PROCESSORS) keep=1 ;;
        esac
        for prefix in $families; do
            if [[ "$name" == "$prefix"* ]]; then keep=1; fi
        done
        # A hook gets every stored plugin option here, the API keys among them,
        # so neither CLAUDE_PLUGIN_* above nor a family such as CLAUDE_ keeps one.
        if [[ "$name" == CLAUDE_PLUGIN_OPTION_* ]]; then keep=0; fi
        if [[ "$pass" == *",${name},"* || "$exact" == *",${name},"* ]]; then keep=1; fi
        if (( keep == 0 )); then unset "$name" 2>/dev/null || true; fi
    done
    shopt -u nocasematch
}

# True (exit 0) if the API key env var for an API provider is set. Uses the
# same <NAME>_API_KEY convention discover_providers gates on, so any API
# provider is covered without a per-provider case arm.
api_key_present() {
    local var
    var="$(provider_env_prefix "$1")_API_KEY"
    [[ -n "${!var:-}" ]]
}

# Apply the CLI-prefers-API policy to a list of provider names.
# When a provider's CLI shadow (per shadow_origin) is also in the input,
# drop that API provider. Explicit --providers always wins over this policy.
#
# Args: provider names (one per arg)
# Stdout: filtered names, space-separated, original order preserved
prefer_cli_over_api() {
    # Space-padded set string for bash 3.2 compat (no associative arrays).
    # Padding ensures word-boundary matches (e.g., "ai" won't match in "openai").
    local requested=" $* "
    local p out=() shadow_cli
    for p in "$@"; do
        shadow_cli=$(shadow_origin "$p")
        if [[ -n "$shadow_cli" && "$requested" == *" $shadow_cli "* ]]; then
            continue
        fi
        out+=("$p")
    done
    echo "${out[@]+"${out[@]}"}"
}

# Discovery + policy in one step: the providers a default query would run.
#
# COUNCIL_PROVIDERS pins a standing roster ahead of discovery, which otherwise
# enlists every agent on PATH (ollama in particular joins uninvited once
# installed) with no way to say "these, every time" short of retyping
# --providers. A pinned roster is taken verbatim, like --providers: the
# CLI-prefers-API filter exists to resolve what discovery guessed at, and there
# is nothing to guess when the set was named explicitly.
#
# This lives here rather than at the query call site so that --list-default,
# which promises the providers a default query would actually run, keeps telling
# the truth.
default_provider_set() {
    if [[ -n "${COUNCIL_PROVIDERS:-}" ]]; then
        parse_provider_list "$COUNCIL_PROVIDERS"
        return 0
    fi
    local discovered
    read -ra discovered <<< "$(discover_providers)"
    prefer_cli_over_api "${discovered[@]+"${discovered[@]}"}"
}

# Splits a comma-separated roster into space-separated names, tolerating spaces
# around the commas and dropping empty entries. --providers and COUNCIL_PROVIDERS
# are documented as one mechanism at two precedences, so they share this rather
# than each splitting their own way: a roster pasted into a shell rc is where a
# stray space actually turns up, and an entry of " antigravity" resolves to no
# provider script at all.
#
# Each name leaves here canonical, so the pane, the cache key and every list
# view see one name per seat. The aliases are the table below: names a user
# reaches for by analogy with the other seats (claude-cli, grok-cli, kimi-cli)
# that answer as a seat of another name. A name given twice, directly or by
# alias, keeps its first place only: two seats of one name would share one
# result file and one cache key.
parse_provider_list() {
    local parsed name out=()
    # Space-padded set string for bash 3.2 compat (no associative arrays).
    local seen=" "
    read -ra parsed <<< "${1//,/ }"
    for name in "${parsed[@]+"${parsed[@]}"}"; do
        case "$name" in
            codex-cli) name=codex ;;
        esac
        [[ "$seen" == *" $name "* ]] && continue
        seen+="$name "
        out+=("$name")
    done
    echo "${out[*]+"${out[*]}"}"
}

# Fills the array named by $1 with the roster's model ids, in list order — the
# entries of OPENROUTER_MODELS split the way parse_provider_list splits, without
# a fork. An unset or empty roster fills nothing.
# Empty when OPENROUTER_MODELS is unset — which leaves the single `openrouter`
# seat in place, unchanged.
#
# A router can front many models at once, but the council's unit of identity is
# the seat: one header, one model label, one cache key, one role. So a roster of
# N models is N seats rather than one seat that varies, and `openrouter-N` names
# the Nth. There is no openrouter-N.sh — provider_script_path routes them all
# back to the one script, which reads COUNCIL_SEAT to learn which it is.
openrouter_seat_models() {
    local __roster="${OPENROUTER_MODELS:-}"
    read -ra "$1" <<< "${__roster//,/ }"
}

# The roster position a router seat name carries: prints N and returns 0 for
# openrouter-N with N a plain positive number, returns 1 for any other name.
# The one definition, because the number reaches array arithmetic and a glob
# alone admits shapes that are not positions: openrouter-0 would index -1,
# which is the LAST entry on bash 4.3+, and bash reads a leading zero as octal
# and aborts the run outright.
router_seat_index() {
    [[ "$1" =~ ^openrouter-([1-9][0-9]*)$ ]] || return 1
    echo "${BASH_REMATCH[1]}"
}

PROVIDERS_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# True when $1 may be run as a seat by a caller that splices a configured name
# into a script path (the stop gate, the heads-up runner). The registry is the
# providers/ directory beside this library, so the allowlist cannot drift from
# it. The shape test comes first: a name like "../../evil" or "a/b" never
# reaches the filesystem.
provider_allowlisted() {
    [[ "$1" =~ ^[a-z][a-z0-9-]+$ ]] || return 1
    [[ -f "${PROVIDERS_LIB_DIR}/../providers/$1.sh" ]]
}

# The script that answers for a provider name. Every name is its own filename
# except the router's numbered seats, which share openrouter.sh.
provider_script_path() {
    if router_seat_index "$1" >/dev/null; then
        echo "${PROVIDERS_DIR}/openrouter.sh"
    else
        echo "${PROVIDERS_DIR}/$1.sh"
    fi
}

# True when $1 names a seat: a name discover_providers would seat, that is
# the exact name of a <name>.sh file under PROVIDERS_DIR, or a CLI seat with an
# API sibling. A file, not an executable one, and a sibling even with no script
# at all: a seat whose script is missing or not runnable still answers through
# its API sibling at query time. The name is compared with the names the
# directory listing gives, never joined into a path, so a path such as
# ../x/codex cannot reach a script, and CODEX is not codex on a filesystem that
# ignores case. The name must also start with a letter and hold only letters,
# digits, _ and -, because it becomes the prefix of the seat's _API_KEY and
# _MODEL variables; that refuses whitespace, which a roster is split on. The
# name-to-script mapping is provider_script_path's, spelled out here so
# checking a roster costs no subshell per name; only a name with no script
# pays one, for the sibling lookup.
provider_known() {
    [[ "$1" =~ ^[A-Za-z][A-Za-z0-9_-]*$ ]] || return 1
    local script="$1" path
    router_seat_index "$1" >/dev/null && script=openrouter
    for path in "${PROVIDERS_DIR}"/*.sh; do
        [[ -f "$path" && "${path##*/}" == "${script}.sh" ]] && return 0
    done
    [[ -n "$(api_sibling "$1")" ]]
}

# Sets the variable named $3 to the edit distance between $1 and $2: the
# fewest insertions, deletions and substitutions that turn one into the other.
edit_distance() {
    local a="$1" b="$2" i j cost del ins sub
    local -a prev cur
    for (( j = 0; j <= ${#b}; j++ )); do prev[j]=$j; done
    for (( i = 1; i <= ${#a}; i++ )); do
        cur=("$i")
        for (( j = 1; j <= ${#b}; j++ )); do
            [[ "${a:i-1:1}" == "${b:j-1:1}" ]] && cost=0 || cost=1
            del=$(( prev[j] + 1 ))
            ins=$(( cur[j-1] + 1 ))
            sub=$(( prev[j-1] + cost ))
            (( ins < del )) && del=$ins
            (( sub < del )) && del=$sub
            cur[j]=$del
        done
        prev=("${cur[@]}")
    done
    printf -v "$3" '%s' "${prev[${#b}]}"
}

# Sets the variable named $2 to the seat a user most likely meant by the
# unknown name $1, or to empty when no seat is close. The seats to choose from
# follow, in sorted order. Case, an underscore or a dot is compared as the seat
# names spell it (CODEX, codex_cli), and a name that is then a seat itself
# wins (GROK is grok, not its twin grok-cli; OPENROUTER-1 is openrouter-1).
# Next the same name with "-cli" added or dropped (claude for claude-cli),
# then the nearest seat at most two edits away, the first in sorted order on a
# tie. Only a short name of seat shape is measured: no seat is a misspelling of
# anything else, and bash 3.2 slows quadratically on long strings. The tr runs
# only on the error path, in the C locale, where every locale's tr lowercases
# I (GNU tr under a Turkish locale leaves it).
closest_provider() {
    local wanted="$1" result_var="$2" candidate distance best=3
    shift 2
    printf -v "$result_var" '%s' ""
    (( ${#wanted} <= 32 )) || return 0
    wanted=$(printf '%s' "$wanted" | LC_ALL=C tr '[:upper:]_.' '[:lower:]--')
    [[ "$wanted" =~ ^[a-z][a-z0-9-]*$ ]] || return 0
    if provider_known "$wanted"; then
        printf -v "$result_var" '%s' "$wanted"
        return 0
    fi
    for candidate in "$@"; do
        if [[ "$candidate" == "${wanted}-cli" || "${candidate}-cli" == "$wanted" ]]; then
            printf -v "$result_var" '%s' "$candidate"
            return 0
        fi
    done
    for candidate in "$@"; do
        (( ${#candidate} - ${#wanted} > 2 || ${#wanted} - ${#candidate} > 2 )) && continue
        edit_distance "$wanted" "$candidate" distance
        if (( distance < best )); then
            best=$distance
            printf -v "$result_var" '%s' "$candidate"
        fi
    done
}

# Reports each name in a roster that no seat answers to on stderr, one line
# each with the closest real seat when there is one, then the seats there are,
# and returns 1; returns 0 when every name is a seat. $1 says where the roster
# came from (--providers or COUNCIL_PROVIDERS), the rest are its names as
# parse_provider_list gives them. Checked before any seat starts, so a typo
# fails the run rather than one seat of it after the others have answered.
reject_unknown_providers() {
    local origin="$1" name script i suggestion joined=""
    shift
    local unknown=() known=()
    for name in "$@"; do
        provider_known "$name" || unknown+=("$name")
    done
    (( ${#unknown[@]} == 0 )) && return 0
    # Insertion-sorted, without a fork: the glob orders grok-cli.sh before
    # grok.sh, a name sort puts grok first.
    for script in "${PROVIDERS_DIR}"/*.sh; do
        [[ -f "$script" ]] || continue
        name="${script##*/}"
        name="${name%.sh}"
        provider_known "$name" || continue
        i=${#known[@]}
        while (( i > 0 )) && [[ "${known[i-1]}" > "$name" ]]; do
            known[i]="${known[i-1]}"
            i=$(( i - 1 ))
        done
        known[i]="$name"
    done
    for name in "${unknown[@]}"; do
        closest_provider "$name" suggestion "${known[@]+"${known[@]}"}"
        if [[ -n "$suggestion" ]]; then
            echo "Error: unknown provider '$name' in $origin (did you mean '$suggestion'?)" >&2
        else
            echo "Error: unknown provider '$name' in $origin" >&2
        fi
    done
    for name in "${known[@]+"${known[@]}"}"; do
        joined+=", $name"
    done
    echo "  Known providers: ${joined#, }" >&2
    return 1
}

# Reads bare keys from a TOML file — the root table when $2 is empty, the
# named table otherwise — and prints each key's value on a line of its own, in
# the order asked. Deliberately minimal: enough for the CLI configs below and
# codex's seat home, with no arrays, no multi-line values and no dotted keys.
# A key that is absent prints an empty line, and a missing file prints
# nothing, so callers fall back.
# Usage: toml_value FILE TABLE KEY...
toml_value() {
    local file="$1" table="$2" keys
    shift 2
    [[ -f "$file" ]] || return 0
    printf -v keys '%s ' "$@"
    # Errors are swallowed and the read reports nothing, so a corrupt config
    # degrades to the "default" label. Neither half is optional: awk's
    # complaint would otherwise be stored as the provider's error text, and
    # its non-zero exit would abort the caller under set -e.
    #
    # A table header must match in full, trailing comment included. Matching
    # loosely on a leading "[" would take "[models] # mine" as a table named
    # "models] # mine" — losing the whole table — and would let any bracketed
    # line inside a multi-line value masquerade as a header.
    awk -v want="$table" -v keys="$keys" -v q="'" '
        BEGIN { n = split(keys, key, " ") }
        # Multi-line values are skipped wholesale. Their bodies are arbitrary
        # text, and a line reading "[models]" inside one is a valid table
        # header by shape alone — no pattern can tell it from the real thing,
        # only knowing we are inside a string can.
        {
            marks = gsub(/"""/, "&") + gsub(q q q, "&")
            if (instr) { if (marks % 2) instr = 0; next }
            if (marks % 2) { instr = 1; next }
        }
        /^[[:space:]]*\[/ {
            if ($0 ~ /^[[:space:]]*\[[^]]*\][[:space:]]*(#.*)?$/) {
                cur = $0
                sub(/^[[:space:]]*\[/, "", cur)
                sub(/\][[:space:]]*(#.*)?$/, "", cur)
            }
            next
        }
        cur == want {
            for (i = 1; i <= n; i++) {
                if ((i in value) || $0 !~ "^[[:space:]]*" key[i] "[[:space:]]*=") continue
                # Basic strings first, then TOML literal strings; both are valid
                # for these keys and users write either. The first one wins.
                if (match($0, /"[^"]*"/) || match($0, q "[^" q "]*" q)) {
                    value[i] = substr($0, RSTART + 1, RLENGTH - 2)
                    if (++found == n) exit
                }
            }
        }
        END { for (i = 1; i <= n; i++) print value[i] }
    ' "$file" 2>/dev/null || true
}

# Reads one value from a JSON file at a jq path such as .model or
# .model.modelId, the counterpart to toml_value, and swallows failure the same
# way: malformed JSON reports nothing rather than failing the caller under set -e.
json_value() {
    local file="$1" path="$2"
    [[ -f "$file" ]] || return 0
    jq -r "$path // empty" "$file" 2>/dev/null || true
}

# The model a CLI provider will use when the council passes no model flag,
# read from the CLI's own configuration. This is what the CLI would select,
# not a record of what a given run did — the two can diverge if the model is
# switched mid-run or the vendor substitutes one server-side. Empty when the
# CLI keeps no such config (agy) or has not been configured yet.
cli_config_model() {
    case "$1" in
        # codex scopes its config to CODEX_HOME, per its own --help.
        codex)      toml_value "${CODEX_HOME:-$HOME/.codex}/config.toml" "" model ;;
        # grok's default differs by auth mode (see grok-cli.sh), so a config
        # read could in principle name a model the run did not use. Checked
        # under the council's own XAI_API_KEY env auth: `grok models` reports
        # the same id the config holds, and a run's JSON envelope attributes
        # its usage to that same id. Config and run agree there.
        grok-cli)   toml_value "$HOME/.grok/config.toml" models default ;;
        kimi-cli)   toml_value "$HOME/.kimi-code/config.toml" "" default_model ;;
        # The CLI keeps the picked model nested under .model; a free plan runs
        # "auto" whatever this says, and rejects an explicit --model.
        cursor-cli) json_value "$HOME/.cursor/cli-config.json" .model.modelId ;;
        # agy records the app's current selection as a display label, spaces
        # and all ("Gemini 3.6 Flash (High)"). The key is absent until a model
        # has actually been selected, so a fresh install still reads as unset.
        antigravity) json_value "$HOME/.gemini/antigravity-cli/settings.json" .model ;;
        # The CLI's own order: an OPENCODE_CONFIG file outranks the config dir,
        # which XDG_CONFIG_HOME moves. jq cannot read comments, so a .jsonc
        # with comments reads as unset.
        opencode)
            local dir="${OPENCODE_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/opencode}" file model=""
            for file in ${OPENCODE_CONFIG:+"$OPENCODE_CONFIG"} "$dir/opencode.json" "$dir/opencode.jsonc"; do
                model=$(json_value "$file" .model)
                [[ -n "$model" ]] && break
            done
            printf '%s\n' "$model" ;;
    esac
}

# Hides the user's OpenCode setup from a run, for the seat and the status probe
# alike, so this is the one place the two stay in step. An empty config dir
# keeps their global config, plugins, MCP servers, agents and commands out; the
# login lives under XDG_DATA_HOME, so it stays. An OPENCODE_CONFIG
# file would load in full beside the empty dir, and an inline
# OPENCODE_CONFIG_CONTENT can start MCP servers, so both go. Project config
# (opencode.json, AGENTS.md) is off under both names: 2.1.3 reads
# OPENCODE_CONFIG_PROJECT_DISABLE first (A ?? B), so an inherited 0 there would
# win, while the CLI's docs name OPENCODE_DISABLE_PROJECT_CONFIG; both are set
# because the two disagree.
# The empty dir hides the user's model too, so read get_model before this.
opencode_blind_env() {
    unset OPENCODE_CONFIG OPENCODE_CONFIG_CONTENT
    export OPENCODE_CONFIG_DIR="$1"
    export OPENCODE_CONFIG_PROJECT_DISABLE=1
    export OPENCODE_DISABLE_PROJECT_CONFIG=1
}

# Default model per provider, and the one place any of them is named: the
# provider scripts read their model from here too. API defaults are pinned ids
# (bump when a vendor ships a flagship we want to track), except gemini and grok,
# which track their vendor's rolling alias. An alias trades the pin for automatic
# tracking at a cost: the id in the cache key stays constant while the model
# behind it moves, so a cached answer can outlive the model that gave it, and the
# same is true of the model-unavailable verdicts keyed on it in model_fallback.sh.
# CLI providers pass no model flag
# unless the *_MODEL override is set, so their model is whatever their own
# config selects (opencode's seat hides that config, so it passes the model
# itself); "default" remains for the CLIs that publish no such config
# and for a CLI that has not been configured. The value reaches the cache key,
# so reconfiguring a CLI's model correctly stops the council serving an answer
# the previous model gave.
# Resolves a CLI provider's model: the explicit override in $2, else what the
# CLI's own config selects, else the label. Kept separate from get_model so the
# three-stage fallback is stated once rather than per provider.
cli_model() {
    local provider="$1" override="$2" configured
    if [[ -n "$override" ]]; then
        printf '%s\n' "$override"
        return 0
    fi
    configured=$(cli_config_model "$provider")
    printf '%s\n' "${configured:-default}"
}

get_model() {
    case "$1" in
        gemini)     echo "${GEMINI_MODEL:-gemini-flash-latest}" ;;
        openai)     echo "${OPENAI_MODEL:-gpt-6.2-astra}" ;;
        grok)       echo "${GROK_MODEL:-grok-latest}" ;;
        grok-cli)   cli_model grok-cli "${GROK_CLI_MODEL:-}" ;;
        perplexity) echo "${PERPLEXITY_MODEL:-low}" ;;
        codex)      cli_model codex "${CODEX_MODEL:-}" ;;
        antigravity) cli_model antigravity "${ANTIGRAVITY_MODEL:-}" ;;
        kimi)       echo "${KIMI_MODEL:-kimi-k3}" ;;
        kimi-cli)   cli_model kimi-cli "${KIMI_CLI_MODEL:-}" ;;
        cursor-cli) cli_model cursor-cli "${CURSOR_CLI_MODEL:-}" ;;
        # No cli_config_model arm: the seat runs with --setting-sources "", so
        # the model in Claude's settings.json is never what it uses.
        claude-cli) cli_model claude-cli "${CLAUDE_CLI_MODEL:-}" ;;
        # No cli_config_model arm: a model saved in copilot's settings.json
        # left a headless run on the CLI's automatic pick.
        copilot-cli) cli_model copilot-cli "${COPILOT_CLI_MODEL:-}" ;;
        opencode)   cli_model opencode "${OPENCODE_MODEL:-}" ;;
        ollama)     echo "${OLLAMA_MODEL:-local}" ;;
        # Pinned rather than an alias for the reason stated above, and pinned to
        # an Anthropic id because that is the one vendor the council otherwise
        # has no voice for. A router's default is retargetable by design:
        # OPENROUTER_MODEL takes any id from openrouter.ai/models.
        openrouter) echo "${OPENROUTER_MODEL:-anthropic/claude-fable-5.2}" ;;
        openrouter-[0-9]*)
            # An explicit <PREFIX>_MODEL wins, exactly as it does for every other
            # provider: the exit-3 degrade path forces a fallback that way, and a
            # roster entry must not send the model that just failed.
            local __ovr __models __seat
            # A name that is not a roster position answers like a seat past the
            # end rather than reaching the arithmetic.
            __seat=$(router_seat_index "$1") || { echo "unknown"; return; }
            __ovr="$(provider_env_prefix "$1")_MODEL"
            if [[ -n "${!__ovr:-}" ]]; then
                echo "${!__ovr}"
            else
                __models=()
                openrouter_seat_models __models
                # A seat past the end of the roster reports "unknown" rather than
                # a neighbour's id, so a mislabelled answer is impossible.
                echo "${__models[$(( __seat - 1 ))]:-unknown}"
            fi
            ;;
        *)          echo "unknown" ;;
    esac
}

# Which Agent API request field a PERPLEXITY_MODEL value goes in: prints
# "preset" or "model". Any other value prints why it is refused and returns 1.
# The API answers a sonar-* id with a 400 that names no replacement, so the
# seat and /status both refuse it here, before a request, with Perplexity's own
# mapping of the ids Sonar Chat Completions served until 2026-09-27.
# Usage: perplexity_model_field <value>
perplexity_model_field() {
    local preset
    case "$1" in
        fast|low|medium|high|xhigh) echo preset; return 0 ;;
        */*)                        echo model;  return 0 ;;
        sonar|sonar-pro)            preset=fast ;;
        sonar-reasoning-pro)        preset=low ;;
        sonar-deep-research)        preset=high ;;
        *)
            echo "PERPLEXITY_MODEL=$1 is not an Agent API preset (fast, low, medium, high, xhigh) or a provider/model id"
            return 1
            ;;
    esac
    echo "PERPLEXITY_MODEL=$1 is a retired Sonar id; use $preset, another Agent API preset or a provider/model id"
    return 1
}

# True (exit 0) if the provider's default model accepts image input. The MVP
# vision set; everything else routes to a sibling or answers text-only.
provider_vision_capable() {
    case "$1" in
        gemini|openai|grok|perplexity) return 0 ;;
        # kimi.sh builds the image payload already; the default model reads it.
        # An override may not — kimi-k2 and its variants are text-only while
        # k2.5 and later are not — so an override opts in the same way the
        # router's does. kimi-cli is deliberately absent, like every other CLI:
        # a CLI cannot take an image, it reaches one only by routing here.
        # The router's curated default accepts images too, and an override
        # points at any of hundreds of routed models whose modalities are not
        # knowable from here, so both opt in the same way: the default is
        # capable, an override says so with <PREFIX>_VISION=1.
        kimi|openrouter)
            local __p __m __v
            __p="$(provider_env_prefix "$1")"; __m="${__p}_MODEL"; __v="${__p}_VISION"
            [[ -z "${!__m:-}" || "${!__v:-}" == 1 ]]
            ;;
        openrouter-[0-9]*)
            # A roster entry is whichever id the user listed, so nothing here can
            # know its modalities. Each seat opts in on its own — collectively
            # would route an image to the two seats that cannot read it.
            local __vis
            __vis="$(provider_env_prefix "$1")_VISION"
            [[ "${!__vis:-}" == 1 ]]
            ;;
        *) return 1 ;;
    esac
}

# Merge the model name into a provider's raw result, guaranteeing valid JSON.
# Provider scripts can write arbitrary bytes to their result file; feeding
# invalid JSON straight to the collection loop's accumulator merge aborts the
# whole run under `set -e`, so one broken provider would take down every other
# provider's result. Invalid input is coerced into a structured error instead.
# Usage: coerce_result_json <raw> <model>
# Stdout: a valid JSON object carrying a .model field
coerce_result_json() {
    local raw="$1" model="$2"
    # The result must be a JSON object: `. + {model}` is a type error on a
    # scalar (e.g. a bare `42`) or array, and empty input yields no value at
    # all — both produce empty output that breaks the downstream accumulator
    # merge the same way unparseable bytes do. One `type == "object"` check
    # covers them.
    if ! jq -e 'type == "object"' <<<"$raw" >/dev/null 2>&1; then
        raw=$(jq -n --arg e "Provider returned invalid JSON: $(head -c 120 <<<"$raw")" \
            '{status: "error", error: $e, cached: false}')
    fi
    # {model:$m} + . lets a model already present in the result win; the
    # default applies only when the provider didn't set one (fallback results
    # carry the API sibling's model and must not be relabeled here).
    jq --arg m "$model" '{model: $m} + .' <<<"$raw"
}

# Vendor color for a provider name. CLI variants share their vendor's color
# (codex with openai, antigravity with gemini, grok-cli with grok) since they
# speak for the same vendor.
# Callers define BLUE/WHITE/RED/GREEN/MAGENTA/CYAN/BRIGHT_BLACK; the expansions below
# default to empty so a provider that no arm names cannot abort the caller
# under `set -u` (check-status.sh defines no CYAN, so the default arm used to
# kill the whole status run the moment any new provider was added).
provider_color() {
    case "$1" in
        gemini|antigravity) echo -e "${BLUE:-}" ;;
        openai|codex)      echo -e "${WHITE:-}" ;;
        # claude-cli has no sixteen-colour coral, so it shares grok's red.
        grok|grok-cli|claude-cli) echo -e "${RED:-}" ;;
        perplexity)        echo -e "${GREEN:-}" ;;
        # opencode speaks for no one vendor, so it takes kimi's neutral grey.
        kimi|kimi-cli|opencode) echo -e "${BRIGHT_BLACK:-}" ;;
        ollama)            echo -e "${CYAN:-}" ;;
        # copilot-cli has no sixteen-colour pink, so it shares the router's magenta.
        openrouter|openrouter-[0-9]*|copilot-cli) echo -e "${MAGENTA:-}" ;;
        *)                 echo -e "${CYAN:-}" ;;
    esac
}

# Vendor RGB triplet for a provider name, as a 24-bit foreground colour over the
# user's unknown terminal background — mid-tone shades readable on light and
# dark themes. Writes the triplet into the variable named by $1 (printf -v avoids
# a subshell). Same grouping as provider_color: CLI variants speak for the same
# vendor as their API sibling.
provider_color_rgb() {
    local __out="$1"
    case "$2" in
        gemini|antigravity) printf -v "$__out" '59;130;246'   ;;  # blue-500
        openai|codex)      printf -v "$__out" '100;116;139'  ;;  # slate-500
        grok|grok-cli)     printf -v "$__out" '239;68;68'    ;;  # red-500
        perplexity)        printf -v "$__out" '22;163;74'    ;;  # green-600
        kimi|kimi-cli)     printf -v "$__out" '63;63;70'     ;;  # zinc-700
        ollama)            printf -v "$__out" '8;145;178'    ;;  # cyan-600
        claude-cli)        printf -v "$__out" '217;119;87'   ;;  # Claude coral
        copilot-cli)       printf -v "$__out" '191;57;137'   ;;  # GitHub Primer pink-5
        # No brand colour; a warm neutral apart from kimi's zinc and the default.
        opencode)          printf -v "$__out" '120;113;108'  ;;  # stone-500
        openrouter|openrouter-[0-9]*) printf -v "$__out" '124;58;237' ;;  # violet-600
        *)                 printf -v "$__out" '113;113;122'  ;;  # zinc-500
    esac
}

# The provider's colour swatch that precedes its name in every listing: one
# circle in the provider's own colour.
#
# Two earlier shapes did not survive contact with real terminals. Emoji squares
# come in seven colours with no black, and the two codepoints that fill the gaps
# (U+2B1B, U+2B1C) render at text width in many fonts, so they sat narrower than
# their neighbours and broke the column. Drawn blocks fixed the width but
# inherited the cell's roughly 1:2 aspect, reading as a tall bar rather than a
# chip. A circle is drawn to shape by the font, so it is round at any cell
# aspect, occupies exactly one column for every provider, and takes its colour
# from the RGB table above rather than from whichever squares Unicode ships.
provider_swatch() {
    local __rgb
    provider_color_rgb __rgb "$1"
    printf '\033[38;2;%sm●\033[0m' "$__rgb"
}
