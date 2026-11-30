#!/bin/bash
# Builds "360 Reframer.app" (Apple Silicon) into ./build
#
#   ./build.sh            local build, ad-hoc signed (runs on this Mac only)
#   ./build.sh --release  Developer ID signed + notarized app and DMG, ready to share
#
# Release settings (override with environment variables):
#   SIGN_IDENTITY   signing identity  (default: the first "Developer ID Application" in the keychain)
#   NOTARY_PROFILE  notarytool keychain profile (default: "notary",
#                   created once with: xcrun notarytool store-credentials "notary" --team-id <TEAM>)
set -euo pipefail
cd "$(dirname "$0")"

RELEASE=0
case "${1:-}" in
  "") ;;
  --release) RELEASE=1 ;;
  *) echo "Usage: $0 [--release]" >&2; exit 2 ;;
esac

echo "▸ Compiling (release, arm64)…"
swift build -c release --arch arm64
BIN="$(swift build -c release --arch arm64 --show-bin-path)/Reframer360"

APP="build/360 Reframer.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Reframer360"
cp Resources/Info.plist "$APP/Contents/Info.plist"
if [ -d Resources/AppIcon.iconset ]; then
  iconutil -c icns Resources/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
fi

if [ "$RELEASE" -eq 0 ]; then
  echo "▸ Signing (ad-hoc)…"
  codesign --force --deep --sign - "$APP"
  echo "✓ Built: $APP"
  echo "  Run:     open \"$APP\""
  echo "  Install: cp -R \"$APP\" /Applications/"
  exit 0
fi

# ---------------------------------------------------------------- release ---
NOTARY_PROFILE="${NOTARY_PROFILE:-notary}"
if [ -z "${SIGN_IDENTITY:-}" ]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning \
    | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -1)"
fi
if [ -z "$SIGN_IDENTITY" ]; then
  echo "✗ No \"Developer ID Application\" certificate found in the keychain." >&2
  exit 1
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Resources/Info.plist)"
DMG="build/360-Reframer-$VERSION.dmg"
WORK="build/release-work"
rm -rf "$WORK" "$DMG"
mkdir -p "$WORK"

# Sends a file to Apple's notary service and fails with Apple's log if it is not accepted.
notarize() {
  local file="$1" result="$WORK/notary-result.plist" id status
  echo "▸ Notarizing $(basename "$file") (usually a few minutes)…"
  xcrun notarytool submit "$file" --keychain-profile "$NOTARY_PROFILE" --wait \
    --output-format plist > "$result" || true
  id="$(/usr/libexec/PlistBuddy -c 'Print id' "$result" 2>/dev/null || true)"
  status="$(/usr/libexec/PlistBuddy -c 'Print status' "$result" 2>/dev/null || true)"
  if [ -z "$status" ]; then cat "$result" >&2; fi
  if [ "$status" != "Accepted" ]; then
    echo "✗ Notarization of $(basename "$file") failed (status: ${status:-unknown})." >&2
    [ -n "$id" ] && xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" >&2 || true
    exit 1
  fi
  echo "  Accepted (submission $id)"
}

echo "▸ Signing with \"$SIGN_IDENTITY\" (hardened runtime)…"
codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
codesign --verify --strict --verbose=2 "$APP"

# 1) Notarize the app itself and staple the ticket, so it opens without warnings
#    even after it is copied out of the DMG and the Mac is offline.
ditto -c -k --keepParent "$APP" "$WORK/app.zip"
notarize "$WORK/app.zip"
xcrun stapler staple "$APP"

# 2) DMG with the stapled app and a shortcut to /Applications.
echo "▸ Creating $(basename "$DMG")…"
mkdir -p "$WORK/dmg"
ditto "$APP" "$WORK/dmg/360 Reframer.app"
ln -s /Applications "$WORK/dmg/Applications"
hdiutil create -quiet -volname "360 Reframer $VERSION" -srcfolder "$WORK/dmg" -ov -format UDZO "$DMG"
codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG"
notarize "$DMG"
xcrun stapler staple "$DMG"

echo "▸ Checking with Gatekeeper…"
spctl --assess --type execute --verbose=2 "$APP"
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
rm -rf "$WORK"

echo "✓ Release ready:"
echo "  App: $APP  (signed, notarized, stapled)"
echo "  DMG: $DMG  (share this file)"
