# Safe role ceremony runbook

Moves every privileged role off the deployer EOA onto a 2-of-3 Safe, then has the deployer
renounce them. Production-plan requirement 2; a mainnet gate. Script:
`contracts/script/TransferRoles.s.sol` (tests: `contracts/test/TransferRoles.t.sol`).

Rehearsed 2026-12-01 on a local fork of Base Sepolia, against the live batch-4 registry, with a
mock Safe: grant, the Safe test transaction, renounce, then `EXPECT=final`. The Safe then opened
and closed a motion, and the deployer's `pause()` reverted. Not yet run on the real chain:
**deferred by the owner (2026-12-01)** so testnet redeploys and new listings stay one-key
operations. Run it on the final pre-mainnet contract set. The script reads its markets from
`MARKET_REGISTRY_ADDRESS`, so it covers whatever registry is live then.

## 1. What moves, what stays

| Contract (per market unless shared) | Role | Today | After |
|---|---|---|---|
| YESToken, NOToken, CreditMarket, CLOBSettlement, OracleRouter | `DEFAULT_ADMIN_ROLE` | deployer | Safe |
| CreditMarket | `PAUSER_ROLE` (pause / unpause) | deployer | Safe |
| OracleRouter | `ORACLE_ROLE` (open, **close**, **confirm**) | deployer | Safe |
| MarketRegistry (shared) | `DEFAULT_ADMIN_ROLE` (register, setActive) | deployer | Safe |
| InsuranceFund (shared) | `DEFAULT_ADMIN_ROLE` (timelocked withdrawals, `LIQUIDATOR_ROLE` grants) | deployer | Safe |

That is 7 role assignments per market plus 2 shared: **23** on the three live markets.

These stay unchanged. The script asserts it after every phase:

- Hot wallets keep only their operational role:
  - keeper `KEEPER_ROLE`;
  - settler `OPERATOR_ROLE`;
  - mark updater `MARK_ROLE`;
  - on-call opener `MOTION_ROLE`, which can only open a motion.
- Contract wiring:
  - router → CreditMarket `ORACLE_ROLE`;
  - CLOB → CreditMarket `CLOB_ROLE`;
  - engine → CreditMarket and InsuranceFund `LIQUIDATOR_ROLE`.
- LiquidationEngine has no roles.
- The retired batch 1–3 contract sets (paused, inactive) stay under the deployer. They hold nothing of value, and the script only touches markets in the live registry.

The deployer keeps working as the **market maker**: seeding quotes needs no role.

## 2. Owner decisions before starting

1. **Signers:** three owners, threshold 2.
   - On testnet, three of the owner's own wallets are acceptable.
   - On mainnet, use three distinct people or hardware wallets.
   - The deployer key must NOT be an owner; the script refuses if it is.
   - Record who holds which key, and how to reach them within an hour.
2. **Team wallet:**
   - fee revenue goes to each CLOB's `teamWallet`, today the deployer;
   - recommended: repoint it to the Safe in the same run (`NEW_TEAM_WALLET=<safe>`), keeping the fee rate and split unchanged;
   - or keep the deployer and repoint later with a Safe transaction (`setFeeConfig`).
3. **Pause speed:** with `PAUSER_ROLE` only on the Safe, an emergency pause needs two signers.
   - The alternative is a separate guardian hot key holding only `PAUSER_ROLE`.
   - The script doesn't grant one. The Safe can grant it later with `grantRole`.
   - Pause halts mint and redeem; it isn't part of the credit-event flow.
4. **Credit-event response:**
   - Opening a motion stays instant, through the on-call `MOTION_ROLE` key, and that sets Pari's EDD.
   - Closing a motion (DC No) and confirming (DC Yes) become Safe transactions.
   - On a DC Yes, set `DC_YES_HOLD` first (credit-event runbook §4). It covers the time two signers need.

## 3. Prerequisites

- Foundry (`export PATH=$HOME/.foundry/bin:$PATH`) and `contracts/.env` with `DEPLOYER_PRIVATE_KEY`.
- Deployer ETH for about 26 grant transactions (23 roles plus 3 team-wallet repoints) and 23 renounce transactions. That's well under 0.0005 ETH on Base Sepolia; it held 0.00115 ETH on 12-01.
- No open motion on any market, so state is easier to read (`motionPending()` false), and no ongoing incident.

Common env, from `contracts/` (the ops addresses are optional; when set, they're asserted untouched):

```bash
set -a && . ./.env && set +a
export MARKET_REGISTRY_ADDRESS=0x36a1507fef705E8760d40bD8c959F40d242e342a
export SAFE_ADDRESS=<the Safe>
export KEEPER_ADDRESS=0x63F98358246D5860A5b4c85fBB7936494F4FeC54
export OPERATOR_ADDRESS=0x1a4A3796189a6aAB0E0D7fFFA111B5e90e3d98b9
export MARK_UPDATER_ADDRESS=0x115D6536d37435e97228c0ecc0126D531cA02aD7
export MOTION_OPENER_ADDRESS=0x7587Ac4ab25D037aa9D4A6abf592fd67C58262f9
```

## 4. Steps

Every `forge script` without `--broadcast` is a simulation against live chain state: safe to
run, and anyone may run it. The **owner** runs the `--broadcast` lines.

1. **Create the Safe:**
   - at https://app.safe.global, choose network Base Sepolia, add the three owners, set threshold 2, and deploy;
   - record the address in the HANDOVER wallet table.
2. **Grant, simulated:**
   ```bash
   PHASE=grant NEW_TEAM_WALLET=$SAFE_ADDRESS forge script script/TransferRoles.s.sol --rpc-url https://sepolia.base.org
   ```
   Check:
   - the Safe owners and threshold printed;
   - "Pairs to hand over: 23 of 23";
   - no revert.
3. **Grant, broadcast (owner):** the same command plus `--broadcast`. It ends with `=== TransferRoles grant assertions passed ===`.
4. **Check:**
   ```bash
   PHASE=verify EXPECT=granted forge script script/TransferRoles.s.sol --rpc-url https://sepolia.base.org
   ```
   Every row reads `yes | yes`: the Safe and the deployer both hold every role.
5. **Safe test transaction:** this proves two signers can actually execute.
   - In Safe{Wallet}, open Apps → Transaction Builder.
   - Contract: the mstr CreditMarket `0x5914fCd859Bfdf3FB28c31718b3d710e83B217B1`. Its ABI loads from Blockscout, where it is verified.
   - Method: `setDepositCap`, value `50000000000`, the current cap, so nothing changes.
   - Two owners sign, then one executes.
   - Confirm: `cast call $SAFE_ADDRESS "nonce()(uint256)" --rpc-url https://sepolia.base.org` returns ≥ 1. The renounce phase refuses until it does.
6. **Optional, recommended: exercise the real duties from the Safe** before giving up the fallback. Use Transaction Builder, or connect the Safe to `/admin` through WalletConnect.
   - **Pause then unpause** one market. This briefly halts mint and redeem only.
   - Open and close a motion. This doubles as part of the credit-event dress rehearsal (HANDOVER open work).
7. **Renounce, simulated:**
   ```bash
   PHASE=renounce CONFIRM_RENOUNCE=yes forge script script/TransferRoles.s.sol --rpc-url https://sepolia.base.org
   ```
8. **Renounce, broadcast (owner):** the same command plus `--broadcast`. **This is permanent.**
   - Afterwards only the Safe can grant or revoke these roles.
   - It ends with `=== TransferRoles renounce assertions passed ===`.
9. **Final check:** `PHASE=verify EXPECT=final …` shows every row as `yes | no`.
10. **Record and update:**
    - this runbook's Record section;
    - HANDOVER (wallet table: the Safe and its signers; "Current state");
    - `docs/credit-event-runbook.md` §1 (attester = the Safe);
    - root `CLAUDE.md` "Current State".

**Rollback before step 8:** the deployer is still admin, so it can `revokeRole(role, safe)` on any
pair. Re-running `grant` is idempotent. **After step 8:** only the Safe can act. It can grant a
role back to a new key with `grantRole`.

## 5. Operating after the ceremony

| Task | Before | After |
|---|---|---|
| Open a motion | on-call key or deployer | on-call key (instant) or Safe |
| Close a motion (DC No) / confirm (DC Yes) | deployer `cast send` | Safe transaction: Transaction Builder on the OracleRouter, or `/admin` through WalletConnect |
| Pause / unpause | deployer | Safe |
| `adminSetMark`, `setDepositCap`, `setMarkBounds`, `setFeeConfig` | deployer | Safe |
| Grant or rotate a hot-wallet role (keeper, settler, mark updater, opener) | deployer | Safe `grantRole` / `revokeRole` |
| `setActive` on the registry | deployer | Safe |
| InsuranceFund withdrawal | deployer (timelocked) | Safe (timelocked) |
| Quote seeding (`mm-sepolia-seed.ts`) | deployer | deployer (no role needed) |

**Listing a new market after the ceremony:** `AddMarket.s.sol` will fail as written. Two of its
steps need shared-contract admin, which the Safe then holds:
- `InsuranceFund.grantRole(LIQUIDATOR_ROLE, engine)`;
- `MarketRegistry.register(...)`.

The flow (exercised in `test_market_listed_after_the_ceremony`):
1. The deployer deploys and wires the new set. It is admin of the new contracts.
2. The Safe executes the fund grant and `register`.
3. Re-run this ceremony. `grant` hands over only the new set's 7 pairs, then renounce.

Open follow-up: give `AddMarket.s.sol` a deploy-only mode that prints the two Safe calls.

## 6. Record

_Not yet run on Base Sepolia._
