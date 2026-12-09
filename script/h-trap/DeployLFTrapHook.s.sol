// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/Script.sol";
import {LFTrapHook} from "../../src/h-trap/LFTrapHook.sol";
import {LFTrapModule} from "../../src/h-trap/LFTrapModule.sol";
import {LFTrapBase} from "./LFTrapBase.sol";

/// @notice Deploy step 4 of 4: LFTrapHook through the CREATE2 deployer with this network's
///         mined salt (MineLFTrapHookSalt), at the recorded address. Refuses if the hook's
///         code or the config changed since the salt was mined. Binds the module to the hook,
///         then hands the module to `roles.owner` (Ownable2Step: the owner calls
///         acceptOwnership()); the hook is created with that owner. Recorded in
///         deployments/<network>.json. Verify it (`--verify`): Uniswap's allowlist review needs
///         the hook's source.
///
///   forge script script/h-trap/DeployLFTrapHook.s.sol --rpc-url <network> --broadcast --verify
///   (make deploy-hook NETWORK=<network>)
contract DeployLFTrapHook is LFTrapBase {
    function run() external {
        Deployment memory d = _loadDeployment();
        _requireNotDeployed(d.hook, "a hook");
        LFTrapModule m = LFTrapModule(d.module);
        require(
            d.module.code.length != 0,
            string.concat("no module recorded in ", _deploymentsPath(), ": run DeployLFTrapModule")
        );
        require(
            d.hookAddress != address(0),
            string.concat("no salt recorded in ", _deploymentsPath(), ": run MineLFTrapHookSalt")
        );
        HookArgs memory a = _hookArgs(d.module);
        bytes32 initCodeHash =
            keccak256(abi.encodePacked(type(LFTrapHook).creationCode, _encodeHookArgs(a)));
        require(
            initCodeHash == d.hookInitCodeHash,
            "the hook's code or the config changed since the salt was mined: run MineLFTrapHookSalt again"
        );
        address expected = vm.computeCreate2Address(d.hookSalt, initCodeHash, CREATE2_FACTORY);
        require(expected == d.hookAddress, "the recorded hook address does not match the salt");
        require(expected.code.length == 0, "a contract already sits at the mined address");
        address deployer = _sender();
        require(m.hook() == address(0), "the module is already bound to a hook");
        require(m.owner() == deployer, "the deployer must still own the module to bind it");
        require(
            address(m.poolManager()) == address(a.manager), "the module is for another PoolManager"
        );
        require(m.arbSys() == a.arbSys, "the module and the config disagree on ArbSys");
        _checkTreasuryTakesEth(a.treasury);

        _startBroadcast();
        LFTrapHook hook = new LFTrapHook{salt: d.hookSalt}(
            a.manager,
            a.module,
            a.owner,
            a.treasury,
            a.arbSys,
            a.donateInterval,
            a.moduleGas,
            a.guardBlocks,
            a.quoteTokens
        );
        m.bindHook(address(hook));
        if (a.owner != deployer) m.transferOwnership(a.owner);
        vm.stopBroadcast();

        require(address(hook) == expected, "the hook did not land at the mined address");
        d.hook = address(hook);
        console.log("network         :", _network());
        console.log("hook            :", address(hook));
        console.log("module          :", address(hook.module()));
        console.log("hook owner      :", hook.owner());
        console.log("treasury        :", hook.treasury());
        console.log("arbSys          :", hook.arbSys());
        console.log("anti-JIT, blocks:", hook.donateInterval());
        console.log("module gas      :", hook.moduleGas());
        console.log("guard, blocks   :", hook.guardBlocks());
        console.log("pools must hold : native ETH or one of");
        for (uint256 i; i < a.quoteTokens.length; i++) {
            console.log("                 ", a.quoteTokens[i]);
        }
        _logOwnerHandover(deployer, a.owner, "the module");
        _recordDeployment(d);
    }
}
