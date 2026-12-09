// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm, VmSafe} from "forge-std/Vm.sol";
import {console} from "forge-std/console.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {Actions} from "v4-periphery/libraries/Actions.sol";
import {IV4Router} from "v4-periphery/interfaces/IV4Router.sol";

import {LFTrapHook, TRAP_HOOK_FLAGS} from "../../src/h-trap/LFTrapHook.sol";
import {LFTrapModule} from "../../src/h-trap/LFTrapModule.sol";
import {LFBotRegistry} from "../../src/h-trap/LFBotRegistry.sol";
import {ILFBotRegistry} from "../../src/h-trap/interfaces/ILFBotRegistry.sol";
import {TrapToken} from "./LFTrap.t.sol";

interface IPM {
    function modifyLiquidities(bytes calldata unlockData, uint256 deadline) external payable;
    function nextTokenId() external view returns (uint256);
}

interface IPermit2 {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

interface IUR {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline)
        external
        payable;
}

/// @notice Gas of what users actually send, Ethereum settings as in config/ethereum.toml
///         (block.number, no ArbSys, module window 3, anti-JIT window 50, guard block 1),
///         through the live Universal Router and PositionManager on the mainnet fork, steady
///         state (the module's ring full, the treasury, claims, stream and statistics slots
///         non-zero), the hooked pool against the same pool without a hook. Tx gas: intrinsic
///         gas included, refunds subtracted. ERC-20 on both sides; a native ETH pool costs less
///         for both, the hook's overhead is the same.
///
///   forge test --match-contract LFTrapGasTest -vv
contract LFTrapGasTest is Test {
    IPoolManager internal constant MANAGER =
        IPoolManager(0x000000000004444c5dc75cB358380D2e3dE08A90);
    IPM internal constant PM = IPM(0xbD216513d74C8cf14cf4747E6AaA6420FF64ee9e);
    IUR internal constant UR = IUR(0x66a9893cC07D91D95644AEDD05D03f95e1dBA8Af);
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    TrapToken internal t0;
    TrapToken internal t1;
    LFBotRegistry internal registry;
    LFTrapModule internal module;
    LFTrapHook internal hook;
    PoolKey internal key;
    PoolKey internal plainKey;

    address internal owner = makeAddr("gasOwner");
    address internal treasury = makeAddr("gasTreasury");
    address internal lp = makeAddr("gasLp");
    address internal a = makeAddr("gasTraderA");
    address internal b = makeAddr("gasTraderB");
    address internal botEoa = makeAddr("gasBot");
    address internal c = makeAddr("gasTraderC");

    function setUp() public {
        vm.createSelectFork(vm.envOr("ETH_RPC_URL", string("https://ethereum-rpc.publicnode.com")));
        TrapToken x = new TrapToken("X", 18);
        TrapToken y = new TrapToken("Y", 18);
        (t0, t1) = address(x) < address(y) ? (x, y) : (y, x);

        registry = new LFBotRegistry(owner, address(0));
        module = new LFTrapModule(MANAGER, registry, owner, address(0), address(0), 3);
        address addr = address(TRAP_HOOK_FLAGS | (uint160(0x4242) << 144));
        address[] memory q = new address[](1);
        q[0] = address(t1);
        deployCodeTo(
            "LFTrapHook.sol:LFTrapHook",
            abi.encode(
                MANAGER,
                module,
                owner,
                treasury,
                address(0),
                uint256(50),
                uint256(300_000),
                uint256(1), q
            ),
            addr
        );
        hook = LFTrapHook(addr);
        vm.startPrank(owner);
        module.bindHook(address(hook));
        address[] memory prot = new address[](2);
        prot[0] = address(UR);
        prot[1] = address(PM);
        registry.setProtected(prot, true);
        vm.stopPrank();

        key =
            PoolKey(Currency.wrap(address(t0)), Currency.wrap(address(t1)), 3000, 60, IHooks(addr));
        plainKey = PoolKey(
            Currency.wrap(address(t0)), Currency.wrap(address(t1)), 3000, 60, IHooks(address(0))
        );
        MANAGER.initialize(key, TickMath.getSqrtPriceAtTick(0));
        MANAGER.initialize(plainKey, TickMath.getSqrtPriceAtTick(0));

        address[5] memory who = [lp, a, b, botEoa, c];
        for (uint256 i; i < who.length; i++) {
            _approveAll(who[i]);
        }

        _mint(lp, key, 1e22);
        _mint(lp, plainKey, 1e22);

        // steady state: 20 blocks of alternating swaps fill the module's ring and make the
        // treasury, claims and stream slots non-zero
        for (uint256 i; i < 20; i++) {
            vm.roll(vm.getBlockNumber() + 1);
            vm.warp(vm.getBlockTimestamp() + 12);
            _ur(i % 2 == 0 ? a : b, key, i % 2 == 0, 1e19);
            _ur(i % 2 == 0 ? a : b, plainKey, i % 2 == 0, 1e19);
        }
        // large alternating swaps: next-block reversals beyond the LP fee give back their gain
        // in both currencies, so every penalty, stream and statistics slot is non-zero too
        for (uint256 i; i < 6; i++) {
            vm.roll(vm.getBlockNumber() + 1);
            vm.warp(vm.getBlockTimestamp() + 12);
            _ur(i % 2 == 0 ? a : b, key, i % 2 == 0, 2e20);
            _ur(i % 2 == 0 ? a : b, plainKey, i % 2 == 0, 2e20);
        }
        vm.roll(vm.getBlockNumber() + 5);
        vm.warp(vm.getBlockTimestamp() + 60);
    }

    // ---------------------------------------------------------------- helpers

    function _approveAll(address who) internal {
        vm.etch(who, "");
        t0.mint(who, 1e27);
        t1.mint(who, 1e27);
        vm.startPrank(who);
        t0.approve(PERMIT2, type(uint256).max);
        t1.approve(PERMIT2, type(uint256).max);
        IPermit2(PERMIT2).approve(address(t0), address(PM), type(uint160).max, type(uint48).max);
        IPermit2(PERMIT2).approve(address(t1), address(PM), type(uint160).max, type(uint48).max);
        IPermit2(PERMIT2).approve(address(t0), address(UR), type(uint160).max, type(uint48).max);
        IPermit2(PERMIT2).approve(address(t1), address(UR), type(uint160).max, type(uint48).max);
        vm.stopPrank();
    }

    function _txGas() internal view returns (uint256) {
        (uint256 used, int256 refunded) = _lastCallGas();
        uint256 refund = refunded > 0 ? uint256(refunded) : 0;
        uint256 cap = used / 5;
        return used - (refund < cap ? refund : cap);
    }

    /// @dev `vm.lastCallGas()` read raw: this forge-std's `Vm.Gas` has more fields than the
    ///      installed forge returns, and the IR pipeline's decoder rejects the short answer
    function _lastCallGas() internal view returns (uint256 used, int256 refunded) {
        (bool ok, bytes memory r) =
            address(vm).staticcall(abi.encodeWithSelector(VmSafe.lastCallGas.selector));
        require(ok && r.length >= 5 * 32, "lastCallGas");
        (, uint64 u,, int64 ref,) = abi.decode(r, (uint64, uint64, uint64, int64, uint64));
        (used, refunded) = (u, ref);
    }

    function _pmCall(address who, bytes memory actions, bytes[] memory params)
        internal
        returns (uint256)
    {
        vm.prank(who, who);
        PM.modifyLiquidities(abi.encode(actions, params), vm.getBlockTimestamp() + 1 hours);
        return _txGas();
    }

    function _mint(address who, PoolKey memory k, uint256 liq)
        internal
        returns (uint256 id, uint256 g)
    {
        id = PM.nextTokenId();
        bytes[] memory p = new bytes[](2);
        p[0] = abi.encode(
            k,
            TickMath.minUsableTick(60),
            TickMath.maxUsableTick(60),
            liq,
            type(uint128).max,
            type(uint128).max,
            who,
            bytes("")
        );
        p[1] = abi.encode(k.currency0, k.currency1);
        g = _pmCall(
            who, abi.encodePacked(uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR)), p
        );
    }

    function _collect(address who, PoolKey memory k, uint256 id) internal returns (uint256) {
        bytes[] memory p = new bytes[](2);
        p[0] = abi.encode(id, uint256(0), uint128(0), uint128(0), bytes(""));
        p[1] = abi.encode(k.currency0, k.currency1, who);
        return _pmCall(
            who, abi.encodePacked(uint8(Actions.DECREASE_LIQUIDITY), uint8(Actions.TAKE_PAIR)), p
        );
    }

    function _burn(address who, PoolKey memory k, uint256 id) internal returns (uint256) {
        bytes[] memory p = new bytes[](2);
        p[0] = abi.encode(id, uint128(0), uint128(0), bytes(""));
        p[1] = abi.encode(k.currency0, k.currency1, who);
        return
            _pmCall(
                who, abi.encodePacked(uint8(Actions.BURN_POSITION), uint8(Actions.TAKE_PAIR)), p
            );
    }

    function _ur(address who, PoolKey memory k, bool zeroForOne, uint128 amountIn)
        internal
        returns (uint256)
    {
        (Currency cIn, Currency cOut) =
            zeroForOne ? (k.currency0, k.currency1) : (k.currency1, k.currency0);
        bytes memory actions = abi.encodePacked(
            uint8(Actions.SWAP_EXACT_IN_SINGLE), uint8(Actions.SETTLE_ALL), uint8(Actions.TAKE_ALL)
        );
        bytes[] memory params = new bytes[](3);
        params[0] =
            abi.encode(IV4Router.ExactInputSingleParams(k, zeroForOne, amountIn, 0, bytes("")));
        params[1] = abi.encode(cIn, uint256(amountIn));
        params[2] = abi.encode(cOut, uint256(0));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(actions, params);
        vm.prank(who, who);
        UR.execute(abi.encodePacked(bytes1(0x10)), inputs, vm.getBlockTimestamp() + 1 hours);
        return _txGas();
    }

    function _next() internal {
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + 12);
    }

    // ---------------------------------------------------------------- report

    function _log(string memory label, uint256 g) internal pure {
        console.log(label, g);
    }

    /// Gas per operation, printed for docs/h-trap/DESIGN.md (section "Gas"), with generous
    /// upper bounds so a change that makes users pay much more fails here
    function test_gas_realPaths() public {
        // swaps: a block-open swap, a later swap in the same block, a reversal in the next block
        _next();
        uint256 plain = _ur(a, plainKey, true, 1e19);
        uint256 hooked = _ur(a, key, true, 1e19);
        _log("UR swap, no hook, block-open          :", plain);
        _log("UR swap, hook, block-open             :", hooked);
        assertLt(hooked, 260_000, "ordinary swap");
        assertLt(hooked - plain, 130_000, "hook overhead on an ordinary swap");
        _log("UR swap, no hook, later in block      :", _ur(b, plainKey, true, 1e19));
        hooked = _ur(b, key, true, 1e19);
        _log("UR swap, hook, later in block         :", hooked);
        assertLt(hooked, 260_000, "ordinary swap later in the block");
        _next();
        _log("UR swap, no hook, reversal next block :", _ur(c, plainKey, false, 7e18));
        hooked = _ur(c, key, false, 7e18);
        _log("UR swap, hook, reversal, give-back    :", hooked);
        assertLt(hooked, 340_000, "give-back swap");
        hooked = _ur(a, key, false, 1e19);
        _log("UR swap, hook, sandwich back leg      :", hooked);
        assertLt(hooked, 340_000, "sandwich back leg");
        _next();
        _next();
        _log("UR swap, hook, after a quiet block    :", _ur(b, key, true, 1e19));

        // a listed bot (owner listing, counts 6 h later): base fee + 1% fine, 65/35 split
        address[] memory bots = new address[](1);
        bots[0] = botEoa;
        vm.prank(owner);
        registry.setBotTypes(bots, ILFBotRegistry.BotType.Mev);
        vm.warp(vm.getBlockTimestamp() + 6 hours + 1);
        _next();
        _ur(a, key, false, 1e19); // someone opens the block
        hooked = _ur(botEoa, key, true, 1e19);
        _log("UR swap, hook, listed bot (fined)     :", hooked);
        assertLt(hooked, 340_000, "fined swap");
        _next();
        _log("UR swap, hook, listed bot, again      :", _ur(botEoa, key, false, 1e19));

        // liquidity through PositionManager: mint, collect after the anti-JIT window and a day
        // of the reward stream, burn
        _next();
        (uint256 idP, uint256 g) = _mint(lp, plainKey, 1e21);
        _log("PM mint, no hook                      :", g);
        uint256 idH;
        (idH, g) = _mint(lp, key, 1e21);
        _log("PM mint, hook (new position)          :", g);
        assertLt(g, 450_000, "mint");
        for (uint256 i; i < 3; i++) {
            _next();
            _ur(a, key, true, 1e19);
            _ur(a, plainKey, true, 1e19);
            _next();
            _ur(b, key, false, 1e19);
            _ur(b, plainKey, false, 1e19);
        }
        _ur(botEoa, key, true, 1e19); // one more fined swap so the stream holds rewards
        vm.roll(vm.getBlockNumber() + 60);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _log("PM collect, no hook                   :", _collect(lp, plainKey, idP));
        g = _collect(lp, key, idH);
        _log("PM collect, hook, with LP reward      :", g);
        assertLt(g, 260_000, "collect with a reward");
        _next();
        _log("PM collect, hook, no reward           :", _collect(lp, key, idH));
        _next();
        _log("PM burn, no hook                      :", _burn(lp, plainKey, idP));
        g = _burn(lp, key, idH);
        _log("PM burn, hook                         :", g);
        assertLt(g, 230_000, "burn");
    }
}
