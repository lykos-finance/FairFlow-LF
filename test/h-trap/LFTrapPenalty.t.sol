// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";
import {Vm} from "forge-std/Vm.sol";
import {stdStorage, StdStorage} from "forge-std/StdStorage.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/test/PoolSwapTest.sol";

import {LFTrapHook} from "../../src/h-trap/LFTrapHook.sol";
import {LFTrapLens} from "../../src/h-trap/LFTrapLens.sol";
import {ILFTrapModule} from "../../src/h-trap/interfaces/ILFTrapModule.sol";
import {ILFBotRegistry} from "../../src/h-trap/interfaces/ILFBotRegistry.sol";
import {LFTrapSafetyTest} from "./LFTrapSafety.t.sol";

/// @notice The penalty design of docs/h-trap/DESIGN.md against a real PoolManager: the
///         block-open guard, the fine (1%..6%), the 60/30/10 and 65/35 splits, the 24 h LP
///         reward stream by capital x time, and the public statistics. Pool: 1000/1000 full
///         range at price 1, LP fee 0.05%, base fee 0.2%. The numbers printed by the
///         economics tests are the ones quoted in the doc.
contract LFTrapPenaltyTest is LFTrapSafetyTest {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using stdStorage for StdStorage;

    address internal dave = makeAddr("dave");
    LFTrapLens internal lens;

    function _lens() internal returns (LFTrapLens) {
        if (address(lens) == address(0)) lens = new LFTrapLens();
        return lens;
    }

    // ================================================================ guard: what traders pay

    /// two buys in one block: the second didn't beat the block-open price, base fee only
    function test_guard_sameDirection_notCharged() public {
        _swap(alice, true, 1e19);
        Snap memory a = _snap(true);
        vm.getRecordedLogs();
        BalanceDelta d = _swap(bob, true, 1e19);
        (,, uint256 fee) = _diff(a, _snap(true));
        assertEq(_penaltyFee(address(hook)), 0, "no penalty");
        _assertFee(uint256(uint128(d.amount1())), fee, BASE, 0);
    }

    /// what a sell in the same block after `pump` of buying paid: (fee, out, penalty log)
    function _sellAfter(uint256 pump, uint256 sell)
        internal
        returns (uint256 fee, uint256 out, PenaltyLog memory p)
    {
        _swap(alice, true, pump);
        Snap memory a = _snap(false);
        vm.getRecordedLogs();
        BalanceDelta d = _swap(bob, false, sell);
        (,, fee) = _diff(a, _snap(false));
        out = uint256(uint128(d.amount0()));
        p = _penaltyLog(address(hook));
    }

    /// a sell after a ~0.6% move in the same block: held to the block-open price, no fine
    /// (the guard took less than 1%)
    function test_guard_reversalAfterSmallMove_onlyBackToBlockOpen() public {
        uint256 sell = 1e18;
        (uint256 fee, uint256 out, PenaltyLog memory p) = _sellAfter(3e18, sell);
        assertEq(uint8(p.verdict), 0, "no module verdict");
        assertGt(p.guard, 0, "a windfall was taken");
        assertEq(p.fine, 0, "under 1%: no fine");
        uint256 gross = out + fee;
        // price 1 at block open: the target is exactly the tokens sold
        assertEq(gross - p.guard, sell, "back to the block-open price");
        assertEq(fee - p.guard, gross * BASE / 1e6, "plus the base fee, nothing else");
    }

    /// a sell after a ~21% pump in the same block: back to the block-open price and a fine,
    /// capped at 6% of the swap
    function test_guard_reversalAfterBigMove_fineCappedAt6() public {
        uint256 sell = 1e19;
        (uint256 fee, uint256 out, PenaltyLog memory p) = _sellAfter(1e20, sell);
        uint256 gross = out + fee;
        assertEq(gross - p.guard, sell, "guard: back to the block-open price");
        assertGt(p.guard, p.fine, "the windfall was bigger than the cap");
        // the cap is on the block-open value of the swap (`sell` at price 1), not on the
        // inflated output: bob ends exactly 6% + the 0.2% base fee below the block-open price
        assertEq(p.fine, sell * 60_000 / 1e6, "fine = 6% of the block-open value");
        assertEq(out, sell - p.fine - gross * BASE / 1e6, "nothing else taken");
    }

    /// exact output after a move: the input is held to at least the block-open price
    function test_guard_exactOut_heldToBlockOpen() public {
        _swap(alice, true, 3e19);
        uint256 want = 1e18; // token0 out, paying token1
        vm.getRecordedLogs();
        BalanceDelta d = _swapKey(key, bob, false, int256(want), "");
        PenaltyLog memory p = _penaltyLog(address(hook));
        assertEq(uint256(uint128(d.amount0())), want, "got exactly what was asked");
        uint256 paid = uint256(uint128(-d.amount1()));
        assertGt(p.guard, 0);
        // at price 1 the block-open floor on the input is `want`
        assertGe(paid, want, "paid at least the block-open price");
    }

    /// the next block is still held to the previous block's open price (a back leg can't wait
    /// one block to get away), so reversing that block's move gives the gain back
    function test_guard_holdsTheNextBlock() public {
        _swap(alice, true, 3e19);
        _setArbBlock(START_BLOCK + 1);
        vm.getRecordedLogs();
        _swap(bob, false, 1e19);
        assertGt(_penaltyFee(address(hook)), 0, "the reversal gives back its gain");
    }

    /// two blocks later the guard starts from the new price
    function test_guard_resetsAfterTheNextBlock() public {
        _swap(alice, true, 3e19);
        _setArbBlock(START_BLOCK + 2);
        vm.getRecordedLogs();
        _swap(bob, false, 1e19);
        assertEq(_penaltyFee(address(hook)), 0, "nothing to take back");
    }

    /// a block in which the pool traded holds the one after it, whatever its own swaps did:
    /// continuing the previous block's move is never charged
    function test_guard_nextBlock_sameDirection_notCharged() public {
        _swap(alice, true, 3e19);
        _setArbBlock(START_BLOCK + 1);
        vm.getRecordedLogs();
        _swap(bob, true, 1e19);
        assertEq(_penaltyFee(address(hook)), 0, "goes with the move");
    }

    /// A quote simulated with eth_call on the latest block runs in that block's number; the
    /// real swap lands in the next. A call from address 0 (no real transaction has it) is
    /// priced as the next block's, so the quote matches what the swap will pay there.
    function test_guard_quoteFromAddressZero_pricedAsNextBlock() public {
        _swap(alice, true, 3e19); // block N
        _setArbBlock(START_BLOCK + 1);
        _swap(carol, true, 1e15); // block N+1 has a swap too
        // the quote, in N+1's number, from address 0: priced as N+2
        uint256 snap = vm.snapshotState();
        vm.prank(bob, address(0));
        BalanceDelta q = router.swap(
            key,
            SwapParams(false, -int256(1e19), TickMath.MAX_SQRT_PRICE - 1),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
        uint256 quoted = uint256(uint128(q.amount0()));
        vm.revertToState(snap);
        // the real swap in N+2
        _setArbBlock(START_BLOCK + 2);
        BalanceDelta e = _swap(bob, false, 1e19);
        assertEq(quoted, uint256(uint128(e.amount0())), "quote == execution");
    }

    /// buying and selling back in one block: the sell gets the block-open price, so the round
    /// trip loses its own price impact (honest traders don't do this; arbitrage bots do)
    function test_guard_ownRoundTripSameBlock() public {
        BalanceDelta d1 = _swap(alice, true, 1e19);
        vm.getRecordedLogs();
        _swap(alice, false, uint256(uint128(d1.amount1())));
        PenaltyLog memory p = _penaltyLog(address(hook));
        assertGt(p.guard, 0, "held to the block-open price");
        assertEq(uint8(p.verdict), 0, "the module calls it nothing");
    }

    // ================================================================ economics

    struct Econ {
        uint256 v;
        uint256 tol;
        uint256 movePpm;
        int256 noHook;
        int256 sameBlock1w;
        int256 sameBlockEvade;
        uint256 evadePenalty;
        int256 crossBlock;
    }

    /// @dev front+victim in block N, back leg (sells everything) in N+1 by `bw`
    function _runCross(uint256 f, uint256 v, address bw) internal returns (int256 profit0) {
        uint256 s = vm.snapshotState();
        uint256 got1 = _out1(_swapKey(key, bot, true, -int256(f), ""));
        _swapKey(key, alice, true, -int256(v), "");
        _setArbBlock(START_BLOCK + 1);
        BalanceDelta b = _swapKey(key, bw, false, -int256(got1), "");
        profit0 = int256(uint256(uint128(b.amount0()))) - int256(f);
        vm.revertToState(s);
    }

    function _move(uint256 f, uint256 v) internal returns (uint256 ppm) {
        uint256 s = vm.snapshotState();
        _swapKey(key, bot, true, -int256(f), "");
        (uint160 a,,,) = manager.getSlot0(key.toId());
        _swapKey(key, alice, true, -int256(v), "");
        (uint160 b,,,) = manager.getSlot0(key.toId());
        vm.revertToState(s);
        ppm = (uint256(a) - b) * 2e6 / a; // price move ~ 2x the sqrtPrice move
    }

    function _econ(uint256 v, uint256 tol) internal returns (Econ memory e) {
        e.v = v;
        e.tol = tol;
        uint256 fRef = _maxFront(refKey, v, tol);
        e.noHook = _run(refKey, bot, bot, fRef, v, 10_000).profit0;
        uint256 f = _maxFront(key, v, tol);
        e.movePpm = _move(f, v);
        e.sameBlock1w = _run(key, bot, bot, f, v, 10_000).profit0;
        PnL memory ev = _run(key, bot, carol, f, v, 9_880);
        e.sameBlockEvade = ev.profit0;
        e.evadePenalty = ev.penalty0;
        e.crossBlock = _runCross(f, v, bot);
    }

    function _print(Econ memory e) internal pure {
        console.log(
            "victim x1e-3 token0 | tol bps | victim move bps:", e.v / 1e15, e.tol, e.movePpm / 100
        );
        console.log(
            "  bot profit x1e-6: no hook | same block 1 wallet | same block 2 wallets 98.8% | cross block"
        );
        console.logInt(e.noHook / 1e12);
        console.logInt(e.sameBlock1w / 1e12);
        console.logInt(e.sameBlockEvade / 1e12);
        console.logInt(e.crossBlock / 1e12);
        // what share of the pool's LP capital the evader must hold for the whole 24 h stream
        // to get its loss back through the 65% LP share
        if (e.sameBlockEvade < 0 && e.evadePenalty != 0) {
            uint256 s = uint256(-e.sameBlockEvade) * 10_000 / (e.evadePenalty * 6_500 / 10_000);
            console.log(
                "  break-even LP capital share for the evader, bps:", s > 10_000 ? 10_000 : s
            );
        }
    }

    /// victim slippage 0.5% (a normal wallet default)
    function test_econ_tol50() public {
        _ref();
        uint256[6] memory vs = [uint256(1e18), 3e18, 10e18, 30e18, 100e18, 200e18];
        for (uint256 i; i < vs.length; i++) {
            Econ memory e = _econ(vs[i], 50);
            _print(e);
            assertLt(e.sameBlock1w, 0, "same block, one wallet: loses");
            assertLt(e.sameBlockEvade, 0, "same block, two wallets: loses");
            assertLt(e.crossBlock, 0, "cross block: the module's gain estimate + fine, loses");
        }
    }

    /// victim slippage 3%
    function test_econ_tol300() public {
        _ref();
        uint256[4] memory vs = [uint256(10e18), 30e18, 100e18, 200e18];
        for (uint256 i; i < vs.length; i++) {
            Econ memory e = _econ(vs[i], 300);
            _print(e);
            assertLt(e.sameBlock1w, 0, "same block, one wallet: loses");
            assertLt(e.sameBlockEvade, 0, "same block, two wallets: loses");
            assertLt(e.crossBlock, 0, "cross block: loses");
        }
    }

    /// victim slippage 10% (memecoin habit)
    function test_econ_tol1000() public {
        _ref();
        uint256[4] memory vs = [uint256(10e18), 30e18, 100e18, 200e18];
        for (uint256 i; i < vs.length; i++) {
            Econ memory e = _econ(vs[i], 1_000);
            _print(e);
            assertLt(e.sameBlock1w, 0, "same block, one wallet: loses");
            assertLt(e.sameBlockEvade, 0, "same block, two wallets: loses");
            assertLt(e.crossBlock, 0, "cross block: loses");
        }
    }

    // ================================================================ LP stream fairness

    function _addLp(address who, int24 lo, int24 hi, int256 liq, bytes32 salt)
        internal
        returns (uint256 capital)
    {
        _fundAll(who);
        vm.prank(who, who);
        BalanceDelta d = lpRouter.modifyLiquidity(key, ModifyLiquidityParams(lo, hi, liq, salt), "");
        // price 1: capital = token0 + token1 put in
        capital = uint256(uint128(-d.amount0())) + uint256(uint128(-d.amount1()));
    }

    function _collectOf(address who, int24 lo, int24 hi, bytes32 salt)
        internal
        returns (uint256 got)
    {
        vm.getRecordedLogs();
        vm.prank(who, who);
        lpRouter.modifyLiquidity(key, ModifyLiquidityParams(lo, hi, 0, salt), "");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (
                logs[i].emitter == address(hook)
                    && logs[i].topics[0] == LFTrapHook.LpRewardPaid.selector
            ) {
                (, uint256 a0, uint256 a1) = abi.decode(logs[i].data, (bytes32, uint256, uint256));
                got += a0 + a1;
            }
        }
    }

    /// same capital, full range vs a +-1% range centered on the price: the same reward. A
    /// donation would have given the narrow one ~100x more per unit of capital.
    function test_lpStream_capitalWeighted_narrowGetsNoEdge() public {
        int24 lo = TickMath.minUsableTick(10);
        int24 hi = TickMath.maxUsableTick(10);
        uint256 capFull = _addLp(carol, lo, hi, int256(LIQ), bytes32(uint256(1)));
        // +-100 ticks: L for the same capital is ~1/(1 - 1.0001^-50) ~= 200x
        int256 liqNarrow = int256(LIQ) * 1e4 / int256(1e4 - 9950); // ~ LIQ / 0.005
        uint256 capNarrow = _addLp(dave, -100, 100, liqNarrow, bytes32(uint256(2)));
        assertApproxEqRel(capNarrow, capFull, 0.01e18, "about the same capital");

        _list(bot, ILFBotRegistry.BotType.Mev);
        _swap(bot, true, 1e19);
        _setArbBlock(START_BLOCK + DONATE_INTERVAL);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 rFull = _collectOf(carol, lo, hi, bytes32(uint256(1)));
        uint256 rNarrow = _collectOf(dave, -100, 100, bytes32(uint256(2)));
        assertGt(rFull, 0);
        // reward per unit of capital within 2% of each other
        assertApproxEqRel(
            rNarrow * 1e18 / capNarrow, rFull * 1e18 / capFull, 0.02e18, "same per capital"
        );
    }

    /// a long-held position accrues rewards, its owner tops it up and collects right away
    /// (inside the anti-JIT window): only what vested since the top-up is forfeited
    function test_lpStream_topUpThenCollect_keepsEarlierRewards() public {
        int24 lo = TickMath.minUsableTick(10);
        int24 hi = TickMath.maxUsableTick(10);
        _addLp(carol, lo, hi, int256(LIQ), bytes32(uint256(1)));
        _list(bot, ILFBotRegistry.BotType.Mev);
        _swap(bot, true, 1e19);
        uint256 lpShare = _owed(true);
        _setArbBlock(START_BLOCK + DONATE_INTERVAL);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        // top up: settles carol's half of the stream, restarts her anti-JIT window
        vm.prank(carol, carol);
        lpRouter.modifyLiquidity(
            key, ModifyLiquidityParams(lo, hi, int256(LIQ), bytes32(uint256(1))), ""
        );
        // collect in the same block: inside the window
        uint256 got = _collectOf(carol, lo, hi, bytes32(uint256(1)));
        assertApproxEqRel(got, lpShare / 2, 0.001e18, "her half of a day of rewards is paid");
    }

    // ================================================================ anti-JIT window and PositionManager

    /// a collect inside the anti-JIT window (fees accrued, no principal coming out) reverts
    /// with CollectTooSoon naming the block it works from, not an opaque error; then it works
    function test_jitWindow_collectRevertsCollectTooSoon() public {
        int24 lo = TickMath.minUsableTick(10);
        int24 hi = TickMath.maxUsableTick(10);
        _addLp(carol, lo, hi, int256(LIQ), bytes32(uint256(1)));
        _swap(alice, true, 1e19); // fees accrue to carol's position
        uint256 ready = START_BLOCK + DONATE_INTERVAL;
        vm.prank(carol, carol);
        vm.expectRevert(_collectTooSoon(address(hook), ready));
        lpRouter.modifyLiquidity(key, ModifyLiquidityParams(lo, hi, 0, bytes32(uint256(1))), "");

        _setArbBlock(ready);
        uint256 b0 = t0.balanceOf(carol);
        vm.prank(carol, carol);
        lpRouter.modifyLiquidity(key, ModifyLiquidityParams(lo, hi, 0, bytes32(uint256(1))), "");
        assertGt(t0.balanceOf(carol), b0, "fees collected from the ready block");
    }

    /// a 1-wei withdrawal can't be used to collect a JIT position's fees inside the window
    function test_jitWindow_tinyWithdrawalCantCollectFees() public {
        int24 lo = TickMath.minUsableTick(10);
        int24 hi = TickMath.maxUsableTick(10);
        _addLp(carol, lo, hi, int256(LIQ * 100), bytes32(uint256(1)));
        _swap(alice, true, 1e19);
        vm.prank(carol, carol);
        vm.expectRevert(_collectTooSoon(address(hook), START_BLOCK + DONATE_INTERVAL));
        lpRouter.modifyLiquidity(key, ModifyLiquidityParams(lo, hi, -1, bytes32(uint256(1))), "");
        // the whole position can leave: its fees are clawed back, its principal comes out
        uint256 streamBefore = _owed(false) + _owed(true);
        vm.prank(carol, carol);
        lpRouter.modifyLiquidity(
            key, ModifyLiquidityParams(lo, hi, -int256(LIQ * 100), bytes32(uint256(1))), ""
        );
        assertGt(_owed(false) + _owed(true), streamBefore, "fees went to the LP stream");
    }

    // ================================================================ stream floor

    /// a penalty added to a large stream that ends in an hour still vests over at least 12 h
    function test_lpStream_newPenaltyVestsAtLeastHalfDay() public {
        _list(bot, ILFBotRegistry.BotType.Mev);
        _swap(bot, true, 1e20); // a large penalty in currency1
        vm.warp(vm.getBlockTimestamp() + 23 hours);
        _setArbBlock(START_BLOCK + 1);
        _swap(bot, true, 1e17); // a small one, 1 h before the large one finishes
        (,,,, uint64 end1) = hook.lpStream(key.toId());
        assertGe(end1, vm.getBlockTimestamp() + 12 hours, "at least 12 h for the new penalty");
        assertLe(end1, vm.getBlockTimestamp() + 12 hours + 1, "and not a full reset either");
    }

    // ================================================================ protected accounts

    /// the registry owner lists the swap router as a bot while it is protected: nobody pays
    /// for it. Unprotecting takes 3 days to count.
    function test_module_protectedRouterNeverMev() public {
        address[] memory list = new address[](1);
        list[0] = address(router);
        vm.startPrank(owner);
        registry.setProtected(list, true);
        registry.setBotTypes(list, ILFBotRegistry.BotType.Mev);
        vm.stopPrank();

        vm.getRecordedLogs();
        _swap(alice, true, 1e18);
        assertEq(_penaltyFee(address(hook)), 0, "a protected router is never a bot");

        vm.prank(owner);
        registry.setProtected(list, false);
        assertTrue(registry.isProtected(address(router)), "still protected for 3 days");
        _setArbBlock(START_BLOCK + 1);
        vm.getRecordedLogs();
        _swap(alice, true, 1e18);
        assertEq(_penaltyFee(address(hook)), 0, "still no fine during the delay");

        vm.warp(vm.getBlockTimestamp() + 3 days);
        assertFalse(registry.isProtected(address(router)));
        _setArbBlock(START_BLOCK + 2);
        vm.getRecordedLogs();
        _swap(alice, true, 1e18);
        assertGt(_penaltyFee(address(hook)), 0, "listed and no longer protected: fined");
    }

    // ================================================================ LP exits never blocked

    /// corrupt the reward bookkeeping on purpose (total weight 0 under a weighted position:
    /// the exit's weight update underflows). The withdrawal still goes through with the full
    /// principal; only the reward is skipped (LpRewardFailed).
    function test_lpExit_rewardBugNeverBlocksWithdrawal() public {
        int24 lo = TickMath.minUsableTick(10);
        int24 hi = TickMath.maxUsableTick(10);
        stdstore.target(address(hook))
            .sig("totalWeight(bytes32)")
            .with_key(PoolId.unwrap(key.toId()))
            .checked_write(uint256(0));
        assertEq(hook.totalWeight(key.toId()), 0);
        uint256 b0 = t0.balanceOf(address(this));
        _setArbBlock(START_BLOCK + DONATE_INTERVAL);
        vm.expectEmit(true, false, false, false, address(hook));
        emit LFTrapHook.LpRewardFailed(key.toId(), bytes32(0));
        lpRouter.modifyLiquidity(key, ModifyLiquidityParams(lo, hi, -int256(LIQ), 0), "");
        assertApproxEqAbs(t0.balanceOf(address(this)) - b0, 1e21, 1e3, "principal back");
    }

    // ================================================================ statistics

    function test_stats_countsTotalsAndLens() public {
        // 1. cross-block sandwich with a victim
        BalanceDelta front = _swap(bot, true, 1e19);
        _swap(alice, true, 1e19);
        _setArbBlock(START_BLOCK + 1);
        _swap(bot, false, uint256(uint128(front.amount1())));
        // 2. a reversal in the same block: guard only
        _setArbBlock(START_BLOCK + 2);
        _swap(alice, true, 3e19);
        _swap(bob, false, 1e19);
        // 3. a listed bot (new block, first swap): other MEV
        _setArbBlock(START_BLOCK + 3);
        _list(carol, ILFBotRegistry.BotType.Mev);
        _swap(carol, true, 1e18);

        (uint64 sandwiches, uint64 guardOnly, uint64 otherMev, uint64 jit) =
            hook.poolStats(key.toId());
        assertEq(sandwiches, 1, "sandwiches");
        assertEq(guardOnly, 1, "guard only");
        assertEq(otherMev, 1, "other MEV");
        assertEq(jit, 0, "JIT");

        // totals equal the sum of the Penalty events
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256[2] memory taken;
        for (uint256 i; i < logs.length; i++) {
            if (
                logs[i].emitter != address(hook)
                    || logs[i].topics[0] != LFTrapHook.Penalty.selector
            ) {
                continue;
            }
            PenaltyLog memory p = abi.decode(logs[i].data, (PenaltyLog));
            uint256 side = p.currency == _c(true) ? 1 : 0;
            taken[side] += p.guard + p.fine;
        }
        LFTrapLens.PoolSummary memory s = _lens().poolSummary(hook, key);
        assertEq(uint256(s.totals0.guard) + s.totals0.fines, taken[0], "token0 taken");
        assertEq(uint256(s.totals1.guard) + s.totals1.fines, taken[1], "token1 taken");
        assertEq(s.sandwiches, 1);
        assertGt(s.lpVesting0 + s.lpVesting1, 0, "LP rewards vesting");
        assertEq(
            uint256(s.totals0.guard) + s.totals0.fines,
            uint256(s.totals0.toLps) + s.totals0.toTreasury,
            "every token taken is split"
        );
    }

    // ================================================================ gas

    function test_gas_newPaths() public {
        int24 lo = TickMath.minUsableTick(10);
        int24 hi = TickMath.maxUsableTick(10);
        _swapKey(plainKey, alice, true, -int256(1e18), "");
        uint256 g = gasleft();
        _swapKey(plainKey, bob, true, -int256(1e18), "");
        console.log("swap, no hook                   :", g - gasleft());
        _setArbBlock(START_BLOCK + 1);
        g = gasleft();
        _swap(bob, true, 1e18);
        console.log("swap, trap, 1st in block        :", g - gasleft());
        g = gasleft();
        _swap(alice, true, 1e18);
        console.log("swap, trap, 2nd in block        :", g - gasleft());
        g = gasleft();
        _swap(carol, false, 1e17);
        console.log("swap, trap, held to block open  :", g - gasleft());
        _list(bot, ILFBotRegistry.BotType.Mev);
        g = gasleft();
        _swap(bot, true, 1e18);
        console.log("swap, trap, fined (listed bot)  :", g - gasleft());

        g = gasleft();
        _swap(bot, true, 1e18);
        console.log("swap, trap, fined, 2nd time     :", g - gasleft());

        _fundAll(dave);
        g = gasleft();
        vm.prank(dave, dave);
        lpRouter.modifyLiquidity(
            key, ModifyLiquidityParams(lo, hi, int256(LIQ), bytes32(uint256(5))), ""
        );
        console.log("add liquidity, new position     :", g - gasleft());
        _setArbBlock(START_BLOCK + 1 + DONATE_INTERVAL);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        vm.getRecordedLogs();
        g = gasleft();
        vm.prank(dave, dave);
        lpRouter.modifyLiquidity(key, ModifyLiquidityParams(lo, hi, 0, bytes32(uint256(5))), "");
        console.log("collect with LP reward, 1st     :", g - gasleft());
        _assertRewardPaid();
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        g = gasleft();
        vm.prank(dave, dave);
        lpRouter.modifyLiquidity(key, ModifyLiquidityParams(lo, hi, 0, bytes32(uint256(5))), "");
        console.log("collect with LP reward, again   :", g - gasleft());
        _assertRewardPaid();
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        g = gasleft();
        vm.prank(dave, dave);
        lpRouter.modifyLiquidity(
            key, ModifyLiquidityParams(lo, hi, -int256(LIQ), bytes32(uint256(5))), ""
        );
        console.log("remove liquidity with reward    :", g - gasleft());
        _assertRewardPaid();
    }

    /// @dev the last liquidity change paid an LP reward and the bookkeeping didn't fail
    function _assertRewardPaid() internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool paid;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(hook)) continue;
            assertTrue(
                logs[i].topics[0] != LFTrapHook.LpRewardFailed.selector, "reward call failed"
            );
            if (logs[i].topics[0] == LFTrapHook.LpRewardPaid.selector) paid = true;
        }
        assertTrue(paid, "LP reward paid");
    }
}
