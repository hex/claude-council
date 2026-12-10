#!/usr/bin/env bats
# ABOUTME: Hermetic coverage for the six API provider scripts — response
# ABOUTME: parsing, endpoint routing, error extraction, and secret/payload hygiene

load test_helper
bats_require_minimum_version 1.5.0

PROVIDERS="${SCRIPTS_DIR}/providers"

# setup() clears every provider key before each test, so the gated E2E tests
# below take a copy here, at file scope, where the real environment is still
# visible. Reading the live variables inside a test would skip unconditionally.
E2E_GEMINI_KEY="${GEMINI_API_KEY:-}"
E2E_OPENAI_KEY="${OPENAI_API_KEY:-}"
E2E_GROK_KEY="${XAI_API_KEY:-${GROK_API_KEY:-}}"
E2E_PERPLEXITY_KEY="${PERPLEXITY_API_KEY:-}"
E2E_KIMI_KEY="${KIMI_API_KEY:-${MOONSHOT_API_KEY:-}}"
E2E_OPENROUTER_KEY="${OPENROUTER_API_KEY:-}"

setup() {
    FAKE_DIR="${BATS_TEST_TMPDIR}/fakebin"
    mkdir -p "$FAKE_DIR"
    ARGV_FILE="${BATS_TEST_TMPDIR}/argv"
    CONFIG_FILE="${BATS_TEST_TMPDIR}/cfg"
    DATA_FILE="${BATS_TEST_TMPDIR}/data"
    : > "$ARGV_FILE"; : > "$CONFIG_FILE"; : > "$DATA_FILE"
    write_fake_curl "$FAKE_DIR/curl"
    unset_provider_keys
}

# Fake curl: records argv (one arg per line), copies any --config and
# --data-binary @file contents out for inspection (the provider deletes its
# temp files on exit), writes the canned body to the -o target, prints the
# http code. Static script; inputs arrive via the environment.
write_fake_curl() {
    cat > "$1" <<'CURL'
#!/bin/bash
printf '%s\n' "$@" >> "$FAKE_ARGV_FILE"
outfile=""; prev=""
for a in "$@"; do
    [[ "$prev" == "-o" ]] && outfile="$a"
    [[ "$prev" == "--config" && -f "$a" ]] && cat "$a" >> "$FAKE_CONFIG_FILE"
    [[ "$prev" == "--data-binary" && "$a" == @* && -f "${a#@}" ]] && cat "${a#@}" >> "$FAKE_DATA_FILE"
    prev="$a"
done
[[ -n "$outfile" ]] && printf '%s' "$FAKE_BODY" > "$outfile"
printf '%s' "${FAKE_HTTP:-200}"
exit 0
CURL
    chmod +x "$1"
}

# Run a provider script with the fake curl shadowing PATH.
# Usage: run_provider <script> <prompt> [ENVVAR=value ...]
run_provider() {
    local script="$1" prompt="$2"; shift 2
    run --separate-stderr env \
        PATH="${FAKE_DIR}:$PATH" \
        FAKE_ARGV_FILE="$ARGV_FILE" \
        FAKE_CONFIG_FILE="$CONFIG_FILE" \
        FAKE_DATA_FILE="$DATA_FILE" \
        FAKE_BODY="$FAKE_BODY" \
        FAKE_HTTP="${FAKE_HTTP:-200}" \
        COUNCIL_RETRY_DELAY=0 \
        "$@" \
        bash "$PROVIDERS/$script" "$prompt"
}

# ---- large prompts stay off jq's argv ----

# The orchestrator hands every provider its prompt in a file precisely so a
# large one never rides the process argv (MSYS caps it near 32KB). A provider
# that then passes that prompt to jq with --arg puts it straight back. These
# assert the invariant, not a failure: on a machine with a roomy ARG_MAX the
# call succeeds either way, so only the recorded argv can tell the two apart.
PROMPT_LEAK_MARK="ARGVLEAK_5b3d"

# Write a prompt file far larger than MSYS's limit and echo its path.
big_prompt_file() {
    local f="${BATS_TEST_TMPDIR}/big-prompt"
    { printf '%s ' "$PROMPT_LEAK_MARK"; head -c 40000 /dev/zero | tr '\0' 'z'; } > "$f"
    printf '%s' "$f"
}

# Run a provider the way the orchestrator does — via --prompt-file — with jq
# recording its argv. Usage: run_provider_with_prompt_file <script> [ENV=v ...]
run_provider_with_prompt_file() {
    local script="$1"; shift
    local pfile; pfile=$(big_prompt_file)
    install_recording_jq
    run --separate-stderr env \
        PATH="${JQ_BIN}:${FAKE_DIR}:$PATH" \
        FAKE_ARGV_FILE="$ARGV_FILE" \
        FAKE_CONFIG_FILE="$CONFIG_FILE" \
        FAKE_DATA_FILE="$DATA_FILE" \
        FAKE_BODY="$FAKE_BODY" \
        FAKE_HTTP="${FAKE_HTTP:-200}" \
        COUNCIL_RETRY_DELAY=0 \
        "$@" \
        bash "$PROVIDERS/$script" --prompt-file "$pfile"
}

@test "gemini: a large prompt never reaches jq's argv" {
    FAKE_BODY='{"candidates":[{"content":{"parts":[{"text":"GEM_OK"}]}}]}'
    run_provider_with_prompt_file gemini.sh GEMINI_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$output" = "GEM_OK" ]
    # The prompt reached the request body...
    grep -qF "$PROMPT_LEAK_MARK" "$DATA_FILE"
    # ...without ever being an argument to jq.
    ! grep -qF "$PROMPT_LEAK_MARK" "$JQ_ARGV_FILE"
}

@test "grok: a large prompt never reaches jq's argv" {
    FAKE_BODY='{"choices":[{"message":{"content":"GROK_OK"}}]}'
    run_provider_with_prompt_file grok.sh GROK_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$output" = "GROK_OK" ]
    grep -qF "$PROMPT_LEAK_MARK" "$DATA_FILE"
    ! grep -qF "$PROMPT_LEAK_MARK" "$JQ_ARGV_FILE"
}

@test "openai: a large prompt never reaches jq's argv" {
    FAKE_BODY='{"choices":[{"message":{"content":"OAI_OK"}}]}'
    run_provider_with_prompt_file openai.sh OPENAI_API_KEY=k OPENAI_MODEL=gpt-4o
    [ "$status" -eq 0 ]
    [ "$output" = "OAI_OK" ]
    grep -qF "$PROMPT_LEAK_MARK" "$DATA_FILE"
    ! grep -qF "$PROMPT_LEAK_MARK" "$JQ_ARGV_FILE"
}

@test "perplexity: a large prompt never reaches jq's argv" {
    FAKE_BODY='{"output":[{"type":"message","content":[{"type":"output_text","text":"PPLX_OK"}]}]}'
    run_provider_with_prompt_file perplexity.sh PERPLEXITY_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$output" = "PPLX_OK" ]
    grep -qF "X-Pplx-Integration: claude-council" "$ARGV_FILE"
    grep -qF "$PROMPT_LEAK_MARK" "$DATA_FILE"
    ! grep -qF "$PROMPT_LEAK_MARK" "$JQ_ARGV_FILE"
}

@test "kimi: a large prompt never reaches jq's argv" {
    FAKE_BODY='{"choices":[{"message":{"content":"KIMI_OK"}}]}'
    run_provider_with_prompt_file kimi.sh KIMI_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$output" = "KIMI_OK" ]
    grep -qF "$PROMPT_LEAK_MARK" "$DATA_FILE"
    ! grep -qF "$PROMPT_LEAK_MARK" "$JQ_ARGV_FILE"
}

@test "ollama: a large prompt never reaches jq's argv" {
    # ollama gates on its binary rather than a key, and OLLAMA_MODEL skips the
    # `ollama list` lookup, so a bare stub on PATH is enough to reach the payload.
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DIR/ollama"
    chmod +x "$FAKE_DIR/ollama"
    FAKE_BODY='{"choices":[{"message":{"content":"OLL_OK"}}]}'
    run_provider_with_prompt_file ollama.sh OLLAMA_MODEL=llama3
    [ "$status" -eq 0 ]
    [ "$output" = "OLL_OK" ]
    grep -qF "$PROMPT_LEAK_MARK" "$DATA_FILE"
    ! grep -qF "$PROMPT_LEAK_MARK" "$JQ_ARGV_FILE"
}

# ---- response parsing (characterization) ----

# ---- a blank answer is a failure, not an answer ----
#
# Found in a live debate round: deepseek returned a single space for its
# rebuttal, the provider's `[[ -z "$TEXT" ]]` guard let it through, and the
# council recorded status "success" with a one-character response — a silent
# empty vote that synthesis weighs like any other. The suite's own
# assert_not_blank has always used the whitespace-stripped test; the providers
# did not.

@test "every API provider treats a whitespace-only answer as a failure" {
    local spec
    for spec in "gemini.sh:GEMINI_API_KEY:{\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"   \"}]}}]}" \
                "openai.sh:OPENAI_API_KEY:{\"choices\":[{\"message\":{\"content\":\"   \"}}]}" \
                "grok.sh:GROK_API_KEY:{\"choices\":[{\"message\":{\"content\":\"   \"}}]}" \
                "perplexity.sh:PERPLEXITY_API_KEY:{\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"   \"}]}]}" \
                "kimi.sh:KIMI_API_KEY:{\"choices\":[{\"message\":{\"content\":\"   \"}}]}" \
                "openrouter.sh:OPENROUTER_API_KEY:{\"choices\":[{\"message\":{\"content\":\"   \"}}]}"; do
        local script="${spec%%:*}" rest="${spec#*:}"
        local keyvar="${rest%%:*}" body="${rest#*:}"
        FAKE_BODY="$body" run_provider "$script" "hi" "${keyvar}=k" OPENAI_MODEL=gpt-4o
        [ "$status" -eq 1 ] || { echo "$script exited $status on a blank answer"; return 1; }
        # And it must say why, or the council stores an empty slot with no cause.
        assert_not_blank "$stderr"
    done
}

# ---- image base64 stays off jq's argv ----
#
# The prompt-leak tests above cover the prompt. The image is a second, larger
# payload on the same path: query-council.sh base64-encodes it and hands the
# provider a file, and a provider that then interpolates that file's contents
# into a jq argument puts a megabyte on the command line. perplexity did exactly
# that until this branch — it built the user-content array with --rawfile, then
# passed the result on to the payload build with --argjson, which put the base64
# back on argv one hop later. The image-injection tests could not see it: their
# payload is four bytes.
IMAGE_LEAK_MARK="B64LEAK_9f2a"

# Write a base64 payload carrying the marker and echo its path. Size is
# irrelevant to the assertion — the recorded argv answers the question on any
# platform, whatever its ARG_MAX.
big_image_file() {
    local f="${BATS_TEST_TMPDIR}/big-b64"
    { printf '%s' "$IMAGE_LEAK_MARK"; head -c 20000 /dev/zero | tr '\0' 'A'; } > "$f"
    printf '%s' "$f"
}

# Usage: run_provider_with_image <script> [ENV=v ...]
run_provider_with_image() {
    local script="$1"; shift
    local bf; bf=$(big_image_file)
    install_recording_jq
    run --separate-stderr env \
        PATH="${JQ_BIN}:${FAKE_DIR}:$PATH" \
        FAKE_ARGV_FILE="$ARGV_FILE" \
        FAKE_CONFIG_FILE="$CONFIG_FILE" \
        FAKE_DATA_FILE="$DATA_FILE" \
        FAKE_BODY="$FAKE_BODY" \
        FAKE_HTTP="${FAKE_HTTP:-200}" \
        COUNCIL_RETRY_DELAY=0 \
        "$@" \
        bash "$PROVIDERS/$script" "describe this" --image-file "$bf" --image-mime image/png
}

@test "gemini: the image base64 never reaches jq's argv" {
    FAKE_BODY='{"candidates":[{"content":{"parts":[{"text":"GEM_OK"}]}}]}'
    run_provider_with_image gemini.sh GEMINI_API_KEY=k
    [ "$status" -eq 0 ]
    grep -qF "$IMAGE_LEAK_MARK" "$DATA_FILE"
    ! grep -qF "$IMAGE_LEAK_MARK" "$JQ_ARGV_FILE"
}

@test "openai: the image base64 never reaches jq's argv" {
    FAKE_BODY='{"choices":[{"message":{"content":"OAI_OK"}}]}'
    run_provider_with_image openai.sh OPENAI_API_KEY=k OPENAI_MODEL=gpt-4o
    [ "$status" -eq 0 ]
    grep -qF "$IMAGE_LEAK_MARK" "$DATA_FILE"
    ! grep -qF "$IMAGE_LEAK_MARK" "$JQ_ARGV_FILE"
}

@test "grok: the image base64 never reaches jq's argv" {
    FAKE_BODY='{"choices":[{"message":{"content":"GROK_OK"}}]}'
    run_provider_with_image grok.sh GROK_API_KEY=k
    [ "$status" -eq 0 ]
    grep -qF "$IMAGE_LEAK_MARK" "$DATA_FILE"
    ! grep -qF "$IMAGE_LEAK_MARK" "$JQ_ARGV_FILE"
}

@test "perplexity: the image base64 never reaches jq's argv" {
    FAKE_BODY='{"output":[{"type":"message","content":[{"type":"output_text","text":"PPX_OK"}]}]}'
    run_provider_with_image perplexity.sh PERPLEXITY_API_KEY=k
    [ "$status" -eq 0 ]
    grep -qF "$IMAGE_LEAK_MARK" "$DATA_FILE"
    ! grep -qF "$IMAGE_LEAK_MARK" "$JQ_ARGV_FILE"
}

@test "perplexity: the image base64 stays off argv with a recency filter set" {
    # The recency branch builds a second, separate payload; the two-hop leak was
    # in the shared content build, but only one branch was ever exercised.
    FAKE_BODY='{"output":[{"type":"message","content":[{"type":"output_text","text":"PPX_OK"}]}]}'
    run_provider_with_image perplexity.sh PERPLEXITY_API_KEY=k PERPLEXITY_RECENCY=week
    [ "$status" -eq 0 ]
    grep -qF "$IMAGE_LEAK_MARK" "$DATA_FILE"
    ! grep -qF "$IMAGE_LEAK_MARK" "$JQ_ARGV_FILE"
}

@test "openrouter: the image base64 never reaches jq's argv" {
    FAKE_BODY='{"choices":[{"message":{"content":"OR_OK"}}]}'
    run_provider_with_image openrouter.sh OPENROUTER_API_KEY=k
    [ "$status" -eq 0 ]
    grep -qF "$IMAGE_LEAK_MARK" "$DATA_FILE"
    ! grep -qF "$IMAGE_LEAK_MARK" "$JQ_ARGV_FILE"
}

@test "gemini: extracts text from candidates path" {
    FAKE_BODY='{"candidates":[{"content":{"parts":[{"text":"GEM_OK"}]}}]}'
    run_provider gemini.sh "hi" GEMINI_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$output" = "GEM_OK" ]
}

@test "gemini: joins every text part and skips thought parts" {
    # A thinking model can put a thought-signature part before the answer, and
    # split the answer across parts; parts[0].text alone would drop the answer.
    FAKE_BODY='{"candidates":[{"content":{"parts":[{"thought":true,"thoughtSignature":"sig"},{"text":"GEM_"},{"text":"OK"}]}}]}'
    run_provider gemini.sh "hi" GEMINI_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$output" = "GEM_OK" ]
}

@test "gemini: an empty 200 names the finish reason and the thinking spend" {
    FAKE_BODY='{"candidates":[{"content":{"parts":[]},"finishReason":"MAX_TOKENS"}],"usageMetadata":{"thoughtsTokenCount":8000,"totalTokenCount":8192}}'
    run_provider gemini.sh "hi" GEMINI_API_KEY=k
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"Error from Gemini: empty response (finishReason: MAX_TOKENS, thoughts tokens: 8000/8192)"* ]]
}

@test "gemini: a bare-string .error does not crash the extractor" {
    # ensure_error_body passes a >=400 body with a usable message through
    # untouched, so a bare-string .error reaches this jq as-is; indexing it
    # with .message raises and kills the seat before it names anything.
    FAKE_BODY='{"error":"upstream is down"}'
    FAKE_HTTP=502 run_provider gemini.sh "hi" GEMINI_API_KEY=k COUNCIL_MAX_RETRIES=0
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"upstream is down"* ]]
}

@test "gemini: sends no thinking cap unless GEMINI_THINKING_BUDGET is set" {
    # The model's own thinking policy is the default; a cap is a deliberate
    # user choice, like COUNCIL_MAX_TOKENS.
    FAKE_BODY='{"candidates":[{"content":{"parts":[{"text":"x"}]}}]}'
    run_provider gemini.sh "hi" GEMINI_API_KEY=k
    [ "$status" -eq 0 ]
    [[ "$(cat "$DATA_FILE")" != *thinkingConfig* ]]
}

@test "gemini: GEMINI_THINKING_BUDGET caps thinking in the request" {
    FAKE_BODY='{"candidates":[{"content":{"parts":[{"text":"x"}]}}]}'
    run_provider gemini.sh "hi" GEMINI_API_KEY=k GEMINI_THINKING_BUDGET=4096
    [ "$status" -eq 0 ]
    [ "$(jq -r '.generationConfig.thinkingConfig.thinkingBudget' "$DATA_FILE")" = "4096" ]
}

@test "gemini: a non-numeric GEMINI_THINKING_BUDGET is refused before the request" {
    FAKE_BODY='{"candidates":[{"content":{"parts":[{"text":"x"}]}}]}'
    run_provider gemini.sh "hi" GEMINI_API_KEY=k GEMINI_THINKING_BUDGET=lots
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"GEMINI_THINKING_BUDGET"* ]]
    [ ! -s "$DATA_FILE" ]
}

@test "gemini: surfaces .error.message on a failure body" {
    FAKE_BODY='{"error":{"message":"quota exceeded"}}' FAKE_HTTP=429
    run_provider gemini.sh "hi" GEMINI_API_KEY=k
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"Error from Gemini: quota exceeded"* ]]
}

@test "gemini: the default model is the flash alias, and it earns the token bump" {
    FAKE_BODY='{"candidates":[{"content":{"parts":[{"text":"x"}]}}]}'
    run_provider gemini.sh "hi" GEMINI_API_KEY=k
    [ "$status" -eq 0 ]
    grep -qF "models/gemini-flash-latest:generateContent" "$ARGV_FILE"
    # The cap is asserted on the same run: the default is a reasoning model, and
    # the pattern that bumps it is the one an id rename silently stops matching.
    [ "$(jq -r '.generationConfig.maxOutputTokens' "$DATA_FILE")" -ge 32768 ]
}

@test "grok: the default model is the grok alias, and it earns the token bump" {
    FAKE_BODY='{"choices":[{"message":{"content":"x"}}]}'
    run_provider grok.sh "hi" XAI_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$(jq -r '.model' "$DATA_FILE")" = "grok-latest" ]
    [ "$(jq -r '.max_tokens' "$DATA_FILE")" -ge 32768 ]
}

@test "grok: an alias other than the default still gets the reasoning token bump" {
    FAKE_BODY='{"choices":[{"message":{"content":"x"}}]}'
    run_provider grok.sh "hi" XAI_API_KEY=k GROK_MODEL=grok-4-latest
    [ "$status" -eq 0 ]
    # An alias serves a reasoning model, whose thinking shares the cap with the
    # visible answer; the 2048 base would truncate the answer. Pinned to an alias
    # that is not the default, so the bump stays covered when the default moves.
    [ "$(jq -r '.max_tokens' "$DATA_FILE")" -ge 32768 ]
}

@test "gemini: an alias other than the default still gets the reasoning token bump" {
    FAKE_BODY='{"candidates":[{"content":{"parts":[{"text":"x"}]}}]}'
    run_provider gemini.sh "hi" GEMINI_API_KEY=k GEMINI_MODEL=gemini-flash-latest
    [ "$status" -eq 0 ]
    [ "$(jq -r '.generationConfig.maxOutputTokens' "$DATA_FILE")" -ge 32768 ]
}

@test "openai: gpt-5.1 routes to chat/completions and parses content" {
    FAKE_BODY='{"choices":[{"message":{"content":"OAI_CHAT"}}]}'
    run_provider openai.sh "hi" OPENAI_API_KEY=k OPENAI_MODEL=gpt-5.1
    [ "$status" -eq 0 ]
    [ "$output" = "OAI_CHAT" ]
    grep -qF "https://api.openai.com/v1/chat/completions" "$ARGV_FILE"
    grep -qF "max_completion_tokens" "$DATA_FILE"
}

@test "openai: gpt-5.5-pro routes to v1/responses with a bumped token cap" {
    FAKE_BODY='{"output":[{"type":"message","content":[{"text":"OAI_RESP"}]}]}'
    run_provider openai.sh "hi" OPENAI_API_KEY=k OPENAI_MODEL=gpt-5.5-pro
    [ "$status" -eq 0 ]
    [ "$output" = "OAI_RESP" ]
    grep -qF "https://api.openai.com/v1/responses" "$ARGV_FILE"
    # 8x/32768 bump lands in the payload, not the base 2048
    [ "$(jq -r '.max_output_tokens' "$DATA_FILE")" -ge 32768 ]
}

@test "openai: a gpt-6 id routes to v1/responses with a bumped token cap" {
    FAKE_BODY='{"output":[{"type":"message","content":[{"text":"OAI_RESP"}]}]}'
    run_provider openai.sh "hi" OPENAI_API_KEY=k OPENAI_MODEL=gpt-6-astra
    [ "$status" -eq 0 ]
    [ "$output" = "OAI_RESP" ]
    grep -qF "https://api.openai.com/v1/responses" "$ARGV_FILE"
    [ "$(jq -r '.max_output_tokens' "$DATA_FILE")" -ge 32768 ]
}

@test "openai: surfaces .error.message on a failure body" {
    FAKE_BODY='{"error":{"message":"bad key"}}' FAKE_HTTP=401
    run_provider openai.sh "hi" OPENAI_API_KEY=k OPENAI_MODEL=gpt-5.1
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"Error from OpenAI: bad key"* ]]
}

@test "grok: extracts content and surfaces errors" {
    FAKE_BODY='{"choices":[{"message":{"content":"GROK_OK"}}]}'
    run_provider grok.sh "hi" XAI_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$output" = "GROK_OK" ]
}

@test "perplexity: extracts content and surfaces errors" {
    FAKE_BODY='{"output":[{"type":"search_results","results":[]},{"type":"message","content":[{"type":"output_text","text":"PPX_OK"}]}]}'
    run_provider perplexity.sh "hi" PERPLEXITY_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$output" = "PPX_OK" ]
}

# Sonar Chat Completions ended 2026-09-27: /chat/completions now answers 403
# chat_completions_not_available, and the Agent API rejects the old sonar-* model
# ids. The seat posts to /v1/agent and names a preset (or a provider/model id).
@test "perplexity: posts a preset to the Agent API with web search on" {
    FAKE_BODY='{"output":[{"type":"message","content":[{"type":"output_text","text":"PPX_OK"}]}]}'
    run_provider perplexity.sh "hi" PERPLEXITY_API_KEY=k
    [ "$status" -eq 0 ]
    grep -qxF 'https://api.perplexity.ai/v1/agent' "$ARGV_FILE"
    [ "$(jq -r '.preset' "$DATA_FILE")" = "low" ]
    [ "$(jq -r 'has("model")' "$DATA_FILE")" = "false" ]
    [ "$(jq -r 'has("temperature")' "$DATA_FILE")" = "false" ]
    [ "$(jq -r 'has("messages")' "$DATA_FILE")" = "false" ]
    [ "$(jq -r '.input' "$DATA_FILE")" = "hi" ]
    [ -n "$(jq -r '.instructions // empty' "$DATA_FILE")" ]
    [ "$(jq -r '.tools[0].type' "$DATA_FILE")" = "web_search" ]
    # Reasoning presets share the output budget with their thinking, as sonar-reasoning-pro did
    [ "$(jq -r '.max_output_tokens' "$DATA_FILE")" -ge 32768 ]
}

@test "perplexity: a provider/model id is sent as model, not preset" {
    FAKE_BODY='{"output":[{"type":"message","content":[{"type":"output_text","text":"PPX_OK"}]}]}'
    run_provider perplexity.sh "hi" PERPLEXITY_API_KEY=k PERPLEXITY_MODEL=perplexity/sonar COUNCIL_MAX_TOKENS=2048
    [ "$status" -eq 0 ]
    [ "$(jq -r '.model' "$DATA_FILE")" = "perplexity/sonar" ]
    [ "$(jq -r 'has("preset")' "$DATA_FILE")" = "false" ]
    [ "$(jq -r '.max_output_tokens' "$DATA_FILE")" = "2048" ]
}

@test "perplexity: the fast preset is sent as preset with the configured cap unbumped" {
    FAKE_BODY='{"output":[{"type":"message","content":[{"type":"output_text","text":"PPX_OK"}]}]}'
    run_provider perplexity.sh "hi" PERPLEXITY_API_KEY=k PERPLEXITY_MODEL=fast COUNCIL_MAX_TOKENS=2048
    [ "$status" -eq 0 ]
    [ "$(jq -r '.preset' "$DATA_FILE")" = "fast" ]
    [ "$(jq -r 'has("model")' "$DATA_FILE")" = "false" ]
    [ "$(jq -r '.max_output_tokens' "$DATA_FILE")" = "2048" ]
}

# The Agent API answers a pre-migration id with a 400 that names no replacement
# ("validation failed: model \"sonar-reasoning-pro\" is not supported", seen
# 2026-10-19), so the seat refuses it before spending a request.
@test "perplexity: a retired sonar id is refused before any request, naming its preset" {
    FAKE_BODY='{"output":[{"type":"message","content":[{"type":"output_text","text":"PPX_OK"}]}]}'
    run_provider perplexity.sh "hi" PERPLEXITY_API_KEY=k PERPLEXITY_MODEL=sonar-reasoning-pro
    [ "$status" -eq 1 ]
    [ "$output" = "" ]
    [ "$stderr" = "Error: PERPLEXITY_MODEL=sonar-reasoning-pro is a retired Sonar id; use low, another Agent API preset or a provider/model id" ]
    [ ! -s "$ARGV_FILE" ]
}

@test "perplexity: a value that is neither a preset nor a provider/model id is refused" {
    FAKE_BODY='{"output":[{"type":"message","content":[{"type":"output_text","text":"PPX_OK"}]}]}'
    run_provider perplexity.sh "hi" PERPLEXITY_API_KEY=k PERPLEXITY_MODEL=hgih
    [ "$status" -eq 1 ]
    [ "$stderr" = "Error: PERPLEXITY_MODEL=hgih is not an Agent API preset (fast, low, medium, high, xhigh) or a provider/model id" ]
    [ ! -s "$ARGV_FILE" ]
}

@test "perplexity: the recency filter rides on the web_search tool" {
    FAKE_BODY='{"output":[{"type":"message","content":[{"type":"output_text","text":"PPX_OK"}]}]}'
    run_provider perplexity.sh "hi" PERPLEXITY_API_KEY=k PERPLEXITY_RECENCY=week
    [ "$status" -eq 0 ]
    [ "$(jq -r '.tools[0].filters.search_recency_filter' "$DATA_FILE")" = "week" ]
    [ "$(jq -r 'has("search_recency_filter")' "$DATA_FILE")" = "false" ]
}

@test "perplexity: joins every output_text part of the message item" {
    FAKE_BODY='{"output":[{"type":"search_results","results":[]},{"type":"message","content":[{"type":"output_text","text":"PART1 "},{"type":"output_text","text":"PART2"}]}]}'
    run_provider perplexity.sh "hi" PERPLEXITY_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$output" = "PART1 PART2" ]
}

@test "perplexity: surfaces .error.message on a failure body" {
    FAKE_BODY='{"error":{"message":"bad key","type":"invalid_api_key"}}' FAKE_HTTP=401
    run_provider perplexity.sh "hi" PERPLEXITY_API_KEY=k
    [ "$status" -eq 1 ]
    [ "$stderr" = "Error from Perplexity: bad key" ]
}

# A reasoning preset can spend the whole max_output_tokens on thinking and stop
# before writing a message item. The body is the only record of why.
@test "perplexity: a 200 with no message item prints the raw body after the incomplete warning" {
    FAKE_BODY='{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"type":"search_results","results":[]},{"type":"reasoning"}]}'
    run_provider perplexity.sh "hi" PERPLEXITY_API_KEY=k
    [ "$status" -eq 1 ]
    [ "$output" = "" ]
    [ "$stderr" = "Warning from Perplexity: response incomplete (max_output_tokens), the answer may be cut off
Error from Perplexity: Unable to parse response
Raw response: $FAKE_BODY" ]
}

@test "perplexity: a message item whose content is not an array prints the raw body" {
    FAKE_BODY='{"status":"completed","output":[{"type":"message","content":"flat text"}]}'
    run_provider perplexity.sh "hi" PERPLEXITY_API_KEY=k
    [ "$status" -eq 1 ]
    [ "$stderr" = "Error from Perplexity: Unable to parse response
Raw response: $FAKE_BODY" ]
}

# A proxy or captive portal can answer 200 with a page of its own.
@test "perplexity: a non-JSON 200 prints the raw body instead of dying in jq" {
    FAKE_BODY='<html>gateway</html>'
    run_provider perplexity.sh "hi" PERPLEXITY_API_KEY=k
    [ "$status" -eq 1 ]
    [ "$stderr" = "Error from Perplexity: Unable to parse response
Raw response: <html>gateway</html>" ]
}

# The orchestrator merges stderr into the answer, so the warning travels with
# the cut-off text into the council's output.
@test "perplexity: an incomplete answer is printed with a warning naming the reason" {
    FAKE_BODY='{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"type":"message","content":[{"type":"output_text","text":"Half an ans"}]}]}'
    run_provider perplexity.sh "hi" PERPLEXITY_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$output" = "Half an ans" ]
    [ "$stderr" = "Warning from Perplexity: response incomplete (max_output_tokens), the answer may be cut off" ]
}

# ---- secret + payload hygiene (findings #14, #6, #4 provider hop) ----

@test "gemini: API key never appears in the process argv" {
    FAKE_BODY='{"candidates":[{"content":{"parts":[{"text":"x"}]}}]}'
    run_provider gemini.sh "hi" GEMINI_API_KEY=SEKRET_GEMINI
    [ "$status" -eq 0 ]
    run ! grep -qF "SEKRET_GEMINI" "$ARGV_FILE"
    grep -qF "SEKRET_GEMINI" "$CONFIG_FILE"
}

@test "openai: bearer key never appears in the process argv" {
    FAKE_BODY='{"choices":[{"message":{"content":"x"}}]}'
    run_provider openai.sh "hi" OPENAI_API_KEY=SEKRET_OAI OPENAI_MODEL=gpt-5.1
    [ "$status" -eq 0 ]
    run ! grep -qF "SEKRET_OAI" "$ARGV_FILE"
    grep -qF "SEKRET_OAI" "$CONFIG_FILE"
}

@test "grok: bearer key never appears in the process argv" {
    FAKE_BODY='{"choices":[{"message":{"content":"x"}}]}'
    run_provider grok.sh "hi" XAI_API_KEY=SEKRET_GROK
    [ "$status" -eq 0 ]
    run ! grep -qF "SEKRET_GROK" "$ARGV_FILE"
    grep -qF "SEKRET_GROK" "$CONFIG_FILE"
}

@test "perplexity: bearer key never appears in the process argv" {
    FAKE_BODY='{"output":[{"type":"message","content":[{"type":"output_text","text":"x"}]}]}'
    run_provider perplexity.sh "hi" PERPLEXITY_API_KEY=SEKRET_PPX
    [ "$status" -eq 0 ]
    run ! grep -qF "SEKRET_PPX" "$ARGV_FILE"
    grep -qF "SEKRET_PPX" "$CONFIG_FILE"
}

@test "gemini: request payload is sent off-argv via a file" {
    FAKE_BODY='{"candidates":[{"content":{"parts":[{"text":"x"}]}}]}'
    run_provider gemini.sh "UNIQUE_PROMPT_MARKER_42" GEMINI_API_KEY=k
    [ "$status" -eq 0 ]
    run ! grep -qF "UNIQUE_PROMPT_MARKER_42" "$ARGV_FILE"
    grep -qF "UNIQUE_PROMPT_MARKER_42" "$DATA_FILE"
}

@test "gemini: injects inlineData when given an image" {
    FAKE_BODY='{"candidates":[{"content":{"parts":[{"text":"ok"}]}}]}'
    local bf="${BATS_TEST_TMPDIR}/b64"; printf 'QUJD' > "$bf"   # "ABC"
    run --separate-stderr env PATH="${FAKE_DIR}:$PATH" \
        FAKE_ARGV_FILE="$ARGV_FILE" FAKE_CONFIG_FILE="$CONFIG_FILE" \
        FAKE_DATA_FILE="$DATA_FILE" FAKE_BODY="$FAKE_BODY" FAKE_HTTP=200 \
        COUNCIL_RETRY_DELAY=0 GEMINI_API_KEY=k \
        bash "$PROVIDERS/gemini.sh" "hi" --image-file "$bf" --image-mime image/png
    [ "$status" -eq 0 ]
    grep -qF 'inlineData' "$DATA_FILE"
    grep -qF 'image/png' "$DATA_FILE"
    grep -qF 'QUJD' "$DATA_FILE"
}

@test "openai: Responses path injects input_image (string image_url)" {
    FAKE_BODY='{"output":[{"type":"message","content":[{"text":"ok"}]}]}'
    local bf="${BATS_TEST_TMPDIR}/b64"; printf 'QUJD' > "$bf"
    run --separate-stderr env PATH="${FAKE_DIR}:$PATH" \
        FAKE_ARGV_FILE="$ARGV_FILE" FAKE_CONFIG_FILE="$CONFIG_FILE" \
        FAKE_DATA_FILE="$DATA_FILE" FAKE_BODY="$FAKE_BODY" FAKE_HTTP=200 \
        COUNCIL_RETRY_DELAY=0 OPENAI_API_KEY=k \
        bash "$PROVIDERS/openai.sh" "hi" --image-file "$bf" --image-mime image/png
    [ "$status" -eq 0 ]
    grep -qF 'input_image' "$DATA_FILE"
    grep -qF 'data:image/png;base64,QUJD' "$DATA_FILE"
}

@test "openai: Chat path injects image_url object" {
    FAKE_BODY='{"choices":[{"message":{"content":"ok"}}]}'
    local bf="${BATS_TEST_TMPDIR}/b64"; printf 'QUJD' > "$bf"
    run --separate-stderr env PATH="${FAKE_DIR}:$PATH" \
        FAKE_ARGV_FILE="$ARGV_FILE" FAKE_CONFIG_FILE="$CONFIG_FILE" \
        FAKE_DATA_FILE="$DATA_FILE" FAKE_BODY="$FAKE_BODY" FAKE_HTTP=200 \
        COUNCIL_RETRY_DELAY=0 OPENAI_API_KEY=k OPENAI_MODEL=gpt-5.1 \
        bash "$PROVIDERS/openai.sh" "hi" --image-file "$bf" --image-mime image/png
    [ "$status" -eq 0 ]
    grep -qF 'image_url' "$DATA_FILE"
    grep -qF 'data:image/png;base64,QUJD' "$DATA_FILE"
}

@test "grok: injects image_url object when given an image" {
    FAKE_BODY='{"choices":[{"message":{"content":"ok"}}]}'
    local bf="${BATS_TEST_TMPDIR}/b64"; printf 'QUJD' > "$bf"
    run --separate-stderr env PATH="${FAKE_DIR}:$PATH" \
        FAKE_ARGV_FILE="$ARGV_FILE" FAKE_CONFIG_FILE="$CONFIG_FILE" \
        FAKE_DATA_FILE="$DATA_FILE" FAKE_BODY="$FAKE_BODY" FAKE_HTTP=200 \
        COUNCIL_RETRY_DELAY=0 XAI_API_KEY=k \
        bash "$PROVIDERS/grok.sh" "hi" --image-file "$bf" --image-mime image/png
    [ "$status" -eq 0 ]
    grep -qF 'image_url' "$DATA_FILE"
    grep -qF 'data:image/png;base64,QUJD' "$DATA_FILE"
}

@test "perplexity: injects an input_image part when given an image" {
    FAKE_BODY='{"output":[{"type":"message","content":[{"type":"output_text","text":"ok"}]}]}'
    local bf="${BATS_TEST_TMPDIR}/b64"; printf 'QUJD' > "$bf"
    run --separate-stderr env PATH="${FAKE_DIR}:$PATH" \
        FAKE_ARGV_FILE="$ARGV_FILE" FAKE_CONFIG_FILE="$CONFIG_FILE" \
        FAKE_DATA_FILE="$DATA_FILE" FAKE_BODY="$FAKE_BODY" FAKE_HTTP=200 \
        COUNCIL_RETRY_DELAY=0 PERPLEXITY_API_KEY=k \
        bash "$PROVIDERS/perplexity.sh" "hi" --image-file "$bf" --image-mime image/png
    [ "$status" -eq 0 ]
    [ "$(jq -r '.input[0].content[0].text' "$DATA_FILE")" = "hi" ]
    [ "$(jq -r '.input[0].content[1].type' "$DATA_FILE")" = "input_image" ]
    [ "$(jq -r '.input[0].content[1].image_url' "$DATA_FILE")" = "data:image/png;base64,QUJD" ]
}

@test "perplexity: injects an input_image part with a recency filter set" {
    FAKE_BODY='{"output":[{"type":"message","content":[{"type":"output_text","text":"ok"}]}]}'
    local bf="${BATS_TEST_TMPDIR}/b64"; printf 'QUJD' > "$bf"
    run --separate-stderr env PATH="${FAKE_DIR}:$PATH" \
        FAKE_ARGV_FILE="$ARGV_FILE" FAKE_CONFIG_FILE="$CONFIG_FILE" \
        FAKE_DATA_FILE="$DATA_FILE" FAKE_BODY="$FAKE_BODY" FAKE_HTTP=200 \
        COUNCIL_RETRY_DELAY=0 PERPLEXITY_API_KEY=k PERPLEXITY_RECENCY=week \
        bash "$PROVIDERS/perplexity.sh" "hi" --image-file "$bf" --image-mime image/png
    [ "$status" -eq 0 ]
    [ "$(jq -r '.input[0].content[1].image_url' "$DATA_FILE")" = "data:image/png;base64,QUJD" ]
    [ "$(jq -r '.tools[0].filters.search_recency_filter' "$DATA_FILE")" = "week" ]
}

@test "provider_vision_capable: kimi reads images on its default model" {
    # kimi.sh has built the OpenAI-shaped image_url payload all along; only this
    # table said otherwise, so the council routed images away from a provider
    # that could read them — and kimi-cli, whose only route is through kimi,
    # answered text-only as a consequence. Verified against the live model:
    # moonshotai/kimi-k3 is text+image+video and answers questions posed in an
    # image. kimi-k2 and its variants are text-only, hence the opt-in on override.
    source "${LIB_DIR}/providers.sh"
    provider_vision_capable kimi
    # kimi-cli is a CLI: it cannot take an image, and reaches one only by
    # routing to kimi. Claiming otherwise hands the base64 to a binary that
    # has no argument for it.
    run ! provider_vision_capable kimi-cli
    KIMI_MODEL=kimi-k2 run ! provider_vision_capable kimi
    KIMI_MODEL=kimi-k2 KIMI_VISION=1 provider_vision_capable kimi
}

# The seat allowlist is the providers/ directory itself: a name is allowed when
# it is a plain word and a script answers for it, so adding a provider script
# allows its seat and no second list can drift from the registry.
@test "provider_allowlisted: every script in providers/ is allowed by its name" {
    source "${LIB_DIR}/providers.sh"
    local script name
    for script in "${PROVIDERS}"/*.sh; do
        name=$(basename "$script" .sh)
        provider_allowlisted "$name" || { echo "refused: $name"; return 1; }
    done
    provider_allowlisted codex
    provider_allowlisted grok-cli
}

@test "provider_allowlisted: a name with no script is refused" {
    source "${LIB_DIR}/providers.sh"
    run ! provider_allowlisted nosuchseat
    run ! provider_allowlisted openrouter-1
    run ! provider_allowlisted ""
}

# The name is spliced into a script path, so anything that is not a plain word
# is refused before the filesystem is asked, even when a file would match.
@test "provider_allowlisted: a path, a dot name or an odd spelling is refused" {
    source "${LIB_DIR}/providers.sh"
    run ! provider_allowlisted ../../evil
    run ! provider_allowlisted ../providers/codex
    run ! provider_allowlisted providers/codex
    run ! provider_allowlisted ./codex
    run ! provider_allowlisted Codex
    run ! provider_allowlisted codex.sh
    run ! provider_allowlisted -codex
    run ! provider_allowlisted c
    run ! provider_allowlisted $'codex\n'
    run ! provider_allowlisted 'codex '
}

@test "provider_vision_capable: true for gemini/openai/grok/perplexity, false for the rest" {
    source "${LIB_DIR}/providers.sh"
    provider_vision_capable gemini
    provider_vision_capable openai
    provider_vision_capable grok
    provider_vision_capable perplexity
    run ! provider_vision_capable codex
    ! provider_vision_capable antigravity
}

# ---- model-unavailable signalling: exit 3, not exit 1 ----

@test "grok: a 403 region block exits 3" {
    # Real xAI shape: .error is a bare string, .code sits at the top level.
    FAKE_BODY='{"code":"permission-denied","error":"The model grok-4.5 is not available in your region."}' FAKE_HTTP=403
    run_provider grok.sh "hi" XAI_API_KEY=k
    [ "$status" -eq 3 ]
    [[ "$stderr" == *"not available in your region"* ]]
}

@test "grok: a 401 bad key still exits 1" {
    FAKE_BODY='{"code":"unauthenticated","error":"Incorrect API key provided."}' FAKE_HTTP=401
    run_provider grok.sh "hi" XAI_API_KEY=k
    [ "$status" -eq 1 ]
}

@test "openai: a 404 model_not_found exits 3" {
    FAKE_BODY='{"error":{"message":"The model does not exist or you do not have access to it.","code":"model_not_found"}}' FAKE_HTTP=404
    run_provider openai.sh "hi" OPENAI_API_KEY=k
    [ "$status" -eq 3 ]
}

@test "gemini: a 404 NOT_FOUND exits 3" {
    FAKE_BODY='{"error":{"code":404,"message":"models/x is not found for API version v1beta.","status":"NOT_FOUND"}}' FAKE_HTTP=404
    run_provider gemini.sh "hi" GEMINI_API_KEY=k
    [ "$status" -eq 3 ]
}

@test "perplexity: a 400 invalid model exits 3" {
    FAKE_BODY='{"error":{"message":"Invalid model '\''x'\''.","type":"invalid_model","code":400}}' FAKE_HTTP=400
    run_provider perplexity.sh "hi" PERPLEXITY_API_KEY=k
    [ "$status" -eq 3 ]
}

@test "perplexity: a 500 server error still exits 1" {
    FAKE_BODY='{"error":{"message":"Internal server error."}}' FAKE_HTTP=500
    run_provider perplexity.sh "hi" PERPLEXITY_API_KEY=k COUNCIL_MAX_RETRIES=0
    [ "$status" -eq 1 ]
}

@test "openai: a bare-string .error on a 502 does not crash the extractor" {
    # A gateway/proxy body can carry .error as a bare string rather than an
    # object; .error.message on a string raises a jq error that // cannot
    # catch, and that would abort the script before is_model_unavailable_error runs.
    FAKE_BODY='{"error":"upstream gateway error"}' FAKE_HTTP=502
    run_provider openai.sh "hi" OPENAI_API_KEY=k COUNCIL_MAX_RETRIES=0
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"upstream gateway error"* ]]
}

@test "perplexity: a bare-string .error on a 502 does not crash the extractor" {
    FAKE_BODY='{"error":"upstream gateway error"}' FAKE_HTTP=502
    run_provider perplexity.sh "hi" PERPLEXITY_API_KEY=k COUNCIL_MAX_RETRIES=0
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"upstream gateway error"* ]]
}

# ---- kimi (Moonshot) ----

@test "kimi: extracts content and surfaces errors" {
    FAKE_BODY='{"choices":[{"message":{"content":"KIMI_OK"}}]}'
    run_provider kimi.sh "hi" KIMI_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$output" = "KIMI_OK" ]
}

@test "kimi: missing key fails before any request" {
    FAKE_BODY='{"choices":[{"message":{"content":"x"}}]}'
    run_provider kimi.sh "hi"
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"KIMI_API_KEY not set"* ]]
    assert_blank "$(cat "$ARGV_FILE")"
}

@test "kimi: MOONSHOT_API_KEY is accepted as an alias" {
    FAKE_BODY='{"choices":[{"message":{"content":"ALIAS_OK"}}]}'
    run_provider kimi.sh "hi" MOONSHOT_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$output" = "ALIAS_OK" ]
}

@test "kimi: routes to the Moonshot chat-completions endpoint" {
    FAKE_BODY='{"choices":[{"message":{"content":"x"}}]}'
    run_provider kimi.sh "hi" KIMI_API_KEY=k
    [ "$status" -eq 0 ]
    grep -qF "https://api.moonshot.ai/v1/chat/completions" "$ARGV_FILE"
}

@test "kimi: bearer key never appears in the process argv" {
    FAKE_BODY='{"choices":[{"message":{"content":"x"}}]}'
    run_provider kimi.sh "hi" KIMI_API_KEY=SEKRET_KIMI
    [ "$status" -eq 0 ]
    run ! grep -qF "SEKRET_KIMI" "$ARGV_FILE"
    grep -qF "SEKRET_KIMI" "$CONFIG_FILE"
}

@test "kimi: request payload is sent off-argv via a file" {
    FAKE_BODY='{"choices":[{"message":{"content":"x"}}]}'
    run_provider kimi.sh "UNIQUE_KIMI_MARKER_77" KIMI_API_KEY=k
    [ "$status" -eq 0 ]
    run ! grep -qF "UNIQUE_KIMI_MARKER_77" "$ARGV_FILE"
    grep -qF "UNIQUE_KIMI_MARKER_77" "$DATA_FILE"
}

@test "kimi: an unavailable model exits 3, an ordinary error exits 1" {
    FAKE_BODY='{"error":{"message":"model not found","type":"invalid_request_error"}}'
    FAKE_HTTP=404 run_provider kimi.sh "hi" KIMI_API_KEY=k
    [ "$status" -eq 3 ]

    FAKE_BODY='{"error":{"message":"invalid api key"}}'
    FAKE_HTTP=401 run_provider kimi.sh "hi" KIMI_API_KEY=k
    [ "$status" -eq 1 ]
}

# ---- openrouter ----
#
# OpenRouter is the one seat whose errors can arrive with HTTP 200: the body
# carries {"error":{"code":N}} and no .choices. ensure_error_body stamps
# .http_status only on a wire status >= 400 (retry.sh:51), so on that path
# is_model_unavailable_error is structurally blind — hence this seat classifies
# on .error.code first, falling back to .http_status.

@test "openrouter: a 404 carried inside an HTTP 200 exits 3" {
    FAKE_BODY='{"error":{"code":404,"message":"No endpoints found for anthropic/claude-sonnet-4.6."}}'
    FAKE_HTTP=200 run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k
    [ "$status" -eq 3 ]
    assert_not_blank "$stderr"
}

@test "openrouter: a wire 404 exits 3, and 401 does not" {
    FAKE_BODY='{"error":{"message":"No endpoints found for anthropic/claude-sonnet-5."}}'
    FAKE_HTTP=404 run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k
    [ "$status" -eq 3 ]

    # The key, not the model, is the fault; the fallback model shares the key.
    FAKE_BODY='{"error":{"code":401,"message":"User not found."}}'
    FAKE_HTTP=401 run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k
    [ "$status" -eq 1 ]
}

@test "openrouter: a non-numeric error code does not shadow the wire status" {
    # `//` in jq falls through on null, not on a non-empty string, so a passthrough
    # code like "model_not_found" would hide the 404 that ensure_error_body stamped
    # and cost the run its one durable wrong-slug signal.
    FAKE_BODY='{"error":{"code":"model_not_found","message":"anthropic/nope is not a valid model id"}}'
    FAKE_HTTP=404 run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k
    [ "$status" -eq 3 ]
}

@test "openrouter: an upstream's own wrong-model wording exits 3 like the router's" {
    # The router passes some upstream 400s through in the vendor's words, and
    # the phrasing list is the one is_model_unavailable_error uses, so a wording
    # that earns exit 3 on a direct seat earns it here.
    FAKE_BODY='{"error":{"message":"The model `openai/gpt-nope` does not exist or you do not have access to it.","code":400}}'
    FAKE_HTTP=400 run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k
    [ "$status" -eq 3 ]
}

@test "openrouter: the 400 that names an invalid model id exits 3" {
    # Verified against the live API: an unknown slug comes back 400, not the 404
    # the design assumed, with .error.code 400 and the wire status agreeing.
    FAKE_BODY='{"error":{"message":"anthropic/claude-sonnet-does-not-exist-99 is not a valid model ID","code":400},"user_id":"user_x"}'
    FAKE_HTTP=400 run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k
    [ "$status" -eq 3 ]
}

@test "openrouter: an ordinary 400 is not a model verdict" {
    # 400 also covers plain bad parameters. Treating the whole class as
    # model-unavailable would spend a fallback call on a request that is
    # malformed whichever model receives it.
    FAKE_BODY='{"error":{"message":"max_tokens must be at least 1","code":400}}'
    FAKE_HTTP=400 run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k
    [ "$status" -eq 1 ]
}

@test "openrouter: a 403 moderation block exits 1, not 3" {
    # OpenRouter answers 403 for a prompt its moderation flagged — a property of
    # the input, not the model. is_model_unavailable_error maps a wire 403 to
    # exit 3 (retry.sh:151), which would spend a fallback call re-sending the
    # same flagged prompt.
    FAKE_BODY='{"error":{"code":403,"message":"Input flagged by moderation.","metadata":{"reasons":["harassment"]}}}'
    FAKE_HTTP=403 run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"moderation"* ]]
}

@test "openrouter: an exhausted balance exits 1 and names where to top up" {
    # The fallback model draws on the same wallet, so a different model cannot
    # help; the user has to act, which means the message has to say what to do.
    FAKE_BODY='{"error":{"code":402,"message":"Insufficient credits."}}'
    FAKE_HTTP=402 run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"openrouter.ai/credits"* ]]
}

@test "openrouter: transient failures exit 1 so no 24h verdict is recorded" {
    local code
    for code in 429 500 502 503 504; do
        FAKE_BODY="{\"error\":{\"code\":${code},\"message\":\"transient\"}}"
        FAKE_HTTP=$code run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k COUNCIL_MAX_RETRIES=0
        [ "$status" -eq 1 ]
    done
}

@test "openrouter: a 200 whose content is null is an error, not an answer" {
    # jq -r on a missing .choices prints the literal "null" and exits 0, so
    # without the // empty guard this body becomes a fabricated council vote.
    FAKE_BODY='{"id":"gen-1","choices":[{"message":{"content":null}}]}'
    FAKE_HTTP=200 run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k
    [ "$status" -eq 1 ]
    [[ "$output" != *"null"* ]]
    assert_not_blank "$stderr"
}

@test "openrouter: a bare-string .error does not crash the extractor" {
    FAKE_BODY='{"error":"upstream is down"}'
    FAKE_HTTP=502 run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k COUNCIL_MAX_RETRIES=0
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"upstream is down"* ]]
}

@test "openrouter: a mid-generation provider error on the choice is named" {
    # Documented shape: an error after the model has begun producing output
    # comes back HTTP 200 with the error on the choice, not at the top level,
    # so the top-level read alone sees an empty answer and no error.
    FAKE_BODY='{"choices":[{"message":{"role":"assistant","content":""},"finish_reason":"error","error":{"code":502,"message":"Provider disconnected mid-stream"}}]}'
    FAKE_HTTP=200 run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"Provider disconnected mid-stream"* ]]
    [[ "$stderr" != *"Unknown error"* ]]
}

@test "openrouter: a bare-string error on the choice does not crash the extractor" {
    # The documented choice-level error is an object, but the top-level one is
    # a bare string for some upstreams; indexing a string raises in jq, which
    # under pipefail would kill the script before it printed anything at all.
    FAKE_BODY='{"choices":[{"message":{"content":""},"error":"upstream disconnected"}]}'
    FAKE_HTTP=200 run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"upstream disconnected"* ]]
}

@test "openrouter: an empty 200 names the finish reason and the reasoning spend" {
    # A routed reasoning model that spends its whole budget thinking answers
    # 200 with empty content and no error at all; "Unknown error" hides which
    # of the three empty-answer causes it was.
    FAKE_BODY='{"choices":[{"message":{"role":"assistant","content":""},"finish_reason":"length"}],"usage":{"completion_tokens":2048,"completion_tokens_details":{"reasoning_tokens":2048}}}'
    FAKE_HTTP=200 run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"finish_reason: length"* ]]
    [[ "$stderr" == *"reasoning tokens: 2048/2048"* ]]
}

@test "openrouter: an answer left in the reasoning field is reported by its size" {
    # An upstream that returns the answer only as reasoning stops cleanly with
    # empty content — indistinguishable from a truncation unless the reasoning
    # length is reported.
    FAKE_BODY='{"choices":[{"message":{"role":"assistant","content":"","reasoning":"the answer"},"finish_reason":"stop"}]}'
    FAKE_HTTP=200 run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"finish_reason: stop"* ]]
    [[ "$stderr" == *"reasoning chars: 10"* ]]
}

@test "openrouter: a scalar choices[0] does not crash the extractor" {
    # Indexing a string raises in jq and kills the seat under pipefail before
    # any error line is printed, which is the failure this branch exists to
    # prevent. No known producer sends this shape; the guard is robustness.
    FAKE_BODY='{"choices":["hi"]}'
    FAKE_HTTP=200 run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k
    [ "$status" -eq 1 ]
    assert_not_blank "$stderr"
}

@test "openrouter: missing key fails before any request" {
    FAKE_BODY='{"choices":[{"message":{"content":"x"}}]}'
    run_provider openrouter.sh "hi"
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"OPENROUTER_API_KEY"* ]]
    [ ! -s "$ARGV_FILE" ]
}

@test "openrouter: extracts content and posts the pinned default to the router" {
    FAKE_BODY='{"choices":[{"message":{"content":"OR_OK"}}],"model":"anthropic/claude-fable-5.2"}'
    run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$output" = "OR_OK" ]
    grep -qF "https://openrouter.ai/api/v1/chat/completions" "$ARGV_FILE"
    [[ "$(jq -r '.model' "$DATA_FILE")" == "anthropic/claude-fable-5.2" ]]
}

@test "openrouter: a numbered seat posts its own roster model, not the default" {
    # The orchestrator resolves openrouter-2 to this same script, so without
    # COUNCIL_SEAT every seat would post the default while three headers claimed
    # three different models — every hermetic test green, every label a lie.
    FAKE_BODY='{"choices":[{"message":{"content":"x"}}]}'
    run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k \
        OPENROUTER_MODELS=deepseek/deepseek-v3.2,z-ai/glm-5.3,qwen/qwen3-max \
        COUNCIL_SEAT=openrouter-2
    [ "$status" -eq 0 ]
    [[ "$(jq -r '.model' "$DATA_FILE")" == "z-ai/glm-5.3" ]]
}

@test "openrouter: a COUNCIL_SEAT naming another provider cannot retarget this one" {
    # COUNCIL_SEAT is orchestrator state. A stale value left in a user's shell
    # must not decide which model the single seat queries.
    FAKE_BODY='{"choices":[{"message":{"content":"x"}}]}'
    run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k COUNCIL_SEAT=gemini
    [ "$status" -eq 0 ]
    [[ "$(jq -r '.model' "$DATA_FILE")" == "anthropic/claude-fable-5.2" ]]
}

@test "openrouter: sends a reasoning budget by default" {
    # max_tokens caps thinking plus answer together, which is why a starved
    # model answers with nothing. reasoning.max_tokens caps the thinking alone,
    # so a model that would think for 20k tokens on a long prompt (glm-5.3-flash
    # did, and ran to the 900 s mark) still has room to answer inside the
    # council's timeout.
    FAKE_BODY='{"choices":[{"message":{"content":"x"}}]}'
    run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$(jq -r '.reasoning.max_tokens' "$DATA_FILE")" -eq 8000 ]
}

@test "openrouter: OPENROUTER_REASONING_TOKENS overrides the budget" {
    FAKE_BODY='{"choices":[{"message":{"content":"x"}}]}'
    run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k OPENROUTER_REASONING_TOKENS=4000
    [ "$status" -eq 0 ]
    [ "$(jq -r '.reasoning.max_tokens' "$DATA_FILE")" -eq 4000 ]
}

@test "openrouter: OPENROUTER_REASONING_TOKENS=0 sends no budget at all" {
    # Zero means "the model decides", the same policy the gemini seat defaults
    # to; the field is absent rather than sent as 0, which some upstreams would
    # read as "no reasoning".
    FAKE_BODY='{"choices":[{"message":{"content":"x"}}]}'
    run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k OPENROUTER_REASONING_TOKENS=0
    [ "$status" -eq 0 ]
    [[ "$(jq -r 'has("reasoning")' "$DATA_FILE")" == "false" ]]
}

@test "openrouter: a non-numeric OPENROUTER_REASONING_TOKENS fails before any request" {
    FAKE_BODY='{"choices":[{"message":{"content":"x"}}]}'
    run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k OPENROUTER_REASONING_TOKENS=lots
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"OPENROUTER_REASONING_TOKENS"* ]]
    [ ! -s "$DATA_FILE" ]
}

@test "openrouter: sends one model id and never asks the router to switch models" {
    # models[] or route:"fallback" let OpenRouter answer as a different model
    # than the one the council labels, caches and synthesizes under.
    FAKE_BODY='{"choices":[{"message":{"content":"x"}}]}'
    run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k
    [ "$status" -eq 0 ]
    [[ "$(jq -r '.model | type' "$DATA_FILE")" == "string" ]]
    [[ "$(jq -r 'has("models")' "$DATA_FILE")" == "false" ]]
    [[ "$(jq -r 'has("route")' "$DATA_FILE")" == "false" ]]
}

@test "openrouter: the routed model is logged to stderr only under debug" {
    # run_provider_script merges provider stderr into stdout and stores the whole
    # capture as the answer, so anything written here on the success path is
    # cached and fed to synthesis as if the model had said it.
    FAKE_BODY='{"choices":[{"message":{"content":"OR_OK"}}],"model":"anthropic/claude-sonnet-5-20260115","provider":"Anthropic"}'
    run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$output" = "OR_OK" ]
    assert_blank "$stderr"

    run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k COUNCIL_DEBUG=1
    [ "$status" -eq 0 ]
    [ "$output" = "OR_OK" ]
    [[ "$stderr" == *"anthropic/claude-sonnet-5-20260115"* ]]
    # The budget is the knob a timed-out seat is debugged against, so the
    # header names it the way openai.sh names its effort.
    [[ "$stderr" == *"Reasoning budget: 8000"* ]]
}

@test "openrouter: every routed model earns the token bump, whatever its id" {
    # A name-pattern list on a router that seats arbitrary ids is whack-a-mole:
    # z-ai/glm-5.3-flash and xiaomi/mimo-v2.5 are reasoning models that matched
    # nothing, spent all 2048 tokens thinking, and answered with empty content.
    # The ceiling is cheap (the live API clamps an oversized max_tokens rather
    # than rejecting it), so the router bumps unconditionally.
    FAKE_BODY='{"choices":[{"message":{"content":"x"}}]}'
    local model
    for model in z-ai/glm-5.3-flash xiaomi/mimo-v2.5 deepseek/deepseek-r1 anthropic/claude-sonnet-5; do
        : > "$DATA_FILE"
        run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k "OPENROUTER_MODEL=$model"
        [ "$status" -eq 0 ]
        echo "model=$model max_tokens=$(jq -r '.max_tokens' "$DATA_FILE")"
        [ "$(jq -r '.max_tokens' "$DATA_FILE")" -ge 32768 ]
    done
}

@test "openrouter: COUNCIL_MAX_TOKENS still scales the bumped cap" {
    # The 8x arithmetic is tokens.bats' job; this proves the override reaches
    # the router's request now that no pattern sits between the two.
    FAKE_BODY='{"choices":[{"message":{"content":"x"}}]}'
    run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k COUNCIL_MAX_TOKENS=8192
    [ "$status" -eq 0 ]
    [ "$(jq -r '.max_tokens' "$DATA_FILE")" -eq 65536 ]
}

@test "openrouter: bearer key never appears in the process argv" {
    FAKE_BODY='{"choices":[{"message":{"content":"x"}}]}'
    run_provider openrouter.sh "hi" OPENROUTER_API_KEY=SEKRET_ORT
    run ! grep -qF "SEKRET_ORT" "$ARGV_FILE"
    grep -qF "SEKRET_ORT" "$CONFIG_FILE"
}

@test "openrouter: a stale COUNCIL_SEAT the roster cannot have leaves the default model" {
    # COUNCIL_SEAT is orchestrator state. A value left in a user's shell that is
    # not a seat this script can be must not reach the model lookup: openrouter-0
    # asks the roster for position -1, and a leading zero is not a number bash
    # will read as one.
    FAKE_BODY='{"choices":[{"message":{"content":"x"}}]}'
    local seat
    for seat in openrouter-0 openrouter-08 openrouter-1x; do
        # The fake curl appends, so each seat needs the payload file to itself.
        : > "$DATA_FILE"
        run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k \
            "OPENROUTER_MODELS=vendor/one,vendor/two,vendor/three" \
            "COUNCIL_SEAT=$seat"
        [ "$status" -eq 0 ]
        assert_blank "$stderr"
        echo "seat=$seat sent model=$(jq -r '.model' "$DATA_FILE")"
        [[ "$(jq -r '.model' "$DATA_FILE")" == 'anthropic/claude-fable-5.2' ]]
    done
}

@test "openrouter: injects image_url object when given an image" {
    FAKE_BODY='{"choices":[{"message":{"content":"x"}}]}'
    local bf="${BATS_TEST_TMPDIR}/b64"; printf 'QUJD' > "$bf"
    run --separate-stderr env PATH="${FAKE_DIR}:$PATH" \
        FAKE_ARGV_FILE="$ARGV_FILE" FAKE_CONFIG_FILE="$CONFIG_FILE" \
        FAKE_DATA_FILE="$DATA_FILE" FAKE_BODY="$FAKE_BODY" OPENROUTER_API_KEY=k \
        bash "$PROVIDERS/openrouter.sh" "hi" --image-file "$bf" --image-mime image/png
    [ "$status" -eq 0 ]
    grep -qF 'image_url' "$DATA_FILE"
    grep -qF 'data:image/png;base64,QUJD' "$DATA_FILE"
}

@test "openrouter: a large prompt never reaches jq's argv, model id intact" {
    # The id carries a slash and a leading tilde, the two shapes MSYS rewrites in
    # argv and env, so the Windows CI leg proves the model reaches the payload
    # unmangled rather than only that the prompt stayed off argv.
    FAKE_BODY='{"choices":[{"message":{"content":"OR_OK"}}]}'
    run_provider_with_prompt_file openrouter.sh OPENROUTER_API_KEY=k \
        'OPENROUTER_MODEL=~anthropic/claude-sonnet-latest'
    [ "$status" -eq 0 ]
    [ "$output" = "OR_OK" ]
    grep -qF "$PROMPT_LEAK_MARK" "$DATA_FILE"
    run ! grep -qF "$PROMPT_LEAK_MARK" "$JQ_ARGV_FILE"
    [[ "$(jq -r '.model' "$DATA_FILE")" == '~anthropic/claude-sonnet-latest' ]]
}

@test "provider_vision_capable: openrouter is capable by default, an override opts in" {
    source "${LIB_DIR}/providers.sh"
    provider_vision_capable openrouter
    OPENROUTER_MODEL=deepseek/deepseek-v3 run ! provider_vision_capable openrouter
    OPENROUTER_MODEL=deepseek/deepseek-v3 OPENROUTER_VISION=1 provider_vision_capable openrouter
}

@test "kimi: sends the only temperature its models accept" {
    # Every Moonshot model rejects any temperature but 1 with
    # "invalid temperature: only 1 is allowed for this model", so the 0.7 the
    # other providers use makes every kimi query fail against the real API.
    FAKE_BODY='{"choices":[{"message":{"content":"x"}}]}'
    run_provider kimi.sh "hi" KIMI_API_KEY=k
    [ "$status" -eq 0 ]
    [[ "$(jq -r '.temperature' "$DATA_FILE")" == "1" ]]
}

# ---- token usage: one record per call in COUNCIL_USAGE_FILE ----
#
# The record counts every prompt token in input (cached ones included) and
# every generated token in output (reasoning included); cached and reasoning
# are null when the vendor gave no split. Each body below gives every field a
# distinct value, so a swapped or dropped field changes the record.

USAGE_FILE_NAME="usage.json"

# Usage: run_provider_for_usage <script> [ENVVAR=value ...]; the record lands in $USAGE_FILE
run_provider_for_usage() {
    local script="$1"; shift
    USAGE_FILE="${BATS_TEST_TMPDIR}/${USAGE_FILE_NAME}"
    run_provider "$script" "hi" COUNCIL_USAGE_FILE="$USAGE_FILE" "$@"
}

@test "gemini: the call's tokens land in COUNCIL_USAGE_FILE, thinking counted in output" {
    FAKE_BODY='{"candidates":[{"content":{"parts":[{"text":"GEM_OK"}]}}],"usageMetadata":{"promptTokenCount":1200,"cachedContentTokenCount":300,"candidatesTokenCount":45,"thoughtsTokenCount":67,"totalTokenCount":1312}}'
    run_provider_for_usage gemini.sh GEMINI_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$output" = "GEM_OK" ]
    [ "$stderr" = "" ]
    [ "$(cat "$USAGE_FILE")" = '{"input":1200,"cached":300,"output":112,"reasoning":67}' ]
}

@test "gemini: a body with no usage writes no record, never zeros" {
    FAKE_BODY='{"candidates":[{"content":{"parts":[{"text":"GEM_OK"}]}}]}'
    run_provider_for_usage gemini.sh GEMINI_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$output" = "GEM_OK" ]
    [ ! -e "$USAGE_FILE" ]
}

@test "gemini: a split the body leaves out is null, not 0" {
    FAKE_BODY='{"candidates":[{"content":{"parts":[{"text":"GEM_OK"}]}}],"usageMetadata":{"promptTokenCount":1200,"candidatesTokenCount":45}}'
    run_provider_for_usage gemini.sh GEMINI_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$(cat "$USAGE_FILE")" = '{"input":1200,"cached":null,"output":45,"reasoning":null}' ]
}

@test "gemini: a billed 200 with no answer still records its tokens and still fails" {
    FAKE_BODY='{"candidates":[{"content":{"parts":[]},"finishReason":"MAX_TOKENS"}],"usageMetadata":{"promptTokenCount":1200,"candidatesTokenCount":0,"thoughtsTokenCount":8000,"totalTokenCount":9200}}'
    run_provider_for_usage gemini.sh GEMINI_API_KEY=k
    [ "$status" -eq 1 ]
    [ "$output" = "" ]
    [ "$(cat "$USAGE_FILE")" = '{"input":1200,"cached":null,"output":8000,"reasoning":8000}' ]
}

@test "gemini: a usage file that cannot be written changes neither the answer, stderr nor the exit" {
    FAKE_BODY='{"candidates":[{"content":{"parts":[{"text":"GEM_OK"}]}}],"usageMetadata":{"promptTokenCount":1200,"candidatesTokenCount":45}}'
    run_provider gemini.sh "hi" GEMINI_API_KEY=k COUNCIL_USAGE_FILE="${BATS_TEST_TMPDIR}/no-such-dir/usage.json"
    [ "$status" -eq 0 ]
    [ "$output" = "GEM_OK" ]
    [ "$stderr" = "" ]
}

@test "openai: a responses call's tokens land in COUNCIL_USAGE_FILE, reasoning inside output" {
    FAKE_BODY='{"output":[{"type":"message","content":[{"text":"OAI_RESP"}]}],"usage":{"input_tokens":900,"input_tokens_details":{"cached_tokens":250},"output_tokens":80,"output_tokens_details":{"reasoning_tokens":30},"total_tokens":980}}'
    run_provider_for_usage openai.sh OPENAI_API_KEY=k OPENAI_MODEL=gpt-6-astra
    [ "$status" -eq 0 ]
    [ "$output" = "OAI_RESP" ]
    [ "$(cat "$USAGE_FILE")" = '{"input":900,"cached":250,"output":80,"reasoning":30}' ]
}

@test "openai: a chat call's tokens land in COUNCIL_USAGE_FILE, reasoning inside completion" {
    FAKE_BODY='{"choices":[{"message":{"content":"OAI_CHAT"}}],"usage":{"prompt_tokens":700,"prompt_tokens_details":{"cached_tokens":150},"completion_tokens":60,"completion_tokens_details":{"reasoning_tokens":20},"total_tokens":760}}'
    run_provider_for_usage openai.sh OPENAI_API_KEY=k OPENAI_MODEL=gpt-5.1
    [ "$status" -eq 0 ]
    [ "$output" = "OAI_CHAT" ]
    [ "$(cat "$USAGE_FILE")" = '{"input":700,"cached":150,"output":60,"reasoning":20}' ]
}

@test "grok: the call's tokens land in COUNCIL_USAGE_FILE, reasoning counted apart from completion" {
    FAKE_BODY='{"choices":[{"message":{"content":"GROK_OK"}}],"usage":{"prompt_tokens":800,"prompt_tokens_details":{"cached_tokens":120},"completion_tokens":50,"completion_tokens_details":{"reasoning_tokens":70},"total_tokens":920}}'
    run_provider_for_usage grok.sh XAI_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$output" = "GROK_OK" ]
    [ "$(cat "$USAGE_FILE")" = '{"input":800,"cached":120,"output":120,"reasoning":70}' ]
}

@test "kimi: the call's tokens land in COUNCIL_USAGE_FILE, cached from Moonshot's top-level count" {
    FAKE_BODY='{"choices":[{"message":{"content":"KIMI_OK"}}],"usage":{"prompt_tokens":600,"completion_tokens":40,"total_tokens":640,"cached_tokens":90}}'
    run_provider_for_usage kimi.sh KIMI_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$output" = "KIMI_OK" ]
    [ "$(cat "$USAGE_FILE")" = '{"input":600,"cached":90,"output":40,"reasoning":null}' ]
}

@test "kimi: cached from the OpenAI-style details when the body puts it there" {
    FAKE_BODY='{"choices":[{"message":{"content":"KIMI_OK"}}],"usage":{"prompt_tokens":600,"prompt_tokens_details":{"cached_tokens":95},"completion_tokens":40,"total_tokens":640}}'
    run_provider_for_usage kimi.sh KIMI_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$(cat "$USAGE_FILE")" = '{"input":600,"cached":95,"output":40,"reasoning":null}' ]
}

@test "ollama: the call's tokens land in COUNCIL_USAGE_FILE with no splits" {
    printf '#!/bin/bash\nexit 0\n' > "$FAKE_DIR/ollama"
    chmod +x "$FAKE_DIR/ollama"
    FAKE_BODY='{"choices":[{"message":{"content":"OLL_OK"}}],"usage":{"prompt_tokens":500,"completion_tokens":35,"total_tokens":535}}'
    run_provider_for_usage ollama.sh OLLAMA_MODEL=llama3
    [ "$status" -eq 0 ]
    [ "$output" = "OLL_OK" ]
    [ "$(cat "$USAGE_FILE")" = '{"input":500,"cached":null,"output":35,"reasoning":null}' ]
}

@test "openrouter: the call's tokens land in COUNCIL_USAGE_FILE, reasoning inside completion" {
    FAKE_BODY='{"choices":[{"message":{"content":"OR_OK"}}],"usage":{"prompt_tokens":1000,"prompt_tokens_details":{"cached_tokens":400},"completion_tokens":90,"completion_tokens_details":{"reasoning_tokens":25},"total_tokens":1090}}'
    run_provider_for_usage openrouter.sh OPENROUTER_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$output" = "OR_OK" ]
    [ "$(cat "$USAGE_FILE")" = '{"input":1000,"cached":400,"output":90,"reasoning":25}' ]
}

@test "perplexity: the call's tokens land in COUNCIL_USAGE_FILE" {
    FAKE_BODY='{"output":[{"type":"message","content":[{"type":"output_text","text":"PPX_OK"}]}],"usage":{"input_tokens":1100,"input_tokens_details":{"cached_tokens":210},"output_tokens":85,"output_tokens_details":{"reasoning_tokens":15},"total_tokens":1185}}'
    run_provider_for_usage perplexity.sh PERPLEXITY_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$output" = "PPX_OK" ]
    [ "$(cat "$USAGE_FILE")" = '{"input":1100,"cached":210,"output":85,"reasoning":15}' ]
}

@test "gemini: a usage block of another shape writes no record and nothing on stderr" {
    FAKE_BODY='{"candidates":[{"content":{"parts":[{"text":"GEM_OK"}]}}],"usageMetadata":"unavailable"}'
    run_provider_for_usage gemini.sh GEMINI_API_KEY=k
    [ "$status" -eq 0 ]
    [ "$output" = "GEM_OK" ]
    [ "$stderr" = "" ]
    [ ! -e "$USAGE_FILE" ]
}

# ============================================================================
# Real-endpoint acceptance (gated — set COUNCIL_E2E=1 to run)
#
# The fake curl above asserts what each provider sends: the endpoint, the key
# off argv, the prompt in a body file. It cannot assert the endpoint accepts
# it. Moonshot rejects every temperature but 1, so kimi shipped a payload that
# could not succeed while every hermetic test passed and `check-status` still
# reported it connected, because that probe is a /models GET rather than a
# completion. These send a real completion through each provider script.
# ============================================================================

e2e_gate() {
    [[ "${COUNCIL_E2E:-}" == "1" ]] || skip "set COUNCIL_E2E=1 to run real API calls"
    [[ -n "${1:-}" ]] || skip "no API key set for this provider"
}

# Runs a provider against the real endpoint with its key restored. PATH is left
# alone so the real curl is used, not the fake one run_provider installs.
run_e2e() {
    local script="$1" keyvar="$2" keyval="$3"
    # Exported rather than passed through `env KEY=value`, which would put the
    # key in argv until the exec. The window is sub-millisecond, but this suite
    # asserts elsewhere that a bearer key never reaches argv at all, and a test
    # that holds the code to a rule it breaks itself is a poor guard.
    export "$keyvar=$keyval"
    run --separate-stderr bash "$PROVIDERS/$script" "Reply with exactly the word: OK"
}

@test "gemini: the live endpoint accepts our payload (E2E)" {
    e2e_gate "$E2E_GEMINI_KEY"
    run_e2e gemini.sh GEMINI_API_KEY "$E2E_GEMINI_KEY"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK"* ]]
}

@test "openai: the live endpoint accepts our payload (E2E)" {
    e2e_gate "$E2E_OPENAI_KEY"
    run_e2e openai.sh OPENAI_API_KEY "$E2E_OPENAI_KEY"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK"* ]]
}

@test "grok: the live endpoint accepts our payload (E2E)" {
    e2e_gate "$E2E_GROK_KEY"
    run_e2e grok.sh XAI_API_KEY "$E2E_GROK_KEY"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK"* ]]
}

@test "perplexity: the live endpoint accepts our payload (E2E)" {
    e2e_gate "$E2E_PERPLEXITY_KEY"
    run_e2e perplexity.sh PERPLEXITY_API_KEY "$E2E_PERPLEXITY_KEY"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK"* ]]
}

@test "kimi: the live endpoint accepts our payload, temperature included (E2E)" {
    e2e_gate "$E2E_KIMI_KEY"
    run_e2e kimi.sh KIMI_API_KEY "$E2E_KIMI_KEY"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK"* ]]
}

# The hermetic tests above assert what this seat sends. Only a real call can
# assert the router accepts it — and that the pinned default id still resolves,
# which a catalog listing alone does not prove.
@test "openrouter: the live endpoint accepts our payload (E2E)" {
    e2e_gate "$E2E_OPENROUTER_KEY"
    run_e2e openrouter.sh OPENROUTER_API_KEY "$E2E_OPENROUTER_KEY"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK"* ]]
}

@test "providers: a COUNCIL_MAX_TOKENS that is not a whole number stops the seat with its name and runs nothing" {
    # bump_for_reasoning multiplies it, and bash runs a $(...) inside an array
    # subscript when arithmetic evaluates a value.
    local value
    value=$(printf 'PATH[$(touch %q)]' "${BATS_TEST_TMPDIR}/ran")
    FAKE_BODY='{"choices":[{"message":{"content":"x"}}]}'
    run_provider openrouter.sh "hi" OPENROUTER_API_KEY=k COUNCIL_MAX_TOKENS="$value"
    [ "$status" -eq 1 ]
    [ "$stderr" = "Error: COUNCIL_MAX_TOKENS needs a whole number, got: ${value}" ]
    [ ! -e "${BATS_TEST_TMPDIR}/ran" ]
    [ ! -s "$DATA_FILE" ]
}
