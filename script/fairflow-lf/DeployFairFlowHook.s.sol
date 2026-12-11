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
import {FairFlowHook} from "../../src/fairflow-lf/FairFlowHook.sol";
import {FairFlowBase} from "./FairFlowBase.sol";

/// @notice Deploy step 2 of 3: deploys `FairFlowHook` via CREATE2 using this network's mined
///         salt (`MineFairFlowSalt`) and verifies source code on the block explorer. Refuses if
///         hook bytecode or config changed since salt mining.
///
///   make deploy-hook NETWORK=<network>
contract DeployFairFlowHook is FairFlowBase {
    function run() external {
        Deployment memory d = _loadDeployment();
        _requireNotDeployed(d.hook, "a hook");
        require(
            d.hookAddress != address(0),
            string.concat("no salt recorded in ", _deploymentsPath(), ": run MineFairFlowSalt")
        );
        HookArgs memory a = _hookArgs();
        bytes32 initCodeHash =
            keccak256(abi.encodePacked(type(FairFlowHook).creationCode, _encodeHookArgs(a)));
        require(
            initCodeHash == d.hookInitCodeHash,
            "the hook's code or config changed since salt mining: run MineFairFlowSalt again"
        );
        address expected = vm.computeCreate2Address(d.hookSalt, initCodeHash, CREATE2_FACTORY);
        require(expected == d.hookAddress, "the recorded hook address does not match the salt");
        require(expected.code.length == 0, "a contract already sits at the mined address");
        _checkTreasuryTakesEth(a.treasury);

        _startBroadcast();
        FairFlowHook hook = new FairFlowHook{salt: d.hookSalt}(
            a.manager, a.owner, a.treasury, a.arbSys, a.jitWindow, a.guardBlocks
        );
        vm.stopBroadcast();

        require(address(hook) == expected, "the hook did not land at the mined address");
        d.hook = address(hook);
        console.log("network         :", _network());
        console.log("hook            :", address(hook));
        console.log("hook owner      :", hook.owner());
        console.log("treasury        :", hook.treasury());
        console.log("arbSys          :", hook.arbSys());
        console.log("anti-JIT, blocks:", hook.jitWindow());
        console.log("guard, blocks   :", hook.guardBlocks());
        _recordDeployment(d);
    }
}
