#!/bin/bash
# Builds a signed, notarized release of Magic Mount into build/release/:
#   MagicMount-<version>.zip, appcast.xml, and updates Casks/magicmount.rb.
#
# Usage: Scripts/release.sh <version>            e.g. Scripts/release.sh 1.0.0
#
# The build number counts releases: the last published appcast's build plus one,
# 1 for the first release. Set BUILD to override.
#
# Environment:
#   SIGN_IDENTITY       Developer ID Application identity (name or SHA-1), must be in a keychain
#   NOTARY_KEY_PATH     App Store Connect API key (.p8)
#   NOTARY_KEY_ID       its key ID
#   NOTARY_ISSUER_ID    its issuer ID
#   SPARKLE_KEY_PATH    file with the Sparkle EdDSA private key (base64)
#   SKIP_NOTARIZE=1     sign only, no notarization (quick local check)
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

VERSION="${1:?usage: Scripts/release.sh <version>}"
[[ "$VERSION" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || { echo "version must look like 1.2.3" >&2; exit 1; }

REPO_URL="https://github.com/hugsystems/magicmount"
FEED_URL="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' Resources/Info.plist)"
if [ -z "${BUILD:-}" ]; then
  # 404 means nothing is published yet; any other failure stops the release.
  CODE="$(curl -sSL -o /tmp/magicmount-appcast.$$ -w '%{http_code}' "$FEED_URL")" || { echo "cannot read $FEED_URL" >&2; exit 1; }
  case "$CODE" in
    200) LAST="$(sed -n 's:.*<sparkle\:version>\([0-9][0-9]*\)</sparkle\:version>.*:\1:p' /tmp/magicmount-appcast.$$ | sort -n | tail -1)"
         [ -n "$LAST" ] || { echo "no build number in $FEED_URL" >&2; exit 1; }
         BUILD=$(( LAST + 1 )) ;;
    404) BUILD=1 ;;
    *)   echo "$FEED_URL answered $CODE" >&2; exit 1 ;;
  esac
  rm -f /tmp/magicmount-appcast.$$
fi
[[ "$BUILD" =~ ^[1-9][0-9]*$ ]] || { echo "BUILD must be a positive number" >&2; exit 1; }

: "${SIGN_IDENTITY:?SIGN_IDENTITY is needed}"
: "${SPARKLE_KEY_PATH:?SPARKLE_KEY_PATH is needed}"
if [ "${SKIP_NOTARIZE:-}" != 1 ]; then
  : "${NOTARY_KEY_PATH:?NOTARY_KEY_PATH is needed}" "${NOTARY_KEY_ID:?}" "${NOTARY_ISSUER_ID:?}"
fi

APP="build/Magic Mount.app"
OUT="build/release"
ZIP_NAME="MagicMount-$VERSION.zip"
ZIP="$OUT/$ZIP_NAME"
DOWNLOAD_URL="$REPO_URL/releases/download/v$VERSION/$ZIP_NAME"
MIN_MACOS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' Resources/Info.plist)"

step() { echo; echo "==> $*"; }

step "Build $VERSION ($BUILD)"
VERSION="$VERSION" BUILD="$BUILD" SIGN_IDENTITY="$SIGN_IDENTITY" Scripts/build-app.sh
codesign --verify --strict --deep "$APP"
SIGN_INFO="$(codesign -dvv "$APP" 2>&1)"
[[ "$SIGN_INFO" == *"Authority=Developer ID Application"* ]] \
  || { echo "app is not signed with a Developer ID" >&2; exit 1; }
[[ "$SIGN_INFO" == *"(runtime)"* ]] || { echo "app is missing the hardened runtime" >&2; exit 1; }

rm -rf "$OUT"; mkdir -p "$OUT"
zip_app() { rm -f "$ZIP"; ditto -c -k --keepParent "$APP" "$ZIP"; }

if [ "${SKIP_NOTARIZE:-}" = 1 ]; then
  step "Notarization skipped"
else
  step "Notarize"
  zip_app
  xcrun notarytool submit "$ZIP" --key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" \
    --issuer "$NOTARY_ISSUER_ID" --wait --timeout 30m --output-format json > "$OUT/notary.json" || true
  STATUS="$(/usr/bin/plutil -extract status raw -o - "$OUT/notary.json" 2>/dev/null || echo unknown)"
  if [ "$STATUS" != Accepted ]; then
    cat "$OUT/notary.json" >&2 || true
    ID="$(/usr/bin/plutil -extract id raw -o - "$OUT/notary.json" 2>/dev/null || true)"
    [ -z "$ID" ] || xcrun notarytool log "$ID" --key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID" || true
    echo "notarization: $STATUS" >&2; exit 1
  fi
  xcrun stapler staple "$APP"
  xcrun stapler validate "$APP"
  ASSESS="$(spctl --assess --type exec -vv "$APP" 2>&1)"; echo "$ASSESS"
  [[ "$ASSESS" == *"source=Notarized Developer ID"* ]] || { echo "Gatekeeper does not accept the app" >&2; exit 1; }
fi
zip_app

step "Sign the update for Sparkle"
SIGN_UPDATE="$(find .build/artifacts -name sign_update -type f -perm -u+x | head -1)"
[ -x "$SIGN_UPDATE" ] || { echo "sign_update not found" >&2; exit 1; }
SIGNATURE="$("$SIGN_UPDATE" --ed-key-file "$SPARKLE_KEY_PATH" -p "$ZIP")"
"$SIGN_UPDATE" --verify --ed-key-file "$SPARKLE_KEY_PATH" "$ZIP" "$SIGNATURE"
LENGTH="$(stat -f %z "$ZIP")"
SHA256="$(shasum -a 256 "$ZIP" | cut -d' ' -f1)"

step "Write appcast.xml"
PUB_DATE="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"
cat > "$OUT/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Magic Mount</title>
    <link>$REPO_URL</link>
    <item>
      <title>$VERSION</title>
      <pubDate>$PUB_DATE</pubDate>
      <link>$REPO_URL/releases/tag/v$VERSION</link>
      <sparkle:version>$BUILD</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$MIN_MACOS</sparkle:minimumSystemVersion>
      <enclosure url="$DOWNLOAD_URL" length="$LENGTH" type="application/octet-stream" sparkle:edSignature="$SIGNATURE"/>
    </item>
  </channel>
</rss>
XML
xmllint --noout "$OUT/appcast.xml"

step "Update Casks/magicmount.rb"
mkdir -p Casks
cat > Casks/magicmount.rb <<RUBY
cask "magicmount" do
  version "$VERSION"
  sha256 "$SHA256"

  url "$REPO_URL/releases/download/v#{version}/MagicMount-#{version}.zip"
  name "Magic Mount"
  desc "Menu bar app that keeps SMB shares connected"
  homepage "$REPO_URL"

  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates true
  depends_on macos: :sonoma

  app "Magic Mount.app"
  binary "#{appdir}/Magic Mount.app/Contents/MacOS/MagicMount", target: "magicmount"

  uninstall quit: "systems.hug.magicmount"

  zap trash: [
    "~/Library/Application Support/Magic Mount",
    "~/Library/Caches/systems.hug.magicmount",
    "~/Library/HTTPStorages/systems.hug.magicmount",
    "~/Library/Preferences/systems.hug.magicmount.plist",
  ]
end
RUBY
ruby -c Casks/magicmount.rb >/dev/null

step "Done"
echo "version   $VERSION ($BUILD)"
echo "zip       $ZIP ($LENGTH bytes, sha256 $SHA256)"
echo "appcast   $OUT/appcast.xml"
echo "cask      Casks/magicmount.rb"
