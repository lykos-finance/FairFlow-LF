// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// =============================================================================
// FairFlow-LF — Uniswap v4 MEV Mitigation & Launch-Protection Hook
// Built by lykos.finance (MIT-licensed library adapted from OpenZeppelin)
//   Website  : https://lykos.finance/
//   Telegram : https://t.me/LykosFinance
//   X        : https://x.com/LykosFinance
//
// Copyright (c) 2016-2026 Zeppelin Group Ltd (OpenZeppelin uniswap-hooks v1.3.0)
// Copyright (c) 2026 lykos.finance
// =============================================================================

import {FullMath} from "v4-core/libraries/FullMath.sol";

/// @notice Block-open execution price guard for `FairFlowHook`.
/// @dev Adapted from OpenZeppelin's `AntiSandwichHook` (`uniswap-hooks` v1.3.0, MIT), originally
///      described at https://www.umbraresearch.xyz/writings/sandwich-resistant-amm.
///
///      Within a guard block, no swap may execute better than the pool's spot price immediately
///      preceding that block's opening swap. The target represents the executed specified amount
///      converted at that opening spot price with zero price impact and zero LP fee: exact-input
///      outputs are capped at target, and exact-output inputs are floored at target. Any surplus
///      beyond target is captured by the hook; swaps that do not beat the opening price (first
///      in block, same direction, or any subsequent block) pay zero guard charge.
library FairFlowGuard {
    /// @param specified Absolute executed specified amount
    /// @param sqrtPriceX96 Spot `sqrtPriceX96` checkpointed before the block's opening swap
    /// @param specifiedIs0 True if the specified currency is `currency0` (target in `currency1`)
    /// @param exactIn True for exact-input (output ceiling, rounded down); false for exact-output
    ///        (input floor, rounded up)
    function target(uint256 specified, uint256 sqrtPriceX96, bool specifiedIs0, bool exactIn)
        internal
        pure
        returns (uint256)
    {
        return _convert(specified, sqrtPriceX96, specifiedIs0, !exactIn);
    }

    /// @notice Execution surplus beyond the block-open target, denominated in the unspecified token
    function excess(uint256 unspecified, uint256 targetAmount, bool exactIn)
        internal
        pure
        returns (uint256)
    {
        if (exactIn) return unspecified > targetAmount ? unspecified - targetAmount : 0;
        return targetAmount > unspecified ? targetAmount - unspecified : 0;
    }

    function _convert(uint256 amount, uint256 sqrtPriceX96, bool zeroToOne, bool roundUp)
        private
        pure
        returns (uint256)
    {
        if (sqrtPriceX96 <= type(uint128).max) {
            uint256 priceX192 = sqrtPriceX96 * sqrtPriceX96;
            return zeroToOne
                ? _mulDiv(amount, priceX192, 1 << 192, roundUp)
                : _mulDiv(amount, 1 << 192, priceX192, roundUp);
        }
        bool roundPriceUp = zeroToOne != roundUp;
        uint256 priceX128 = _mulDiv(sqrtPriceX96, sqrtPriceX96, 1 << 64, roundPriceUp);
        return zeroToOne
            ? _mulDiv(amount, priceX128, 1 << 128, roundUp)
            : _mulDiv(amount, 1 << 128, priceX128, roundUp);
    }

    function _mulDiv(uint256 a, uint256 b, uint256 d, bool roundUp) private pure returns (uint256) {
        return roundUp ? FullMath.mulDivRoundingUp(a, b, d) : FullMath.mulDiv(a, b, d);
    }
}
