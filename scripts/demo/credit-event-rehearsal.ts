// Credit-event dress rehearsal driver (docs/credit-event-rehearsal.md).
//
// One subcommand per checklist step, against a THROWAWAY market listed in the live registry
// (default slug `rhsl`). Every action step re-reads the chain afterwards and asserts the
// expected state ("CHECK ok …"); a failed check exits non-zero. `status` and `verify` are
// read-only.
//
// Run from scripts/demo:
//   set -a && . ../../contracts/.env && set +a
//   export MARKET_REGISTRY_ADDRESS=0x36a1507fef705E8760d40bD8c959F40d242e342a REHEARSAL_SLUG=rhsl
//   export ORDER_BOOK_URL=https://order-book-server-production-9bb6.up.railway.app
//   npx tsx credit-event-rehearsal.ts status
//
// Env: BASE_SEPOLIA_RPC_URL (default https://sepolia.base.org), MARKET_REGISTRY_ADDRESS,
//   REHEARSAL_SLUG (default rhsl), ORDER_BOOK_URL, DEPLOYER_PRIVATE_KEY (attester / admin /
//   market maker), TEST_TAKER_PRIVATE_KEY (the Upbet holder), LIQUIDATOR_ADDRESS (default the
//   hosted liquidator bot), MOTION_OPENER_PRIVATE_KEY (optional: `open --as opener`),
//   BOT_HEALTH_URL (optional: shown by `status`, checked by `verify hold`). Read-only steps
//   accept TEST_TAKER_ADDRESS / DEPLOYER_ADDRESS instead of the keys.
//
// Steps (see the runbook for order and timing):
//   status                       read-only report
//   buy-upbet --qty N            taker buys N Upbet at the mark (from a resting ask, else the
//                                deployer mints N and offers the Upbet, keeping the Downbet)
//   open [--as opener]           open a motion (attester by default)
//   close                        close the motion (DC No)
//   confirm                      confirm the credit event (DC Yes) — PERMANENT for the market
//   crash                        adminSetMark so the taker's Upbet is seizable (normal-case claim)
//   set-mark --pct P             adminSetMark to P%
//   pay-carry                    taker cure() (Pay carry)
//   settle --who taker|deployer|liquidator|fund   settleFunding(addr) (anyone may call)
//   settle-yes                   taker settleYES(all Upbet)
//   wait --until flagged|claimed [--timeout-min M]   poll until the keeper flags / bot claims
//   verify open|closed|confirmed|flagged|claimed|hold   read-only assertion
import {
  createPublicClient, createWalletClient, http, parseAbi, formatUnits, maxUint256,
  type Address, type Hex, type Abi,
} from 'viem'
import { privateKeyToAccount, type PrivateKeyAccount } from 'viem/accounts'
import { baseSepolia } from 'viem/chains'
import { signOrder, toWire, postOrder, nextNonce, fetchRetry, sleep, type OrderInput } from './clob'

// ─── config ──────────────────────────────────────────────────────────────────
const RPC = process.env.BASE_SEPOLIA_RPC_URL ?? 'https://sepolia.base.org'
const REGISTRY = process.env.MARKET_REGISTRY_ADDRESS as Address
const SLUG = process.env.REHEARSAL_SLUG ?? 'rhsl'
const ORDER_BOOK = process.env.ORDER_BOOK_URL ?? 'http://localhost:3001'
const LIQUIDATOR = (process.env.LIQUIDATOR_ADDRESS ?? '0x941A8B4707ccC1f9811DE3fFE7937dFe22e59661') as Address
const BOT_HEALTH = process.env.BOT_HEALTH_URL
const WAD = 10n ** 18n
const CENT = 10n ** 16n
// crash: set the mark this far above the taker's owed-per-Upbet. Seizable needs
// m ≤ 1.03 × (owed + one epoch)/Q; a normal-case claim needs owed ≤ m × Q at claim time.
// 1.5% sits inside both and leaves room for hours of accrual at the crashed (tiny) carry.
const CRASH_MARGIN_BPS = 150n

if (!REGISTRY) die('MARKET_REGISTRY_ADDRESS not set')
if (SLUG === 'mstr' || SLUG === 'crwv' || SLUG === 'try') die(`refusing to rehearse on live market "${SLUG}"`)

const transport = http(RPC)
const pub = createPublicClient({ chain: baseSepolia, transport })
function key(name: string): PrivateKeyAccount {
  const k = process.env[name]
  if (!k) die(`${name} not set`)
  return privateKeyToAccount((k.startsWith('0x') ? k : `0x${k}`) as Hex)
}

// ─── ABIs ────────────────────────────────────────────────────────────────────
const REG = parseAbi([
  'function getMarketBySlug(string slug) view returns ((string slug, string entityName, uint8 entityType, address creditMarket, address yesToken, address noToken, address clobSettlement, address oracleRouter, address liquidationEngine, bool active, uint64 registeredAt, uint64 startBlock))',
])
const CM = parseAbi([
  'function usdc() view returns (address)',
  'function currentMark() view returns (uint256)',
  'function currentCarryRate() view returns (uint256)',
  'function motionPending() view returns (bool)',
  'function motionId() view returns (uint256)',
  'function motionOutcome(uint256) view returns (uint8)',
  'function creditEventConfirmed() view returns (bool)',
  'function paused() view returns (bool)',
  'function owed(address) view returns (uint256)',
  'function fundingDebt(address) view returns (uint256)',
  'function claimable(address) view returns (bool)',
  'function isSeizable(address) view returns (bool)',
  'function escrowOf(address) view returns (uint256 escrowedCredit, uint256 motionDebt, uint256 refundable, uint256 motion)',
  'function mint(uint256)',
  'function cure()',
  'function settleFunding(address) returns (int256)',
  'function settleYES(uint256)',
  'function adminSetMark(uint256)',
  'function accrueFunding()',
])
const ROUTER = parseAbi(['function openMotion()', 'function setMotionPending(bool)', 'function confirmCreditEvent()'])
const ERC20 = parseAbi([
  'function balanceOf(address) view returns (uint256)',
  'function allowance(address,address) view returns (uint256)',
  'function approve(address,uint256) returns (bool)',
])
const CLOB = parseAbi(['function insuranceFund() view returns (address)'])
const OUTCOME = ['None', 'Open', 'No', 'Yes']

// ─── helpers ─────────────────────────────────────────────────────────────────
function die(msg: string): never { console.error(`ERROR: ${msg}`); process.exit(1) }
function check(cond: boolean, msg: string): void {
  if (!cond) { console.error(`CHECK FAILED: ${msg}`); process.exit(2) }
  console.log(`CHECK ok: ${msg}`)
}
const usd = (x: bigint) => `$${formatUnits(x, 6)}`
const pct = (w: bigint) => `${formatUnits(w * 100n, 18)}%`
function arg(name: string): string | undefined {
  const i = process.argv.indexOf(`--${name}`)
  return i >= 0 ? process.argv[i + 1] : undefined
}

type Market = { cm: Address; yes: Address; no: Address; clob: Address; router: Address; engine: Address; usdc: Address; fund: Address; active: boolean; name: string }
let _m: Market | undefined
async function market(): Promise<Market> {
  if (_m) return _m
  const r = await pub.readContract({ address: REGISTRY, abi: REG, functionName: 'getMarketBySlug', args: [SLUG] })
    .catch(() => die(`market "${SLUG}" not in registry ${REGISTRY} — list it first (runbook step 1)`))
  const [usdc, fund] = await Promise.all([
    pub.readContract({ address: r.creditMarket, abi: CM, functionName: 'usdc' }),
    pub.readContract({ address: r.clobSettlement, abi: CLOB, functionName: 'insuranceFund' }),
  ])
  _m = { cm: r.creditMarket, yes: r.yesToken, no: r.noToken, clob: r.clobSettlement, router: r.oracleRouter, engine: r.liquidationEngine, usdc, fund, active: r.active, name: r.entityName }
  return _m
}
const read = <T>(address: Address, abi: Abi, functionName: string, args: unknown[] = []) =>
  pub.readContract({ address, abi, functionName, args } as never) as Promise<T>

async function send(who: PrivateKeyAccount, address: Address, abi: Abi, functionName: string, args: unknown[] = []): Promise<void> {
  const wallet = createWalletClient({ account: who, chain: baseSepolia, transport })
  // simulate first: a revert surfaces with its custom-error name, before any gas is spent
  const { request } = await pub.simulateContract({ account: who, address, abi, functionName, args } as never)
  const hash = await wallet.writeContract(request as never)
  const rc = await pub.waitForTransactionReceipt({ hash })
  if (rc.status !== 'success') die(`${functionName} reverted: ${hash}`)
  console.log(`  tx ${functionName}(${args.map(String).join(', ')}) from ${who.address.slice(0, 8)}… ${hash}`)
}
async function ensureAllowance(who: PrivateKeyAccount, token: Address, spender: Address, need: bigint): Promise<void> {
  const a = await read<bigint>(token, ERC20, 'allowance', [who.address, spender])
  if (a < need) await send(who, token, ERC20, 'approve', [spender, maxUint256])
}
async function chainNow(): Promise<bigint> { return (await pub.getBlock()).timestamp }
// Order expiry from max(chain time, wall clock): the contract checks chain time, the
// order-book server wall clock (a local anvil may run ahead after time warps).
async function expiryIn(sec: number): Promise<bigint> {
  const wall = BigInt(Math.floor(Date.now() / 1000))
  const c = await chainNow()
  return (c > wall ? c : wall) + BigInt(sec)
}

// Read-only steps (status, verify, wait) work from addresses alone: TEST_TAKER_ADDRESS /
// DEPLOYER_ADDRESS stand in for the keys.
const takerAddr = (): Address | undefined =>
  process.env.TEST_TAKER_PRIVATE_KEY ? key('TEST_TAKER_PRIVATE_KEY').address : (process.env.TEST_TAKER_ADDRESS as Address | undefined)
const deployerAddr = (): Address | undefined =>
  process.env.DEPLOYER_PRIVATE_KEY ? key('DEPLOYER_PRIVATE_KEY').address : (process.env.DEPLOYER_ADDRESS as Address | undefined)

type Who = { label: string; addr: Address }
async function parties(): Promise<Who[]> {
  const m = await market()
  const list: Who[] = []
  const t = takerAddr(), d = deployerAddr()
  if (t) list.push({ label: 'taker', addr: t })
  if (d) list.push({ label: 'deployer', addr: d })
  list.push({ label: 'liquidator', addr: LIQUIDATOR }, { label: 'fund', addr: m.fund })
  return list
}
function addrOf(label: string, ps: Who[]): Address {
  const p = ps.find((x) => x.label === label)
  if (!p) die(`unknown --who ${label} (taker|deployer|liquidator|fund)`)
  return p.addr
}

type Pos = { yes: bigint; no: bigint; usdc: bigint; owed: bigint; debt: bigint; flagged: boolean; seizable: boolean; escrow: bigint; motionDebt: bigint; refund: bigint; motion: bigint }
async function pos(a: Address): Promise<Pos> {
  const m = await market()
  const [yes, no, usdc, owed, debt, flagged, seizable, e] = await Promise.all([
    read<bigint>(m.yes, ERC20, 'balanceOf', [a]), read<bigint>(m.no, ERC20, 'balanceOf', [a]),
    read<bigint>(m.usdc, ERC20, 'balanceOf', [a]), read<bigint>(m.cm, CM, 'owed', [a]),
    read<bigint>(m.cm, CM, 'fundingDebt', [a]), read<boolean>(m.cm, CM, 'claimable', [a]),
    read<boolean>(m.cm, CM, 'isSeizable', [a]),
    read<readonly [bigint, bigint, bigint, bigint]>(m.cm, CM, 'escrowOf', [a]),
  ])
  return { yes, no, usdc, owed, debt, flagged, seizable, escrow: e[0], motionDebt: e[1], refund: e[2], motion: e[3] }
}
async function state() {
  const m = await market()
  const [mark, carry, pending, id, confirmed, paused] = await Promise.all([
    read<bigint>(m.cm, CM, 'currentMark'), read<bigint>(m.cm, CM, 'currentCarryRate'),
    read<boolean>(m.cm, CM, 'motionPending'), read<bigint>(m.cm, CM, 'motionId'),
    read<boolean>(m.cm, CM, 'creditEventConfirmed'), read<boolean>(m.cm, CM, 'paused'),
  ])
  const outcome = Number(await read<number>(m.cm, CM, 'motionOutcome', [id]))
  return { mark, carry, pending, id, outcome, confirmed, paused }
}

async function status(): Promise<void> {
  const m = await market()
  const s = await state()
  console.log(`\n== ${SLUG} (${m.name}) ${m.active ? 'active' : 'INACTIVE'} — CreditMarket ${m.cm}, router ${m.router}`)
  console.log(`   chain time ${new Date(Number(await chainNow()) * 1000).toISOString()}`)
  console.log(`   mark ${pct(s.mark)}  carry ${pct(s.carry)}/yr  motion #${s.id} ${OUTCOME[s.outcome]}  pending=${s.pending}  confirmed=${s.confirmed}  paused=${s.paused}`)
  console.log('   who         Upbet     Downbet   USDC        owed        debt        flag seiz  escrow      motionDebt  refund      motion')
  for (const p of await parties()) {
    const x = await pos(p.addr)
    const f = (v: bigint) => formatUnits(v, 6).padEnd(11)
    console.log(`   ${p.label.padEnd(11)} ${f(x.yes).slice(0, 9)} ${f(x.no).slice(0, 9)} ${f(x.usdc)} ${f(x.owed)} ${f(x.debt)} ${String(x.flagged).padEnd(4)} ${String(x.seizable).padEnd(5)} ${f(x.escrow)} ${f(x.motionDebt)} ${f(x.refund)} #${x.motion}`)
  }
  if (BOT_HEALTH) {
    const h = await botHealth()
    console.log(`   liquidator-bot /health: dcYesHold=${JSON.stringify(h?.dcYesHold ?? '(unreadable)')}`)
  }
  console.log('')
}
async function botHealth(): Promise<{ dcYesHold?: string[] } | undefined> {
  try { return (await (await fetchRetry(`${BOT_HEALTH}/health`, undefined, 3)).json()) as { dcYesHold?: string[] } } catch { return undefined }
}

// ─── steps ───────────────────────────────────────────────────────────────────
type BookOrder = { maker: string; tokenIn: string; tokenOut: string; amountIn: string; minAmountOut: string }
async function upbetAsks(): Promise<BookOrder[]> {
  const m = await market()
  const book = (await (await fetchRetry(`${ORDER_BOOK}/orderbook?market=${SLUG}`)).json()) as { asks?: BookOrder[] }
  return (book.asks ?? []).filter((a) => a.tokenIn.toLowerCase() === m.yes.toLowerCase())
}

async function buyUpbet(): Promise<void> {
  const qtyArg = arg('qty') ?? die('buy-upbet needs --qty <Upbets>')
  const Q = BigInt(Math.round(Number(qtyArg) * 1e6))
  const m = await market()
  const taker = key('TEST_TAKER_PRIVATE_KEY')
  const deployer = key('DEPLOYER_PRIVATE_KEY')
  const mark = await read<bigint>(m.cm, CM, 'currentMark')
  // Bid one cent above the mark; the fill runs at the resting ask's (maker's) price.
  const bidPx = mark + CENT
  const before = await pos(taker.address)

  const asks = await upbetAsks()
  const covering = asks.filter((a) => BigInt(a.minAmountOut) * WAD <= bidPx * BigInt(a.amountIn))
    .reduce((s, a) => s + BigInt(a.amountIn), 0n)
  console.log(`taker ${taker.address} buys ${formatUnits(Q, 6)} Upbet at ≤ ${pct(bidPx)} (mark ${pct(mark)}); resting Upbet asks at or under that: ${formatUnits(covering, 6)}`)

  const offerFromDeployer = async () => {
    const mintNeed = Q
    await ensureAllowance(deployer, m.usdc, m.cm, mintNeed)
    await send(deployer, m.cm, CM, 'mint', [mintNeed])
    await ensureAllowance(deployer, m.yes, m.clob, Q)
    const ask: OrderInput = {
      maker: deployer.address, tokenIn: m.yes, tokenOut: m.usdc, amountIn: Q,
      minAmountOut: (Q * mark) / WAD, expiry: await expiryIn(3600), nonce: nextNonce(),
    }
    const res = await postOrder(ORDER_BOOK, toWire(ask, await signOrder({ privateKey: deployerKey() } as never, ask, baseSepolia.id, m.clob)))
    if (res.status >= 300) die(`deployer ask rejected: ${res.status} ${res.error}`)
    console.log(`  deployer minted ${formatUnits(Q, 6)} pairs and offers the Upbet at ${pct(mark)} (order ${res.orderId})`)
  }

  let offered = false
  if (covering < Q) { await offerFromDeployer(); offered = true }

  const amountIn = (Q * bidPx + WAD - 1n) / WAD
  await ensureAllowance(taker, m.usdc, m.clob, amountIn)
  const bid: OrderInput = {
    maker: taker.address, tokenIn: m.usdc, tokenOut: m.yes, amountIn, minAmountOut: Q,
    expiry: await expiryIn(3600), nonce: nextNonce(),
  }
  const res = await postOrder(ORDER_BOOK, toWire(bid, await signOrder({ privateKey: takerKey() } as never, bid, baseSepolia.id, m.clob)))
  if (res.status >= 300) die(`taker bid rejected: ${res.status} ${res.error}`)
  console.log(`  taker bid ${res.orderId} posted (up to ${usd(amountIn)}); waiting for the matching engine…`)

  const deadline = Date.now() + 4 * 60_000
  while (Date.now() < deadline) {
    await sleep(5000)
    const yes = await read<bigint>(m.yes, ERC20, 'balanceOf', [taker.address])
    if (yes >= before.yes + Q) break
    // A resting ask that won't fill (expired on chain, maker can't deliver) — fall back once.
    if (!offered && Date.now() > deadline - 3 * 60_000) {
      console.log('  not filled from the resting asks within 60s — deployer offers instead')
      await offerFromDeployer(); offered = true
    }
  }
  const after = await pos(taker.address)
  check(after.yes >= before.yes + Q, `taker Upbet ${formatUnits(before.yes, 6)} → ${formatUnits(after.yes, 6)} (+${formatUnits(Q, 6)})`)
  check(after.no === before.no, 'taker holds no new Downbet (a one-sided Upbet position)')
  await status()
}
const deployerKey = () => (process.env.DEPLOYER_PRIVATE_KEY!.startsWith('0x') ? process.env.DEPLOYER_PRIVATE_KEY! : `0x${process.env.DEPLOYER_PRIVATE_KEY}`) as Hex
const takerKey = () => (process.env.TEST_TAKER_PRIVATE_KEY!.startsWith('0x') ? process.env.TEST_TAKER_PRIVATE_KEY! : `0x${process.env.TEST_TAKER_PRIVATE_KEY}`) as Hex

async function openMotion(): Promise<void> {
  const m = await market()
  const s0 = await state()
  if (s0.pending) die('a motion is already open')
  const who = arg('as') === 'opener' ? key('MOTION_OPENER_PRIVATE_KEY') : key('DEPLOYER_PRIVATE_KEY')
  await send(who, m.router, ROUTER, 'openMotion')
  await verify('open', s0.id + 1n)
}
async function closeMotion(): Promise<void> {
  const m = await market()
  await send(key('DEPLOYER_PRIVATE_KEY'), m.router, ROUTER, 'setMotionPending', [false])
  await verify('closed')
}
async function confirm(): Promise<void> {
  const m = await market()
  const s0 = await state()
  if (!s0.pending) die('no open motion — the runbook always opens one first (confirming without one escrows nothing)')
  await send(key('DEPLOYER_PRIVATE_KEY'), m.router, ROUTER, 'confirmCreditEvent')
  await verify('confirmed')
}

async function crash(): Promise<void> {
  const m = await market()
  const taker = key('TEST_TAKER_PRIVATE_KEY').address
  const deployer = key('DEPLOYER_PRIVATE_KEY')
  // adminSetMark accrues at the old mark first; accrue now so owed() is what the new mark sees.
  await send(deployer, m.cm, CM, 'accrueFunding')
  const p = await pos(taker)
  if (p.yes === 0n) die('taker holds no Upbet')
  if (p.flagged) die('taker already flagged')
  const perUnit = (p.owed * WAD + p.yes - 1n) / p.yes
  const newMark = (perUnit * (10_000n + CRASH_MARGIN_BPS)) / 10_000n
  console.log(`taker owed ${usd(p.owed)} on ${formatUnits(p.yes, 6)} Upbet = ${pct(perUnit)} per Upbet → mark ${pct(newMark)}`)
  if (newMark === 0n || newMark >= WAD) die(`computed mark ${newMark} out of range`)
  await send(deployer, m.cm, CM, 'adminSetMark', [newMark])
  const after = await pos(taker)
  const mark = await read<bigint>(m.cm, CM, 'currentMark')
  check(mark === newMark, `mark is ${pct(mark)}`)
  check(after.seizable, 'taker Upbet is seizable (the keeper will flag it at its next run)')
  check(after.owed <= (after.yes * mark) / WAD, `normal-case claim: owed ${usd(after.owed)} ≤ mark × Q ${usd((after.yes * mark) / WAD)}`)
  for (const q of await parties()) {
    if (q.label === 'taker') continue
    const x = await pos(q.addr)
    check(!x.seizable, `${q.label} is not seizable`)
  }
  await status()
}
async function setMark(): Promise<void> {
  const p = arg('pct') ?? die('set-mark needs --pct <percent>')
  const w = BigInt(Math.round(Number(p) * 1e4)) * 10n ** 12n
  const m = await market()
  await send(key('DEPLOYER_PRIVATE_KEY'), m.cm, CM, 'adminSetMark', [w])
  check((await read<bigint>(m.cm, CM, 'currentMark')) === w, `mark is ${pct(w)}`)
  await status()
}

async function payCarry(): Promise<void> {
  const m = await market()
  const taker = key('TEST_TAKER_PRIVATE_KEY')
  const s = await state()
  const before = await pos(taker.address)
  await ensureAllowance(taker, m.usdc, m.cm, before.owed * 2n + 10n ** 6n)
  await send(taker, m.cm, CM, 'cure')
  const after = await pos(taker.address)
  console.log(`  paid ${usd(before.usdc - after.usdc)} (owed was ${usd(before.owed)})`)
  check(after.debt === 0n, 'taker recorded debt is 0 after Pay carry')
  check(!after.flagged, 'taker is not flagged')
  if (s.pending) check(after.refund > before.refund, `post-EDD carry paid is recorded as refundable: ${usd(before.refund)} → ${usd(after.refund)}`)
  await status()
}

async function settle(): Promise<void> {
  const m = await market()
  const ps = await parties()
  const label = arg('who') ?? die('settle needs --who taker|deployer|liquidator|fund')
  const a = addrOf(label, ps)
  const s = await state()
  const before = await pos(a)
  // Anyone may call settleFunding(addr); the deployer pays the gas.
  await send(key('DEPLOYER_PRIVATE_KEY'), m.cm, CM, 'settleFunding', [a])
  const after = await pos(a)
  const delta = after.usdc - before.usdc
  console.log(`  ${label}: USDC ${delta >= 0n ? '+' : ''}${usd(delta)}; escrow ${usd(before.escrow)} → ${usd(after.escrow)}; refund ${usd(before.refund)} → ${usd(after.refund)}`)
  if (s.pending && before.no > before.yes) check(after.escrow > before.escrow, `${label}: Downbet carry since the motion opened is escrowed (${usd(after.escrow)})`)
  if (!s.pending && !s.confirmed && s.outcome === 2 && before.escrow > 0n) {
    check(after.escrow === 0n && delta >= before.escrow, `${label}: DC No — escrow ${usd(before.escrow)} paid out`)
  }
  if (s.confirmed && before.refund > 0n) check(after.refund === 0n && delta >= before.refund, `${label}: DC Yes — refund ${usd(before.refund)} paid`)
  if (s.confirmed && before.escrow > 0n) check(after.escrow === 0n, `${label}: DC Yes — escrowed Downbet carry voided`)
  await status()
}

async function settleYes(): Promise<void> {
  const m = await market()
  const taker = key('TEST_TAKER_PRIVATE_KEY')
  const before = await pos(taker.address)
  if (before.yes === 0n) die('taker holds no Upbet')
  await send(taker, m.cm, CM, 'settleYES', [before.yes])
  const after = await pos(taker.address)
  const got = after.usdc - before.usdc
  console.log(`  taker redeemed ${formatUnits(before.yes, 6)} Upbet for ${usd(got)} (refund on record was ${usd(before.refund)})`)
  check(after.yes === 0n, 'taker Upbet burned')
  // $1 per Upbet, minus pre-EDD carry still owed, plus post-EDD carry the taker paid.
  check(got + before.owed >= before.yes + before.refund, `payout ${usd(got)} ≥ $1 × ${formatUnits(before.yes, 6)} − pre-EDD owed ${usd(before.owed)} + refund ${usd(before.refund)}`)
  check(after.refund === 0n, 'refund paid')
  await status()
}

async function verify(what: string, expectId?: bigint): Promise<void> {
  const m = await market()
  const s = await state()
  const taker = takerAddr()
  switch (what) {
    case 'open':
      check(s.pending, 'motionPending')
      check(s.outcome === 1, `motion #${s.id} outcome Open`)
      if (expectId !== undefined) check(s.id === expectId, `motion id ${s.id}`)
      check(!s.paused, 'market not paused (a motion blocks nothing)')
      break
    case 'closed':
      check(!s.pending, 'motion closed')
      check(s.outcome === 2, `motion #${s.id} outcome No`)
      check(!s.confirmed, 'no credit event')
      break
    case 'confirmed':
      check(s.confirmed, 'creditEventConfirmed')
      check(!s.pending, 'motion resolved')
      check(s.outcome === 3, `motion #${s.id} outcome Yes`)
      check(s.paused, 'market paused')
      break
    case 'flagged': {
      if (!taker) die('TEST_TAKER_PRIVATE_KEY or TEST_TAKER_ADDRESS not set')
      const p = await pos(taker)
      check(p.flagged || p.yes === 0n, 'taker Upbet flagged by the keeper (or already claimed)')
      break
    }
    case 'claimed': {
      if (!taker) die('TEST_TAKER_PRIVATE_KEY or TEST_TAKER_ADDRESS not set')
      const p = await pos(taker)
      const l = await pos(LIQUIDATOR)
      check(p.yes === 0n && !p.flagged, 'taker Upbet seized (balance 0, flag cleared)')
      check(p.no === 0n, 'taker Downbet untouched (it held none)')
      check(l.yes > 0n || l.usdc > 0n, 'liquidator received the Upbet (it may already be reselling it)')
      if (s.pending) check(l.refund > 0n, `liquidator's post-EDD share of the claim price is refundable: ${usd(l.refund)}`)
      const f = await pos(m.fund)
      check(f.refund === 0n, 'normal case: InsuranceFund paid nothing')
      break
    }
    case 'hold': {
      if (!BOT_HEALTH) die('BOT_HEALTH_URL not set')
      const h = await botHealth()
      const hold = h?.dcYesHold ?? []
      check(hold.includes(SLUG) || hold.includes('*'), `liquidator-bot dcYesHold ${JSON.stringify(hold)} covers ${SLUG}`)
      break
    }
    default:
      die(`verify what? open|closed|confirmed|flagged|claimed|hold (got ${what})`)
  }
  if (what !== 'hold') await status()
}

async function waitFor(): Promise<void> {
  const until = arg('until') ?? die('wait needs --until flagged|claimed')
  const timeoutMs = Number(arg('timeout-min') ?? '10') * 60_000
  const taker = takerAddr() ?? die('TEST_TAKER_PRIVATE_KEY or TEST_TAKER_ADDRESS not set')
  const start = Date.now()
  for (;;) {
    const p = await pos(taker)
    const done = until === 'flagged' ? p.flagged || p.yes === 0n : p.yes === 0n && !p.flagged
    if (done) break
    if (Date.now() - start > timeoutMs) die(`timed out waiting for "${until}"`)
    await sleep(5000)
  }
  await verify(until)
}

// ─── main ────────────────────────────────────────────────────────────────────
const steps: Record<string, () => Promise<void>> = {
  status, 'buy-upbet': buyUpbet, open: openMotion, close: closeMotion, confirm, crash,
  'set-mark': setMark, 'pay-carry': payCarry, settle, 'settle-yes': settleYes, wait: waitFor,
  verify: () => verify(process.argv[3] ?? ''),
}
const cmd = process.argv[2]
if (!cmd || !steps[cmd]) die(`usage: credit-event-rehearsal.ts <${Object.keys(steps).join('|')}>`)
steps[cmd]().catch((e) => { console.error(e?.shortMessage ?? e); process.exit(1) })
