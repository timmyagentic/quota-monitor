#!/usr/bin/env bash
# The source job never imports a Developer ID identity. Validate the exact image
# that Sparkle will sign, including the build commit, channel and privacy notice.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$1" == build ]]; then
    swift test --disable-keychain
    CONFIG=release QM_DISTRIBUTION=developer-id QM_CODESIGN_IDENTITY=- ./build.sh
    exit 0
fi
[[ "$1" == verify && -f "$2" ]]
version=$(tr -d '[:space:]' < Resources/VERSION)
channel="${QM_RELEASE_CHANNEL:-stable}"
args=("$version" --channel "$channel")
if [[ "$channel" == private-beta ]]; then
    args+=(--beta-sequence "${QM_BETA_SEQUENCE:?}")
    version="$version-beta.$QM_BETA_SEQUENCE"
fi
build=$(python3 tools/build-number.py "${args[@]}")
brand=$(sed -n 's/.*appCodeName = "\([^"]*\)".*/\1/p' QuotaMonitor/Core/Branding.swift)
[[ "$brand" == QuotaMonitor || "$brand" == CodexMonitor ]]
mkdir -p dist
name="$brand-$version.dmg"
dmg="dist/$name"
cp "$2" "$dmg"
codesign --verify --strict "$dmg"
xcrun stapler validate "$dmg"
spctl -a -t open --context context:primary-signature "$dmg"
mountpoint=$(mktemp -d)
hdiutil attach -nobrowse -readonly -mountpoint "$mountpoint" "$dmg" >/dev/null
trap 'hdiutil detach "$mountpoint" -quiet; rmdir "$mountpoint"' EXIT
app="$mountpoint/QuotaMonitor.app"
info() { /usr/libexec/PlistBuddy -c "Print :$1" "$app/Contents/Info.plist"; }
[[ "$(info CFBundleShortVersionString)" == "$version" ]]
[[ "$(info CFBundleVersion)" == "$build" ]]
[[ "$(info CFBundleName)" == "$brand" ]]
[[ "$(info BuildCommit)" == "$(git rev-parse --short HEAD)" ]]
[[ "$(info SUFeedURL)" == "$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' Resources/Info.plist)" ]]
[[ "$(info SUPublicEDKey)" == "$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' Resources/Info.plist)" ]]
[[ -L "$mountpoint/Applications" && -f "$mountpoint/.background/background.png" ]]
python3 tools/verify-privacy-manifest.py "$app/Contents/Resources/PrivacyInfo.xcprivacy"
cmp Resources/PrivacyInfo.xcprivacy "$app/Contents/Resources/PrivacyInfo.xcprivacy"
codesign --verify --deep --strict --all-architectures -R='identifier "dev.tjzhou.QuotaMonitor" and anchor apple generic and certificate leaf[subject.OU] = "4356B4HF9R"' "$app"
spctl --assess --type execute "$app"
xcrun stapler validate "$app"
rm -rf .build/QuotaMonitor.app
ditto "$app" .build/QuotaMonitor.app
(cd dist && shasum -a 256 "$name" > "$name.sha256")
