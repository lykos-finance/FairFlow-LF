# Uniswap Hook Allowlist Specification — FairFlow-LF (`FairFlowHook`)

Technical review dossier for **FairFlow-LF** (`FairFlowHook`), a Uniswap v4 hook developed by [lykos.finance](https://lykos.finance/), prepared for Uniswap Routing Allowlist evaluation and `Uniswap/hooklist` registration.

- **Website:** https://lykos.finance/
- **Telegram:** https://t.me/LykosFinance
- **X:** https://x.com/LykosFinance

| Component | Robinhood Chain (Chain ID 4663) | Ethereum Mainnet (Chain ID 1) |
|---|---|---|
| Hook (`FairFlowHook`, flags `0x05c5`) | `0x82B7181201eFddE2a352ca5Cb5f802A2B674c5c5` — exact match verified ([Sourcify](https://repo.sourcify.dev/4663/0x82B7181201eFddE2a352ca5Cb5f802A2B674c5c5)) | Pending deployment |
| Lens (`FairFlowLens`, stateless read-only) | `0xc220090864b1AC465E0C49025BeB5EbfC6bB16f8` — exact match verified ([Sourcify](https://repo.sourcify.dev/4663/0xc220090864b1AC465E0C49025BeB5EbfC6bB16f8)) | Pending deployment |
| Active Pools | `ETH/USDG` (0.25%, tickSpacing 25): `0x92cc3a56b56e00b207b4f48e9016ee8ba172a3087ab9b2349ef09c9c07a359c5` ([Uniswap v4 Position #4479565](https://app.uniswap.org/positions/v4/robinhood/4479565)) | — |

Deployment manifest: [deployments/robinhood.json](../../deployments/robinhood.json) (Ethereum mainnet deployment manifest will be added at `deployments/ethereum.json` following initial Allowlist review).

| Reference | Location |
|---|---|
| Smart Contract Source | [src/fairflow-lf/](../../src/fairflow-lf/) (`FairFlowHook.sol` — `16,315 B` runtime, standard Solc `0.8.30`, zero `assembly`) |
| Test Suite | [test/fairflow-lf/](../../test/fairflow-lf/) — Foundry fork, economics, gas, fuzz, and live `PoolManager` / `PositionManager` / `UniversalRouter` / `V4Quoter` suites |
| Design & Security Specs | [DESIGN.md](DESIGN.md), [SECURITY.md](SECURITY.md) |
| License | [BUSL-1.1](../../LICENSE) (Additional Use Grant expressly permits Uniswap routing, quoting, indexing, auditing, and pool creation against official `FairFlow-LF` deployments; converts to MIT on `2030-12-11`; `FairFlowGuard.sol` remains MIT) |

## 1. Executive Summary

`FairFlowHook` is a single, self-contained, immutable Uniswap v4 hook with zero external detection modules, zero address blacklists, zero external oracles, zero `tx.origin` or `tx.gasprice` checks, zero batch-solver false positives, and zero liquidity withdrawal lockups:

- **Capped Base Fee (`0–0.2%`).** Every swap assesses `baseFeePips(pool)` in its unspecified currency (`0.2%` default and immutable cap) and credits the immutable `treasury`. The owner may configure the rate per pool prior to the first executed swap and may only lower it thereafter (`BaseFeeOnlyDown`).
- **Same-Block Sandwich Guard (`FairFlowGuard`).** Adapted from OpenZeppelin's `AntiSandwichHook`: within a single guard block (`guardBlocks = 1` on both Ethereum and Robinhood Chain), no swap executes better than the pool's opening spot price (`blockOpen`). Surplus execution above `blockOpen` is captured with no punitive surcharge below `blockOpen`.
- **Per-Pool Anti-Sniper Launch Decay (`5% → 0%` over 10 minutes).** Independently for each pool, the first executed swap (`gross > 0`) records `launchAt` in the packed `BlockOpen` slot, initiating a linear decay from `5%` to `0%` over 10 minutes and remaining permanently `0%` thereafter. Empty zero-liquidity swaps and liquidity additions do not trigger the timer, and no admin function can restart it.
- **Same-Block Anti-LVR Volatility Surge (`0% → 1%`).** When `guard == 0` and cumulative same-block tick displacement exceeds `50` ticks (~0.5%) from `openTick`, a linear surcharge ramps from `0%` up to `1%` (at `450` ticks, ~4.5%), resetting cleanly on the next block. When both launch decay and volatility surge apply, `max(launchFee, surgeFee)` is assessed.
- **65% LP / 35% Treasury Allocation with 24-Hour LP Stream.** Captured MEV (`guard + dynamicFee`) routes 65% to the pool's 24-hour LP reward stream (scaled by weighted LP share `totalWeight / totalCapital`; unweighted one-sided share accrues to `treasury`) and 35% to `treasury`. Rewards vest linearly by capital × duration (the 12-hour `LP_STREAM_MIN` floor triggers only on material additions `>= 10%` of the remaining stream, preventing dust-stretching) and settle automatically on fee collection or liquidity withdrawal through a strictly payout-only `afterRemoveLiquidityReturnDelta`.
- **Non-Blocking Anti-JIT.** Exiting or collecting within `jitWindow` blocks of an add (`50` on Ethereum, `500` on Robinhood Chain) forfeits only MEV stream rewards vested since that add back to the stream. LP principal and standard Uniswap LP fees are never reduced or delayed.

## 2. Hook Permissions (`0x05c5`)

| Permission Flag | Purpose |
|---|---|
| `beforeSwap` | Checkpoints single-slot `blockOpen[pool]` (`sqrtPriceX96`, `openTick`, `blockNumber`) on the opening swap of each guard block |
| `afterSwap` + `afterSwapReturnDelta` | Stamps per-pool `launchAt` once on the first executed swap (`gross != 0`); assesses base fee plus any same-block `FairFlowGuard` capture or deterministic `max(launchFee, surgeFee)` in the unspecified currency |
| `afterAddLiquidity` | Records position capital and balanced reward weight (`min(sqrt(paid0 * paid1), liquidityDelta)`); **cannot take tokens** (`afterAddLiquidityReturnDelta` is disabled) |
| `afterRemoveLiquidity` + `afterRemoveLiquidityReturnDelta` | **Payout-only:** returns strictly non-positive deltas `(-paid0, -paid1)` to deliver vested MEV rewards upon withdrawal or fee collection; never reduces LP principal or Uniswap LP fees |

Disabled flags: `beforeInitialize` (pools are completely permissionless), `afterInitialize`, `beforeAddLiquidity`, `beforeRemoveLiquidity`, `beforeDonate`, `afterDonate`, `beforeSwapReturnDelta`, `afterAddLiquidityReturnDelta`, and dynamic LP fees. Pools use standard Uniswap v4 static fee tiers.

## 3. Swap Execution & Routing Compatibility

All hook assessments are minted internally to the hook as ERC-6909 claims in `PoolManager`; zero external ERC-20 token transfers occur during swap execution. Total assessment `fee = base + guard + dynamicFee`, denominated in the unspecified currency:

| Swap Direction | Unspecified Currency | Net Effect on Swapper |
|---|---|---|
| Exact Input (sell X) | Output | Receives `out - fee` (bounded such that `fee <= out`) |
| Exact Output (buy X) | Input | Pays `in + fee` (bounded such that `in + fee <= type(int128).max`) |

- **No `tx.origin`, no `tx.gasprice`, and no transient-delta cycle penalties.** Smart contract wallets, ERC-4337 bundlers, EIP-7702 accounts, CoW/1inch/UniswapX batch solvers, and prepay routers execute identically to EOAs with zero false positives.
- **No external calls during swaps.** Swaps invoke only `PoolManager` (`getSlot0`, `mint`) and, on Arbitrum Orbit chains, the `ArbSys` precompile (`0x64`) with silent fallback to `block.number`. No oracles, external modules, or token transfers run on the swap path.
- **No custom `hookData`.** Standard Uniswap router calldata works natively; any `hookData` payload is ignored.
- **Low steady-state gas overhead.** Measured through the live `UniversalRouter` on an Ethereum mainnet fork: `+38,203` gas on a block-opening swap (`161,470` vs `123,267` hookless), `+34,035` gas on a subsequent same-block swap (`152,112` vs `118,077` hookless), and `194,061` gas on a same-block guard capture.

## 4. `V4Quoter` Determinism

Every swap assessment is a deterministic function of on-chain pool state (`slot0`, `blockOpen`, `block.timestamp`). On any mature pool (> 10 minutes post-first-swap), ordinary swaps (`<= 50` ticks, ~0.5% price impact) pay **only `baseFeePips`**. Even on a brand-new pool's opening swap (`5%` launch surcharge), a large momentum swap (`surgeFee`), or an intra-block reversal (`FairFlowGuard`), live `V4Quoter` simulations execute the exact same callbacks and match live `UniversalRouter` settlement **1:1** (`test_ur_ordinarySwap_matchesV4QuoterExactly`, `test_ur_nextBlockReversal_matchesQuoteExactly`, `test_ur_largeSurgeSwap_matchesV4QuoterExactly`, `test_ur_firstSwapOnNewPool_quotesExactLaunchFee`, `test_ur_sameBlockReversal_revertsOnSlippageLimit`). During a pool's opening 10-minute decay window, the launch fee strictly decreases every second, ensuring prior quotes never fail due to elapsed time.

Execution can diverge negatively from a stale quote only if another swap lands in the **same block** after the quote is taken and triggers `FairFlowGuard` or increases intra-block tick displacement above 50 ticks; in all cases, the router's slippage limit strictly bounds execution.

## 5. Reverts & Liquidity Provider Safety

- **Swaps:** the hook introduces **no custom reverts** on the swap path (no gas-floor checks, blacklists, pauses, or pool restrictions).
- **Liquidity Operations (`PositionManager` / Routers):** the hook introduces **no reverts** on `addLiquidity`, `removeLiquidity`, `collect`, or `burn`. Collecting fees or burning a one-sided position immediately after minting always succeeds without delay.
- **Principal & LP Fee Invariant:** because `afterAddLiquidityReturnDelta` is disabled and `afterRemoveLiquidityReturnDelta` returns exclusively `(-paid0, -paid1) <= 0`, the hook is structurally incapable of deducting from LP principal or Uniswap LP fees (`testFuzz_safety_lpAlwaysGetsPrincipalAndFees`).

## 6. Administrative Scope

| Role | Permitted Actions | Prohibited Actions |
|---|---|---|
| Hook Owner (`Ownable2Step`) | Configure `baseFeePips(pool)` within `0..0.2%` (`setPoolBaseFee`); strictly downward after the pool's first executed swap (`BaseFeeOnlyDown`) | Exceed `0.2%` or raise a pool's base fee post-launch; reset `launchAt`; alter launch, surge, or split constants; blacklist wallets or restrict pool creation; pause swaps or LP exits; upgrade logic; access LP principal, LP fees, LP rewards, or alter `treasury` |
| Any Caller | Invoke `withdrawTreasury(currency)` to transfer ERC-6909 treasury claims to the immutable `treasury` | Redirect funds away from `treasury` |

Immutable at deployment: `treasury`, `arbSys`, `jitWindow`, `guardBlocks`, `BASE_FEE_PIPS`, `LAUNCH_FEE_MAX`, `LAUNCH_WINDOW`, `SURGE_THRESHOLD`, `SURGE_SPAN`, `SURGE_FEE_MAX`, `LP_BPS`, `LP_STREAM`, and `LP_STREAM_MIN`.

## 7. Test Coverage

Executed with `forge test -j 1` on an Ethereum mainnet fork (and `FORK_ROBINHOOD=true` on a Robinhood Chain fork):

- `FairFlow.t.sol` (25 tests): base fee, `BaseFeeOnlyDown`, `FairFlowGuard` exact-in/exact-out, next-block zero false positives, L2 `guardBlocks`, per-pool first-swap anti-sniper `5% → 0%` launch decay (including empty-pool immunity and multi-pool independence), anti-LVR surge deadband / ramp / split resistance, batch-solver and prepay-router compatibility, dual-currency 24-hour LP vesting, 12-hour `LP_STREAM_MIN` + dust-griefing immunity, anti-JIT reward forfeiture, one-sided capital protection, native ETH pools, permissionless pair creation, `FairFlowLens`, and EIP-170 bytecode size verification.
- `FairFlowEconomics.t.sol` (6 tests): single-wallet and two-wallet (98.8% unwind) sandwich profitability across 0.5%, 3%, and 10% victim slippage (0.1%–20% pool depth), narrow/out-of-range LP recapture resistance, and cross-pool reward isolation.
- `FairFlowSafety.t.sol` (2 fuzz suites, 256 runs each): LP principal and pool fee non-regression fuzzing against a hookless reference pool across 6 range profiles (inside and outside `jitWindow`), and randomized multi-action ERC-6909 solvency fuzzing.
- `FairFlowUniswapIntegration.t.sol` (9 tests): live `PositionManager` (`mint`, `collect`, `burn`, including inside `jitWindow` and one-sided exits) and live `UniversalRouter` + `V4Quoter` (ordinary, next-block, same-block guard, large surge, and new-pool opening launch swaps).
- `FairFlowGas.t.sol` (1 suite): steady-state `UniversalRouter` and `PositionManager` gas comparison against a hookless pool.

Known limitations and operational trade-offs are detailed in [SECURITY.md](SECURITY.md), Section 3.
