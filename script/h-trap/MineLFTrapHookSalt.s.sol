// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/Script.sol";
import {HookMiner} from "v4-periphery/utils/HookMiner.sol";
import {LFTrapHook, TRAP_HOOK_FLAGS} from "../../src/h-trap/LFTrapHook.sol";
import {LFTrapBase} from "./LFTrapBase.sol";

/// @notice Deploy step 3 of 4, sends nothing: mines this network's CREATE2 salt for
///         LFTrapHook. A v4 hook's address must carry its permission bits (TRAP_HOOK_FLAGS in
///         the lowest 14 bits), and the address depends on the creation code and the
///         constructor arguments (PoolManager, module, owner, treasury, ArbSys, parameters),
///         which differ per network: every network gets its own salt. Writes the salt, the
///         address it gives and the init code hash it was mined for to
///         deployments/<network>.json; DeployLFTrapHook refuses to deploy if the code or the
///         config changed since.
///
///   forge script script/h-trap/MineLFTrapHookSalt.s.sol --rpc-url <network>
///   (make mine-salt NETWORK=<network>)
contract MineLFTrapHookSalt is LFTrapBase {
    function run() external {
        Deployment memory d = _loadDeployment();
        require(
            d.module.code.length != 0,
            string.concat("no module recorded in ", _deploymentsPath(), ": run DeployLFTrapModule")
        );
        _requireNotDeployed(d.hook, "a hook");
        bytes memory args = _encodeHookArgs(_hookArgs(d.module));
        bytes memory initCode = abi.encodePacked(type(LFTrapHook).creationCode, args);

        (address hookAddress, bytes32 salt) =
            HookMiner.find(CREATE2_FACTORY, TRAP_HOOK_FLAGS, type(LFTrapHook).creationCode, args);

        d.hookSalt = salt;
        d.hookAddress = hookAddress;
        d.hookInitCodeHash = keccak256(initCode);
        console.log("network         :", _network());
        console.log("CREATE2 deployer:", CREATE2_FACTORY);
        console.log("module          :", d.module);
        console.log("salt            :", vm.toString(salt));
        console.log("hook address    :", hookAddress);
        console.log("init code hash  :", vm.toString(d.hookInitCodeHash));
        _saveDeployment(d);
    }
}
