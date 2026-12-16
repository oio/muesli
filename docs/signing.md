# Signing and notarizing muesli

muesli is signed with a **Developer ID Application** certificate and notarized by Apple, so people can
open it with a double click.

oio's releases are signed with one Apple developer team today (team id `5H3PSA638Y`) and will move to
oio's organization team later. Which Apple ID holds the certificate is in the operator's notes, not here.
If you build your own copy, use your own team. Switching teams means each person installs the new
build once and grants the macOS permissions again.

Releases are normally made by GitHub Actions when a tag is pushed: see [`releasing.md`](./releasing.md),
which also covers the Sparkle update key. This page is about the certificate and the notary
credentials, and about making a signed build on a Mac by hand. For a test build without a certificate,
use `scripts/release.sh --adhoc` (see `install.md`).

## One time, per developer account

Do this on the Mac that will sign by hand, logged in as the user who builds. GitHub Actions gets
the same certificate as an exported `.p12` and the same kind of API key as secrets (`releasing.md`).

1. **Certificate.** In Xcode > Settings > Accounts, add the developer account, select its team, Manage
   Certificates > + > **Developer ID Application**. (Only the Account Holder can create it; if the button
   is greyed out, ask them to do it, or create it at developer.apple.com > Certificates and import the
   `.cer` after making a CSR in Keychain Access.) It lands in the login keychain.
2. **Check it.** `security find-identity -v -p codesigning` shows
   `Developer ID Application: <oio legal name> (<TEAMID>)`. That whole quoted name is
   `MUESLI_SIGN_IDENTITY`; the 10 characters in brackets are `MUESLI_TEAM_ID`.
3. **Notary credentials.** Either:
   - an App Store Connect API key (App Store Connect > Users and Access > Integrations > Keys, role
     Developer): download the `.p8` once, then
     `xcrun notarytool store-credentials muesli-notary --key AuthKey_XXXX.p8 --key-id <KEY ID> --issuer <ISSUER ID>`
   - or an app-specific password for that Apple ID (account.apple.com > Sign-In and Security):
     `xcrun notarytool store-credentials muesli-notary --apple-id <apple id> --team-id <TEAMID>`
     (it asks for the password; type it, don't put it on the command line).

   The profile is stored in the keychain under the name `muesli-notary`. Keep the `.p8` or password in
   a file only you can read (chmod 600), never in the repo.

## Every release

```
export MUESLI_SIGN_IDENTITY="Developer ID Application: <oio legal name> (<TEAMID>)"
export MUESLI_TEAM_ID=<TEAMID>
export MUESLI_NOTARY_PROFILE=muesli-notary
scripts/release.sh
```

It builds Release (arm64) with the hardened runtime and `scripts/release.entitlements`, re-signs
Sparkle's helpers (below), notarizes and staples the app, builds `dist/muesli-<version>.dmg`, signs,
notarizes and staples the DMG, and prints the checks (`codesign --verify`, the Sparkle helpers, `spctl`,
`stapler validate`, architecture, minimum macOS).

The version comes from `MUESLI_VERSION`, else a `VERSION` file in the repo root, else `git describe`.
Tag a release (`git tag v1.0.0`) before running it. The build number is 1000 plus the commit count
(`scripts/build-number.sh`; `releasing.md`, "Version and build number"), so the script refuses to
release from a shallow clone.

Two more things it refuses or skips:

- It stops if `SUPublicEDKey` in `Config/muesli-Info.plist` is still `__SPARKLE_PUBLIC_KEY__`: an app
  released like that could never update itself.
- With `SPARKLE_ED_PRIVATE_KEY` in the environment it also signs the DMG for Sparkle and writes
  `dist/appcast.xml`. Without it the DMG is fine to hand out but is not offered as an update.

Optional `MUESLI_NOTARY_KEYCHAIN=<keychain file>` names the keychain that holds the notary profile when
it is not the login keychain. The GitHub workflow uses it with its temporary keychain.

## Sparkle's helpers

`Sparkle.framework` (the updater) carries four programs of its own: `Autoupdate`, `Updater.app`, and
the XPC services `Installer.xpc` and `Downloader.xpc`. xcodebuild signs the framework but leaves those
with the Sparkle project's signature, and Apple's notary rejects a bundle that holds code signed by
someone else without a secure timestamp. `release.sh` signs each of them with our identity, the
hardened runtime and a timestamp, then the framework, then the app, and afterwards checks that every
helper verifies, has the hardened runtime and carries our team id. If a Sparkle update moves or renames
a helper, the script stops with "Sparkle helper missing" instead of shipping it unsigned.

## If notarization is rejected

`release.sh` prints Apple's log when a submission is not accepted
(`xcrun notarytool log <submission id> --keychain-profile muesli-notary` shows it again). Usual causes: a
binary without a secure timestamp, or without the hardened runtime.

## Entitlements

`scripts/release.entitlements` (applied by re-signing the built app) is `muesli/muesli.entitlements` plus
`com.apple.security.device.audio-input`: with the hardened runtime on, the microphone is blocked
without it. System audio capture and screen recording need no entitlement, only the user's permission.
