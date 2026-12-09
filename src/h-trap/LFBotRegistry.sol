// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

import {ILFBotRegistry} from "./interfaces/ILFBotRegistry.sol";

/// @title LFBotRegistry
/// @notice Bot list of h-trap: address -> type. The owner and the maintainer (an
///         off-chain classifier) edit it, the owner picks the maintainer.
///
///         The maintainer is a hot key that reacts to new bots, so it can do less:
///           - it only sets Mev or None. Trading and Bundler exempt an account from penalties,
///             only the owner sets them, and the maintainer can't change an account the owner
///             made Trading or Bundler, nor unlist a bot the owner listed;
///           - a Mev listing by the maintainer counts only MAINTAINER_MEV_DELAY after it was
///             made, so the owner can undo a wrong one before anyone pays 1% for it;
///           - accounts the owner marked protected (Universal Router, aggregators,
///             PositionManager) are out of its reach.
///         The owner's changes count right away, with two exceptions: the owner's own Mev
///         listing counts only OWNER_MEV_DELAY after it was made (nobody is fined 1% the second
///         a listing lands), and an account stays protected UNPROTECT_DELAY after the owner
///         unprotects it. The module never treats a protected account as a bot (listing the
///         Universal Router would fine every user swapping through it), so that change has to
///         be announced days ahead.
contract LFBotRegistry is ILFBotRegistry, Ownable2Step {
    /// @notice a maintainer's Mev listing counts this long after it was made
    uint256 public constant MAINTAINER_MEV_DELAY = 1 hours;
    /// @notice the owner's Mev listing counts this long after it was made
    uint256 public constant OWNER_MEV_DELAY = 6 hours;
    /// @notice an unprotected account stays protected this long
    uint256 public constant UNPROTECT_DELAY = 3 days;

    struct Entry {
        BotType botType;
        /// @dev when a Mev listing starts to count, 0: right away
        uint64 effectiveAt;
        /// @dev the owner set this entry: the maintainer can't remove an owner's Mev listing
        bool byOwner;
    }

    address public maintainer;
    mapping(address => Entry) internal _entries;
    /// @dev accounts only the owner can (re)classify, see `isProtected`
    mapping(address => bool) internal _protected;
    /// @notice when an account the owner unprotected stops being protected (0: none pending)
    mapping(address => uint256) public unprotectAt;

    event MaintainerChanged(address indexed maintainer);
    event BotTypeSet(address indexed account, BotType botType, uint256 effectiveAt);
    event ProtectedSet(address indexed account, bool isProtected, uint256 effectiveAt);

    error NotManager();
    error ProtectedAccount(address account);
    /// @notice the maintainer may only set Mev or None
    error MaintainerTypeNotAllowed(BotType botType);
    /// @notice the owner classified this account (Trading, Bundler, or a Mev listing the
    ///         maintainer tries to remove), only the owner can change it
    error OwnerClassified(address account);

    constructor(address _owner, address _maintainer) Ownable(_owner) {
        maintainer = _maintainer;
        emit MaintainerChanged(_maintainer);
    }

    /// @notice the type that counts now; a maintainer's Mev listing reads None until it counts
    function botType(address account) external view returns (BotType) {
        Entry memory e = _entries[account];
        if (e.effectiveAt > block.timestamp) return BotType.None;
        return e.botType;
    }

    /// @notice the stored type and when it starts to count (0: already counts)
    function entryOf(address account) external view returns (BotType, uint256 effectiveAt) {
        Entry memory e = _entries[account];
        return (e.botType, e.effectiveAt);
    }

    function setMaintainer(address _maintainer) external onlyOwner {
        maintainer = _maintainer;
        emit MaintainerChanged(_maintainer);
    }

    /// @notice protected now, or unprotected recently and still within UNPROTECT_DELAY
    function isProtected(address account) public view returns (bool) {
        return _protected[account] || block.timestamp < unprotectAt[account];
    }

    /// @notice protecting counts right away, unprotecting after UNPROTECT_DELAY
    function setProtected(address[] calldata accounts, bool protect) external onlyOwner {
        for (uint256 i; i < accounts.length; i++) {
            address a = accounts[i];
            if (protect) {
                _protected[a] = true;
                delete unprotectAt[a];
                emit ProtectedSet(a, true, block.timestamp);
            } else if (_protected[a]) {
                _protected[a] = false;
                uint256 at = block.timestamp + UNPROTECT_DELAY;
                unprotectAt[a] = at;
                emit ProtectedSet(a, false, at);
            }
        }
    }

    function setBotTypes(address[] calldata accounts, BotType t) external {
        if (msg.sender == owner()) {
            for (uint256 i; i < accounts.length; i++) _ownerSet(accounts[i], t);
            return;
        }
        if (msg.sender != maintainer) revert NotManager();
        if (t != BotType.None && t != BotType.Mev) revert MaintainerTypeNotAllowed(t);
        for (uint256 i; i < accounts.length; i++) {
            address a = accounts[i];
            if (isProtected(a)) revert ProtectedAccount(a);
            Entry memory e = _entries[a];
            if (e.botType == BotType.Trading || e.botType == BotType.Bundler) {
                revert OwnerClassified(a);
            }
            if (t == BotType.None) {
                // a bot the owner listed stays listed: a leaked hot key can't free it
                if (e.botType == BotType.Mev && e.byOwner) revert OwnerClassified(a);
                delete _entries[a];
                emit BotTypeSet(a, t, block.timestamp);
            } else if (e.botType != BotType.Mev) {
                // listing again doesn't restart the delay of a pending or counting listing
                uint256 at = block.timestamp + MAINTAINER_MEV_DELAY;
                _entries[a] = Entry(BotType.Mev, uint64(at), false);
                emit BotTypeSet(a, t, at);
            }
        }
    }

    /// @dev A Mev listing counts OWNER_MEV_DELAY later; listing an account that is already
    ///      Mev (pending or counting) keeps its time and only marks it the owner's. Every other
    ///      type, an exemption or an unlisting, counts right away.
    function _ownerSet(address a, BotType t) internal {
        Entry memory e = _entries[a];
        uint256 at = block.timestamp;
        if (t == BotType.Mev) {
            if (e.botType == BotType.Mev) {
                at = e.effectiveAt;
            } else {
                at += OWNER_MEV_DELAY;
            }
            _entries[a] = Entry(BotType.Mev, uint64(at), true);
        } else {
            _entries[a] = Entry(t, 0, true);
        }
        emit BotTypeSet(a, t, at);
    }

    /// @dev without an owner nobody could replace a leaked maintainer key, so it goes too
    function renounceOwnership() public override onlyOwner {
        maintainer = address(0);
        emit MaintainerChanged(address(0));
        super.renounceOwnership();
    }
}
