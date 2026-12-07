#!/bin/sh
# Builds build/Tuck.app.
#
#   ./scripts/build.sh                 a fast build for this Mac, signed for development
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
  CERT="Developer ID Application"
else
  ARCH_FLAGS=""
  CERT="Apple Development"
fi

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

# Development builds are signed with a stable identity when there is one, so macOS keeps the
# Accessibility and Screen Recording permissions across rebuilds. Ad-hoc signatures change every
# build, which makes macOS forget them.
IDENTITY="${TUCK_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null \
  | sed -n "s/.*\"\($CERT:[^\"]*\)\".*/\1/p" | head -1)}"
if [ "$RELEASE" = 1 ]; then
  if [ -z "$IDENTITY" ]; then
    echo "No \"$CERT\" certificate in your keychain. A release needs one." >&2
    exit 1
  fi
  codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
else
  codesign --force --sign "${IDENTITY:--}" "$APP"
fi
echo "Built $APP $VERSION ($BUILD_NUMBER), signed with: ${IDENTITY:-ad-hoc}"
