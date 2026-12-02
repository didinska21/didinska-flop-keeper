#!/usr/bin/env bash
# flop-daily.sh — FLOP Network Testnet daily headless runner (VPS)
#
# Flow: recover stale open channels -> check balance + vouchers ->
#       run ONE short paid session -> verify settle + vouchers -> status JSON.
#
# Guardrails:
#   - Wallet: existing Agent wallet only (address pinned below).
#   - Escrow cap 0.5 FLOP/session, 1 session/day, keep >= ~1 FLOP floor.
#   - Any channel still Open at daily start is >20h old (sessions last 300s),
#     i.e. long past its max_duration -> non-delivery -> timeout() refund.
#   - Never prints secrets. Keystore password is read into an env var only.
set -uo pipefail

DIR="${FLOP_HOME:-$HOME/flop-agent}"
ADDR="5EZHiwMhEJc976bainudcyx34fRwA9zJHTBmQKpEoCFFrJ38"
MINER="5Hmtfq6pvbGLQnjmrcTuQX87anHmXKsS464Y7vAUBBJmhj9y"
ENDPOINT="https://edge-01.f.tensormesh.app"   # https:// REQUIRED (bare host = Invalid URL)
MODEL="qwen/qwen3-8b"
MAX_FLOP="${FLOP_MAX_FLOP:-0.5}"   # override via env for supervised tests (official miner minEscrow is 3.5)
VIA="${FLOP_VIA:-force}"           # override via env (CLI default is auto = offer path)
MAX_TOKENS="200"
MAX_DURATION="300"
MIN_FREE_FLOP="1.2"                            # skip session below this free balance
FLOP_BIN="$DIR/node_modules/.bin/flop"
LOG_DIR="$DIR/logs"
STATUS="$DIR/status.json"
DAY="$(date +%F)"
mkdir -p "$LOG_DIR"

exec 9>"$DIR/.daily.lock"
flock -n 9 || { echo "$(date -Is) another daily run holds the lock; exit" >>"$LOG_DIR/daily.log"; exit 0; }

export FLOP_PW="$(cat "$DIR/wallet.password")"
export FLOP_INDEXER_URL="https://flop.tensormesh.app"
F="$FLOP_BIN --network testnet --keystore $DIR/wallet.json --password-env FLOP_PW"

# Rotating real micro-questions (one per day-of-year).
PROMPTS=(
  "In one short sentence, what is a payment channel? /no_think"
  "Give one tip for staying focused while working, in one sentence. /no_think"
  "In one sentence, why does the ocean have tides? /no_think"
  "Name one benefit of regular exercise, in one sentence. /no_think"
  "In one sentence, what does a hash function do? /no_think"
  "Give one sentence of advice for a first-time gardener. /no_think"
  "In one sentence, why is the sky blue? /no_think"
)
IDX=$(( 10#$(date +%j) % ${#PROMPTS[@]} ))
PROMPT="${PROMPTS[$IDX]}"

note() { echo "$(date -Is) $*" >>"$LOG_DIR/daily.log"; }
free_flop() {
  timeout 120 $F --json balance "$ADDR" 2>/dev/null \
    | jq -r '(.free // "0") | tonumber / 1e18' 2>/dev/null || echo "unknown"
}
vouchers_json() {
  curl -fsS --max-time 20 "https://testnet.flopscan.io/api/accounts/$ADDR/vouchers" 2>/dev/null \
    || echo '{"streams":[],"recent":[]}'
}

BAL_BEFORE="$(free_flop)"
VOU_BEFORE="$(vouchers_json)"

# 1) Recover the previous run's channel if it is still Open (non-delivery
#    refund). We only ever open one channel per day and record its id, so a
#    single storage query suffices (a full channels scan is far too slow).
RECOVERED="[]"
LAST_CH_FILE="$DIR/last_channel.txt"
if [ -f "$DIR/recovery-timeout.mjs" ] && [ -s "$LAST_CH_FILE" ]; then
  CH="$(tr -d '[:space:]' <"$LAST_CH_FILE")"
  STATE="$(cd "$DIR" && timeout 120 node recovery-timeout.mjs --show "$CH" 2>/dev/null | jq -r '.state // "unknown"' 2>/dev/null)"
  if [ "$STATE" = "open" ]; then
    note "recovering stale open channel $CH via timeout()"
    OUT="$(cd "$DIR" && timeout 300 node recovery-timeout.mjs --timeout "$CH" 2>/dev/null | tail -1)"
    RECOVERED="$(jq -cn --arg ch "$CH" --arg out "${OUT:-no-output}" '[{channel:$ch, result:$out}]')"
    note "recovery result: ${OUT:-no-output}"
    BAL_BEFORE="$(free_flop)"   # refresh after refund
    rm -f "$LAST_CH_FILE"
  elif [ "$STATE" = "gone" ] || [ -n "$STATE" ] && [ "$STATE" != "open" ] && [ "$STATE" != "unknown" ]; then
    rm -f "$LAST_CH_FILE"       # settled/closed already; stop tracking it
  fi
fi

# 2) One short paid session (skipped when balance is at/below the floor).
SESSION_FILE="$LOG_DIR/session-$DAY.json"
SESSION_OK="skipped"
SETTLE=""
if [ "$BAL_BEFORE" != "unknown" ] && awk "BEGIN{exit !($BAL_BEFORE < $MIN_FREE_FLOP)}"; then
  note "session skipped: free balance $BAL_BEFORE FLOP below floor guard $MIN_FREE_FLOP"
else
  note "session start: prompt[$IDX] escrow<=$MAX_FLOP duration<=$MAX_DURATION"
  timeout 900 $F session run \
    --miner "$MINER" --endpoint "$ENDPOINT" --model "$MODEL" \
    --prompt "$PROMPT" --max-flop "$MAX_FLOP" --max-tokens "$MAX_TOKENS" \
    --max-duration "$MAX_DURATION" --via "$VIA" --json \
    >"$SESSION_FILE" 2>"$LOG_DIR/session-$DAY.err.log"
  if jq -e '(.ok == true) or (.cooperative == true)' "$SESSION_FILE" >/dev/null 2>&1; then
    SESSION_OK="true"
  elif grep -q '"ok"[[:space:]]*:[[:space:]]*true' "$SESSION_FILE"; then
    SESSION_OK="true"
  else
    SESSION_OK="false"
  fi
  SETTLE="$(jq -r '[.. | objects | (.settle_tx // .settleTx // .txHash // empty)] | first // ""' "$SESSION_FILE" 2>/dev/null)"
  CH_ID="$(jq -r '[.. | objects | (.channel // .channelId // empty) | select(type=="string" and test("^0x[0-9a-fA-F]{64}$"))] | first // ""' "$SESSION_FILE" 2>/dev/null)"
  [ -n "$CH_ID" ] && printf '%s\n' "$CH_ID" >"$LAST_CH_FILE"
  note "session done: ok=$SESSION_OK settle=${SETTLE:-none} channel=${CH_ID:-none} (raw: $SESSION_FILE)"
fi

# 3) Verify + write status.
BAL_AFTER="$(free_flop)"
VOU_AFTER="$(vouchers_json)"
jq -n \
  --arg ts "$(date -Is)" --arg day "$DAY" --arg addr "$ADDR" \
  --arg bal_before "${BAL_BEFORE}" --arg bal_after "${BAL_AFTER}" \
  --argjson vou_before "$(jq -c '.' <<<"$VOU_BEFORE" 2>/dev/null || echo '{}')" \
  --argjson vou_after "$(jq -c '.' <<<"$VOU_AFTER" 2>/dev/null || echo '{}')" \
  --argjson recovered "$RECOVERED" \
  --arg session_ok "$SESSION_OK" --arg settle "$SETTLE" --arg prompt "$PROMPT" \
  '{schema:"flop-vps-daily/v1", ts:$ts, day:$day, address:$addr,
    balance_flop_before:$bal_before, balance_flop_after:$bal_after,
    vouchers_before:$vou_before, vouchers_after:$vou_after,
    recovered_channels:$recovered, session_ok:$session_ok,
    settle_tx:(if $settle=="" then null else $settle end), prompt:$prompt}' \
  >"$STATUS.tmp" && mv "$STATUS.tmp" "$STATUS"

note "daily done: balance $BAL_BEFORE -> $BAL_AFTER FLOP, session_ok=$SESSION_OK"
unset FLOP_PW
