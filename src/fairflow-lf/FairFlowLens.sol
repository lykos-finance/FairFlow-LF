// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

// =============================================================================
// FairFlow-LF — Uniswap v4 MEV Mitigation & Launch-Protection Hook
// Built by lykos.finance — Licensed under Business Source License 1.1 (BUSL-1.1)
//   Website  : https://lykos.finance/
//   Telegram : https://t.me/LykosFinance
//   X        : https://x.com/LykosFinance
// =============================================================================

import {FullMath} from "v4-core/libraries/FullMath.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";

import {FairFlowHook} from "./FairFlowHook.sol";

/// @title FairFlowLens (FairFlow-LF)
/// @author lykos.finance (https://lykos.finance/ | https://t.me/LykosFinance | https://x.com/LykosFinance)
/// @notice Stateless read-only helper for dashboards, indexers, and LP interfaces: returns a
///         pool's aggregated statistics and any position's currently claimable MEV rewards in a
///         single call. Holds no state and no funds; one deployment per network serves any
///         `FairFlowHook`.
contract FairFlowLens {
    using PoolIdLibrary for PoolKey;

    uint256 internal constant Q128 = 1 << 128;

    struct Totals {
        uint256 guard;
        uint256 dynamicFees;
        uint256 toLps;
        uint256 lpPaid;
        uint256 toTreasury;
    }

    /// @notice Aggregated public telemetry for a pool, denominated in raw token units
    struct PoolSummary {
        uint64 guardHits;
        uint64 dynamicHits;
        Totals totals0;
        Totals totals1;
        uint256 lpVesting0;
        uint256 lpVesting1;
        uint64 streamEnd;
        uint256 totalWeight;
        uint256 totalCapital;
        uint256 baseFeePips;
        uint256 launchFeePips;
        uint256 treasuryOwed0;
        uint256 treasuryOwed1;
    }

    /// @notice Position key used by `FairFlowHook` (for `PositionManager`, `owner` is
    ///         `PositionManager` and `salt` is `bytes32(tokenId)`)
    function positionKey(PoolId pool, address owner, int24 tickLower, int24 tickUpper, bytes32 salt)
        public
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(pool, owner, tickLower, tickUpper, salt));
    }

    function poolSummary(FairFlowHook hook, PoolKey calldata key)
        external
        view
        returns (PoolSummary memory s)
    {
        PoolId pool = key.toId();
        (s.guardHits, s.dynamicHits) = hook.poolStats(pool);
        s.totals0 = _totals(hook, pool, key.currency0);
        s.totals1 = _totals(hook, pool, key.currency1);
        (s.lpVesting0, s.lpVesting1, s.streamEnd) = lpVesting(hook, pool);
        s.totalWeight = hook.totalWeight(pool);
        s.totalCapital = hook.totalCapital(pool);
        s.baseFeePips = hook.baseFeePips(pool);
        s.launchFeePips = hook.currentLaunchFeePips(pool);
        s.treasuryOwed0 = hook.treasuryOwed(key.currency0);
        s.treasuryOwed1 = hook.treasuryOwed(key.currency1);
    }

    /// @notice Claimable MEV rewards for a position as of `block.timestamp` (outside `jitWindow`)
    function lpRewardOf(
        FairFlowHook hook,
        PoolKey calldata key,
        address owner,
        int24 tickLower,
        int24 tickUpper,
        bytes32 salt
    ) external view returns (uint256 reward0, uint256 reward1) {
        PoolId pool = key.toId();
        return lpRewardOfKey(hook, pool, positionKey(pool, owner, tickLower, tickUpper, salt));
    }

    function lpRewardOfKey(FairFlowHook hook, PoolId pool, bytes32 pk)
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

    /// @notice Unvested LP rewards as of `block.timestamp` and the later of the two stream ends
    function lpVesting(FairFlowHook hook, PoolId pool)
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

    function _accNow(FairFlowHook hook, PoolId pool)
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

    function _totals(FairFlowHook hook, PoolId pool, Currency c)
        internal
        view
        returns (Totals memory t)
    {
        (t.guard, t.dynamicFees, t.toLps, t.lpPaid, t.toTreasury) = hook.totals(pool, c);
    }
}
