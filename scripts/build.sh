#!/bin/sh
# Builds build/Tuck.app.
#
#   ./scripts/build.sh                 a fast build for this Mac
#   RELEASE=1 ./scripts/build.sh       a universal build signed with Developer ID and the
#                                      hardened runtime, ready to notarize
#
# VERSION sets the version shown in Finder (default: the latest tag, or 0.0.0).
# TUCK_SIGN_IDENTITY overrides the signing certificate.
set -eu
cd "$(dirname "$0")/.."

RELEASE="${RELEASE:-0}"
VERSION="${VERSION:-$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || true)}"
VERSION="${VERSION:-0.0.0}"
BUILD_NUMBER="$(git rev-list --count HEAD 2>/dev/null || echo 0)"

if [ "$RELEASE" = 1 ]; then
  ARCH_FLAGS="--arch arm64 --arch x86_64"
else
  ARCH_FLAGS=""
fi
# The first certificate in the keychain whose name starts with $1.
certificate() {
  security find-identity -v -p codesigning 2>/dev/null | sed -n "s/.*\"\($1:[^\"]*\)\".*/\1/p" | head -1
}

# shellcheck disable=SC2086
swift build -c release $ARCH_FLAGS
# shellcheck disable=SC2086
BIN="$(swift build -c release $ARCH_FLAGS --show-bin-path)/Tuck"

APP=build/Tuck.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Tuck"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/Tuck.icns Resources/Assets.car "$APP/Contents/Resources/"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" \
  -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP/Contents/Info.plist"

# macOS matches permission rows by signature. Development builds use the same Developer ID
# certificate as releases when there is one, so a permission granted to either works for both and
# survives rebuilds. Otherwise they use an Apple Development certificate, and ad hoc as a last
# resort (ad-hoc signatures change every build, so macOS forgets permissions each time).
IDENTITY="${TUCK_SIGN_IDENTITY:-$(certificate "Developer ID Application")}"
if [ "$RELEASE" != 1 ] && [ -z "$IDENTITY" ]; then
  IDENTITY="$(certificate "Apple Development")"
fi
if [ "$RELEASE" = 1 ]; then
  if [ -z "$IDENTITY" ]; then
    echo "No \"Developer ID Application\" certificate in your keychain. A release needs one." >&2
    exit 1
  fi
  codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
else
  codesign --force --sign "${IDENTITY:--}" "$APP"
fi
echo "Built $APP $VERSION ($BUILD_NUMBER), signed with: ${IDENTITY:-ad-hoc}"
