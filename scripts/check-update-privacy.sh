#!/bin/bash

set -euo pipefail

fail() {
    echo "error: $*" >&2
    exit 1
}

cd "$(dirname "$0")/.."
update_source=Sources/Qipli/Updates
info_plist=Sources/Qipli/Resources/Info.plist

reject_matches() {
    local pattern="$1" reason="$2"
    shift 2
    if /usr/bin/grep -rE -e "$pattern" "$@" >/dev/null; then
        fail "$reason"
    else
        [[ $? -eq 1 ]] || fail "update privacy scan could not read all inputs"
    fi
}

reject_matches 'HistoryService|HistoryStore|StackSession|Pasteboard|searchQuery|preview' \
    "Updates module must not access product payload symbols" "$update_source"
reject_matches 'print\(|NSLog\(|os_log|Logger\(' \
    "Updates module must not add application logging" "$update_source"
/usr/bin/grep -Fq '<key>SUPublicEDKey</key>' "$info_plist" || fail "missing public Sparkle key"
reject_matches 'QIPLI_SPARKLE_PRIVATE_KEY|PRIVATE KEY' \
    "private Sparkle key reference crossed into the product or tests" Sources Tests Config Package.swift Qipli.xcodeproj

echo "Update privacy boundary valid: public metadata only, no product payload access or application logging."
