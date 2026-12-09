// SPDX-License-Identifier: MIT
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

import {LFTrapTest} from "./LFTrap.t.sol";

/// @notice PoC: can a large LP farm the guard's fines on honest traders?
///         The attacker holds liquidity, moves the price with a big buy in block N, honest
///         sellers sell in N+1 (the guard holds them to N's open price and fines them), the
///         attacker sells back in N+2, waits for the LP stream and withdraws. Compared with
///         the same honest flow and the same LP position without the attack.
contract LFTrapFineFarmingPoC is LFTrapTest {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    bytes32 internal constant SALT = bytes32(uint256(0xfa));
    uint256 internal constant T0 = START_BLOCK + 1_000;

    struct Run {
        int256 attackerPnl; // token1 units: its token changes, token0 at the run's end price
        uint256 honestOut; // token1 the honest sellers got
        uint256 guard; // give-back taken from the honest sellers (token1)
        uint256 fines; // fines on top (token1)
    }

    /// @dev what `who`'s balances changed by, token0 valued at the pool's current price
    function _pnl(address who, uint256 b0, uint256 b1) internal view returns (int256) {
        (uint160 s,,,) = manager.getSlot0(key.toId());
        uint256 pX96 = FullMath.mulDiv(uint256(s), uint256(s), 1 << 96);
        int256 d0 = int256(t0.balanceOf(who)) - int256(b0);
        int256 d1 = int256(t1.balanceOf(who)) - int256(b1);
        int256 v0 = d0 >= 0
            ? int256(FullMath.mulDiv(uint256(d0), pX96, 1 << 96))
            : -int256(FullMath.mulDiv(uint256(-d0), pX96, 1 << 96));
        return v0 + d1;
    }

    function _run(bool attack, uint256 move, uint256 honestEach, uint256 n, uint256 lpLiq)
        internal
        returns (Run memory r)
    {
        int24 lo = TickMath.minUsableTick(key.tickSpacing);
        int24 hi = TickMath.maxUsableTick(key.tickSpacing);
        uint256 b0 = t0.balanceOf(bot);
        uint256 b1 = t1.balanceOf(bot);
        vm.startPrank(bot, bot);
        t0.approve(address(lpRouter), type(uint256).max);
        t1.approve(address(lpRouter), type(uint256).max);
        lpRouter.modifyLiquidity(key, ModifyLiquidityParams(lo, hi, int256(lpLiq), SALT), "");
        vm.stopPrank();

        _setArbBlock(T0);
        uint256 got0;
        if (attack) got0 = uint256(uint128(_swap(bot, false, move).amount0())); // buy token0

        _setArbBlock(T0 + 1);
        address[3] memory honest = [alice, carol, bob];
        for (uint256 i; i < n; i++) {
            BalanceDelta d = _swap(honest[i % 3], true, honestEach); // sell token0
            r.honestOut += uint256(uint128(d.amount1()));
        }
        (r.guard, r.fines,,,) = hook.totals(key.toId(), _c(true));

        _setArbBlock(T0 + 2);
        if (attack) _swap(bot, true, got0); // sell it back, out of the guard's reach

        vm.warp(vm.getBlockTimestamp() + 25 hours); // the LP stream vests
        _setArbBlock(T0 + 10_000);
        vm.prank(bot, bot);
        lpRouter.modifyLiquidity(key, ModifyLiquidityParams(lo, hi, -int256(lpLiq), SALT), "");
        r.attackerPnl = _pnl(bot, b0, b1);
    }

    function _case(string memory name, uint256 move, uint256 honestEach, uint256 n, uint256 lpLiq)
        internal
    {
        uint256 snap = vm.snapshotState();
        Run memory b = _run(false, move, honestEach, n, lpLiq);
        vm.revertToState(snap);
        Run memory a = _run(true, move, honestEach, n, lpLiq);
        vm.revertToState(snap);

        int256 gain = a.attackerPnl - b.attackerPnl;
        // what the attacker's LP share of the fines alone was worth: without the fine on top
        // (give-back only) its LP income would be smaller by about this much
        uint256 share = lpLiq * 1e6 / (lpLiq + LIQ);
        uint256 fineToAttacker = a.fines * 6_500 / 10_000 * share / 1e6;
        console.log(name);
        console.log("  attacker's LP share, ppm                :", share);
        console.log("  attack gain vs no attack (token1 x1e-15):", gain / 1e15);
        console.log("  attacker PnL: no attack / attack x1e-15 :");
        console.logInt(b.attackerPnl / 1e15);
        console.logInt(a.attackerPnl / 1e15);
        console.log("  honest sellers lost vs no attack x1e-15 :");
        console.logInt((int256(b.honestOut) - int256(a.honestOut)) / 1e15);
        console.log("  give-back / fine on top taken x1e-15    :", a.guard / 1e15, a.fines / 1e15);
        console.log("  gain if there were no fine on top x1e-15:");
        console.logInt((gain - int256(fineToAttacker)) / 1e15);
        // the attacker's own price move costs more than its LP share of the fines
        assertLt(gain, 0, "farming the guard's fines doesn't pay");
        // and the harm it can do is less than what it pays for it
        int256 harm = int256(b.honestOut) - int256(a.honestOut);
        if (harm > 0) assertGt(-gain, harm, "griefing costs more than it hurts");
    }

    /// pool 1000/1000; attacker brings as much again (50% of the LP capital)
    function test_farm_halfThePool_bigFlow() public {
        _case("50% LP, buy 100, honest sell 5 x 30", 100e18, 30e18, 5, LIQ);
    }

    function test_farm_halfThePool_smallFlow() public {
        _case("50% LP, buy 100, honest sell 3 x 5", 100e18, 5e18, 3, LIQ);
    }

    /// attacker brings 9x the pool (90% of the LP capital)
    function test_farm_ninetyPct_bigFlow() public {
        _case("90% LP, buy 300, honest sell 5 x 60", 300e18, 60e18, 5, LIQ * 9);
    }

    function test_farm_ninetyPct_smallMove() public {
        _case("90% LP, buy 60, honest sell 5 x 20", 60e18, 20e18, 5, LIQ * 9);
    }
}
