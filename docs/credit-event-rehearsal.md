# Credit-event dress rehearsal (Base Sepolia)

The full batch-4 credit-event flow, run live against the hosted stack on a **throwaway market**:
- a motion during which a position is flagged, claimed and settled, ending in a DC "No";
- then a second motion, with Pay carry and the `DC_YES_HOLD` switch, ending in a DC "Yes" and a $1 payout.

It is production-plan requirement 4 and a mainnet gate (HANDOVER "Open work" item 2).

The deployer key is the attester for now: the Safe role ceremony is deferred (`docs/safe-role-ceremony.md`). After the ceremony, the same steps are Safe transactions.

- **Driver:** `scripts/demo/credit-event-rehearsal.ts`. It has one subcommand per step, and each action re-reads the chain and asserts the expected state (`CHECK ok …`; a failed check exits non-zero).
- **Local run:** `scripts/smoke/rehearsal-local.sh` runs every step against the anvil smoke stack (§5).
- **Status:** passed locally 2026-12-01; **passed live on Base Sepolia 2026-12-03/04** (§6 Record), with two follow-up findings.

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
8. **Close the motion (DC No):** `R close`.
   - Until the Safe ceremony, only the deployer key (in `contracts/.env`) can close or confirm, and it has no browser wallet, so this and step 13 run from the command line. The on-call wallet can only open.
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
    railway variable set DC_YES_HOLD=rhsl -s funding-keeper
    railway variable set DC_YES_HOLD=rhsl -s liquidator-bot
    ```
    `variable set` starts a deployment by itself (Railway CLI 5.x); a chained `railway redeploy` fails while it builds.
    Wait for both deployments, then `R verify hold`: the bot's `/health` `dcYesHold` includes `rhsl`. The keeper logs `[hold] DC_YES_HOLD active for: rhsl` at startup (`railway logs -s funding-keeper`).
13. **Confirm (DC Yes):** `R confirm` (command line, see step 8). Checks: confirmed, paused, motion #2 resolved Yes.
14. **Payouts:**
    - `R settle-yes`. Check: the taker gets $1 × 10 plus its refund.
      Optional: redeem from Portfolio instead.
    - `R settle --who deployer`. Check: escrow voided.
    - `R settle --who liquidator`.
    - [ ] The site shows the market as resolved/paused.

### Cleanup

15. Remove the hold, then redeploy both services. Unlike `variable set`, `variable delete` doesn't start a deployment (checked live):
    ```bash
    railway variable delete DC_YES_HOLD -s funding-keeper && railway redeploy -s funding-keeper --yes
    railway variable delete DC_YES_HOLD -s liquidator-bot && railway redeploy -s liquidator-bot --yes
    ```
16. Delist:
    ```bash
    ~/.foundry/bin/cast send 0x36a1507fef705E8760d40bD8c959F40d242e342a "setActiveBySlug(string,bool)" rhsl false \
      --rpc-url https://sepolia.base.org --private-key $DEPLOYER_PRIVATE_KEY
    ```
    Delist once the payouts are checked: a resolved throwaway market has no reason to stay on the site. The keeper keeps accruing on it either way, so uptime stays green.
    - [ ] `rhsl` is gone from the site within a minute.
    - [ ] Run the uptime workflow manually: green.
17. **Record:**
    - fill in §6;
    - move `deployments/base-sepolia/markets/rhsl.json` to `deployments/base-sepolia/archive/batch4/markets/`;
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

**Passed live on Base Sepolia, 2026-12-03 07:10 UTC → 2026-12-04 12:35 UTC**, against the hosted stack, with the deployer as attester. Every scripted check held. The owner ran each transaction and Railway change; the rest was verified read-only.

`rhsl` contracts: CreditMarket `0xd31868372D919f7Fd60FA2922CE37560C0144100`, OracleRouter `0x0f9aECB3E30104D301Bf9A3dFA8139FaE5A7F788`, YES `0x8Bf14d06db12d1e9cbFecA592b53f46712700996`, NO `0xAA97b2761DcabB819Cb63f49e21F6F558486FBe9`, registry market id 3. Deployment JSON: `contracts/deployments/base-sepolia/archive/batch4/markets/rhsl.json`.

| Step | When (UTC) | Result |
|---|---|---|
| 1. List `rhsl` | 12-03 07:10 | 26 txs, blocks 66799928–66799931, 0.000058 ETH. Roles as printed; order book, matching engine and site picked it up. |
| 2. Taker buys 10 Upbet | 12-03, before 07:15 | Filled at 50% from the deployer's ask |
| 3. Open motion #1 | 12-03 07:15:30 | From the on-call wallet via `/admin` (router event names `0x7587…62f9`; EIP-7702 account with sponsored gas, so its EOA nonce and ETH didn't move). Banner shown. |
| 4. Deployer settles | 12-03 14:42 | Pre-EDD carry $0.000015 paid; **escrow $0.002946** |
| 5. Crash | 12-03 14:52 | Mark 50% → 0.030653%; taker seizable; normal case (owed $0.003023 ≤ m×Q $0.003065); nobody else seizable |
| 6. Flag + claim | 12-03 16:00:00 / 16:00:26 | Keeper flagged at its run; bot claimed 26 s later, paying $0.003024 (= owed). **Liquidator refund $0.003008**; InsuranceFund paid nothing. The bot posted its resale ask at the mark at once. |
| 7. Restore mark | 12-04 06:00:05 | 50%; the bot repriced its ask to 50% within 25 s |
| 8. Close (DC No) + settle | 12-04 06:02 | Motion #1 resolved No; deployer +$0.003029 = **escrow $0.002946 paid** + post-EDD credit since its last settle |
| 9. Taker buys the resale Upbet | 12-04 06:03 | Filled from the bot's 50% ask: taker −$5.00; bot +$4.97497 (fee $0.025 split 50/50 team / fund); the bot's motion #1 **refund lapsed** ($0.003008 → $0) |
| 10. Open motion #2 | 12-04 06:04:40 | On-call wallet via `/admin`, block 67212059 |
| 11. Pay carry + deployer settle | 12-04 11:39–11:40 | Taker paid $0.002217; **refund $0.002211** (the post-EDD part). Deployer **escrow $0.002215** |
| 12. `DC_YES_HOLD=rhsl` | 12-04 11:41–11:42 | Both services redeployed; keeper log `[hold] DC_YES_HOLD active for: rhsl`; bot `/health` `dcYesHold ["rhsl"]`, log `rhsl: DC_YES_HOLD set — no claims in this market` |
| 13. Confirm (DC Yes) | 12-04 11:44 | Confirmed, paused, motion #2 resolved Yes; the taker's small post-EDD owed voided |
| 14. Payouts | 12-04 11:45–11:51 | `settleYES` paid **$10.002211** for 10 Upbet (refund included); deployer **escrow $0.002215 voided**; liquidator settle a no-op. Market left with 6 wei of USDC dust, 0 Upbet and 10 worthless Downbet outstanding. Site: confirmed-event banner on the market page; `/admin` shows Paused. |
| 15. Hold removed | 12-04 12:34 | `variable delete` didn't redeploy; manual redeploy of both; bot `dcYesHold []`, no `[hold]` line in the keeper log |
| 16. Delist | 12-04 12:35 | `setActiveBySlug(rhsl,false)` tx `0xa7c97754b376b2da50f4316f96d4882618a3f27737dfe6fee73488d6fb0f2584`; gone from the site; uptime workflow green |

**Findings** (none in the credit-event contracts or keepers):

1. **Trading isn't blocked on a confirmed market.** `CLOBSettlement.fillOrders` checks neither pause nor `creditEventConfirmed`, and neither the order book, the matching engine nor TradePanel does either. An order resting at confirmation can still fill: a Downbet bid hit with now-worthless Downbets, or an Upbet ask under $1 lifted and redeemed at $1. `rhsl`'s book was empty, so nothing happened here. Proposed off-chain fix: the order book rejects new orders on a confirmed market and drops resting ones, the matching engine skips it, TradePanel disables trading. Dropping resting orders needs the owner to add "the market's credit event is confirmed" to the Order removal policy. An on-chain guard in `fillOrders` waits for the next contract batch.
2. **Liquidator bot `/health` `usdcBalance` is stale.** It is read only when a claim is attempted (`backend/keepers/liquidator-bot.ts`), so after the resale it still showed 30 USDC while the bot held 34.97; the float-shortfall alert uses the same value. Fix: refresh it every cycle.

Runbook corrections made after the run: close and confirm are command-line steps until the Safe exists (the deployer key has no browser wallet); `railway variable set` deploys by itself, `variable delete` doesn't; `cast` by full path.
