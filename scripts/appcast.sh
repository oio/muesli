#!/usr/bin/env bash
#
# Sign a finished DMG for Sparkle, write the update feed (appcast.xml) for it and sign the feed.
# Called by scripts/release.sh when SPARKLE_ED_PRIVATE_KEY is set; see docs/releasing.md.
#
#   scripts/appcast.sh <dmg> <version> <marketing version> <build number> <muesli.app> <appcast.xml>
#
# Environment:
#   SPARKLE_ED_PRIVATE_KEY  the private key as `generate_keys -x` exports it (base64). Read from the
#                           environment and passed to sign_update on stdin, never written to disk.
#   MUESLI_DOWNLOAD_BASE    where the DMG will be served (default https://muesli.oio.party/download)
#   SPARKLE_BIN             folder with Sparkle's sign_update (default: the SPM artifact of the build)
#
# The feed has one item, the newest release: Sparkle offers it to every older build. The feed itself
# is signed too (sign_update appends a comment block with the signature; Sparkle 2.9 and later):
# copies built with SURequireSignedFeed take a feed only with that signature, older copies (1.0.1)
# read the block as an XML comment. Both signatures are checked here against the SUPublicEDKey of
# the built app, which is the check installed copies make.
#
# The release mirror (gateway/muesli_gateway/mirror.py, check_appcast) accepts exactly the feed
# written here, element for element. Change the two together (gateway/tests/test_appcast_script.py
# runs this script and gives the result to the mirror's check), and do not edit a feed after it is
# signed: any changed byte makes installed copies refuse it.
set -euo pipefail
cd "$(dirname "$0")/.."

die() { echo "!! $*" >&2; exit 1; }
[[ $# -eq 6 ]] || die "usage: scripts/appcast.sh <dmg> <version> <marketing version> <build number> <muesli.app> <appcast.xml>"
DMG=$1 VERSION=$2 MARKETING=$3 BUILD_NUMBER=$4 APP=$5 OUT=$6
: "${SPARKLE_ED_PRIVATE_KEY:?set SPARKLE_ED_PRIVATE_KEY (see docs/releasing.md)}"
[[ -f $DMG ]] || die "no such DMG: $DMG"
[[ $BUILD_NUMBER =~ ^[0-9]+$ ]] || die "build number must be a number: $BUILD_NUMBER"
[[ $OUT == *.xml ]] || die "the feed's name must end in .xml (sign_update signs only such a file as a feed): $OUT"

BASE=${MUESLI_DOWNLOAD_BASE:-https://muesli.oio.party/download}
BIN=${SPARKLE_BIN:-build-release/SourcePackages/artifacts/sparkle/Sparkle/bin}
[[ -x "$BIN/sign_update" ]] || die "sign_update not found in $BIN (build first, or set SPARKLE_BIN)"

SIGNATURE=$(printf '%s' "$SPARKLE_ED_PRIVATE_KEY" | "$BIN/sign_update" --ed-key-file - -p "$DMG")
[[ -n $SIGNATURE ]] || die "sign_update gave no signature"
LENGTH=$(stat -f %z "$DMG")

INFO="$APP/Contents/Info.plist"
PUBLIC_KEY=$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$INFO")
MIN_OS=$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$INFO")
APP_BUILD=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$INFO")
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$INFO")
[[ $APP_BUILD == "$BUILD_NUMBER" ]] || die "the app's build number is $APP_BUILD, the feed would say $BUILD_NUMBER"
if [[ $PUBLIC_KEY == __SPARKLE_PUBLIC_KEY__ ]]; then
  echo "!! the app has the placeholder SUPublicEDKey: signature not checked against it (test build)" >&2
else
  swift scripts/verify-update-signature.swift "$DMG" "$SIGNATURE" "$PUBLIC_KEY" \
    || die "the DMG's Sparkle signature does not verify with the app's SUPublicEDKey: SPARKLE_ED_PRIVATE_KEY and Config/muesli-Info.plist are not a pair"
  echo "-- signature verifies with the app's SUPublicEDKey"
fi

NAME=$(basename "$DMG")
cat > "$OUT" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>muesli</title>
    <link>https://muesli.oio.party/appcast.xml</link>
    <description>muesli updates</description>
    <language>en</language>
    <sparkle:bundleIdentifier>$BUNDLE_ID</sparkle:bundleIdentifier>
    <item>
      <title>muesli $MARKETING</title>
      <pubDate>$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')</pubDate>
      <sparkle:version>$BUILD_NUMBER</sparkle:version>
      <sparkle:shortVersionString>$MARKETING</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$MIN_OS</sparkle:minimumSystemVersion>
      <enclosure url="$BASE/$NAME" length="$LENGTH" type="application/octet-stream" sparkle:edSignature="$SIGNATURE"/>
    </item>
  </channel>
</rss>
XML
xmllint --noout "$OUT" || die "appcast.xml is not well-formed"

# Sign the feed, last: the signature covers every byte written above. No warning comment
# (--disable-signing-warning): with it sign_update would rewrite the XML before signing it.
printf '%s' "$SPARKLE_ED_PRIVATE_KEY" | "$BIN/sign_update" --ed-key-file - --disable-signing-warning "$OUT" > /dev/null \
  || die "sign_update could not sign the feed"
grep -q '^<!-- sparkle-signatures:$' "$OUT" || die "sign_update did not sign the feed (is this Sparkle older than 2.9?)"
xmllint --noout "$OUT" || die "the signed appcast.xml is not well-formed"
if [[ $PUBLIC_KEY == __SPARKLE_PUBLIC_KEY__ ]]; then
  echo "!! the app has the placeholder SUPublicEDKey: the feed's signature is not checked against it (test build)" >&2
else
  swift scripts/verify-update-signature.swift --feed "$OUT" "$PUBLIC_KEY" "$DMG" \
    || die "the signed feed does not verify with the app's SUPublicEDKey"
  echo "-- the feed's signature verifies with the app's SUPublicEDKey"
fi
echo "-- $OUT: muesli $MARKETING (build $BUILD_NUMBER), $BASE/$NAME, $LENGTH bytes, signed"
