// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/Script.sol";
import {LFBotRegistry} from "../../src/h-trap/LFBotRegistry.sol";
import {LFTrapBase} from "./LFTrapBase.sol";

/// @notice Deploy step 1 of 4: LFBotRegistry. Protects the Universal Routers and the
///         PositionManager listed in the network config (the module never gives them a bot
///         verdict), sets the maintainer, then hands the registry to `roles.owner`
///         (Ownable2Step: the owner calls acceptOwnership()). Recorded in
///         deployments/<network>.json. Verify it (`--verify`): its code is public.
///
///   forge script script/h-trap/DeployLFTrapRegistry.s.sol --rpc-url <network> --broadcast --verify
///   (make deploy-registry NETWORK=<network>)
contract DeployLFTrapRegistry is LFTrapBase {
    function run() external {
        Deployment memory d = _loadDeployment();
        _requireNotDeployed(d.registry, "a registry");
        address deployer = _sender();
        address owner = _owner();
        address maintainer = _maintainer();
        address[] memory protect = _accountsToProtect();

        _startBroadcast();
        // the deployer owns it first, to protect the routers
        LFBotRegistry r = new LFBotRegistry(deployer, maintainer);
        if (protect.length != 0) r.setProtected(protect, true);
        if (owner != deployer) r.transferOwnership(owner);
        vm.stopBroadcast();

        d.registry = address(r);
        console.log("network         :", _network());
        console.log("registry        :", address(r));
        console.log("maintainer      :", r.maintainer());
        for (uint256 i; i < protect.length; i++) {
            console.log("protected       :", protect[i]);
        }
        _logOwnerHandover(deployer, owner, "the registry");
        _recordDeployment(d);
    }
}
