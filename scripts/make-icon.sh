#!/bin/sh
# Compiles Resources/Tuck.icon (an Icon Composer document) into the files the app bundle uses:
#   Resources/Assets.car  the Liquid Glass icon macOS 26 shows
#   Resources/Tuck.icns   the full-size fallback for macOS 14 and 15
#   assets/icon.png       the image in the README
# Needs Xcode 26. The outputs are committed, so building Tuck itself only needs the command line tools.
set -eu
cd "$(dirname "$0")/.."

ICTOOL="$(xcode-select -p)/../Applications/Icon Composer.app/Contents/Executables/ictool"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

xcrun actool "$PWD/Resources/Tuck.icon" --compile "$TMP" --app-icon Tuck \
  --target-device mac --platform macosx --minimum-deployment-target 14.0 \
  --output-partial-info-plist "$TMP/partial.plist" >/dev/null
cp "$TMP/Assets.car" Resources/Assets.car

# actool's own .icns stops at 256 px, so render every size with ictool instead.
# ictool draws the shape edge to edge. Older macOS icons leave a margin (an 824 px body on a
# 1024 px canvas), so render smaller and pad with transparency.
mkdir "$TMP/Tuck.iconset"
render() { # pixels file
  body=$(( $1 * 824 / 1024 ))
  "$ICTOOL" "$PWD/Resources/Tuck.icon" --export-image --output-file "$2" --platform macOS \
    --rendition Default --width "$body" --height "$body" --scale 1 >/dev/null
  sips -p "$1" "$1" "$2" >/dev/null
}
for size in 16 32 128 256 512; do
  render $size "$TMP/Tuck.iconset/icon_${size}x${size}.png"
  render $(( size * 2 )) "$TMP/Tuck.iconset/icon_${size}x${size}@2x.png"
done
iconutil -c icns "$TMP/Tuck.iconset" -o Resources/Tuck.icns
render 256 assets/icon.png

echo "Updated Resources/Assets.car, Resources/Tuck.icns and assets/icon.png"
