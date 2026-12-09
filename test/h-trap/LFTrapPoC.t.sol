// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";

import {LFTrapHook} from "../../src/h-trap/LFTrapHook.sol";
import {LFTrapModule} from "../../src/h-trap/LFTrapModule.sol";
import {ILFTrapModule} from "../../src/h-trap/interfaces/ILFTrapModule.sol";
import {LFTrapSafetyTest} from "./LFTrapSafety.t.sol";

/// @notice Proofs of concept for an open issue of the 2026-11-30 review. Each test passes
///         while the issue is open: it asserts that the attack pays. (Issue 1 of that review,
///         a bot's dust position taking the LP share of a pool without LP weight, is fixed:
///         SECURITY.md issue 47, `test_fix_weightlessPool_*` in LFTrapRegression.t.sol.)
///
///   Ethereum settings (block.number, module window 3, guard block 1). A back leg two
///   blocks after the front leg is out of the guard's reach: the sandwich pays when the
///   module catches it (the gain estimate is capped at 5%), pays nearly as much as without
///   the hook when it doesn't (two wallets), the guard keeps arbitrageurs off the displaced
///   price in the block in between, and a victim in the block right before the back leg
///   doesn't help.
contract LFTrapPoCTest is LFTrapSafetyTest {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    address internal w2 = makeAddr("w2");

    // ================================================================ 2. two blocks apart

    LFTrapModule internal eModule;
    LFTrapHook internal eHook;
    PoolKey internal eKey;

    /// @dev a hook with the Ethereum config (config/ethereum.toml): block.number, anti-JIT
    ///      window 50, module window 3, guard block 1; a 1000/1000 pool, LP fee 0.05%
    function _ethPool() internal {
        eModule = new LFTrapModule(manager, registry, owner, address(0), address(0), 3);
        address addr = address(FLAGS | (uint160(0xe7e1) << 144));
        deployCodeTo(
            "LFTrapHook.sol:LFTrapHook",
            abi.encode(
                manager, eModule, owner, treasury, address(0), uint256(50), MODULE_GAS, uint256(1), _quotes()
            ),
            addr
        );
        eHook = LFTrapHook(addr);
        vm.prank(owner);
        eModule.bindHook(addr);
        eKey = _key(eHook, 500, 10);
        _initAndFill(eKey);
        _fundAll(w2);
    }

    function _noHook(uint256 v, uint256 tol) internal returns (int256) {
        _ref();
        return _run(refKey, bot, bot, _maxFront(refKey, v, tol), v, 10_000).profit0;
    }

    /// @notice front leg + victim (20% of the pool, slippage 3%) in block F, the back leg by
    ///         the same wallet in F+2: the module catches it, the hook takes its 5% estimate
    ///         and 5% on top, and the bot still keeps a profit
    function test_poc2_twoBlocksLater_moduleCaught_botStillProfits() public {
        _ethPool();
        uint256 v = 200e18;
        uint256 f = _maxFront(eKey, v, 300);
        uint256 blk = vm.getBlockNumber();
        uint256 got1 = _out1(_swapKey(eKey, bot, true, -int256(f), ""));
        _swapKey(eKey, alice, true, -int256(v), "");
        vm.roll(blk + 2);
        vm.getRecordedLogs();
        BalanceDelta b = _swapKey(eKey, bot, false, -int256(got1), "");
        PenaltyLog memory p = _penaltyLog(address(eHook));
        int256 profit = int256(uint256(uint128(b.amount0()))) - int256(f);

        console.log("no hook, wei       :");
        console.logInt(_noHook(v, 300));
        console.log("module caught, wei :");
        console.logInt(profit);
        assertEq(uint8(p.verdict), uint8(ILFTrapModule.Verdict.MevVictim), "the module caught it");
        assertEq(p.guard, 0, "out of the guard's reach");
        assertGt(profit, 0, "the sandwich pays anyway");
    }

    /// @notice the same with the back leg from a second wallet selling 99% of the front
    ///         output: no verdict (the multi-wallet check looks one block back), only the
    ///         base fee, most of the no-hook profit
    function test_poc2_twoBlocksLater_twoWallets_moduleBlind() public {
        _ethPool();
        uint256 v = 200e18;
        uint256 f = _maxFront(eKey, v, 300);
        uint256 blk = vm.getBlockNumber();
        uint256 got1 = _out1(_swapKey(eKey, bot, true, -int256(f), ""));
        _swapKey(eKey, alice, true, -int256(v), "");
        vm.roll(blk + 2);
        vm.getRecordedLogs();
        uint256 sell = got1 * 99 / 100;
        BalanceDelta b = _swapKey(eKey, w2, false, -int256(sell), "");
        PenaltyLog memory p = _penaltyLog(address(eHook));
        int256 profit =
            int256(uint256(uint128(b.amount0())) + _value0(eKey, got1 - sell)) - int256(f);
        int256 noHook = _noHook(v, 300);

        console.log("no hook, wei      :");
        console.logInt(noHook);
        console.log("module blind, wei :");
        console.logInt(profit);
        assertEq(p.guard + p.fine, 0, "no penalty, the base fee only");
        assertGt(profit, noHook / 2, "more than half of the no-hook profit");
    }

    /// @notice in the block between the legs an arbitrageur selling the bought token back is
    ///         held to the price before the front leg (1) and gains nothing; the same trade a
    ///         block later keeps its gain. Nobody undoes the displaced price before the bot does
    function test_poc2_guardKeepsArbsOffTheBotsPrice() public {
        _ethPool();
        uint256 v = 200e18;
        uint256 f = _maxFront(eKey, v, 300);
        uint256 blk = vm.getBlockNumber();
        _swapKey(eKey, bot, true, -int256(f), "");
        _swapKey(eKey, alice, true, -int256(v), "");
        uint256 x = 10e18;
        uint256 s = vm.snapshotState();
        vm.roll(blk + 1);
        uint256 outNext = uint256(uint128(_swapKey(eKey, carol, false, -int256(x), "").amount0()));
        vm.revertToState(s);
        vm.roll(blk + 2);
        uint256 outLater = uint256(uint128(_swapKey(eKey, carol, false, -int256(x), "").amount0()));

        console.log("arb out in F+1, wei:", outNext);
        console.log("arb out in F+2, wei:", outLater);
        assertLe(outNext, x, "F+1: no better than the price before the front leg");
        assertGt(outLater, x * 101 / 100, "F+2: the gain is kept");
    }

    /// @notice front leg in F, victim (3% of the pool, slippage 10%) in F+1, back leg in F+2
    ///         by a second wallet: the guard holds the back leg only to F+1's open, the price
    ///         the front leg left, and the module sees no front leg. The bot keeps a profit
    function test_poc2_frontTwoBlocksBefore_victimInBetween() public {
        _ethPool();
        uint256 v = 30e18;
        uint256 f = _maxFront(eKey, v, 1_000);
        uint256 blk = vm.getBlockNumber();
        uint256 got1 = _out1(_swapKey(eKey, bot, true, -int256(f), ""));
        vm.roll(blk + 1);
        _swapKey(eKey, alice, true, -int256(v), "");
        vm.roll(blk + 2);
        vm.getRecordedLogs();
        uint256 sell = got1 * 99 / 100;
        BalanceDelta b = _swapKey(eKey, w2, false, -int256(sell), "");
        PenaltyLog memory p = _penaltyLog(address(eHook));
        int256 profit =
            int256(uint256(uint128(b.amount0())) + _value0(eKey, got1 - sell)) - int256(f);

        console.log("front leg, wei     :", f);
        console.log("guard + fine, wei  :", p.guard + p.fine);
        console.log("bot profit, wei    :");
        console.logInt(profit);
        assertEq(uint8(p.verdict), 0, "no module verdict");
        assertGt(profit, 0, "the sandwich pays");
    }

    // ================================================================ the module window on Ethereum

    /// @dev front leg and victim (20% of the pool) in block F, the back leg by the same wallet
    ///      `later` blocks after F
    function _sameWalletBackLeg(uint256 later) internal returns (PenaltyLog memory) {
        _ethPool();
        uint256 v = 200e18;
        uint256 f = _maxFront(eKey, v, 300);
        uint256 blk = vm.getBlockNumber();
        uint256 got1 = _out1(_swapKey(eKey, bot, true, -int256(f), ""));
        _swapKey(eKey, alice, true, -int256(v), "");
        vm.roll(blk + later);
        vm.getRecordedLogs();
        _swapKey(eKey, bot, false, -int256(got1), "");
        return _penaltyLog(address(eHook));
    }

    /// @notice with the window of config/ethereum.toml (3 blocks) a back leg 3 blocks after the
    ///         front leg gets a sandwich verdict (the +3 gap seen on a live pool on 2026-12-02)
    function test_window3_backLegThreeBlocksLater_caught() public {
        PenaltyLog memory p = _sameWalletBackLeg(3);
        assertEq(uint8(p.verdict), uint8(ILFTrapModule.Verdict.MevVictim), "sandwich verdict");
        assertGt(p.fine, 0, "fined");
    }

    /// @notice 4 blocks later the back leg is past the window (and the guard): base fee only
    function test_window3_backLegFourBlocksLater_free() public {
        PenaltyLog memory p = _sameWalletBackLeg(4);
        assertEq(p.guard + p.fine, 0, "base fee only");
    }
}
