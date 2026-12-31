#!/bin/bash
# Sourced by the S037 entry points. --typecheck never signs or launches a probe.
probe_repo_dir="$(cd "$probe_source_dir/../../.." && pwd)"
probe_app_dir="$probe_output_dir/Qipli Dev.app"
sources="$probe_repo_dir/Sources/Qipli"
common_sources=(
    "$sources/Input/LayoutCorrectionAXAdapter.swift"
    "$sources/Input/CorrectionDiagnostics.swift"
    "$sources/Settings/LocalDiagnostics.swift"
    "$sources/Input/LayoutCorrectionModels.swift"
    "$sources/Input/SyntheticEventMarker.swift"
)
ui_element=''
if [[ "${probe_sources[0]}" == "$probe_source_dir/ProbeApp.swift" ]]; then
    ui_element='<key>LSUIElement</key><true/>'
else
    common_sources+=(
        "$sources/Input/CorrectionTerminalPolicy.swift"
        "$sources/Input/LayoutCorrectionCoordinator.swift"
        "$sources/Input/NativeLayoutCorrectionTransport.swift"
        "$sources/Input/LayoutCorrectionPreferences.swift"
        "$sources/Settings/ShortcutPreferences.swift"
        "$sources/Input/CorrectionFreshWordMonitor.swift"
        "$sources/Input/LayoutCorrectionSourceCatalog.swift"
    )
fi

compiler=(xcrun swiftc -D DEBUG -parse-as-library -module-cache-path "$probe_output_dir/module-cache")
if [[ "${1:-}" == --typecheck ]]; then
    "${compiler[@]}" -typecheck "${probe_sources[@]}" "${common_sources[@]}"
    exit 0
fi
: "${S037_PROBE_SIGNING_IDENTITY:?Set a local Apple Development identity}"
mkdir -p "$probe_app_dir/Contents/MacOS" "$probe_output_dir/module-cache"
"${compiler[@]}" "${probe_sources[@]}" "${common_sources[@]}" -o "$probe_app_dir/Contents/MacOS/Qipli"
cat > "$probe_app_dir/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.qipli.app.dev</string>
<key>CFBundleName</key><string>Qipli Dev</string>
<key>CFBundleExecutable</key><string>Qipli</string>
<key>CFBundlePackageType</key><string>APPL</string>
${ui_element}
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
codesign --force --options runtime --timestamp=none --sign "$S037_PROBE_SIGNING_IDENTITY" "$probe_app_dir"
codesign --verify --strict "$probe_app_dir"
