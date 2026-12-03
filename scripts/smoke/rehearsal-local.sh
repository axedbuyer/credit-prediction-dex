#!/usr/bin/env bash
# Local credit-event dress rehearsal (docs/credit-event-rehearsal.md §5): brings up the
# multi-market smoke stack (anvil + every service, fast keeper cron), lists the throwaway
# market `rhsl` with AddMarket.s.sol, then runs EVERY checklist step through
# scripts/demo/credit-event-rehearsal.ts, warping chain time where the live run waits.
# Always tears the stack down (and restores forge broadcast/cache) on exit.
#
#   scripts/smoke/rehearsal-local.sh        (≈3–5 min)
#
# Total warp stays under the liquidator bot's 24h order TTL: the bot dates its resale asks
# from the wall clock, so after a bigger warp they'd already be expired on chain.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
log()  { printf '\033[1;35m[rehearsal]\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31m[rehearsal][error]\033[0m %s\n' "$*" >&2; exit 1; }

"$SMOKE_DIR/multi-market-down.sh" >/dev/null 2>&1 || true
trap '"$SMOKE_DIR/multi-market-down.sh" >/dev/null 2>&1 || true' EXIT
"$SMOKE_DIR/multi-market-up.sh"

K4=0x47e179ec197488593b187f80a00eb0da91f1b9d0b13f8733639f19c30a34926a   # anvil #4: the Upbet holder ("taker")
K5=0x8b3a350cf5c34c9194ca85829a2df0ec3153be0318b5e2d3348e872092edffba   # anvil #5: on-call motion opener
OPENER_ADDR=$("$CAST" wallet address --private-key "$K5")
BOT_ADDR=$("$CAST" wallet address --private-key "$K3")
TAKER_ADDR=$("$CAST" wallet address --private-key "$K4")
OPERATOR_ADDR=$("$CAST" wallet address --private-key "$K2")
DEPLOYER_ADDR=$("$CAST" wallet address --private-key "$K0")
USDC=$(node -e "console.log(require('$RUN_DIR/env.json').usdc)")
REG=$(node -e "console.log(require('$RUN_DIR/env.json').registry)")

# ── list the throwaway market, exactly as the live runbook step 1 does ──────────
log "AddMarket rhsl (Rehearsal Co, 50%, motion opener $OPENER_ADDR, no MARK_ROLE)"
( cd "$REPO_ROOT/contracts" && DEPLOYER_PRIVATE_KEY=$K0 MARKET_SLUG=rhsl ENTITY_NAME="Rehearsal Co" ENTITY_TYPE=corporate \
    TOKEN_TICKER=RHSL INITIAL_MARK=500000000000000000 KEEPER_ADDRESS=$KEEPER_ADDR OPERATOR_ADDRESS=$OPERATOR_ADDR \
    MOTION_OPENER_ADDRESS=$OPENER_ADDR DEPLOYMENTS_DIR=cache/smoke/net \
    "$FORGE" script script/AddMarket.s.sol --rpc-url "$RPC_URL" --broadcast >"$RUN_DIR/deploy-rhsl.log" 2>&1 ) \
  || { tail -30 "$RUN_DIR/deploy-rhsl.log"; fail "AddMarket rhsl failed"; }

log "mock USDC: deployer 100, taker 20, liquidator bot 30"
for pair in "$DEPLOYER_ADDR 100000000" "$TAKER_ADDR 20000000" "$BOT_ADDR 30000000"; do
  set -- $pair
  "$CAST" send "$USDC" "mint(address,uint256)" "$1" "$2" --private-key "$K0" --rpc-url "$RPC_URL" >/dev/null
done

export BASE_SEPOLIA_RPC_URL=$RPC_URL MARKET_REGISTRY_ADDRESS=$REG REHEARSAL_SLUG=rhsl ORDER_BOOK_URL=$ORDER_BOOK_URL \
  DEPLOYER_PRIVATE_KEY=$K0 TEST_TAKER_PRIVATE_KEY=$K4 LIQUIDATOR_ADDRESS=$BOT_ADDR MOTION_OPENER_PRIVATE_KEY=$K5 \
  BOT_HEALTH_URL="http://127.0.0.1:$BOT_HEALTH_PORT"
R()    { log "STEP: $*"; ( cd "$REPO_ROOT/scripts/demo" && ./node_modules/.bin/tsx credit-event-rehearsal.ts "$@" ) || fail "step failed: $*"; }
warp() { log "warp +$1s"; "$CAST" rpc evm_increaseTime "$1" --rpc-url "$RPC_URL" >/dev/null; "$CAST" rpc evm_mine --rpc-url "$RPC_URL" >/dev/null; }

# Respawns one keeper service with extra env (the live run does this with `railway variable set`
# + redeploy). Same command lines as multi-market-up.sh; the new PGID is recorded for down.sh.
COMMON_ENV=(BASE_SEPOLIA_RPC_URL="$RPC_URL" CHAIN_ID="$CHAIN_ID" MARKET_REGISTRY_ADDRESS="$REG" REGISTRY_REFRESH_MS=3000 USDC_ADDRESS="$USDC")
respawn() { # name extra-env...
  local name="$1"; shift
  local pid; pid=$(cat "$RUN_DIR/$name.pid"); kill -TERM -- "-$pid" 2>/dev/null || true; sleep 2
  cd "$REPO_ROOT/backend/keepers"
  case "$name" in
    funding-keeper) setsid nohup env "${COMMON_ENV[@]}" "$@" TS_NODE_TRANSPILE_ONLY=1 KEEPER_PRIVATE_KEY="$K1" HEALTH_PORT="$FUNDING_HEALTH_PORT" \
        SMOKE_CRON='*/4 * * * * *' node -r "$SMOKE_DIR/fast-cron.js" -r ts-node/register funding-keeper.ts >>"$RUN_DIR/$name.log" 2>&1 </dev/null & ;;
    liquidator-bot) setsid nohup env "${COMMON_ENV[@]}" "$@" TS_NODE_TRANSPILE_ONLY=1 LIQUIDATOR_PRIVATE_KEY="$K3" HEALTH_PORT="$BOT_HEALTH_PORT" \
        ORDER_BOOK_URL="$ORDER_BOOK_URL" POLL_INTERVAL_MS=3000 node -r ts-node/register liquidator-bot.ts >>"$RUN_DIR/$name.log" 2>&1 </dev/null & ;;
  esac
  echo $! > "$RUN_DIR/$name.pid"; cd - >/dev/null
  for ((i=0;i<240;i++)); do curl -sf -o /dev/null "http://127.0.0.1:$([[ $name == funding-keeper ]] && echo $FUNDING_HEALTH_PORT || echo $BOT_HEALTH_PORT)/health" && return 0; sleep 0.5; done
  fail "$name did not come back"
}

# Services pick a newly registered market up on their next registry refresh (3s here).
log "waiting for the order book to list rhsl"
for ((i=0;i<60;i++)); do curl -sf "$ORDER_BOOK_URL/markets" | grep -q '"rhsl"' && break; sleep 1; done
curl -sf "$ORDER_BOOK_URL/markets" | grep -q '"rhsl"' || fail "order-book-server never listed rhsl"

# ── leg 1: motion → flag + claim during it → DC No ──────────────────────────────
R buy-upbet --qty 10
warp 3600
R open --as opener
warp 14400
R settle --who deployer          # escrow appears for the Downbet holder
R crash
R wait --until flagged --timeout-min 3
R wait --until claimed --timeout-min 3
R set-mark --pct 50
R close
R settle --who deployer          # DC No: escrow paid out

# ── leg 2: motion → Pay carry during it → hold switch → DC Yes ─────────────────
R buy-upbet --qty 10             # from the bot's resale ask if it is resting, else the deployer
warp 3600
R open
warp 14400
R pay-carry
R settle --who deployer          # escrow recorded for motion #2 (voided by the DC Yes below)
warp 3600
log "DC_YES_HOLD=rhsl on funding-keeper + liquidator-bot"
respawn funding-keeper DC_YES_HOLD=rhsl
respawn liquidator-bot DC_YES_HOLD=rhsl
R verify hold
R confirm
R settle-yes
R settle --who deployer          # DC Yes: escrow voided, pre-EDD credit only
R settle --who liquidator
grep -q "flagging skipped: DC_YES_HOLD" "$RUN_DIR/funding-keeper.log" && log "funding-keeper logged the hold" || log "note: funding-keeper did not log a skipped flag (nothing seizable while held)"
log "REHEARSAL PASSED — every step's checks held"
