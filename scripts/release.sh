#!/bin/bash
# Publish a new AltTab release to GitHub, with an in-app update feed for Sparkle.
#
#   1. Bump VERSION and add a "## <version>" section to CHANGELOG.md
#   2. Commit to main
#   3. ./scripts/release.sh
#
# Produces, for tag v<version>:
#   AltTab.dmg            first-time install (stable link: releases/latest/download/AltTab.dmg)
#   AltTab-<version>.zip  the update Sparkle downloads, EdDSA-signed
#   appcast.xml           the feed every installed copy checks (SUFeedURL)
#
# Notarization runs when a notarytool keychain profile named $NOTARY_PROFILE (default "AltTab")
# exists; create it once with:
#   xcrun notarytool store-credentials AltTab --apple-id <you@example.com> --team-id VV9H6X2WST
set -euo pipefail
cd "$(dirname "$0")/.."

REPO="angelobaricante/alt-tab"
NOTARY_PROFILE="${NOTARY_PROFILE:-AltTab}"
SPARKLE_ACCOUNT="alttab"
SPARKLE_BIN=".build/artifacts/sparkle/Sparkle/bin"
VERSION="$(tr -d '[:space:]' < VERSION)"
TAG="v$VERSION"

die() { echo "error: $*" >&2; exit 1; }

# --- Preflight ---------------------------------------------------------------
[ "$(git branch --show-current)" = "main" ] || die "release from main"
[ -z "$(git status --porcelain)" ] || die "working tree has uncommitted changes"
git rev-parse -q --verify "refs/tags/$TAG" >/dev/null && die "tag $TAG already exists"
git ls-remote --exit-code --tags origin "$TAG" >/dev/null 2>&1 && die "tag $TAG already exists on origin"

NOTES="$(awk -v v="$VERSION" '
  $0 ~ "^## " { if (found) exit; if ($2 == v) { found = 1; next } }
  found { print }' CHANGELOG.md | sed -e '/./,$!d')"
[ -n "$NOTES" ] || die "CHANGELOG.md has no '## $VERSION' section"

NOTARIZE=0
if xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
  NOTARIZE=1
else
  echo "warning: no notarytool profile '$NOTARY_PROFILE'; publishing without notarization." >&2
fi

# --- Build ---------------------------------------------------------------------
./build.sh
APP="build/AltTab.app"
IDENTITY="$(codesign -dv "$APP" 2>&1 | awk -F= '/^Authority=/{print $2; exit}')"
[[ "$IDENTITY" == Developer\ ID* ]] || die "release builds must be signed with a Developer ID (got: ${IDENTITY:-ad-hoc})"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")"

DIST="build/dist"
rm -rf "$DIST" && mkdir -p "$DIST"

notarize() {
  xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait
}

if [ "$NOTARIZE" = 1 ]; then
  ditto -c -k --keepParent "$APP" "$DIST/notarize.zip"
  notarize "$DIST/notarize.zip"
  xcrun stapler staple "$APP"
  rm "$DIST/notarize.zip"
fi

ZIP="$DIST/AltTab-$VERSION.zip"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

DMG="$DIST/AltTab.dmg"
STAGE="$(mktemp -d)"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname "AltTab" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
rm -rf "$STAGE"
codesign --force --timestamp --sign "$IDENTITY" "$DMG"
if [ "$NOTARIZE" = 1 ]; then
  notarize "$DMG"
  xcrun stapler staple "$DMG"
fi

# --- Update feed -----------------------------------------------------------------
SIGNATURE="$("$SPARKLE_BIN/sign_update" --account "$SPARKLE_ACCOUNT" "$ZIP")"   # sparkle:edSignature="…" length="…"
NOTES_HTML="$(sed -E \
  -e 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g' \
  -e 's/^[-*] (.*)/<li>\1<\/li>/' \
  -e '/^<li>/!{/./s/.*/<p>&<\/p>/;}' <<<"$NOTES")"

cat > "$DIST/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>AltTab</title>
    <link>https://github.com/$REPO</link>
    <item>
      <title>Version $VERSION</title>
      <pubDate>$(LC_ALL=C date -R)</pubDate>
      <sparkle:version>$BUILD</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <description><![CDATA[<ul>$NOTES_HTML</ul>]]></description>
      <enclosure url="https://github.com/$REPO/releases/download/$TAG/AltTab-$VERSION.zip" type="application/octet-stream" $SIGNATURE/>
    </item>
  </channel>
</rss>
XML

# --- Publish ---------------------------------------------------------------------
git tag -a "$TAG" -m "AltTab $VERSION"
git push origin main "$TAG"
gh release create "$TAG" "$DMG" "$ZIP" "$DIST/appcast.xml" \
  --repo "$REPO" --title "AltTab $VERSION" --notes "$NOTES" --latest

echo "Released AltTab $VERSION (build $BUILD)$([ "$NOTARIZE" = 1 ] && echo ', notarized')"
echo "Download: https://github.com/$REPO/releases/latest/download/AltTab.dmg"
