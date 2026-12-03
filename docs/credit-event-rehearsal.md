# Credit-event dress rehearsal (Base Sepolia)

The full batch-4 credit-event flow, run live against the hosted stack on a **throwaway market**:
- a motion during which a position is flagged, claimed and settled, ending in a DC "No";
- then a second motion, with Pay carry and the `DC_YES_HOLD` switch, ending in a DC "Yes" and a $1 payout.

It is production-plan requirement 4 and a mainnet gate (HANDOVER "Open work" item 2).

The deployer key is the attester for now: the Safe role ceremony is deferred (`docs/safe-role-ceremony.md`). After the ceremony, the same steps are Safe transactions.

- **Driver:** `scripts/demo/credit-event-rehearsal.ts`. It has one subcommand per step, and each action re-reads the chain and asserts the expected state (`CHECK ok …`; a failed check exits non-zero).
- **Local run:** `scripts/smoke/rehearsal-local.sh` runs every step against the anvil smoke stack (§5).
- **Status:** passed locally 2026-12-01. Not yet run live (§6 Record).

## 1. Why a throwaway market

Confirming a credit event is **permanent**: the market pauses for good. So the rehearsal lists `rhsl` ("Rehearsal Co", a made-up entity) in the live registry with `AddMarket.s.sol`.

It must be **active**. The hosted funding keeper skips inactive markets, and the point is to exercise the real keeper, liquidator bot, order book and site. While it is listed:
- it shows on the public testnet site, for about 2 days;
- the uptime "live quotes" check skips it (`QUOTE_CHECK_SKIP_SLUGS`);
- the mark updater has no `MARK_ROLE` on it and only dry-runs, so the mark moves only by `adminSetMark`.

At the end it is set inactive. Registry entries can't be removed, so it stays listed as inactive until the next contract batch brings a new registry.

Live markets are not touched: the driver refuses `mstr`, `crwv` and `try`.

## 2. What the run proves

| Step | Proves |
|---|---|
| List `rhsl` | Listing still works with the deployer as admin, and every service picks up a new market |
| Open motion from the on-call wallet through `/admin` | `MOTION_ROLE` opens; banners show on the site |
| Downbet holder settles during the motion | Post-EDD Downbet carry is escrowed, not paid |
| Mark drop → keeper flags → bot claims, all during the motion | Flagging and claims stay live during a motion; the claimer's post-EDD share is recorded as refundable; normal case, InsuranceFund untouched |
| Close (DC No) → settle | Escrow paid out |
| Taker buys the bot's resale Upbet | The bot resells seized Upbets on the CLOB |
| Pay carry during motion 2 | Post-EDD carry paid in cash is recorded as refundable |
| `DC_YES_HOLD` set, then confirm (DC Yes) | The switch reaches the keeper and bot; the market pauses; motion resolved Yes |
| `settleYES`, then settle the Downbet holder | Upbet pays $1 plus the refund; Downbet escrow voided |

## 3. Wallets and funds

| Role | Wallet | Needs |
|---|---|---|
| Attester / admin / market maker | deployer `0x0D09…80f1` | Gas for the listing (12.8M gas, about 0.00014 ETH in the 2026-12-01 simulation) plus about 20 calls. It held 0.00115 ETH; a top-up to ≥ 0.002 is cheap insurance. 10 USDC for one mint, half of which comes back. |
| Upbet holder ("taker") | test taker `0x3fB5…2c0C` | 0.0005 ETH; about 10.2 USDC (5 + 5.1 for two buys at 50%, plus a few cents of carry). It ends with about 20 back after `settleYES`. |
| Motion opener | on-call `0x7587…62f9` (owner's browser wallet) | A little ETH (it has 0.0036) |
| Hosted keeper / liquidator bot / settler | unchanged | Float and gas as today (liquidator 30 USDC; claims here cost cents) |

## 4. Live checklist

Run from `scripts/demo` (the listing step from `contracts/`). The **owner** runs every step that
sends a transaction; anyone can run `status` / `verify` / `wait`, which are read-only.

```bash
cd scripts/demo
set -a && . ../../contracts/.env && set +a
export MARKET_REGISTRY_ADDRESS=0x36a1507fef705E8760d40bD8c959F40d242e342a REHEARSAL_SLUG=rhsl
export ORDER_BOOK_URL=https://order-book-server-production-9bb6.up.railway.app
export BOT_HEALTH_URL=https://liquidator-bot-production-1939.up.railway.app
R() { npx tsx credit-event-rehearsal.ts "$@"; }
```

**Timing.** The hosted funding keeper runs at 00:00, 08:00 and 16:00 UTC. The only step that waits on it is the flag (step 6).

Leg 1 fits in one UTC day:
- list and buy in the morning;
- open the motion by about 10:00;
- crash at about 15:30, so the 16:00 run flags.

Leg 2 can follow the same evening or the next day.

### Before

- [ ] Deployer ETH topped up (≥ 0.002); taker holds ≥ 10.5 USDC.
- [ ] No incident open; uptime green.

### Leg 1: motion → flag and claim during it → DC No

1. **List the market (owner):**
   - simulate first, without `--broadcast`, and check the printed roles;
   - the market JSON lands in `contracts/deployments/base-sepolia/markets/rhsl.json`.
   ```bash
   cd ../../contracts
   MARKET_SLUG=rhsl ENTITY_NAME="Rehearsal Co" ENTITY_TYPE=corporate TOKEN_TICKER=RHSL \
   INITIAL_MARK=500000000000000000 \
   KEEPER_ADDRESS=0x63F98358246D5860A5b4c85fBB7936494F4FeC54 \
   OPERATOR_ADDRESS=0x1a4A3796189a6aAB0E0D7fFFA111B5e90e3d98b9 \
   MOTION_OPENER_ADDRESS=0x7587Ac4ab25D037aa9D4A6abf592fd67C58262f9 \
   forge script script/AddMarket.s.sol --rpc-url https://sepolia.base.org   # then again with --broadcast
   cd ../scripts/demo
   ```
   - [ ] Within about a minute, `curl $ORDER_BOOK_URL/markets` lists `rhsl` and the site shows it.
   - [ ] `R status` prints the market at 50%.
2. **Taker buys 10 Upbet:** `R buy-upbet --qty 10`.
   - The deployer mints 10 pairs and offers the Upbet at 50%.
   - The taker bids, and the hosted matching engine fills.
   - Checks: taker +10 Upbet, no Downbet.
3. **Open the motion from the on-call wallet:**
   - `/admin` → market Rehearsal Co → **Open motion**.
   - Then `R verify open`.
   - [ ] The `rhsl` market page shows the motion banner.
   - Fallback: `R open`, as the attester.
4. **Wait at least 4 hours.** Then `R settle --who deployer`. Check: the Downbet holder's escrow > 0.
5. **Drop the mark, about 30 minutes before a keeper run:** `R crash`.
   - It sets the mark 1.5% above the taker's carry owed per Upbet.
   - Checks: the taker is seizable; the claim will be normal-case; nobody else is seizable.
6. **The keeper flags at its run; the bot claims within about 30 seconds:** `R wait --until claimed --timeout-min 60`, started just before the run.
   - Checks: taker Upbet 0 and flag cleared; liquidator holds the Upbet; liquidator refund > 0; InsuranceFund refund 0.
7. **Restore the mark right away:** `R set-mark --pct 50`. The bot then reprices its resale ask to the mark within about 30 seconds.
8. **Close the motion (DC No):**
   - `/admin`, connected as the deployer, → **Close motion**; or `R close`.
   - Then `R settle --who deployer`. Check: escrow paid out.

### Leg 2: motion → Pay carry → hold switch → DC Yes

9. **Taker buys the bot's resale Upbet:** `R buy-upbet --qty 10`. It fills from the bot's ask; the deployer offers only if that ask doesn't fill within 60 seconds.
10. **Open motion #2:** `R open`, or `/admin`.
11. **Wait at least 4 hours.** Then:
    - `R pay-carry`. Check: the taker's post-EDD carry is recorded as refundable.
    - Optional: click **Pay carry** on Portfolio with the taker wallet instead.
    - `R settle --who deployer` (escrow recorded).
12. **Hold switch (owner, Railway):**
    ```bash
    railway variable set DC_YES_HOLD=rhsl -s funding-keeper && railway redeploy -s funding-keeper --yes
    railway variable set DC_YES_HOLD=rhsl -s liquidator-bot && railway redeploy -s liquidator-bot --yes
    ```
    Then `R verify hold`: the bot's `/health` `dcYesHold` includes `rhsl`.
13. **Confirm (DC Yes):** `R confirm`, or `/admin` → **Confirm credit event**. Checks: confirmed, paused, motion #2 resolved Yes.
14. **Payouts:**
    - `R settle-yes`. Check: the taker gets $1 × 10 plus its refund.
      Optional: redeem from Portfolio instead.
    - `R settle --who deployer`. Check: escrow voided.
    - `R settle --who liquidator`.
    - [ ] The site shows the market as resolved/paused.

### Cleanup

15. Remove the hold, then redeploy both services. `variable delete` doesn't restart a service:
    ```bash
    railway variable delete DC_YES_HOLD -s funding-keeper && railway redeploy -s funding-keeper --yes
    railway variable delete DC_YES_HOLD -s liquidator-bot && railway redeploy -s liquidator-bot --yes
    ```
16. Delist:
    ```bash
    cast send 0x36a1507fef705E8760d40bD8c959F40d242e342a "setActiveBySlug(string,bool)" rhsl false \
      --rpc-url https://sepolia.base.org --private-key $DEPLOYER_PRIVATE_KEY
    ```
    Delist once the payouts are checked: a resolved throwaway market has no reason to stay on the site. The keeper keeps accruing on it either way, so uptime stays green.
    - [ ] `rhsl` is gone from the site within a minute.
    - [ ] Run the uptime workflow manually: green.
17. **Record:**
    - fill in §6;
    - move `deployments/base-sepolia/markets/rhsl.json` to `deployments/base-sepolia/archive/`;
    - HANDOVER "Open work" item 2 done;
    - `docs/production-plan.md` requirement 4.

**If something fails:**
- Stop at the failing step; `R status` shows the whole picture.
- Nothing here touches a live market or user funds.
- The worst case is the throwaway market stuck mid-motion: close it (`R close`) and set it inactive.
- A failed check in steps 6, 12 or 14 is a real finding about the credit-event machinery. Write it down before retrying.

## 5. Local rehearsal

```bash
scripts/smoke/rehearsal-local.sh     # ≈3–5 min; always tears down
```

It runs on the smoke stack (`scripts/smoke/multi-market-up.sh`), with the same contracts and services, and these differences:
- anvil instead of Base Sepolia; mock USDC; anvil keys;
- the keeper cron runs every 4 seconds;
- chain time is warped where the live run waits;
- `DC_YES_HOLD` is set by respawning the two keeper processes.

Total warp stays under the liquidator bot's 24-hour order TTL. The bot dates its resale asks from the wall clock, which is harmless on a real chain.

2026-12-01: passed twice, with 43 checks; the live listing step was also simulated against Base Sepolia. Every check held:
- escrow $0.001582 paid on DC No;
- claim normal-case, with the liquidator's post-EDD share of $0.001583 refundable;
- the bot resold the seized Upbet to the taker at 50%;
- Pay carry recorded a $0.001583 refund;
- `settleYES` paid $10.001583 for 10 Upbet;
- the Downbet escrow from motion #2 was voided;
- `dcYesHold` seen on the bot; the keeper logged the skipped flag.

## 6. Record

_Not yet run live._
