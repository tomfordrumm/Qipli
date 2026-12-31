# Sourced by the local and release packagers and their standalone verifiers.
archive_app() {
    local archive_path="$1" identity="$2" team_id="$3" item attribute
    shift 3
    xcodebuild -project Qipli.xcodeproj -scheme Qipli -configuration Release \
        -archivePath "$archive_path" clean archive CODE_SIGN_STYLE=Manual \
        CODE_SIGN_IDENTITY="$identity" DEVELOPMENT_TEAM="$team_id" \
        CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO "$@"

    app_path="$archive_path/Products/Applications/Qipli.app"
    [[ -d "$app_path" ]] || fail "archive did not contain Qipli.app"
    while IFS= read -r -d '' item; do
        for attribute in com.apple.FinderInfo com.apple.ResourceFork; do
            if xattr "$item" 2>/dev/null | grep -Fxq "$attribute"; then
                xattr -d "$attribute" "$item"
            fi
        done
    done < <(find "$app_path" -print0)
}

parse_verification_options() {
    local kind="$1"
    shift
    mode=""
    team_id=""
    pre_notarization=false
    artifact_path=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --mode|--team-id)
                [[ $# -ge 2 ]] || { usage; exit 2; }
                if [[ "$1" == --mode ]]; then mode="$2"; else team_id="$2"; fi
                shift 2
                ;;
            --pre-notarization) pre_notarization=true; shift ;;
            -h|--help) usage; exit 0 ;;
            --*) fail "unknown option: $1" ;;
            *)
                [[ -z "$artifact_path" ]] || fail "only one $kind path is supported"
                artifact_path="$1"
                shift
                ;;
        esac
    done
}

verify_dmg_background() {
    local metadata width height dpi
    metadata=$(/usr/bin/sips -g pixelWidth -g pixelHeight -g dpiWidth "$1")
    width=$(awk '/pixelWidth:/ { print $2 }' <<<"$metadata")
    height=$(awk '/pixelHeight:/ { print $2 }' <<<"$metadata")
    dpi=$(awk '/dpiWidth:/ { print $2 }' <<<"$metadata")
    [[ "$width" == 1320 && "$height" == 840 ]] || fail "DMG background must be 1320x840 pixels"
    [[ "$dpi" == 144.000 ]] || fail "DMG background must use 144 dpi Retina metadata"
}
