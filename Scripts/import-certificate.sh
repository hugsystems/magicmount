#!/bin/bash
# Puts the Developer ID certificate into a temporary keychain for codesign, for CI.
# Prints the identity's SHA-1, which Scripts/release.sh takes as SIGN_IDENTITY.
#
# Usage: Scripts/import-certificate.sh <keychain path>
#
# Environment:
#   DEVELOPER_ID_P12            the .p12 (certificate and private key), base64
#   DEVELOPER_ID_P12_PASSWORD   its password
#
# Remove the keychain afterwards with: security delete-keychain <keychain path>
set -euo pipefail

KEYCHAIN="${1:?usage: Scripts/import-certificate.sh <keychain path>}"
: "${DEVELOPER_ID_P12:?DEVELOPER_ID_P12 is needed}" "${DEVELOPER_ID_P12_PASSWORD:?DEVELOPER_ID_P12_PASSWORD is needed}"

WORK="$(mktemp -d)"
trap 'rm -P "$WORK"/* 2>/dev/null; rm -rf "$WORK"' EXIT
umask 077
printf '%s' "$DEVELOPER_ID_P12" | base64 --decode > "$WORK/developer-id.p12"
# openssl reads the password from the environment, so it never shows up in a process list.
P12_PASS="$DEVELOPER_ID_P12_PASSWORD"; export P12_PASS
# Plain PEM without bag attributes, which `security import` reads on its own.
# The system's LibreSSL, not whatever `openssl` is on the PATH: GitHub's runners put
# Homebrew's OpenSSL 4 first, which rejects the legacy encryption Keychain Access uses
# for .p12 exports.
OPENSSL=/usr/bin/openssl
$OPENSSL pkcs12 -in "$WORK/developer-id.p12" -passin env:P12_PASS -nocerts -nodes 2>"$WORK/err" \
  | $OPENSSL pkey -out "$WORK/key.pem" 2>>"$WORK/err" || true
$OPENSSL pkcs12 -in "$WORK/developer-id.p12" -passin env:P12_PASS -clcerts -nokeys 2>>"$WORK/err" \
  | $OPENSSL x509 -out "$WORK/cert.pem" 2>>"$WORK/err" || true
unset P12_PASS
if ! grep -qs 'PRIVATE KEY' "$WORK/key.pem" || ! grep -qs 'CERTIFICATE' "$WORK/cert.pem"; then
  echo "cannot read the .p12 (wrong password?):" >&2; head -5 "$WORK/err" >&2; exit 1
fi
# A throwaway password for a throwaway keychain.
KEYCHAIN_PASSWORD="$($OPENSSL rand -hex 24)"

security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN" >&2
security set-keychain-settings -lut 21600 "$KEYCHAIN" >&2
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN" >&2
security import "$WORK/key.pem" -k "$KEYCHAIN" -t priv -T /usr/bin/codesign >&2
security import "$WORK/cert.pem" -k "$KEYCHAIN" -t cert >&2
# Lets codesign use the key without a prompt.
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN" >/dev/null

# codesign only finds identities in keychains on the search list.
EXISTING=()
while IFS= read -r line; do
  line="${line#"${line%%[![:space:]]*}"}"; line="${line%\"}"; line="${line#\"}"
  [ -n "$line" ] && [ "$line" != "$KEYCHAIN" ] && EXISTING+=("$line")
done < <(security list-keychains -d user)
security list-keychains -d user -s "$KEYCHAIN" ${EXISTING[@]+"${EXISTING[@]}"}

IDENTITY="$(security find-identity -v -p codesigning "$KEYCHAIN" \
  | awk '/"Developer ID Application: / { print $2; exit }')"
[ -n "$IDENTITY" ] || { echo "no Developer ID Application identity in the .p12" >&2; exit 1; }
echo "$IDENTITY"
