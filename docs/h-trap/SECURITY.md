# h-trap security

Trust model, what the hook guarantees and how each guarantee is tested, the issues found and
fixed during development, and the limitations that remain. The fee rule itself is in
[DESIGN.md](DESIGN.md).

## 1. Contracts and roles

| Contract | Role | Holds funds |
|---|---|---|
| `LFTrapHook` | fees, swap history, LP reward stream, treasury balance | ERC-6909 claims in the PoolManager: treasury, LP rewards |
| `LFTrapModule` | bot detection; called by the hook with STATICCALL and a gas cap | no |
| `LFBotRegistry` | address -> bot type | no |
| `LFTrapLens` | read-only views | no |

Fixed at deployment (immutable): the module, the treasury, `arbSys`, `donateInterval` (anti-JIT
window, at most 7,200 blocks), `moduleGas` (50,000 to 2,000,000) and `guardBlocks` (chain
blocks per guard block, 1 to 1,000; 1 on Ethereum, 100 on Robinhood Chain) and the quote tokens
(a pool must hold native ETH or one of them; `config/<network>.toml`, `hook.quote_tokens`). A new module version
means a new hook. The module binds to one hook, once.

| Role | Can | Cannot |
|---|---|---|
| Hook owner (`Ownable2Step`) | set a pool's base fee in 0..0.2%, only downward once the pool has traded (`setPoolBaseFee`); set the Chainlink USD feed that triggers automatic treasury withdrawals (`setUsdFeed`; a new feed is used 48 hours later, turning it off counts right away) | raise any fee above 0.2%; touch LP principal or positions; move victim, LP or treasury balances; replace the module |
| Module owner | turn the Chainlink signal on per pool, threshold 2%..20% (`setFeeds`; any new setting counts 48 hours later, turning it off right away); pause all verdicts at once and resume them 48 hours after asking (`pauseVerdicts`, `resumeVerdicts`); bind the hook once (`bindHook`) | change detection code; take funds; fine anyone by surprise |
| Registry owner | classify any address (Mev, Trading, Bundler, None); a Mev listing counts 6 hours later, everything else right away; protect addresses (from the maintainer, and from any bot verdict); appoint the maintainer | take funds; make a protected account a bot (the module ignores the listing; unprotecting counts only after 3 days) |
| Registry maintainer (hot key) | list an address as Mev (counts after 1 hour) or unlist its own listings | set Trading or Bundler; touch protected addresses (routers, PositionManager); unlist a bot the owner listed |
| Anyone | `withdrawTreasury` (always to the fixed treasury) | send treasury funds elsewhere |

Recommended operations: the owners are multisigs; the maintainer is a separate hot key with a
monitored output; `ModuleFailed` and `LpRewardFailed` events raise alerts.

## 2. Guarantees

| Guarantee | Why it holds | Tests |
|---|---|---|
| LP principal can never be taken or locked by the hook | The hook's liquidity deltas only claw back positive fees of JIT positions and pay out rewards. The reward bookkeeping runs in a try/catch self-call. The only delay is `CollectTooSoon` inside the anti-JIT window (at most 7,200 blocks) for a collect or a withdrawal whose principal in a currency is below its fees. | `testFuzz_safety_lpAlwaysGetsPrincipal` (1,000 runs), `test_lpExit_rewardBugNeverBlocksWithdrawal`, `test_safety_donateIntervalCapped`, `test_pm_burnOneSidedInsideWindow_revertsUntilWindowEnds` |
| A broken or gas-hungry module can't stop swaps or LP exits | STATICCALL (no state changes, no PoolManager calls), fixed gas, any malformed answer means "no verdict" | `test_module_cannotBlockSwaps`, `test_safety_gasBurnerModule_lpExitAndSwapsWork` |
| The hook stays solvent | Claims in each currency cover treasury + vesting LP rewards + vested, uncollected rewards; rounding leaves at most dust in the hook's favour | `testFuzz_fix_claimsAccounting` (1,000 runs, with time passing and payouts) |
| Pools are isolated | a position is paid at most its own pool's LP rewards (`toLps - lpPaid`), never claims that belong to the treasury or another pool in the same currency | `test_lpPayout_cappedByOwnPoolRewards` |
| An ordinary swap pays only the base fee | The guard can't touch a swap that goes with the move, or one in a block after two blocks without the opposite move; the module needs a pattern | `test_guard_sameDirection_notCharged`, `test_guard_nextBlock_sameDirection_notCharged`, `test_plainSwap_baseFeeToTreasury`, `test_retailSmallFlip_notFalselyPenalizedAsSandwich` |
| An honest trader never loses more than the base fee plus 6% against the guard price, unless the module flags the swap (then at most 5% + 6%, limitation 6), and never more than their slippage limit | fines are capped at 6% of the swap's value, the module's estimate at 5%; the router's limit reverts anything worse | `test_guard_reversalAfterBigMove_fineCappedAt6`, `test_guard_reversalAfterSmallMove_onlyBackToBlockOpen`, `test_gainEstimateCap_5pct` |
| A sandwich loses money, whatever wallets it uses, with the back leg in the same block or the next | the guard holds both blocks to the first one's open price and the fine comes on top; two blocks later or more: the module's gain estimate plus the fine | `test_econ_tol50`, `test_econ_tol300`, `test_econ_tol1000`, `test_safety_sandwichEconomics_tol50`, `test_fix_*_nextBlock_caughtByGuard`, `test_fix_dustFirstInNextBlock_backLegStillCaught` |
| Nobody is fined by surprise | Mev listings by either registry key, new Chainlink settings and new USD feeds count only after a delay; a pause of verdicts counts at once, a resume after 48 hours | `test_registry_ownerMevDelayed_maintainerCantRemove`, `test_registry_maintainerMevDelayed`, `test_setFeeds_signalCountsAfterDelay`, `test_usdFeed_usedAfterDelay`, `test_module_pauseVerdicts` |
| A bot can't get its penalty back through the LP share | LP share streams by capital x time; narrow positions get no edge; early exits forfeit; the positions with weight get at most their share of the pool's capital, one-sided deposits included, the rest goes to the treasury | `LFTrapRecapture.t.sol`, `test_lpStream_capitalWeighted_narrowGetsNoEdge`, `test_fix_noRewardPotForLatecomers`, `test_fix_weightlessPool_*` |
| JIT liquidity earns nothing | fees of a position touched within `donateInterval` of an add are clawed back; rewards vest over time | `test_jitAttack_zeroCapitalUnlockSniping_clawedBack`, `test_jitAttack_plusOneCollectBypass_clawedBack`, `test_jitAround_penalizedSwap_inSameBlock_clawedBack` |

## 3. Issues found and fixed

| # | Issue | Fix | Tests |
|---|---|---|---|
| 1 | Zero-capital JIT inside one `unlock` took the accumulated LP donation | liquidity hooks with fee clawback; the donation itself was later replaced by the LP stream | `test_jitAttack_*` |
| 2 | A position timed for a scheduled donation took 98-99% of the LP pot | no pot: LP share streams by capital x time | `test_fix_noRewardPotForLatecomers` |
| 3 | A sandwich bot took back ~70% of its own penalty with a narrow position at the price its back leg ended at | LP share never donated to in-range liquidity | `test_recapture_narrowPositionAtBackLegEnd_getsNothing` |
| 4 | A flat 1% fine was below a sandwich's profit on victims from ~1% of the pool; some sandwiches the module didn't recognise paid nothing | block-open guard plus a fine on top; the module's gain estimate for sandwiches across blocks | `test_econ_*`, `test_fix_*_sameBlock_caughtByGuard` |
| 5 | The 6% fine cap was computed on the output including the windfall (7.3% instead of 6% below the block-open price) | fines are on the smaller of the swap's amount and its block-open value | `test_guard_reversalAfterBigMove_fineCappedAt6` |
| 6 | The first LP reward payout in a pool ran out of the bookkeeping gas cap and was silently skipped | cap raised to 300k, no temporary storage writes; a gas floor on liquidity changes | `test_gas_newPaths` |
| 7 | An LP topping up a long-held position and collecting soon after forfeited all earlier rewards | an early exit forfeits only rewards vested since the last add | `test_lpStream_topUpThenCollect_keepsEarlierRewards` |
| 8 | The module's multi-wallet sandwich check fined honest sellers and could be triggered on purpose | stricter matching of the two legs | `test_fix_strangerSellingAfterTwoBuys_notPenalized`, `test_fix_inducedPenaltyOnHonestSeller_fails`, `test_fix_twoWalletExactUnwind_caught` |
| 9 | A tiny swap between a trader's buy and sell made them a "sandwicher" and the attacker the "victim" | stricter victim criteria | `test_fix_tinySwapCannotPoisonRoundTrip` |
| 10 | In a batch, a 1-wei swap made the next user's swap a "cycle" | stricter cycle criteria | `test_fix_batchDustSwapDoesNotPoisonNextUser`, `test_fix_batchRealCycleStillCaught` |
| 11 | A malformed USD feed answer could revert chosen users' swaps | raw, gas-capped read; anything odd means "not now" | `test_fix_usdFeedMalformedAnswer_neverRevertsSwap` |
| 12 | A malformed Chainlink answer reverted the whole module, switching every signal off | raw, gas-capped feed reads in the module | `test_fix_moduleFeedMalformedAnswer_moduleKeepsWorking` |
| 13 | Feed decimals could overflow and disable the module for a pool | exponent bounds in `setFeeds`, overflow-safe sqrt-price comparison | `test_setFeeds_excessiveDecimals_reverts`, `test_chainlink_differentDecimals` |
| 14 | An automatic treasury withdrawal between a payer's `sync` and `settle` made them pay it | skipped while the currency is mid-settlement | `test_fix_autoWithdrawSkippedBetweenSyncAndSettle` |
| 15 | A failing treasury retried the withdrawal on every swap | cooldown after a failure | `test_autoWithdraw_cooldownAfterFailure` |
| 16 | The module could be replaced (front-run of the switch, lost feed settings) | the module is fixed for the hook's lifetime | `test_module_cannotBeReplaced` |
| 17 | A module making PoolManager calls could leave a delta and revert every swap | STATICCALL | `test_module_cannotBlockSwaps` |
| 18 | The module ran out of its 300k budget on a crafted swap history, letting a sandwich through at the base fee | each history record read once per inspection | `test_safety_moduleGas_worstRing_victimLast`, `test_safety_moduleGas_worstRing_withFeeds` |
| 19 | A 150k module budget in the scripts was too small once feeds were set | default 300k | `test_fix_moduleGasDefault_coversFeedsAndHookData` |
| 20 | `addedAt + donateInterval` could overflow and lock every position | `donateInterval` at most 1,000,000 blocks | `test_safety_hugeDonateInterval_rejected` |
| 21 | The maintainer hot key could list a router (fining all its users) or free owner-listed bots | protected accounts, 1 hour delay, owner listings out of reach | `test_fix_registryProtectedAccounts`, `test_registry_maintainerMevDelayed`, `test_safety_maintainerCantDelistOwnerMev` |
| 22 | Renouncing registry ownership left the maintainer in place forever | renounce removes the maintainer | `test_fix_registryRenounceRemovesMaintainer` |
| 23 | Victim shares were ERC-6909 claims ordinary wallets couldn't use | `claimVictim` paid out in one call; the victim share itself was removed later (issue 48) | removed with it |
| 24 | The Chainlink signal was on by default with a 0.5% threshold, fining 25-45% of ordinary swaps when feeds deviate by 1-2% | opt-in, default threshold 2%; the rule: above both feeds' deviation thresholds plus the pool fee | simulation [sim/oracle_fp.py](sim/oracle_fp.py) |
| 25 | `eth_estimateGas` could settle just below the module's gas check | 40k post-call reserve, explicit `NotEnoughGas` | `test_notEnoughGasForModule_reverts` |
| 26 | The owner could lower a pool's base fee and raise it again at any time | once a pool has traded, the fee only goes down | `test_poolBaseFee_onlyDownOnceTraded` |
| 27 | Pre-initializing or gapping a pool to an extreme tick let an attacker mint huge `L`-based weight for pennies | weight is `min(sqrt(paid0 * paid1), liquidityDelta)` from actual deposited principal (AM-GM bounded) | `test_fix_extremeTickPreInitCannotInflateWeight` |
| 28 | Dust penalties reset the 24 h stream's end timestamp for all remaining LP rewards (including across currencies) | per-currency `end0`/`end1`, moved to the amount-weighted average end | `test_fix_dustPenaltiesCannotStretchLpStream` |
| 29 | With the weighted end alone, a penalty added to a large stream ending in an hour vested in about an hour, so a bot could win it back with capital held briefly | a new amount never finishes vesting sooner than 12 h | `test_lpStream_newPenaltyVestsAtLeastHalfDay` |
| 30 | Inside the anti-JIT window, "collect fees" and burning a position that ended one-sided through PositionManager reverted with an opaque `SafeCastOverflow` | `CollectTooSoon(readyBlock)` from the hook; a balanced withdrawal still goes through; a 1-wei withdrawal can't collect JIT fees | `test_jitWindow_collectRevertsCollectTooSoon`, `test_jitWindow_tinyWithdrawalCantCollectFees`, `LFTrapUniswapIntegration.t.sol` |
| 31 | `donateInterval` up to 1,000,000 blocks (~139 days on Ethereum) would hold fee collects back for months after every add | at most 7,200 blocks | `test_safety_donateIntervalCapped` |
| 32 | The registry owner could list the Universal Router as a bot, fining everyone who swaps through it | protected accounts never get a bot verdict; unprotecting counts after 3 days; deployment protects the Universal Router and PositionManager | `test_module_protectedRouterNeverMev` |
| 33 | Pool creation by a script: pool and first liquidity in separate transactions let a free zero-liquidity swap move the price in between | create a pool and add its first liquidity in one transaction (`PositionManager.multicall`), as the Uniswap interface does | (deployment practice) |
| 34 | A treasury contract without a payable receive would strand the ETH-pool treasury share forever | the deploy script checks the treasury accepts ETH before deploying the hook | script `DeployLFTrapHook` |
| 35 | A sandwich with the back leg as the first swap of the next block, not recognised by the module, paid only the base fee: on Ethereum a top-of-block bundle at any builder, no control of two blocks needed | the guard also holds a block to the previous block's open price when the pool traded in it; a dust swap put first doesn't reset it | `test_fix_*_nextBlock_caughtByGuard`, `test_fix_dustFirstInNextBlock_backLegStillCaught`, `test_guard_holdsTheNextBlock` |
| 36 | A quote simulated with `eth_call` on the latest block ran in that block's number: after a block that moved the price, a reverse swap's quote showed a guard charge (7.5% worse than execution after a 2% move, 22% after a 10% move) the real swap, landing in a later block, didn't pay | the guard's two-block reach makes the quote and the next block's swap use the same reference; a call from address 0 is priced as the next block's | `test_guard_quoteFromAddressZero_pricedAsNextBlock` |
| 37 | A wrong sandwich verdict could cost an honest trader up to 30% (gain estimate) + 6% | the module's estimate is capped at 5% | `test_gainEstimateCap_5pct` |
| 38 | Instant owner levers: the registry owner fined any address at once, the module owner could switch the Chainlink signal on at a 0.1% threshold (fining 25-45% of ordinary swaps), the hook owner could swap the USD feed called inside every swap | the owner's Mev listing counts after 6 hours; Chainlink settings after 48 hours with a 2% minimum threshold; a new USD feed after 48 hours; turning things off counts right away | `test_registry_ownerMevDelayed_maintainerCantRemove`, `test_setFeeds_signalCountsAfterDelay`, `test_setFeeds_bounds`, `test_usdFeed_usedAfterDelay` |
| 39 | No emergency brake on an immutable hook: a module that started giving wrong verdicts could only be escaped by moving to a new hook | the module owner pauses verdicts at once; resuming counts 48 hours later; the guard and base fee keep working | `test_module_pauseVerdicts` |
| 40 | LP payouts were bounded only by the hook's whole balance in a currency, shared by all pools, the treasury and victims: a reward accounting error in one pool would have been paid out of the others | a position is paid at most its own pool's LP rewards (`toLps - lpPaid`) | `test_lpPayout_cappedByOwnPoolRewards` |
| 41 | A failed reward bookkeeping on an LP exit left the position's weight in the pool while the liquidity left, diluting every other LP forever | the failure path drops the exiting position's weight (saturating, it can't revert) | code review (the failure path is not reachable in tests) |
| 42 | With the guard's next-block reach, honest traders reversing someone else's move one block later paid the fine on top too (7.6-20.5% of simulated honest swaps in active pools). Dropping that fine alone would let a bot that also holds liquidity win its give-back back as an LP (break-even at 1-4% of the pool's capital on large victims) | a reversal one block later without a module verdict gives back its windfall only, split 35% LPs / 65% treasury (a bot-LP then needs 30-90% of the pool's capital on ordinary victims, limitation 15); same-block reversals and verdicts are unchanged | `test_nextBlockReversal_noFine_split35to65`, `test_sameBlockReversal_keepsFineAndLpShare`, `test_nextBlockReversal_withVerdict_fined`, `LFTrapFineFarming.t.sol` |

| 43 | A trade in the block before, in the front leg's direction and of any size (0.001 token in the test), made that block's open price the tighter target, so the swap counted as a next-block reversal: a same-block sandwich without a module verdict paid no fine on top (1.66 tokens of fine went to 0). The give-back stayed, so the bot still lost, but the deterrent was gone, and in an active pool the condition holds most of the time | without a verdict the fine counts the give-back against the swap's own guard block's open price; only the part from the block before is never fined. Such a swap keeps the 65/35 split | `test_fix_sameBlockFine_keptAfterTradeInBlockBefore`, `test_fix_twoWalletSandwich_fined` |
| 44 | On Robinhood Chain (~0.12 s blocks) the guard's reach of two blocks was ~0.24 s: a backrun or a back leg waited two blocks and kept its whole gain | the guard counts guard blocks of `guardBlocks` chain blocks (immutable; 1 on Ethereum, unchanged; 100 on Robinhood Chain, ~12 s, about one Ethereum block). The default anti-JIT window on Robinhood Chain went from 600 blocks (~71 s) to 5,000 (~10 minutes, as on Ethereum) | `test_guardBlocks_*` |
| 45 | A bot contract listed as Mev escaped its listing by sending its swap as a UserOperation through a public 4337 bundler listed as Bundler | a listing of the contract that calls the PoolManager counts under a bundler origin too (protected routers stay out of reach) | `test_fix_bundledSwapFromListedBotContract_fined`, `test_fix_bundledSwapThroughProtectedRouter_notFined`, `test_fix_bundledSwapFromUnlistedContract_notFined` |
| 46 | On Robinhood Chain the module looked back ~6 s while the guard reaches ~12-24 s: a sandwich the guard caught there got no verdict (no victim share, no fine on a back leg one guard block later) | the default module window on Robinhood Chain covers ~24 s, the guard's whole reach (config) | config `robinhood.toml` |
| 47 | The LP share was split by weight alone, and a deposit of one token has no weight. In a pool whose LPs deposited one-sided the LP share waited in the stream for the first position with weight: a bot's dust position (0.1% of the capital) added after its own sandwich took all of it, and the sandwich paid (+0.25 on a 1000/1000 pool, victim 10%, slippage 0.5%; -0.18 without the LP share). The same rest waited after the last position with weight left | every position records its capital (the deposit's value at the pool price, one-sided deposits too); an LP share and the JIT fees clawed back reach the stream only in proportion `totalWeight / totalCapital`, the rest goes to the treasury; nobody with weight: all of it; the last position with weight leaving moves the stream's rest to the treasury; the failure path of issue 41 drops the capital too | `test_fix_weightlessPool_lpShareToTreasury_dustAddedAfter`, `test_fix_weightlessPool_dustAddedBefore_getsItsCapitalShareOnly`, `test_fix_weightlessPool_jitClawbackToTreasury`, `test_fix_lastWeightedLpLeaves_streamToTreasury`, `test_fix_balancedPool_lpShareUnchanged`, `test_lpShare_toTreasuryWhileNoPositionHasWeight` |
| 48 | A sandwich paid 10% of its penalty to the victim the module named, and a bot can sandwich its own second wallet: it got that 10% back | no victim share: a sandwich's penalty goes 70% to the LPs, 30% to the treasury, whoever the module names | `test_sandwich_split70to30`, `test_module_namedVictimGetsNothing` |

## 4. Known limitations

1. **A sandwich two blocks apart or more that the module doesn't recognise.** The module
   doesn't recognise every sandwich pattern. The guard catches any sandwich whose back leg is in
   the same block or the next, whatever wallets it uses (`test_fix_*_sameBlock_caughtByGuard`,
   `test_fix_*_nextBlock_caughtByGuard`). With the back leg two blocks after the last swap or
   later only the module is left (`test_knownLimit_*_twoBlocksLater`), with the gain bounded by
   the victim's slippage and the bot holding the position for two blocks (~24 s on Ethereum) at
   its own price risk. The module's window is a deployment setting (`window_blocks` in the
   network config): a wider one also fines more honest traders, measured in
   `LFTrapFalsePositives.t.sol`.
2. **A bot that is also a large LP.** To win back its loss on victims of 10-20% of the pool, it
   must hold 19-58% of the pool's LP capital for the full 24 hours, with ordinary LP risk
   ([DESIGN.md](DESIGN.md), section 5).
3. **Cycles.** The module catches cycles within one transaction, not every one of them
   (`test_knownLimit_cycleWithHookedPoolFirst`). The guard still catches a reversal in the same
   pool and block.
4. **Shared position keys.** A vault adding liquidity for many depositors under one salt loses
   the position's fees to the anti-JIT clawback whenever anyone deposits shortly before a
   withdrawal (`test_knownLimit_sharedPositionClawback`). Integrators should use a salt per
   depositor. PositionManager NFTs are unaffected (salt = tokenId). Inside the anti-JIT window
   such a deposit also holds back the withdrawal of a position that ended one-sided
   (`CollectTooSoon`, limitation 9), and a depositor adding dust once per window can keep doing
   so: a salt per depositor avoids both.
5. **Relayers and solvers.** 4337 bundlers, relayers, paymasters and batch solvers (UniswapX
   fillers, CoW, 1inch Fusion resolvers) send many users' swaps from one `tx.origin`. They must
   be listed as Bundler in the registry, so one user's swap is never taken for another user's
   leg. A recipient in `hookData` lets the module tell their users apart (nobody is paid a
   victim share). The guard doesn't depend on `tx.origin`.
6. **A wrong module verdict costs more than a flat fee did.** A swap wrongly called a sandwich
   after a large move can lose up to 5% (gain estimate) plus 6% of its value; the swapper's
   slippage limit bounds it. The module owner can pause verdicts at once.
7. **Honest traders right after a move.** Someone can move the price sharply; honest swaps in
   the other direction then give the windfall back: in the same block they also pay up to 6%
   on top, in the next block only the windfall (no fine, issue 42). This includes ordinary
   flow: a seller in the block after a large buy gets the price from before that buy, not the
   better one the buy left. In a simulated active pool (50 traders, one swap a block, 1000/1000,
   the Ethereum deployment's settings; `LFTrapFalsePositives.t.sol`) ~30% of honest swaps gave
   something back, ~0.9% paid a fine on top, and penalties came to ~0.24% of all volume; with
   three swaps a block ~50%, ~14% and ~1.3%.
   The window is one to two blocks (12-24 s on Ethereum, a fraction of a second on Robinhood
   Chain). An LP moving the price to farm these charges loses money
   (`LFTrapFineFarming.t.sol`): its own move costs more than it can collect, and the next-block
   give-back doesn't go to LPs at all. On Robinhood Chain, with the default guard block of 100
   chain blocks, the window is the same 12-24 s: an honest trader who sells into a pump within
   the same ~12 s pays the fine like a same-block reversal on Ethereum (the quote shows it).
8. **Backruns within two blocks.** An arbitrage that restores the price in the same block or the
   next gets nothing and waits for the block after, so the pool price stays displaced up to two
   blocks longer than in a plain pool. Batches that net opposite orders through the pool in one
   block lose the netting for the same reason.
9. **Collects inside the anti-JIT window.** For up to `donateInterval` blocks after an add, a
   fee collect, or a withdrawal whose principal in a currency is below its fees, reverts with
   `CollectTooSoon(readyBlock)` (through PositionManager too). Interfaces should show the ready
   block. A balanced withdrawal is never held back.
10. **Who can create a pool with the hook.** Anyone, but the pool must hold native ETH or one of
   the quote tokens fixed at deployment (on Ethereum WETH, USDT, USDC, XAUt, ARB, USDG);
   `beforeInitialize` reverts with `PoolNotAllowed` otherwise. The other token can be anything,
   so the treasury can still receive an odd token's base fee and penalties. A token that
   reverts on transfer only blocks the withdrawal of its own treasury balance: during a swap
   the hook takes ERC-6909 claims and moves no tokens. Penalties and fees apply the same way in
   every pool; the hook holds no pool-specific privileges.
11. **Quotes.** The charge depends on earlier swaps in this block and the one before, on the
    module's verdict (`tx.origin`, the bot list, recent history, legs in the same transaction,
    optional Chainlink) and on the pool's base fee. A quote from address 0 is priced as the
    next block's and matches execution in it (with `guardBlocks` above 1, the next chain block,
    usually the same guard block); a quote from a user address on the latest block
    can still differ when the two blocks before both traded (it also sees the older block's
    open price). A swap that is penalised pays more than its quote and is bounded by its
    slippage limit ([ALLOWLIST.md](ALLOWLIST.md)).
12. **LP economics.** The trader pays the 0.2% base fee to the treasury on top of the pool's LP
    fee; LPs earn the LP fee plus the penalty stream. If deterrence works and bots stay away, the
    stream is small and an LP earns less than in a plain pool whose LP fee were 0.2% higher.
    This is the owner's choice, kept as designed.
13. **The LP stream's 12 hour floor.** When a small amount arrives while the stream is about to
    end, the whole remaining amount is spread over at least 12 hours again: LP payouts of the
    remainder are delayed, and a latecomer shares a slightly larger part of it. The remainder
    is small by then (it vests linearly).
14. **A latecomer shares the stream.** Rewards not vested yet are shared by every position in
    the pool, including one added after the penalty that funded them. To take a large part it
    has to bring a large part of the pool's capital and hold it while the stream vests (at
    least 12 hours), with ordinary LP risk.
15. **A whale victim and a bot that is also an LP, one block apart.** A reversal one block later
    without a verdict pays no fine, and 35% of its give-back goes to the LP stream. A bot that
    gets no module verdict (back leg in the next block) and holds liquidity wins that part back:
    on a victim trading 20% of the pool with a 0.5% slippage limit it gains 0.0007 / 0.033 / 0.138 token0 holding 1% / 5% / 20% of the LP capital for a
    day, against +1.194 without the hook. On victims up to ~3% of the pool it loses even with
    half the LP capital. Break-even shares: [DESIGN.md](DESIGN.md), section 3.
16. **Capital without weight earns no LP share.** A deposit of one token (a single-sided
    launch, a range away from the price) and the unbalanced part of a deposit have no weight.
    Their part of every LP share goes to the treasury, not to them and not to the other LPs
    (issue 47). LPs who want the penalty stream deposit both tokens around the price.
