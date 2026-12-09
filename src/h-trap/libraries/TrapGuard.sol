// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "v4-core/libraries/FullMath.sol";

/// @notice Block-open price guard math for LFTrapHook.
/// @dev The idea and `_convert` come from OpenZeppelin's AntiSandwichHook (uniswap-hooks
///      v1.3.0, MIT, lib/uniswap-hooks/src/general/AntiSandwichHook.sol), itself after
///      https://www.umbraresearch.xyz/writings/sandwich-resistant-amm.
///
///      A swap may not fill better than the pool's price before the block's first swap. The
///      target is the swap's specified amount (as executed) converted at that price, with no
///      price impact and no LP fee: an exact input may get at most the target out, an exact
///      output must pay at least the target in. The excess is taken by the hook. A swap that
///      didn't beat the block-open price is never charged: the pool rounds every step and
///      charges its LP fee against the swapper, so it always lands below the target.
///
///      A same-block sandwich closes no better than the price its front leg moved away from,
///      so it can't profit, whatever wallets or amounts it uses. LFTrapHook also holds a swap
///      to the previous guard block's open price when the pool traded in it, which covers a
///      back leg one block later; a back leg two blocks later or more is left to the module.
library TrapGuard {
    /// @param specified the swap's specified amount as executed (absolute)
    /// @param sqrtPriceX96 the block-open price
    /// @param specifiedIs0 the specified amount is currency0 (so the target is in currency1)
    /// @param exactIn exact input: target is a ceiling on the output, rounded down; exact
    ///        output: target is a floor on the input, rounded up (both toward the hook)
    function target(uint256 specified, uint256 sqrtPriceX96, bool specifiedIs0, bool exactIn)
        internal
        pure
        returns (uint256)
    {
        return _convert(specified, sqrtPriceX96, specifiedIs0, !exactIn);
    }

    /// @notice what the swap got beyond the block-open price, in the unspecified currency
    /// @param unspecified the swap's unspecified amount (output for exact in, input for exact out)
    function excess(uint256 unspecified, uint256 targetAmount, bool exactIn)
        internal
        pure
        returns (uint256)
    {
        if (exactIn) return unspecified > targetAmount ? unspecified - targetAmount : 0;
        return targetAmount > unspecified ? targetAmount - unspecified : 0;
    }

    /// @dev `amount` of currency0 in currency1 at `sqrtPriceX96` if `zeroToOne`, else the
    ///      reverse, rounded once (up if `roundUp`). OpenZeppelin AntiSandwichHook's
    ///      `_convert`, on v4-core FullMath instead of OZ Math (same results, smaller code).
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
        // squaring would overflow: drop 64 bits of the price first, toward the swapper (at
        // most one unit in their favor)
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
