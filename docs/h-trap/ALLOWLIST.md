# h-trap: Uniswap hook allowlist notes

Reviewer notes for the Uniswap v4 hook `LFTrapHook` by lykos.finance, for routing
compatibility (https://developers.uniswap.org/hook-allowlist).

| | |
|---|---|
| Chains | Ethereum mainnet (chain id 1); Robinhood Chain (chain id 4663) |
| Hook | `<HOOK_ADDRESS>`, source verified |
| Module (detection, read-only) | `<MODULE_ADDRESS>` |
| Bot registry | `<REGISTRY_ADDRESS>` |
| Pools | `<POOL_IDS>` |
| Source | [src/h-trap/](../../src/h-trap/) |
| Tests | [test/h-trap/](../../test/h-trap/), Foundry, run on a mainnet fork against the live PoolManager |
| Design and security | [DESIGN.md](DESIGN.md), [SECURITY.md](SECURITY.md) |

## What the hook does

An anti-MEV fee on swaps, an anti-JIT rule on liquidity, and a 24 hour reward stream for LPs.

- Every swap pays a base fee in its unspecified currency: 0.2% by default and at most. The owner
  can lower it per pool, and can't raise it once the pool has traded.
- A swap that gained on someone else's price move gives the gain back and pays a fine on top:
  - within a block, nothing fills better than the pool's price before the block's first swap;
  - a sandwich the detection module recognises across blocks gives back the module's estimate
    of its gain (at most 5% of the swap's value).
  - The fine is as much as that give-back, from 1% (any module verdict) to 6% of the swap's
    value. A reversal one block later without a module verdict (mostly an honest trader after
    someone else's move) pays no fine on that part: only the give-back. What a swap gained
    within its own block is fined in any case.
  - A "block" here is the guard block: `guardBlocks` chain blocks, 1 on Ethereum and 100 on
    Robinhood Chain (~12 s at its ~0.12 s blocks), so the guard covers about the same time on
    both chains.
- The penalty is split: a sandwich's 70% LPs, 30% treasury; other MEV and the guard alone
  65% LPs, 35% treasury. Nothing is paid to the sandwiched trader (a bot could sandwich its
  own second wallet to get it back). The give-back of a reversal one block later without a verdict is split 35%
  LPs, 65% treasury, so a bot that also holds liquidity can win back little of it as an LP.
  LP shares vest over 24 hours by capital x time and are paid when an LP
  withdraws or collects. The LP percentages are the most the LPs get: the part of a pool's
  LP capital without weight (a deposit of one token) has its part of the LP share go to the
  treasury.
- A position touched within `donateInterval` blocks after adding liquidity has its fees clawed
  back for the other LPs. Principal is never touched.

## Permissions

| Flag | Why |
|---|---|
| `beforeInitialize` | refuses a pool that holds neither native ETH nor one of the quote tokens fixed at deployment (`isQuoteToken`; on Ethereum WETH, USDT, USDC, XAUt, ARB, USDG): `PoolNotAllowed` |
| `beforeSwap` | records the pool price before the swap and, for the block's first swap, the block-open price (and the previous block's, if the pool traded in it) |
| `afterSwap` + `afterSwapReturnDelta` | runs detection, takes the base fee and any penalty from the unspecified currency |
| `afterAddLiquidity` + `afterAddLiquidityReturnDelta` | anti-JIT fee clawback on a re-add within the window; gives new in-range liquidity its reward weight |
| `afterRemoveLiquidity` + `afterRemoveLiquidityReturnDelta` | anti-JIT fee clawback; pays the position's LP rewards on a withdrawal or a fee collect |

Not used: `afterInitialize`, donate hooks, `beforeSwapReturnDelta`, dynamic LP fees. The pool's
own LP fee is a normal static fee tier.

## Swap behaviour

The charge is minted to the hook as an ERC-6909 claim in the PoolManager, so no tokens move
during the swap. `fee = base + giveBack + fine`, all in the unspecified currency:

| Swap | Unspecified currency | Effect on the swapper |
|---|---|---|
| Exact input (sell X) | output | receives `out - fee` |
| Exact output (buy X) | input | pays `in + fee` |

- `base = gross * baseFeePips(pool) / 1e6`, where `gross` is the unspecified amount before the
  hook fee.
- `giveBack` is 0 unless the swap filled better than the guard price: the block-open spot price
  and, if the pool traded in the block just before, that block's open price too (the tighter of
  the two). An exact input that got more out than its input converted at that price, or an exact
  output that paid less in. A swap that goes with the price move never does, because of the LP
  fee and its own price impact.
- `fine` is 0 without a module verdict and a give-back of at most 1% of the swap's value;
  without a verdict, only the give-back against the swap's own guard block's open price counts
  toward the fine.
- An exact input is never charged more than its output.

`hookData` is optional: `abi.encode(address recipient)` names the trader behind a bundler's
swap to the detection module; it doesn't change who is paid. Anything else is ignored.

## Quotes

The charge of an ordinary swap is deterministic: base fee only. That covers a swap from an
unlisted address that goes with the move, or comes two blocks after the last opposite move, and
doesn't close a sandwich or a cycle. It matches a V4Quoter simulation against the current state,
because the quoter runs the hook.

A simulation with `eth_call` on the latest block runs with that block's number, while the real
transaction lands in a later block. The guard reaches one block back, so the quote and the next
block's swap are held to the same price. A call from address 0 (no real transaction has
`tx.origin` 0) is priced exactly as the next block's; quoters should simulate from address 0 or
on the `pending` block.

A swap can pay more than its quote in four cases:
- it reverses a price move made earlier in its block or in the block before (guard), by a swap
  that landed after the quote was taken;
- it closes a sandwich the module recognises, within `window` blocks;
- it closes a cycle in the same transaction;
- the pool's optional Chainlink signal is on and the swap moves the price back toward the feeds
  past the threshold.

These depend on other swaps in the block, the bot list, the pool's recent swaps and other
swaps in the same transaction. In every case the swapper's slippage
limit bounds the result: past it the swap reverts.

## When a swap can revert

- `NotEnoughGas`: less than `moduleGas * 64 / 63 + 40,000` gas left in afterSwap (~345k with the
  default 300k module budget), so the module always gets its full budget. A normal
  `eth_estimateGas` covers it.
- An exact-output swap whose charge would exceed what an `int128` delta can carry; only
  reachable with absurd amounts, and the router's maximum input stops it first.
- Nothing else is added by the hook. A module that reverts, runs out of gas or answers
  malformed data means "no verdict" (`ModuleFailed` event); the swap goes through.

## Liquidity behaviour

- Principal is never charged. A position touched within `donateInterval` blocks after adding
  liquidity (default 50 blocks on Ethereum and 5,000 on Robinhood Chain, ~10 minutes on both;
  at most 7,200) has its
  positive `feesAccrued` clawed back; it also gives back the LP rewards vested since that add.
- The hook adds two reverts to liquidity changes, both temporary or fixed by the caller:
  - `NotEnoughGas`: a liquidity change must carry ~345k gas at the hook so the reward
    bookkeeping can't be skipped by a tight gas estimate;
  - `CollectTooSoon(readyBlock)`: inside that window, a plain fee collect, or a withdrawal whose
    principal in a currency is below the fees accrued in it (a tiny withdrawal, a position that
    ended one-sided), until `readyBlock`. Paying the fees out would let JIT liquidity collect
    them with a 1-wei withdrawal; clawing them back would leave PositionManager a negative
    principal, which it rejects with `SafeCastOverflow`. A balanced withdrawal goes through.
    OpenZeppelin's `LiquidityPenaltyHook` has the same constraint with PositionManager.
- LP rewards are paid in the afterRemoveLiquidity return delta (a negative hook delta), on a
  withdrawal or a fee collect (`liquidityDelta = 0`). PositionManager passes them on like fees.
- The reward bookkeeping runs in a self-call under try/catch: if it ever failed, the liquidity
  change still completes (`LpRewardFailed` event).

## Admin powers (all public, all with events)

| Role | Can | Cannot |
|---|---|---|
| Hook owner | lower a pool's base fee within 0..0.2% (raise it only before the pool's first swap); set the USD feed used for automatic treasury withdrawals (used 48 hours later) | exceed 0.2%; touch LP positions or principal; move LP or treasury balances; replace the module; pause swaps |
| Module owner | switch the Chainlink signal per pool, threshold 2%..20% (on: 48 hours later; off: at once); pause verdicts at once, resume them 48 hours after asking | change detection code; fine anyone by surprise |
| Registry owner / maintainer | classify addresses as Mev, Trading, Bundler or None (owner: Mev counts 6 hours later, the rest at once; maintainer: Mev or None only, Mev 1 hour later, not for protected addresses) | take funds; make a protected account (the Universal Router and PositionManager are protected at deployment) a bot: the module ignores such listings, and unprotecting takes 3 days to count |
| Anyone | `withdrawTreasury` to the fixed treasury address | change the treasury |

The module, treasury, anti-JIT window, module gas budget and guard block length are fixed at
deployment.

## Test coverage

`forge test` runs the suites below (run with `-j 1` against a public RPC, which rate-limits
parallel forks):

- `LFTrap.t.sol`: base fee, splits, sandwich detection, Chainlink signal, module failures, bot
  list, LP stream and anti-JIT.
- `LFTrapPenalty.t.sol`: the block-open guard, fines and caps, bot economics at 0.5/3/10%
  victim slippage, LP reward fairness, statistics, gas.
- `LFTrapSafety.t.sol`: LP principal fuzzing, module gas bounds, a gas-burning module.
- `LFTrapRegression.t.sol`: regressions for fixed issues, accounting fuzzing, known limitations.
- `LFTrapRecapture.t.sol`: a bot can't get its penalty back through the LP share.
- `LFTrapUniswapIntegration.t.sol`: the live PositionManager (mint, collect, burn, including
  `CollectTooSoon` inside the window) and the Universal Router with the V4Quoter (an ordinary
  swap executes exactly at its quote; a swap in a disturbed block reverts on its slippage
  limit).

Known limitations are listed in [SECURITY.md](SECURITY.md), section 4.
