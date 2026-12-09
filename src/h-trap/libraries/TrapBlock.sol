// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice Current block number, L2 blocks on Arbitrum chains.
/// @dev On Arbitrum (and Orbit chains like Robinhood Chain) `block.number` is an L1 block
///      number that moves every few seconds, not every L2 block. The L2 number comes from the
///      ArbSys precompile (0x64). `arbSys == address(0)` means a plain chain (Ethereum): use
///      `block.number`. If the precompile call fails, falls back to `block.number` too.
library TrapBlock {
    address internal constant ARB_SYS = address(0x64);
    /// @dev ArbSys.arbBlockNumber()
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
