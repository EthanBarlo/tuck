#!/bin/sh
# Builds, signs, notarizes and publishes a release of Tuck.
#
#   ./scripts/release.sh 1.2.0             publish v1.2.0 on GitHub
#   DRY_RUN=1 ./scripts/release.sh 1.2.0   do everything except tag and publish
#
# One-time setup: store notary credentials in your keychain under the profile "tuck-notary"
# (see "Releasing" in the README).
set -eu
cd "$(dirname "$0")/.."

VERSION="${1:-}"
DRY_RUN="${DRY_RUN:-0}"
PROFILE="${TUCK_NOTARY_PROFILE:-tuck-notary}"
TAG="v$VERSION"
DMG="build/Tuck-$VERSION.dmg"

fail() { echo "release: $*" >&2; exit 1; }

echo "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || fail "usage: $0 <version>, e.g. 1.2.0"
if [ "$DRY_RUN" != 1 ]; then
  [ -z "$(git status --porcelain)" ] || fail "commit or stash your changes first"
  [ "$(git rev-parse --abbrev-ref HEAD)" = main ] || fail "release from main"
  git fetch --quiet --tags origin
  [ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || fail "main isn't in sync with origin/main"
  ! git rev-parse -q --verify "refs/tags/$TAG" >/dev/null || fail "$TAG already exists"
  gh auth status >/dev/null 2>&1 || fail "log in with: gh auth login"
fi
xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null 2>&1 \
  || fail "no notary credentials under \"$PROFILE\". See \"Releasing\" in the README."

echo "==> Building Tuck $VERSION"
RELEASE=1 VERSION="$VERSION" ./scripts/build.sh

echo "==> Making $DMG"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp -R build/Tuck.app "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -quiet -volname "Tuck $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO "$DMG"
IDENTITY="$(codesign -dvv build/Tuck.app 2>&1 | sed -n 's/^Authority=\(Developer ID Application:.*\)/\1/p')"
codesign --sign "$IDENTITY" --timestamp "$DMG"

echo "==> Notarizing (usually a few minutes)"
xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait
xcrun stapler staple "$DMG"
# The app inside the disk image is covered by the same notarization; staple it too so the
# copy in build/ passes Gatekeeper offline.
xcrun stapler staple build/Tuck.app

echo "==> Checking Gatekeeper accepts it"
spctl --assess --type open --context context:primary-signature -v "$DMG"
spctl --assess --type execute -v build/Tuck.app

if [ "$DRY_RUN" = 1 ]; then
  echo "Dry run: built and notarized $DMG. Nothing was tagged or published."
  exit 0
fi

echo "==> Publishing $TAG"
git tag -a "$TAG" -m "Tuck $VERSION"
git push origin "$TAG"
gh release create "$TAG" "$DMG" --title "Tuck $VERSION" --generate-notes --verify-tag
echo "Released $TAG: $(gh release view "$TAG" --json url -q .url)"
