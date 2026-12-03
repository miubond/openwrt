#!/bin/sh
# Legacy wrapper: decrypt via mp716-cloud-agent (mbedTLS). Blob: nonce[12]||tag[16]||ciphertext.
set -e
DIR=/tmp/mp716-cloud
SECRET="$DIR/wg.secret"
BIN="$DIR/wg.bin"
OUT="$DIR/wg.out"
[ -s "$SECRET" ] && [ -s "$BIN" ] || exit 2
/usr/sbin/mp716-cloud-agent --wgenc-decrypt "$SECRET" "$BIN" > "$OUT" || exit 3
[ -s "$OUT" ] || exit 3
cat "$OUT"