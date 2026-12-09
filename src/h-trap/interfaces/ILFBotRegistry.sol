// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice The bot list every version of the trap module reads
interface ILFBotRegistry {
    enum BotType {
        None,
        /// @dev always penalized
        Mev,
        /// @dev MM, DCA, solver: never penalized
        Trading,
        /// @dev 4337 bundler tx.origin: shared by unrelated users
        Bundler
    }

    function botType(address account) external view returns (BotType);

    /// @notice routers, aggregators, PositionManager: never treated as a bot, even if listed
    function isProtected(address account) external view returns (bool);
}
