passed=0

expect_success() {
    local name="$1"
    shift
    if ! "$@" >/dev/null 2>&1; then
        echo "FAIL: $name should succeed" >&2
        exit 1
    fi
    passed=$((passed + 1))
}

expect_failure() {
    local name="$1" reason="$2" output status=0
    shift 2
    output=$("$@" 2>&1) || status=$?
    if [[ "$status" != 1 || "$output" != *"$reason"* ]]; then
        echo "FAIL: $name expected rejection for '$reason' (exit $status)" >&2
        exit 1
    fi
    passed=$((passed + 1))
}
