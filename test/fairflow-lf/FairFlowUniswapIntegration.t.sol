// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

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

import {FairFlowBaseTest} from "./FairFlow.t.sol";

interface IPositionManager {
    function modifyLiquidities(bytes calldata unlockData, uint256 deadline) external payable;
    function nextTokenId() external view returns (uint256);
}

interface IPermit2 {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

/// @dev Universal Router 2.1.1+ SWAP_EXACT_IN_SINGLE includes `minHopPriceX36` before `hookData`.
struct ExactInputSingleParamsV21 {
    PoolKey poolKey;
    bool zeroForOne;
    uint128 amountIn;
    uint128 amountOutMinimum;
    uint256 minHopPriceX36;
    bytes hookData;
}

interface IUniversalRouter {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline)
        external
        payable;
}

/// @notice Integration tests against live Uniswap v4 PositionManager, Universal Router, and
///         V4Quoter on Ethereum mainnet fork (or Robinhood Chain fork if FORK_ROBINHOOD=true).
contract FairFlowUniswapIntegrationTest is FairFlowBaseTest {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    bool internal immutable ROBINHOOD = vm.envOr("FORK_ROBINHOOD", false);
    IPositionManager internal immutable PM = IPositionManager(
        ROBINHOOD
            ? 0x58daec3116aae6D93017bAAea7749052E8a04fA7
            : 0xbD216513d74C8cf14cf4747E6AaA6420FF64ee9e
    );
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    IUniversalRouter internal immutable UR = IUniversalRouter(
        ROBINHOOD
            ? 0x204FAca1764B154221e35c0d20aBb3c525710498
            : 0x66a9893cC07D91D95644AEDD05D03f95e1dBA8Af
    );
    IV4Quoter internal immutable QUOTER = IV4Quoter(
        ROBINHOOD
            ? 0x8Dc178eFB8111BB0973Dd9d722ebeFF267c98F94
            : 0x52F0E24D1c21C8A0cB1e5a5dD6198556BD9E1203
    );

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
        p[0] = abi.encode(key, lo, hi, liq, type(uint128).max, type(uint128).max, who, bytes(""));
        p[1] = abi.encode(key.currency0, key.currency1);
        _pm(who, abi.encodePacked(uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR)), p);
    }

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
        params[0] = ROBINHOOD
            ? abi.encode(
                ExactInputSingleParamsV21(key, zeroForOne, amountIn, minOut, 0, bytes(""))
            )
            : abi.encode(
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

    function _swapTo(address who, bool zeroForOne, int24 tick) internal {
        vm.prank(who, who);
        router.swap(
            key,
            SwapParams(zeroForOne, -int256(1e24), TickMath.getSqrtPriceAtTick(tick)),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
    }

    // ================================================================ PositionManager

    function test_pm_collectPaysPoolFeesAndMevRewardsAutomatically() public {
        _approveAll(lp);
        uint256 id = _mint(lp, TickMath.minUsableTick(10), TickMath.maxUsableTick(10), LIQ);

        // Trigger same-block guard MEV capture
        _swap(alice, true, 5e19);
        vm.getRecordedLogs();
        _swap(bot, false, 2e19);
        MevLog memory m = _mevLog(address(hook));
        assertGt(m.lpShare, 0);

        _setBlock(START_BLOCK + JIT_WINDOW + 1);
        vm.warp(vm.getBlockTimestamp() + 1 days);

        uint256 before0 = t0.balanceOf(lp);
        vm.getRecordedLogs();
        _collectCall(lp, id);
        (uint256 paid0,) = _rewardPaidLast(address(hook));
        assertApproxEqRel(paid0, m.lpShare / 2, 0.01e18, "half of LP share (2 equal positions)");
        assertGt(t0.balanceOf(lp) - before0, paid0, "wallet received LP fees + MEV reward");
    }

    /// Collecting fees inside jitWindow never reverts.
    function test_pm_collectInsideJitWindow_succeedsWithPoolFees() public {
        _approveAll(lp);
        uint256 id = _mint(lp, TickMath.minUsableTick(10), TickMath.maxUsableTick(10), LIQ);
        _swap(alice, true, 1e19);
        _setBlock(START_BLOCK + 1);
        _swap(bob, false, 1e19);

        uint256 before = t0.balanceOf(lp) + t1.balanceOf(lp);
        _collectCall(lp, id);
        assertGt(t0.balanceOf(lp) + t1.balanceOf(lp), before, "pool fees collected immediately");
    }

    /// Burning a position that went 100% one-sided inside jitWindow always succeeds with no revert.
    function test_pm_burnOneSidedInsideJitWindow_succeedsImmediately() public {
        _approveAll(lp);
        uint256 id = _mint(lp, 60, 600, LIQ / 10);
        _swapTo(alice, false, 700);
        _setBlock(START_BLOCK + 1);
        _swapTo(bob, true, 300);
        _setBlock(START_BLOCK + 2);
        _swapTo(carol, false, 700);

        uint256 before1 = t1.balanceOf(lp);
        _burnCall(lp, id);
        assertGt(t1.balanceOf(lp), before1, "one-sided position burned immediately with no lockup");
    }

    /// Burning an NFT automatically delivers accrued MEV rewards in the same transaction.
    function test_pm_burnPaysFinalMevRewards() public {
        _approveAll(lp);
        uint256 id = _mint(lp, TickMath.minUsableTick(10), TickMath.maxUsableTick(10), LIQ);
        _swap(alice, true, 5e19);
        _swap(bot, false, 2e19);
        _setBlock(START_BLOCK + JIT_WINDOW + 1);
        vm.warp(vm.getBlockTimestamp() + 1 days);

        vm.getRecordedLogs();
        _burnCall(lp, id);
        (uint256 paid0,) = _rewardPaidLast(address(hook));
        assertGt(paid0, 0, "MEV rewards automatically paid on NFT burn");
    }

    // ================================================================ Universal Router + V4Quoter

    function test_ur_ordinarySwap_matchesV4QuoterExactly() public {
        address trader = makeAddr("urTrader");
        _approveAll(trader);
        uint256 q = _quote(true, 1e18);
        _setBlock(START_BLOCK + 1);
        uint256 out = _urSwap(trader, true, 1e18, uint128(q));
        assertEq(out, q, "executed at exact V4Quoter quote");
    }

    function test_ur_nextBlockReversal_matchesQuoteExactly() public {
        address trader = makeAddr("urTrader");
        _approveAll(trader);
        _swap(alice, true, 5e19); // big move in block N
        _setBlock(START_BLOCK + 1); // next block N+1: clean
        uint256 q = _quote(false, 1e18);
        uint256 out = _urSwap(trader, false, 1e18, uint128(q));
        assertEq(out, q, "next-block reverse swap pays zero guard and matches quote exactly");
    }

    function test_ur_sameBlockReversal_revertsOnSlippageLimit() public {
        address trader = makeAddr("urTrader");
        _approveAll(trader);
        _setBlock(START_BLOCK + 1);
        _swap(alice, true, 1e20); // sharp move in same block (~+18% in trader's favour)

        // Demanding the unguarded post-move price (> blockOpen) reverts on router slippage
        vm.expectRevert();
        this.urSwapExternal(trader, false, 1e18, 1.05e18);

        // V4Quoter in the same block reflects FairFlowGuard exactly (~99.8% of blockOpen)
        uint256 qGuarded = _quote(false, 1e18);
        assertLt(qGuarded, 1e18, "capped below block-open price");
        assertGt(qGuarded, 0.997e18, "honest trader still receives ~99.8% of block-open price");
        uint256 out = _urSwap(trader, false, 1e18, uint128(qGuarded));
        assertEq(out, qGuarded, "executed at exact guarded V4Quoter quote");
    }

    function test_ur_largeSurgeSwap_matchesV4QuoterExactly() public {
        address trader = makeAddr("urWhale");
        _approveAll(trader);
        _setBlock(START_BLOCK + 1);
        // Large 3%-of-pool swap triggers anti-LVR surge fee; V4Quoter matches execution 1:1
        uint256 q = _quote(true, 3e19);
        uint256 out = _urSwap(trader, true, 3e19, uint128(q));
        assertEq(out, q, "large surge swap matches V4Quoter 1:1");
    }

    function test_ur_firstSwapOnNewPool_quotesExactLaunchFee() public {
        PoolKey memory fresh = _key(hook, 3000, 60);
        _initAndFill(fresh);
        address trader = makeAddr("urFirst");
        _approveAll(trader);

        // V4Quoter simulates the opening 5% launch fee + 0.2% base fee accurately before first swap
        (uint256 q,) = QUOTER.quoteExactInputSingle(
            IV4Quoter.QuoteExactSingleParams(fresh, true, 1e18, bytes(""))
        );
        assertLt(q, 0.95e18, "quote includes 5% opening launch surcharge");
        assertGt(q, 0.94e18, "quote matches ~5.2% + 0.3% LP fee");

        // Execute through live Universal Router against the new pool
        PoolKey memory prevKey = key;
        key = fresh;
        uint256 out = _urSwap(trader, true, 1e18, uint128(q));
        key = prevKey;
        assertEq(out, q, "first swap on brand-new pool matches V4Quoter 1:1");
    }

    function urSwapExternal(address who, bool zeroForOne, uint128 amountIn, uint128 minOut)
        external
        returns (uint256)
    {
        return _urSwap(who, zeroForOne, amountIn, minOut);
    }
}
