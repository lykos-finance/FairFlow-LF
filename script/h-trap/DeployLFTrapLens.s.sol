// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/Script.sol";
import {LFTrapLens} from "../../src/h-trap/LFTrapLens.sol";
import {LFTrapBase} from "./LFTrapBase.sol";

/// @notice Deploys LFTrapLens: a read-only helper for dashboards, indexers and LP
///         interfaces (one call per pool, a position's LP rewards as of now). No owner, no
///         state, no funds; one per network serves every LFTrapHook. Recorded in
///         deployments/<network>.json. Verify it (`--verify`).
///
///   forge script script/h-trap/DeployLFTrapLens.s.sol --rpc-url <network> --broadcast --verify
///   (make deploy-lens NETWORK=<network>)
contract DeployLFTrapLens is LFTrapBase {
    function run() external {
        Deployment memory d = _loadDeployment();
        _requireNotDeployed(d.lens, "a lens");
        _startBroadcast();
        LFTrapLens lens = new LFTrapLens();
        vm.stopBroadcast();
        d.lens = address(lens);
        console.log("network         :", _network());
        console.log("lens            :", address(lens));
        _recordDeployment(d);
    }
}
