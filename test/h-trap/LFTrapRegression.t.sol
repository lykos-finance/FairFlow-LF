// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {TransientStateLibrary} from "v4-core/libraries/TransientStateLibrary.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {SwapParams, ModifyLiquidityParams} from "v4-core/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/test/PoolSwapTest.sol";

import {LFTrapTest, MockFeed, FixedModule, TrapToken} from "./LFTrap.t.sol";
import {LFTrapHook} from "../../src/h-trap/LFTrapHook.sol";
import {LFTrapLens} from "../../src/h-trap/LFTrapLens.sol";
import {LFTrapModule} from "../../src/h-trap/LFTrapModule.sol";
import {LFBotRegistry} from "../../src/h-trap/LFBotRegistry.sol";
import {ILFTrapModule} from "../../src/h-trap/interfaces/ILFTrapModule.sol";
import {ILFBotRegistry} from "../../src/h-trap/interfaces/ILFBotRegistry.sol";

/// @dev answers like a Chainlink feed, but with a roundId that doesn't fit uint80 for `target`
///      (address(0): for everybody). A typed decode of this answer reverts.
contract MalformedFeed {
    address internal immutable target;

    constructor(address t) {
        target = t;
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData() external view returns (uint256, int256, uint256, uint256, uint256) {
        bool bad = target == address(0) || tx.origin == target;
        return (bad ? type(uint256).max : 1, 1e8, block.timestamp, block.timestamp, 1);
    }
}

/// @dev a valid feed that costs about as much gas as a real proxy + aggregator read, or more
contract HeavyFeed {
    uint256 internal immutable rounds;

    constructor(uint256 r) {
        rounds = r;
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        bytes32 x;
        for (uint256 i; i < rounds; i++) {
            x = keccak256(abi.encode(x, i));
        }
        return (uint80(uint256(x) % 2 + 1), 1e8, block.timestamp - 60, block.timestamp - 60, 1);
    }
}

/// @dev pays first (sync + transfer), swaps, then settles: a legal v4 settlement order
contract PrepayRouter is IUnlockCallback {
    using TransientStateLibrary for IPoolManager;

    IPoolManager internal immutable manager;

    constructor(IPoolManager m) {
        manager = m;
    }

    function buyExactOut(PoolKey calldata key, uint256 out, uint256 maxIn) external {
        manager.unlock(abi.encode(key, out, maxIn, msg.sender));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (PoolKey memory key, uint256 out, uint256 maxIn, address payer) =
            abi.decode(data, (PoolKey, uint256, uint256, address));
        manager.sync(key.currency0);
        IERC20(Currency.unwrap(key.currency0)).transferFrom(payer, address(manager), maxIn);
        manager.swap(key, SwapParams(true, int256(out), TickMath.MIN_SQRT_PRICE + 1), "");
        manager.settle();
        manager.take(key.currency1, payer, out);
        int256 left = manager.currencyDelta(address(this), key.currency0);
        if (left > 0) manager.take(key.currency0, payer, uint256(left));
        return "";
    }
}

/// @dev two users' swaps in one tx (batch settlement, an unlisted 4337 bundler)
contract Batcher {
    function run(PoolSwapTest r, PoolKey calldata k, uint256 first, uint256 second) external {
        IERC20(Currency.unwrap(k.currency0)).approve(address(r), type(uint256).max);
        IERC20(Currency.unwrap(k.currency1)).approve(address(r), type(uint256).max);
        PoolSwapTest.TestSettings memory s = PoolSwapTest.TestSettings(false, false);
        r.swap(k, SwapParams(true, -int256(first), TickMath.MIN_SQRT_PRICE + 1), s, "");
        r.swap(k, SwapParams(false, -int256(second), TickMath.MAX_SQRT_PRICE - 1), s, "");
    }
}

contract ModuleHarness is LFTrapModule {
    constructor(IPoolManager m, ILFBotRegistry r)
        LFTrapModule(m, r, msg.sender, address(0), address(0), 2)
    {}

    function packed(uint256 x) external pure returns (uint256) {
        return _amountOf(_packAmount(x) << AMOUNT_SHIFT);
    }

    function unwinds(uint256 backIn, uint256 frontOut) external pure returns (bool) {
        return _unwinds(backIn, frontOut);
    }
}

/// @notice Regression tests for fixed issues (docs/h-trap/SECURITY.md), plus the known
///         limitations that remain.
contract LFTrapRegressionTest is LFTrapTest {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    address internal dave = makeAddr("dave");
    address internal w2 = makeAddr("w2");

    function _fund(address who) internal {
        vm.etch(who, "");
        t0.mint(who, 1e24);
        t1.mint(who, 1e24);
        vm.startPrank(who);
        t0.approve(address(router), type(uint256).max);
        t1.approve(address(router), type(uint256).max);
        t0.approve(address(lpRouter), type(uint256).max);
        t1.approve(address(lpRouter), type(uint256).max);
        vm.stopPrank();
    }

    /// @dev rate the last swap paid, pips
    function _pips(Snap memory a, bool one, uint256 out) internal view returns (uint256) {
        (,, uint256 fee) = _diff(a, _snap(one));
        return fee * 1e6 / (out + fee);
    }

    function _out(BalanceDelta d, bool zeroForOne) internal pure returns (uint256) {
        return uint256(uint128(zeroForOne ? d.amount1() : d.amount0()));
    }

    // ================================================================ false positives

    /// two strangers buy, a third wallet that never traded sells: not a sandwich
    function test_fix_strangerSellingAfterTwoBuys_notPenalized() public {
        _fund(dave);
        _swap(alice, true, 1e18); // ~1000 ppm
        _swap(bob, true, 1e18); // a "victim" big enough to count
        _setArbBlock(START_BLOCK + 5);
        Snap memory a = _snap(false);
        BalanceDelta d = _swap(dave, false, 1e18);
        assertApproxEqAbs(_pips(a, false, _out(d, false)), BASE, 1, "base fee only");
    }

    /// the same with a seller whose amount is unrelated to the first buy (next block: in the
    /// same block the guard alone takes the windfall, which is not a module verdict)
    function test_fix_strangerSellingOtherAmount_notPenalized() public {
        _fund(dave);
        _swap(alice, true, 1e18);
        _swap(bob, true, 1e18);
        _setArbBlock(PAST_GUARD); // the module alone: past the guard's two blocks
        Snap memory a = _snap(false);
        BalanceDelta d = _swap(dave, false, 5e17);
        assertApproxEqAbs(_pips(a, false, _out(d, false)), BASE, 1);
    }

    /// an LP can no longer make a pending seller pay 1% by buying ahead of them
    function test_fix_inducedPenaltyOnHonestSeller_fails() public {
        _fund(dave);
        _fund(w2);
        _swap(bot, true, 6e17); // attacker, ~600 ppm
        _swap(w2, true, 3e17); // attacker's second wallet as the "victim", ~300 ppm
        Snap memory a = _snap(false);
        BalanceDelta d = _swap(dave, false, 2e19); // the seller the attacker saw coming
        assertApproxEqAbs(_pips(a, false, _out(d, false)), BASE, 1, "seller pays the base fee");
    }

    /// a tiny swap between someone's buy and sell no longer makes them a "sandwicher"
    function test_fix_tinySwapCannotPoisonRoundTrip() public {
        uint256 got = _out(_swap(alice, true, 1e19), true);
        _swap(bob, true, 2e15); // ~2 ppm
        _setArbBlock(START_BLOCK + 10);
        Snap memory a = _snap(false);
        BalanceDelta d = _swap(alice, false, got);
        assertApproxEqAbs(_pips(a, false, _out(d, false)), BASE, 1, "no penalty");
    }

    /// in one tx (batch, unlisted bundler) a dust swap must not make the next user a cycle
    function test_fix_batchDustSwapDoesNotPoisonNextUser() public {
        Batcher b = new Batcher();
        t0.mint(address(b), 1e20);
        t1.mint(address(b), 1e20);
        Snap memory a = _snap(false);
        vm.prank(bundler, bundler); // not in the registry
        b.run(router, key, 1, 1e17);
        (, uint256 lp, uint256 fee) = _diff(a, _snap(false));
        assertEq(lp, 0, "no penalty");
        // 0.2% of the second user's output (~0.9994 of its 1e17 input)
        assertApproxEqAbs(fee * 1e6 / 1e17, 1_998, 2, "base fee on the second user's swap");
    }

    /// the cycle signal still works when the earlier leg really funds this one
    function test_fix_batchRealCycleStillCaught() public {
        Batcher b = new Batcher();
        t0.mint(address(b), 1e20);
        t1.mint(address(b), 1e20);
        Snap memory a = _snap(false);
        vm.prank(bundler, bundler);
        b.run(router, key, 1e18, 9e17);
        (, uint256 lp,) = _diff(a, _snap(false));
        assertGt(lp, 0, "penalized");
    }

    /// a naive two-wallet sandwich (back leg sells exactly what the front leg got) is caught:
    /// in one block the guard takes the gain back and the fine comes on top
    function test_fix_twoWalletExactUnwind_caught() public {
        _fund(w2);
        uint256 got = _out(_swap(bot, true, 1e19), true);
        _swap(alice, true, 1e19);
        vm.getRecordedLogs();
        _swap(w2, false, got);
        PenaltyLog memory p = _penaltyLog(address(hook));
        assertEq(uint8(p.verdict), uint8(ILFTrapModule.Verdict.MevVictim), "module: sandwich");
        assertGt(p.guard, 0, "guard: back to the block-open price");
        assertGt(p.fine, 0, "fine on top");
        assertEq(p.lpShare, (p.guard + p.fine) * 7_000 / 10_000, "70% LPs, 30% treasury");
    }

    // ================================================================ owner / feeds / module

    /// a USD feed can no longer block chosen users by answering with an undecodable roundId
    function test_fix_usdFeedMalformedAnswer_neverRevertsSwap() public {
        _swap(bob, true, 1e18);
        MalformedFeed f = new MalformedFeed(alice);
        vm.prank(owner);
        hook.setUsdFeed(_c(true), address(f), 1 hours);
        vm.warp(vm.getBlockTimestamp() + hook.USD_FEED_DELAY()); // a new feed is used 48 h later
        Snap memory a = _snap(true);
        BalanceDelta d = _swap(alice, true, 1e18); // reverted before the fix
        assertApproxEqAbs(_pips(a, true, _out(d, true)), BASE, 1);
    }

    /// a malformed Chainlink answer in the module only turns the oracle signal off, it no
    /// longer reverts the module (which switched every signal off and skipped the record)
    function test_fix_moduleFeedMalformedAnswer_moduleKeepsWorking() public {
        MalformedFeed f = new MalformedFeed(address(0));
        vm.prank(owner);
        module.setFeeds(key, address(f), address(f), 200, 1 hours);
        vm.warp(vm.getBlockTimestamp() + module.FEEDS_DELAY()); // so the module really reads the feed
        uint256 h = hook.head(key.toId());
        _swap(alice, true, 1e18);
        assertEq(hook.head(key.toId()), (h + 1) % hook.RING(), "swap recorded");
        // and a listed bot is still penalized
        _list(bot, ILFBotRegistry.BotType.Mev);
        Snap memory a = _snap(true);
        BalanceDelta d = _swap(bot, true, 1e18);
        assertApproxEqAbs(_pips(a, true, _out(d, true)), BASE + 10_000, 1, "base + 1%");
    }

    function _prepayBuy(bool feedOn) internal returns (uint256 spent, uint256 toTreasury) {
        PrepayRouter r = new PrepayRouter(manager);
        for (uint256 i; i < 20; i++) {
            _swapKey(key, bob, true, int256(1e18), ""); // owed in token0
        }
        if (feedOn) {
            MockFeed f = new MockFeed();
            vm.prank(owner);
            hook.setUsdFeed(_c(false), address(f), 1 hours);
            vm.warp(vm.getBlockTimestamp() + hook.USD_FEED_DELAY());
            f.set(20_000e8, vm.getBlockTimestamp(), vm.getBlockTimestamp());
        }
        vm.startPrank(alice, alice);
        t0.approve(address(r), type(uint256).max);
        uint256 b = t0.balanceOf(alice);
        uint256 t = t0.balanceOf(treasury);
        r.buyExactOut(key, 1e18, 2e18); // prepays more than enough, takes the change back
        spent = b - t0.balanceOf(alice);
        toTreasury = t0.balanceOf(treasury) - t;
        vm.stopPrank();
    }

    /// the automatic treasury withdrawal no longer runs between a payer's sync and settle
    function test_fix_autoWithdrawSkippedBetweenSyncAndSettle() public {
        uint256 snap = vm.snapshotState();
        (uint256 spentOff,) = _prepayBuy(false);
        vm.revertToState(snap);
        (uint256 spentOn, uint256 tOn) = _prepayBuy(true);
        assertEq(spentOn, spentOff, "the payer is not charged for the treasury withdrawal");
        assertEq(tOn, 0, "skipped inside this swap");
        // a normal router settles after the swap: the withdrawal still happens there
        _swapKey(key, bob, true, int256(1e18), "");
        assertGt(t0.balanceOf(treasury), 0, "withdrawn on the next ordinary swap");
    }

    receive() external payable {}

    /// the mid-settlement guard must not switch the automatic withdrawal off for native ETH
    function test_fix_autoWithdrawStillWorksForNativeEth() public {
        address tre = makeAddr("ethTreasury");
        address addr = address(FLAGS | (uint160(0x5555) << 144));
        deployCodeTo(
            "LFTrapHook.sol:LFTrapHook",
            abi.encode(manager, module, owner, tre, ARB_SYS, DONATE_INTERVAL, MODULE_GAS, GUARD_BLOCKS, _quotes()),
            addr
        );
        LFTrapHook h = LFTrapHook(addr);
        PoolKey memory k =
            PoolKey(Currency.wrap(address(0)), Currency.wrap(address(t1)), 500, 10, IHooks(addr));
        manager.initialize(k, TickMath.getSqrtPriceAtTick(0));
        vm.deal(address(this), 1e24);
        t1.mint(address(this), 1e24);
        t1.approve(address(lpRouter), type(uint256).max);
        lpRouter.modifyLiquidity{value: 2e21}(
            k,
            ModifyLiquidityParams(
                TickMath.minUsableTick(10), TickMath.maxUsableTick(10), int256(LIQ), 0
            ),
            ""
        );
        MockFeed f = new MockFeed();
        vm.prank(owner);
        h.setUsdFeed(Currency.wrap(address(0)), address(f), 1 hours);
        vm.warp(vm.getBlockTimestamp() + h.USD_FEED_DELAY());
        f.set(3_000e8, vm.getBlockTimestamp(), vm.getBlockTimestamp());

        vm.prank(alice, alice); // buys ETH with token1: the fee is in ETH, ~0.05 ETH = $150
        router.swap(
            k,
            SwapParams(false, -int256(5e19), TickMath.MAX_SQRT_PRICE - 1),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
        assertGt(tre.balance, 0, "treasury got its ETH");
        assertEq(h.treasuryOwed(Currency.wrap(address(0))), 0);
    }

    function test_fix_registryProtectedAccounts() public {
        address[] memory list = new address[](1);
        list[0] = address(router);
        vm.prank(owner);
        registry.setProtected(list, true);

        vm.prank(maintainer); // a leaked hot key
        vm.expectRevert(
            abi.encodeWithSelector(LFBotRegistry.ProtectedAccount.selector, address(router))
        );
        registry.setBotTypes(list, ILFBotRegistry.BotType.Mev);

        vm.prank(owner); // the owner (multisig) still can
        registry.setBotTypes(list, ILFBotRegistry.BotType.Trading);
        assertEq(
            uint8(registry.botType(address(router))), uint8(ILFBotRegistry.BotType.Trading)
        );

        vm.prank(maintainer);
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, maintainer)
        );
        registry.setProtected(list, false);
    }

    function _byMaintainer(address who, ILFBotRegistry.BotType t) internal {
        address[] memory list = new address[](1);
        list[0] = who;
        vm.prank(maintainer);
        registry.setBotTypes(list, t);
    }

    /// exemptions are the owner's: a leaked maintainer key can't whitelist a bot
    function test_registry_maintainerOnlyMevOrNone() public {
        address[] memory list = new address[](1);
        list[0] = bot;
        vm.startPrank(maintainer);
        vm.expectRevert(
            abi.encodeWithSelector(
                LFBotRegistry.MaintainerTypeNotAllowed.selector,
                ILFBotRegistry.BotType.Trading
            )
        );
        registry.setBotTypes(list, ILFBotRegistry.BotType.Trading);
        vm.expectRevert(
            abi.encodeWithSelector(
                LFBotRegistry.MaintainerTypeNotAllowed.selector,
                ILFBotRegistry.BotType.Bundler
            )
        );
        registry.setBotTypes(list, ILFBotRegistry.BotType.Bundler);
        vm.stopPrank();
    }

    /// what the owner made Trading or Bundler, the maintainer can't touch
    function test_registry_maintainerCantChangeOwnerTypes() public {
        _list(bob, ILFBotRegistry.BotType.Trading);
        address[] memory list = new address[](1);
        list[0] = bob;
        vm.startPrank(maintainer);
        vm.expectRevert(abi.encodeWithSelector(LFBotRegistry.OwnerClassified.selector, bob));
        registry.setBotTypes(list, ILFBotRegistry.BotType.Mev);
        vm.expectRevert(abi.encodeWithSelector(LFBotRegistry.OwnerClassified.selector, bob));
        registry.setBotTypes(list, ILFBotRegistry.BotType.None);
        vm.stopPrank();
        assertEq(uint8(registry.botType(bob)), uint8(ILFBotRegistry.BotType.Trading));
    }

    /// a maintainer's Mev listing counts an hour later; the owner can undo it before that
    function test_registry_maintainerMevDelayed() public {
        _byMaintainer(bot, ILFBotRegistry.BotType.Mev);
        assertEq(uint8(registry.botType(bot)), uint8(ILFBotRegistry.BotType.None));
        Snap memory a = _snap(true);
        BalanceDelta d = _swap(bot, true, 1e18);
        assertApproxEqAbs(_pips(a, true, _out(d, true)), BASE, 1, "not yet");

        // listing again doesn't restart the delay
        vm.warp(vm.getBlockTimestamp() + 30 minutes);
        _byMaintainer(bot, ILFBotRegistry.BotType.Mev);
        vm.warp(vm.getBlockTimestamp() + 30 minutes);
        assertEq(uint8(registry.botType(bot)), uint8(ILFBotRegistry.BotType.Mev));
        _setArbBlock(START_BLOCK + 100);
        a = _snap(true);
        d = _swap(bot, true, 1e18);
        assertApproxEqAbs(_pips(a, true, _out(d, true)), BASE + 10_000, 1, "counts now");

        // a wrong listing undone by the owner before it counts never costs anyone
        _byMaintainer(alice, ILFBotRegistry.BotType.Mev);
        _list(alice, ILFBotRegistry.BotType.None);
        vm.warp(vm.getBlockTimestamp() + 2 hours);
        assertEq(uint8(registry.botType(alice)), uint8(ILFBotRegistry.BotType.None));
        // and the maintainer can unlist right away
        _byMaintainer(bot, ILFBotRegistry.BotType.None);
        assertEq(uint8(registry.botType(bot)), uint8(ILFBotRegistry.BotType.None));
    }

    /// a send to the treasury that fails isn't retried on every swap, only after the cooldown
    function test_autoWithdraw_cooldownAfterFailure() public {
        MockFeed f = new MockFeed();
        vm.prank(owner);
        hook.setUsdFeed(_c(true), address(f), 1 hours);
        vm.warp(vm.getBlockTimestamp() + hook.USD_FEED_DELAY());
        f.set(300_000e8, vm.getBlockTimestamp(), vm.getBlockTimestamp()); // 0.2% of 1e18 is worth $600
        vm.mockCallRevert(
            address(t1), abi.encodeWithSelector(IERC20.transfer.selector, treasury), "rejected"
        );

        vm.expectEmit(address(hook));
        emit LFTrapHook.AutoWithdrawFailed(_c(true), vm.getBlockTimestamp() + 1 hours);
        _swap(alice, true, 1e18);
        uint256 retryAt = hook.autoWithdrawRetryAt(_c(true));
        assertEq(retryAt, vm.getBlockTimestamp() + 1 hours);
        uint256 owed = hook.treasuryOwed(_c(true));
        assertGt(owed, 0, "kept for later");

        // within the cooldown nothing is tried, the share keeps growing
        vm.clearMockedCalls();
        _swap(bob, true, 1e18);
        assertGt(hook.treasuryOwed(_c(true)), owed, "not tried during the cooldown");
        assertEq(t1.balanceOf(treasury), 0);

        // after it, the next swap sends everything
        vm.warp(retryAt);
        f.set(300_000e8, vm.getBlockTimestamp(), vm.getBlockTimestamp());
        _swap(carol, true, 1e18);
        assertEq(hook.treasuryOwed(_c(true)), 0, "sent");
        assertGt(t1.balanceOf(treasury), owed);
    }

    function test_fix_registryRenounceRemovesMaintainer() public {
        vm.prank(owner);
        registry.renounceOwnership();
        assertEq(registry.maintainer(), address(0));
        address[] memory list = new address[](1);
        list[0] = bot;
        vm.prank(maintainer);
        vm.expectRevert(LFBotRegistry.NotManager.selector);
        registry.setBotTypes(list, ILFBotRegistry.BotType.Mev);
    }

    /// @dev full ring, feeds as expensive as Chainlink proxies, 32-byte hookData: the worst path
    function _worstCaseSwap(LFTrapHook h, LFTrapModule m, PoolKey memory k)
        internal
        returns (bool recorded)
    {
        HeavyFeed f = new HeavyFeed(100); // ~22.5k gas a read; a real ETH/USD proxy read is ~18.8k cold
        vm.prank(owner);
        m.setFeeds(k, address(f), address(f), 200, 1 hours);
        vm.warp(vm.getBlockTimestamp() + m.FEEDS_DELAY()); // the feeds are read from now on
        for (uint256 i; i < 16; i++) {
            _swapKey(k, i % 2 == 0 ? alice : carol, true, -int256(1e18), "");
        }
        uint256 before = h.head(k.toId());
        _swapKey(k, bob, false, -int256(1e18), abi.encode(bob));
        return h.head(k.toId()) != before;
    }

    /// the scripts' old default of 150k ran out of gas with feeds on: the trap silently
    /// switched off. The default is 300k now, as the docs and tests always assumed.
    function test_fix_moduleGasDefault_coversFeedsAndHookData() public {
        assertTrue(_worstCaseSwap(hook, module, key), "300k: module ran");

        (LFTrapModule m2, LFTrapHook h2) = _deploy(150_000, 0x4444);
        vm.prank(owner);
        m2.bindHook(address(h2));
        PoolKey memory k2 = _key(h2, 500, 10);
        _initAndFill(k2);
        assertFalse(_worstCaseSwap(h2, m2, k2), "150k: module out of gas, nothing recorded");
    }

    // ================================================================ LP share

    /// no pot to snipe: a position added right after the penalties, ten times the pool's
    /// capital, held one hour, gets its capital share of one hour of the 24 h stream
    function test_fix_noRewardPotForLatecomers() public {
        _fund(w2);
        _list(carol, ILFBotRegistry.BotType.Mev);
        _swap(carol, true, 1e19);
        uint256 lpShare = _owed(true);
        assertGt(lpShare, 0);
        int24 lo = TickMath.minUsableTick(10);
        int24 hi = TickMath.maxUsableTick(10);
        vm.prank(w2, w2);
        lpRouter.modifyLiquidity(key, ModifyLiquidityParams(lo, hi, int256(LIQ * 10), bytes32(uint256(9))), "");
        _setArbBlock(START_BLOCK + DONATE_INTERVAL);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        uint256 b1 = t1.balanceOf(w2);
        vm.prank(w2, w2);
        lpRouter.modifyLiquidity(key, ModifyLiquidityParams(lo, hi, -int256(LIQ * 10), bytes32(uint256(9))), "");
        // w2 has 10/11 of the weight for 1/24 of the stream
        uint256 maxShare = lpShare * 10 / 11 / 24;
        uint256 got = t1.balanceOf(w2) - b1;
        assertGt(got, 0);
        assertLe(_rewardPaidLast(), maxShare + 1, "no more than its capital x time share");
    }

    /// LpRewardPaid amounts (both currencies) in the logs since they were last read
    function _rewardPaidLast() internal returns (uint256 total) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (
                logs[i].emitter == address(hook)
                    && logs[i].topics[0] == LFTrapHook.LpRewardPaid.selector
            ) {
                (, uint256 a0, uint256 a1) = abi.decode(logs[i].data, (bytes32, uint256, uint256));
                total += a0 + a1;
            }
        }
    }

    function testFuzz_fix_amountPacking(uint128 x) public {
        ModuleHarness hm = new ModuleHarness(manager, registry);
        uint256 y = hm.packed(x);
        assertLe(y, x, "rounds down");
        assertLe((uint256(x) - y) << 16, uint256(x), "relative error < 2^-16");
        // a back leg that spends exactly the front output always matches its packed value
        assertTrue(x == 0 || hm.unwinds(x, y));
    }

    /// claims held by the hook always equal what it owes the treasury and the LPs
    function testFuzz_fix_claimsAccounting(uint256 seed) public {
        _fund(w2);
        MockFeed f = new MockFeed();
        vm.prank(owner);
        hook.setUsdFeed(_c(false), address(f), 1 hours);
        _list(carol, ILFBotRegistry.BotType.Mev);
        vm.warp(vm.getBlockTimestamp() + hook.USD_FEED_DELAY());
        f.set(300_000e8, vm.getBlockTimestamp(), vm.getBlockTimestamp());
        address[4] memory who = [alice, carol, bot, bob];
        uint256 blk = START_BLOCK;
        int256 mine;
        for (uint256 i; i < 25; i++) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            blk += r % 60;
            _setArbBlock(blk);
            vm.warp(vm.getBlockTimestamp() + (r >> 40) % 3 hours);
            if (r % 4 == 0) {
                int256 dl = int256(bound(r >> 32, 1, 1e22));
                if (mine > 0 && r % 8 == 0) dl = -mine;
                mine += dl;
                vm.prank(w2, w2);
                lpRouter.modifyLiquidity(
                    key, ModifyLiquidityParams(-5000, 5000, dl, bytes32(uint256(1))), ""
                );
            } else {
                int256 amt = int256(bound(r >> 16, 1, 5e18));
                if ((r >> 8) % 3 != 0) amt = -amt;
                _swapKey(key, who[(r >> 4) % 4], (r >> 12) % 2 == 0, amt, "");
            }
        }
        // the hook's claims back what it owes: treasury, LP rewards still vesting, and LP
        // rewards vested but not collected yet (the two positions here).
        // Vesting rounds down, so the claims may exceed the sum by a few wei, never fall short.
        LFTrapLens lens = new LFTrapLens();
        int24 lo = TickMath.minUsableTick(10);
        int24 hi = TickMath.maxUsableTick(10);
        (uint256 r0, uint256 r1) = lens.lpRewardOf(hook, key, address(lpRouter), lo, hi, 0);
        (uint256 q0, uint256 q1) =
            lens.lpRewardOf(hook, key, address(lpRouter), -5000, 5000, bytes32(uint256(1)));
        (uint256 p0, uint256 p1,) = lens.lpVesting(hook, key.toId());
        uint256 need0 = hook.treasuryOwed(_c(false)) + p0 + r0 + q0;
        uint256 need1 = hook.treasuryOwed(_c(true)) + p1 + r1 + q1;
        assertGe(_claims(address(hook), false), need0, "c0 covered");
        assertGe(_claims(address(hook), true), need1, "c1 covered");
        assertLe(_claims(address(hook), false) - need0, 100, "c0 dust only");
        assertLe(_claims(address(hook), true) - need1, 100, "c1 dust only");
    }

    // ================================================================ known limitations
    // These still work against the hook. They are kept as tests so a future fix flips them.

    /// a cycle whose hooked leg comes first: the hook can't see the leg that comes after it
    function test_knownLimit_cycleWithHookedPoolFirst() public {
        Snap memory a = _snap(true);
        vm.prank(bot, bot);
        cycleRouter.cycle(key, plainKey, 1e18);
        (, uint256 lp,) = _diff(a, _snap(true));
        assertEq(lp, 0, "not penalized");
    }

    /// The module evasions below (ring flush, back leg in small pieces, inexact two-wallet
    /// unwind) still fool the module. The guard catches them anyway when the back leg comes in
    /// the same block or the next one: the bot's value at the end is below what it started
    /// with. Two blocks later or more they stay open (the `twoBlocksLater` variants), with the
    /// gain limited by the victim's slippage and two blocks of price risk for the bot.

    /// bot's token0 + token1 at the block-open price (1 here): what its trades did to it
    function _botValue() internal view returns (uint256) {
        return t0.balanceOf(bot) + t1.balanceOf(bot);
    }

    /// 16 small swaps push a same-wallet sandwich's front leg out of the 16-slot ring; the
    /// back leg comes `gap` blocks after the front leg
    function _ringFlush(uint256 gap) internal returns (uint256 pips) {
        uint256 got = _out(_swap(bot, true, 1e19), true);
        _swap(alice, true, 1e19);
        _setArbBlock(START_BLOCK + gap);
        for (uint256 i; i < 16; i++) {
            _swap(bot, false, 3e15);
        }
        Snap memory a = _snap(false);
        BalanceDelta back = _swap(bot, false, got);
        pips = _pips(a, false, _out(back, false));
    }

    function test_fix_ringFlush_sameBlock_caughtByGuard() public {
        uint256 v = _botValue();
        assertGt(_ringFlush(0), BASE + 10_000, "back to the block-open price, plus a fine");
        assertLt(_botValue(), v, "the sandwich lost money");
    }

    function test_fix_ringFlush_nextBlock_caughtByGuard() public {
        uint256 v = _botValue();
        assertGt(_ringFlush(1), BASE + 10_000, "back to the previous block's open, plus a fine");
        assertLt(_botValue(), v, "the sandwich lost money");
    }

    function test_knownLimit_ringFlush_twoBlocksLater() public {
        assertApproxEqAbs(_ringFlush(2), BASE, 1);
    }

    /// the back leg split into pieces that each move the price < 0.1%
    /// @return taken what the pieces gave back (the guard's total in token0)
    function _splitBackLeg(uint256 gap) internal returns (uint256 taken) {
        uint256 got = _out(_swap(bot, true, 1e19), true);
        _swap(alice, true, 1e19);
        _setArbBlock(START_BLOCK + gap);
        (uint256 before,,,,) = hook.totals(key.toId(), _c(false));
        for (uint256 i; i < 25; i++) {
            _swap(bot, false, got / 25);
        }
        (uint256 afterGuard,,,,) = hook.totals(key.toId(), _c(false));
        taken = afterGuard - before;
    }

    function test_fix_backLegSplit_sameBlock_caughtByGuard() public {
        uint256 v = _botValue();
        assertGt(_splitBackLeg(0), 0, "pieces held to the block-open price");
        assertLt(_botValue(), v, "the sandwich lost money");
    }

    function test_fix_backLegSplit_nextBlock_caughtByGuard() public {
        uint256 v = _botValue();
        assertGt(_splitBackLeg(1), 0, "pieces held to the previous block's open price");
        assertLt(_botValue(), v, "the sandwich lost money");
    }

    function test_knownLimit_backLegSplitUnderThreshold_twoBlocksLater() public {
        assertEq(_splitBackLeg(2), 0, "no piece penalized");
    }

    /// two wallets, and the back leg sells 1% more than the front leg got
    function _inexactUnwind(uint256 gap) internal returns (uint256 pips) {
        _fund(w2);
        uint256 got = _out(_swap(bot, true, 1e19), true);
        _swap(alice, true, 1e19);
        _setArbBlock(START_BLOCK + gap);
        Snap memory a = _snap(false);
        BalanceDelta d = _swap(w2, false, got * 101 / 100);
        pips = _pips(a, false, _out(d, false));
    }

    function test_fix_twoWalletsInexactUnwind_sameBlock_caughtByGuard() public {
        assertGt(_inexactUnwind(0), BASE + 10_000, "back to the block-open price, plus a fine");
    }

    /// the evasion that was open before: front leg and victim in block N, the back leg the
    /// first swap of N+1 from another wallet, selling a different amount
    function test_fix_twoWalletsInexactUnwind_nextBlock_caughtByGuard() public {
        assertGt(_inexactUnwind(1), BASE + 10_000, "back to the previous block's open, plus a fine");
    }

    /// a dust swap put first in block N+1 doesn't reset what the back leg is held to
    function test_fix_dustFirstInNextBlock_backLegStillCaught() public {
        _fund(w2);
        _fund(dave);
        uint256 got = _out(_swap(bot, true, 1e19), true);
        _swap(alice, true, 1e19);
        _setArbBlock(START_BLOCK + 1);
        _swap(dave, true, 1e12); // first swap of N+1: sets that block's open price
        Snap memory a = _snap(false);
        BalanceDelta d = _swap(w2, false, got * 101 / 100);
        assertGt(_pips(a, false, _out(d, false)), BASE + 10_000, "still held to N's open");
    }

    function test_knownLimit_twoWalletsInexactUnwind_twoBlocksLater() public {
        assertApproxEqAbs(_inexactUnwind(2), BASE, 1);
    }

    /// a position shared by many depositors under one key: a dust add right before a
    /// withdrawal confiscates the fees everyone earned in that position
    function test_knownLimit_sharedPositionClawback() public {
        _fund(w2);
        int24 lo = TickMath.minUsableTick(10);
        int24 hi = TickMath.maxUsableTick(10);
        _setArbBlock(START_BLOCK + 5 * DONATE_INTERVAL);
        vm.prank(w2, w2);
        lpRouter.modifyLiquidity(key, ModifyLiquidityParams(lo, hi, 1e6, 0), "");
        for (uint256 i; i < 10; i++) {
            _swap(alice, i % 2 == 0, 2e19);
        }
        _setArbBlock(START_BLOCK + 6 * DONATE_INTERVAL - 1);
        vm.prank(w2, w2);
        lpRouter.modifyLiquidity(key, ModifyLiquidityParams(lo, hi, 1e6, 0), "");
        assertGt(_owed(false) + _owed(true), 0, "the shared position's fees were clawed back");
    }

    // ================================================================ weight & stream hardening

    /// Pre-initializing a pool at an extreme tick (+800_000) to buy huge raw `L` for pennies
    /// must never inflate `totalWeight` over genuine balanced liquidity added at fair price.
    function test_fix_extremeTickPreInitCannotInflateWeight() public {
        _fund(w2);
        PoolKey memory k = _key(hook, 100, 200);
        // 1. Attacker initializes the pool at an extreme tick (+800_000) before the project
        manager.initialize(k, TickMath.getSqrtPriceAtTick(800_000));

        // 1a. One-sided boundary add (`tick == tickLower`, 0 token1, tiny token0, huge L = 1e27)
        vm.prank(w2, w2);
        lpRouter.modifyLiquidity(
            k, ModifyLiquidityParams(800_000, 887_200, 1e27, bytes32(uint256(1))), ""
        );
        assertEq(hook.totalWeight(k.toId()), 0, "one-sided boundary add gets zero weight");

        // 1b. Two-sided extreme-tick add (`[799_800, 887_200]`): even if the attacker moves inside
        //     the range, `L = 1e8` requires ~2.34e23 token1 + 1 wei token0, and AM-GM + L cap
        //     bounds weight at `1e8` (tiny vs 1e21 honest LP).
        vm.prank(w2, w2);
        lpRouter.modifyLiquidity(
            k, ModifyLiquidityParams(799_800, 887_200, 1e8, bytes32(uint256(2))), ""
        );
        uint256 attWeight = hook.totalWeight(k.toId());
        assertLe(attWeight, 1e8, "AM-GM + L cap bounds extreme-tick weight");

        // 2. Attacker pushes the empty pool down to the real fair start price (`tick = 0`)
        vm.prank(w2, w2);
        router.swap(
            k,
            SwapParams(true, -1e18, TickMath.getSqrtPriceAtTick(0)),
            PoolSwapTest.TestSettings(false, false),
            ""
        );

        // 3. Honest LP adds 1000 / 1000 full-range liquidity (`LIQ = 1e21`) at tick = 0
        int24 lo = TickMath.minUsableTick(200);
        int24 hi = TickMath.maxUsableTick(200);
        lpRouter.modifyLiquidity(k, ModifyLiquidityParams(lo, hi, int256(LIQ), 0), "");
        uint256 totalW = hook.totalWeight(k.toId());
        assertGt(totalW, LIQ * 99 / 100, "honest LP owns >99.9999% of totalWeight");
        assertLt(attWeight * 1_000_000, totalW, "attacker share < 1 ppm");
    }

    /// Dust penalties (both in the same currency and in the other currency) at hour 23 of a 24 h
    /// stream must not reset the remaining reward's end timestamp by another 24 hours. They
    /// move it to at most 12 h ahead: a new penalty always vests over at least half a day.
    function test_fix_dustPenaltiesCannotStretchLpStream() public {
        _list(bot, ILFBotRegistry.BotType.Mev);
        _setArbBlock(START_BLOCK + 1);
        _swap(bot, true, 1e19); // large penalty in currency1 (`pending1`)
        (,,, , uint64 initialEnd1) = hook.lpStream(key.toId());
        assertEq(initialEnd1, vm.getBlockTimestamp() + 1 days);

        // Advance 23 hours: only 1 hour left for the remaining 1/24 of the large reward
        vm.warp(vm.getBlockTimestamp() + 23 hours);
        _setArbBlock(START_BLOCK + 2);

        // Attacker triggers 10 dust penalties in currency1 AND 10 dust penalties in currency0
        for (uint256 i; i < 10; i++) {
            _setArbBlock(START_BLOCK + 10 + i * 2);
            _swap(bot, true, 1e13); // tiny penalty in currency1
            _setArbBlock(START_BLOCK + 11 + i * 2);
            _swap(bot, false, 1e13); // tiny penalty in currency0 (other currency!)
        }

        (,,,, uint64 afterDustEnd1) = hook.lpStream(key.toId());
        // A reset moved it to now + 24 h (+23 h); now it moves to the 12 h floor (+11 h)
        assertLe(afterDustEnd1, vm.getBlockTimestamp() + hook.LP_STREAM_MIN() + 20, "at most 12 h ahead");
        assertLe(afterDustEnd1, initialEnd1 + 11 hours + 20, "not stretched by another 24 h");

        // Just past `afterDustEnd1`, honest LP collects >99.99% of total LP rewards on schedule
        vm.warp(afterDustEnd1 + 1);
        _setArbBlock(START_BLOCK + DONATE_INTERVAL + 100);
        (,, uint128 toLps,,) = hook.totals(key.toId(), _c(true));
        vm.getRecordedLogs();
        lpRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams(
                TickMath.minUsableTick(10), TickMath.maxUsableTick(10), 0, 0
            ),
            ""
        );
        uint256 collected1 = _rewardPaidLast();
        assertGe(collected1 * 10_000, uint256(toLps) * 9_999, "full 24 h stream collected on time");
    }

    function test_hookBytecodeUnderEip170Limit() public view {
        assertLt(address(hook).code.length, 24_576, "hook runtime bytecode under 24 KB");
    }

    // ================================================================ owner delays, brake

    /// the module owner's emergency brake: verdicts stop at once (the guard and the base fee
    /// stay), and come back only RESUME_DELAY after the owner asks
    function test_module_pauseVerdicts() public {
        _list(bot, ILFBotRegistry.BotType.Mev);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        module.pauseVerdicts();
        vm.prank(owner);
        module.pauseVerdicts();

        Snap memory a = _snap(true);
        BalanceDelta d = _swap(bot, true, 1e18);
        assertApproxEqAbs(_pips(a, true, _out(d, true)), BASE, 1, "no verdict");

        vm.prank(owner);
        module.resumeVerdicts();
        _setArbBlock(START_BLOCK + 5);
        a = _snap(true);
        d = _swap(bot, true, 1e18);
        assertApproxEqAbs(_pips(a, true, _out(d, true)), BASE, 1, "not back yet");

        vm.warp(vm.getBlockTimestamp() + module.RESUME_DELAY());
        _setArbBlock(START_BLOCK + 10);
        a = _snap(true);
        d = _swap(bot, true, 1e18);
        assertApproxEqAbs(_pips(a, true, _out(d, true)), BASE + 10_000, 1, "back");
    }

    /// a new Chainlink setting counts only FEEDS_DELAY later: no surprise fines
    function test_setFeeds_signalCountsAfterDelay() public {
        MockFeed f0 = new MockFeed();
        MockFeed f1 = new MockFeed();
        f0.set(1e8, vm.getBlockTimestamp(), vm.getBlockTimestamp());
        f1.set(1e8, vm.getBlockTimestamp(), vm.getBlockTimestamp());
        vm.prank(owner);
        module.setFeeds(key, address(f0), address(f1), 200, 1 hours);

        _swap(alice, true, 2e19); // the pool ~4% below the feeds
        _setArbBlock(START_BLOCK + 5);
        Snap memory a = _snap(false);
        BalanceDelta d = _swap(bob, false, 1e18);
        assertApproxEqAbs(_pips(a, false, _out(d, false)), BASE, 1, "not yet");

        vm.warp(vm.getBlockTimestamp() + module.FEEDS_DELAY());
        f0.set(1e8, vm.getBlockTimestamp(), vm.getBlockTimestamp());
        f1.set(1e8, vm.getBlockTimestamp(), vm.getBlockTimestamp());
        _setArbBlock(START_BLOCK + 10);
        a = _snap(false);
        d = _swap(bob, false, 1e18);
        assertApproxEqAbs(_pips(a, false, _out(d, false)), BASE + 10_000, 1, "counts");
    }

    /// turning the signal off counts right away
    function test_setFeeds_offRightAway() public {
        _setFeeds(1e8, 1e8, 60);
        vm.prank(owner);
        module.setFeeds(key, address(0), address(0), 0, 0);
        (address f0,,,,,,) = module.feeds(key.toId());
        assertEq(f0, address(0));
    }

    /// a new USD feed (called inside every swap) is used only USD_FEED_DELAY later
    function test_usdFeed_usedAfterDelay() public {
        MockFeed f = new MockFeed();
        f.set(300_000e8, vm.getBlockTimestamp(), vm.getBlockTimestamp());
        vm.prank(owner);
        hook.setUsdFeed(_c(true), address(f), 1 hours);
        _swap(alice, true, 1e18);
        assertGt(hook.treasuryOwed(_c(true)), 0, "not withdrawn yet");

        vm.warp(vm.getBlockTimestamp() + hook.USD_FEED_DELAY());
        f.set(300_000e8, vm.getBlockTimestamp(), vm.getBlockTimestamp());
        _swap(bob, true, 1e18);
        assertEq(hook.treasuryOwed(_c(true)), 0, "withdrawn once the feed counts");
    }

    /// the owner's Mev listing counts later too, and the maintainer can't remove it meanwhile
    function test_registry_ownerMevDelayed_maintainerCantRemove() public {
        address[] memory list = new address[](1);
        list[0] = bot;
        vm.prank(owner);
        registry.setBotTypes(list, ILFBotRegistry.BotType.Mev);
        assertEq(uint8(registry.botType(bot)), uint8(ILFBotRegistry.BotType.None), "not yet");
        vm.prank(maintainer);
        vm.expectRevert(abi.encodeWithSelector(LFBotRegistry.OwnerClassified.selector, bot));
        registry.setBotTypes(list, ILFBotRegistry.BotType.None);
        vm.warp(vm.getBlockTimestamp() + registry.OWNER_MEV_DELAY());
        assertEq(uint8(registry.botType(bot)), uint8(ILFBotRegistry.BotType.Mev), "counts");
        // the owner unlists right away
        vm.prank(owner);
        registry.setBotTypes(list, ILFBotRegistry.BotType.None);
        assertEq(uint8(registry.botType(bot)), uint8(ILFBotRegistry.BotType.None));
    }

    // ================================================================ next-block reversals

    /// A reversal one block after a move, with no module verdict, is mostly an honest trader:
    /// it gives the windfall back but pays no fine on top. 35% of that give-back goes to the LP
    /// stream, 65% to the treasury (with 65% in the stream a bot that is also an LP could win
    /// it back with a small share of the pool's capital)
    function test_nextBlockReversal_noFine_split35to65() public {
        _swap(alice, true, 3e19); // block N: a big buy, price ~6% off
        _setArbBlock(START_BLOCK + 1);
        vm.getRecordedLogs();
        _swap(bob, false, 1e19); // block N+1: an honest seller
        PenaltyLog memory p = _penaltyLog(address(hook));
        assertGt(p.guard, 0, "the windfall is given back");
        assertEq(p.fine, 0, "no fine on top");
        assertEq(p.lpShare, p.guard * 3_500 / 10_000, "35% into the LP stream");
        assertEq(p.treasuryShare, p.guard - p.lpShare, "65% to the treasury");
    }

    /// the same reversal inside the block keeps the fine and the LP share
    function test_sameBlockReversal_keepsFineAndLpShare() public {
        _swap(alice, true, 3e19);
        vm.getRecordedLogs();
        _swap(bob, false, 1e19);
        PenaltyLog memory p = _penaltyLog(address(hook));
        assertGt(p.fine, 0, "fine on top");
        assertGt(p.lpShare, 0, "LP share");
    }

    /// a listed bot reversing one block later is still fined
    function test_nextBlockReversal_withVerdict_fined() public {
        _list(bot, ILFBotRegistry.BotType.Mev);
        _swap(alice, true, 3e19);
        _setArbBlock(START_BLOCK + 1);
        vm.getRecordedLogs();
        _swap(bot, false, 1e19);
        PenaltyLog memory p = _penaltyLog(address(hook));
        assertGt(p.fine, 0, "verdict: fined");
        assertGt(p.lpShare, 0, "LP share as usual");
    }

    /// the module's estimate of a cross-block sandwich's gain is capped at 5%
    function test_gainEstimateCap_5pct() public view {
        assertEq(hook.MAX_GAIN_PIPS(), 50_000);
    }

    // ================================================================ pool isolation

    /// The hook's claims in a currency are shared by every pool. Even with a corrupted reward
    /// account, a position never takes more than its own pool's LP rewards: here the pool has
    /// none, so the treasury's claims stay whole.
    function test_lpPayout_cappedByOwnPoolRewards() public {
        for (uint256 i; i < 5; i++) {
            // one direction, so no penalty: only base fees, the hook holds treasury claims in
            // token0 and the pool has no LP rewards at all
            _swap(alice, false, 1e18);
        }
        (,, uint128 toLps,,) = hook.totals(key.toId(), _c(false));
        assertEq(toLps, 0, "the pool has no LP rewards");
        int24 lo = TickMath.minUsableTick(key.tickSpacing);
        int24 hi = TickMath.maxUsableTick(key.tickSpacing);
        bytes32 pk = keccak256(abi.encode(key.toId(), address(lpRouter), lo, hi, bytes32(0)));
        // corrupt the position's owed0 (upper 128 bits of the first struct slot)
        bytes32 slot = keccak256(abi.encode(pk, uint256(14)));
        uint256 word = uint256(vm.load(address(hook), slot));
        vm.store(address(hook), slot, bytes32((uint256(1e30) << 128) | uint128(word)));

        _setArbBlock(START_BLOCK + 10 * DONATE_INTERVAL); // out of the anti-JIT window
        uint256 held = _claims(address(hook), false);
        lpRouter.modifyLiquidity(key, ModifyLiquidityParams(lo, hi, 0, bytes32(0)), ""); // collect
        assertEq(_claims(address(hook), false), held, "no other pool's or the treasury's money");
        assertGe(held, hook.treasuryOwed(_c(false)), "treasury still covered");
    }

    // ================================================================ fine after a trade in the block before

    /// @dev a same-block sandwich with its back leg from another wallet selling 95% of the
    ///      front leg's output (the module doesn't recognise it), optionally after a dust
    ///      trade in the front leg's direction in the block before
    function _twoWalletSandwich(bool dustBefore) internal returns (PenaltyLog memory) {
        _setArbBlock(START_BLOCK + 10);
        if (dustBefore) _swap(carol, true, 1e15);
        _setArbBlock(START_BLOCK + 11);
        BalanceDelta f = _swap(bot, true, 3e19); // front leg
        _swap(alice, true, 5e19); // victim
        vm.getRecordedLogs();
        _swap(bob, false, uint256(int256(f.amount1())) * 95 / 100); // back leg
        return _penaltyLog(address(hook));
    }

    function test_fix_twoWalletSandwich_fined() public {
        PenaltyLog memory p = _twoWalletSandwich(false);
        assertEq(uint256(p.verdict), uint256(ILFTrapModule.Verdict.None), "no verdict");
        assertGt(p.fine, 0, "fined on top");
    }

    /// The previous block's open price is the tighter target after a dust trade there, which
    /// made the swap count as a next-block reversal and switched its fine off (audit
    /// 2026-11-28: 1.66 tokens of fine went to 0 for a 0.001-token trade). Without a verdict
    /// the fine now counts the gain within the swap's own block: it stays, with the usual
    /// 65/35 split.
    function test_fix_sameBlockFine_keptAfterTradeInBlockBefore() public {
        PenaltyLog memory p = _twoWalletSandwich(true);
        assertEq(uint256(p.verdict), uint256(ILFTrapModule.Verdict.None), "no verdict");
        assertGt(p.fine, 0, "still fined on top");
        uint256 penalty = p.guard + p.fine;
        assertEq(p.lpShare, penalty * 6_500 / 10_000, "65% into the LP stream, not 35%");
        assertEq(p.treasuryShare, penalty - p.lpShare, "35% to the treasury");
    }

    // ================================================================ guard blocks

    /// @dev a hook whose guard block spans `gb` chain blocks, its module bound, a filled pool
    function _hookGuardBlocks(uint256 gb, uint160 salt)
        internal
        returns (LFTrapHook h, PoolKey memory k)
    {
        LFTrapModule m =
            new LFTrapModule(manager, registry, owner, ARB_SYS, address(sequencer), WINDOW);
        address addr = address(FLAGS | (salt << 144));
        deployCodeTo(
            "LFTrapHook.sol:LFTrapHook",
            abi.encode(manager, m, owner, treasury, ARB_SYS, DONATE_INTERVAL, MODULE_GAS, gb, _quotes()),
            addr
        );
        h = LFTrapHook(addr);
        vm.prank(owner);
        m.bindHook(addr);
        k = _key(h, 500, 10);
        _initAndFill(k);
    }

    /// @dev a big buy at START_BLOCK (price ~6% off), an honest sell `later` chain blocks after
    function _reversalAfter(uint256 gb, uint160 salt, uint256 later)
        internal
        returns (PenaltyLog memory)
    {
        (LFTrapHook h, PoolKey memory k) = _hookGuardBlocks(gb, salt);
        _setArbBlock(START_BLOCK);
        _swapKey(k, alice, true, -int256(3e19), "");
        _setArbBlock(START_BLOCK + later);
        vm.getRecordedLogs();
        _swapKey(k, bob, false, -int256(1e19), "");
        return _penaltyLog(address(h));
    }

    function test_guardBlocks_bounds() public {
        assertEq(hook.guardBlocks(), GUARD_BLOCKS, "test hook: Ethereum behaviour");
        assertEq(hook.MAX_GUARD_BLOCKS(), 1_000);
        LFTrapModule m =
            new LFTrapModule(manager, registry, owner, ARB_SYS, address(sequencer), WINDOW);
        address addr = address(FLAGS | (uint160(0x6161) << 144));
        vm.expectRevert(LFTrapHook.InvalidGuardBlocks.selector);
        deployCodeTo(
            "LFTrapHook.sol:LFTrapHook",
            abi.encode(manager, m, owner, treasury, ARB_SYS, DONATE_INTERVAL, MODULE_GAS, uint256(0), _quotes()),
            addr
        );
        vm.expectRevert(LFTrapHook.InvalidGuardBlocks.selector);
        deployCodeTo(
            "LFTrapHook.sol:LFTrapHook",
            abi.encode(
                manager, m, owner, treasury, ARB_SYS, DONATE_INTERVAL, MODULE_GAS, uint256(1_001), _quotes()
            ),
            addr
        );
    }

    /// 10 chain blocks per guard block (START_BLOCK 1000 opens guard block 100): 5 blocks
    /// after a big buy is the same guard block, the full guard and the fine apply
    function test_guardBlocks_sameGuardBlock_fined() public {
        PenaltyLog memory p = _reversalAfter(10, 0x6262, 5);
        assertGt(p.guard, 0, "windfall given back");
        assertGt(p.fine, 0, "fined on top, as in the same block");
    }

    /// 15 blocks after: the next guard block, held to the previous open price, no fine
    function test_guardBlocks_nextGuardBlock_giveBackOnly() public {
        PenaltyLog memory p = _reversalAfter(10, 0x6363, 15);
        assertGt(p.guard, 0, "windfall given back");
        assertEq(p.fine, 0, "no fine on a reversal one guard block later");
        assertEq(p.lpShare, p.guard * 3_500 / 10_000, "35% into the LP stream");
    }

    /// 25 blocks after: two guard blocks later, out of the guard's reach
    function test_guardBlocks_twoGuardBlocksLater_free() public {
        PenaltyLog memory p = _reversalAfter(10, 0x6464, 25);
        assertEq(p.guard + p.fine, 0, "no penalty");
    }

    /// with one chain block per guard block the same 5-block gap is out of reach
    function test_guardBlocks_oneBlock_fiveBlocksLater_free() public {
        PenaltyLog memory p = _reversalAfter(1, 0x6565, 5);
        assertEq(p.guard + p.fine, 0, "no penalty");
    }

    // ================================================================ bundled swaps from a listed bot

    /// @dev a swap with tx.origin `origin` whose PoolManager caller is `via`
    function _swapVia(PoolSwapTest via, address origin, bool zeroForOne, uint256 amountIn)
        internal
    {
        vm.startPrank(origin, origin);
        t0.approve(address(via), type(uint256).max);
        t1.approve(address(via), type(uint256).max);
        via.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: zeroForOne
                    ? TickMath.MIN_SQRT_PRICE + 1
                    : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        vm.stopPrank();
    }

    /// A bot contract listed as Mev sends its swap as a UserOperation through a public bundler
    /// (tx.origin listed as Bundler): the listing still counts, 1% on top (audit 2026-11-28)
    function test_fix_bundledSwapFromListedBotContract_fined() public {
        _list(bundler, ILFBotRegistry.BotType.Bundler);
        PoolSwapTest botContract = new PoolSwapTest(manager);
        _list(address(botContract), ILFBotRegistry.BotType.Mev);
        vm.getRecordedLogs();
        _swapVia(botContract, bundler, true, 1e19);
        PenaltyLog memory p = _penaltyLog(address(hook));
        assertEq(uint256(p.verdict), uint256(ILFTrapModule.Verdict.Mev), "listed bot contract");
        assertGt(p.fine, 0, "fined on top");
    }

    /// a protected router stays out of reach under a bundler origin too, even if listed
    function test_fix_bundledSwapThroughProtectedRouter_notFined() public {
        _list(bundler, ILFBotRegistry.BotType.Bundler);
        address[] memory a = new address[](1);
        a[0] = address(router);
        vm.prank(owner);
        registry.setProtected(a, true);
        _list(address(router), ILFBotRegistry.BotType.Mev);
        vm.getRecordedLogs();
        _swapVia(router, bundler, true, 1e19);
        PenaltyLog memory p = _penaltyLog(address(hook));
        assertEq(p.guard + p.fine, 0, "base fee only");
    }

    /// an unlisted contract under a bundler origin: base fee only, as before
    function test_fix_bundledSwapFromUnlistedContract_notFined() public {
        _list(bundler, ILFBotRegistry.BotType.Bundler);
        PoolSwapTest other = new PoolSwapTest(manager);
        vm.getRecordedLogs();
        _swapVia(other, bundler, true, 1e19);
        PenaltyLog memory p = _penaltyLog(address(hook));
        assertEq(p.guard + p.fine, 0, "base fee only");
    }

    // ================================================================ LP capital (issue 47)
    // The LP share reaches the positions with weight only in proportion to the pool's capital
    // they hold (totalWeight / totalCapital); the part of capital without weight (one-sided
    // deposits) goes to the treasury. Before, a bot's dust position took the whole LP share of
    // a pool whose LPs deposited one-sided, and the sandwich paid.

    PoolKey internal capKey;
    bytes32 internal constant DUST_SALT = bytes32(uint256(0xd057));

    /// @dev a 1000/1000 pool whose liquidity was added one-sided: [min, 0] holds token1 and
    ///      [0, max] token0. As deep as full range, but with no LP weight
    function _oneSidedPool() internal {
        capKey = _key(hook, 500, 20);
        manager.initialize(capKey, TickMath.getSqrtPriceAtTick(0));
        int24 lo = TickMath.minUsableTick(20);
        int24 hi = TickMath.maxUsableTick(20);
        lpRouter.modifyLiquidity(capKey, ModifyLiquidityParams(0, hi, int256(LIQ), 0), "");
        lpRouter.modifyLiquidity(capKey, ModifyLiquidityParams(lo, 0, int256(LIQ), 0), "");
    }

    /// @dev a same-block sandwich in `k`, victim 10% of the pool
    function _sandwichIn(PoolKey memory k) internal returns (PenaltyLog memory p) {
        uint256 got1 = _out(_swapKey(k, bot, true, -int256(3e18), ""), true);
        _swapKey(k, alice, true, -int256(1e20), "");
        vm.getRecordedLogs();
        _swapKey(k, bot, false, -int256(got1), "");
        p = _penaltyLog(address(hook));
        assertGt(p.guard + p.fine, 0, "penalized");
    }

    /// @dev the bot adds (liq > 0) or removes a full-range position; returns the LP reward
    ///      paid on a removal, token0 + token1
    function _botLp(PoolKey memory k, int256 liq) internal returns (uint256 reward) {
        int24 lo = TickMath.minUsableTick(k.tickSpacing);
        int24 hi = TickMath.maxUsableTick(k.tickSpacing);
        vm.getRecordedLogs();
        vm.prank(bot, bot);
        lpRouter.modifyLiquidity(k, ModifyLiquidityParams(lo, hi, liq, DUST_SALT), "");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (
                logs[i].emitter == address(hook)
                    && logs[i].topics[0] == LFTrapHook.LpRewardPaid.selector
            ) {
                (, uint256 a0, uint256 a1) = abi.decode(logs[i].data, (bytes32, uint256, uint256));
                reward += a0 + a1;
            }
        }
    }

    /// @dev past the anti-JIT window and the whole stream
    function _afterStream() internal {
        _setArbBlock(vm.getBlockNumber() + START_BLOCK + 2 * DONATE_INTERVAL);
        vm.warp(vm.getBlockTimestamp() + 25 hours);
    }

    /// @dev the LP share before the capital scaling: 70% for a sandwich, 65% otherwise
    function _lpBps(PenaltyLog memory p) internal pure returns (uint256) {
        return p.verdict == ILFTrapModule.Verdict.MevVictim
                || p.verdict == ILFTrapModule.Verdict.MevVictimToLp ? 7_000 : 6_500;
    }

    /// the PoC: one-sided LPs, the bot adds 0.1% of the capital 6 h after its sandwich
    function test_fix_weightlessPool_lpShareToTreasury_dustAddedAfter() public {
        _oneSidedPool();
        _fund(bot);
        assertEq(hook.totalWeight(capKey.toId()), 0, "no LP weight");
        uint256 t0 = hook.treasuryOwed(_c(false));
        PenaltyLog memory p = _sandwichIn(capKey);
        assertEq(p.lpShare, 0, "nothing for the LP stream");
        assertEq(p.treasuryShare, p.guard + p.fine, "the LP part to the treasury");
        assertGt(hook.treasuryOwed(_c(false)) - t0, p.treasuryShare, "and the base fee");

        vm.warp(vm.getBlockTimestamp() + 6 hours);
        _botLp(capKey, 1e18);
        _afterStream();
        assertEq(_botLp(capKey, -1e18), 0, "no reward for the dust position");
    }

    /// dust added before the sandwich: the bot gets its capital share (~0.1%), not the whole
    /// LP share
    function test_fix_weightlessPool_dustAddedBefore_getsItsCapitalShareOnly() public {
        _oneSidedPool();
        _fund(bot);
        _botLp(capKey, 1e18);
        uint256 wBot = hook.totalWeight(capKey.toId());
        uint256 cap = hook.totalCapital(capKey.toId());
        assertApproxEqRel(cap, 1000 * wBot + wBot, 0.01e18, "1000 tokens of capital + the bot's 1");
        PenaltyLog memory p = _sandwichIn(capKey);
        uint256 lpFull = (p.guard + p.fine) * _lpBps(p) / 10_000;
        assertApproxEqRel(p.lpShare, lpFull * wBot / cap, 0.01e18, "the bot's capital share only");
        _afterStream();
        uint256 reward = _botLp(capKey, -1e18);
        assertApproxEqAbs(reward, p.lpShare, 2, "all of that small share");
        assertLt(reward * 500, p.guard + p.fine, "under 0.2% of the penalty");
    }

    /// the last position with weight leaves while the stream vests: the rest goes to the
    /// treasury instead of waiting for the next position with weight
    function test_fix_lastWeightedLpLeaves_streamToTreasury() public {
        PenaltyLog memory p = _sandwichIn(key);
        assertGt(p.lpShare, 0, "an LP share for setUp's full-range position");
        _setArbBlock(START_BLOCK + DONATE_INTERVAL + 1);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        uint256 t0 = hook.treasuryOwed(_c(false));
        lpRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams(
                TickMath.minUsableTick(10), TickMath.maxUsableTick(10), -int256(LIQ), 0
            ),
            ""
        );
        assertEq(hook.totalWeight(key.toId()), 0, "no weight left");
        assertEq(hook.totalCapital(key.toId()), 0, "no capital left");
        assertEq(_owed(false), 0, "nothing waits in the stream");
        assertGt(hook.treasuryOwed(_c(false)), t0, "the rest went to the treasury");
        assertApproxEqAbs(
            _claims(address(hook), false),
            hook.treasuryOwed(_c(false)),
            2,
            "claims: the treasury, nothing else owed"
        );

        _fund(bot);
        _botLp(key, 1e18);
        _afterStream();
        assertEq(_botLp(key, -1e18), 0, "a later dust position gets nothing");
    }

    /// a balanced pool keeps the full LP share: capital and weight are the same there
    function test_fix_balancedPool_lpShareUnchanged() public {
        assertApproxEqRel(
            hook.totalCapital(key.toId()), hook.totalWeight(key.toId()), 1e9, "capital == weight"
        );
        PenaltyLog memory p = _sandwichIn(key);
        uint256 lpFull = (p.guard + p.fine) * _lpBps(p) / 10_000;
        assertApproxEqAbs(p.lpShare, lpFull, 1, "the full LP share to the stream");
    }

    /// JIT fees clawed back in a pool without weight go to the treasury too
    function test_fix_weightlessPool_jitClawbackToTreasury() public {
        _oneSidedPool();
        _fund(bot);
        // a JIT position: added, swapped through, removed in the same block
        _botLp(capKey, int256(LIQ));
        _swapKey(capKey, alice, true, -int256(1e20), "");
        uint256 t1 = hook.treasuryOwed(_c(true));
        uint256 t0 = hook.treasuryOwed(_c(false));
        _botLp(capKey, -int256(LIQ));
        (uint128 p0, uint128 p1,,,) = hook.lpStream(capKey.toId());
        (,, uint128 toLps0,,) = hook.totals(capKey.toId(), _c(false));
        assertGt(hook.treasuryOwed(_c(false)) - t0, 0, "the clawed back fees went to the treasury");
        assertEq(hook.treasuryOwed(_c(true)), t1, "no token1 fees: alice paid token0");
        assertEq(uint256(p0) + p1, 0, "nothing in the LP stream");
        assertEq(toLps0, 0, "nothing counted for LPs");
    }

    // ================================================================ which pools the hook takes

    /// @dev a pool of `a` and `b` with the test hook, initialized at price 1
    function _initPool(address a, address b) internal {
        (address c0, address c1) = a < b ? (a, b) : (b, a);
        manager.initialize(
            PoolKey(Currency.wrap(c0), Currency.wrap(c1), 3000, 60, IHooks(address(hook))),
            TickMath.getSqrtPriceAtTick(0)
        );
    }

    /// native ETH pairs with any token: ETH/[any token]
    function test_pool_nativeEthWithAnyToken_allowed() public {
        TrapToken any = new TrapToken("ANY", 18);
        _initPool(address(0), address(any));
    }

    /// a quote token (WETH, USDC, ... on the real networks; t1 here) pairs with any token, on
    /// either side of the pair: WETH/[any token]
    function test_pool_quoteTokenWithAnyToken_allowed() public {
        assertTrue(hook.isQuoteToken(Currency.wrap(address(t1))), "t1 is a quote token");
        TrapToken any = new TrapToken("ANY", 18);
        _initPool(address(t1), address(any));
        TrapToken other = new TrapToken("OTHER", 6);
        _initPool(address(other), address(t1));
    }

    /// two tokens neither of which is native ETH or a quote token: refused
    function test_pool_twoOtherTokens_refused() public {
        TrapToken a = new TrapToken("A2", 18);
        TrapToken b = new TrapToken("B2", 18);
        (address c0, address c1) = address(a) < address(b) ? (address(a), address(b)) : (address(b), address(a));
        PoolKey memory k = PoolKey(Currency.wrap(c0), Currency.wrap(c1), 3000, 60, IHooks(address(hook)));
        vm.expectRevert();
        manager.initialize(k, TickMath.getSqrtPriceAtTick(0));
    }
}
