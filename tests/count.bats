#!/usr/bin/env bats
# ABOUTME: Tests for scripts/lib/count.sh
# ABOUTME: A number from outside a script reaches bash arithmetic only as plain base-10 digits

load test_helper
bats_require_minimum_version 1.5.0

LIB="${LIB_DIR}/count.sh"

# A value that runs a command if bash arithmetic ever evaluates it: the array
# subscript is expanded, and the $(...) in it with it.
payload() {
    printf 'x[$(touch %q)]' "${BATS_TEST_TMPDIR}/ran"
}

refused() {
    run --separate-stderr "$1" -c "source '${LIB}'; whole_number \"\$1\"" _ "$2"
    [ "$status" -eq 1 ]
    [ "$output" = "" ]
    [ "$stderr" = "" ]
}

@test "whole_number: prints plain digits in base 10, zero included" {
    run "$HOST_BASH" -c "source '${LIB}'; whole_number 08; whole_number 0; whole_number 999999999999999999"
    [ "$status" -eq 0 ]
    [ "$output" = $'8\n0\n999999999999999999' ]
}

@test "whole_number: the system bash reads plain digits the same way" {
    run /bin/bash -c "source '${LIB}'; whole_number 08; whole_number 1765000000"
    [ "$status" -eq 0 ]
    [ "$output" = $'8\n1765000000' ]
}

@test "whole_number: refuses anything but 1 to 18 digits" {
    refused "$HOST_BASH" ''
    refused "$HOST_BASH" ' 1'
    refused "$HOST_BASH" '1 '
    refused "$HOST_BASH" '-1'
    refused "$HOST_BASH" '+1'
    refused "$HOST_BASH" '1.5'
    refused "$HOST_BASH" '0x10'
    refused "$HOST_BASH" '2#1'
    refused "$HOST_BASH" $'1\r'
    refused "$HOST_BASH" $'1\n2'
    refused "$HOST_BASH" '1234567890123456789'
}

@test "whole_number: refuses an expression without running it, on both shells" {
    refused "$HOST_BASH" "$(payload)"
    refused /bin/bash "$(payload)"
    [ ! -e "${BATS_TEST_TMPDIR}/ran" ]
}

@test "whole_number_setting: prints the value in base 10 when it is a whole number" {
    run --separate-stderr "$HOST_BASH" -c "source '${LIB}'; whole_number_setting COUNCIL_EXAMPLE 0300"
    [ "$status" -eq 0 ]
    [ "$output" = "300" ]
    [ "$stderr" = "" ]
}

@test "whole_number_setting: names the setting and its value when it is not a whole number" {
    run --separate-stderr "$HOST_BASH" -c "source '${LIB}'; whole_number_setting COUNCIL_EXAMPLE 5m"
    [ "$status" -eq 1 ]
    [ "$output" = "" ]
    [ "$stderr" = "Error: COUNCIL_EXAMPLE needs a whole number, got: 5m" ]
}

@test "require_count: refuses a count too long to fit, instead of wrapping it" {
    run --separate-stderr "$HOST_BASH" -c "source '${LIB}'; require_count --turns 99999999999999999999"
    [ "$status" -eq 1 ]
    [ "$stderr" = "Error: --turns needs a whole number, got: 99999999999999999999" ]
}
