# h-trap design

How the hook charges swaps, where the money goes, why, and what it measures to. Read sections
1 to 4 and 8 before changing any fee or split.

Code: [LFTrapHook.sol](../../src/h-trap/LFTrapHook.sol),
[TrapGuard.sol](../../src/h-trap/libraries/TrapGuard.sol),
[LFTrapModule.sol](../../src/h-trap/LFTrapModule.sol),
[LFBotRegistry.sol](../../src/h-trap/LFBotRegistry.sol),
[LFTrapLens.sol](../../src/h-trap/LFTrapLens.sol).
Every number below comes from the tests in [test/h-trap/](../../test/h-trap/), run on an
Ethereum mainnet fork against the live PoolManager.

## 1. The rule

A swap that gained on someone else's price move gives the gain back and pays as much again on
top: at least 1% when the detection module returns a verdict, at most 6% of the swap's value.

A sandwich bot gives back its whole gain and pays a fine on top, so it always loses. An honest
trader almost never meets the rule.

## 2. What a swap pays

Everything is charged in the swap's unspecified currency (the output for an exact-input swap,
the input for an exact-output swap), as the afterSwap return delta.

| Part | Amount | When |
|---|---|---|
| Base fee | 0.2% of the swap's unspecified amount; the owner may lower it per pool at any time, and may never raise it once the pool has traded | every swap |
| Give-back, this block or the next | whatever the swap got beyond the guard price (the guard) | the swap reverses an earlier move in its block, or in the block before |
| Give-back, two blocks later or more | the module's estimate of the sandwich's gain, at most 5% of the swap's value | the module caught a sandwich whose back leg is out of the guard's reach |
| Fine on top | as much as the give-back when that is over 1% of the swap's value, at most 6%; at least 1% with any module verdict | see left; a reversal one block later without a module verdict is fined only on what it gained within its own block |

The larger of the two give-backs is taken, never both. Definitions:

- **Block-open price.** The pool price before the block's first swap, stored in
  `blockOpen[pool]`. On Arbitrum chains (Robinhood Chain) the block is the L2 block, read from
  ArbSys.
- **Guard block.** The guard's block is `guardBlocks` chain blocks, fixed at deployment: 1 on
  Ethereum (12 s), 100 on Robinhood Chain (~12 s at ~0.12 s blocks). Everywhere below, "block"
  in the guard's sense means the guard block, so the guard covers about the same time on both
  chains. With one chain block per guard block a backrun on Robinhood Chain would only have to
  wait ~0.24 s.
- **Guard price.** A swap may not fill better than the block-open price of its block, nor, if
  the pool traded in the block just before, than that block's open price
  (`prevBlockOpen[pool]`); the tighter of the two counts. So a back leg can't wait one block to
  get away, and a dust swap put first in the next block doesn't reset it. A swap that goes with
  the move is never touched by the guard: the LP fee and its own price impact always keep it
  below both prices. Two blocks after the last trade the guard starts afresh.
- **Quotes.** A quote simulated with `eth_call` on the latest block runs with that block's
  number, while the real transaction lands in a later block. A call from address 0 (no real
  transaction has `tx.origin` 0) is priced as the next block's, so such a quote matches what the
  swap will pay.
- **Value of a swap.** The smaller of the swap's unspecified amount and the same swap at the
  block-open price. A windfall therefore never inflates a fine: 6% is 6% of the fair value.
- **Fine without a verdict.** It counts only the give-back against the swap's own block's open
  price. The part held back to the previous block's open price is never fined, but a gain
  within the swap's own block always is: a trade in the block before (even dust) can't switch
  the fine of a same-block sandwich off (SECURITY.md, issue 43).
- **Bounds.** An exact-input swap is never charged more than its output. An exact-output swap is
  never charged past int128; at absurd amounts the swapper's router limit stops it.

Examples from the tests:

| Situation | What the swap pays |
|---|---|
| Ordinary buy or sell, first in its block or with the move | the 0.2% base fee only |
| Sell in the same block after someone bought 0.3% of the pool (price moved ~0.6%) | exactly the block-open price, minus 0.2%; no fine |
| Sell in the same block after someone bought 10% of the pool (price moved ~21%) | the block-open price minus 6% minus 0.2% |
| Listed bot, cycle, oracle arbitrage | 0.2% + 1% |
| Sell in the next block after someone bought in this one | held to that block's open price, no fine on top (the give-back goes to the treasury) |
| Sandwich two blocks apart, the module estimates its gain at 2% | 2% give-back + 2% fine + 0.2% |

The worst case for an honest trader: someone moved the price sharply in their favour earlier in
the same block. They then get the block-open price minus up to 6.2%. One block later they get
the previous block's open price minus only the 0.2% base fee.
If that is beyond their slippage limit, the swap simply reverts and they lose only gas. That
window is about 12 to 24 seconds after a move, on Ethereum and, with the default guard block,
on Robinhood Chain.

## 3. Split of the penalty (give-back + fine)

| Case | LPs | Treasury |
|---|---|---|
| Sandwich (`Verdict.MevVictim`, `MevVictimToLp`) | 70% | 30% |
| Other MEV, or the guard alone in the swap's own block | 65% | 35% |
| Reversal one block later, no module verdict (give-back only, no fine) | 35% | 65% |

The LP column is the most the LPs get. Part of a pool's LP capital can have no weight (a
deposit of one token, the unbalanced part of a deposit, section 4): the LP share then reaches
the positions only in proportion `totalWeight / totalCapital`, and the rest goes to the
treasury. In a pool whose liquidity was added balanced (full range, or ranges centred on the
price) the two are equal and the LPs get the whole column.

"Other MEV" is a cycle, oracle arbitrage or a listed bot.

Nothing is paid to the sandwiched trader. A victim share is money a bot gets back by
sandwiching its own second wallet as the "victim", so the whole penalty goes to the LPs and
the treasury. The module still names the victim (`MevVictim`) or can't (`MevVictimToLp`: the
"victim" is a listed bot, or a 4337 bundler without a recipient in `hookData`); both are split
the same way.

**Reversal one block later.** When the guard is set by the previous block's open price and the
module gives no verdict, the swap is mostly an honest trader after someone else's move: it
gives the windfall back but pays no fine on top. 35% of that give-back goes to the LP stream and
65% to the treasury. With no fine, a bot without a module verdict that also holds liquidity
gets part of its give-back back as an LP; at 65% it would break even holding 1-4% of the pool's
capital for a day on large victims, at 35% it needs:

| Victim, % of pool | Slippage 0.5% | Slippage 3% |
|---|---|---|
| 1% | 89% | not reachable |
| 3% | 30% | 75% |
| 10% | 6.9% | 24% |
| 20% | 1.9% | 11% |

End to end (the bot holds the liquidity 25 hours, then withdraws): on a victim of 3% of the pool
the bot loses even with 50% of the LP capital; on a victim of 20% of the pool with a 0.5%
slippage limit it gains 0.0007 / 0.033 / 0.138 token0 holding 1% / 5% / 20% of the LP capital,
against +1.194 without the hook (limitation 15 in SECURITY.md).

Simulated honest flow with the Ethereum deployment's settings (`LFTrapFalsePositives.t.sol`:
50 wallets, random sides, sizes 0.05-3% of a 1000/1000 pool, module window 3, 6,000 swaps over
three seeds): with one swap a block ~30% of swaps give something back, ~0.9% pay a fine on top,
and penalties come to ~0.24% of all volume; with three swaps a block ~50%, ~14% and ~1.3%.

The base fee goes to the treasury in full. `hookData` (`abi.encode(recipient)`) only helps the
module tell a bundler's users apart; it doesn't change who is paid.

## 4. LP rewards: a 24 hour stream by capital x time

**Why not a donation.** A donation in Uniswap v4 goes to the liquidity at the current price. A
sandwich bot can place a narrow position exactly where its back leg ends and take back ~98% of
the donated LP share, ~70% of its own penalty. OpenZeppelin's `AntiSandwichHook` documentation
makes the same point: captured amounts must not be paid to in-range liquidity.

**How it works:**
- **Vesting.** Each penalty's LP share vests linearly, tracked per currency (`end0`, `end1`).
  A new amount moves the end to the amount-weighted average of the old end and now + 24 hours
  (`LP_STREAM`), so dust can't stretch a stream that is about to finish; but never sooner than
  now + 12 hours (`LP_STREAM_MIN`), so a penalty added to a large stream that ends soon still
  vests over at least half a day and a bot can't win it back with capital held for an hour.
- **Weight.** Vested rewards are shared by position weight `min(sqrt(paid0 * paid1), liquidityDelta)`,
  computed from the actual principal amounts of both tokens deposited. By AM-GM this equals
  `capital / (2 * sqrt(P*))` for any range centred on the market price (full-range and narrow
  positions get the exact same weight per dollar of capital), is `0` for one-sided or
  out-of-range adds, and cannot be inflated by manipulating the spot tick on an empty or gapped
  pool. On a withdrawal the weight leaves in proportion to the liquidity removed.
- **Capital.** Every add also records the deposit's capital in weight units,
  `(paid0 * sqrt(P) + paid1 / sqrt(P)) / 2` at the pool price of that add; a deposit of one
  token counts too. It is never below the weight (AM-GM) and equal to it for a deposit
  balanced at the price. A penalty's LP share, and the JIT fees clawed back, reach the stream
  only in proportion `totalWeight / totalCapital`; the rest goes to the treasury. Without it a
  bot's dust position (0.1% of the capital) took the whole LP share of a pool whose LPs
  deposited one-sided (SECURITY.md, issue 47). Capital is fixed when a position adds: moving
  the price later can't shrink other positions' capital. It leaves with the liquidity, like
  the weight.
- **Payout.** Rewards are paid when a position withdraws or collects fees
  (`liquidityDelta = 0`), through the afterRemoveLiquidity return delta, in the pool's tokens.
  Through PositionManager, whoever withdraws or collects for the NFT receives them.
- **Early exit.** A position that leaves or collects within `donateInterval` blocks after adding
  liquidity gives the rewards vested since that add back to the stream. Rewards earned before it
  are paid, so an LP topping up a long-held position loses nothing.
- **Collects inside the anti-JIT window.** There the position's fees are clawed back. A plain
  collect, or a withdrawal whose principal in a currency is below the fees accrued in it (a
  1-wei withdrawal, a position that ended one-sided), reverts with `CollectTooSoon(readyBlock)`
  until the window ends. Paying the fees out instead would let JIT liquidity collect them with
  a tiny withdrawal, and PositionManager rejects the alternative (a negative principal) with an
  opaque `SafeCastOverflow`. A balanced withdrawal goes through, its fees clawed back. The
  window is at most 7,200 blocks (default 50 on Ethereum and 5,000 on Robinhood Chain, ~10
  minutes on both).
- **No weight.** If no position has weight, an LP share goes to the treasury. When the last
  position with weight leaves, what is still vesting goes to the treasury too: nothing waits
  for the next position with weight.
- **Exit safety.** The reward bookkeeping runs in a self-call under try/catch with a 300k gas
  cap. A failure there cannot block a withdrawal of principal: a test corrupts the
  bookkeeping on purpose, the withdrawal goes through and `LpRewardFailed` is emitted.
- **Gas requirement.** A liquidity change must carry ~345k gas at the hook, otherwise it reverts
  with `NotEnoughGas`. This stops `eth_estimateGas` from settling on a gas limit at which the
  reward call silently fails.

**What it gives (tests):**

| Attempt to get a penalty back | Result |
|---|---|
| Narrow position where the back leg ends | 0 (a donation gave ~70% of the penalty back) |
| The same position held for 24 hours | 0: it was added out of range |
| As much capital as the whole pool, full range, held 24 hours | 50% of the LP share = 35% of the penalty, after doubling the pool's depth for a day |
| A latecomer with 10x the pool's capital, held 1 hour | at most 10/11 x 1/24 of the LP share |
| Exit within `donateInterval` | the reward goes back to the stream |
| Equal capital: +-1% around the price vs full range | the same reward per unit of capital (+-2%) |
| Dust (0.1% of the capital), the honest LPs deposited one-sided, added after the sandwich | 0, the LP share went to the treasury (before: all of it, the sandwich paid) |
| The same dust, added before the sandwich | its capital share, ~0.1% of the LP share |
| Dust added after the last position with weight left | 0, the rest of the stream went to the treasury |

## 5. Bot economics

Test setup:
- pool 1000/1000 full range at price 1, LP fee 0.05%, base fee 0.2%;
- the bot uses the largest front leg the victim's slippage limit lets through;
- profit in tokens, negative means a loss;
- "module verdict": the module recognises the sandwich (give-back, fine);
- "guard only": the module gives no verdict, the guard and its fine alone;
- "next block": front leg and victim in block N, back leg in N+1. The guard holds N+1 to
  block N's open price, so it ends exactly like the same-block sandwich
  (`test_fix_*_nextBlock_caughtByGuard`);
- the last column is the share of the pool's LP capital the bot would have to hold for the full
  24 hours to win its loss back through the LP share (same-block sandwich, guard only).

**Victim slippage 0.5%** (a common wallet default):

| Victim, % of pool | Victim's price move | No hook | Same block, module verdict | Same block, guard only | Next block | LP share to break even |
|---|---|---|---|---|---|---|
| 0.1% | 0.19% | +0.002 | -0.043 | -0.017 | -0.043 | not reachable |
| 0.3% | 0.59% | +0.013 | -0.043 | -0.017 | -0.043 | not reachable |
| 1% | 1.97% | +0.048 | -0.073 | -0.072 | -0.073 | not reachable |
| 3% | 5.80% | +0.152 | -0.170 | -0.167 | -0.170 | 83% |
| 10% | 18.1% | +0.546 | -0.177 | -0.168 | -0.177 | 37% |
| 20% | 33.2% | +1.194 | -0.186 | -0.169 | -0.186 | 19% |

**Victim slippage 3%:**

| Victim | Move | No hook | Same block, module verdict | Same block, guard only | Next block | LP share |
|---|---|---|---|---|---|---|
| 1% | 1.94% | +0.287 | -0.832 | -0.825 | -0.832 | not reachable |
| 3% | 5.73% | +0.910 | -1.228 | -1.206 | -1.228 | 90% |
| 10% | 17.9% | +3.271 | -1.280 | -1.230 | -1.280 | 43% |
| 20% | 32.9% | +7.133 | -1.351 | -1.255 | -1.351 | 23% |

**Victim slippage 10%** (common for small-cap tokens):

| Victim | Move | No hook | Same block, module verdict | Same block, guard only | Next block | LP share |
|---|---|---|---|---|---|---|
| 1% | 1.87% | +0.955 | -6.131 | -6.080 | -6.131 | not reachable |
| 3% | 5.52% | +3.024 | -6.219 | -6.146 | -6.219 | not reachable |
| 10% | 17.3% | +10.825 | -6.521 | -6.360 | -6.521 | 58% |
| 20% | 31.8% | +23.448 | -6.932 | -6.632 | -6.932 | 34% |

A back leg two blocks later or more is out of the guard's reach: only the module catches it,
with its gain estimate capped at 5% (SECURITY.md, limitation 1).

The bot loses in every cell. Its penalty goes 70% to the LPs and 30% to the treasury when the
module recognises the sandwich, 65/35 without a verdict. The protection is deterrence: a
rational bot simulates the attack, sees the loss and does not attack.

Reproduce: `forge test --match-contract LFTrapPenaltyTest --match-test test_econ -vv`.

## 6. Statistics

### On chain

| Read | Returns |
|---|---|
| `hook.poolStats(poolId)` | `sandwiches`, `guardOnly`, `otherMev`, `jitClawbacks`: penalty counts by kind |
| `hook.totals(poolId, currency)` | `guard`, `fines`, `toLps`, `lpPaid`, `toTreasury`: amounts in token units |
| `hook.lpStream(poolId)` | `pending0`, `pending1`, `last`, `end`: the LP stream as of its last update |
| `hook.treasuryOwed(currency)` | treasury balance waiting for withdrawal (whole hook) |
| `hook.baseFeePips(poolId)` | the pool's base fee |
| `lens.poolSummary(hook, poolKey)` | all of the above for a pool in one call, the stream as of now |
| `lens.lpRewardOf(hook, poolKey, owner, tickLower, tickUpper, salt)` | a position's LP reward if it collected now |

`LFTrapLens` holds no state; one deployment per chain serves any LFTrapHook. Deploy it with
`DeployLFTrapLens.s.sol`.

### Events

| Event | topic0 | Meaning |
|---|---|---|
| `Penalty(PoolId indexed pool, address indexed origin, Verdict verdict, Currency currency, uint256 guard, uint256 fine, uint256 lpShare, uint256 treasuryShare)` | `0x7e3514d5dc83afa1f1cd6516fb3a77bc7d7c402280c7bbedf47911b0d6993352` | every penalty. `verdict`: 0 guard only, 1 MEV (cycle, oracle arb, listed bot), 2 sandwich, 3 sandwich whose victim the module can't name (same split). Amounts in `currency`, base fee excluded |
| `LpRewardPaid(PoolId indexed pool, bytes32 indexed position, address indexed owner, bytes32 salt, uint256 amount0, uint256 amount1)` | `0x35e1c515b94c85be38fc22595be6e1979a9cd5a18f5192a9d54a33d8c53d6411` | LP reward paid. `owner` is the router or PositionManager; with PositionManager `salt` is the tokenId |
| `LpRewardForfeited(PoolId indexed pool, bytes32 indexed position, uint256 amount0, uint256 amount1)` | `0x7dd66571ea49fec680958da2fcbd30054c082af98cc3751cb563f020ff3e2589` | an early exit returned its reward to the stream |
| `JitFeesClawedBack(PoolId indexed pool, uint256 amount0, uint256 amount1)` | `0x421ccf9b0f29aedaf190d36c8a7d47806460d1671247e7c8b56da74fc1885a1f` | a JIT position's fees went to the LP stream |
| `TreasuryWithdrawn(Currency indexed currency, uint256 amount)` | `0x41fdd680478135993bc53fb2ffaf9560951b57ef62ff6badd02b61e018b4f17f` | treasury withdrawal (base fee + treasury share of penalties) |
| `LpRewardFailed(PoolId indexed pool, bytes32 indexed position)` | `0x66198f42647a5b33fdc2316ecc02698bd18442821d1ee00cfce2d64246f6c897` | the reward bookkeeping failed, the liquidity change went through. Never expected; alert on it |
| `ModuleFailed(PoolId indexed pool)` | `0x262125722fd426626aebb392157cd22eb6d4e135fcf1427ad75319b4520f1d0f` | the module didn't answer, the swap went through without a verdict. Alert on it |

### Deriving the public figures

- **Taken from MEV:** sum of `guard + fine` over `Penalty`, in USD at the time of each event.
- **To LPs:** sum of `lpShare` plus `JitFeesClawedBack` (both count only the part that reached
  the stream); paid out so far: sum of `LpRewardPaid`. `totals.toLps` is net of what was still
  vesting when the last position with weight left (moved to the treasury).
- **Treasury from penalties:** sum of `treasuryShare`. All treasury income: `TreasuryWithdrawn`
  plus `treasuryOwed`; the difference is the base fee, plus the JIT fees of capital without
  weight and any stream rest moved to the treasury.
- **Counts:** sandwiches (`verdict` 2 and 3), other MEV (1), guard only (0).

`verdict = 0` is not always a bot: it can be an honest trader who traded against a sharp move
earlier in the same block and gave the windfall back. `origin` is `tx.origin`, which for a 4337
bundler is the bundler, not the user.

## 7. Gas

Transaction gas of what users send, through the live Universal Router and PositionManager on an
Ethereum mainnet fork, in a pool that has traded for a while (the module's history full, the
statistics and stream storage already written). ERC-20 on both sides; a native ETH pool costs
less for both, the hook's part is the same. Reproduce:
`forge test --match-contract LFTrapGasTest -vv`.

| Operation | Pool without the hook | With the hook |
|---|---|---|
| Swap, first in its block | 116,735 | 212,225 |
| Swap, later in the same block | 122,355 | 221,628 |
| Swap that gives back a windfall (reversal one block later) | 116,594 | 300,578 |
| Sandwich back leg, caught | | 256,291 |
| Listed bot, fined | | 279,026-292,094 |
| Mint a new position | 266,735 | 426,130 |
| Collect fees with an LP reward | 120,623 | 204,040 |
| Collect fees, no reward | 120,623 | 118,500 |
| Burn a position | 126,252 | 164,182 |

Measured 2026-12-02, the contracts built with the IR pipeline (`via_ir`). An ordinary swap
costs ~95k gas more than in a plain pool: about 40k for the detection module, the rest for
the swap record, the block-open price, the treasury balance and the ERC-6909 claim. A new
position also writes its capital (~25k). The first penalty and the first payout in a pool
cost more (fresh statistics and stream storage, ~90k). The transaction's gas limit must leave the module its full budget
(`moduleGas * 64 / 63 + 40,000` at afterSwap, `NotEnoughGas` otherwise); gas estimation
finds it, only the gas used is paid.

At the gas prices of 2026-11-28 (Ethereum base fee ~0.06 gwei, the 90-day median; Robinhood
Chain 0.02 gwei, its floor) an ordinary swap with the hook costs ~0.000013 ETH on Ethereum and
~0.0000042 ETH on Robinhood Chain; the hook's extra ~95k gas ~0.000006 and ~0.000002 ETH.

## 8. Code map and invariants

Pool creation: `_beforeInitialize` lets a pool in only if it holds native ETH or one of the
quote tokens fixed at deployment (`isQuoteToken`), else `PoolNotAllowed`.

Swap path:
1. `_beforeSwap` records the guard block's open price, and the previous guard block's open
   price if the pool traded in that block.
2. `_afterSwap` calls the module (`_inspect`, STATICCALL), computes the guard (`_guard`,
   `TrapGuard`: the give-back, and the give-back against the swap's own block for the fine)
   and the charge (`_price`).
3. `_collect` books the charge: treasury, the LP stream (`_addLpReward`).
4. `_recordPenalty` writes the statistics and the `Penalty` event.

Liquidity path:
- `_afterAddLiquidity`: JIT clawback, then the `lpRewardsOnAdd` self-call (position capital
  and weight).
- `_afterRemoveLiquidity`: JIT clawback, then `lpRewardsOnExit` (accrual, payout, weight and
  capital reduction, forfeit on an early exit, the stream's rest to the treasury when the last
  weight leaves).
- `_lpPart`: the part of an LP share (penalty or JIT clawback) for the positions with weight,
  `totalWeight / totalCapital`; the rest goes to the treasury.

Invariants (tests guard each one):
1. The hook's ERC-6909 claims in each currency cover `treasuryOwed`, the stream and the
   vested rewards (`testFuzz_fix_claimsAccounting`).
2. `totalWeight[pool]` equals the sum of position weights and `totalCapital[pool]` the sum of
   position capital; a position's weight never exceeds its liquidity nor its capital, so the
   positions with weight get at most their share of the pool's capital
   (`test_fix_weightlessPool_*`, `test_fix_lastWeightedLpLeaves_streamToTreasury`).
3. A liquidity change never reverts because of rewards: the bookkeeping runs under try/catch.
   Only `NotEnoughGas` (too little gas) and `CollectTooSoon` (inside the anti-JIT window, at
   most 7,200 blocks) can stop it.
4. Penalty money is never donated to in-range liquidity (`LFTrapRecapture.t.sol`).
5. The fine on top is at most 6% of the swap's value. The give-back is at most the swap's gain
   over the guard price (guard) or 5% (module estimate).
8. A position never takes more than its own pool's LP rewards (`toLps - lpPaid`), whatever its
   reward account says (`test_lpPayout_cappedByOwnPoolRewards`).
6. The base fee is at most 0.2%, and once a pool has traded it only goes down.
7. A new LP stream amount never finishes vesting sooner than 12 hours.
8. An account the registry marks protected (router, aggregator, PositionManager) never gets a
   bot verdict; unprotecting takes 3 days to count.
9. The hook is ~2.7 KB under the 24 KB contract size limit (21,814 bytes), built with the IR
   pipeline (`via_ir` in foundry.toml; without it ~0.7 KB over). Robinhood Chain Mainnet allows
   96 KB, but the same code also deploys on Ethereum: keep it under 24 KB.
