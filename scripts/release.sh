#!/usr/bin/env bash
#
# Build a Release muesli.app and package it as dist/muesli-<version>.dmg.
#
#   scripts/release.sh --adhoc   ad-hoc signed, for testing; first launch needs right-click > Open
#   scripts/release.sh           Developer ID signed, hardened runtime, notarized, stapled
#
# Environment for the default mode (see docs/signing.md):
#   MUESLI_SIGN_IDENTITY   e.g. "Developer ID Application: oio (TEAMID)"
#   MUESLI_TEAM_ID         the 10-character team id of oio's organization account
#   MUESLI_NOTARY_PROFILE  keychain profile name made with `xcrun notarytool store-credentials`
# Optional:
#   MUESLI_ARCHS             default arm64
#   MUESLI_VERSION           overrides the VERSION file / git describe
#   MUESLI_NOTARY_KEYCHAIN   keychain file that holds the notary profile, when it is not the login
#                            keychain (the GitHub workflow uses a temporary one)
#   SPARKLE_ED_PRIVATE_KEY   Sparkle's private key (base64). When set, the DMG is signed for Sparkle
#                            and dist/appcast.xml is written (scripts/appcast.sh, docs/releasing.md)
# On GitHub Actions (CI=true) the same script runs from .github/workflows/release.yml.
#
# The xcodeproj is not edited: signing is set with build-setting overrides (the project has no
# development team of its own).
set -euo pipefail
cd "$(dirname "$0")/.."

MODE=release
case "${1:-}" in
  --adhoc) MODE=adhoc ;;
  "") ;;
  *) echo "usage: scripts/release.sh [--adhoc]" >&2; exit 2 ;;
esac

die() { echo "!! $*" >&2; exit 1; }

if [[ $MODE == release ]]; then
  : "${MUESLI_SIGN_IDENTITY:?set MUESLI_SIGN_IDENTITY (Developer ID Application identity); see docs/signing.md. For a test build use --adhoc}"
  : "${MUESLI_TEAM_ID:?set MUESLI_TEAM_ID (oio organization team id); see docs/signing.md}"
  : "${MUESLI_NOTARY_PROFILE:?set MUESLI_NOTARY_PROFILE (notarytool keychain profile); see docs/signing.md}"
  security find-identity -v -p codesigning | grep -qF "$MUESLI_SIGN_IDENTITY" \
    || die "identity '$MUESLI_SIGN_IDENTITY' not found in the keychain (security find-identity -v -p codesigning)"
  # The build number counts the commits (scripts/build-number.sh), and Sparkle compares build
  # numbers: a shallow clone would give a low count and installed copies would never see the
  # release as newer.
  [[ $(git rev-parse --is-shallow-repository 2>/dev/null) != true ]] \
    || die "this is a shallow clone; the build number needs the full history (git fetch --unshallow, or fetch-depth: 0)"
  # A release whose app cannot verify updates would strand its users on that version.
  SU_KEY=$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' Config/muesli-Info.plist 2>/dev/null || true)
  [[ -n $SU_KEY && $SU_KEY != __SPARKLE_PUBLIC_KEY__ ]] \
    || die "SUPublicEDKey in Config/muesli-Info.plist is still the placeholder; see docs/releasing.md"
fi
NOTARY_ARGS=()
if [[ $MODE == release ]]; then
  NOTARY_ARGS=(--keychain-profile "$MUESLI_NOTARY_PROFILE")
  [[ -z "${MUESLI_NOTARY_KEYCHAIN:-}" ]] || NOTARY_ARGS+=(--keychain "$MUESLI_NOTARY_KEYCHAIN")
fi

# Version: env, then VERSION file, then git describe.
if [[ -n "${MUESLI_VERSION:-}" ]]; then VERSION=$MUESLI_VERSION
elif [[ -f VERSION ]]; then VERSION=$(tr -d '[:space:]' < VERSION)
else VERSION=$(git describe --tags --always --dirty 2>/dev/null || echo 0.0.0)
fi
VERSION=${VERSION#v}
# A base plus the commit count; refuses a number that is not above the builds already released.
BUILD_NUMBER=$(scripts/build-number.sh) || die "no usable build number (scripts/build-number.sh)"
ARCHS=${MUESLI_ARCHS:-arm64}
[[ $MODE == adhoc ]] && VERSION="$VERSION-adhoc"

# Marketing version must be numeric; use the leading x.y.z of the version if there is one.
MARKETING=$(echo "$VERSION" | sed -nE 's/^([0-9]+(\.[0-9]+){1,2})([-+].*)?$/\1/p')
MARKETING=${MARKETING:-1.0}

DERIVED=build-release
DIST=dist
APP="$DERIVED/Build/Products/Release/muesli.app"
DMG="$DIST/muesli-$VERSION.dmg"
mkdir -p "$DIST" "$DERIVED"

LOAD=$(uptime | sed -E 's/.*load averages?: ([0-9]+).*/\1/')
[[ $LOAD -le 16 ]] || echo "!! machine load is $LOAD (> 16); the build will be slow. Consider waiting." >&2

if [[ $MODE == adhoc ]]; then
  SIGN_ARGS=(CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER=)
else
  SIGN_ARGS=(CODE_SIGN_STYLE=Manual "CODE_SIGN_IDENTITY=$MUESLI_SIGN_IDENTITY" "DEVELOPMENT_TEAM=$MUESLI_TEAM_ID"
             PROVISIONING_PROFILE_SPECIFIER= "OTHER_CODE_SIGN_FLAGS=--timestamp")
fi

# A CI runner has nobody to click "Trust & Enable" for the packages' macros and build plugins.
CI_ARGS=()
[[ -z "${CI:-}" ]] || CI_ARGS=(-skipMacroValidation -skipPackagePluginValidation)

echo "==> Building muesli $VERSION ($MODE, $ARCHS)"
xcodebuild \
  -project muesli.xcodeproj -scheme muesli -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath "$DERIVED" \
  ${CI_ARGS[@]+"${CI_ARGS[@]}"} \
  ARCHS="$ARCHS" ONLY_ACTIVE_ARCH=NO \
  MARKETING_VERSION="$MARKETING" CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
  "${SIGN_ARGS[@]}" \
  build 2>&1 | tee "$DERIVED/xcodebuild.log" | tail -n 25
[[ -d $APP ]] || die "build did not produce $APP"

# Re-sign the app bundle with the release entitlements (adds audio-input, needed under the hardened
# runtime). Done here, not as a build-setting override, because overrides also hit the SPM packages'
# resource bundles. The nested bundles keep the signature xcodebuild gave them.
if [[ $MODE == adhoc ]]; then ID=-; TS=--timestamp=none; else ID=$MUESLI_SIGN_IDENTITY; TS=--timestamp; fi

# Sparkle.framework is the exception: xcodebuild signs the framework but not the helpers inside it
# (they arrive signed by the Sparkle project, without our team and without a secure timestamp),
# and notarization rejects that. Sign them inside out, then the framework, then the app.
# Downloader.xpc carries its own entitlements, which must stay.
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
[[ -d $SPARKLE ]] || die "Sparkle.framework is not in the built app"
SPARKLE_V="$SPARKLE/Versions/Current"
for helper in XPCServices/Installer.xpc XPCServices/Downloader.xpc Autoupdate Updater.app; do
  [[ -e "$SPARKLE_V/$helper" ]] || die "Sparkle helper missing: $helper (did Sparkle's layout change?)"
  PRESERVE=()
  [[ $helper != XPCServices/Downloader.xpc ]] || PRESERVE=(--preserve-metadata=entitlements)
  codesign --force --options runtime $TS --sign "$ID" ${PRESERVE[@]+"${PRESERVE[@]}"} "$SPARKLE_V/$helper"
done
codesign --force --options runtime $TS --sign "$ID" "$SPARKLE"

codesign --force --options runtime $TS --sign "$ID" \
  --entitlements scripts/release.entitlements "$APP"

notarize() { # <file>
  xcrun notarytool submit "$1" "${NOTARY_ARGS[@]}" --wait | tee "$DERIVED/notary.log"
  if ! grep -q "status: Accepted" "$DERIVED/notary.log"; then
    # Print Apple's reasons here: on a CI runner nobody can ask for the log afterwards.
    local id
    id=$(sed -nE 's/^ *id: ([0-9a-f-]+).*/\1/p' "$DERIVED/notary.log" | head -n 1)
    [[ -z $id ]] || xcrun notarytool log "$id" "${NOTARY_ARGS[@]}" || true
    die "notarization was not accepted"
  fi
}

if [[ $MODE == release ]]; then
  echo "==> Notarizing the app"
  ZIP="$DERIVED/muesli-notarize.zip"
  rm -f "$ZIP"
  ditto -c -k --keepParent "$APP" "$ZIP"
  notarize "$ZIP"
  xcrun stapler staple "$APP"
fi

echo "==> Building $DMG"
STAGE=$(mktemp -d "$DERIVED/dmg.XXXXXX")
cp -R "$APP" "$STAGE/muesli.app"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -quiet -volname "muesli" -srcfolder "$STAGE" -fs HFS+ -format UDZO "$DMG"
rm -rf "$STAGE"

if [[ $MODE == release ]]; then
  codesign --force --timestamp --sign "$MUESLI_SIGN_IDENTITY" "$DMG"
  echo "==> Notarizing the DMG"
  notarize "$DMG"
  xcrun stapler staple "$DMG"
fi

echo
echo "==> Checks"
echo "-- codesign --verify --deep --strict"
codesign --verify --deep --strict --verbose=2 "$APP" 2>&1 && echo "OK"
echo "-- Sparkle helpers"
for helper in XPCServices/Installer.xpc XPCServices/Downloader.xpc Autoupdate Updater.app; do
  codesign --verify --strict "$SPARKLE_V/$helper" || die "Sparkle helper is not validly signed: $helper"
  if [[ $MODE == release ]]; then
    codesign -dvv "$SPARKLE_V/$helper" 2>&1 | grep -q "TeamIdentifier=$MUESLI_TEAM_ID" \
      || die "Sparkle helper is not signed by team $MUESLI_TEAM_ID: $helper"
    codesign -dvv "$SPARKLE_V/$helper" 2>&1 | grep -q "flags=.*runtime" \
      || die "Sparkle helper has no hardened runtime: $helper"
  fi
done
echo "OK"
echo "-- update feed: $(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$APP/Contents/Info.plist")"
echo "-- signature"
codesign -dvv "$APP" 2>&1 | grep -E 'Identifier|Authority|TeamIdentifier|Timestamp|flags|Signature' || true
echo "-- entitlements"
codesign -d --entitlements - "$APP" 2>/dev/null | grep -E 'com.apple' || true
echo "-- architectures: $(lipo -archs "$APP/Contents/MacOS/muesli")"
echo "-- minimum macOS: $(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$APP/Contents/Info.plist")"
echo "-- version: $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist") ($(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist"))"
echo "-- spctl -a -vv (Gatekeeper)"
if spctl -a -vv "$APP" 2>&1; then :; else
  [[ $MODE == adhoc ]] && echo "(expected to be rejected: an ad-hoc build is not Developer ID signed or notarized)" \
    || die "Gatekeeper rejected the release app"
fi
if [[ $MODE == release ]]; then
  echo "-- stapler validate"
  xcrun stapler validate "$APP"
  xcrun stapler validate "$DMG"
fi

# Sparkle: sign the finished DMG (after stapling, which changes the file) and write the feed.
if [[ -n "${SPARKLE_ED_PRIVATE_KEY:-}" ]]; then
  echo
  echo "==> Sparkle appcast"
  scripts/appcast.sh "$DMG" "$VERSION" "$MARKETING" "$BUILD_NUMBER" "$APP" "$DIST/appcast.xml"
elif [[ $MODE == release ]]; then
  echo
  echo "!! SPARKLE_ED_PRIVATE_KEY is not set: no appcast.xml written, installed copies will not see this build." >&2
fi

echo
echo "==> $DMG ($(du -h "$DMG" | cut -f1))"
if [[ $MODE == adhoc ]]; then
  echo "This build is NOT notarized. On first launch: right-click muesli.app > Open > Open"
  echo "(on macOS 15+ if that is refused: System Settings > Privacy & Security > Open Anyway)."
fi
