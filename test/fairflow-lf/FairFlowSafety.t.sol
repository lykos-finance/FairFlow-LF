// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import {TickMath} from "v4-core/libraries/TickMath.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {ModifyLiquidityParams} from "v4-core/types/PoolOperation.sol";

import {FairFlowBaseTest} from "./FairFlow.t.sol";

/// @notice Fuzz safety invariants for FairFlow-LF:
///         1. LP principal and pool LP fees are never taken or locked under any sequence.
///         2. ERC-6909 claims held by the hook always cover treasury + LP stream + owed rewards.
contract FairFlowSafetyTest is FairFlowBaseTest {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    struct FuzzCase {
        int24 lo;
        int24 hi;
        uint256 liq;
        uint256 s1;
        uint256 s2;
        bool zfo1;
        bool insideWindow;
        uint256 warpBy;
    }

    /// @notice Fuzz: LP adds across 6 representative ranges (full, wide, medium, narrow,
    ///         out-of-range below, out-of-range above), arbitrary swaps happen, LP exits inside
    ///         or outside jitWindow — withdrawal never reverts and LP always gets >= principal + fees.
    function testFuzz_safety_lpAlwaysGetsPrincipalAndFees(
        uint8 rawRange,
        uint96 rawLiq,
        uint96 rawSwap1,
        uint96 rawSwap2,
        bool zfo1,
        bool exitInsideWindow,
        uint32 dt
    ) public {
        (int24 lo, int24 hi) = _range(rawRange % 6);
        FuzzCase memory f = FuzzCase({
            lo: lo,
            hi: hi,
            liq: bound(rawLiq, 1e15, 1e21),
            s1: bound(rawSwap1, 1e15, 5e19),
            s2: bound(rawSwap2, 1e15, 5e19),
            zfo1: zfo1,
            insideWindow: exitInsideWindow,
            warpBy: bound(dt, 0, 2 days)
        });

        // Compare hooked pool against identical actions on hookless plainKey
        uint256 snap = vm.snapshotState();
        (uint256 plainOut0, uint256 plainOut1) = _addSwapRemove(plainKey, f);
        vm.revertToState(snap);

        (uint256 hookOut0, uint256 hookOut1) = _addSwapRemove(key, f);

        assertGe(hookOut0 + 2, plainOut0, "hook never takes token0 principal or pool fees");
        assertGe(hookOut1 + 2, plainOut1, "hook never takes token1 principal or pool fees");
    }

    function _range(uint8 idx) internal pure returns (int24 lo, int24 hi) {
        if (idx == 0) return (TickMath.minUsableTick(10), TickMath.maxUsableTick(10));
        if (idx == 1) return (-6000, 6000);
        if (idx == 2) return (-600, 600);
        if (idx == 3) return (-50, 50);
        if (idx == 4) return (-1200, -200);
        return (200, 1200);
    }

    function _addSwapRemove(PoolKey memory k, FuzzCase memory f)
        internal
        returns (uint256 out0, uint256 out1)
    {
        bytes32 salt = bytes32(uint256(0xabc));
        vm.prank(bob, bob);
        lpRouter.modifyLiquidity(k, ModifyLiquidityParams(f.lo, f.hi, int256(f.liq), salt), "");

        _swapKey(k, alice, f.zfo1, -int256(f.s1));
        _swapKey(k, carol, !f.zfo1, -int256(f.s2));

        if (!f.insideWindow) _setBlock(START_BLOCK + JIT_WINDOW + 1);
        vm.warp(vm.getBlockTimestamp() + f.warpBy);

        uint256 b0 = t0.balanceOf(bob);
        uint256 b1 = t1.balanceOf(bob);
        vm.prank(bob, bob);
        lpRouter.modifyLiquidity(k, ModifyLiquidityParams(f.lo, f.hi, -int256(f.liq), salt), "");
        out0 = t0.balanceOf(bob) - b0;
        out1 = t1.balanceOf(bob) - b1;
    }

    /// @notice Fuzz: hook ERC-6909 claim balance always >= treasuryOwed + pool unpaid LP rewards.
    function testFuzz_claimsAccounting(uint256 seed) public {
        int24 lo = TickMath.minUsableTick(10);
        int24 hi = TickMath.maxUsableTick(10);
        uint256 blk = START_BLOCK;
        uint256 bobLiq;

        for (uint256 step; step < 12; step++) {
            uint256 r = uint256(keccak256(abi.encode(seed, step)));
            uint256 action = r % 6;
            if (action == 0) {
                blk += (r >> 8) % 3;
                _setBlock(blk);
                vm.warp(vm.getBlockTimestamp() + ((r >> 16) % 6 hours));
                _swap(alice, (r >> 32) & 1 == 0, bound(r >> 40, 1e16, 3e19));
            } else if (action == 1) {
                // Reverse inside same block to trigger guard
                _swap(carol, (r >> 32) & 1 == 0, bound(r >> 40, 1e16, 3e19));
            } else if (action == 2) {
                // Large momentum swap triggering anti-LVR surge fee
                _swap(bot, (r >> 32) & 1 == 0, bound(r >> 40, 2e19, 8e19));
            } else if (action == 3) {
                uint256 addL = bound(r >> 40, 1e18, 5e20);
                vm.prank(bob, bob);
                lpRouter.modifyLiquidity(
                    key, ModifyLiquidityParams(lo, hi, int256(addL), bytes32(uint256(7))), ""
                );
                bobLiq += addL;
            } else if (action == 4 && bobLiq != 0) {
                uint256 remL = bound(r >> 40, 1, bobLiq);
                if ((r >> 32) & 1 == 0) {
                    blk += JIT_WINDOW + 1;
                    _setBlock(blk);
                }
                vm.warp(vm.getBlockTimestamp() + ((r >> 16) % 1 days));
                vm.prank(bob, bob);
                lpRouter.modifyLiquidity(
                    key, ModifyLiquidityParams(lo, hi, -int256(remL), bytes32(uint256(7))), ""
                );
                bobLiq -= remL;
            } else if (action == 5) {
                hook.withdrawTreasury(_c((r >> 32) & 1 == 0));
            }

            _assertSolvent(_c(false));
            _assertSolvent(_c(true));
        }
    }

    function _assertSolvent(Currency c) internal view {
        PoolId pid = key.toId();
        (,, uint256 toLps, uint256 lpPaid,) = hook.totals(pid, c);
        uint256 unpaidLps = toLps > lpPaid ? toLps - lpPaid : 0;
        uint256 liability = hook.treasuryOwed(c) + unpaidLps;
        uint256 held = manager.balanceOf(address(hook), c.toId());
        assertGe(held, liability, "hook ERC-6909 balance must cover all liabilities");
    }
}
