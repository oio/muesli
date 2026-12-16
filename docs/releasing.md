# Releasing muesli

The code lives on GitHub, `oio/muesli`. A release is made by GitHub Actions when a version tag
**signed with the release key** is pushed; the mirror at `https://muesli.oio.party` then serves it,
and installed copies of muesli update themselves.

```
git tag -s v1.0.2 -m "muesli 1.0.2"
git push origin v1.0.2
```

Only oio's release operator does this, on the machine that holds the release key, on the commit to
release. `-s` signs the tag with the release key; a tag made without it releases nothing. The
one-time setup is under "The release key". Where the key and the mirror live, and the commands to
look after them, are in the operator's notes, which are not part of this repository.

About 20 to 40 minutes later (most of it is the build and Apple's notarization):

0. The workflow's step **Release tag** and, later, the mirror have each asked GitHub about the tag
   and found it signed with the release key (see "Who can release").
1. The workflow `.github/workflows/release.yml` has built muesli on an Apple Silicon runner, signed it
   with the Developer ID certificate, had Apple notarize the app and the DMG, and stapled both.
2. The GitHub Release `v1.0.1` exists with two files: `muesli-1.0.1.dmg` and `appcast.xml`, the
   feed signed with the update key and checked by the workflow before it was published.
3. The mirror checks both (the DMG and the app in it are signed by our team, the feed is
   exactly the one `scripts/appcast.sh` writes; `gateway/README.md`, "Downloads") and copies them to
   `https://muesli.oio.party/download/muesli-1.0.1.dmg` and `https://muesli.oio.party/appcast.xml`.
4. Each installed muesli reads that `appcast.xml` (every 6 hours, and from the menu item
   **Check for Updates…**), sees the newer build and offers to install it.

The tag must look like `vX.Y.Z`; anything else fails in the first step. The tagged commit must be on a
branch whose history holds every earlier release (normally `main`): see "Version and build number".

**A version is released once.** The mirror refuses a DMG whose name it has served before with other
bytes (`rejected`, `version reused` in `release-mirror.log`), because the CDN in front of the mirror
keeps a DMG for a day under its name and Sparkle checks the bytes against the feed. Deleting a release and pushing the same
tag again therefore does not work: release the next version instead.

## Who can release

Several accounts can push to `oio/muesli`. A ruleset on the repository restricts who may create
`v*` tags, but the rule that counts is enforced where a release is used. A tag is a release only if
GitHub says all of this about it:

- it is an **annotated** tag (a plain `git tag v1.0.2` makes a lightweight one: refused), carrying its
  own name, on a commit;
- its signature is **verified**: valid, and made with a signing key of the GitHub account that owns
  the tagger's email;
- the key is the **release key** (its fingerprint is pinned), and the account is **clawdia67**.

It is checked twice, by the same code (`gateway/muesli_gateway/mirror.py`, `check_tag`):

1. In the workflow, step **Release tag**, before anything is built or any secret is read. Its
   settings are in `.github/workflows/release.yml`.
2. By the mirror, before it downloads a release. Its settings (`MUESLI_MIRROR_TAG_SIGNERS`,
   `MUESLI_MIRROR_TAG_KEYS`) are part of its deployment, outside this repository. This is the check
   that counts: whoever can push here can also change the workflow, but not what the mirror serves.

A tag from before this rule can be accepted by the hash of its tag object
(`MUESLI_MIRROR_TAG_GRANDFATHERED`); tagging that version again would not pass.

What this does not cover: someone who can read the release key on the machine that holds it can
sign a tag, and the workflow's secrets (certificate, Sparkle key) are open to whoever can run a
changed workflow on a branch of this repository. The rule keeps a tag pushed with a GitHub token
alone from becoming an update.

## The release key

An SSH key used only to sign release tags. Done once, on the machine that makes releases
(`<key>` below is the path of the private key, in a folder only the release user can read):

1. Make the key (no passphrase, so that an unattended release can sign):

   ```
   ssh-keygen -t ed25519 -N "" -C "muesli release tags" -f <key>
   chmod 600 <key>
   ```

2. Add the public half to the GitHub account **clawdia67**: github.com > Settings > SSH and GPG keys >
   New SSH key, **Key type: Signing Key** (not Authentication Key), paste the one line of
   `<key>.pub`.
3. Tell git to sign tags with it, in the muesli repository only (no `--global`):

   ```
   git config gpg.format ssh
   git config user.signingkey <key>.pub
   git config tag.gpgSign true
   ```

   `git config user.email` must be an address that is verified on the clawdia67 account. With
   another address GitHub reports the tag as not verified.
4. Pin the key. `ssh-keygen -lf <key>.pub` prints its fingerprint (`SHA256:` and 43 characters; it is
   public). Put it in two places:
   - `MUESLI_MIRROR_TAG_KEYS` in the mirror's deployment;
   - `MUESLI_MIRROR_TAG_KEYS` in `.github/workflows/release.yml`, step "Release tag", committed
     before the commit that is tagged.

   Until both are set, every new tag is refused.

To check a tag after pushing it, without waiting for the build (the answer names the commit, the
signer and the key, or says why the tag is refused):

```
MUESLI_MIRROR_TAG_SIGNERS=clawdia67 MUESLI_MIRROR_TAG_KEYS=SHA256:… \
  python3 -I -B gateway/bin/muesli-release-mirror --check-tag v1.0.2
```

**Replacing the key** (lost, or possibly read by someone): make a new one, add it to clawdia67, remove
the old one there, and replace the fingerprint in both places. Releases already mirrored stay.
`MUESLI_MIRROR_TAG_KEYS` can hold two fingerprints while both keys are in use.

## Dry run

GitHub > Actions > **release** > **Run workflow** (or `gh workflow run release.yml`). It does everything
a release does, with the real certificate and a real notarization, and publishes nothing. The result
(`muesli-0.0.0-dryrun.<n>.dmg` and its `appcast.xml`) is kept for 3 days as an artifact of the run. Use it
after changing a secret, the workflow or `scripts/release.sh`.

## What the workflow does

All the work is in `scripts/release.sh`, the same script that makes a release on a developer's Mac
(`docs/signing.md`). The workflow prepares what the script expects:

- Xcode 26.3 (pinned with `DEVELOPER_DIR`; the pinned mlx-swift needs it, see `CLAUDE.md`) and the Metal
  toolchain.
- A temporary keychain with the certificate from `MUESLI_DEVID_P12_BASE64`. The signing identity and
  the team id are read from the certificate, so there are no secrets for them.
- A notarytool profile `muesli-notary` in that keychain, from the three `MUESLI_NOTARY_*` secrets.
- `MUESLI_VERSION` from the tag.

After the build the step **Verify the signed feed** looks at the two files as they will be published:
the built app sets `SURequireSignedFeed` and `SUVerifyUpdateBeforeExtraction` and carries the
`SUPublicEDKey` of the repository; `dist/appcast.xml` is signed and its signature verifies with that
key; its one enclosure names the DMG, gives its length and carries a signature of it that verifies
too (`scripts/verify-update-signature.swift --feed`); and, for a release, the mirror's own check
accepts the feed (`gateway/bin/muesli-release-mirror --check`). If any of these fails nothing is
published.

The keychain is deleted at the end of the run, also when a step fails. The decoded `.p12` and `.p8`
exist on disk only for the one command that reads them. When a run fails, its `xcodebuild.log` and
`notary.log` are kept as the artifact `logs` for 7 days; Apple's reasons for a rejected notarization
are also printed in the run's output.

A release is one run on a macOS runner.

## Secrets

Repository secrets on `oio/muesli` (Settings > Secrets and variables > Actions). Set one with
`gh secret set <NAME> --repo oio/muesli < file` so that the value never appears on a command line.

| Secret | What it is | Format |
|---|---|---|
| `MUESLI_DEVID_P12_BASE64` | the Developer ID Application certificate with its private key | a `.p12` file, base64 encoded on one line (`base64 -i devid.p12`) |
| `MUESLI_DEVID_P12_PASSWORD` | the password given when the `.p12` was exported | plain text |
| `MUESLI_NOTARY_KEY_P8_BASE64` | App Store Connect API key for notarization | the `AuthKey_<KEY ID>.p8` file, base64 encoded on one line |
| `MUESLI_NOTARY_KEY_ID` | that key's id | 10 characters, shown next to the key in App Store Connect |
| `MUESLI_NOTARY_ISSUER_ID` | the issuer id of the App Store Connect account | a UUID, shown above the key list |
| `SPARKLE_ED_PRIVATE_KEY` | the private half of the update-signing key | base64 of the 32-byte ed25519 seed (44 characters), exactly what `generate_keys -x` or `scripts/sparkle-keygen.swift` writes |

Making them:

- **`.p12`**: Keychain Access > My Certificates > the `Developer ID Application: …` entry (it must show
  its private key underneath) > Export > `.p12`, with a password. Export only that one identity.
- **`.p8`**: App Store Connect > Users and Access > Integrations > App Store Connect API > Team Keys > +,
  role **Developer**. The file can be downloaded once. (An individual developer account has team
  keys too; if the tab asks to request access first, the account holder does that once.)
- **Sparkle key**: see the next section.

### Rotating

- **Certificate or `.p12` password**: export again, set both secrets, do a dry run. A new certificate of
  the same team changes nothing for installed copies. A certificate of another team (the move to oio's
  organization account) still updates through Sparkle, because Sparkle trusts the update key, but macOS
  asks each person for the Microphone, System Audio and Screen Recording permissions again.
- **Notary key**: revoke the old key in App Store Connect, create a new one, set the three secrets, do
  a dry run. Installed copies are not affected.
- **Sparkle key**: avoid it. Installed copies accept only updates signed with the key whose public half
  they carry, so a new key means every person downloads and installs the next version by hand. If the
  private key leaked there is no other way: make a new pair, put the new public key in
  `Config/muesli-Info.plist`, set the secret, release, and tell the team to install the DMG.

## The Sparkle key pair

Updates are signed with an ed25519 key (EdDSA). The private half is the secret `SPARKLE_ED_PRIVATE_KEY`;
the public half is in the app. This is separate from Apple's code signing and done once.

1. Make the pair. On a Mac without someone at the screen (`<private key file>` is a path in a
   folder only you can read):

   ```
   swift scripts/sparkle-keygen.swift <private key file>
   ```

   It writes the private key to that file (mode 600, it refuses to overwrite) and prints the public
   key. Sparkle's own tool does the same but keeps the private key in the login keychain, which needs
   someone to click Allow: `build-release/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys`
   (prints the public key; `generate_keys -x <file>` exports the private key, `-p` prints the public key
   again). The folder exists after any `scripts/release.sh` run.
2. Put the public key in **`Config/muesli-Info.plist`**: replace `__SPARKLE_PUBLIC_KEY__`, the value of
   the key `SUPublicEDKey`, with the 44 characters. That is the only place. Commit it.
3. Set the secret: `gh secret set SPARKLE_ED_PRIVATE_KEY --repo oio/muesli < <private key file>`.
4. Keep the private key file. Without it no update can be signed for the copies already installed.

While the placeholder is in the plist, `scripts/release.sh` refuses to make a release, and a build made
some other way does not start its updater (the menu item **Check for Updates…** is greyed out).
`scripts/appcast.sh` checks at every release that the DMG's signature verifies with the public key in
the built app, so a secret and a plist that are not a pair stop the release instead of shipping an
update nobody can install.

## The update feed

`scripts/appcast.sh` (called by `release.sh` when `SPARKLE_ED_PRIVATE_KEY` is set) signs the finished,
stapled DMG with Sparkle's `sign_update`, writes `dist/appcast.xml` and signs that file too. The feed
has one item, the newest release, which Sparkle offers to every older build:

- `sparkle:version` is the build number, `sparkle:shortVersionString` the version from the tag.
- the enclosure URL is `https://muesli.oio.party/download/muesli-<version>.dmg` (`MUESLI_DOWNLOAD_BASE`
  changes the part before the file name), with the file's length and `sparkle:edSignature`.
- `sparkle:minimumSystemVersion` is the app's `LSMinimumSystemVersion`.
- `sparkle:bundleIdentifier` (in the channel) is the app's bundle id, `studio.oio.muesli`.

### The feed is signed

From 1.0.2 on the app sets `SURequireSignedFeed` (and `SUVerifyUpdateBeforeExtraction`, which Sparkle
requires with it) in `Config/muesli-Info.plist`. Such a copy takes a feed only if it carries a
signature made with the update key, so nothing between the release and the Mac (the mirror,
the CDN) can change what is offered, and it checks the DMG's signature before opening
the DMG. Sparkle has signed feeds since 2.9 and `SUVerifyUpdateBeforeExtraction` since 2.7; muesli
ships 2.11.0.

- `sign_update appcast.xml` appends the signature to the file as an XML comment after `</rss>`:

  ```
  <!-- sparkle-signatures:
  edSignature: <base64, 88 characters>
  length: <bytes of everything before this block>
  -->
  ```

  The signature covers exactly the bytes before the block. `appcast.sh` passes
  `--disable-signing-warning`, so `sign_update` does not rewrite the XML it signs.
- **Never edit a signed feed**, and nothing on the way may reformat it: one changed byte and every
  copy from 1.0.2 on refuses it ("The update feed is improperly signed"). The mirror serves it byte
  for byte. To change a feed, release a new version.
- A copy without the setting (1.0.1) reads the block as a comment and updates as before, so the
  first signed feed (1.0.2's) is one that 1.0.1 accepts.
- A copy with the setting cannot read an unsigned feed. From 1.0.2 on every release must have a
  signed feed; the workflow and the mirror both refuse one that is not.
- If a copy sees feeds that fail the check for 20 days in a row (Sparkle's
  `SUSignedFeedFailureExpirationInterval`, left at its default), Sparkle falls back to a restricted
  mode: it ignores everything in the feed that is only shown (links, release notes, informational
  updates) and still installs an app update whose DMG is signed with the update key. That is the way
  out if feed signing ever breaks; the DMG's own signature is required in every case.
- The mirror also wants the feed in exactly the shape `appcast.sh` writes. Change the script and
  `gateway/muesli_gateway/mirror.py` (`check_appcast`) together; `gateway/tests/test_appcast_script.py`
  runs the script and holds the two to each other.

In the app (`muesli/AppUpdater.swift`), `SUFeedURL` is `https://muesli.oio.party/appcast.xml`, checks are
automatic (`SUEnableAutomaticChecks`, every 6 hours), and updates download and install silently
once muesli is idle (never during a meeting or a refinement), then the app says it was updated. A scheduled check does not run while a meeting is being recorded. Debug builds never update.

## Version and build number

- The version (`CFBundleShortVersionString`) is the tag without the `v`.
- The build number (`CFBundleVersion`) is **1000 plus the number of commits** reachable from the
  tagged commit (`scripts/build-number.sh`). Sparkle decides "newer" by the build number alone. So a
  release must have more commits behind it than the one before, which is always true on `main`. Do
  not release from a branch that is shorter than the last release, and do not rewrite `main`'s
  history.
- Why the 1000: this repository began again as a single commit at 1.0.2, and the releases before it
  were numbered by the commit count of a longer history (1.0.1 is build 174). The base keeps every
  build of this repository above those; the first commit is build 1001. Never lower it. The script
  refuses a number that is not above 174, the workflow's step **Version** checks the same before
  anything is built, and `gateway/tests/test_build_number.py` holds the script to it.
- The workflow checks out the full history (`fetch-depth: 0`) for this; `release.sh` refuses to release
  from a shallow clone.

## A release by hand

If GitHub Actions is unavailable, the same release can be made on a Mac that has the certificate and a
notary profile (`docs/signing.md`):

```
export MUESLI_SIGN_IDENTITY=… MUESLI_TEAM_ID=… MUESLI_NOTARY_PROFILE=muesli-notary
export MUESLI_VERSION=1.0.1
SPARKLE_ED_PRIVATE_KEY=$(cat <private key file>) scripts/release.sh
gh release create v1.0.1 dist/muesli-1.0.1.dmg dist/appcast.xml --verify-tag --title "muesli 1.0.1"
```

The tag must exist on GitHub first and be signed like any release tag (`git tag -s`, then push it):
the mirror asks about it all the same.

## Pulling a release

When a release must stop being handed out before its fix is ready:

1. Delete the GitHub Release (keep the tag: the version is used up either way). On its next run
   (within 10 minutes; the operator can also start one by hand) the
   mirror goes back to the release before it and stops serving the pulled DMG, if that earlier
   release passes today's checks. 1.0.1 does not (its feed is not signed), so 1.0.2 cannot be pulled
   this way: the mirror keeps serving it (`rejected`, `appcast: not signed`) until a higher version
   is released.
2. **Purge the CDN's cache for `/download/*`** (the operator's notes say where): by prefix
   `muesli.oio.party/download/`, or by URL
   (`https://muesli.oio.party/download/muesli-<version>.dmg` and
   `https://muesli.oio.party/download/latest`). Without this the edge can keep handing out the
   pulled DMG for up to a day (`Cache-Control: public, max-age=86400, immutable`). Check with
   `curl -sI https://muesli.oio.party/download/muesli-<version>.dmg`: `404` once it is gone.
3. Release the fix as a higher version. Nobody who already installed the pulled version is
   downgraded; they get the fix as a normal update.

The mirror remembers the pulled version's DMG (`mirrored.json` in its release folder): the same version number cannot be released again
with other bytes.

## If something goes wrong

- **The run fails at "Release tag"**, or the mirror logs `rejected` with `why: tag: …`: the tag is not
  one that may release. `not annotated`: made without `-s` or `-m`. `not verified (unsigned)`: made
  without `-s`. `not verified (unknown_key)`: the key is not a *Signing Key* of clawdia67 on GitHub.
  `not verified (bad_email)`, `(unverified_email)` or `(no_user)`: the tagger's email is not a verified
  address of that account. `unknown key SHA256:…`: signed with a key other than the pinned one.
  `signer <login>`: signed by another account. `MUESLI_MIRROR_TAG_KEYS is not set`: the fingerprint
  was not filled in ("The release key", step 4). `named otherwise`: an existing signed tag pushed
  under a second name. Nothing was built or served. As long as the version was never served, fix the
  cause, delete the tag (`git tag -d v1.0.2 && git push origin :refs/tags/v1.0.2`) and tag again;
  if the release exists and only the mirror refused it, the mirror asks again on its next run.
- **The run fails at "Signing keychain"**: the `.p12` secret is empty, not base64, or its password is
  wrong; or it holds no Developer ID Application identity with a private key.
- **"Notary profile" fails**: key id, issuer id and `.p8` do not belong together, or the key was revoked.
- **Notarization is rejected**: the reasons are in the run's output. `docs/signing.md` lists the usual ones.
- **"does not verify with the app's SUPublicEDKey"**: the secret and the plist are not a pair.
- **A release went out broken**: fix it and release a higher version. Deleting the GitHub Release does
  not downgrade anyone. Copies that have not updated yet stop being offered the bad one as soon as the
  mirror serves the next `appcast.xml`. To stop it being handed out in the meantime, see
  "Pulling a release".
- **The mirror does not pick a release up**: its log (`release-mirror.log`, on the mirror's host)
  has one line per run; `result: "rejected"` comes with `why` (`gateway/README.md`,
  "Downloads", lists them). `version reused`: that version was served before with other bytes, release
  the next one. `codesign` or `app codesign`: the DMG or the app in it is not signed by the team in
  the mirror's `MUESLI_MIRROR_TEAM_ID`; when signing moves to another team, change the team id in
  the mirror's deployment in the same step. `appcast: …`: the feed is not
  what `scripts/appcast.sh` writes, or is not signed. A rejected release is tried again after 6 hours
  or as soon as its files change.
- **"The update feed is improperly signed"** on a copy: the feed it got is not the one that was
  signed. Compare `curl -s https://muesli.oio.party/appcast.xml | shasum -a 256` with the
  `appcast.xml` of the GitHub Release, and check it with
  `swift scripts/verify-update-signature.swift --feed appcast.xml "$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' Config/muesli-Info.plist)"`.
- **A copy does not update**: `log stream --predicate 'subsystem == "studio.oio.muesli" && category == "Update"'`
  for muesli's side, and `log stream --predicate 'process == "muesli" && subsystem == "org.sparkle-project.Sparkle"'`
  for Sparkle's.
