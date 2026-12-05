#!/usr/bin/env bash
# install.sh — one-time FLOP VPS setup. Idempotent.
# Does NOT copy secrets and does NOT enable any schedule (cron/systemd).
set -euo pipefail

DIR="${FLOP_HOME:-$HOME/flop-agent}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
EXPECTED="5EZHiwMhEJc976bainudcyx34fRwA9zJHTBmQKpEoCFFrJ38"

command -v node >/dev/null || { echo "node not found (need >= 18)"; exit 1; }
NODE_MAJOR="$(node -p 'process.versions.node.split(".")[0]')"
[ "$NODE_MAJOR" -ge 18 ] || { echo "node >= 18 required, found $(node -v)"; exit 1; }
command -v jq >/dev/null || { echo "jq not found (apt install jq)"; exit 1; }
command -v curl >/dev/null || { echo "curl not found"; exit 1; }

mkdir -p "$DIR/logs"
chmod 700 "$DIR"
cd "$DIR"
[ -f package.json ] || npm init -y >/dev/null
npm install --no-audit --no-fund @flop-labs/cli@0.11.0 @polkadot/api @polkadot/util-crypto

cp -f "$SCRIPT_DIR/flop-daily.sh" "$SCRIPT_DIR/recovery-timeout.mjs" "$DIR/"
chmod 700 "$DIR/flop-daily.sh"

echo
echo "== secret files check (contents are never printed)"
for f in wallet.json wallet.password; do
  if [ -f "$DIR/$f" ]; then
    chmod 600 "$DIR/$f"
    echo "OK  $f present ($(stat -c%s "$DIR/$f") bytes, mode $(stat -c%a "$DIR/$f"))"
  else
    echo "MISSING  $DIR/$f  <- place the encrypted keystore / password file here, chmod 600"
  fi
done
[ -f "$DIR/wallet.json" ] && [ -f "$DIR/wallet.password" ] || { echo "Stop: secret files missing."; exit 1; }

echo
echo "== verify keystore address (must equal $EXPECTED)"
GOT="$("$DIR/node_modules/.bin/flop" keys inspect "$DIR/wallet.json" --json 2>/dev/null | jq -r '.address // empty')"
echo "keystore address: ${GOT:-unreadable}"
[ "$GOT" = "$EXPECTED" ] || { echo "ADDRESS MISMATCH - STOP"; exit 1; }

echo
echo "== read-only checks"
export FLOP_PW="$(cat "$DIR/wallet.password")"
export FLOP_INDEXER_URL="https://flop.tensormesh.app"
F="$DIR/node_modules/.bin/flop --network testnet --keystore $DIR/wallet.json --password-env FLOP_PW"
$F --json balance "$EXPECTED" || true
$F channel list --agent "$EXPECTED" --include-closed --json || true
curl -fsS --max-time 20 "https://testnet.flopscan.io/api/accounts/$EXPECTED/vouchers" || true
unset FLOP_PW

echo
echo "Setup done. NOTHING is scheduled yet."
echo "Manual first run:  $DIR/flop-daily.sh   (runs ONE paid session <= 0.5 FLOP)"
echo "Suggested cron (add manually only after a supervised first run):"
echo "# 17 9 * * * $DIR/flop-daily.sh >/dev/null 2>&1"
