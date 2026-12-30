#!/usr/bin/env bash
# Builds the native app (scripts/bundle.sh) and wraps it in
# dist/SimpleRecord-<version>-macos-arm64.dmg with a .sha256 next to it.
#
# Signing: $REC_SIGN_IDENTITY (see bundle.sh). Notarisation, when all of
# $NOTARY_APPLE_ID, $NOTARY_TEAM_ID and $NOTARY_PASSWORD (an app-specific
# password) are set, or $NOTARY_PROFILE names what `xcrun notarytool
# store-credentials` saved in the keychain. Needs a Developer ID Application
# certificate.
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/bundle.sh release
version=$(cat VERSION)
dmg="dist/SimpleRecord-$version-macos-arm64.dmg"
stage=$(mktemp -d)
cp -R dist/SimpleRecord.app "$stage/"
ln -s /Applications "$stage/Applications"
rm -f "$dmg"
hdiutil create -volname "SimpleRecord" -srcfolder "$stage" -ov -format UDZO "$dmg" >/dev/null
rm -rf "$stage"
if [ -n "${REC_SIGN_IDENTITY:-}" ]; then
    codesign --force --sign "$REC_SIGN_IDENTITY" "$dmg"
fi
notary=()
if [ -n "${NOTARY_PROFILE:-}" ]; then
    notary=(--keychain-profile "$NOTARY_PROFILE")
elif [ -n "${NOTARY_APPLE_ID:-}" ] && [ -n "${NOTARY_TEAM_ID:-}" ] && [ -n "${NOTARY_PASSWORD:-}" ]; then
    notary=(--apple-id "$NOTARY_APPLE_ID" --team-id "$NOTARY_TEAM_ID" --password "$NOTARY_PASSWORD")
fi
if [ ${#notary[@]} -gt 0 ]; then
    xcrun notarytool submit "$dmg" "${notary[@]}" --wait
    xcrun stapler staple "$dmg"
else
    echo "Not notarised (no NOTARY_* settings)"
fi
# Hash from inside dist/ so the file lists the bare name and `shasum -c` works where it is downloaded.
(cd dist && shasum -a 256 "$(basename "$dmg")") | tee "$dmg.sha256"
echo "Packaged $dmg"
