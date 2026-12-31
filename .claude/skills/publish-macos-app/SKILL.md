---
name: publish-macos-app
description: Publish a macOS app outside the App Store so that it opens without a Gatekeeper warning - a Developer ID certificate, the hardened runtime, Apple's notarization, a signed and stapled disk image, signing in GitHub Actions after an approval, and a Homebrew cask. Use when a macOS download or a `brew install --cask` says the app is damaged, unsigned or "cannot be opened", or when a release pipeline must start signing.
argument-hint: "[path to the .app]"
---

# Publish a signed, notarized macOS app

A Mac opens a downloaded app without a warning only when three things hold: the app is signed with
a **Developer ID Application** certificate and the hardened runtime, Apple has **notarized** that
exact build, and the ticket is **stapled** to it (or the Mac is online to ask for it). A Homebrew
cask installs the same disk image the release page offers, so signing the release fixes the cask
too; Homebrew signs nothing itself.

`scripts/sign-macos.sh` in this skill's folder does the signing, both notarizations, the disk
image and Gatekeeper's check in one run. `scripts/set-signing-secrets.sh` puts the credentials
into a GitHub environment. Both publish nothing.

## Who does what

Only the owner can do these, by hand. Do not try to drive them in a browser: Apple's developer
pages do not settle for browser automation. Give the steps and wait.

- create the Developer ID certificate (the team's **Account Holder** only);
- create and download the notary API key (Apple offers the file once);
- export the certificate as a `.p12` and run `set-signing-secrets.sh`;
- push the tag and approve the release.

You never read, print or copy the contents of a `.p8` or `.p12`. You refer to them by path.

## Before you start

1. The publisher is enrolled in the Apple Developer Program and the membership is active.
2. The Mac has Xcode's command-line tools (`xcrun notarytool --version` answers) and `gh`.
3. Look at what the app is today: `codesign -dv --entitlements - <Some.app>`. Note `flags=`
   (`adhoc`, `runtime`), `TeamIdentifier` and any entitlements. An app that already runs with
   `flags=…(adhoc,runtime)` and no entitlements needs none after signing either.
4. List the code in the bundle. One binary in `Contents/MacOS` is signed by one `codesign` call.
   Frameworks, helpers and plug-ins must be signed first, inside out; `--deep` is for verifying,
   not for signing.

## Step 1 - The Developer ID certificate (owner)

1. Keychain Access, menu bar: **Keychain Access > Certificate Assistant > Request a Certificate
   From a Certificate Authority…**. The item must read exactly that: when a key or certificate
   is selected it reads "… With <that key>" and reuses the wrong key. Enter the email, any
   common name, leave the CA email empty, choose **Saved to disk**.
2. developer.apple.com > Account > Certificates > **+** > **Developer ID Application** (not
   Installer, not Apple Distribution) > upload the request > download the `.cer` > double-click it.
3. Check: `security find-identity -v -p codesigning` lists
   `Developer ID Application: <name> (<team id>)`. A certificate without its key is not listed;
   that happens when the `.cer` is installed on another Mac than the one that made the request.
4. Read when it expires and say so:
   `security find-certificate -c "Developer ID Application" -p | openssl x509 -noout -enddate`.
5. Delete the request file. Keep it and every key out of any repository folder.

Xcode can do steps 1 and 2 in one click (Settings > Accounts > Manage Certificates > **+**),
when the Apple ID signed in there is the Account Holder.

## Step 2 - The notary key (owner)

1. appstoreconnect.apple.com > Users and Access > Integrations > App Store Connect API >
   **Team Keys** > **+**, access **Developer**. Download `AuthKey_<key id>.p8`.
2. The **Issuer ID** is the UUID printed above the list of keys. It is not in the file. An
   Individual Key has none; this skill assumes a team key.
3. Move the key out of the downloads or repository folder at once:

   ```sh
   mkdir -p ~/.private_keys && chmod 700 ~/.private_keys
   mv <where it is>/AuthKey_<key id>.p8 ~/.private_keys/ && chmod 600 ~/.private_keys/AuthKey_<key id>.p8
   ```

4. Store it for `notarytool` once (the owner runs this; it validates the key with Apple):

   ```sh
   xcrun notarytool store-credentials <profile> \
     --key ~/.private_keys/AuthKey_<key id>.p8 --key-id <key id> --issuer <issuer id>
   ```

## Step 3 - A local trial

Run the whole thing on the owner's Mac before any pipeline depends on it. Use the app of the
last release as test material; the result stays local.

```sh
SIGN_IDENTITY="Developer ID Application: <name> (<team id>)" NOTARY_PROFILE=<profile> \
  scripts/sign-macos.sh "<path>/Some.app" <out folder>/Some-trial.dmg
```

- macOS asks once whether `codesign` may use the key: the owner chooses **Always Allow**.
- **A team's first submission can sit "In Progress" for hours.** That is not a refusal and
  resubmitting does not help. The script stops after 30 minutes and names the submission; wait
  with `xcrun notarytool info <id> --keychain-profile <profile>` and run the trial again once
  it says `Accepted`. Later submissions take a minute or two. Do this before the first tagged
  release, or that release waits on Apple.
- `xcrun notarytool history --keychain-profile <profile>` lists every submission; there is no
  web page for it. `xcrun notarytool log <id> …` says why one was refused.
- The trial passes only when `spctl` answers `source=Notarized Developer ID` for the app and
  for the disk image. Do not hand the trial's file out as the released version: its bytes
  differ from the published one.

## Step 4 - Signing in GitHub Actions

Keep the certificate away from code you did not write:

- The **build** job compiles third-party code. It holds no secret, signs ad hoc (or not at
  all) and uploads the app. Upload it as a tar: the artifact's zip keeps no permissions.
- A **signing** job runs in an environment with a required reviewer, on a macOS runner
  (`codesign`, `notarytool` and `stapler` exist nowhere else), and runs no third-party code. It
  unpacks the app, runs `sign-macos.sh` and publishes only what Gatekeeper accepted.

In that job:

```sh
keychain=$RUNNER_TEMP/signing.keychain-db
password=$(openssl rand -hex 24)
security create-keychain -p "$password" "$keychain"
security set-keychain-settings -lut 21600 "$keychain"
security unlock-keychain -p "$password" "$keychain"
base64 --decode <<<"$APPLE_CERTIFICATE" > "$RUNNER_TEMP/certificate.p12"
security import "$RUNNER_TEMP/certificate.p12" -k "$keychain" -f pkcs12 -P "$APPLE_CERTIFICATE_PASSWORD" -T /usr/bin/codesign
rm "$RUNNER_TEMP/certificate.p12"
security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$keychain"
security list-keychains -d user -s "$keychain"
```

- Take the identity's name from `security find-identity -v -p codesigning "$keychain"` and
  require exactly one `Developer ID Application` line: `-v` lists an identity only when its
  chain ends at Apple's root.
- Write the `.p8` secret to a file of mode 600 and pass `NOTARY_KEY`, `NOTARY_KEY_ID`,
  `NOTARY_ISSUER` and `SIGN_KEYCHAIN` to the script.
- Delete the keychain and the key file in a step with `if: always()`.
- Give each secret only to the step that uses it. Refuse the release, before anything is
  published, when a secret is missing.
- **Never sign twice for one release.** A signature holds its time, so a second run makes a
  different file with a different checksum. A re-run that finds the release published must not
  sign again: verify the published files instead (checksums, `gh attestation verify`) and go on.

The owner sets the secrets, in a terminal window:

```sh
scripts/set-signing-secrets.sh <owner/repo> <environment> <certificate.p12> ~/.private_keys/AuthKey_<key id>.p8 <issuer id>
```

The `.p12` comes from Keychain Access > **My Certificates** > right-click the Developer ID
entry > Export, **with a password**: Keychain Access accepts an empty one, GitHub then stores
an empty secret, and the job sees no password. The script refuses an empty password, and
checks that the `.p12` opens and holds that one certificate with its key before it touches
GitHub.

## Step 5 - The release and the Homebrew cask

- **Never replace the file of a published release.** The cask pins its SHA-256 and so does any
  attestation. The signed build ships as the next version.
- The cask's `url` and `sha256` point at the signed disk image; a release job writes both.
  Remove caveats that tell users to click "Open Anyway" or to strip the quarantine attribute.
- Homebrew quarantines what it installs; Gatekeeper accepts it because of the notarization.
- Since Homebrew 6 a non-official tap needs trust. `brew install --cask <user>/<tap>/<cask>`
  by its full name trusts that one cask; `brew info` by short name refuses until then.
- `brew style <Casks/name.rb>` checks the cask file without loading the tap.

## When it fails

| What you see | Cause |
|---|---|
| `no identity found` | The certificate's private key is not in this keychain, or the name is not exact |
| `status: In Progress` for a long time | Apple's queue, usual for a new team; wait, do not resubmit |
| `status: Invalid` | Read `notarytool log <id>`: an unsigned nested binary, no hardened runtime, or no secure timestamp |
| `resource fork, Finder information, or similar detritus not allowed` | Extended attributes in the bundle: `xattr -cr` before signing |
| `"${array[@]}": unbound variable` | macOS's bash 3.2 with `set -u` and an empty array: expand as `${a[@]+"${a[@]}"}` |
| No submission id after `notarytool submit --wait` ran out of time | Submit first, read the id, then `notarytool wait` and `notarytool info` |
| A check passes or fails at random in CI | `tool \| grep -q` under `pipefail`: the tool dies of SIGPIPE; capture the output first |
| A secret is set by name, but the job sees it empty | It was set from an empty value (a `.p12` exported without a password): set it again from a non-empty one; a re-run of the failed job reads the new value |
| `source=Unnotarized Developer ID` | Signed but not notarized, or the ticket is not stapled and the Mac is offline |

## Report at the end

Say what was verified and how (`spctl`'s answer for the app and for the disk image), what was
not (the pipeline's signing job until its first real run), when the certificate expires, and
where the owner keeps the `.p12` and the `.p8`.
