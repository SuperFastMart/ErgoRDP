# Settings shared by the build and release scripts. Sourced, not run.

app_name="ErgoRDP"
# Never change this once people have the app: saved passwords and settings are tied to it.
# (ERGORDP_BUNDLE_ID and ERGORDP_UPDATE_FEED exist only so the updater can be tested against a
# throwaway copy and a local feed.)
bundle_id="${ERGORDP_BUNDLE_ID:-io.github.superfastmart.ergordp}"
github_repo="SuperFastMart/ErgoRDP"
macos_minimum="14.0"

# Where the app looks for new versions: a file attached to the newest GitHub release.
update_feed="${ERGORDP_UPDATE_FEED:-https://github.com/$github_repo/releases/latest/download/appcast.xml}"
# Public half of the key every update must be signed with. The private half stays with whoever
# publishes releases (see RELEASING.md); a fork needs its own pair.
update_public_key="uKCZRVEp96AwHc55s+zKdj3IFRx7ARwiHdn0DKnOXBg="

# The local signing identity made by scripts/setup-signing.sh, and the update-signing key.
signing_dir="${ERGORDP_SIGNING_DIR:-$HOME/Library/Application Support/ErgoRDP/Signing}"
signing_keychain="$signing_dir/ergordp-signing.keychain-db"
signing_identity="ErgoRDP Local Signing"
update_private_key="$signing_dir/sparkle-ed25519-private-key"

# Where build-app.sh puts the app. Set ERGORDP_BUILD_DIR to build somewhere else, for example
# while a copy from ./build is open: rebuilding in place would pull it out from under itself.
build_dir="${ERGORDP_BUILD_DIR:-build}"

# For the Mac App Store build (scripts/app-store.sh; see RELEASING.md). The provisioning profile
# is downloaded from the Apple developer account and names the team and the app; the two
# certificates are found in the keychain by these names.
app_store_profile="${ERGORDP_APP_STORE_PROFILE:-$signing_dir/ErgoRDP-AppStore.provisionprofile}"
app_store_app_identity="${ERGORDP_APP_STORE_IDENTITY:-Apple Distribution}"
app_store_installer_identity="${ERGORDP_APP_STORE_INSTALLER_IDENTITY:-3rd Party Mac Developer Installer}"
