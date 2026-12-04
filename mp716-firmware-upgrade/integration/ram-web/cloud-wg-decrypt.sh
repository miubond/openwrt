#!/bin/sh
# Decrypt WGENC1 WireGuard payloads (nonce || tag || ciphertext) with AES-256-GCM.
set -e
DIR=/tmp/mp716-cloud
NONCE="$DIR/wg.nonce"
TAG="$DIR/wg.tag"
CT="$DIR/wg.ct"
SECRET="$DIR/wg.secret"
OUT="$DIR/wg.out"
hex() { hexdump -ve '1/1 "%02x"' "$1"; }
[ -s "$NONCE" ] && [ -s "$TAG" ] && [ -s "$CT" ] && [ -s "$SECRET" ] || exit 2
KEY=$(openssl dgst -sha256 -binary < "$SECRET" | hex)
IV=$(hex "$NONCE")
TG=$(hex "$TAG")
openssl enc -aes-256-gcm -d -K "$KEY" -iv "$IV" -in "$CT" -out "$OUT" -tag "$TG" 2>/dev/null
[ -s "$OUT" ] || exit 3
cat "$OUT"