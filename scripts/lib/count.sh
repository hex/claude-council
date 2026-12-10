#!/bin/bash
# ABOUTME: Checks a number read from a file, the environment or a flag before arithmetic uses it
# ABOUTME: Only 1 to 18 plain digits pass, read base-10, so a padded 08 is not octal

# Bash arithmetic evaluates a variable's text as an expression, and an array
# subscript in that text runs any $(...) inside it. A value that came from
# outside the script therefore reaches (( )), $(( )) or a [[ -lt ]] comparison
# only through whole_number. Eighteen digits always fit bash's 64-bit integers.

# Prints <value> in base 10 when it is 1 to 18 digits and nothing else;
# prints nothing and returns 1 otherwise.
# Usage: n=$(whole_number <value>) || <refuse>
whole_number() {
    [[ "$1" =~ ^[0-9]{1,18}$ ]] || return 1
    echo "$((10#$1))"
}

# Prints <value> in base 10 when it is a whole number; otherwise says on stderr
# which setting is wrong and returns 1.
# Usage: VAR=$(whole_number_setting VAR "${VAR:-default}") || exit 1
whole_number_setting() {
    whole_number "$2" && return 0
    echo "Error: $1 needs a whole number, got: $2" >&2
    return 1
}

# Exits 1 saying why when the value is not a whole number of 1 or more.
# Usage: require_count <name> <value>
require_count() {
    local n
    n=$(whole_number_setting "$1" "$2") || exit 1
    if (( n == 0 )); then
        echo "Error: $1 needs 1 or more, got: $2" >&2
        exit 1
    fi
}
