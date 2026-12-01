#!/usr/bin/env bash
# Builds the native app and assembles dist/SimpleRecord.app.
#   apple/scripts/bundle.sh [debug|release]
# Signs with $REC_SIGN_IDENTITY if set, else the first "Apple Development"
# certificate in the keychain, else ad hoc. A real certificate keeps the
# Screen Recording, Camera and Microphone grants across rebuilds; with ad hoc
# signing macOS treats every build as a new app, so a switch that looks on in
# System Settings belongs to an old build and does nothing.
set -euo pipefail
cd "$(dirname "$0")/.."
config="${1:-release}"
swift build -c "$config" --product SimpleRecord
bin="$(swift build -c "$config" --show-bin-path)/SimpleRecord"

app=dist/SimpleRecord.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin" "$app/Contents/MacOS/SimpleRecord"
cp ../support/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
version=$(cat VERSION 2>/dev/null || sed -n 's/^version = "\(.*\)"/\1/p' ../Cargo.toml | head -1)
sed -e "s|<string>simple-record</string>|<string>SimpleRecord</string>|" \
    -e "s|<string>com.heyfabrika.rec</string>|<string>com.heyfabrika.rec.native</string>|" \
    -e "s|<string>0.1.0</string>|<string>${version:-0.1.0}</string>|" \
    ../support/Info.plist > "$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string "${BUILD_NUMBER:-${version:-0.1.0}}" "$app/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "${version:-0.1.0}" "$app/Contents/Info.plist"
plutil -replace NSSpeechRecognitionUsageDescription \
    -string "SimpleRecord turns your voice into captions, on this Mac." "$app/Contents/Info.plist"

identity="${REC_SIGN_IDENTITY:-}"
if [ -z "$identity" ]; then
    identity=$(security find-identity -v -p codesigning 2>/dev/null \
        | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -1)
fi
if [ -z "$identity" ]; then
    identity="-"
    echo "warning: signing ad hoc; privacy grants will reset on every build" >&2
fi
codesign --force --options runtime --entitlements scripts/SimpleRecord.entitlements --sign "$identity" "$app"
echo "Built $app (signed: $identity)"
