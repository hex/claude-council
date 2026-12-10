#!/bin/bash
# ABOUTME: Fallback model per provider, plus a TTL cache of "unavailable" verdicts
# ABOUTME: A verdict is recorded only once the fallback model has actually answered

LIB_MODEL_FALLBACK_DIR="$(dirname "${BASH_SOURCE[0]}")"
source "${LIB_MODEL_FALLBACK_DIR}/cache.sh"
source "${LIB_MODEL_FALLBACK_DIR}/count.sh"
# provider_env_prefix lives in providers.sh; needed for key-hash derivation.
source "${LIB_MODEL_FALLBACK_DIR}/providers.sh"

# One source of truth for the fallback map, as "provider:fallback" tokens; the
# preferred model is whatever get_model returns, so it is not repeated here.
# Mirrors the SHADOW_PAIRS idiom in providers.sh. Adding a provider is one token.
# Each id is verified against the live API before it lands here: a model can be
# listed by a provider's models endpoint and still fail a completion (gemini-2.5-pro
# is listed by Google's, and 404s on generateContent). A fallback must also name
# a genuinely different model, which comparing ids cannot establish: gemini's
# alias currently serves gemini-3.1-pro-preview, so pinning that id would read as
# a degrade while re-sending the request that just failed — two paid calls, a
# misleading notice, and no verdict remembered, since the retry failed too. Check
# the served model (Gemini reports modelVersion) rather than the id, which is why
# gemini's default is the flash alias, so it degrades to a pinned flash id: an
# alias that has stopped serving is the failure a fallback can still answer.
MODEL_FALLBACKS="openai:gpt-6.2-sol grok:grok-4.7 perplexity:fast gemini:gemini-3.8-flash kimi:kimi-k2.6 openrouter:anthropic/claude-opus-5.5"

# The model a provider degrades to when its preferred model is unavailable.
# Empty for CLI providers, which degrade to their API sibling instead.
model_fallback_for() {
    local token
    for token in $MODEL_FALLBACKS; do
        [[ "${token%%:*}" == "$1" ]] && { echo "${token#*:}"; return; }
    done
    echo ""
}

# How long an "unavailable" verdict stays fresh. Deliberately independent of
# COUNCIL_CACHE_TTL and of --no-cache: a regional rollout moves on the order of
# days, and forcing fresh answers should not force a re-failed API call. Where the
# preferred id is a rolling alias the verdict's subject can move under it, so a
# day-old verdict can indict a model the alias no longer serves.
# COUNCIL_AVAILABILITY_TTL=0 disables the cache entirely.
COUNCIL_AVAILABILITY_TTL=$(whole_number_setting COUNCIL_AVAILABILITY_TTL "${COUNCIL_AVAILABILITY_TTL:-86400}") || exit 1

# Short digest of a provider's API key. Availability depends on the key
# (region and tier), not on the provider name, so verdicts are scoped to it.
model_fallback_key_hash() {
    local var val
    var="$(provider_env_prefix "$1")_API_KEY"
    val="${!var:-}"
    printf '%s' "$val" | sha256_hex | cut -c1-16
}

model_verdict_dir() {
    printf '%s' "${COUNCIL_CACHE_DIR}/model-verdicts"
}

# Verdict path for provider+preferred-model+key. The model is hashed so an id
# containing a slash (e.g. "models/x") cannot escape the directory.
model_verdict_file() {
    local mhash
    mhash=$(printf '%s' "$2" | sha256_hex | cut -c1-16)
    printf '%s/%s-%s-%s.json' "$(model_verdict_dir)" "$1" "$mhash" "$3"
}

# True (exit 0) if a fresh "unavailable" verdict exists for this provider+model+key.
model_unavailable_cached() {
    local file raw ts now age
    file="$(model_verdict_file "$1" "$2" "$3")"
    [[ -f "$file" ]] || return 1
    # A truncated or hand-edited entry yields a timestamp that is not plain
    # digits, which the arithmetic below would abort on under `set -e` or
    # evaluate as an expression. Treat it, or one in the future, as stale and
    # re-probe.
    raw=$(jq -r '.checked_at // empty' "$file" 2>/dev/null) || return 1
    # jq's Windows build ends its lines with \r\n.
    raw=${raw%$'\r'}
    ts=$(whole_number "$raw") || return 1
    now=$(date +%s)
    (( ts <= now )) || return 1
    age=$((now - ts))
    [[ $age -lt $COUNCIL_AVAILABILITY_TTL ]]
}

# Record that <preferred> is unavailable for <provider> under this key. Callers
# write this only after the fallback model has answered, so an account-level 403
# — where the fallback fails too — cannot poison a day of runs with a wrong verdict.
model_unavailable_remember() {
    ensure_cache_dir
    local dir file now
    dir="$(model_verdict_dir)"
    mkdir -p "$dir"
    file="$(model_verdict_file "$1" "$2" "$3")"
    now=$(date +%s)
    jq -n --arg p "$1" --arg m "$2" --argjson t "$now" \
        '{provider: $p, model: $m, checked_at: $t}' > "$file"
}
