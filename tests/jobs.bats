#!/usr/bin/env bats
# ABOUTME: Tests for lib/jobs.sh job store and run-council.sh async execution
# ABOUTME: Hermetic: fake CLIs serve the providers, COUNCIL_JOBS_DIR isolates state

load test_helper
load fixtures/fake-clis
bats_require_minimum_version 1.5.0

RUN_COUNCIL="${SCRIPTS_DIR}/run-council.sh"
JOBS_LIB="${LIB_DIR}/jobs.sh"

setup() {
    mkdir -p "$TEST_TMP_DIR" "$TEST_CACHE_DIR"
    install_fake_clis
    isolate_seat_dirs
    export COUNCIL_JOBS_DIR="${BATS_TEST_TMPDIR}/jobs"
    unset_provider_keys
    # run-council writes its outfile relative to CWD
    cd "$BATS_TEST_TMPDIR"
}

teardown() {
    rm -rf "$TEST_CACHE_DIR"
}

# Poll a job until it reaches a terminal status or the bound passes. A healthy
# job finishes in seconds; the bound is generous because a loaded machine
# (bats -j, or an endpoint agent inspecting every exec) can stretch one run
# past 20 s, and a job still running at the bound is reported, not hidden.
# Counted in sleep ticks, since an integer SECONDS deadline can expire early.
wait_for_job() {
    local id="$1" ticks=240 status=""
    while (( ticks-- > 0 )); do
        status=$(jq -r .status "${COUNCIL_JOBS_DIR}/${id}.json" 2>/dev/null || echo "")
        case "$status" in
            completed|failed|cancelled) echo "$status"; return 0 ;;
        esac
        sleep 0.5
    done
    echo "timeout:$status"
    return 1
}

# ============================================================================
# lib/jobs.sh unit behavior
# ============================================================================

@test "jobs: generated ids are unique" {
    source "$JOBS_LIB"
    local a b
    a=$(jobs_generate_id)
    b=$(jobs_generate_id)
    [[ -n "$a" && "$a" != "$b" ]]
}

@test "jobs: job_write creates record with status and timestamps" {
    source "$JOBS_LIB"
    job_write myjob queued
    run jq -r '.status' "${COUNCIL_JOBS_DIR}/myjob.json"
    [ "$output" == "queued" ]
    run jq -e '.created_at and .updated_at' "${COUNCIL_JOBS_DIR}/myjob.json"
    [ "$status" -eq 0 ]
}

@test "jobs: job_write preserves created_at across status updates" {
    source "$JOBS_LIB"
    job_write myjob queued
    local created
    created=$(jq -r '.created_at' "${COUNCIL_JOBS_DIR}/myjob.json")
    job_write myjob running
    run jq -r '.created_at' "${COUNCIL_JOBS_DIR}/myjob.json"
    [ "$output" == "$created" ]
    run jq -r '.status' "${COUNCIL_JOBS_DIR}/myjob.json"
    [ "$output" == "running" ]
}

@test "jobs: job_set stores arbitrary string fields" {
    source "$JOBS_LIB"
    job_write myjob queued
    job_set myjob outfile "/some/path.md"
    run jq -r '.outfile' "${COUNCIL_JOBS_DIR}/myjob.json"
    # Shown on failure: what was stored, so a platform rewrite of the value
    # is visible rather than inferred.
    echo "stored outfile: $output"
    [ "$output" == "/some/path.md" ]
}

@test "jobs: jobs_prune keeps newest records and never prunes running jobs" {
    source "$JOBS_LIB"
    export COUNCIL_MAX_JOBS=2
    job_write old1 completed; sleep 1
    job_write old2 running;   sleep 1
    job_write new1 completed
    job_write new2 completed
    jobs_prune
    # old1 (oldest terminal) pruned; old2 survives because it is running
    [[ ! -f "${COUNCIL_JOBS_DIR}/old1.json" ]]
    [[ -f "${COUNCIL_JOBS_DIR}/old2.json" ]]
    [[ -f "${COUNCIL_JOBS_DIR}/new1.json" ]]
    [[ -f "${COUNCIL_JOBS_DIR}/new2.json" ]]
}

@test "jobs: a COUNCIL_MAX_JOBS that is not a whole number stops with its name and runs nothing" {
    # jobs_prune does arithmetic on it, and bash runs a $(...) inside an array
    # subscript when arithmetic evaluates a value.
    local value
    value=$(printf 'x[$(touch %q)]' "${BATS_TEST_TMPDIR}/ran")
    COUNCIL_MAX_JOBS="$value" run --separate-stderr "$HOST_BASH" -c "source '${JOBS_LIB}'; jobs_prune"
    [ "$status" -eq 1 ]
    [ "$stderr" = "Error: COUNCIL_MAX_JOBS needs a whole number, got: ${value}" ]
    [ ! -e "${BATS_TEST_TMPDIR}/ran" ]
}

# ============================================================================
# run-council.sh async lifecycle
# ============================================================================

@test "run-council --async: a COUNCIL_MAX_JOBS that is not a whole number stops before any job starts" {
    export COUNCIL_FAKE_BEHAVIOR=valid
    COUNCIL_MAX_JOBS=invalid run --separate-stderr bash "$RUN_COUNCIL" --async --providers=codex -- "test question"
    [ "$status" -eq 1 ]
    [ "$output" = "" ]
    [ "$stderr" = "Error: COUNCIL_MAX_JOBS needs a whole number, got: invalid" ]
    [ ! -d "$COUNCIL_JOBS_DIR" ] || [ -z "$(ls -A "$COUNCIL_JOBS_DIR")" ]
}

@test "run-council --async: prints a job id and detaches" {
    export COUNCIL_FAKE_BEHAVIOR=valid
    run bash "$RUN_COUNCIL" --async --providers=codex -- "test question"
    [ "$status" -eq 0 ]
    local id
    id=$(echo "$output" | head -1)
    [[ "$id" == council-* ]]
    [[ -f "${COUNCIL_JOBS_DIR}/${id}.json" ]]
}

@test "run-council --async: job completes and result returns the outfile" {
    export COUNCIL_FAKE_BEHAVIOR=valid
    local id
    id=$(bash "$RUN_COUNCIL" --async --providers=codex -- "test question" | head -1)
    run wait_for_job "$id"
    [ "$output" == "completed" ]
    run bash "$RUN_COUNCIL" --result="$id"
    [ "$status" -eq 0 ]
    local outfile="$output"
    [[ -f "$outfile" ]]
    grep -q "FAKE-CODEX-RESPONSE" "$outfile"
}

@test "run-council --async: the worker tells a mod pane where its job record is" {
    export COUNCIL_FAKE_BEHAVIOR=valid
    export COUNCIL_MOD_PANE_DIR="${BATS_TEST_TMPDIR}/mod-pane"
    mkdir -p "$COUNCIL_MOD_PANE_DIR"
    unset COUNCIL_NO_PANE
    local id
    id=$(bash "$RUN_COUNCIL" --async --providers=codex -- "test question" | head -1)
    run wait_for_job "$id"
    [ "$output" == "completed" ]
    run cat "$COUNCIL_MOD_PANE_DIR"/run.*/job-file
    [ "$output" == "${COUNCIL_JOBS_DIR}/${id}.json" ]
}

@test "run-council --result: still-running job exits 2" {
    export COUNCIL_FAKE_BEHAVIOR=slow
    export COUNCIL_FAKE_SLEEP=15
    local id
    id=$(bash "$RUN_COUNCIL" --async --providers=codex -- "test question" | head -1)
    run bash "$RUN_COUNCIL" --result="$id"
    [ "$status" -eq 2 ]
    [[ "$output" == *"still"* ]]
    bash "$RUN_COUNCIL" --cancel="$id" || true
}

@test "run-council --result: unknown job errors clearly" {
    run bash "$RUN_COUNCIL" --result=council-doesnotexist
    [ "$status" -eq 1 ]
    [[ "$output" == *"unknown job"* ]]
}

@test "run-council --jobs: a COUNCIL_MAX_JOBS that is not a whole number still lists the jobs" {
    export COUNCIL_FAKE_BEHAVIOR=valid
    local id
    id=$(bash "$RUN_COUNCIL" --async --providers=codex -- "test question" | head -1)
    wait_for_job "$id"
    COUNCIL_MAX_JOBS=invalid run --separate-stderr bash "$RUN_COUNCIL" --jobs
    [ "$status" -eq 0 ]
    [ "$stderr" = "" ]
    [[ "$output" == *"$id"*"completed"* ]]
}

@test "run-council --jobs: lists job ids with status" {
    export COUNCIL_FAKE_BEHAVIOR=valid
    local id
    id=$(bash "$RUN_COUNCIL" --async --providers=codex -- "test question" | head -1)
    wait_for_job "$id"
    run bash "$RUN_COUNCIL" --jobs
    [ "$status" -eq 0 ]
    [[ "$output" == *"$id"* ]]
    [[ "$output" == *"completed"* ]]
}

@test "run-council --cancel: kills a running job and marks it cancelled" {
    export COUNCIL_FAKE_BEHAVIOR=slow
    export COUNCIL_FAKE_SLEEP=30
    local id
    id=$(bash "$RUN_COUNCIL" --async --providers=codex -- "test question" | head -1)
    sleep 1
    run bash "$RUN_COUNCIL" --cancel="$id"
    [ "$status" -eq 0 ]
    run jq -r '.status' "${COUNCIL_JOBS_DIR}/${id}.json"
    [ "$output" == "cancelled" ]
    # The worker process must actually be gone
    local pid
    pid=$(jq -r '.pid // empty' "${COUNCIL_JOBS_DIR}/${id}.json")
    if [[ -n "$pid" ]]; then
        sleep 1
        ! kill -0 "$pid" 2>/dev/null
    fi
}

@test "run-council --cancel: kills the worker when jq emits CRLF" {
    # The status/pid read is a process substitution, where MSYS bash does not
    # strip the \r jq's Windows build appends. bash 5's kill tolerates a pid
    # of "1234\r" but pgrep does not, so signal_tree ends the worker and leaves
    # its whole query tree running until the CLI gives up on its own.
    command -v pgrep >/dev/null 2>&1 || skip "pgrep not installed"
    install_crlf_jq
    export COUNCIL_FAKE_BEHAVIOR=slow
    export COUNCIL_FAKE_SLEEP=30
    local id pid children waited=0
    id=$(bash "$RUN_COUNCIL" --async --providers=codex -- "test question" | head -1)
    # The fake codex records its call before it starts sleeping, so the file
    # means the whole worker -> query -> CLI tree is up.
    await_any_file "${COUNCIL_FAKE_STATE_DIR}/calls.jsonl"
    pid=$(jq -r '.pid // empty' "${COUNCIL_JOBS_DIR}/${id}.json")
    [[ -n "$pid" ]]
    children=$(pgrep -P "$pid")
    [[ -n "$children" ]]
    PATH="$CRLF_BIN:$PATH" run bash "$RUN_COUNCIL" --cancel="$id"
    [ "$status" -eq 0 ]
    while kill -0 "$pid" 2>/dev/null; do
        sleep 0.1
        waited=$((waited + 1))
        if [[ $waited -gt 50 ]]; then
            echo "worker $pid still alive after cancel" >&2
            return 1
        fi
    done
    local child
    for child in $children; do
        run ! kill -0 "$child"
    done
}

@test "run-council: sync mode without flags is unchanged" {
    export COUNCIL_FAKE_BEHAVIOR=valid
    run bash "$RUN_COUNCIL" --providers=codex -- "test question"
    [ "$status" -eq 0 ]
    [[ -f "$output" ]]
    grep -q "FAKE-CODEX-RESPONSE" "$output"
}

@test "run-council: the saved file is named by its whole path, readable from any directory" {
    export COUNCIL_FAKE_BEHAVIOR=valid
    run bash "$RUN_COUNCIL" --providers=codex -- "test question"
    [ "$status" -eq 0 ]
    # Under Git Bash the path is in the form a native Windows program opens,
    # not PWD's /c/... form.
    case "$(uname -s)" in
        MINGW* | MSYS* | CYGWIN*) [[ "$output" =~ ^[A-Za-z]:/.*/\.claude/council-cache/council-[0-9]+\.md$ ]] || false ;;
        *) [[ "${output#"$PWD"/.claude/council-cache/council-}" =~ ^[0-9]+\.md$ ]] || false ;;
    esac
    cd /
    grep -q "FAKE-CODEX-RESPONSE" "$output"
}

@test "run-council: where cygpath exists, the saved file's path is printed as cygpath -m gives it" {
    local bin="${BATS_TEST_TMPDIR}/cygbin" asked="${BATS_TEST_TMPDIR}/cygpath-asked"
    mkdir -p "$bin"
    printf '#!/bin/bash\nprintf "%%s\\n" "$*" > "%s"\nprintf "N:/native%%s\\n" "$2"\n' "$asked" > "${bin}/cygpath"
    chmod +x "${bin}/cygpath"
    export COUNCIL_FAKE_BEHAVIOR=valid
    PATH="${bin}:${PATH}" run bash "$RUN_COUNCIL" --providers=codex -- "test question"
    [ "$status" -eq 0 ]
    local name="${output#"N:/native${PWD}/.claude/council-cache/"}"
    [[ "$name" =~ ^council-[0-9]+\.md$ ]] || false
    assert_eq "$(cat "$asked")" "-m ${PWD}/.claude/council-cache/${name}"
    grep -q "FAKE-CODEX-RESPONSE" ".claude/council-cache/${name}"
}

@test "run-council: a cygpath that fails or prints nothing leaves the saved file's path as bash has it" {
    local bin="${BATS_TEST_TMPDIR}/cygbin" body name
    mkdir -p "$bin"
    export COUNCIL_FAKE_BEHAVIOR=valid
    for body in 'echo "cygpath: cannot convert" >&2; exit 1' 'exit 0'; do
        printf '#!/bin/bash\n%s\n' "$body" > "${bin}/cygpath"
        chmod +x "${bin}/cygpath"
        PATH="${bin}:${PATH}" run --separate-stderr bash "$RUN_COUNCIL" --providers=codex -- "test question"
        assert_eq "$status" 0
        name="${output#"${PWD}/.claude/council-cache/"}"
        [[ "$name" =~ ^council-[0-9]+\.md$ ]] || { echo "printed: ${output}" >&2; false; }
        assert_eq "$stderr" ""
    done
}

@test "run-council: sync drops a self-ignoring .gitignore even under --no-cache" {
    export COUNCIL_FAKE_BEHAVIOR=valid
    # --no-cache skips cache_set/ensure_cache_dir, so run_sync itself must drop
    # the guard — otherwise the transcript (full prompt + any --file contents)
    # lands in an untracked-but-unignored dir in the user's repo.
    run bash "$RUN_COUNCIL" --no-cache --providers=codex -- "test question"
    [ "$status" -eq 0 ]
    [ -f .claude/council-cache/.gitignore ]
    [ "$(cat .claude/council-cache/.gitignore)" = "*" ]
}

@test "run-council: sync failure surfaces the real error and leaves no partial file" {
    export COUNCIL_FAKE_BEHAVIOR=valid
    run --separate-stderr bash "$RUN_COUNCIL" --providers=codex --verbosity=bogus -- "test question"
    [ "$status" -ne 0 ]
    # the actual pre-flight error, not just format-output's "Invalid JSON input"
    [[ "$stderr" == *"verbosity must be one of"* ]]
    # no zero-byte transcript left behind
    ! ls .claude/council-cache/*.md >/dev/null 2>&1
}

@test "run-council --async: a failing query marks the job failed, not completed" {
    export COUNCIL_FAKE_BEHAVIOR=valid
    local id
    id=$(bash "$RUN_COUNCIL" --async --providers=codex --verbosity=bogus -- "test question" | head -1)
    run wait_for_job "$id"
    [ "$output" == "failed" ]
    run bash "$RUN_COUNCIL" --result="$id"
    [ "$status" -eq 1 ]
}

@test "run-council --result: a running job whose worker died is reaped to failed" {
    source "$JOBS_LIB"
    job_write zombie running
    # A pid that is certainly dead: fork a child that exits at once, then reap it.
    # Backgrounding a long-lived sleep instead leaves a child holding this test's
    # output stream for as long as it runs, whenever the reap does not land.
    local dead
    ( exit 0 ) & dead=$!
    wait "$dead" 2>/dev/null || true
    job_set zombie pid "$dead"

    run --separate-stderr bash "$RUN_COUNCIL" --result=zombie
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"no longer running"* ]]
    run jq -r '.status' "${COUNCIL_JOBS_DIR}/zombie.json"
    [ "$output" == "failed" ]
}

@test "run-council --async: a failing provider does not hold the worker for a retry answer" {
    # A detached worker inherits TMUX and can open a pane, but nobody is
    # committed to watching it; waiting the full retry window would just
    # deliver the result late. Only an explicit COUNCIL_RETRY_WAIT opts in.
    export COUNCIL_FAKE_BEHAVIOR=auth-failure
    unset COUNCIL_RETRY_WAIT
    local pane="${BATS_TEST_TMPDIR}/pane"
    mkdir -p "$pane/responses"
    export COUNCIL_PANE_DIR="$pane"
    local id
    id=$(bash "$RUN_COUNCIL" --async --providers=codex -- "test question" | head -1)
    # wait_for_job's deadline is well under the default retry window.
    run wait_for_job "$id"
    [ "$output" == "completed" ]
    [ ! -f "$pane/retry-offer" ]
}
