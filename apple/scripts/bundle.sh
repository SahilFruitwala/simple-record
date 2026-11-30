#!/usr/bin/env bash
# Builds the native app and assembles dist/SimpleRecord.app.
#   apple/scripts/bundle.sh [debug|release]
# Signs with $REC_SIGN_IDENTITY if set (keeps privacy grants across builds),
# else ad hoc.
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
version=$(sed -n 's/^version = "\(.*\)"/\1/p' ../Cargo.toml | head -1)
sed -e "s|<string>simple-record</string>|<string>SimpleRecord</string>|" \
    -e "s|<string>com.heyfabrika.rec</string>|<string>com.heyfabrika.rec.native</string>|" \
    -e "s|<string>0.1.0</string>|<string>${version:-0.1.0}</string>|" \
    ../support/Info.plist > "$app/Contents/Info.plist"

identity="${REC_SIGN_IDENTITY:--}"
codesign --force --options runtime --sign "$identity" "$app"
echo "Built $app"
