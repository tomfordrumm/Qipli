#!/bin/bash
set -euo pipefail
probe_source_dir="$(cd "$(dirname "$0")" && pwd)"
probe_output_dir=/private/tmp/qipli-s037-final-cut
probe_sources=(${S037_FINALCUT_SWIFT_FLAGS:-} "$probe_source_dir/S037FinalCutProbe.swift")
source "$probe_source_dir/build-common.sh"
echo 'Built Final Cut synthetic search integration probe. Requires prefilled ghbdtn in effects search; never use in a document field.'
