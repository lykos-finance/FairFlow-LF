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
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {HookMiner} from "v4-periphery/utils/HookMiner.sol";
import {FairFlowHook, FAIRFLOW_HOOK_FLAGS} from "../../src/fairflow-lf/FairFlowHook.sol";
import {FairFlowBase} from "./FairFlowBase.sol";

/// @notice Deploy step 1 of 3 (off-chain; sends no transaction): mines this network's CREATE2
///         salt for `FairFlowHook`. A v4 hook address must encode `FAIRFLOW_HOOK_FLAGS` in its
///         lowest 14 bits and must not begin with `0x91` (reserved). Writes the salt, address,
///         and init code hash to `deployments/<network>.json`.
///
///   make mine-salt NETWORK=<network>
contract MineFairFlowSalt is FairFlowBase {
    uint256 internal constant MAX_LOOP = 200_000;

    function run() external {
        Deployment memory d = _loadDeployment();
        _requireNotDeployed(d.hook, "a hook");
        bytes memory args = _encodeHookArgs(_hookArgs());
        bytes memory initCode = abi.encodePacked(type(FairFlowHook).creationCode, args);
        bytes32 initCodeHash = keccak256(initCode);

        address hookAddress;
        bytes32 salt;
        bool found;
        uint160 want = FAIRFLOW_HOOK_FLAGS & Hooks.ALL_HOOK_MASK;
        for (uint256 s; s < MAX_LOOP; s++) {
            address cand = HookMiner.computeAddress(CREATE2_FACTORY, s, initCode);
            if (
                uint160(cand) & Hooks.ALL_HOOK_MASK == want && bytes20(cand)[0] != bytes1(0x91)
                    && cand.code.length == 0
            ) {
                hookAddress = cand;
                salt = bytes32(s);
                found = true;
                break;
            }
        }
        require(found, "could not find hook salt");

        d.hookSalt = salt;
        d.hookAddress = hookAddress;
        d.hookInitCodeHash = initCodeHash;
        console.log("network         :", _network());
        console.log("CREATE2 deployer:", CREATE2_FACTORY);
        console.log("salt            :", vm.toString(salt));
        console.log("hook address    :", hookAddress);
        console.log("init code hash  :", vm.toString(d.hookInitCodeHash));
        _saveDeployment(d);
    }
}
