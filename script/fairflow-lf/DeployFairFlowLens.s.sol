// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

// =============================================================================
// FairFlow-LF — Uniswap v4 MEV Mitigation & Launch-Protection Hook
// Built by lykos.finance — Licensed under Business Source License 1.1 (BUSL-1.1)
//   Website  : https://lykos.finance/
//   Telegram : https://t.me/LykosFinance
//   X        : https://x.com/LykosFinance
// =============================================================================

import {console} from "forge-std/Script.sol";
import {FairFlowLens} from "../../src/fairflow-lf/FairFlowLens.sol";
import {FairFlowBase} from "./FairFlowBase.sol";

/// @notice Deploy step 3 of 3: deploys stateless `FairFlowLens` for dashboards, indexers, and LP
///         interfaces. Holds no state, owner, or funds; one deployment per network serves any
///         `FairFlowHook`. Recorded in `deployments/<network>.json`.
///
///   make deploy-lens NETWORK=<network>
contract DeployFairFlowLens is FairFlowBase {
    function run() external {
        Deployment memory d = _loadDeployment();
        _requireNotDeployed(d.lens, "a lens");
        _startBroadcast();
        FairFlowLens lens = new FairFlowLens();
        vm.stopBroadcast();
        d.lens = address(lens);
        console.log("network         :", _network());
        console.log("lens            :", address(lens));
        _recordDeployment(d);
    }
}
