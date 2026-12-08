#!/bin/bash
# Create a stable, self-signed code-signing identity for local Pulsar builds.
#
# Why: an ad-hoc signature changes with every build, so macOS treats each
# install as a new app and asks again for Keychain items it already allowed
# (for example WebKit's "Pulsar WebCrypto Master Key"). Signing every build
# with one local certificate keeps the designated requirement the same, so
# "Always Allow" sticks across rebuilds.
#
# The identity lives in its own keychain file, not the login keychain, with a
# random password kept at ~/.pulsar/signing-keychain-pass (0600). Nothing is
# added to the keychain search list and no system trust setting changes, so
# creating it shows no prompt. No Apple account is involved. Run once; it
# refuses to overwrite an existing identity.
set -euo pipefail

NAME="Pulsar Local Signing"
DIR="$HOME/.pulsar"
KEYCHAIN="$HOME/Library/Keychains/pulsar-local-signing.keychain-db"
PASSFILE="$DIR/signing-keychain-pass"

if [ -f "$KEYCHAIN" ]; then
  echo "Identity already exists: $KEYCHAIN"
  exit 0
fi

mkdir -p "$DIR"; chmod 700 "$DIR"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/pulsar-sign.XXXXXX")
trap 'rm -f "$WORK/key.pem" "$WORK/cert.pem" "$WORK/id.p12" "$WORK/cert.cnf"; rmdir "$WORK"' EXIT

cat > "$WORK/cert.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF

openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
  -keyout "$WORK/key.pem" -out "$WORK/cert.pem" -config "$WORK/cert.cnf" 2>/dev/null
P12PASS=$(openssl rand -hex 16)
openssl pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/cert.pem" \
  -out "$WORK/id.p12" -passout "pass:$P12PASS" -name "$NAME" 2>/dev/null

KCPASS=$(openssl rand -hex 24)
( umask 077; printf '%s' "$KCPASS" > "$PASSFILE" )
security create-keychain -p "$KCPASS" "$KEYCHAIN"
security set-keychain-settings "$KEYCHAIN"   # no auto-lock timeout
security unlock-keychain -p "$KCPASS" "$KEYCHAIN"
security import "$WORK/id.p12" -k "$KEYCHAIN" -P "$P12PASS" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple: -s -k "$KCPASS" "$KEYCHAIN" >/dev/null

echo "Created \"$NAME\" in $KEYCHAIN"
