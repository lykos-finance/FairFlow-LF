// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId} from "v4-core/types/PoolId.sol";

/// @dev swaps kept per pool, in the hook
uint256 constant TRAP_RING = 16;
/// @dev Penalty bounds, pips (1_000_000 = 100%), see LFTrapHook. A swap gives back what
///      it gained on someone else's price move (no cap, except the module's estimate below)
///      and pays a fine on top: at least 1% with any MEV verdict, at most 6%.
uint256 constant TRAP_MIN_FINE_PIPS = 10_000;
uint256 constant TRAP_MAX_FINE_PIPS = 60_000;
/// @dev the most the hook takes on the module's estimate of a sandwich's gain (5%). The
///      estimate only matters when the guard can't measure the gain; it bounds what a wrong
///      verdict costs an honest trader (5% + the 6% fine at most)
uint256 constant TRAP_MAX_GAIN_PIPS = 50_000;

/// @notice What LFTrapHook asks its module about every swap. The hook calls `inspect`
///         with STATICCALL: the module can't change any state (no PoolManager calls, no
///         storage writes), it only reads and answers. What it wants remembered it returns in
///         `Update`, and the hook writes it.
interface ILFTrapModule {
    enum Verdict {
        /// @dev not a MEV bot: base fee (the hook's block-open guard still applies)
        None,
        /// @dev MEV bot, not a sandwich: cycle, oracle arb, listed bot. Fine 1% (plus whatever
        ///      the block-open guard takes).
        Mev,
        /// @dev MEV bot caught on the back leg of a sandwich, the victim named
        MevVictim,
        /// @dev sandwich whose victim can't be named: a bundler tx.origin without a recipient,
        ///      or the "victim" is itself a listed bot. The hook splits both sandwich verdicts
        ///      alike (70% LPs, 30% treasury) and pays the victim nothing.
        MevVictimToLp
    }

    struct SwapInfo {
        /// @dev whoever called PoolManager.swap (the router or the bot contract)
        address sender;
        address origin;
        PoolKey key;
        bool zeroForOne;
        /// @dev pool price before this swap
        uint160 sqrtPriceBefore;
        /// @dev pool price after this swap
        uint160 sqrtPriceAfter;
        /// @dev what the swapper paid into the pool, before the hook fee
        uint128 amountIn;
        /// @dev what the pool paid out, before the hook fee
        uint128 amountOut;
        bytes hookData;
    }

    /// @notice what the hook stores after the swap
    struct Update {
        /// @dev packed swap record for the pool's ring, 0: don't record this swap
        uint256 record;
        /// @dev recipient stored next to the record, address(0): none
        address recipient;
        /// @dev transient leg counter of this tx to add `legAmount` to, 0: none
        bytes32 legKey;
        uint256 legAmount;
    }

    /// @notice classifies the swap. Only the hook calls it, read-only.
    /// @return verdict see Verdict
    /// @return victim the sandwiched trader, set only with Verdict.MevVictim (informational:
    ///         the hook pays it nothing)
    /// @return gainPips for a sandwich (MevVictim, MevVictimToLp): the module's estimate of
    ///         what the back leg earned, pips. 0 otherwise. The hook takes it
    ///         back when its own block-open guard can't see the gain (the back leg is in a
    ///         later block), bounded by TRAP_MAX_GAIN_PIPS.
    /// @return update what the hook should remember about this swap
    function inspect(SwapInfo calldata info)
        external
        view
        returns (Verdict verdict, address victim, uint256 gainPips, Update memory update);
}

/// @notice State the hook keeps for the module: the last swaps of each pool and the leg
///         counters of the current tx
interface ILFTrapState {
    /// @notice next record slot of a pool
    function head(PoolId pool) external view returns (uint256);

    /// @notice raw record `i` of a pool, layout defined by the module
    function record(PoolId pool, uint256 i) external view returns (uint256);

    /// @notice recipient stored with record `i`; stale if that record has no recipient
    function recipientOf(PoolId pool, uint256 i) external view returns (address);

    /// @notice leg counter `legKey` of the current tx
    function txLeg(bytes32 legKey) external view returns (uint256);
}
