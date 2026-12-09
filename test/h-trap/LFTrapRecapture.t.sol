// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";
import {Vm} from "forge-std/Vm.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {FullMath} from "v4-core/libraries/FullMath.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {ModifyLiquidityParams} from "v4-core/types/PoolOperation.sol";

import {LFTrapTest} from "./LFTrap.t.sol";
import {LFTrapHook} from "../../src/h-trap/LFTrapHook.sol";

/// @notice A sandwich bot must not get its own penalty back through the LP share. When the
///         LP share was donated to the liquidity at the current price (an earlier design), a
///         narrow position where the back leg ends took ~98% of the donation, ~70% of the
///         penalty. The LP share now streams for 24 h by capital x time (LFTrapHook, "LP
///         share"), so:
///           - that narrow position gets nothing;
///           - the most a bot can get back is its capital share of the pool held for the whole
///             day: as much capital as the pool already has gets ~half of the LP share, ~30%
///             of the penalty (docs/h-trap/DESIGN.md has the break-even shares).
contract LFTrapRecaptureTest is LFTrapTest {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    bytes32 internal constant SALT = bytes32(uint256(0xb07));

    struct Result {
        int24 lo;
        int24 hi;
        uint256 penalty;
        uint256 lpShare;
        uint256 botFees0;
        uint256 reward;
        uint256 forfeited;
    }

    /// @dev the narrow range the back leg ends in, found by running it once and reverting
    function _endRange(uint256 backIn) internal returns (int24 lo, int24 hi) {
        uint256 snap = vm.snapshotState();
        _swap(bot, false, backIn);
        (, int24 endTick,,) = manager.getSlot0(key.toId());
        vm.revertToState(snap);
        vm.getRecordedLogs(); // drop the simulated swap's events
        int24 sp = key.tickSpacing;
        lo = endTick / sp * sp;
        if (endTick < 0 && endTick % sp != 0) lo -= sp;
        hi = lo + sp;
    }

    function _addBot(Result memory r, int256 liq) internal {
        vm.startPrank(bot, bot);
        t0.approve(address(lpRouter), type(uint256).max);
        t1.approve(address(lpRouter), type(uint256).max);
        lpRouter.modifyLiquidity(key, ModifyLiquidityParams(r.lo, r.hi, liq, SALT), "");
        vm.stopPrank();
    }

    /// @dev a cross-block back leg: no guard, the module's fine; LP share = 70% of it
    function _backLeg(Result memory r, uint256 backIn) internal {
        Snap memory a = _snap(false);
        vm.getRecordedLogs();
        _swap(bot, false, backIn);
        (, uint256 lp,) = _diff(a, _snap(false));
        _assertSandwichVerdict(address(hook));
        r.lpShare = lp;
        r.penalty = lp * 10_000 / 7_000;
    }

    /// @dev the back leg pays its pool fee in token1 (its input): any token0 fee on the bot's
    ///      position could only come from a donation of the penalty (paid in token0)
    function _fees0(Result memory r) internal view {
        (uint128 liq, uint256 last0,) =
            manager.getPositionInfo(key.toId(), address(lpRouter), r.lo, r.hi, SALT);
        (uint256 inside0,) = manager.getFeeGrowthInside(key.toId(), r.lo, r.hi);
        r.botFees0 = FullMath.mulDiv(inside0 - last0, liq, 1 << 128);
    }

    function _exit(Result memory r, int256 liq, uint256 exitDelay, uint256 wait) internal {
        _setArbBlock(START_BLOCK + 1 + exitDelay);
        vm.warp(vm.getBlockTimestamp() + wait);
        vm.getRecordedLogs();
        vm.prank(bot, bot);
        lpRouter.modifyLiquidity(key, ModifyLiquidityParams(r.lo, r.hi, -liq, SALT), "");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (
                logs[i].emitter == address(hook)
                    && logs[i].topics[0] == LFTrapHook.LpRewardPaid.selector
            ) {
                (, uint256 a0, uint256 a1) = abi.decode(logs[i].data, (bytes32, uint256, uint256));
                r.reward += a0 + a1;
            }
            if (
                logs[i].emitter == address(hook)
                    && logs[i].topics[0] == LFTrapHook.LpRewardForfeited.selector
            ) {
                (uint256 a0, uint256 a1) = abi.decode(logs[i].data, (uint256, uint256));
                r.forfeited += a0 + a1;
            }
        }
    }

    /// @dev front leg + victim, then (next block) the back leg with the bot's position added
    ///      right before it
    function _attack(bool narrow, int256 liq, uint256 exitDelay, uint256 wait)
        internal
        returns (Result memory r)
    {
        BalanceDelta front = _swap(bot, true, 1e19);
        _swap(alice, true, 1e19);
        _setArbBlock(START_BLOCK + 1);
        uint256 backIn = uint256(uint128(front.amount1()));

        if (narrow) {
            (r.lo, r.hi) = _endRange(backIn);
        } else {
            (r.lo, r.hi) = (TickMath.minUsableTick(10), TickMath.maxUsableTick(10));
        }
        _addBot(r, liq);
        _backLeg(r, backIn);
        _fees0(r);
        _exit(r, liq, exitDelay, wait);

        console.log("penalty, token0 wei       :", r.penalty);
        console.log("LP share (70%)            :", r.lpShare);
        console.log("bot position token0 fees  :", r.botFees0);
        console.log("LP reward paid to the bot :", r.reward);
        console.log("got back, bps of penalty  :", (r.botFees0 + r.reward) * 10_000 / r.penalty);
    }

    /// @notice the original attack: narrow position at the back leg's end, out after the
    ///         interval. No donation lands on it, and no reward (added out of range, no time).
    function test_recapture_narrowPositionAtBackLegEnd_getsNothing() public {
        Result memory r = _attack(true, int256(LIQ * 100), DONATE_INTERVAL, 0);
        assertEq(r.botFees0, 0, "no donation to the price the bot picked");
        assertEq(r.reward, 0, "no reward");
    }

    /// @notice the same narrow position held the whole 24 h stream: still nothing, it was
    ///         added out of range (the price was above it until the back leg)
    function test_recapture_narrowPositionHeld24h_getsNothing() public {
        Result memory r = _attack(true, int256(LIQ * 100), DONATE_INTERVAL, 1 days);
        assertEq(r.botFees0 + r.reward, 0, "nothing back");
    }

    /// @notice the best a bot can do: put up as much capital as the pool has (full range, as
    ///         much liquidity as the honest LP) right before the back leg and hold it 24 h. It
    ///         gets its capital share, ~half of the 70% LP share: ~35% of the penalty, against
    ///         ~70% when the share was donated, and it had to double the pool's depth for a day.
    function test_recapture_equalCapitalHeld24h_getsCapitalShareOnly() public {
        Result memory r = _attack(false, int256(LIQ), DONATE_INTERVAL, 1 days);
        assertApproxEqRel(r.reward, r.lpShare / 2, 0.01e18, "half the weight, half the LP share");
        assertLt((r.botFees0 + r.reward) * 100, r.penalty * 36, "about 35% of the penalty back");
    }

    /// @notice control: out within the anti-JIT interval, the reward is forfeited
    function test_recapture_control_earlyExitForfeits() public {
        Result memory r = _attack(false, int256(LIQ), DONATE_INTERVAL - 1, 1 days);
        assertEq(r.reward, 0, "nothing paid");
        assertApproxEqRel(r.forfeited, r.lpShare / 2, 0.01e18, "its half went back into the stream");
        assertGe(_owed(false), r.forfeited, "and streams again to the LPs who stay");
    }
}
