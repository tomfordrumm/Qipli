#!/bin/bash
set -euo pipefail
probe_source_dir="$(cd "$(dirname "$0")" && pwd)"
probe_output_dir=/private/tmp/qipli-s037-compatibility
probe_sources=("$probe_source_dir/S037CompatibilityProbe.swift")
source "$probe_source_dir/build-common.sh"
echo 'Built synthetic Chrome/Telegram input comparison runner.'
