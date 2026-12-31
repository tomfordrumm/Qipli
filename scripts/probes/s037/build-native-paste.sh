#!/bin/bash
set -euo pipefail
probe_source_dir="$(cd "$(dirname "$0")" && pwd)"
probe_output_dir=/private/tmp/qipli-s037-native-paste
probe_sources=("$probe_source_dir/S037NativePasteProbe.swift")
source "$probe_source_dir/build-common.sh"
fixture_app_dir="$probe_output_dir/Qipli S037 Fixture.app"
mkdir -p "$fixture_app_dir/Contents/MacOS"
cp "$probe_app_dir/Contents/MacOS/Qipli" "$fixture_app_dir/Contents/MacOS/Qipli"
cp "$probe_app_dir/Contents/Info.plist" "$fixture_app_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.qipli.s037.fixture' "$fixture_app_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleName Qipli S037 Fixture' "$fixture_app_dir/Contents/Info.plist"
codesign --force --options runtime --timestamp=none --sign "$S037_PROBE_SIGNING_IDENTITY" "$fixture_app_dir"
codesign --verify --strict "$fixture_app_dir"
echo 'Built two-process native paste probe.'
