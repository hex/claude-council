#!/usr/bin/env bats
# ABOUTME: Tests for scripts/lib/cache.sh
# ABOUTME: Validates caching, TTL, key generation, and cache operations

load test_helper
bats_require_minimum_version 1.5.0

setup() {
    mkdir -p "$TEST_CACHE_DIR"
    source "${LIB_DIR}/cache.sh"
}

teardown() {
    rm -rf "$TEST_CACHE_DIR"
}

# ============================================================================
# cache_key tests
# ============================================================================

@test "cache_key: generates consistent hash for same inputs" {
    local key1=$(cache_key "gemini" "gemini-3-flash" "test prompt")
    local key2=$(cache_key "gemini" "gemini-3-flash" "test prompt")

    [ "$key1" = "$key2" ]
}

@test "cache_key: generates different hash for different providers" {
    local key1=$(cache_key "gemini" "model" "prompt")
    local key2=$(cache_key "openai" "model" "prompt")

    [ "$key1" != "$key2" ]
}

@test "cache_key: generates different hash for different models" {
    local key1=$(cache_key "gemini" "model-a" "prompt")
    local key2=$(cache_key "gemini" "model-b" "prompt")

    [ "$key1" != "$key2" ]
}

@test "cache_key: generates different hash for different prompts" {
    local key1=$(cache_key "gemini" "model" "prompt 1")
    local key2=$(cache_key "gemini" "model" "prompt 2")

    [ "$key1" != "$key2" ]
}

@test "cache_key: returns 64-character SHA256 hash" {
    local key=$(cache_key "provider" "model" "prompt")

    [ ${#key} -eq 64 ]
}

@test "cache_key: different verbosity levels produce different keys" {
    local brief detailed
    brief=$(COUNCIL_VERBOSITY=brief cache_key "gemini" "model" "prompt")
    detailed=$(COUNCIL_VERBOSITY=detailed cache_key "gemini" "model" "prompt")

    [ "$brief" != "$detailed" ]
}

@test "cache_key: different max-token caps produce different keys" {
    local a b
    a=$(COUNCIL_MAX_TOKENS=2048 cache_key "gemini" "model" "prompt")
    b=$(COUNCIL_MAX_TOKENS=8192 cache_key "gemini" "model" "prompt")

    [ "$a" != "$b" ]
}

@test "cache_key: image hash changes the key" {
    source "${LIB_DIR}/cache.sh"
    local base withimg
    base=$(cache_key gemini gemini-3.1-pro-preview "same prompt")
    withimg=$(COUNCIL_IMAGE_HASH=abc123 cache_key gemini gemini-3.1-pro-preview "same prompt")
    [ "$base" != "$withimg" ]
}

@test "sha256_hex: falls back to sha256sum when shasum is absent" {
    local fake="${BATS_TEST_TMPDIR}/hashbin" tools="${BATS_TEST_TMPDIR}/tools"
    mkdir -p "$fake" "$tools"
    # A sha256sum that needs no shasum on PATH (perl is a hard dependency).
    # Wrapper scripts rather than symlinked binaries: on Git Bash `ln -s`
    # copies the file, and a copied perl or cut loses the DLLs beside it.
    local perl_bin cut_bin
    perl_bin=$(command -v perl); cut_bin=$(command -v cut)
    printf '#!/bin/bash\nexec %q -MDigest::SHA=sha256_hex -0777 -ne %q\n' \
        "$perl_bin" 'print sha256_hex($_)."  -\n"' > "$fake/sha256sum"
    printf '#!/bin/bash\nexec %q "$@"\n' "$cut_bin" > "$tools/cut"
    chmod +x "$fake/sha256sum" "$tools/cut"
    # PATH (set inside, so the outer bash is still found) has the fake sha256sum
    # but no shasum, forcing the fallback branch
    run bash -c "export PATH='${fake}:${tools}'; source '${LIB_DIR}/hash.sh'; printf abc | sha256_hex"
    [ "$status" -eq 0 ]
    [ "$output" = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" ]
}

# ============================================================================
# cache_set / cache_get tests
# ============================================================================

@test "cache_set: stores response in cache directory" {
    local key=$(cache_key "gemini" "model" "prompt")
    cache_set "$key" "gemini" "model" "prompt" "test response"

    [ -f "${TEST_CACHE_DIR}/${key}.json" ]
}

@test "cache_get: retrieves stored response" {
    local key=$(cache_key "gemini" "model" "prompt")
    cache_set "$key" "gemini" "model" "prompt" "test response"

    local result=$(cache_get "$key")
    [ "$result" = "test response" ]
}

@test "cache_get: an entry missing .response yields empty, not the string null" {
    local key="deadbeef"
    printf '{"timestamp": %s}' "$(date +%s)" > "${TEST_CACHE_DIR}/${key}.json"
    run cache_get "$key"
    [ "$status" -eq 0 ]
    assert_blank "$output"
}

@test "cache_get: a corrupt (non-JSON) entry yields empty" {
    local key="deadbeef"
    printf 'not json at all' > "${TEST_CACHE_DIR}/${key}.json"
    run cache_get "$key"
    assert_blank "$output"
}

@test "cache_get: an empty entry file yields empty" {
    local key="deadbeef"
    : > "${TEST_CACHE_DIR}/${key}.json"
    run cache_get "$key"
    assert_blank "$output"
}

@test "ensure_cache_dir: drops a self-ignoring .gitignore into the cache dir" {
    rm -rf "$TEST_CACHE_DIR"
    ensure_cache_dir
    [ -f "${TEST_CACHE_DIR}/.gitignore" ]
    grep -qF '*' "${TEST_CACHE_DIR}/.gitignore"
}

@test "cache_prune: removes expired entries and keeps fresh ones" {
    local fresh="aaaa" stale="bbbb"
    cache_set "$fresh" p m prompt "fresh answer"
    # Backdate a second entry well past the TTL
    printf '{"timestamp": 1, "response": "stale"}' > "${TEST_CACHE_DIR}/${stale}.json"
    cache_prune
    [ -f "${TEST_CACHE_DIR}/${fresh}.json" ]
    [ ! -f "${TEST_CACHE_DIR}/${stale}.json" ]
}

@test "cache_get: returns empty for missing key" {
    local result=$(cache_get "nonexistent_key")

    [ -z "$result" ]
}

@test "cache_set: stores metadata with response" {
    local key=$(cache_key "gemini" "model" "prompt")
    cache_set "$key" "gemini" "model" "prompt" "response"

    local cache_file="${TEST_CACHE_DIR}/${key}.json"
    local provider=$(jq -r '.provider' "$cache_file")
    local model=$(jq -r '.model' "$cache_file")

    [ "$provider" = "gemini" ]
    [ "$model" = "model" ]
}

@test "cache_set: stores timestamp" {
    local key=$(cache_key "gemini" "model" "prompt")
    local before=$(date +%s)
    cache_set "$key" "gemini" "model" "prompt" "response"
    local after=$(date +%s)

    local cache_file="${TEST_CACHE_DIR}/${key}.json"
    local timestamp=$(jq -r '.timestamp' "$cache_file")

    [ "$timestamp" -ge "$before" ]
    [ "$timestamp" -le "$after" ]
}

# ============================================================================
# cache_valid tests
# ============================================================================

@test "cache_valid: returns 0 for fresh cache entry" {
    local key=$(cache_key "gemini" "model" "prompt")
    cache_set "$key" "gemini" "model" "prompt" "response"

    cache_valid "$key"
}

@test "cache_valid: returns 1 for missing entry" {
    run cache_valid "nonexistent_key"
    [ "$status" -eq 1 ]
}

@test "cache_valid: returns 1 for expired entry" {
    export COUNCIL_CACHE_TTL=1
    local key=$(cache_key "gemini" "model" "prompt")
    cache_set "$key" "gemini" "model" "prompt" "response"

    # Backdate the timestamp
    local cache_file="${TEST_CACHE_DIR}/${key}.json"
    local old_ts=$(($(date +%s) - 10))
    local content=$(cat "$cache_file")
    echo "$content" | jq --argjson ts "$old_ts" '.timestamp = $ts' > "$cache_file"

    run cache_valid "$key"
    [ "$status" -eq 1 ]
}

# ============================================================================
# cache_clear tests
# ============================================================================

@test "cache_clear: removes all cache entries" {
    local key1=$(cache_key "gemini" "model" "prompt1")
    local key2=$(cache_key "openai" "model" "prompt2")
    cache_set "$key1" "gemini" "model" "prompt1" "response1"
    cache_set "$key2" "openai" "model" "prompt2" "response2"

    cache_clear

    local count=$(ls -1 "${TEST_CACHE_DIR}"/*.json 2>/dev/null | wc -l)
    [ "$count" -eq 0 ]
}

@test "cache_clear: handles empty cache gracefully" {
    cache_clear
    # Should not error
    [ $? -eq 0 ]
}

# ============================================================================
# ensure_cache_dir tests
# ============================================================================

@test "ensure_cache_dir: creates directory if missing" {
    rm -rf "$TEST_CACHE_DIR"
    ensure_cache_dir

    [ -d "$TEST_CACHE_DIR" ]
}

@test "ensure_cache_dir: succeeds if directory exists" {
    mkdir -p "$TEST_CACHE_DIR"
    ensure_cache_dir

    [ -d "$TEST_CACHE_DIR" ]
}

# ============================================================================
# Values that reach arithmetic
# ============================================================================
# A timestamp and the TTL reach bash arithmetic, which runs a $(...) inside an
# array subscript. The cache sits in the project, so a cloned repository can
# ship entries.

arithmetic_payload() {
    printf 'x[$(touch %q)]' "${BATS_TEST_TMPDIR}/ran"
}

# Writes an entry with the given timestamp, a JSON value
plant_entry() {
    jq -n --argjson ts "$2" '{provider: "gemini", model: "m", prompt: "p", response: "planted", timestamp: $ts}' \
        > "${TEST_CACHE_DIR}/$1.json"
}

@test "cache_valid: an entry whose timestamp is not a whole number is invalid and runs nothing" {
    plant_entry planted "$(jq -n --arg p "$(arithmetic_payload)" '$p')"
    run cache_valid planted
    [ "$status" -eq 1 ]
    [ ! -e "${BATS_TEST_TMPDIR}/ran" ]
}

@test "cache_valid: an entry stamped in the future is invalid" {
    plant_entry planted "$(( $(date +%s) + 3600 ))"
    run cache_valid planted
    [ "$status" -eq 1 ]
}

@test "cache_prune: removes an entry whose timestamp is not a whole number, runs nothing, keeps fresh ones" {
    plant_entry planted "$(jq -n --arg p "$(arithmetic_payload)" '$p')"
    cache_set fresh gemini model prompt response
    run cache_prune
    [ "$status" -eq 0 ]
    [ ! -e "${BATS_TEST_TMPDIR}/ran" ]
    [ ! -f "${TEST_CACHE_DIR}/planted.json" ]
    [ -f "${TEST_CACHE_DIR}/fresh.json" ]
}

@test "cache_stats: counts an entry whose timestamp is not a whole number as expired and runs nothing" {
    plant_entry planted "$(jq -n --arg p "$(arithmetic_payload)" '$p')"
    run cache_stats
    [ "$output" = "Cache: 0 valid, 1 expired, 1 total" ]
    [ ! -e "${BATS_TEST_TMPDIR}/ran" ]
}

@test "cache.sh: a COUNCIL_CACHE_TTL that is not a whole number stops with its name and runs nothing" {
    cache_set fresh gemini model prompt response
    local value
    value=$(arithmetic_payload)
    COUNCIL_CACHE_TTL="$value" run --separate-stderr "$HOST_BASH" -c "source '${LIB_DIR}/cache.sh'; cache_valid fresh"
    [ "$status" -eq 1 ]
    [ "$stderr" = "Error: COUNCIL_CACHE_TTL needs a whole number, got: ${value}" ]
    [ ! -e "${BATS_TEST_TMPDIR}/ran" ]
}

@test "cache_valid: an entry jq cannot read to the end is invalid" {
    printf '{"timestamp":%s}\n{' "$(date +%s)" > "${TEST_CACHE_DIR}/broken.json"
    run cache_valid broken
    [ "$status" -eq 1 ]
}

@test "cache_valid: an entry stays valid under a jq that ends its lines with CRLF" {
    cache_set crlfkey "prompt" "model" "question" "response"
    install_crlf_jq
    PATH="$CRLF_BIN:$PATH" run cache_valid crlfkey
    [ "$status" -eq 0 ]
}
