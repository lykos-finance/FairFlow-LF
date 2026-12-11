// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

// =============================================================================
// FairFlow-LF — Uniswap v4 MEV Mitigation & Launch-Protection Hook
// Built by lykos.finance — Licensed under Business Source License 1.1 (BUSL-1.1)
//   Website  : https://lykos.finance/
//   Telegram : https://t.me/LykosFinance
//   X        : https://x.com/LykosFinance
// =============================================================================

/// @notice Current block number helper with Arbitrum Orbit L2 block support.
/// @dev On Arbitrum and Arbitrum Orbit chains (including Robinhood Chain), `block.number`
///      tracks the L1 block rather than the L2 block. The L2 block number is read from the
///      `ArbSys` precompile (`0x64`). Setting `arbSys == address(0)` selects standard
///      `block.number` (Ethereum mainnet). Falls back silently to `block.number` if the
///      precompile call fails.
library FairFlowBlock {
    address internal constant ARB_SYS = address(0x64);
    /// @dev `ArbSys.arbBlockNumber()` selector
    bytes4 internal constant ARB_BLOCK_NUMBER = 0xa3b1b31d;

    function number(address arbSys) internal view returns (uint256 n) {
        if (arbSys == address(0)) return block.number;
        (bool ok, bytes memory ret) = arbSys.staticcall(abi.encodeWithSelector(ARB_BLOCK_NUMBER));
        if (ok && ret.length >= 32) {
            n = abi.decode(ret, (uint256));
            if (n != 0) return n;
        }
        return block.number;
    }
}
