// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {console} from "forge-std/console.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {Actions} from "v4-periphery/libraries/Actions.sol";
import {IV4Router} from "v4-periphery/interfaces/IV4Router.sol";

import {FairFlowHook, FAIRFLOW_HOOK_FLAGS} from "../../src/fairflow-lf/FairFlowHook.sol";
import {FairFlowToken} from "./FairFlow.t.sol";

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

/// @notice Steady-state user transaction gas through live Universal Router and PositionManager on
///         an Ethereum mainnet fork, comparing FairFlow-LF against a hookless Uniswap v4 pool.
contract FairFlowGasTest is Test {
    IPoolManager internal constant MANAGER =
        IPoolManager(0x000000000004444c5dc75cB358380D2e3dE08A90);
    IPM internal constant PM = IPM(0xbD216513d74C8cf14cf4747E6AaA6420FF64ee9e);
    IUR internal constant UR = IUR(0x66a9893cC07D91D95644AEDD05D03f95e1dBA8Af);
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    FairFlowToken internal t0;
    FairFlowToken internal t1;
    FairFlowHook internal hook;
    PoolKey internal key;
    PoolKey internal plainKey;

    address internal owner = makeAddr("gasOwner");
    address internal treasury = makeAddr("gasTreasury");
    address internal lp = makeAddr("gasLp");
    address internal a = makeAddr("gasTraderA");
    address internal b = makeAddr("gasTraderB");

    function setUp() public {
        vm.createSelectFork(vm.envOr("ETH_RPC_URL", string("https://ethereum-rpc.publicnode.com")));
        FairFlowToken x = new FairFlowToken("X", 18);
        FairFlowToken y = new FairFlowToken("Y", 18);
        (t0, t1) = address(x) < address(y) ? (x, y) : (y, x);

        address addr = address(FAIRFLOW_HOOK_FLAGS | (uint160(0x4242) << 144));
        deployCodeTo(
            "FairFlowHook.sol:FairFlowHook",
            abi.encode(MANAGER, owner, treasury, address(0), uint256(50), uint256(1)),
            addr
        );
        hook = FairFlowHook(addr);

        key = PoolKey(Currency.wrap(address(t0)), Currency.wrap(address(t1)), 3000, 60, IHooks(addr));
        plainKey = PoolKey(
            Currency.wrap(address(t0)), Currency.wrap(address(t1)), 3000, 60, IHooks(address(0))
        );
        MANAGER.initialize(key, TickMath.getSqrtPriceAtTick(0));
        MANAGER.initialize(plainKey, TickMath.getSqrtPriceAtTick(0));

        address[3] memory who = [lp, a, b];
        for (uint256 i; i < who.length; i++) {
            _approveAll(who[i]);
        }

        _mint(lp, key, 1e22);
        _mint(lp, plainKey, 1e22);

        // Warm steady-state storage slots (treasury, blockOpen, stream, stats, totals)
        for (uint256 i; i < 4; i++) {
            _next();
            _ur(a, key, i % 2 == 0, 2e20);
            _ur(b, key, i % 2 != 0, 1e20); // triggers same-block guard in both currencies
            _ur(a, plainKey, i % 2 == 0, 2e20);
            _ur(b, plainKey, i % 2 != 0, 1e20);
        }
        // Advance past the 10-minute post-first-swap launch window for steady-state gas
        vm.warp(vm.getBlockTimestamp() + hook.LAUNCH_WINDOW());
        _next();
    }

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
        Vm.Gas memory g = vm.lastCallGas();
        uint256 refund = g.gasRefunded > 0 ? uint256(int256(g.gasRefunded)) : 0;
        uint256 cap = g.gasTotalUsed / 5;
        return g.gasTotalUsed - (refund < cap ? refund : cap);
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

    function test_gas_realPaths() public {
        _next();
        uint256 plain = _ur(a, plainKey, true, 1e19);
        uint256 hooked = _ur(a, key, true, 1e19);
        console.log("UR swap, no hook, block-open      :", plain);
        console.log("UR swap, FairFlow-LF, block-open  :", hooked);
        console.log("UR swap, overhead, block-open     :", hooked - plain);
        assertLt(hooked - plain, 55_000, "ordinary swap overhead under 55k");

        uint256 plain2 = _ur(b, plainKey, true, 1e19);
        uint256 hooked2 = _ur(b, key, true, 1e19);
        console.log("UR swap, no hook, later in block  :", plain2);
        console.log("UR swap, FairFlow-LF, later block :", hooked2);

        _next();
        _ur(a, key, true, 2e20);
        uint256 rev = _ur(b, key, false, 1e20);
        console.log("UR swap, FairFlow-LF, guard       :", rev);

        _next();
        (uint256 idP, uint256 gMintP) = _mint(lp, plainKey, 1e21);
        (uint256 idH, uint256 gMintH) = _mint(lp, key, 1e21);
        console.log("PM mint, no hook / FairFlow-LF    :", gMintP, gMintH);

        vm.roll(vm.getBlockNumber() + 60);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        console.log(
            "PM collect, no hook / with reward :", _collect(lp, plainKey, idP), _collect(lp, key, idH)
        );
        _next();
        console.log("PM collect, FairFlow-LF, no reward:", _collect(lp, key, idH));
        _next();
        console.log("PM burn, no hook / FairFlow-LF    :", _burn(lp, plainKey, idP), _burn(lp, key, idH));
    }
}
