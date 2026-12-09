// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";
import {Vm, VmSafe} from "forge-std/Vm.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {FullMath} from "v4-core/libraries/FullMath.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {ModifyLiquidityParams} from "v4-core/types/PoolOperation.sol";
import {SqrtPriceMath} from "v4-core/libraries/SqrtPriceMath.sol";

import {LFTrapHook} from "../../src/h-trap/LFTrapHook.sol";
import {LFTrapModule} from "../../src/h-trap/LFTrapModule.sol";
import {ILFTrapModule} from "../../src/h-trap/interfaces/ILFTrapModule.sol";
import {ILFBotRegistry} from "../../src/h-trap/interfaces/ILFBotRegistry.sol";
import {LFTrapTest, MockFeed} from "./LFTrap.t.sol";

/// @dev burns whatever gas it gets, then reverts
contract GasBurnerModule {
    function inspect(ILFTrapModule.SwapInfo calldata) external view returns (uint256) {
        uint256 x;
        while (gasleft() > 0) x++;
        return x;
    }
}

/// @notice Safety properties: a sandwich loses money, LP principal can't be taken or locked,
///         the module stays within its gas budget, registry roles stay within their limits.
contract LFTrapSafetyTest is LFTrapTest {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    PoolKey internal refKey; // same fee and spacing as `key`, no hook

    function _ref() internal {
        if (Currency.unwrap(refKey.currency0) != address(0)) return;
        refKey = _key(LFTrapHook(address(0)), 500, 10);
        _initAndFill(refKey);
    }

    // ================================================================ 1. sandwich economics

    struct PnL {
        uint256 front0; // token0 the bot spent on the front leg
        uint256 got1; // token1 it got
        uint256 back0; // token0 the back leg returned
        uint256 left1; // token1 it kept
        int256 profit0; // in token0, what it kept valued at the final pool price
        uint256 victimLoss1; // token1 the victim got less than without the sandwich
        uint256 penalty0; // hook fee on the back leg
    }

    /// @dev token1 amount in token0 at the pool's current price
    function _value0(PoolKey memory k, uint256 amt1) internal view returns (uint256) {
        (uint160 sp,,,) = manager.getSlot0(k.toId());
        return FullMath.mulDiv(FullMath.mulDiv(amt1, 1 << 96, sp), 1 << 96, sp);
    }

    function _out1(BalanceDelta d) internal pure returns (uint256) {
        return uint256(uint128(d.amount1()));
    }

    function _quote(PoolKey memory k, uint256 v) internal returns (uint256 out) {
        uint256 s = vm.snapshotState();
        out = _out1(_swapKey(k, alice, true, -int256(v), ""));
        vm.revertToState(s);
    }

    function _victimOutAfter(PoolKey memory k, uint256 f, uint256 v) internal returns (uint256 o) {
        uint256 s = vm.snapshotState();
        _swapKey(k, bot, true, -int256(f), "");
        o = _out1(_swapKey(k, alice, true, -int256(v), ""));
        vm.revertToState(s);
    }

    /// @dev the biggest front leg the victim's slippage limit lets through
    function _maxFront(PoolKey memory k, uint256 v, uint256 tolBps) internal returns (uint256 lo) {
        uint256 minOut = _quote(k, v) * (10_000 - tolBps) / 10_000;
        uint256 hi = 400e18;
        for (uint256 i; i < 40 && hi - lo > 1e15; i++) {
            uint256 mid = (lo + hi) / 2;
            if (_victimOutAfter(k, mid, v) >= minOut) lo = mid;
            else hi = mid;
        }
    }

    /// @dev front by `fw`, victim alice, back by `bw` selling `sellBps` of the front output
    function _run(PoolKey memory k, address fw, address bw, uint256 f, uint256 v, uint256 sellBps)
        internal
        returns (PnL memory p)
    {
        uint256 s = vm.snapshotState();
        uint256 q = _quote(k, v);
        p.front0 = f;
        p.got1 = _out1(_swapKey(k, fw, true, -int256(f), ""));
        p.victimLoss1 = q - _out1(_swapKey(k, alice, true, -int256(v), ""));
        uint256 sell = p.got1 * sellBps / 10_000;
        p.left1 = p.got1 - sell;
        vm.getRecordedLogs();
        BalanceDelta b = _swapKey(k, bw, false, -int256(sell), "");
        p.back0 = uint256(uint128(b.amount0()));
        if (address(k.hooks) == address(hook)) {
            p.penalty0 = _penaltyFee(address(hook));
        }
        p.profit0 = int256(p.back0 + _value0(k, p.left1)) - int256(f);
        vm.revertToState(s);
    }

    function _bps(int256 x, uint256 base) internal pure returns (int256) {
        return x * 10_000 / int256(base);
    }

    struct Row {
        uint256 v;
        uint256 fRef;
        uint256 fHook;
        PnL ref;
        PnL caught;
        PnL twoExact;
        PnL evade;
    }

    function _row(uint256 v, uint256 tolBps) internal returns (Row memory r) {
        r.v = v;
        r.fRef = _maxFront(refKey, v, tolBps);
        r.fHook = _maxFront(key, v, tolBps);
        if (r.fRef != 0) r.ref = _run(refKey, bot, bot, r.fRef, v, 10_000);
        if (r.fHook == 0) return r;
        r.caught = _run(key, bot, bot, r.fHook, v, 10_000); // one wallet
        r.twoExact = _run(key, bot, carol, r.fHook, v, 10_000); // two wallets, exact unwind
        r.evade = _run(key, bot, carol, r.fHook, v, 9_800); // two wallets, sells 98%
    }

    function _log(Row memory r) internal pure {
        console.log("victim buys, token0 (reserves 1000):", r.v / 1e15, "/1000");
        console.log("  front leg  no hook / hook        :", r.fRef / 1e15, r.fHook / 1e15);
        console.log("  victim loss, token1 / 1000       :", r.ref.victimLoss1 / 1e15);
        console.log("  bot profit, no hook, token0/1e6  :");
        console.logInt(r.ref.profit0 / 1e12);
        console.log("  bot profit, caught (1 wallet)    :");
        console.logInt(r.caught.profit0 / 1e12);
        console.log("  bot profit, caught (2 wallets)   :");
        console.logInt(r.twoExact.profit0 / 1e12);
        console.log("  bot profit, evading (2w, 98%)    :");
        console.logInt(r.evade.profit0 / 1e12);
        console.log("  penalty, token0/1e6               :", r.caught.penalty0 / 1e12);
    }

    /// @notice An optimal same-block sandwich, victim slippage limit 0.5%. Before the
    ///         block-open guard the flat 1% fine lost to victims moving the price by more than
    ///         ~1.3%, and a bot selling 98% from a second wallet wasn't caught at all. Now every
    ///         variant loses at every size: the guard takes the back leg's gain whatever the
    ///         wallets, and the fine comes on top (docs/h-trap/DESIGN.md).
    function test_safety_sandwichEconomics_tol50() public {
        _ref();
        uint256[4] memory sizes = [uint256(1e18), 3e18, 10e18, 30e18];
        Row[4] memory rows;
        for (uint256 i; i < 4; i++) {
            rows[i] = _row(sizes[i], 50);
            _log(rows[i]);
        }
        for (uint256 i; i < 4; i++) {
            assertGt(rows[i].ref.profit0, i == 0 ? type(int256).min : int256(0), "pays without the hook");
            assertLt(rows[i].caught.profit0, 0, "same wallet: loses");
            assertLt(rows[i].twoExact.profit0, 0, "two wallets, exact unwind: loses");
            assertLt(rows[i].evade.profit0, 0, "two wallets, 98%: loses");
            assertGt(rows[i].evade.penalty0, 0, "the evader pays the guard");
        }
    }

    function test_safety_sandwichEconomics_tol100() public {
        _ref();
        uint256[4] memory sizes = [uint256(1e18), 3e18, 10e18, 30e18];
        for (uint256 i; i < 4; i++) {
            _log(_row(sizes[i], 100));
        }
    }

    /// @notice The module still misses the evading back leg (no verdict), the guard doesn't:
    ///         it is held to the block-open price and fined on top
    function test_safety_evadingBackLeg_heldToBlockOpen() public {
        BalanceDelta f = _swap(bot, true, 5e18);
        _swap(alice, true, 1e19);
        vm.getRecordedLogs();
        _swapKey(key, carol, false, -int256(_out1(f) * 9_800 / 10_000), "");
        PenaltyLog memory p = _penaltyLog(address(hook));
        assertEq(uint8(p.verdict), 0, "no module verdict");
        assertGt(p.guard, 0, "guard took the gain");
        assertGt(p.fine, 0, "and a fine");
        assertEq(p.lpShare, (p.guard + p.fine) * 6_500 / 10_000, "no verdict: 65% LPs");
    }

    // ================================================================ 2. module gas

    /// @dev `n` exact-output buys of 1 token1 by `w`: every one can be the front leg of a back
    ///      leg that sells 1 token1, none has a victim after it
    function _pad(address w, uint256 n) internal {
        for (uint256 i; i < n; i++) {
            _swapKey(key, w, true, int256(1e18), "");
        }
    }

    function _moduleFailed() internal returns (bool failed, uint256 penalty) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(hook)) continue;
            if (logs[i].topics[0] == LFTrapHook.ModuleFailed.selector) failed = true;
            if (logs[i].topics[0] == LFTrapHook.Penalty.selector) {
                (,, penalty,,) = abi.decode(
                    logs[i].data, (ILFTrapModule.Verdict, address, uint256, address, uint256)
                );
            }
        }
    }

    /// @notice Worst ring for the multi-wallet phase: 15 matching front candidates by one
    ///         wallet, no victim between them, so every candidate rescans the newer records
    ///         (~150 external reads of the hook), then both Chainlink feeds and the sequencer
    ///         feed. Must stay under MODULE_GAS = 300k or the swap silently gets the base fee.
    function test_safety_moduleGas_worstRing_withFeeds() public {
        address w = makeAddr("padder");
        _fundAll(w);
        _setFeeds(1e8, 1e8, 60);
        _pad(w, 15);
        vm.getRecordedLogs();
        _swapKey(key, carol, false, -int256(1e18), "");
        (bool failed,) = _moduleFailed();
        assertFalse(failed, "module ran out of gas");
    }

    /// @notice The same, with the victim placed right after the first front candidate: found
    ///         only after the 14 newer candidates were scanned
    function test_safety_moduleGas_worstRing_victimLast() public {
        address w = makeAddr("padder");
        _fundAll(w);
        _pad(w, 1);
        _swap(alice, true, 1e19);
        _pad(w, 14);
        vm.getRecordedLogs();
        _swapKey(key, carol, false, -int256(1e18), "");
        (bool failed, uint256 penalty) = _moduleFailed();
        assertFalse(failed, "module ran out of gas");
        assertGt(penalty, 0, "sandwich still found");
    }

    /// @notice gas of one plain swap: no hook vs the trap (no penalty, empty and full ring)
    /// @dev `vm.lastCallGas().gasTotalUsed`, read raw: this forge-std's `Vm.Gas` has more fields
    ///      than the installed forge returns, and the IR pipeline's decoder rejects the answer
    function _lastGasUsed() internal view returns (uint256) {
        (bool ok, bytes memory r) =
            address(vm).staticcall(abi.encodeWithSelector(VmSafe.lastCallGas.selector));
        require(ok && r.length >= 5 * 32, "lastCallGas");
        (, uint64 used,,,) = abi.decode(r, (uint64, uint64, uint64, int64, uint64));
        return used;
    }

    function test_safety_swapGas() public {
        _ref();
        _swapKey(refKey, alice, true, -int256(1e18), "");
        uint256 gRef = _lastGasUsed();
        _swapKey(key, alice, true, -int256(1e18), "");
        uint256 gEmpty = _lastGasUsed();
        address[4] memory who = [alice, carol, bob, bot];
        for (uint256 i; i < 16; i++) {
            _swapKey(key, who[i % 4], i % 3 == 0, -int256(1e18 + i * 1e17), "");
        }
        _swapKey(key, alice, true, -int256(1e18), "");
        uint256 gFull = _lastGasUsed();
        console.log("swap gas, no hook        :", gRef);
        console.log("swap gas, trap, 1st swap :", gEmpty);
        console.log("swap gas, trap, full ring:", gFull);
    }

    // ================================================================ 3. LP principal

    struct Lp {
        address who;
        int24 lo;
        int24 hi;
        bytes32 salt;
        uint256 liq;
    }

    function _lps() internal returns (Lp[3] memory l) {
        l[0] = Lp(makeAddr("lpWide"), -887_270, 887_270, bytes32(uint256(0xa)), 0);
        l[1] = Lp(makeAddr("lpMid"), -600, 600, bytes32(uint256(0xb)), 0);
        l[2] = Lp(makeAddr("lpNarrow"), -50, 50, bytes32(uint256(0xc)), 0);
        for (uint256 i; i < 3; i++) {
            _fundAll(l[i].who);
        }
    }

    /// @dev what Pool.modifyLiquidity pays out for removing `liq`, fees aside
    function _principal(Lp memory l, uint128 liq) internal view returns (uint256 p0, uint256 p1) {
        (uint160 sp, int24 tick,,) = manager.getSlot0(key.toId());
        uint160 a = TickMath.getSqrtPriceAtTick(l.lo);
        uint160 b = TickMath.getSqrtPriceAtTick(l.hi);
        if (tick < l.lo) {
            p0 = SqrtPriceMath.getAmount0Delta(a, b, liq, false);
        } else if (tick < l.hi) {
            p0 = SqrtPriceMath.getAmount0Delta(sp, b, liq, false);
            p1 = SqrtPriceMath.getAmount1Delta(a, sp, liq, false);
        } else {
            p1 = SqrtPriceMath.getAmount1Delta(a, b, liq, false);
        }
    }

    /// @dev the block `l`'s anti-JIT window ends, 0 if it isn't running at `blk`
    function _readyAt(Lp memory l, uint256 blk) internal view returns (uint256 ready) {
        uint256 addedAt = hook.lastLiquidityAddBlock(_routerPk(key, l.lo, l.hi, l.salt));
        if (addedAt == 0) return 0;
        ready = addedAt + DONATE_INTERVAL;
        if (blk >= ready) return 0;
    }

    /// @dev Removes `amount` of `l`'s liquidity, checks it got at least its principal back.
    ///      Inside the anti-JIT window a removal whose principal in a currency is below the
    ///      fees in it reverts with CollectTooSoon: then it waits for the window to end (only
    ///      that error) and removes. Returns the block it ended at.
    function _removeAndCheck(Lp memory l, uint256 amount, uint256 blk) internal returns (uint256) {
        (uint256 p0, uint256 p1) = _principal(l, uint128(amount));
        ModifyLiquidityParams memory mp = ModifyLiquidityParams(l.lo, l.hi, -int256(amount), l.salt);
        BalanceDelta d;
        vm.prank(l.who, l.who);
        try lpRouter.modifyLiquidity(key, mp, "") returns (BalanceDelta r) {
            d = r;
        } catch (bytes memory err) {
            uint256 ready = _readyAt(l, blk);
            assertGt(ready, 0, "only reverts inside the window");
            assertEq(err, _collectTooSoon(address(hook), ready), "CollectTooSoon");
            blk = ready;
            _setArbBlock(blk);
            vm.prank(l.who, l.who);
            d = lpRouter.modifyLiquidity(key, mp, "");
        }
        assertGe(uint256(uint128(d.amount0())) + 1, p0, "principal0 kept");
        assertGe(uint256(uint128(d.amount1())) + 1, p1, "principal1 kept");
        l.liq -= amount;
        return blk;
    }

    /// @notice Random LP adds and removals (inside and outside the anti-JIT window), random
    ///         swaps, listed-bot swaps and sandwiches: every removal returns at least the
    ///         principal, the hook only ever takes fees, and in the end everyone exits.
    function testFuzz_safety_lpAlwaysGetsPrincipal(uint256 seed) public {
        Lp[3] memory l = _lps();
        _list(bob, ILFBotRegistry.BotType.Mev);
        uint256 blk = START_BLOCK;
        for (uint256 i; i < 30; i++) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            blk += r % 150; // crosses DONATE_INTERVAL (100) about a third of the time
            _setArbBlock(blk);
            Lp memory lp = l[(r >> 8) % 3];
            uint256 op = r % 6;
            if (op == 0) {
                uint256 add = bound(r >> 16, 1e20, 1e22);
                if (lp.liq != 0 && _readyAt(lp, blk) == 0) {
                    // collect first: the test router asserts an add never pays out, and the
                    // fees of a position out of range can be more than the add costs (inside
                    // the anti-JIT window the add claws those fees back instead)
                    vm.prank(lp.who, lp.who);
                    lpRouter.modifyLiquidity(
                        key, ModifyLiquidityParams(lp.lo, lp.hi, 0, lp.salt), ""
                    );
                }
                vm.prank(lp.who, lp.who);
                lpRouter.modifyLiquidity(
                    key, ModifyLiquidityParams(lp.lo, lp.hi, int256(add), lp.salt), ""
                );
                lp.liq += add;
            } else if (op == 1 && lp.liq != 0) {
                blk = _removeAndCheck(lp, (r >> 16) % 2 == 0 ? lp.liq : lp.liq / 2, blk);
            } else if (op == 2) {
                BalanceDelta f = _swap(bot, true, 3e18);
                _swap(alice, true, 1e19);
                _swap(bot, false, _out1(f));
            } else {
                address[3] memory who = [alice, carol, bob];
                int256 amt = int256(bound(r >> 24, 1e15, 5e19));
                if ((r >> 4) % 3 == 0) amt = -amt;
                _swapKey(key, who[(r >> 12) % 3], (r >> 2) % 2 == 0, amt, "");
            }
        }
        blk += 1;
        _setArbBlock(blk);
        for (uint256 i; i < 3; i++) {
            if (l[i].liq != 0) blk = _removeAndCheck(l[i], l[i].liq, blk);
        }
        // the seed LP (the test contract, salt 0) exits too
        lpRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams(
                TickMath.minUsableTick(10), TickMath.maxUsableTick(10), -int256(LIQ), 0
            ),
            ""
        );
    }

    /// @notice A module that burns all its gas can't stop swaps or LP exits
    function test_safety_gasBurnerModule_lpExitAndSwapsWork() public {
        GasBurnerModule m = new GasBurnerModule();
        (LFTrapHook h, PoolKey memory k) = _hookWith(address(m), 0x5555);
        BalanceDelta d = _swapKey(k, alice, true, -int256(1e18), "");
        assertGt(_out1(d), 0, "swap at the base fee");
        _assertRate(_out1(d), manager.balanceOf(address(h), _c(true).toId()), BASE);
        lpRouter.modifyLiquidity(
            k,
            ModifyLiquidityParams(
                TickMath.minUsableTick(10), TickMath.maxUsableTick(10), -int256(LIQ), 0
            ),
            ""
        );
        assertEq(manager.getLiquidity(k.toId()), 0, "LP fully out");
    }

    /// @notice The only way found to lock LP principal: a hook deployed with a donateInterval
    ///         so big that `addedAt + donateInterval` overflows. The first add works, every
    ///         later add or removal of that position reverts, forever (the hook is immutable).
    /// @notice the anti-JIT window is capped at 7,200 blocks: it also holds fee collects back
    function test_safety_donateIntervalCapped() public {
        assertEq(hook.MAX_DONATE_INTERVAL(), 7_200);
        LFTrapModule m =
            new LFTrapModule(manager, registry, owner, ARB_SYS, address(sequencer), WINDOW);
        address addr = address(FLAGS | (uint160(0x7778) << 144));
        vm.expectRevert(LFTrapHook.InvalidInterval.selector);
        deployCodeTo(
            "LFTrapHook.sol:LFTrapHook",
            abi.encode(manager, m, owner, treasury, ARB_SYS, uint256(7_201), MODULE_GAS, GUARD_BLOCKS, _quotes()),
            addr
        );
    }

    function test_safety_hugeDonateInterval_rejected() public {
        LFTrapModule m =
            new LFTrapModule(manager, registry, owner, ARB_SYS, address(sequencer), WINDOW);
        address addr = address(FLAGS | (uint160(0x7777) << 144));
        vm.expectRevert(LFTrapHook.InvalidInterval.selector);
        deployCodeTo(
            "LFTrapHook.sol:LFTrapHook",
            abi.encode(manager, m, owner, treasury, ARB_SYS, type(uint256).max, MODULE_GAS, GUARD_BLOCKS, _quotes()),
            addr
        );
    }

    // ================================================================ 4. registry roles

    /// @notice the maintainer (hot key) can't drop a bot the owner listed
    function test_safety_maintainerCantDelistOwnerMev() public {
        _list(bot, ILFBotRegistry.BotType.Mev);
        address[] memory a = new address[](1);
        a[0] = bot;
        vm.prank(maintainer);
        vm.expectRevert();
        registry.setBotTypes(a, ILFBotRegistry.BotType.None);
        assertEq(uint256(registry.botType(bot)), uint256(ILFBotRegistry.BotType.Mev));
    }

    /// @notice ...but it can still drop its own listing
    function test_safety_maintainerCanDelistOwnMev() public {
        address[] memory a = new address[](1);
        a[0] = bot;
        vm.prank(maintainer);
        registry.setBotTypes(a, ILFBotRegistry.BotType.Mev);
        vm.prank(maintainer);
        registry.setBotTypes(a, ILFBotRegistry.BotType.None);
        (ILFBotRegistry.BotType t,) = registry.entryOf(bot);
        assertEq(uint256(t), uint256(ILFBotRegistry.BotType.None));
    }
}
