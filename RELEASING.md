# Releasing ErgoRDP

For whoever publishes releases. Users and contributors do not need any of this.

## One-off setup on the release Mac

```sh
brew install cmake gh
./scripts/setup-signing.sh
```

`setup-signing.sh` creates two things in
`~/Library/Application Support/ErgoRDP/Signing/`:

| File | What it is for |
| --- | --- |
| `ergordp-signing.keychain-db` and `keychain-password` | The certificate every build is signed with. macOS lets a new version read the passwords an older version saved only if both carry this signature. |
| `sparkle-ed25519-private-key` | Signs each update. The app refuses any update that was not signed with it. |

**Back this folder up somewhere safe and private.** If it is lost, no new
version can update the copies people already have: they would have to
download the app again by hand and re-enter their saved passwords. If it
leaks, someone else could sign an update the app would accept. Never commit it.

The public half of the update key is `update_public_key` in
`scripts/config.sh`. A fork must replace it with its own
(`swift scripts/update-public-key.swift` prints it) and change `bundle_id` and
`github_repo` there too.

## Making a release

1. Write what changed in `release-notes/1.2.0.md` (it becomes the text of the GitHub release), then commit and push everything.
2. Try it without publishing:

   ```sh
   ./scripts/release.sh 1.2.0
   ```

   This runs the tests, builds the app with FreeRDP built in, and leaves the
   disk image, the update archive and the update feed in `./dist`. Open the
   disk image and check the app.
3. Publish:

   ```sh
   ./scripts/release.sh 1.2.0 --publish
   ```

   This tags `v1.2.0` and creates the GitHub release with the three files
   attached. Copies of the app that are already installed find it through
   `releases/latest/download/appcast.xml` within a day, or straight away with
   **ErgoRDP ▸ Check for Updates…**.

Version numbers must go up: the app only installs a version higher than its own.

4. If the release fixes a security problem, raise `oldest_allowed` in
   `install.sh` to its version and push, so the Terminal installer refuses
   anything older.

Do not edit `appcast.xml` by hand. The app requires the feed to be signed, and
`release.sh` signs it as it writes it; any change afterwards makes every
installed copy refuse it.

`build-app.sh` stops if the finished app contains a path from the machine it
was built on. If that fires after a change to how things are built, find what
recorded the path rather than removing the check: releases must not carry the
publisher's account name.

The app is universal: one half for Apple Silicon, one for Intel. On an Apple
Silicon Mac the Intel half can be tried through Rosetta:

```sh
arch -x86_64 build/ErgoRDP.app/Contents/MacOS/ErgoRDP
```

That is not the same as an Intel Mac, so say in the release notes when a
change has only been tested this way.

## What a release is not (yet)

Releases are signed with a self-made certificate, not an Apple Developer ID,
and are not notarised by Apple. macOS therefore blocks the first launch of a
downloaded copy until the user allows it in System Settings (the README walks
through it). Updates installed by the app itself are not blocked.

Removing that first-launch step needs a paid Apple Developer Program
membership: sign with the Developer ID certificate and notarise the disk image
in `release.sh`. Switching certificates changes the app's signature, so
existing users would be asked for each saved password once more.

## The Mac App Store build

The same source builds a second version of the app for the Mac App Store. It
differs from the download in three ways, all of them things the store insists
on:

- It is sandboxed (`Resources/ErgoRDP-AppStore.entitlements`): it can make
  outgoing connections and open or save the files the user picks, and nothing
  else outside its own container.
- It has no updater. Sparkle, **Check for Updates…** and the Updates settings
  are compiled out (`APP_STORE` in the source, set by `Package.swift`), and
  `build-app.sh` stops if any trace of them is left in the app.
- It carries Apple's privacy manifest (`Resources/PrivacyInfo.xcprivacy`).

To try it on this Mac, with no Apple account needed:

```sh
./scripts/build-app.sh 1.2.0 --app-store
open build/app-store/ErgoRDP.app
```

Because it is sandboxed it keeps its files and settings in
`~/Library/Containers/<bundle id>/`, apart from the download's, and starts
with an empty list. Set `ERGORDP_BUNDLE_ID` to a throwaway name while testing
to keep it away from the real app's saved passwords.

To package it for Apple, a paid Apple Developer Program membership is needed,
and from it:

| What | Where it goes |
| --- | --- |
| An **Apple Distribution** certificate | The login keychain |
| A **Mac Installer Distribution** certificate (it appears as "3rd Party Mac Developer Installer") | The login keychain |
| A **Mac App Store** provisioning profile for the app's bundle identifier | `~/Library/Application Support/ErgoRDP/Signing/ErgoRDP-AppStore.provisionprofile` |

```sh
./scripts/app-store.sh 1.2.0
```

This runs the tests, builds the store version, signs it for Apple and leaves
`build/app-store/ErgoRDP-1.2.0.pkg`. Nothing is uploaded: send the package to
App Store Connect with Transporter or Xcode. The version must be higher than
any already uploaded.

`app-store.sh` has not yet been run against a real Apple account, so expect
to adjust it on the first upload. The app's Info.plist does not say whether
it uses encryption that needs export paperwork
(`ITSAppUsesNonExemptEncryption`); App Store Connect asks at each upload
instead, until that has been settled.

## Updating FreeRDP or OpenSSL

Change the version and checksum at the top of `scripts/build-deps.sh` and build
again (the script rebuilds when they change; raise `recipe` there if you change
how they are built instead). Connect to a real Windows machine before releasing:
the automated tests do not cover the protocol engine.
