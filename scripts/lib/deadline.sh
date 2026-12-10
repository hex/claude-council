#!/bin/bash
# ABOUTME: Runs a command under a wall-clock deadline without GNU timeout
# ABOUTME: Portable to macOS and Git Bash; exit 143 means the deadline ended it

source "$(dirname "${BASH_SOURCE[0]}")/count.sh"

# Run the command after the seconds argument, ending it once the deadline
# passes. Stdin, stdout and stderr pass through untouched (a background job
# would otherwise read /dev/null on bash 3.2); the status is the command's
# own, or 143 (128 + SIGTERM) once the deadline fired — the watchdog's
# verdict, whatever the command did with the signal: the codex wrapper
# handles SIGTERM by exiting 0 with nothing on stdout, agy by exiting 1 with
# "context canceled", and either would otherwise pass for an answer. A
# command, or any process under it when the signal went, still alive five
# seconds later is killed outright. A deadline of 0 means none, as
# `alarm 0` did; anything but an integer is
# reported and nothing runs (status 2). GNU `timeout` is absent on stock macOS
# and on Git Bash, and a perl alarm never reaches the child on Windows, where
# perl emulates exec by spawning and waiting. The watchdog ticks once a second
# and is ended the moment the command returns, so no sleeping process outlives
# a fast call — bats, for one, holds a test file open until every process a
# test spawned has exited, and a watchdog left to notice on its next tick cost
# every provider call up to a second. Its stdio and bats' fd 3 are closed off
# so a caller capturing the command's stdout is not held open by it. bash's
# own report of a signal-ended job ("Terminated: 15 ...", printed by wait in a
# main shell) is silenced: a caller capturing stderr would store it as the
# provider's error text.
# Send a signal to a process and everything under it, so a CLI's own child
# (the binary a node wrapper spawns, the sleep a shell script is in) cannot
# outlive it holding the caller's captured stdout open. The whole tree is
# listed first and signalled in one call, parent before child: a parent
# signalled after its child has died wakes from its wait and may start the
# next attempt (a model fallback) in the gap. Never fails: a process that is
# already gone is the outcome wanted, and callers run under errexit.
# Usage: signal_tree <SIG> <pid>
signal_tree() {
    local sig="$1" pid="$2"
    local -a pids
    # shellcheck disable=SC2207 # pids hold no spaces or globs
    pids=($(process_tree "$pid"))
    kill "-$sig" "${pids[@]}" 2>/dev/null || true
}

# A process and everything under it, parents first, one pid per line.
process_tree() {
    local child
    echo "$1"
    for child in $(children_of "$1"); do process_tree "$child"; done
}

# Whether any of the given processes is still alive.
any_alive() {
    local p
    for p in "$@"; do if kill -0 "$p" 2>/dev/null; then return 0; fi; done
    return 1
}

# The direct children of a process. pgrep finds them where it exists; Git
# Bash ships none, and there the parent is read from each /proc/<pid>/stat,
# field 4, after a name that may hold spaces.
# Usage: children_of <pid>
children_of() {
    local parent="$1" dir stat
    local -a fields
    if command -v pgrep >/dev/null 2>&1; then pgrep -P "$parent" 2>/dev/null || true; return 0; fi
    for dir in /proc/[0-9]*; do
        if [[ ! -r "${dir}/stat" ]] || ! IFS= read -r stat < "${dir}/stat"; then continue; fi
        read -ra fields <<< "${stat##*) }"
        if [[ "${fields[1]:-}" == "$parent" ]]; then echo "${dir#/proc/}"; fi
    done
    return 0
}

# Usage: run_with_deadline <seconds> <command> [args...]
run_with_deadline() {
    local given="$1" secs
    shift
    local pid watchdog rc=0 verdict=0
    if ! secs=$(whole_number "$given"); then
        echo "run_with_deadline: deadline must be a whole number of seconds, got '$given'" >&2
        return 2
    fi
    if (( secs == 0 )); then
        "$@"
        return
    fi
    "$@" <&0 &
    pid=$!
    (
        while (( secs-- > 0 )); do
            sleep 1
            kill -0 "$pid" 2>/dev/null || exit 0
        done
        # Firing. The caller ends the watchdog once the command returns; from
        # here that must not pre-empt the verdict, so the watchdog exits 99
        # on its own instead.
        # The tree is listed once: a child that outlives the command is
        # reparented, and a second walk from the command's pid would miss it.
        trap '' TERM
        # shellcheck disable=SC2207 # pids hold no spaces or globs
        tree_pids=($(process_tree "$pid"))
        kill -TERM "${tree_pids[@]}" 2>/dev/null || true
        grace=5
        while (( grace-- > 0 )); do
            sleep 1
            any_alive "${tree_pids[@]}" || exit 99
        done
        kill -KILL "${tree_pids[@]}" 2>/dev/null || true
        exit 99
    ) >/dev/null 2>&1 3>&- &
    watchdog=$!
    wait "$pid" 2>/dev/null || rc=$?
    kill "$watchdog" 2>/dev/null
    wait "$watchdog" 2>/dev/null || verdict=$?
    if (( verdict == 99 )); then
        rc=143
    fi
    return "$rc"
}
