// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/Script.sol";
import {LFTrapModule} from "../../src/h-trap/LFTrapModule.sol";
import {ILFBotRegistry} from "../../src/h-trap/interfaces/ILFBotRegistry.sol";
import {LFTrapBase} from "./LFTrapBase.sol";

/// @notice Deploy step 2 of 4: LFTrapModule for the recorded registry. The deployer owns it
///         until DeployLFTrapHook binds it to the hook and hands it to `roles.owner`.
///         Recorded in deployments/<network>.json; a new module clears a salt mined for the
///         old one.
///
///         NEVER VERIFY THIS CONTRACT (no `--verify`): the detection code stays private, so bot
///         developers can't read what it looks for.
///
///   forge script script/h-trap/DeployLFTrapModule.s.sol --rpc-url <network> --broadcast
///   (make deploy-module NETWORK=<network>)
contract DeployLFTrapModule is LFTrapBase {
    function run() external {
        Deployment memory d = _loadDeployment();
        _checkRegistry(d.registry);
        _requireNotDeployed(d.module, "a module");
        address deployer = _sender();

        _startBroadcast();
        LFTrapModule m = new LFTrapModule(
            _manager(), ILFBotRegistry(d.registry), deployer, _arbSys(), _sequencerFeed(), _window()
        );
        vm.stopBroadcast();

        d.module = address(m);
        // a salt is mined for one module address
        d.hookSalt = bytes32(0);
        d.hookAddress = address(0);
        d.hookInitCodeHash = bytes32(0);
        console.log("network         :", _network());
        console.log("module          :", address(m));
        console.log("registry        :", address(m.registry()));
        console.log("arbSys          :", m.arbSys());
        console.log("sequencer feed  :", m.sequencerFeed());
        console.log("window, blocks  :", m.window());
        console.log("module owner    :", m.owner());
        console.log("do NOT verify the module: its detection code stays private");
        _recordDeployment(d);
    }
}
