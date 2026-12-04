#!/bin/bash
# Sets the five secrets a signing job needs in a GitHub environment. The
# owner runs it in a terminal window: it asks for the .p12's password.
#
#   set-signing-secrets.sh <owner/repo> <environment> <certificate.p12> <AuthKey_<key id>.p8> <issuer id>
#
# It sets APPLE_CERTIFICATE (the .p12, base64), APPLE_CERTIFICATE_PASSWORD,
# APPLE_API_KEY_P8, APPLE_API_KEY_ID (read from the .p8's file name) and
# APPLE_API_ISSUER_ID. Every value goes to `gh` on its standard input, never
# on a command line, and nothing is printed but the secrets' names.
set -euo pipefail

stop() { printf '\nStopped, nothing was set: %s\n' "$1" >&2; exit 1; }

[ $# -eq 5 ] || stop "usage: $0 <owner/repo> <environment> <certificate.p12> <AuthKey_<key id>.p8> <issuer id>"
REPO=$1 ENVIRONMENT=$2 P12=$3 KEY=$4 ISSUER=$5
[ -f "$P12" ] || stop "$P12 is not a file"
[ -f "$KEY" ] || stop "$KEY is not a file"
KEY_ID=$(basename "$KEY" .p8)
KEY_ID=${KEY_ID#AuthKey_}
[[ $KEY_ID =~ ^[A-Z0-9]{10}$ ]] || stop "the key's file is not named AuthKey_<key id>.p8, as Apple names it"
[[ $ISSUER =~ ^[0-9a-fA-F-]{36}$ ]] || stop "the issuer id is not a UUID"
[ -t 0 ] || stop "this asks for a password, so it needs a terminal window"

printf 'Password of the .p12 (not shown): '
read -r -s P12_PASSWORD
echo
# gh stores an empty value as an empty secret without a word, and the job
# then sees no password at all
[ -n "$P12_PASSWORD" ] || stop "the .p12 needs a password: export it again and type one in Keychain Access's export dialog"
export P12_PASSWORD
# macOS's own openssl. The private key is only counted, never written anywhere.
p12() { /usr/bin/openssl pkcs12 -in "$P12" -passin env:P12_PASSWORD "$@" 2> /dev/null; }
certificates=$(p12 -nokeys -clcerts) || stop "the .p12 does not open with that password"
[ "$(grep -c 'BEGIN CERTIFICATE' <<<"$certificates")" = 1 ] || stop "the .p12 must hold one certificate: export only the Developer ID entry"
subject=$(/usr/bin/openssl x509 -noout -subject <<<"$certificates")
grep -q 'CN=Developer ID Application: ' <<<"$subject" || stop "the .p12 holds no Developer ID Application certificate"
[ "$(p12 -nocerts -nodes | grep -c 'BEGIN.*PRIVATE KEY')" = 1 ] || stop "the .p12 holds no private key: export from My Certificates, not from Certificates"
echo "The .p12 holds ${subject#*CN=} and its private key."

printf 'Set the five APPLE_ secrets in %s, environment %s? [y/N] ' "$REPO" "$ENVIRONMENT"
read -r go
[ "$go" = y ] || stop "you did not answer y"

secret() { gh secret set "$1" --env "$ENVIRONMENT" --repo "$REPO"; }
base64 -i "$P12" | secret APPLE_CERTIFICATE
printf '%s' "$P12_PASSWORD" | secret APPLE_CERTIFICATE_PASSWORD
secret APPLE_API_KEY_P8 < "$KEY"
printf '%s' "$KEY_ID" | secret APPLE_API_KEY_ID
printf '%s' "$ISSUER" | secret APPLE_API_ISSUER_ID

echo
echo "The environment $ENVIRONMENT now has these secrets:"
gh api "repos/$REPO/environments/$ENVIRONMENT/secrets" --jq '.secrets[].name'
echo
echo "Keep the .p12 and its password in your password manager, then delete $P12."
