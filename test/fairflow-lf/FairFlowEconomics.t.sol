// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {FullMath} from "v4-core/libraries/FullMath.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {ModifyLiquidityParams} from "v4-core/types/PoolOperation.sol";

import {FairFlowBaseTest} from "./FairFlow.t.sol";

/// @notice Sandwich bot economics and LP recapture resistance for FairFlow-LF.
contract FairFlowEconomicsTest is FairFlowBaseTest {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    function _out1(BalanceDelta d) internal pure returns (uint256) {
        return uint256(uint128(d.amount1()));
    }

    function _value0(PoolKey memory k, uint256 amt1) internal view returns (uint256) {
        (uint160 sp,,,) = manager.getSlot0(k.toId());
        return FullMath.mulDiv(FullMath.mulDiv(amt1, 1 << 96, sp), 1 << 96, sp);
    }

    function _quote(PoolKey memory k, uint256 v) internal returns (uint256 out) {
        uint256 s = vm.snapshotState();
        out = _out1(_swapKey(k, alice, true, -int256(v)));
        vm.revertToState(s);
    }

    function _victimOutAfter(PoolKey memory k, uint256 f, uint256 v) internal returns (uint256 o) {
        uint256 s = vm.snapshotState();
        _swapKey(k, bot, true, -int256(f));
        o = _out1(_swapKey(k, alice, true, -int256(v)));
        vm.revertToState(s);
    }

    function _maxFront(PoolKey memory k, uint256 v, uint256 tolBps) internal returns (uint256 lo) {
        uint256 minOut = _quote(k, v) * (10_000 - tolBps) / 10_000;
        uint256 hi = 400e18;
        for (uint256 i; i < 40 && hi - lo > 1e15; i++) {
            uint256 mid = (lo + hi) / 2;
            if (_victimOutAfter(k, mid, v) >= minOut) lo = mid;
            else hi = mid;
        }
    }

    function _runSandwich(
        PoolKey memory k,
        address frontWallet,
        address backWallet,
        uint256 f,
        uint256 v,
        uint256 sellBps
    ) internal returns (int256 profit0) {
        uint256 s = vm.snapshotState();
        uint256 got1 = _out1(_swapKey(k, frontWallet, true, -int256(f)));
        _swapKey(k, alice, true, -int256(v));
        uint256 sell = got1 * sellBps / 10_000;
        uint256 back0 = uint256(uint128(_swapKey(k, backWallet, false, -int256(sell)).amount0()));
        profit0 = int256(back0 + _value0(k, got1 - sell)) - int256(f);
        vm.revertToState(s);
    }

    function _checkTolerance(uint256 tolBps) internal {
        uint256[6] memory vs = [uint256(1e18), 3e18, 10e18, 30e18, 100e18, 200e18];
        for (uint256 i; i < vs.length; i++) {
            uint256 fPlain = _maxFront(plainKey, vs[i], tolBps);
            int256 plainPnl = _runSandwich(plainKey, bot, bot, fPlain, vs[i], 10_000);

            uint256 fHook = _maxFront(key, vs[i], tolBps);
            int256 oneWallet = _runSandwich(key, bot, bot, fHook, vs[i], 10_000);
            int256 twoWallets = _runSandwich(key, bot, carol, fHook, vs[i], 9_880);

            console.log("victim / tol bps:", vs[i] / 1e18, tolBps);
            console.logInt(plainPnl / 1e15);
            console.logInt(oneWallet / 1e15);
            console.logInt(twoWallets / 1e15);

            assertLt(oneWallet, 0, "1-wallet same-block sandwich loses money");
            assertLt(twoWallets, 0, "2-wallet same-block sandwich loses money");
        }
    }

    function test_econ_sandwichAlwaysLoses_tol50() public {
        _checkTolerance(50);
    }

    function test_econ_sandwichAlwaysLoses_tol300() public {
        _checkTolerance(300);
    }

    function test_econ_sandwichAlwaysLoses_tol1000() public {
        _checkTolerance(1_000);
    }

    // ================================================================ LP recapture resistance

    /// Narrow position placed where the back leg ends (out of range at add time) gets 0 rewards.
    function test_recapture_narrowOutOfRangePositionGetsNothing() public {
        uint256 wBefore = hook.totalWeight(key.toId());
        // Place narrow position slightly below current tick (out of range -> weight = 0)
        vm.prank(bot, bot);
        lpRouter.modifyLiquidity(
            key, ModifyLiquidityParams(-200, -100, int256(LIQ * 10), bytes32(uint256(1))), ""
        );
        assertEq(hook.totalWeight(key.toId()), wBefore, "out-of-range position adds zero weight");

        // Trigger sandwich capture
        _swap(bot, true, 5e19);
        _swap(alice, true, 5e19);
        _swap(bot, false, 4e19);

        _setBlock(START_BLOCK + JIT_WINDOW + 1);
        vm.warp(vm.getBlockTimestamp() + 1 days);

        vm.getRecordedLogs();
        vm.prank(bot, bot);
        lpRouter.modifyLiquidity(
            key, ModifyLiquidityParams(-200, -100, -int256(LIQ * 10), bytes32(uint256(1))), ""
        );
        (uint256 p0, uint256 p1) = _rewardPaidLast(address(hook));
        assertEq(p0 + p1, 0, "narrow out-of-range position recaptures zero");
    }

    /// Equal balanced capital gets the same weight per dollar in narrow +-1% vs full range.
    function test_recapture_narrowCenteredGetsNoEdgeOverFullRange() public {
        PoolKey memory k = _key(hook, 3000, 60);
        manager.initialize(k, TickMath.getSqrtPriceAtTick(0));

        // LP A: full range, ~1000/1000
        lpRouter.modifyLiquidity(
            k,
            ModifyLiquidityParams(
                TickMath.minUsableTick(60), TickMath.maxUsableTick(60), int256(LIQ), 0
            ),
            ""
        );
        uint256 wFull = hook.totalWeight(k.toId());

        // LP B: narrow [-120, +120] (~+-1.2%) with ~1000/1000 capital (L ~ 167x full-range L)
        uint256 b0Before = t0.balanceOf(bob);
        uint256 b1Before = t1.balanceOf(bob);
        vm.prank(bob, bob);
        lpRouter.modifyLiquidity(
            k, ModifyLiquidityParams(-120, 120, int256(LIQ * 167), bytes32(uint256(2))), ""
        );
        uint256 wNarrow = hook.totalWeight(k.toId()) - wFull;
        uint256 capNarrow = (b0Before - t0.balanceOf(bob)) + (b1Before - t1.balanceOf(bob));
        // Weight per unit of capital is identical (within 1%)
        assertApproxEqRel(wNarrow * 2, capNarrow, 0.01e18, "narrow weight == capital / 2");
        assertApproxEqRel(wFull * 2, LIQ * 2, 0.01e18, "full weight == capital / 2");
    }

    /// Pool isolation: one pool's LP rewards can never draw from another pool's or treasury's claims.
    function test_poolIsolation_lpPayoutCappedByOwnPoolRewards() public {
        PoolKey memory k2 = _key(hook, 3000, 60);
        _initAndFill(k2);

        // Large MEV capture in k2 only
        _swapKey(k2, alice, true, -int256(1e20));
        _swapKey(k2, bob, false, -int256(5e19));
        assertGt(hook.treasuryOwed(_c(false)), 0);

        _setBlock(START_BLOCK + JIT_WINDOW + 1);
        vm.warp(vm.getBlockTimestamp() + 1 days);

        // Collecting in `key` (which had zero MEV) pays strictly 0
        vm.getRecordedLogs();
        lpRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams(TickMath.minUsableTick(10), TickMath.maxUsableTick(10), 0, 0),
            ""
        );
        (uint256 p0, uint256 p1) = _rewardPaidLast(address(hook));
        assertEq(p0 + p1, 0, "pool without MEV pays zero");
    }
}
