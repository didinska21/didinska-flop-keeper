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
WINDOW_MODE="${FLOP_WINDOW_MODE:-0}"   # 1 = fee-window hunter (Bos-approved 2026-12-02): the miner's
                                       # minimum escrow floats with chain fees (10 FLOP at 3x fees);
                                       # fire only when the chain looks quiet, <=1 shot/day,
                                       # stop on first settle or after 10 failed attempts.
QUIET_MAX_AVG="${FLOP_QUIET_MAX_AVG:-6}"  # fire only when avg tx/block over last 20 blocks <= this
                                          # (busy reference: 12.2 avg while fees were 3x normal)
WINDOW_STATE="$DIR/window-state.json"
MAX_ATTEMPTS="10"
SOURCE="${FLOP_SOURCE:-tensormesh}"   # flopmesh = community offer indexer (Bos-approved 2026-12-02):
                                      # in window mode the script picks a live signed offer itself
DRY_RUN="${FLOP_DRY_RUN:-0}"          # 1 = decide + log everything, never fire (smoke tests)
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
if [ "$SOURCE" = "flopmesh" ]; then
  export FLOP_INDEXER_URL="https://flopmesh.com"
else
  export FLOP_INDEXER_URL="https://flop.tensormesh.app"
fi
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

# 1b) Fee-window gate (window mode only): decide whether today gets a shot.
FIRE="yes"
ATTEMPTS_W="0"
if [ "$WINDOW_MODE" = "1" ]; then
  [ -f "$WINDOW_STATE" ] || echo '{"attempts":0,"last_fire_day":"","settled":false}' >"$WINDOW_STATE"
  SETTLED_W="$(jq -r '.settled // false' "$WINDOW_STATE" 2>/dev/null || echo false)"
  ATTEMPTS_W="$(jq -r '.attempts // 0' "$WINDOW_STATE" 2>/dev/null || echo 0)"
  LAST_FIRE_W="$(jq -r '.last_fire_day // ""' "$WINDOW_STATE" 2>/dev/null || echo '')"
  if [ "$SETTLED_W" = "true" ]; then
    FIRE="no"; note "window: already settled — standing down"
  elif [ "${ATTEMPTS_W:-0}" -ge "$MAX_ATTEMPTS" ]; then
    FIRE="no"; note "window: attempt cap $MAX_ATTEMPTS reached — standing down"
  elif [ "$LAST_FIRE_W" = "$DAY" ]; then
    FIRE="no"; note "window: already fired today ($DAY) — one shot per day"
  elif [ "$SOURCE" = "flopmesh" ]; then
    # No proxy gate (Bos-approved 2026-12-02): the attempt itself is the probe —
    # the miner replies with the exact current gas-covering minimum. Pick the
    # largest live signed offer within our escrow cap to get closest to it.
    SEL="$(curl -fsS --max-time 25 'https://flopmesh.com/api/session-offers' 2>/dev/null \
      | jq -r --argjson cap "$MAX_FLOP" \
        '[.data[] | select(.routable == true and ((.capacity_free_slots // 0) >= 1)
                    and (((.offer.minEscrow | tonumber) / 1e18) <= $cap))]
         | sort_by((.offer.minEscrow | tonumber)) | last
         | if . == null then "" else "\(.offer.miner)|\(.endpoint)|\(.model_slug)" end' 2>/dev/null)"
    if [ -n "$SEL" ]; then
      MINER="${SEL%%|*}"; SEL_REST="${SEL#*|}"; ENDPOINT="${SEL_REST%%|*}"; MODEL="${SEL_REST##*|}"
      note "window: flopmesh offer selected miner=$MINER endpoint=$ENDPOINT model=$MODEL"
    else
      FIRE="no"; note "window: flopmesh offered nothing within cap $MAX_FLOP — not firing"
    fi
  fi
fi
FLOOR="$MIN_FREE_FLOP"
if [ "$WINDOW_MODE" = "1" ]; then
  FLOOR="$(awk -v m="$MAX_FLOP" 'BEGIN{printf "%.2f", m + 0.45}')"
fi

# 2) One short paid session (skipped when the gate holds fire or the balance
#    is at/below the floor guard).
SESSION_FILE="$LOG_DIR/session-$DAY.json"
SESSION_OK="skipped"
SETTLE=""
if [ "$FIRE" = "no" ]; then
  note "session skipped by window gate"
elif [ "$DRY_RUN" = "1" ]; then
  note "dry run: would fire now (miner=$MINER endpoint=$ENDPOINT model=$MODEL escrow<=$MAX_FLOP via=$VIA source=$SOURCE) — no session started"
elif [ "$BAL_BEFORE" != "unknown" ] && awk "BEGIN{exit !($BAL_BEFORE < $FLOOR)}"; then
  note "session skipped: free balance $BAL_BEFORE FLOP below floor guard $FLOOR"
else
  note "session start: prompt[$IDX] escrow<=$MAX_FLOP duration<=$MAX_DURATION"
  # Offer-opened channels live by the OFFER's duration (1200s), and an unserved
  # channel only refunds at expiry — allow 1800s so the CLI's own recovery can
  # finish inside the run (the stale-channel recovery above is the backstop).
  timeout 1800 $F session run \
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
  if [ "$WINDOW_MODE" = "1" ]; then
    NEW_ATTEMPTS=$(( ${ATTEMPTS_W:-0} + 1 ))
    SETTLED_NEW="false"; [ "$SESSION_OK" = "true" ] && SETTLED_NEW="true"
    jq -n --argjson a "$NEW_ATTEMPTS" --arg d "$DAY" --argjson s "$SETTLED_NEW" \
      '{attempts:$a, last_fire_day:$d, settled:$s}' \
      >"$WINDOW_STATE.tmp" && mv "$WINDOW_STATE.tmp" "$WINDOW_STATE"
    note "window: attempt $NEW_ATTEMPTS/$MAX_ATTEMPTS recorded, settled=$SETTLED_NEW"
  fi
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
