// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "v4-core/libraries/FullMath.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";

import {LFTrapHook} from "./LFTrapHook.sol";

/// @title LFTrapLens
/// @notice Read-only helper for dashboards, indexers and LP interfaces: one call for a pool's
///         public statistics, and a position's LP rewards as of now. Holds no
///         state and no funds, works with any LFTrapHook deployment. Kept out of the
///         hook because the hook is close to the 24 KB contract size limit.
contract LFTrapLens {
    using PoolIdLibrary for PoolKey;

    uint256 internal constant Q128 = 1 << 128;

    struct Totals {
        uint128 guard;
        uint128 fines;
        uint128 toLps;
        uint128 toTreasury;
        uint128 lpPaid;
    }

    /// @notice a pool's public statistics, in token units
    struct PoolSummary {
        uint64 sandwiches;
        uint64 guardOnly;
        uint64 otherMev;
        uint64 jitClawbacks;
        Totals totals0;
        Totals totals1;
        /// @dev LP rewards still vesting as of now, and when the stream ends
        uint256 lpVesting0;
        uint256 lpVesting1;
        uint64 streamEnd;
        uint256 totalWeight;
        /// @dev the hook's treasury balance per currency (all pools of the hook together)
        uint256 treasuryOwed0;
        uint256 treasuryOwed1;
    }

    /// @notice the hook's key for a liquidity position (owner: the PoolManager position
    ///         owner, i.e. the router or PositionManager; with PositionManager salt = tokenId)
    function positionKey(PoolId pool, address owner, int24 tickLower, int24 tickUpper, bytes32 salt)
        public
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(pool, owner, tickLower, tickUpper, salt));
    }

    function poolSummary(LFTrapHook hook, PoolKey calldata key)
        external
        view
        returns (PoolSummary memory s)
    {
        PoolId pool = key.toId();
        (s.sandwiches, s.guardOnly, s.otherMev, s.jitClawbacks) = hook.poolStats(pool);
        s.totals0 = _totals(hook, pool, key.currency0);
        s.totals1 = _totals(hook, pool, key.currency1);
        (s.lpVesting0, s.lpVesting1, s.streamEnd) = lpVesting(hook, pool);
        s.totalWeight = hook.totalWeight(pool);
        s.treasuryOwed0 = hook.treasuryOwed(key.currency0);
        s.treasuryOwed1 = hook.treasuryOwed(key.currency1);
    }

    /// @notice LP rewards the position would be paid if it collected now
    function lpRewardOf(
        LFTrapHook hook,
        PoolKey calldata key,
        address owner,
        int24 tickLower,
        int24 tickUpper,
        bytes32 salt
    ) external view returns (uint256 reward0, uint256 reward1) {
        PoolId pool = key.toId();
        return lpRewardOfKey(hook, pool, positionKey(pool, owner, tickLower, tickUpper, salt));
    }

    /// @dev mirrors LFTrapHook._vestOne / _updateStream / _settle without writing
    function lpRewardOfKey(LFTrapHook hook, PoolId pool, bytes32 pk)
        public
        view
        returns (uint256 reward0, uint256 reward1)
    {
        (uint256 a0, uint256 a1) = _accNow(hook, pool);
        (uint128 weight, uint128 owed0, uint128 owed1,, uint256 snap0, uint256 snap1) =
            hook.lpPosition(pk);
        uint256 d0;
        uint256 d1;
        unchecked {
            d0 = a0 - snap0;
            d1 = a1 - snap1;
        }
        reward0 = owed0 + FullMath.mulDiv(weight, d0, Q128);
        reward1 = owed1 + FullMath.mulDiv(weight, d1, Q128);
    }

    /// @notice LP rewards not vested yet as of now (the stored `lpStream` pending is as of the
    ///         hook's last update) and the stream's latest end timestamp
    function lpVesting(LFTrapHook hook, PoolId pool)
        public
        view
        returns (uint256 pending0, uint256 pending1, uint64 end)
    {
        (uint128 p0, uint128 p1, uint64 last, uint64 end0, uint64 end1) = hook.lpStream(pool);
        uint256 w = hook.totalWeight(pool);
        uint64 n0;
        uint64 n1;
        (pending0, n0) = _unvestedOne(p0, last, end0, w);
        (pending1, n1) = _unvestedOne(p1, last, end1, w);
        end = n0 > n1 ? n0 : n1;
    }

    function _unvestedOne(uint128 p, uint64 last, uint64 end, uint256 w)
        internal
        view
        returns (uint256 left, uint64 nextEnd)
    {
        left = p;
        nextEnd = end;
        if (last >= end || p == 0) return (left, nextEnd);
        if (w == 0) return (left, end + uint64(block.timestamp - last));
        uint256 t = block.timestamp < end ? block.timestamp : end;
        left -= uint256(p) * (t - last) / (end - last);
    }

    function _accNow(LFTrapHook hook, PoolId pool)
        internal
        view
        returns (uint256 a0, uint256 a1)
    {
        a0 = hook.rewardPerWeight0(pool);
        a1 = hook.rewardPerWeight1(pool);
        (uint128 p0, uint128 p1, uint64 last, uint64 end0, uint64 end1) = hook.lpStream(pool);
        uint256 w = hook.totalWeight(pool);
        if (w == 0) return (a0, a1);
        unchecked {
            if (last < end0 && p0 != 0) {
                uint256 t0 = block.timestamp < end0 ? block.timestamp : end0;
                a0 += FullMath.mulDiv(uint256(p0) * (t0 - last) / (end0 - last), Q128, w);
            }
            if (last < end1 && p1 != 0) {
                uint256 t1 = block.timestamp < end1 ? block.timestamp : end1;
                a1 += FullMath.mulDiv(uint256(p1) * (t1 - last) / (end1 - last), Q128, w);
            }
        }
    }

    function _totals(LFTrapHook hook, PoolId pool, Currency c)
        internal
        view
        returns (Totals memory t)
    {
        (t.guard, t.fines, t.toLps, t.lpPaid, t.toTreasury) = hook.totals(pool, c);
    }
}
