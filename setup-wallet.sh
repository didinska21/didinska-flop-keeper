#!/usr/bin/env bash
# setup-wallet.sh — create the encrypted CLI keystore ON THIS VPS from the
# owner's own backup wallet file. Run AFTER install.sh (needs the CLI).
#
# Input : $FLOP_HOME/wallet-source.json  (the backup wallet.json the owner
#         transferred to this VPS himself; contains the mnemonic)
# Output: $FLOP_HOME/wallet.json         (encrypted keystore, mode 600)
#         $FLOP_HOME/wallet.password     (generated here, mode 600)
# The secret moves file -> env var -> CLI only. It is never typed, echoed,
# or logged. The plaintext source file is shredded at the end.
set -euo pipefail

DIR="${FLOP_HOME:-$HOME/flop-agent}"
EXPECTED="5EZHiwMhEJc976bainudcyx34fRwA9zJHTBmQKpEoCFFrJ38"
SRC="$DIR/wallet-source.json"
FLOP_BIN="$DIR/node_modules/.bin/flop"

[ -f "$SRC" ] || { echo "MISSING $SRC — transfer the backup wallet.json there first."; exit 1; }
[ -x "$FLOP_BIN" ] || { echo "CLI not installed — run install.sh first."; exit 1; }

SRC_ADDR="$(jq -r '.address // empty' "$SRC")"
echo "source address: ${SRC_ADDR:-unreadable}"
[ "$SRC_ADDR" = "$EXPECTED" ] || { echo "ADDRESS MISMATCH - STOP"; exit 1; }

if [ ! -f "$DIR/wallet.password" ]; then
  openssl rand -base64 32 | tr -d '\n' > "$DIR/wallet.password"
  chmod 600 "$DIR/wallet.password"
  echo "wallet.password generated"
fi

export FLOP_PW="$(cat "$DIR/wallet.password")"
FLOP_SECRET="$(jq -r '.mnemonic // empty' "$SRC")"
[ -n "$FLOP_SECRET" ] || { echo "no mnemonic field in source - STOP"; exit 1; }
export FLOP_SECRET
"$FLOP_BIN" keys import --secret-env FLOP_SECRET --out "$DIR/wallet.json" \
  --password-env FLOP_PW --name agent --type sr25519 --json >/dev/null
unset FLOP_SECRET FLOP_PW
chmod 600 "$DIR/wallet.json"

GOT="$("$FLOP_BIN" keys inspect "$DIR/wallet.json" --json 2>/dev/null | jq -r '.address // empty')"
echo "keystore address: ${GOT:-unreadable}"
[ "$GOT" = "$EXPECTED" ] || { echo "KEYSTORE ADDRESS MISMATCH - STOP (source kept)"; exit 1; }

shred -u "$SRC" 2>/dev/null || rm -f "$SRC"
echo "OK: encrypted keystore ready, plaintext source shredded."
echo "Next: bash install.sh   (full verification)"
