#!/bin/bash

set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
validator="$script_dir/../validate-version.sh"
source "$script_dir/assertions.sh"

expect_success "valid stable version" "$validator" \
    --marketing-version 1.0.0 --build-number 1 --tag v1.0.0
expect_failure "tag mismatch" "tag does not match marketing version" "$validator" \
    --marketing-version 1.0.0 --build-number 1 --tag v1.0.1
expect_failure "zero build" "build number must be a positive integer" "$validator" \
    --marketing-version 1.0.0 --build-number 0
expect_failure "non-numeric build" "build number must be a positive integer" "$validator" \
    --marketing-version 1.0.0 --build-number build-1
expect_failure "prerelease marketing version" "marketing version must use stable" "$validator" \
    --marketing-version 1.0.0-beta.1 --build-number 1
expect_failure "prerelease tag" "stable tag must use" "$validator" \
    --marketing-version 1.0.0 --build-number 1 --tag v1.0.0-beta.1
expect_failure "noncanonical stable version" "marketing version must use stable" "$validator" \
    --marketing-version 1.0 --build-number 1
expect_failure "leading-zero build" "build number must be a positive integer" "$validator" \
    --marketing-version 1.0.0 --build-number 01

echo "Version validator tests passed: $passed"
