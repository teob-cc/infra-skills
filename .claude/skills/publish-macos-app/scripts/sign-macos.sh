#!/usr/bin/env bash
# Signs a macOS app with a Developer ID certificate and the hardened runtime,
# has Apple notarize it, and makes a signed, notarized disk image from it.
#
#   sign-macos.sh <Some.app> <out.dmg>
#
#   SIGN_IDENTITY   the identity "Developer ID Application: <name> (<team>)"
#   SIGN_KEYCHAIN   the keychain that holds it (optional: the search list)
#   ENTITLEMENTS    an entitlements file (optional: none)
#   VOLUME_NAME     the disk image's volume name (optional: the app's name)
# and what notarytool signs in with, either
#   NOTARY_PROFILE  a profile `xcrun notarytool store-credentials` stored
# or an App Store Connect API key:
#   NOTARY_KEY      the path of its .p8 file
#   NOTARY_KEY_ID   its key ID
#   NOTARY_ISSUER   the issuer ID
#
# It works on a copy: the app it is given is not changed. It writes
# <out.dmg> and, beside it, SHA256SUMS. It publishes nothing.
#
# The app is notarized and stapled first, then put in the disk image, which is
# signed, notarized and stapled too: both then open on a Mac that is offline.
#
# It signs a bundle whose only code is in Contents/MacOS, with one codesign
# call. A bundle with frameworks, helpers or plug-ins must have those signed
# first, inside out; this script refuses it rather than leave them unsigned.
set -euo pipefail

if [ $# -ne 2 ]; then
  echo "usage: $0 <Some.app> <out.dmg>" >&2
  exit 2
fi
app=$1 dmg=$2
fail() {
  echo "error: $1" >&2
  exit 1
}

[ -n "${SIGN_IDENTITY:-}" ] || fail "SIGN_IDENTITY is not set"
[[ $SIGN_IDENTITY == "Developer ID Application: "* ]] || fail "SIGN_IDENTITY is not a Developer ID Application identity"
if [ -n "${NOTARY_PROFILE:-}" ]; then
  notary=(--keychain-profile "$NOTARY_PROFILE")
elif [ -n "${NOTARY_KEY:-}" ] && [ -n "${NOTARY_KEY_ID:-}" ] && [ -n "${NOTARY_ISSUER:-}" ]; then
  [ -f "$NOTARY_KEY" ] || fail "NOTARY_KEY names no file"
  notary=(--key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER")
else
  fail "set NOTARY_PROFILE, or NOTARY_KEY, NOTARY_KEY_ID and NOTARY_ISSUER"
fi
# Expanded as ${options[@]+…}: macOS's bash 3.2 calls an empty array unset
options=()
if [ -n "${SIGN_KEYCHAIN:-}" ]; then
  options+=(--keychain "$SIGN_KEYCHAIN")
fi
app_options=()
if [ -n "${ENTITLEMENTS:-}" ]; then
  [ -f "$ENTITLEMENTS" ] || fail "ENTITLEMENTS names no file"
  app_options+=(--entitlements "$ENTITLEMENTS")
fi

[ -d "$app" ] && [[ $app == *.app ]] || fail "$app is not an app"
name=$(basename "$app")
for nested in Frameworks PlugIns Helpers XPCServices Library; do
  [ ! -e "$app/Contents/$nested" ] || fail "Contents/$nested holds code this script does not sign: sign it first, inside out"
done

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/stage"
staged="$work/stage/$name"
ditto "$app" "$staged"
# A signature allows no extended attributes in a bundle
xattr -cr "$staged"

# Submits a file and waits up to 30 minutes for Apple's answer. The
# submission's id is read first, so a wait that runs out still names it:
# `notarytool submit --wait` prints nothing on its standard output then, and
# it exits 0 for a refusal. A refusal's log says which file and why.
notarize() {
  local file=$1 id status
  id=$(xcrun notarytool submit "$file" "${notary[@]}" --output-format json | plutil -extract id raw -o - -)
  [ -n "$id" ] || fail "Apple's notary service did not take $(basename "$file")"
  echo "notarytool: $(basename "$file") is submission $id; waiting for Apple"
  xcrun notarytool wait "$id" "${notary[@]}" --timeout 30m > /dev/null 2>&1 || true
  status=$(xcrun notarytool info "$id" "${notary[@]}" --output-format json | plutil -extract status raw -o - -) || status=
  echo "notarytool: $(basename "$file"): ${status:-no answer}"
  case $status in
    Accepted) ;;
    "In Progress")
      fail "Apple has not answered within 30 minutes: submission $id of $(basename "$file") is still in progress. A team's first submissions can take hours. \`xcrun notarytool info $id\` says when it is done; then run this again." ;;
    *)
      xcrun notarytool log "$id" "${notary[@]}" >&2 || true
      fail "Apple did not notarize $(basename "$file"): ${status:-no answer}" ;;
  esac
}

# Gatekeeper's own answer, as a Mac that downloaded the file gives it
gatekeeper() {
  local answer
  answer=$(spctl --assess -vv "$@" 2>&1) || true
  echo "$answer"
  grep -qx 'source=Notarized Developer ID' <<<"$answer" || fail "Gatekeeper does not accept ${*: -1} as notarized"
}

codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" \
  ${options[@]+"${options[@]}"} ${app_options[@]+"${app_options[@]}"} "$staged"
codesign --verify --deep --strict "$staged"
# The whole answer first: `codesign -dvv … | grep -q` stops reading at the
# match, codesign dies of SIGPIPE, and pipefail fails the step now and then
signature=$(codesign -dvv "$staged" 2>&1)
grep -q '^Authority=Developer ID Application: ' <<<"$signature" || fail "the app is not signed with a Developer ID Application certificate"
grep -q '^CodeDirectory .*flags=0x[0-9a-f]*(.*runtime' <<<"$signature" || fail "the app is not signed with the hardened runtime"
grep -q '^Timestamp=' <<<"$signature" || fail "the app's signature has no secure timestamp"
grep '^Authority=Developer ID Application: \|^TeamIdentifier=' <<<"$signature"

ditto -c -k --keepParent "$staged" "$work/app.zip"
notarize "$work/app.zip"
xcrun stapler staple "$staged"
xcrun stapler validate "$staged"
gatekeeper --type execute "$staged"

mkdir -p "$(dirname "$dmg")"
ln -s /Applications "$work/stage/Applications"
hdiutil create -quiet -volname "${VOLUME_NAME:-${name%.app}}" -srcfolder "$work/stage" -fs HFS+ -format UDZO -ov "$dmg"
codesign --force --timestamp --sign "$SIGN_IDENTITY" ${options[@]+"${options[@]}"} "$dmg"
notarize "$dmg"
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"
gatekeeper --type open --context context:primary-signature "$dmg"

(cd "$(dirname "$dmg")" && shasum -a 256 -- "$(basename "$dmg")" > SHA256SUMS && cat SHA256SUMS)
