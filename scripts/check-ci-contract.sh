#!/bin/bash

set -euo pipefail

fail() {
    echo "error: $*" >&2
    exit 1
}

script_dir=$(cd "$(dirname "$0")" && pwd)
repository_root=$(cd "$script_dir/.." && pwd)
workflow="$repository_root/.github/workflows/ci.yml"

[[ -f "$workflow" ]] || fail "missing .github/workflows/ci.yml"
/usr/bin/ruby "$script_dir/lib/check-workflow.rb" ci "$workflow"
"$script_dir/check-update-privacy.sh"
grep -Fq 'scripts/tests/release-contract-tests.sh' "$workflow" \
    || fail "CI must validate the release packaging contract without secrets"
grep -Fq 'scripts/verify-runtime-linking.sh' "$workflow" \
    || fail "CI must verify embedded framework runtime linking"

if grep -Eq 'pull_request_target|secrets\.|permissions: write|contents: write|package-release\.sh|notarytool|codesign|security import|gh release|upload-artifact' "$workflow"; then
    fail "CI contains a release, secret, write-permission or artifact-upload path"
fi

echo "CI contract valid: read-only permissions, pinned official action, no release secrets or artifacts."
