#!/bin/zsh
# Creates the local signing identity that build-app.sh signs ErgoRDP with. Run once per Mac.
#
# Why: the macOS Keychain decides whether an app may read a saved password by looking at who
# signed it. An ad-hoc signature is different for every build, so every rebuild would be asked
# again. Signing each build with the same certificate makes "Always Allow" stick.
#
# The certificate is self-signed and lives in its own keychain file, not the login keychain.
# It is not an Apple Developer ID, so Gatekeeper still asks people to approve a downloaded copy.
set -euo pipefail

dir="${ERGORDP_SIGNING_DIR:-$HOME/Library/Application Support/ErgoRDP/Signing}"
keychain="$dir/ergordp-signing.keychain-db"
passfile="$dir/keychain-password"
name="ErgoRDP Local Signing"

umask 077
mkdir -p "$dir"

# The key that signs updates (only whoever publishes releases needs it; see RELEASING.md).
# It is an Ed25519 private key, which is 32 random bytes.
update_key="$dir/sparkle-ed25519-private-key"
if [[ ! -f "$update_key" ]]; then
    /usr/bin/openssl rand -base64 32 > "$update_key"
    echo "Created update-signing key in $dir"
fi

if [[ -f "$keychain" && -f "$passfile" ]]; then
    echo "Signing identity already exists in $dir"
    exit 0
fi
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

cat > "$work/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $name
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CNF

# The system openssl (LibreSSL) writes a .p12 that `security import` reads.
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$work/key.pem" -out "$work/cert.pem" -config "$work/cert.cnf" 2>/dev/null
transfer="$(/usr/bin/openssl rand -hex 16)"
/usr/bin/openssl pkcs12 -export -inkey "$work/key.pem" -in "$work/cert.pem" \
    -name "$name" -out "$work/identity.p12" -passout "pass:$transfer"

password="$(/usr/bin/openssl rand -hex 24)"
print -r -- "$password" > "$passfile"

security create-keychain -p "$password" "$keychain"
security set-keychain-settings "$keychain"          # no auto-lock timeout
security unlock-keychain -p "$password" "$keychain"
security import "$work/identity.p12" -k "$keychain" -P "$transfer" -T /usr/bin/codesign >/dev/null
# Lets codesign use the key without a prompt.
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null

echo "Created signing identity “$name” in $dir"
