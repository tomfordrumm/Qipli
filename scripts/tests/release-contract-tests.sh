#!/bin/bash

set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
repository_root=$(cd "$script_dir/../.." && pwd)
source "$script_dir/assertions.sh"

"$repository_root/scripts/check-release-contract.sh" >/dev/null
passed=$((passed + 1))

expect_failure "DMG builder missing app" "app bundle not found" \
    "$repository_root/scripts/create-dmg.sh" \
    --app "$repository_root/does-not-exist.app" \
    --output "${TMPDIR:-/tmp}/Qipli-test.dmg"
expect_failure "DMG verifier missing image" "DMG not found" \
    "$repository_root/scripts/verify-dmg.sh" \
    --mode layout \
    "$repository_root/does-not-exist.dmg"

validator="$repository_root/scripts/validate-hosted-release-environment.sh"
expect_failure "missing hosted secrets" "missing hosted release value" env -i PATH="$PATH" "$validator"

certificate_base64=$(printf 'certificate' | /usr/bin/base64)
notary_key_base64=$(printf 'notary-key' | /usr/bin/base64)
valid_environment=(
    QIPLI_DEVELOPMENT_TEAM=ABCDEFGHIJ
    'QIPLI_DEVELOPER_ID_APPLICATION=Developer ID Application: Test (ABCDEFGHIJ)'
    QIPLI_DEVELOPER_ID_P12_BASE64="$certificate_base64"
    QIPLI_DEVELOPER_ID_P12_PASSWORD=test-password
    QIPLI_NOTARY_KEY_P8_BASE64="$notary_key_base64"
    QIPLI_NOTARY_KEY_ID=K123456789
    QIPLI_NOTARY_ISSUER_ID=12345678-1234-1234-1234-123456789abc
)
expect_success "complete hosted environment" env "${valid_environment[@]}" "$validator"
expect_failure "invalid certificate encoding" "Developer ID certificate secret is not valid base64" env \
    "${valid_environment[@]}" \
    QIPLI_DEVELOPER_ID_P12_BASE64='not base64!' \
    "$validator"

expect_failure "invalid issuer UUID" "must be an issuer UUID" env \
    "${valid_environment[@]}" QIPLI_NOTARY_ISSUER_ID=------------------------------------ "$validator"

notary_validator="$repository_root/scripts/validate-notary-result.sh"
fixture_dir=$(mktemp -d "${TMPDIR:-/tmp}/qipli-release-tests.XXXXXX")
trap 'rm -rf "$fixture_dir"' EXIT

touch "$fixture_dir/test.dmg"
expect_failure "release DMG missing team" "--team-id is required" \
    "$repository_root/scripts/verify-dmg.sh" --mode release --pre-notarization "$fixture_dir/test.dmg"
expect_failure "release app missing team" "--team-id is required" \
    "$repository_root/scripts/verify-signed-app.sh" --mode release "$fixture_dir/Qipli.app"
expect_failure "DMG cannot use app mode" "--mode must be layout or release" \
    "$repository_root/scripts/verify-dmg.sh" --mode local "$fixture_dir/test.dmg"
expect_failure "app cannot use DMG mode" "--mode must be local or release" \
    "$repository_root/scripts/verify-signed-app.sh" --mode layout "$fixture_dir/Qipli.app"

for kind in ci release; do
    workflow="$repository_root/.github/workflows/$kind.yml"
    modified="$fixture_dir/$kind.yml"
    checker="$repository_root/scripts/lib/check-workflow.rb"
    sed '/^permissions:$/a\
  issues: write
' "$workflow" > "$modified"
    expect_failure "$kind extra grant" "unexpected workflow permissions" /usr/bin/ruby "$checker" "$kind" "$modified"
    sed '/^    steps:$/a\
      - uses: example/unreviewed@main
' "$workflow" > "$modified"
    expect_failure "$kind extra action" "unexpected actions" /usr/bin/ruby "$checker" "$kind" "$modified"
done

mkdir -p "$fixture_dir/scripts"
cp "$repository_root/scripts/check-update-privacy.sh" "$fixture_dir/scripts/"
privacy="$fixture_dir/scripts/check-update-privacy.sh"
expect_failure "unreadable privacy inputs" "could not read all inputs" "$privacy"
mkdir -p "$fixture_dir/Sources/Qipli/Updates"
echo 'import Pasteboard' > "$fixture_dir/Sources/Qipli/Updates/Bad.swift"
expect_failure "payload access" "must not access product payload" "$privacy"

accepted_plist="$fixture_dir/accepted.plist"
rejected_plist="$fixture_dir/rejected.plist"
plutil -create xml1 "$accepted_plist"
plutil -insert status -string Accepted "$accepted_plist"
plutil -insert id -string accepted-submission "$accepted_plist"
plutil -create xml1 "$rejected_plist"
plutil -insert status -string Invalid "$rejected_plist"
plutil -insert id -string rejected-submission "$rejected_plist"
expect_success "accepted notarization" "$notary_validator" "$accepted_plist"
expect_failure "rejected notarization" "notarization was not accepted" "$notary_validator" "$rejected_plist"

sparkle_app="$fixture_dir/Qipli.app"
sparkle_framework="$sparkle_app/Contents/Frameworks/Sparkle.framework"
mkdir -p \
    "$sparkle_framework/Versions/B/XPCServices/Installer.xpc" \
    "$sparkle_framework/Versions/B/XPCServices/Downloader.xpc" \
    "$sparkle_framework/Versions/B/Updater.app"
touch "$sparkle_framework/Versions/B/Autoupdate"
codesign_log="$fixture_dir/codesign.log"
QIPLI_CODESIGN_BIN="$repository_root/scripts/tests/fixtures/fake-codesign.sh" \
QIPLI_CODESIGN_LOG="$codesign_log" \
    "$repository_root/scripts/resign-sparkle-for-release.sh" \
    --identity 'Developer ID Application: Test (ABCDEFGHIJ)' \
    "$sparkle_app" >/dev/null
expected_codesign_log="$fixture_dir/expected-codesign.log"
identity='Developer ID Application: Test (ABCDEFGHIJ)'
cat > "$expected_codesign_log" <<EOF
$sparkle_framework/Versions/B/XPCServices/Installer.xpc|none|true|true|$identity
$sparkle_framework/Versions/B/XPCServices/Downloader.xpc|entitlements|true|true|$identity
$sparkle_framework/Versions/B/Autoupdate|none|true|true|$identity
$sparkle_framework/Versions/B/Updater.app|none|true|true|$identity
$sparkle_framework|none|true|true|$identity
$sparkle_app|identifier,entitlements,requirements|true|true|$identity
EOF
expect_success "Sparkle inside-out signing order" cmp "$expected_codesign_log" "$codesign_log"
mv "$sparkle_framework/Versions/B/Autoupdate" "$fixture_dir/Autoupdate"
expect_failure "missing Sparkle helper" "required Sparkle code is missing: $sparkle_framework/Versions/B/Autoupdate" \
    env QIPLI_CODESIGN_BIN="$repository_root/scripts/tests/fixtures/fake-codesign.sh" \
    QIPLI_CODESIGN_LOG="$codesign_log" \
    "$repository_root/scripts/resign-sparkle-for-release.sh" \
    --identity 'Developer ID Application: Test (ABCDEFGHIJ)' \
    "$sparkle_app"

admission_repository="$fixture_dir/admission"
mkdir -p "$admission_repository/Config"
git -C "$admission_repository" init -q
git -C "$admission_repository" config user.name Qipli-Test
git -C "$admission_repository" config user.email qipli-test@example.invalid
printf 'MARKETING_VERSION = 1.0.0\nCURRENT_PROJECT_VERSION = 1\n' \
    > "$admission_repository/Config/Version.xcconfig"
git -C "$admission_repository" add Config/Version.xcconfig
git -C "$admission_repository" commit -q -m initial
git -C "$admission_repository" branch -M main
git -C "$admission_repository" update-ref refs/remotes/origin/main HEAD
git -C "$admission_repository" tag v1.0.0
admission="$repository_root/scripts/check-release-admission.sh"
expect_success "tag on main" "$admission" --repository "$admission_repository" v1.0.0
git -C "$admission_repository" tag v1.0.1
expect_failure "tag version mismatch" "tag does not match marketing version" "$admission" --repository "$admission_repository" v1.0.1
printf 'MARKETING_VERSION = 1.0.2\nCURRENT_PROJECT_VERSION = 2\n' \
    > "$admission_repository/Config/Version.xcconfig"
git -C "$admission_repository" add Config/Version.xcconfig
git -C "$admission_repository" commit -q -m off-main
git -C "$admission_repository" tag v1.0.2
expect_failure "tag outside origin main" "release tag must point to a commit contained in origin/main" "$admission" --repository "$admission_repository" v1.0.2

echo "Release contract tests passed: $passed"
