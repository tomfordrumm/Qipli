#!/bin/bash
set -euo pipefail
probe_source_dir="$(cd "$(dirname "$0")" && pwd)"
probe_output_dir="${S037_PROBE_OUTPUT_DIR:-/private/tmp/qipli-s037-probe-standalone}"
probe_sources=(
    "$probe_source_dir/ProbeApp.swift"
    "$probe_source_dir/S037PlatformProbe.swift"
    "$probe_source_dir/S037FreshWordProbe.swift"
    "$probe_source_dir/S037SelfAXRegression.swift"
    "$probe_source_dir/S037ProductionAdapterProbe.swift"
)
source "$probe_source_dir/build-common.sh"
echo "Built synthetic probe: $probe_app_dir"
echo 'Launch with --s037-fresh-word-manual-probe or an explicit mode documented in S037.'
