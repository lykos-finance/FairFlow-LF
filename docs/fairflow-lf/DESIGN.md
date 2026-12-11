# Technical Design — FairFlow-LF (`FairFlowHook`)

Specification of swap fee pricing, MEV revenue allocation, LP reward streaming, empirical bot economics, gas benchmarks, telemetry, and core invariants for **FairFlow-LF** (`FairFlowHook`), developed by [lykos.finance](https://lykos.finance/) ([Telegram](https://t.me/LykosFinance) | [X](https://x.com/LykosFinance)). All empirical results are measured on an Ethereum mainnet fork against live Uniswap v4 `PoolManager`, `UniversalRouter`, `PositionManager`, and `V4Quoter` deployments.

Source contracts: [FairFlowHook.sol](../../src/fairflow-lf/FairFlowHook.sol), [FairFlowGuard.sol](../../src/fairflow-lf/libraries/FairFlowGuard.sol), [FairFlowBlock.sol](../../src/fairflow-lf/libraries/FairFlowBlock.sol), and [FairFlowLens.sol](../../src/fairflow-lf/FairFlowLens.sol).

## 1. Fee Architecture

`FairFlowHook` implements four deterministic, on-chain pricing rules within a single verified contract:

1. **Capped Base Fee (`0–0.2%`):** `baseFeePips(pool)` (`0.2%` default and immutable hard cap; strictly downward-only after a pool's first executed swap). Directed 100% to the immutable `treasury`.
2. **Same-Block Sandwich Guard (`FairFlowGuard`):** adapted from OpenZeppelin's `AntiSandwichHook`. Within a guard block, no swap may execute better than the pool's spot price prior to that block's opening swap (`blockOpen`). Surplus execution above `blockOpen` is captured without imposing any punitive surcharge below `blockOpen`.
3. **Per-Pool Anti-Sniper Launch Decay (`5% → 0%` over 10 minutes):** initialized independently for each pool on its first executed swap (`gross > 0`) by stamping `launchAt` inside the packed `BlockOpen` slot. The surcharge decays linearly from `5%` (`LAUNCH_FEE_MAX`) to `0%` over `LAUNCH_WINDOW` (10 minutes) and remains permanently `0%` thereafter. Passive liquidity additions and empty zero-liquidity swaps do not initiate the timer.
4. **Same-Block Anti-LVR Volatility Surge (`0% → 1%`):** when `guard == 0` and cumulative intra-block tick displacement `|tickAfter - openTick|` exceeds `50` ticks (~0.5%), a linear surcharge scales from `0%` up to `1%` (`SURGE_FEE_MAX`) at `450` ticks (~4.5%), resetting cleanly on the next block.

When both launch decay and volatility surge apply during a pool's opening 10-minute window, the hook assesses `dynamicFee = max(launchFee, surgeFee)` rather than stacking both surcharges.

## 2. Swap Pricing Specification

All charges are assessed in the swap's unspecified currency (output token for exact-input swaps; input token for exact-output swaps) via `afterSwapReturnDelta` and minted internally as ERC-6909 claims to the hook inside `PoolManager`.

| Component | Formula / Cap | Activation Condition |
|---|---|---|
| Base Fee | `baseFeePips(pool)` (`0–0.2%`; downward-only after first swap) applied to `min(gross, target)` for exact-in or `gross` for exact-out | Every executed swap |
| Same-Block Guard (`FairFlowGuard`) | `excess(gross, target, exactIn)` — execution surplus beyond `blockOpen` | Swap reverses an earlier price movement within the same guard block |
| Per-Pool Launch Decay | Linear `5% → 0%` of `min(gross, target)` over 10 minutes | Opening 10 minutes after each pool's first executed swap (`gross > 0`); permanently `0%` thereafter |
| Anti-LVR Volatility Surge | Linear `0% → 1%` of `min(gross, target)` across `50..450` ticks of `|tickAfter - openTick|` | `guard == 0` and intra-block tick displacement exceeds 50 ticks (~0.5%) |

### Key Implementation Properties

- **Single-Slot `BlockOpen` Checkpoint:** Packs `uint160 sqrtPriceX96`, `int24 openTick`, `uint40 blockNumber`, and `uint32 launchAt` into a single 256-bit storage slot, adding zero extra storage slots to the swap hot path.
- **Guard Block Resolution:** `FairFlowBlock.number(arbSys) / guardBlocks`, fixed at deployment (`1` chain block on Ethereum and `1` L2 block on Robinhood Chain, avoiding multi-block quote drift).
- **Exact-Input Safe Base Basis:** Assessing exact-input `base` on `min(gross, target)` guarantees that even after an extreme intra-block price spike, a reversing swap always receives at least `99.8%` of `blockOpen`.
- **Routing Neutrality:** Zero reliance on `tx.origin`, `tx.gasprice`, `hookData`, or external calls. Smart wallets, ERC-4337 bundlers, CoW/1inch/UniswapX batch solvers, and prepay routers execute with zero false positives.

### Representative Scenarios (Mature Pool, > 10 Minutes Post-First-Swap)

| Scenario | Effective Hook Assessment |
|---|---|
| Ordinary swap (`<= 0.5%` price impact), batch solver, or prepay router | `0.2%` base fee only (1:1 `V4Quoter` parity) |
| Large LVR arbitrage or momentum trade (`>= 4.5%` move in one block, single or split) | `0.2%` base fee + `1.0%` surge fee (65% LP / 35% treasury; 1:1 `V4Quoter` parity) |
| Same-block reversal after an earlier price move | Surplus above `blockOpen` + `0.2%` base fee (receives `99.8%` of `blockOpen`) |
| Brand-new pool at `t = 0 / 5 min / 10 min` from its first executed swap | `0.2%` base fee + `5.0% / 2.5% / 0%` launch surcharge (65% LP / 35% treasury; 1:1 `V4Quoter` parity) |

## 3. MEV Revenue Allocation (`guard + dynamicFee`)

- **Base Fee (`base`):** 100% credited to the immutable `treasury`.
- **Captured MEV (`guard + dynamicFee`):**
  - **65% (`LP_BPS = 6_500`)** allocated to the pool's 24-hour LP reward stream, scaled by the ratio of balanced LP capital (`totalWeight / totalCapital`).
  - **35% plus any unweighted capital remainder** credited to the immutable `treasury`.

In a balanced pool (full-range or price-centered positions), `totalWeight == totalCapital` and LPs receive the full 65% allocation. In pools containing one-sided or skewed liquidity, only balanced liquidity earns reward weight; the unweighted portion accrues to `treasury`, preventing a nominal balanced dust deposit from sweeping rewards generated by a one-sided pool (`test_weightlessPool_dustBotCannotCaptureUnweightedLpShare`).

## 4. Liquidity Provider Reward Stream (24-Hour Capital × Duration Vesting)

**Rationale Against Direct Donations.** Calling `PoolManager.donate` distributes captured MEV immediately to in-range liquidity at the active tick. A sandwich attacker can deploy a concentrated position around its back-leg tick and recapture the majority of its own captured surplus. Time-weighted capital streaming eliminates this recapture vector.

### Stream Mechanics

- **Linear Vesting (`LP_STREAM = 24 hours`, `LP_STREAM_MIN = 12 hours`):** Unvested balances (`pending0`/`end0`, `pending1`/`end1`) vest linearly into cumulative `rewardPerWeight0`/`rewardPerWeight1` accumulators (Q128). New inflows move `end` to the amount-weighted average of the existing `end` and `now + 24 hours`. For material inflows (`added * 10 >= pending`), `end` is floored at `now + 12 hours` so attackers cannot capture penalties via short-duration capital, whereas dust captures (`< 10%` of remaining unvested balance) cannot extend expiring streams (`test_streamMinFloor_dustCannotStretchExpiringStream`).
- **AM-GM Bounded Position Weight:** `weight = min(sqrt(paid0 * paid1), liquidityDelta)`, derived from actual deposited principal. Narrow centered ranges and full-range positions earn equal weight per unit of capital, one-sided or out-of-range deposits receive strictly `0` weight, and pre-initialized extreme ticks cannot inflate weight.
- **Capital Tracking:** Recorded at deposit time in weight units as `(paid0 * sqrt(P) + paid1 / sqrt(P)) / 2`, including one-sided positions. Both `weight` and `capital` scale down proportionally on liquidity removal.
- **Payout-Only Settlement:** Accrued rewards settle automatically on any withdrawal or fee collection (`liquidityDelta <= 0`) via strictly non-positive `afterRemoveLiquidityReturnDelta` values `(-paid0, -paid1)`. `PositionManager` credits them alongside standard Uniswap LP fees without reverting.
- **Non-Blocking Anti-JIT (`jitWindow`):** Exiting or collecting within `jitWindow` blocks of an add (`50` on Ethereum, `500` on Robinhood Chain) forfeits only MEV stream rewards vested since that add back into the pool stream (`LpRewardForfeited`). Previously accrued rewards, LP principal, and standard Uniswap LP fees always settle immediately.
- **Final Weighted Exit Flush:** When the last weighted position exits (`totalWeight == 0`), remaining unvested stream balances transfer to `treasury` so a subsequent dust LP cannot capture historical rewards.

## 5. Empirical Sandwich Bot Economics

Benchmark configuration (`FairFlowEconomics.t.sol`, Ethereum mainnet fork against live `PoolManager`, mature pool > 10 minutes post-first-swap):

- Full-range `1,000 / 1,000` pool at price `1.0`, static LP fee `0.05%`, hook base fee `0.2%`.
- Attacker selects the maximum front-run size permitted by the victim's slippage tolerance.
- Values denote net attacker profit/loss in `token0` (negative values indicate net loss).
- Evaluated for both **1-wallet (100% unwind)** and **2-wallet (98.8% partial unwind)** execution.

### Victim Slippage Tolerance: 0.5%

| Victim Size (% of Pool) | Hookless Pool | `FairFlowHook` (1-Wallet) | `FairFlowHook` (2-Wallet, 98.8%) |
|---|---|---|---|
| 0.1% | +0.002 | -0.015 | -0.015 |
| 0.3% | +0.012 | -0.013 | -0.012 |
| 1% | +0.047 | -0.013 | -0.012 |
| 3% | +0.151 | -0.017 | -0.016 |
| 10% | +0.546 | -0.018 | -0.012 |
| 20% | +1.194 | -0.020 | -0.005 |

### Victim Slippage Tolerance: 3.0%

| Victim Size (% of Pool) | Hookless Pool | `FairFlowHook` (1-Wallet) | `FairFlowHook` (2-Wallet, 98.8%) |
|---|---|---|---|
| 0.1% | +0.014 | -0.273 | -0.272 |
| 0.3% | +0.074 | -0.261 | -0.260 |
| 1% | +0.287 | -0.262 | -0.259 |
| 3% | +0.909 | -0.406 | -0.395 |
| 10% | +3.270 | -0.431 | -0.392 |
| 20% | +7.132 | -0.465 | -0.382 |

### Victim Slippage Tolerance: 10.0%

| Victim Size (% of Pool) | Hookless Pool | `FairFlowHook` (1-Wallet) | `FairFlowHook` (2-Wallet, 98.8%) |
|---|---|---|---|
| 0.1% | +0.047 | -2.947 | -2.944 |
| 0.3% | +0.247 | -2.966 | -2.961 |
| 1% | +0.955 | -3.179 | -3.166 |
| 3% | +3.024 | -3.610 | -3.574 |
| 10% | +10.825 | -3.817 | -3.695 |
| 20% | +23.447 | -4.097 | -3.839 |

Every tested attack configuration results in a net loss for the attacker. Reproduce via `forge test -j 1 --match-contract FairFlowEconomicsTest -vv`.

## 6. On-Chain Telemetry and Events

### View Functions

| Function | Return Values |
|---|---|
| `hook.poolStats(poolId)` | `guardHits`, `dynamicHits` |
| `hook.totals(poolId, currency)` | `uint256`: `guard`, `dynamicFees`, `toLps`, `lpPaid`, `toTreasury` (raw token units; excludes base fee) |
| `hook.lpStream(poolId)` | `pending0`, `pending1`, `last`, `end0`, `end1` |
| `hook.treasuryOwed(currency)` | Accrued treasury balance across all pools |
| `hook.baseFeePips(poolId)` | Active per-pool base fee (`0..2_000`) |
| `hook.currentLaunchFeePips(poolId)` | Active anti-sniper launch fee (`50_000` prior to first swap; decays to `0` over 10 minutes) |
| `lens.poolSummary(hook, poolKey)` | Aggregated snapshot of all fields above with vesting evaluated at `block.timestamp` |
| `lens.lpRewardOf(hook, poolKey, owner, tl, tu, salt)` | Position's currently claimable MEV rewards |

### Events

| Event Signature | `topic0` | Description |
|---|---|---|
| `MevCaptured(PoolId indexed pool, address indexed sender, Currency currency, uint256 guard, uint256 dynamicFee, uint256 lpShare, uint256 treasuryShare)` | `0x27481a3374f77bb6db00803fb281cee7d8909a7a9b1d626297b122f4beb9bb4b` | Emitted on every MEV capture (`guard + dynamicFee > 0`; excludes base fee) |
| `LpRewardPaid(PoolId indexed pool, bytes32 indexed position, address indexed owner, bytes32 salt, uint256 amount0, uint256 amount1)` | `0x35e1c515b94c85be38fc22595be6e1979a9cd5a18f5192a9d54a33d8c53d6411` | Emitted when vested MEV rewards settle via `afterRemoveLiquidityReturnDelta` |
| `LpRewardForfeited(PoolId indexed pool, bytes32 indexed position, uint256 amount0, uint256 amount1)` | `0x7dd66571ea49fec680958da2fcbd30054c082af98cc3751cb563f020ff3e2589` | Emitted when an early exit inside `jitWindow` returns newly vested MEV rewards to the stream |
| `PoolBaseFeeSet(PoolId indexed pool, uint24 feePips)` | `0x5b753eaf7438ed5e05c956935e54328fc2a0a61497bd9cc7383e4de3881fd2da` | Emitted when the owner configures or reduces a pool's base fee |
| `TreasuryWithdrawn(Currency indexed currency, uint256 amount)` | `0x41fdd680478135993bc53fb2ffaf9560951b57ef62ff6badd02b61e018b4f17f` | Emitted upon permissionless transfer of treasury claims to `treasury` |

## 7. Steady-State Gas Benchmarks

Transaction gas measured through live `UniversalRouter` and `PositionManager` contracts on an Ethereum mainnet fork (`ERC-20 / ERC-20`, mature pool > 10 minutes post-first-swap, standard Solc `0.8.30` optimizer without `via_ir`). Reproduce via `make gas`.

| Operation | Hookless Pool | `FairFlowHook` | Overhead |
|---|---|---|---|
| Universal Router swap — opening swap of block | 123,267 | 161,470 | +38,203 |
| Universal Router swap — subsequent swap in block | 118,077 | 152,112 | +34,035 |
| Universal Router swap — same-block guard capture | — | 194,061 | — |
| PositionManager — mint new position | 267,865 | 425,023 | +157,158 |
| PositionManager — collect fees (with MEV reward) | 79,537 | 239,625 | +160,088 |
| PositionManager — collect fees (no MEV reward) | 79,537 | 120,007 | +40,470 |
| PositionManager — burn position | 141,354 | 191,245 | +49,891 |

Ordinary swaps incur only **~34k–38k gas** over a hookless Uniswap v4 pool, with zero artificial gas-floor reverts.

## 8. Execution Flow and Core Invariants

### Swap Lifecycle

1. `_beforeSwap`: updates single-slot `blockOpen[pool]` (`sqrtPriceX96`, `openTick`, `blockNumber`) on the opening swap of each guard block while preserving `launchAt`.
2. `_afterSwap`: computes `SwapCharge(base, guard, dynamicFee)` via `_priceSwap` (`FairFlowGuard` plus `max(_launchFeePips, _surgeFeePips)`), stamps `launchAt` once per pool on its first executed swap (`gross != 0`), mints ERC-6909 claims, and updates `treasuryOwed`, `lpStream`, `poolStats`, and `uint256` `totals` via `_collect`.

### Liquidity Lifecycle

- `_afterAddLiquidity`: records `lastLiquidityAddBlock[pk]`, updates the pool stream, settles existing accrued rewards, and adds saturating `capital` and AM-GM `weight`. Returns `ZERO_DELTA`.
- `_afterRemoveLiquidity`: updates the pool stream, accrues position rewards, shrinks `weight` and `capital` on removal, forfeits newly vested rewards if inside `jitWindow`, burns ERC-6909 claims up to the pool-isolated `uint256` cap, flushes unvested stream balances to `treasury` if `totalWeight == 0`, and returns strictly non-positive `(-paid0, -paid1)`.

### System Invariants

1. Hook ERC-6909 claim balances always cover `treasuryOwed + (toLps - lpPaid)` (`testFuzz_claimsAccounting`).
2. `totalWeight[pool]` equals the sum of all position weights and `totalCapital[pool]` equals the sum of all position capitals, with `weight <= capital` and `weight <= liquidity`.
3. `afterRemoveLiquidityReturnDelta` is strictly non-positive; LP principal and Uniswap LP fees are never deducted or locked (`testFuzz_safety_lpAlwaysGetsPrincipalAndFees`).
4. LP payouts never exceed the pool's own `uint256` unpaid balance `toLps - lpPaid` (`test_poolIsolation_lpPayoutCappedByOwnPoolRewards`).
5. `baseFeePips(pool) <= 2_000` (0.2%) and is strictly non-increasing once `blockOpen[pool].launchAt != 0` (`test_poolBaseFee_onlyDownOnceTraded`).
6. Runtime bytecode of `FairFlowHook` is `16,315 B` (`8,261 B` below the EIP-170 24,576 B limit without `via_ir`; `test_hookBytecodeFarUnderEip170Limit`).
