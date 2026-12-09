// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {ILFTrapModule} from "../../src/h-trap/interfaces/ILFTrapModule.sol";

/// @notice Common code of the h-trap scripts. One code base for every network:
///         - config/<network>.toml holds what differs per network (Uniswap addresses, ArbSys,
///           roles, hook and module parameters). The file is picked by chain id; LF_CONFIG
///           overrides the path (a rehearsal on an anvil fork, another chain).
///         - deployments/<network>.json records what was deployed (registry, module, the mined
///           hook salt, hook, lens). Written only by a broadcast run (the salt by the mining
///           script); LF_DEPLOYMENTS overrides the path.
///         No script reads a private key: the signer is a Foundry keystore account passed on
///         the command line (`--account lf-dplr --sender <its address>`), so no key ever sits in
///         .env or in a script's trace.
abstract contract LFTrapBase is Script {
    /// @dev what deployments/<network>.json records
    struct Deployment {
        address registry;
        address module;
        /// @dev mined by MineLFTrapHookSalt for `hookInitCodeHash`; `hookAddress` 0: not mined
        bytes32 hookSalt;
        address hookAddress;
        /// @dev keccak256(creation code ++ constructor arguments) the salt was mined for
        bytes32 hookInitCodeHash;
        address hook;
        address lens;
    }

    /// @dev LFTrapHook's constructor arguments, built from the config
    struct HookArgs {
        IPoolManager manager;
        ILFTrapModule module;
        address owner;
        address treasury;
        address arbSys;
        uint256 donateInterval;
        uint256 moduleGas;
        uint256 guardBlocks;
        address[] quoteTokens;
    }

    // ---------------------------------------------------------------- network config

    /// @dev config/ethereum.toml on chain 1, config/robinhood.toml on chain 4663, LF_CONFIG
    ///      for anything else
    function _configPath() internal view returns (string memory path) {
        path = vm.envOr("LF_CONFIG", string(""));
        if (bytes(path).length != 0) return path;
        if (block.chainid == 1) return "config/ethereum.toml";
        if (block.chainid == 4663) return "config/robinhood.toml";
        revert(
            string.concat("no config for chain id ", vm.toString(block.chainid), ": set LF_CONFIG")
        );
    }

    /// @dev the network config, checked to be this chain's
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

    /// @dev a contract the config names, checked to exist
    function _cfgContract(string memory key) internal view returns (address a) {
        a = _cfgAddress(key);
        require(a.code.length != 0, string.concat("no contract at ", key, " in the config"));
    }

    function _manager() internal view returns (IPoolManager) {
        return IPoolManager(_cfgContract(".uniswap.pool_manager"));
    }

    function _positionManager() internal view returns (address) {
        return _cfgContract(".uniswap.position_manager");
    }

    function _universalRouter() internal view returns (address) {
        return _cfgContract(".uniswap.universal_router");
    }

    function _quoter() internal view returns (address) {
        return _cfgContract(".uniswap.quoter");
    }

    function _permit2() internal view returns (address) {
        return _cfgContract(".uniswap.permit2");
    }

    /// @dev wrapped native token: a pool with it is not the native ETH pool the Uniswap
    ///      interface uses in v4
    function _weth() internal view returns (address) {
        return _cfgAddress(".uniswap.weth");
    }

    /// @dev ArbSys on Arbitrum chains (L2 block numbers), 0 elsewhere (block.number)
    function _arbSys() internal view returns (address) {
        return _cfgAddress(".chain.arb_sys");
    }

    /// @dev Chainlink L2 sequencer uptime feed, 0 if none
    function _sequencerFeed() internal view returns (address feed) {
        feed = _cfgAddress(".chain.sequencer_feed");
        if (feed == address(0) && _arbSys() != address(0)) {
            console.log(
                "warning: no sequencer feed in the config, the Chainlink signal will not notice a sequencer outage"
            );
        }
    }

    /// @dev sandwich window, blocks
    function _window() internal view returns (uint256) {
        return _cfgUint(".module.window_blocks");
    }

    /// @dev the routers and the PositionManager a new registry protects
    function _accountsToProtect() internal view returns (address[] memory list) {
        list = vm.parseTomlAddressArray(_toml(), ".uniswap.protected");
        for (uint256 i; i < list.length; i++) {
            require(list[i].code.length != 0, "a protected address in the config has no code");
        }
    }

    // ---------------------------------------------------------------- roles

    /// @dev the final owner of the hook, the module and the registry: the config's, or the
    ///      deployer if the config leaves it at zero
    function _owner() internal view returns (address o) {
        o = _cfgAddress(".roles.owner");
        if (o == address(0)) o = _sender();
    }

    /// @dev fixed forever in the hook: required
    function _treasury() internal view returns (address t) {
        t = _cfgAddress(".roles.treasury");
        require(
            t != address(0),
            string.concat("set roles.treasury in ", _configPath(), " (fixed forever in the hook)")
        );
    }

    function _maintainer() internal view returns (address) {
        return _cfgAddress(".roles.maintainer");
    }

    /// @dev says who owns `what` after the deployment
    function _logOwnerHandover(address deployer, address owner, string memory what) internal pure {
        if (owner == deployer) {
            console.log(string.concat("owner of ", what, ": the deployer"));
        } else {
            console.log(
                string.concat(
                    "owner of ", what, ": handed over, the owner must call acceptOwnership()"
                )
            );
        }
    }

    // ---------------------------------------------------------------- hook arguments

    /// @dev LFTrapHook's constructor arguments for `module`, from the config
    function _hookArgs(address module) internal view returns (HookArgs memory a) {
        a.manager = _manager();
        a.module = ILFTrapModule(module);
        a.owner = _owner();
        a.treasury = _treasury();
        a.arbSys = _arbSys();
        a.donateInterval = _cfgUint(".hook.donate_interval");
        a.moduleGas = _cfgUint(".hook.module_gas");
        a.guardBlocks = _cfgUint(".hook.guard_blocks");
        a.quoteTokens = _quoteTokens();
    }

    /// @dev the tokens a pool must hold one of (native ETH is always allowed); fixed in the hook
    function _quoteTokens() internal view returns (address[] memory list) {
        list = vm.parseTomlAddressArray(_toml(), ".hook.quote_tokens");
        require(list.length != 0, string.concat("set hook.quote_tokens in ", _configPath()));
        for (uint256 i; i < list.length; i++) {
            require(list[i].code.length != 0, "a quote token in the config has no code");
        }
    }

    function _encodeHookArgs(HookArgs memory a) internal pure returns (bytes memory) {
        return abi.encode(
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
    }

    // ---------------------------------------------------------------- deployments record

    function _deploymentsPath() internal view returns (string memory) {
        return vm.envOr("LF_DEPLOYMENTS", string.concat("deployments/", _network(), ".json"));
    }

    /// @dev what this network's record holds, zeros if there is none yet
    function _loadDeployment() internal view returns (Deployment memory d) {
        string memory path = _deploymentsPath();
        if (!vm.exists(path)) return d;
        string memory j = vm.readFile(path);
        d.registry = _jsonAddress(j, ".registry");
        d.module = _jsonAddress(j, ".module");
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

    /// @dev writes the whole record
    function _saveDeployment(Deployment memory d) internal {
        string memory o = "deployment";
        vm.serializeUint(o, "chainId", block.chainid);
        vm.serializeString(o, "network", _network());
        vm.serializeAddress(o, "registry", d.registry);
        vm.serializeAddress(o, "module", d.module);
        vm.serializeBytes32(o, "hookSalt", d.hookSalt);
        vm.serializeAddress(o, "hookAddress", d.hookAddress);
        vm.serializeBytes32(o, "hookInitCodeHash", d.hookInitCodeHash);
        vm.serializeAddress(o, "hook", d.hook);
        string memory out = vm.serializeAddress(o, "lens", d.lens);
        vm.writeJson(out, _deploymentsPath());
        console.log("record written  :", _deploymentsPath());
    }

    /// @dev a run with --broadcast (or --resume): a dry run must not record simulated addresses
    function _broadcasting() internal view returns (bool) {
        return vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)
            || vm.isContext(VmSafe.ForgeContext.ScriptResume);
    }

    /// @dev records the deployment after a broadcast run, says so after a dry run
    function _recordDeployment(Deployment memory d) internal {
        if (_broadcasting()) {
            _saveDeployment(d);
        } else {
            console.log("dry run, record not written:", _deploymentsPath());
        }
    }

    /// @dev refuses to deploy over a recorded contract that exists on chain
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

    // ---------------------------------------------------------------- pools

    /// @dev HOOK from env, or the hook recorded for this network
    function _hookAddress() internal view returns (address h) {
        h = vm.envOr("HOOK", address(0));
        if (h == address(0)) h = _loadDeployment().hook;
        require(h.code.length != 0, "no hook: set HOOK or deploy one on this network");
    }

    /// @dev the pool from env: CURRENCY0 < CURRENCY1 (0x0 = native ETH), FEE (pips) and
    ///      TICK_SPACING, both required: the Uniswap interface finds a pool by its fee and the
    ///      tick spacing it pairs with that fee (100/1, 500/10, 3000/60, 10000/200), a pool
    ///      with another pair is a separate pool it won't show. The hook: `_hookAddress`.
    function _poolKey() internal view returns (PoolKey memory key) {
        address c0 = vm.envAddress("CURRENCY0");
        address c1 = vm.envAddress("CURRENCY1");
        require(c0 < c1, "CURRENCY0 must be < CURRENCY1");
        uint256 fee = vm.envUint("FEE");
        int256 spacing = vm.envInt("TICK_SPACING");
        // the hook never sets a dynamic fee: such a pool would pay its LPs nothing
        require(fee < 0x800000, "FEE: dynamic-fee pools are not supported by the hook");
        require(fee <= 1_000_000 && spacing > 0 && spacing <= 32_767, "bad FEE / TICK_SPACING");
        key = PoolKey({
            currency0: Currency.wrap(c0),
            currency1: Currency.wrap(c1),
            fee: uint24(fee),
            tickSpacing: int24(spacing),
            hooks: IHooks(_hookAddress())
        });
    }

    /// @dev the fee / tick spacing pairs the Uniswap interface uses
    function _standardTier(uint24 fee, int24 spacing) internal pure returns (bool) {
        return (fee == 100 && spacing == 1) || (fee == 500 && spacing == 10)
            || (fee == 3000 && spacing == 60) || (fee == 10_000 && spacing == 200);
    }

    // ---------------------------------------------------------------- checks

    /// @dev The treasury is fixed forever and ETH pools pay it in ETH: a contract without a
    ///      payable receive would strand that ETH in the hook. Simulated only (before the
    ///      broadcast starts), nothing is sent.
    function _checkTreasuryTakesEth(address treasury) internal {
        address probe = address(uint160(uint256(keccak256("lf.h-trap.treasuryProbe"))));
        vm.deal(probe, 1);
        vm.prank(probe);
        (bool ok,) = treasury.call{value: 1}("");
        require(ok, "the treasury must accept native ETH (ETH pools pay the treasury in ETH)");
    }

    /// @dev `registry` must be a deployed LFBotRegistry, not an address from a dry run
    function _checkRegistry(address registry) internal view {
        require(registry.code.length != 0, "no contract at the registry address");
        (bool ok, bytes memory ret) =
            registry.staticcall(abi.encodeWithSignature("botType(address)", address(1)));
        require(ok && ret.length == 32, "the registry does not look like an LFBotRegistry");
    }

    // ---------------------------------------------------------------- keys

    /// @dev The sender forge got (`--sender`, the address of the `--account` keystore). Without
    ///      it forge's default sender would stand in, and a run that sends nothing (the salt
    ///      mining, a dry run) would take it for the deployer and the hook's owner.
    function _sender() internal view returns (address) {
        require(
            msg.sender != DEFAULT_SENDER,
            "pass --sender <deployer address> (and --account <keystore> to sign)"
        );
        return msg.sender;
    }

    /// @dev signed by the wallet forge got from the command line (`--account`)
    function _startBroadcast() internal {
        vm.startBroadcast(_sender());
    }
}
