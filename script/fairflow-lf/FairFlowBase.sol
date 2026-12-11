// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

// =============================================================================
// FairFlow-LF — Uniswap v4 MEV Mitigation & Launch-Protection Hook
// Built by lykos.finance — Licensed under Business Source License 1.1 (BUSL-1.1)
//   Website  : https://lykos.finance/
//   Telegram : https://t.me/LykosFinance
//   X        : https://x.com/LykosFinance
// =============================================================================

import {Script, console} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";

/// @notice Shared base contract for FairFlow-LF deployment scripts. One codebase targets every
///         supported network:
///         - `config/<network>.toml` stores network parameters (Uniswap singletons, ArbSys,
///           roles, hook parameters), selected automatically by chain ID (`FAIRFLOW_CONFIG`
///           overrides the path).
///         - `deployments/<network>.json` records deployed addresses and the mined CREATE2 salt
///           (`FAIRFLOW_DEPLOYMENTS` overrides the path).
///         No script reads a raw private key: transactions are signed via a Foundry keystore
///         account passed on the CLI (`--account lf-dplr --sender <address>`).
abstract contract FairFlowBase is Script {
    struct Deployment {
        bytes32 hookSalt;
        address hookAddress;
        bytes32 hookInitCodeHash;
        address hook;
        address lens;
    }

    struct HookArgs {
        IPoolManager manager;
        address owner;
        address treasury;
        address arbSys;
        uint256 jitWindow;
        uint256 guardBlocks;
    }

    // ---------------------------------------------------------------- network config

    function _configPath() internal view returns (string memory path) {
        path = vm.envOr("FAIRFLOW_CONFIG", string(""));
        if (bytes(path).length != 0) return path;
        if (block.chainid == 1) return "config/ethereum.toml";
        if (block.chainid == 4663) return "config/robinhood.toml";
        revert(
            string.concat(
                "no config for chain id ", vm.toString(block.chainid), ": set FAIRFLOW_CONFIG"
            )
        );
    }

    function _toml() internal view returns (string memory toml) {
        toml = vm.readFile(_configPath());
        require(
            vm.parseTomlUint(toml, ".network.chain_id") == block.chainid,
            "the config is for another chain id"
        );
    }

    function _cfgAddress(string memory key) internal view returns (address) {
        return vm.parseTomlAddress(_toml(), key);
    }

    function _cfgUint(string memory key) internal view returns (uint256) {
        return vm.parseTomlUint(_toml(), key);
    }

    function _network() internal view returns (string memory) {
        return vm.parseTomlString(_toml(), ".network.name");
    }

    function _cfgContract(string memory key) internal view returns (address a) {
        a = _cfgAddress(key);
        require(a.code.length != 0, string.concat("no contract at ", key, " in the config"));
    }

    function _manager() internal view returns (IPoolManager) {
        return IPoolManager(_cfgContract(".uniswap.pool_manager"));
    }

    function _arbSys() internal view returns (address) {
        return _cfgAddress(".chain.arb_sys");
    }

    // ---------------------------------------------------------------- roles

    function _owner() internal view returns (address o) {
        o = _cfgAddress(".roles.owner");
        if (o == address(0)) o = _sender();
    }

    function _treasury() internal view returns (address t) {
        t = _cfgAddress(".roles.treasury");
        require(
            t != address(0),
            string.concat("set roles.treasury in ", _configPath(), " (fixed forever in the hook)")
        );
    }

    // ---------------------------------------------------------------- hook arguments

    function _hookArgs() internal view returns (HookArgs memory a) {
        a.manager = _manager();
        a.owner = _owner();
        a.treasury = _treasury();
        a.arbSys = _arbSys();
        a.jitWindow = _cfgUint(".hook.jit_window");
        a.guardBlocks = _cfgUint(".hook.guard_blocks");
    }

    function _encodeHookArgs(HookArgs memory a) internal pure returns (bytes memory) {
        return abi.encode(a.manager, a.owner, a.treasury, a.arbSys, a.jitWindow, a.guardBlocks);
    }

    // ---------------------------------------------------------------- deployments record

    function _deploymentsPath() internal view returns (string memory) {
        return vm.envOr("FAIRFLOW_DEPLOYMENTS", string.concat("deployments/", _network(), ".json"));
    }

    function _loadDeployment() internal view returns (Deployment memory d) {
        string memory path = _deploymentsPath();
        if (!vm.exists(path)) return d;
        string memory j = vm.readFile(path);
        d.hookSalt = _jsonBytes32(j, ".hookSalt");
        d.hookAddress = _jsonAddress(j, ".hookAddress");
        d.hookInitCodeHash = _jsonBytes32(j, ".hookInitCodeHash");
        d.hook = _jsonAddress(j, ".hook");
        d.lens = _jsonAddress(j, ".lens");
    }

    function _jsonAddress(string memory j, string memory key) internal view returns (address) {
        return vm.keyExistsJson(j, key) ? vm.parseJsonAddress(j, key) : address(0);
    }

    function _jsonBytes32(string memory j, string memory key) internal view returns (bytes32) {
        return vm.keyExistsJson(j, key) ? vm.parseJsonBytes32(j, key) : bytes32(0);
    }

    function _saveDeployment(Deployment memory d) internal {
        string memory o = "deployment";
        vm.serializeUint(o, "chainId", block.chainid);
        vm.serializeString(o, "network", _network());
        vm.serializeBytes32(o, "hookSalt", d.hookSalt);
        vm.serializeAddress(o, "hookAddress", d.hookAddress);
        vm.serializeBytes32(o, "hookInitCodeHash", d.hookInitCodeHash);
        vm.serializeAddress(o, "hook", d.hook);
        string memory out = vm.serializeAddress(o, "lens", d.lens);
        vm.writeJson(out, _deploymentsPath());
        console.log("record written  :", _deploymentsPath());
    }

    function _broadcasting() internal view returns (bool) {
        return vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)
            || vm.isContext(VmSafe.ForgeContext.ScriptResume);
    }

    function _recordDeployment(Deployment memory d) internal {
        if (_broadcasting()) {
            _saveDeployment(d);
        } else {
            console.log("dry run, record not written:", _deploymentsPath());
        }
    }

    function _requireNotDeployed(address recorded, string memory what) internal view {
        require(
            recorded == address(0) || recorded.code.length == 0,
            string.concat(
                what,
                " is already deployed and recorded in ",
                _deploymentsPath(),
                "; clear that entry to deploy a new one"
            )
        );
    }

    // ---------------------------------------------------------------- checks

    function _checkTreasuryTakesEth(address treasury) internal {
        address probe = address(uint160(uint256(keccak256("lf.fairflow.treasuryProbe"))));
        vm.deal(probe, 1);
        vm.prank(probe);
        (bool ok,) = treasury.call{value: 1}("");
        require(ok, "the treasury must accept native ETH (ETH pools pay the treasury in ETH)");
    }

    // ---------------------------------------------------------------- keys

    function _sender() internal view returns (address) {
        require(
            msg.sender != DEFAULT_SENDER,
            "pass --sender <deployer address> (and --account <keystore> to sign)"
        );
        return msg.sender;
    }

    function _startBroadcast() internal {
        vm.startBroadcast(_sender());
    }
}
