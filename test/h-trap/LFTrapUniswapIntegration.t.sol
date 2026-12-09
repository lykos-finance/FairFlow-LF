// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {console} from "forge-std/console.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {SwapParams} from "v4-core/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/test/PoolSwapTest.sol";
import {Actions} from "v4-periphery/libraries/Actions.sol";
import {IV4Router} from "v4-periphery/interfaces/IV4Router.sol";
import {IV4Quoter} from "v4-periphery/interfaces/IV4Quoter.sol";

import {LFTrapHook} from "../../src/h-trap/LFTrapHook.sol";
import {ILFBotRegistry} from "../../src/h-trap/interfaces/ILFBotRegistry.sol";
import {LFTrapTest} from "./LFTrap.t.sol";

/// @dev the two PositionManager functions used here (its full interface pulls in permit2)
interface IPositionManager {
    function modifyLiquidities(bytes calldata unlockData, uint256 deadline) external payable;
    function nextTokenId() external view returns (uint256);
}

interface IPermit2 {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

interface IUniversalRouter {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline)
        external
        payable;
}

/// @notice The hook through the contracts the Uniswap interface and wallets use: the v4
///         PositionManager (mint, collect, decrease, burn) and the Universal Router plus V4Quoter
///         (swaps), live on the Ethereum mainnet fork.
contract LFTrapUniswapIntegrationTest is LFTrapTest {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    IPositionManager internal constant PM =
        IPositionManager(0xbD216513d74C8cf14cf4747E6AaA6420FF64ee9e);
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    IUniversalRouter internal constant UR =
        IUniversalRouter(0x66a9893cC07D91D95644AEDD05D03f95e1dBA8Af);
    IV4Quoter internal constant QUOTER = IV4Quoter(0x52F0E24D1c21C8A0cB1e5a5dD6198556BD9E1203);

    address internal lp = makeAddr("pmLp");

    function _approveAll(address who) internal {
        vm.etch(who, "");
        t0.mint(who, 1e24);
        t1.mint(who, 1e24);
        vm.startPrank(who);
        t0.approve(PERMIT2, type(uint256).max);
        t1.approve(PERMIT2, type(uint256).max);
        IPermit2(PERMIT2).approve(address(t0), address(PM), type(uint160).max, type(uint48).max);
        IPermit2(PERMIT2).approve(address(t1), address(PM), type(uint160).max, type(uint48).max);
        IPermit2(PERMIT2).approve(address(t0), address(UR), type(uint160).max, type(uint48).max);
        IPermit2(PERMIT2).approve(address(t1), address(UR), type(uint160).max, type(uint48).max);
        vm.stopPrank();
    }

    function _pm(address who, bytes memory actions, bytes[] memory params) internal {
        vm.prank(who, who);
        PM.modifyLiquidities(abi.encode(actions, params), vm.getBlockTimestamp() + 1 hours);
    }

    function _mint(address who, int24 lo, int24 hi, uint256 liq) internal returns (uint256 id) {
        id = PM.nextTokenId();
        bytes[] memory p = new bytes[](2);
        p[0] = abi.encode(
            key, lo, hi, liq, type(uint128).max, type(uint128).max, who, bytes("")
        );
        p[1] = abi.encode(key.currency0, key.currency1);
        _pm(who, abi.encodePacked(uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR)), p);
    }

    /// @dev what the Uniswap interface sends for "collect fees"
    function _collectCall(address who, uint256 id) internal {
        bytes[] memory p = new bytes[](2);
        p[0] = abi.encode(id, uint256(0), uint128(0), uint128(0), bytes(""));
        p[1] = abi.encode(key.currency0, key.currency1, who);
        _pm(who, abi.encodePacked(uint8(Actions.DECREASE_LIQUIDITY), uint8(Actions.TAKE_PAIR)), p);
    }

    function _burnCall(address who, uint256 id) internal {
        bytes[] memory p = new bytes[](2);
        p[0] = abi.encode(id, uint128(0), uint128(0), bytes(""));
        p[1] = abi.encode(key.currency0, key.currency1, who);
        _pm(who, abi.encodePacked(uint8(Actions.BURN_POSITION), uint8(Actions.TAKE_PAIR)), p);
    }

    function _balances(address who) internal view returns (uint256) {
        return t0.balanceOf(who) + t1.balanceOf(who);
    }

    function _rewardPaidTo(bytes32 salt) internal returns (uint256 total) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (
                logs[i].emitter == address(hook)
                    && logs[i].topics[0] == LFTrapHook.LpRewardPaid.selector
                    && address(uint160(uint256(logs[i].topics[3]))) == address(PM)
            ) {
                (bytes32 s, uint256 a0, uint256 a1) = abi.decode(logs[i].data, (bytes32, uint256, uint256));
                if (s == salt) total += a0 + a1;
            }
        }
    }

    // ================================================================ PositionManager

    /// mint through PositionManager, a fined swap, a day later "collect fees": the NFT owner
    /// gets the pool fees and the LP reward
    function test_pm_collectAfterWindow_paysFeesAndReward() public {
        _approveAll(lp);
        int24 lo = TickMath.minUsableTick(10);
        int24 hi = TickMath.maxUsableTick(10);
        uint256 id = _mint(lp, lo, hi, LIQ);
        _list(bot, ILFBotRegistry.BotType.Mev);
        _swap(bot, true, 1e19);
        uint256 lpShare = _owed(true);
        assertGt(lpShare, 0);

        _setArbBlock(START_BLOCK + DONATE_INTERVAL + 1);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 before = _balances(lp);
        vm.getRecordedLogs();
        _collectCall(lp, id);
        uint256 reward = _rewardPaidTo(bytes32(id));
        // two equal full-range positions (setUp's and this one): about half the LP share
        assertApproxEqRel(reward, lpShare / 2, 0.01e18, "half of the LP share");
        assertGt(_balances(lp) - before, reward, "fees + reward arrived in the wallet");
    }

    /// "collect fees" inside the anti-JIT window after an add, with fees accrued: reverts with
    /// the hook's CollectTooSoon(readyBlock) (the clawback would leave PositionManager a
    /// negative principal, which it rejects with an opaque SafeCastOverflow). After the window
    /// it works.
    function test_pm_collectInsideWindow_revertsUntilWindowEnds() public {
        _approveAll(lp);
        int24 lo = TickMath.minUsableTick(10);
        int24 hi = TickMath.maxUsableTick(10);
        uint256 id = _mint(lp, lo, hi, LIQ);
        _swap(alice, true, 1e19); // pool fees accrue to the position
        _setArbBlock(START_BLOCK + 1);
        _swap(bob, false, 1e19);

        vm.expectRevert(_collectTooSoon(address(hook), START_BLOCK + DONATE_INTERVAL));
        this.collectExternal(lp, id);

        _setArbBlock(START_BLOCK + DONATE_INTERVAL);
        uint256 before = _balances(lp);
        _collectCall(lp, id);
        assertGt(_balances(lp), before, "fees collected after the window");
    }

    function collectExternal(address who, uint256 id) external {
        _collectCall(who, id);
    }

    function burnExternal(address who, uint256 id) external {
        _burnCall(who, id);
    }

    /// a balanced position can be withdrawn (burned) inside the window: its principal in each
    /// currency is far above the fees the clawback takes
    function test_pm_burnBalancedInsideWindow_works() public {
        _approveAll(lp);
        uint256 id = _mint(lp, TickMath.minUsableTick(10), TickMath.maxUsableTick(10), LIQ);
        _swap(alice, true, 1e19);
        _setArbBlock(START_BLOCK + 1);
        uint256 before = _balances(lp);
        _burnCall(lp, id);
        assertGt(_balances(lp), before + 1e21, "principal back");
    }

    /// @dev swap `who`'s tokens until the price reaches `tick` (exact in, large amount)
    function _swapTo(address who, bool zeroForOne, int24 tick) internal {
        vm.prank(who, who);
        router.swap(
            key,
            SwapParams(zeroForOne, -int256(1e24), TickMath.getSqrtPriceAtTick(tick)),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    /// a position that ends one-sided (all token1) but earned token0 fees, burned inside the
    /// window: principal0 = 0 < fees0, CollectTooSoon until the window ends
    function test_pm_burnOneSidedInsideWindow_revertsUntilWindowEnds() public {
        _approveAll(lp);
        uint256 id = _mint(lp, 60, 600, LIQ / 10); // above the price: token0 only
        _swapTo(alice, false, 700); // price through and above the range: all token1
        _setArbBlock(START_BLOCK + 1);
        _swapTo(bob, true, 300); // back into the range: token0 fees accrue to the position
        _setArbBlock(START_BLOCK + 2);
        _swapTo(carol, false, 700); // above the range again: all token1, token0 fees kept
        (, int24 tick,,) = manager.getSlot0(key.toId());
        assertGe(tick, 600, "price above the range");

        vm.expectRevert(_collectTooSoon(address(hook), START_BLOCK + DONATE_INTERVAL));
        this.burnExternal(lp, id);

        _setArbBlock(START_BLOCK + DONATE_INTERVAL);
        uint256 before = t1.balanceOf(lp);
        _burnCall(lp, id);
        assertGt(t1.balanceOf(lp), before, "withdrawn after the window");
    }

    // ================================================================ Universal Router + quoter

    function _urSwap(address who, bool zeroForOne, uint128 amountIn, uint128 minOut)
        internal
        returns (uint256 out)
    {
        (Currency cIn, Currency cOut) =
            zeroForOne ? (key.currency0, key.currency1) : (key.currency1, key.currency0);
        bytes memory actions = abi.encodePacked(
            uint8(Actions.SWAP_EXACT_IN_SINGLE), uint8(Actions.SETTLE_ALL), uint8(Actions.TAKE_ALL)
        );
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            IV4Router.ExactInputSingleParams(key, zeroForOne, amountIn, minOut, bytes(""))
        );
        params[1] = abi.encode(cIn, uint256(amountIn));
        params[2] = abi.encode(cOut, uint256(minOut));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(actions, params);
        IERC20 tOut = IERC20(Currency.unwrap(cOut));
        uint256 before = tOut.balanceOf(who);
        vm.prank(who, who);
        UR.execute(abi.encodePacked(bytes1(0x10)), inputs, vm.getBlockTimestamp() + 1 hours);
        out = tOut.balanceOf(who) - before;
    }

    function _quote(bool zeroForOne, uint128 amountIn) internal returns (uint256 out) {
        (out,) = QUOTER.quoteExactInputSingle(
            IV4Quoter.QuoteExactSingleParams(key, zeroForOne, amountIn, bytes(""))
        );
    }

    /// an ordinary swap through the Universal Router gets exactly the V4Quoter's quote (base
    /// fee included); the quote taken in an earlier block is still exact
    function test_ur_ordinarySwap_matchesQuote() public {
        address trader = makeAddr("urTrader");
        _approveAll(trader);
        uint256 q = _quote(true, 1e18);
        _setArbBlock(START_BLOCK + 1);
        uint256 out = _urSwap(trader, true, 1e18, uint128(q));
        assertEq(out, q, "executed exactly at the quote");
    }

    /// a swap that reverses an earlier move in its block pays more than a quote from the block
    /// before; with the quote as its minimum the router reverts, the trader loses nothing
    function test_ur_reversalInDisturbedBlock_revertsOnSlippage() public {
        address trader = makeAddr("urTrader");
        _approveAll(trader);
        uint256 q = _quote(false, 1e18);
        _setArbBlock(START_BLOCK + 1);
        _swap(alice, true, 1e20); // someone moves the price 21% at the start of the block
        vm.expectRevert();
        this.urSwapExternal(trader, false, 1e18, uint128(q * 99 / 100));
    }

    function urSwapExternal(address who, bool zeroForOne, uint128 amountIn, uint128 minOut)
        external
        returns (uint256)
    {
        return _urSwap(who, zeroForOne, amountIn, minOut);
    }
}
