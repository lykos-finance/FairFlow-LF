// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {CustomRevert} from "v4-core/libraries/CustomRevert.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {TransientStateLibrary} from "v4-core/libraries/TransientStateLibrary.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {SwapParams, ModifyLiquidityParams} from "v4-core/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTest} from "v4-core/test/PoolModifyLiquidityTest.sol";

import {LFTrapHook, TRAP_HOOK_FLAGS} from "../../src/h-trap/LFTrapHook.sol";
import {LFTrapModule} from "../../src/h-trap/LFTrapModule.sol";
import {ILFTrapModule} from "../../src/h-trap/interfaces/ILFTrapModule.sol";
import {LFBotRegistry} from "../../src/h-trap/LFBotRegistry.sol";
import {ILFBotRegistry} from "../../src/h-trap/interfaces/ILFBotRegistry.sol";

contract TrapToken is ERC20 {
    uint8 internal immutable _dec;

    constructor(string memory name, uint8 dec) ERC20(name, name) {
        _dec = dec;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev etched at 0x64: forks run in revm, which has no Arbitrum precompiles
contract MockArbSys {
    uint256 public n;

    function set(uint256 v) external {
        n = v;
    }

    function arbBlockNumber() external view returns (uint256) {
        return n;
    }
}

/// @dev a module version that always answers the same
contract FixedModule is ILFTrapModule {
    Verdict internal immutable _verdict;
    address internal immutable _victim;

    constructor(Verdict v, address victim) {
        _verdict = v;
        _victim = victim;
    }

    function inspect(SwapInfo calldata)
        external
        view
        returns (Verdict, address, uint256, Update memory u)
    {
        return (_verdict, _victim, 0, u);
    }
}

/// @dev answers like a module but takes from the PoolManager first, leaving a debt: with a
///      plain CALL that reverted every swap (CurrencyNotSettled)
contract BlockingModule {
    IPoolManager internal immutable manager;
    Currency internal immutable c;

    constructor(IPoolManager m, Currency currency) {
        manager = m;
        c = currency;
    }

    function inspect(ILFTrapModule.SwapInfo calldata)
        external
        returns (ILFTrapModule.Verdict, address, uint256, ILFTrapModule.Update memory u)
    {
        manager.take(c, address(this), 1);
        return (ILFTrapModule.Verdict.None, address(0), 0, u);
    }
}

contract MockFeed {
    uint8 public decimals = 8;
    int256 public answer;
    uint256 public startedAt;
    uint256 public updatedAt;

    function set(int256 a, uint256 s, uint256 u) external {
        answer = a;
        startedAt = s;
        updatedAt = u;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, startedAt, updatedAt, 1);
    }
}

/// @dev two swaps in one unlock: `first` 0->1, then `second` 1->0, settled at the end
contract CycleRouter is IUnlockCallback {
    using TransientStateLibrary for IPoolManager;

    IPoolManager internal immutable manager;

    constructor(IPoolManager m) {
        manager = m;
    }

    function cycle(PoolKey calldata first, PoolKey calldata second, uint256 amountIn) external {
        manager.unlock(abi.encode(first, second, amountIn, msg.sender));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (PoolKey memory first, PoolKey memory second, uint256 amountIn, address payer) =
            abi.decode(data, (PoolKey, PoolKey, uint256, address));
        BalanceDelta d = manager.swap(
            first, SwapParams(true, -int256(amountIn), TickMath.MIN_SQRT_PRICE + 1), ""
        );
        manager.swap(
            second,
            SwapParams(false, -int256(uint256(uint128(d.amount1()))), TickMath.MAX_SQRT_PRICE - 1),
            ""
        );
        _settle(first.currency0, payer);
        _settle(first.currency1, payer);
        return "";
    }

    function _settle(Currency c, address payer) internal {
        int256 delta = manager.currencyDelta(address(this), c);
        if (delta < 0) {
            manager.sync(c);
            IERC20(Currency.unwrap(c)).transferFrom(payer, address(manager), uint256(-delta));
            manager.settle();
        } else if (delta > 0) {
            manager.take(c, payer, uint256(delta));
        }
    }
}

/// @dev Zero-capital flash-accounting JIT sniper: adds liquidity, swaps, removes inside a single
///      `unlock()` (with optional `+1` liquidity collect-bypass attempt), trying to take the
///      swap's LP fees and a share of the LP rewards.
contract ZeroCapJitSniper is IUnlockCallback {
    using TransientStateLibrary for IPoolManager;

    IPoolManager internal immutable manager;

    constructor(IPoolManager m) {
        manager = m;
    }

    function snipe(PoolKey calldata key, int256 jitLiq, bool usePlusOneTrick, uint256 swapIn)
        external
    {
        manager.unlock(abi.encode(key, jitLiq, usePlusOneTrick, swapIn, msg.sender));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (PoolKey memory key, int256 jitLiq, bool usePlusOneTrick, uint256 swapIn, address payer) =
            abi.decode(data, (PoolKey, int256, bool, uint256, address));
        int24 tl = TickMath.minUsableTick(key.tickSpacing);
        int24 tu = TickMath.maxUsableTick(key.tickSpacing);

        // 1. Add huge in-range JIT liquidity (zero capital upfront due to flash accounting)
        manager.modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: tl, tickUpper: tu, liquidityDelta: jitLiq, salt: 0}), ""
        );
        // 2. A (penalized) swap: its LP fee lands on the JIT liquidity, its LP share goes to the
        //    24 h reward stream
        manager.swap(key, SwapParams(true, -int256(swapIn), TickMath.MIN_SQRT_PRICE + 1), "");
        // 3. Try to harvest the swap's LP fees either via `+1` add-liquidity trick or direct removal
        if (usePlusOneTrick) {
            manager.modifyLiquidity(
                key, ModifyLiquidityParams({tickLower: tl, tickUpper: tu, liquidityDelta: 1, salt: 0}), ""
            );
            manager.modifyLiquidity(
                key,
                ModifyLiquidityParams({tickLower: tl, tickUpper: tu, liquidityDelta: -(jitLiq + 1), salt: 0}),
                ""
            );
        } else {
            manager.modifyLiquidity(
                key, ModifyLiquidityParams({tickLower: tl, tickUpper: tu, liquidityDelta: -jitLiq, salt: 0}), ""
            );
        }

        _settle(key.currency0, payer);
        _settle(key.currency1, payer);
        return "";
    }

    function _settle(Currency c, address payer) internal {
        int256 delta = manager.currencyDelta(address(this), c);
        if (delta < 0) {
            manager.sync(c);
            IERC20(Currency.unwrap(c)).transferFrom(payer, address(manager), uint256(-delta));
            manager.settle();
        } else if (delta > 0) {
            manager.take(c, payer, uint256(delta));
        }
    }
}

/// @dev Executes two legs across two separate routers and two separate `unlock` calls in one tx
contract SplitUnlockCycleBot {
    function run(PoolSwapTest r1, PoolSwapTest r2, PoolKey calldata key, uint256 amountIn) external {
        IERC20(Currency.unwrap(key.currency0)).approve(address(r1), type(uint256).max);
        IERC20(Currency.unwrap(key.currency1)).approve(address(r2), type(uint256).max);
        BalanceDelta d1 = r1.swap(
            key,
            SwapParams(true, -int256(amountIn), TickMath.MIN_SQRT_PRICE + 1),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
        r2.swap(
            key,
            SwapParams(false, -int256(uint256(uint128(d1.amount1()))), TickMath.MAX_SQRT_PRICE - 1),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
    }
}

/// @notice Trap hook + module against a real PoolManager. Robinhood Chain fork (ROBINHOOD_RPC_URL)
///         if FORK_ROBINHOOD=true, Ethereum mainnet otherwise. ROBINHOOD_RPC_URL alone, set for
///         deployments, doesn't switch the tests.
contract LFTrapTest is Test {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    address internal constant ROBINHOOD_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address internal constant MAINNET_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address internal constant ARB_SYS = address(0x64);
    uint160 internal constant FLAGS = TRAP_HOOK_FLAGS;
    uint256 internal constant WINDOW = 20;
    uint256 internal constant DONATE_INTERVAL = 100;
    uint256 internal constant MODULE_GAS = 300_000;
    /// @dev chain blocks per guard block (1: Ethereum behaviour)
    uint256 internal constant GUARD_BLOCKS = 1;
    uint256 internal constant LIQ = 1e21;
    uint256 internal constant START_BLOCK = 1_000;
    /// @dev two blocks after START_BLOCK: out of the guard's reach (it holds swaps to the
    ///      open price of their block and of the block before), still inside the module's
    ///      window. Tests of the module alone put their later legs here.
    uint256 internal constant PAST_GUARD = START_BLOCK + 2;
    /// @dev the hook's default base fee, pips (LFTrapHook.BASE_FEE_PIPS)
    uint256 internal constant BASE = 2_000;

    IPoolManager internal manager;
    PoolSwapTest internal router;
    PoolModifyLiquidityTest internal lpRouter;
    CycleRouter internal cycleRouter;
    TrapToken internal t0;
    TrapToken internal t1;
    LFBotRegistry internal registry;
    LFTrapModule internal module;
    LFTrapHook internal hook;
    MockFeed internal sequencer;
    PoolKey internal key;
    PoolKey internal plainKey; // same tokens, no hook

    address internal owner = makeAddr("owner");
    address internal maintainer = makeAddr("maintainer");
    address internal treasury = makeAddr("treasury");
    address internal alice = makeAddr("alice");
    address internal carol = makeAddr("carol");
    address internal bot = makeAddr("bot");
    address internal bob = makeAddr("bob");
    address internal bundler = makeAddr("bundler");

    /// @dev the module's gain estimate for the last `_victimSwap`: the victim's price move
    uint256 internal sandwichGainPips;

    function setUp() public virtual {
        if (vm.envOr("FORK_ROBINHOOD", false)) {
            vm.createSelectFork(vm.envString("ROBINHOOD_RPC_URL"));
            manager = IPoolManager(ROBINHOOD_MANAGER);
        } else {
            vm.createSelectFork(
                vm.envOr("ETH_RPC_URL", string("https://ethereum-rpc.publicnode.com"))
            );
            manager = IPoolManager(MAINNET_MANAGER);
        }
        assertGt(address(manager).code.length, 0, "no PoolManager");

        vm.etch(ARB_SYS, address(new MockArbSys()).code);
        _setArbBlock(START_BLOCK);

        TrapToken a = new TrapToken("A", 18);
        TrapToken b = new TrapToken("B", 18);
        (t0, t1) = address(a) < address(b) ? (a, b) : (b, a);

        router = new PoolSwapTest(manager);
        lpRouter = new PoolModifyLiquidityTest(manager);
        cycleRouter = new CycleRouter(manager);

        sequencer = new MockFeed();
        sequencer.set(0, vm.getBlockTimestamp() - 2 hours, vm.getBlockTimestamp());

        registry = new LFBotRegistry(owner, maintainer);
        (module, hook) = _deploy(MODULE_GAS, 0x1111);
        vm.prank(owner);
        module.bindHook(address(hook));

        key = _key(hook, 500, 10);
        plainKey = _key(LFTrapHook(address(0)), 3_000, 60);
        _initAndFill(key);
        _initAndFill(plainKey);

        address[5] memory actors = [alice, carol, bot, bob, bundler];
        for (uint256 i; i < actors.length; i++) {
            vm.etch(actors[i], ""); // mainnet: makeAddr keys are public, some have 7702 code
            t0.mint(actors[i], 1e24);
            t1.mint(actors[i], 1e24);
            vm.startPrank(actors[i]);
            t0.approve(address(router), type(uint256).max);
            t1.approve(address(router), type(uint256).max);
            t0.approve(address(cycleRouter), type(uint256).max);
            t1.approve(address(cycleRouter), type(uint256).max);
            vm.stopPrank();
        }
        // tests read the hook's events (Penalty, LpRewardPaid, ...) from here on
        vm.recordLogs();
    }

    // ---------------------------------------------------------------- helpers

    /// @dev tokens and approvals for the test routers, no code at the address
    function _fundAll(address who) internal {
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


    function _deploy(uint256 moduleGas, uint160 salt)
        internal
        returns (LFTrapModule m, LFTrapHook h)
    {
        m = new LFTrapModule(manager, registry, owner, ARB_SYS, address(sequencer), WINDOW);
        address addr = address(FLAGS | (salt << 144));
        deployCodeTo(
            "LFTrapHook.sol:LFTrapHook",
            abi.encode(manager, m, owner, treasury, ARB_SYS, DONATE_INTERVAL, moduleGas, GUARD_BLOCKS, _quotes()),
            addr
        );
        h = LFTrapHook(addr);
    }

    /// @dev the hook's quote tokens in tests: the two test tokens
    function _quotes() internal view returns (address[] memory q) {
        q = new address[](2);
        (q[0], q[1]) = (address(t0), address(t1));
    }

    function _key(LFTrapHook h, uint24 fee, int24 spacing)
        internal
        view
        returns (PoolKey memory)
    {
        return PoolKey({
            currency0: Currency.wrap(address(t0)),
            currency1: Currency.wrap(address(t1)),
            fee: fee,
            tickSpacing: spacing,
            hooks: IHooks(address(h))
        });
    }

    function _initAndFill(PoolKey memory k) internal {
        manager.initialize(k, TickMath.getSqrtPriceAtTick(0));
        t0.mint(address(this), 1e24);
        t1.mint(address(this), 1e24);
        t0.approve(address(lpRouter), type(uint256).max);
        t1.approve(address(lpRouter), type(uint256).max);
        lpRouter.modifyLiquidity(
            k,
            ModifyLiquidityParams({
                tickLower: TickMath.minUsableTick(k.tickSpacing),
                tickUpper: TickMath.maxUsableTick(k.tickSpacing),
                liquidityDelta: int256(LIQ),
                salt: 0
            }),
            ""
        );
    }

    function _setArbBlock(uint256 n) internal {
        MockArbSys(ARB_SYS).set(n);
    }

    function _swap(address who, bool zeroForOne, uint256 amountIn) internal returns (BalanceDelta) {
        return _swapData(who, zeroForOne, amountIn, "");
    }

    function _swapData(address who, bool zeroForOne, uint256 amountIn, bytes memory data)
        internal
        returns (BalanceDelta)
    {
        return _swapKey(key, who, zeroForOne, -int256(amountIn), data);
    }

    function _swapKey(
        PoolKey memory k,
        address who,
        bool zeroForOne,
        int256 amountSpecified,
        bytes memory data
    ) internal returns (BalanceDelta) {
        vm.prank(who, who);
        return router.swap(
            k,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amountSpecified,
                sqrtPriceLimitX96: zeroForOne
                    ? TickMath.MIN_SQRT_PRICE + 1
                    : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            data
        );
    }

    function _c(bool one) internal view returns (Currency) {
        return Currency.wrap(one ? address(t1) : address(t0));
    }

    function _claims(address who, bool one) internal view returns (uint256) {
        return manager.balanceOf(who, _c(one).toId());
    }

    /// @dev everything sent to the LP reward stream so far (penalty LP shares + JIT clawbacks)
    function _lp(bool one) internal view returns (uint256 toLps) {
        (,, toLps,,) = hook.totals(key.toId(), _c(one));
    }

    /// @dev the hook's key for a position added through `lpRouter`
    function _routerPk(PoolKey memory k, int24 lo, int24 hi, bytes32 salt)
        internal
        view
        returns (bytes32)
    {
        return keccak256(abi.encode(k.toId(), address(lpRouter), lo, hi, salt));
    }

    /// @dev what a liquidity change reverts with inside the anti-JIT window (PoolManager wraps
    ///      hook errors)
    function _collectTooSoon(address h, uint256 ready) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            h,
            IHooks.afterRemoveLiquidity.selector,
            abi.encodeWithSelector(LFTrapHook.CollectTooSoon.selector, ready),
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }

    /// @dev LP rewards still vesting in the stream
    function _owed(bool one) internal view returns (uint256) {
        (uint128 p0, uint128 p1,,,) = hook.lpStream(key.toId());
        return one ? p1 : p0;
    }

    struct Snap {
        uint256 treasury;
        uint256 lp;
    }

    function _snap(bool one) internal view returns (Snap memory s) {
        s.treasury = hook.treasuryOwed(_c(one));
        s.lp = _lp(one);
    }

    /// @dev what the last swap paid the hook, split
    function _diff(Snap memory a, Snap memory b)
        internal
        pure
        returns (uint256 treas, uint256 lp, uint256 fee)
    {
        treas = b.treasury - a.treasury;
        lp = b.lp - a.lp;
        fee = treas + lp;
    }

    /// @dev exact in, fee on the output: the user got `out` = gross - fee
    function _assertRate(uint256 out, uint256 fee, uint256 pips) internal pure {
        assertEq(fee, (out + fee) * pips / 1e6, "fee rate");
    }

    /// @dev exact in, no guard: fee = base + fine, each rounded down on the gross output
    function _assertFee(uint256 out, uint256 fee, uint256 basePips, uint256 finePips)
        internal
        pure
    {
        uint256 gross = out + fee;
        assertEq(fee, gross * basePips / 1e6 + gross * finePips / 1e6, "fee = base + fine");
    }

    /// @dev the penalty (guard + fine) inside an exact-in fee at the default base fee
    function _penalty(uint256 out, uint256 fee) internal pure returns (uint256) {
        return fee - (out + fee) * BASE / 1e6;
    }

    /// @dev the penalty of a sandwich back leg the guard can't see (a later block): the gain
    ///      the module estimates (victim's move x value) plus as much again, 1%..6%. `gross`
    ///      is also the value here: the back leg doesn't beat the block-open price.
    function _sandwichPenalty(uint256 gross) internal view returns (uint256) {
        uint256 est = gross * sandwichGainPips / 1e6;
        uint256 extra;
        if (est > gross * 10_000 / 1e6) {
            uint256 cap = gross * 60_000 / 1e6;
            extra = est < cap ? est : cap;
        }
        uint256 minFine = gross * 10_000 / 1e6;
        if (extra < minFine) extra = minFine;
        return est + extra;
    }

    /// @dev a sandwich back leg the guard can't see: base + the module's penalty, 70/30
    function _assertSandwichSplit(uint256 treas, uint256 lp, uint256 fee, uint256 out)
        internal
        view
    {
        _assertSplitPen(treas, lp, fee, out, _sandwichPenalty(out + fee), 7_000);
    }

    /// @dev a MEV verdict that isn't a sandwich, no guard: base + 1%, 65/35
    function _assertMevSplit(uint256 treas, uint256 lp, uint256 fee, uint256 out) internal pure {
        _assertSplitPen(treas, lp, fee, out, (out + fee) * 10_000 / 1e6, 6_500);
    }

    /// @dev fee = base + `pen`; `lpBps` of `pen` to the LP stream (70% for a sandwich, 65% for
    ///      other MEV), the rest of `fee` to the treasury. Nobody else is paid.
    function _assertSplitPen(
        uint256 treas,
        uint256 lp,
        uint256 fee,
        uint256 out,
        uint256 pen,
        uint256 lpBps
    ) internal pure {
        assertEq(fee, (out + fee) * BASE / 1e6 + pen, "fee = base + penalty");
        assertEq(lp, pen * lpBps / 10_000, "LP share");
        assertEq(treas, fee - lp, "treasury: base + the rest");
    }

    function _sqrtPrice(PoolKey memory k) internal view returns (uint160 sp) {
        (sp,,,) = manager.getSlot0(k.toId());
    }

    /// @dev a victim swap; records the module's gain estimate for a sandwich around it: the
    ///      victim's price move (2x its sqrtPrice move, as the module measures it), max 30%
    function _victimSwap(address who, uint256 amountIn, bytes memory data) internal {
        uint256 before = _sqrtPrice(key);
        _swapData(who, true, amountIn, data);
        uint256 impactPpm = (before - _sqrtPrice(key)) * 1e6 / before;
        uint256 pips = impactPpm * 2;
        if (pips > 300_000) pips = 300_000;
        sandwichGainPips = pips;
    }

    /// @dev bot buys token1, alice buys token1, next block bot sells token1: the back leg's
    ///      split. A new block: the guard sees nothing, only the module's fine applies.
    function _sandwich(address victimOrigin, bytes memory victimData)
        internal
        returns (uint256 treas, uint256 lp, uint256 fee, uint256 out)
    {
        BalanceDelta front = _swap(bot, true, 1e19);
        _victimSwap(victimOrigin, 1e19, victimData);
        _setArbBlock(PAST_GUARD);
        Snap memory a = _snap(false);
        BalanceDelta back = _swap(bot, false, uint256(uint128(front.amount1())));
        (treas, lp, fee) = _diff(a, _snap(false));
        out = uint256(uint128(back.amount0()));
    }

    function _list(address who, ILFBotRegistry.BotType t) internal {
        address[] memory list = new address[](1);
        list[0] = who;
        vm.prank(owner);
        registry.setBotTypes(list, t);
        // the owner's Mev listing counts OWNER_MEV_DELAY later
        if (t == ILFBotRegistry.BotType.Mev) vm.warp(vm.getBlockTimestamp() + registry.OWNER_MEV_DELAY());
    }

    // ---------------------------------------------------------------- base fee

    function test_plainSwap_baseFeeToTreasury() public {
        Snap memory a = _snap(true);
        BalanceDelta d = _swap(alice, true, 1e18);
        (uint256 treas, uint256 lp, uint256 fee) = _diff(a, _snap(true));
        assertGt(fee, 0);
        assertEq(lp, 0);
        assertEq(treas, fee);
        _assertRate(uint256(uint128(d.amount1())), fee, BASE);
        assertEq(_claims(address(hook), true), fee, "hook holds the fee as claims");
    }

    function test_exactOut_feeOnInput() public {
        uint256 before = hook.treasuryOwed(_c(false));
        BalanceDelta d = _swapKey(key, alice, true, int256(1e18), "");
        uint256 fee = hook.treasuryOwed(_c(false)) - before;
        assertEq(uint256(uint128(d.amount1())), 1e18, "got exactly what was asked");
        uint256 paid = uint256(uint128(-d.amount0()));
        assertEq(fee, (paid - fee) * BASE / 1e6);
    }

    // ---------------------------------------------------------------- sandwich

    function test_sandwich_split70to30() public {
        (uint256 treas, uint256 lp, uint256 fee, uint256 out) = _sandwich(alice, "");
        assertGt(sandwichGainPips, 10_000, "a 1%-of-pool victim moves the price ~2%");
        assertEq(uint8(_penaltyLog(address(hook)).verdict), uint8(ILFTrapModule.Verdict.MevVictim));
        _assertSandwichSplit(treas, lp, fee, out);
    }

    /// @dev a recipient in hookData (good or malformed) doesn't change who is paid: nobody
    function test_sandwich_recipientInHookData_sameSplit() public {
        (uint256 treas, uint256 lp, uint256 fee, uint256 out) =
            _sandwich(alice, abi.encode(carol));
        _assertSandwichSplit(treas, lp, fee, out);
        assertEq(_claims(carol, false), 0, "the recipient gets nothing");
    }

    function test_sandwich_badHookData_sameSplit() public {
        (uint256 treas, uint256 lp, uint256 fee, uint256 out) = _sandwich(alice, hex"1234");
        _assertSandwichSplit(treas, lp, fee, out);
    }

    /// @dev no victim the module can name: still a sandwich, the same 70/30
    function test_sandwich_victimIsListedBot_sameSplit() public {
        _list(alice, ILFBotRegistry.BotType.Trading);
        (uint256 treas, uint256 lp, uint256 fee, uint256 out) = _sandwich(alice, "");
        assertEq(
            uint8(_penaltyLog(address(hook)).verdict), uint8(ILFTrapModule.Verdict.MevVictimToLp)
        );
        _assertSandwichSplit(treas, lp, fee, out);
    }

    function test_sandwich_bundlerVictimWithoutHookData_sameSplit() public {
        _list(bundler, ILFBotRegistry.BotType.Bundler);
        (uint256 treas, uint256 lp, uint256 fee, uint256 out) = _sandwich(bundler, "");
        _assertSandwichSplit(treas, lp, fee, out);
    }

    function test_sandwich_bundlerVictimWithHookData_sameSplit() public {
        _list(bundler, ILFBotRegistry.BotType.Bundler);
        (uint256 treas, uint256 lp, uint256 fee, uint256 out) =
            _sandwich(bundler, abi.encode(carol));
        _assertSandwichSplit(treas, lp, fee, out);
    }

    /// @dev module logic only: the back leg comes a block later, so the guard has nothing
    function test_bundlerOrigin_neverSandwicher() public {
        _list(bundler, ILFBotRegistry.BotType.Bundler);
        BalanceDelta front = _swap(bundler, true, 1e19);
        _swap(alice, true, 1e19);
        _setArbBlock(PAST_GUARD);
        Snap memory a = _snap(false);
        BalanceDelta back = _swap(bundler, false, uint256(uint128(front.amount1())));
        (,, uint256 fee) = _diff(a, _snap(false));
        _assertRate(uint256(uint128(back.amount0())), fee, BASE);
    }

    function test_tradingBot_neverPenalized() public {
        _list(bot, ILFBotRegistry.BotType.Trading);
        (uint256 treas, uint256 lp, uint256 fee, uint256 out) = _sandwich(alice, "");
        _assertRate(out, fee, BASE);
        assertEq(lp, 0);
        assertEq(treas, fee);
    }

    function test_noFrontLeg_noPenalty() public {
        _swap(alice, true, 1e19);
        _setArbBlock(PAST_GUARD);
        Snap memory a = _snap(false);
        BalanceDelta d = _swap(bot, false, 1e19);
        (,, uint256 fee) = _diff(a, _snap(false));
        _assertRate(uint256(uint128(d.amount0())), fee, BASE);
    }

    /// @dev module logic only (next block). In the same block the guard takes the sell back to
    ///      the block-open price: see test_guard_ownRoundTripSameBlock.
    function test_sameTraderBuyThenSell_noPenalty() public {
        BalanceDelta d1 = _swap(alice, true, 1e19);
        _setArbBlock(PAST_GUARD);
        Snap memory a = _snap(false);
        BalanceDelta d2 = _swap(alice, false, uint256(uint128(d1.amount1())));
        (,, uint256 fee) = _diff(a, _snap(false));
        _assertRate(uint256(uint128(d2.amount0())), fee, BASE);
    }

    // ---------------------------------------------------------------- window (L2 blocks)

    function test_window_usesL2Blocks() public {
        BalanceDelta front = _swap(bot, true, 1e19);
        _swap(alice, true, 1e19);
        // block.number (L1 on Arbitrum) doesn't move, L2 blocks go past the window
        _setArbBlock(START_BLOCK + WINDOW + 1);
        Snap memory a = _snap(false);
        BalanceDelta back = _swap(bot, false, uint256(uint128(front.amount1())));
        (,, uint256 fee) = _diff(a, _snap(false));
        _assertRate(uint256(uint128(back.amount0())), fee, BASE);
    }

    function test_window_edgeStillCaught() public {
        BalanceDelta front = _swap(bot, true, 1e19);
        _swap(alice, true, 1e19);
        _setArbBlock(START_BLOCK + WINDOW);
        vm.getRecordedLogs();
        _swap(bot, false, uint256(uint128(front.amount1())));
        _assertSandwichVerdict(address(hook));
    }

    function test_noArbSys_fallsBackToBlockNumber() public {
        vm.etch(ARB_SYS, "");
        BalanceDelta front = _swap(bot, true, 1e19);
        _swap(alice, true, 1e19);
        vm.getRecordedLogs();
        _swap(bot, false, uint256(uint128(front.amount1())));
        _assertSandwichVerdict(address(hook));
    }

    // ---------------------------------------------------------------- bot list, cycle

    function test_listedMev_penalized() public {
        _list(bot, ILFBotRegistry.BotType.Mev);
        Snap memory a = _snap(true);
        BalanceDelta d = _swap(bot, true, 1e18);
        (uint256 treas, uint256 lp, uint256 fee) = _diff(a, _snap(true));
        _assertMevSplit(treas, lp, fee, uint256(uint128(d.amount1())));
    }

    function test_listedSenderContract_penalized() public {
        _list(address(router), ILFBotRegistry.BotType.Mev);
        Snap memory a = _snap(true);
        BalanceDelta d = _swap(alice, true, 1e18);
        (,, uint256 fee) = _diff(a, _snap(true));
        _assertFee(uint256(uint128(d.amount1())), fee, BASE, 10_000);
    }

    function test_cycleInOneUnlock_penalized() public {
        Snap memory a = _snap(false);
        vm.prank(bot, bot);
        vm.getRecordedLogs();
        cycleRouter.cycle(plainKey, key, 1e18);
        (, uint256 lp, uint256 fee) = _diff(a, _snap(false));
        // the hooked leg is the pool's first swap in the block: no guard, base + 1%
        PenaltyLog memory p = _penaltyLog(address(hook));
        assertEq(uint8(p.verdict), uint8(ILFTrapModule.Verdict.Mev), "cycle");
        assertEq(p.guard, 0, "first swap of the block");
        assertGt(p.fine, 0);
        assertEq(lp, p.fine * 6_500 / 10_000, "LP 65%");
        assertEq(p.treasuryShare, p.fine - lp, "treasury 35%");
        assertGt(fee, p.fine, "plus the base fee");
    }

    // ---------------------------------------------------------------- chainlink

    function _setFeeds(int256 p0, int256 p1, uint256 age)
        internal
        returns (MockFeed f0, MockFeed f1)
    {
        f0 = new MockFeed();
        f1 = new MockFeed();
        vm.prank(owner);
        module.setFeeds(key, address(f0), address(f1), 200, 1 hours);
        // a new setting counts FEEDS_DELAY later
        vm.warp(vm.getBlockTimestamp() + module.FEEDS_DELAY());
        f0.set(p0, vm.getBlockTimestamp() - age, vm.getBlockTimestamp() - age);
        f1.set(p1, vm.getBlockTimestamp() - age, vm.getBlockTimestamp() - age);
    }

    /// @dev alice pushes the pool ~4% below the feeds (threshold 2%), then `who` trades
    function _afterDepeg(address who, bool zeroForOne) internal returns (uint256 fee, uint256 out) {
        _swap(alice, true, 2e19);
        _setArbBlock(START_BLOCK + WINDOW + 5);
        Snap memory a = _snap(zeroForOne);
        BalanceDelta d = _swap(who, zeroForOne, 1e18);
        (,, fee) = _diff(a, _snap(zeroForOne));
        out = uint256(uint128(zeroForOne ? d.amount1() : d.amount0()));
    }

    function test_chainlink_swapBackToPeg_penalized() public {
        _setFeeds(1e8, 1e8, 60);
        (uint256 fee, uint256 out) = _afterDepeg(bob, false);
        _assertFee(out, fee, BASE, 10_000);
    }

    function test_chainlink_swapAwayFromPeg_notPenalized() public {
        _setFeeds(1e8, 1e8, 60);
        (uint256 fee, uint256 out) = _afterDepeg(bob, true);
        _assertRate(out, fee, BASE);
    }

    function test_chainlink_underThreshold_notPenalized() public {
        _setFeeds(1e8, 1e8, 60);
        _swap(alice, true, 1e17); // ~0.02% off, threshold is 2%
        _setArbBlock(START_BLOCK + WINDOW + 5);
        Snap memory a = _snap(false);
        BalanceDelta d = _swap(bob, false, 1e17);
        (,, uint256 fee) = _diff(a, _snap(false));
        _assertRate(uint256(uint128(d.amount0())), fee, BASE);
    }

    function test_chainlink_staleFeed_ignored() public {
        _setFeeds(1e8, 1e8, 2 hours);
        (uint256 fee, uint256 out) = _afterDepeg(bob, false);
        _assertRate(out, fee, BASE);
    }

    function test_chainlink_sequencerDown_ignored() public {
        _setFeeds(1e8, 1e8, 60);
        sequencer.set(1, vm.getBlockTimestamp() - 3 hours, vm.getBlockTimestamp());
        (uint256 fee, uint256 out) = _afterDepeg(bob, false);
        _assertRate(out, fee, BASE);
    }

    function test_chainlink_sequencerGracePeriod_ignored() public {
        _setFeeds(1e8, 1e8, 60);
        sequencer.set(0, vm.getBlockTimestamp() - 10 minutes, vm.getBlockTimestamp());
        (uint256 fee, uint256 out) = _afterDepeg(bob, false);
        _assertRate(out, fee, BASE);
    }

    function test_chainlink_feedPriceUsed() public {
        // feeds say token0 = 0.92 token1: the pool after alice's push (~0.96) is above it,
        // so selling token0 moves it toward the feed price
        _setFeeds(0.92e8, 1e8, 60);
        (uint256 fee, uint256 out) = _afterDepeg(bob, true);
        _assertFee(out, fee, BASE, 10_000);
    }

    function test_chainlink_differentDecimals() public {
        // a 6-decimal stable against an 18-decimal one (the quote token t1), both at $1
        TrapToken s6 = new TrapToken("S6", 6);
        TrapToken s18 = t1;
        (Currency c0, Currency c1) = address(s6) < address(s18)
            ? (Currency.wrap(address(s6)), Currency.wrap(address(s18)))
            : (Currency.wrap(address(s18)), Currency.wrap(address(s6)));
        PoolKey memory k = PoolKey(c0, c1, 500, 10, IHooks(address(hook)));
        bool sixIs0 = Currency.unwrap(c0) == address(s6);
        // raw price token1 per token0 = 1e12 or 1e-12
        int24 tick = sixIs0 ? int24(276_324) : int24(-276_324);
        manager.initialize(k, TickMath.getSqrtPriceAtTick(tick));

        MockFeed f0 = new MockFeed();
        MockFeed f1 = new MockFeed();
        f0.set(1e8, vm.getBlockTimestamp(), vm.getBlockTimestamp());
        f1.set(1e8, vm.getBlockTimestamp(), vm.getBlockTimestamp());
        vm.prank(owner);
        module.setFeeds(k, address(f0), address(f1), 200, 1 hours);
        (, uint8 exp0, uint8 exp1,,,, uint40 activeFrom) = module.feeds(k.toId());
        assertEq(activeFrom, vm.getBlockTimestamp() + module.FEEDS_DELAY(), "counts 48 h later");
        assertEq(sixIs0 ? exp1 : exp0, 12);
        assertEq(sixIs0 ? exp0 : exp1, 0);
    }

    function test_setFeeds_bounds() public {
        MockFeed f = new MockFeed();
        vm.startPrank(owner);
        // below 2% a pool is legitimately off the feeds
        vm.expectRevert(LFTrapModule.InvalidThreshold.selector);
        module.setFeeds(key, address(f), address(f), 199, 1 hours);
        vm.expectRevert(LFTrapModule.InvalidThreshold.selector);
        module.setFeeds(key, address(f), address(f), 2_001, 1 hours);
        vm.expectRevert(LFTrapModule.InvalidMaxAge.selector);
        module.setFeeds(key, address(f), address(f), 200, 0);
        vm.expectRevert(LFTrapModule.InvalidAddress.selector);
        module.setFeeds(key, address(f), address(0), 200, 1 hours);
        vm.stopPrank();

        vm.prank(maintainer);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, maintainer));
        module.setFeeds(key, address(f), address(f), 200, 1 hours);
    }

    // ---------------------------------------------------------------- module failures, gas

    function test_unboundModule_baseFee() public {
        (LFTrapModule m2, LFTrapHook h2) = _deploy(MODULE_GAS, 0x2222);
        m2;
        PoolKey memory k = _key(h2, 500, 10);
        _initAndFill(k);
        _list(bot, ILFBotRegistry.BotType.Mev); // ignored: the module can't answer yet
        uint256 before = h2.treasuryOwed(_c(true));
        vm.expectEmit(true, false, false, false, address(h2));
        emit LFTrapHook.ModuleFailed(k.toId());
        BalanceDelta d = _swapKey(k, bot, true, -int256(1e18), "");
        uint256 fee = h2.treasuryOwed(_c(true)) - before;
        _assertRate(uint256(uint128(d.amount1())), fee, BASE);
    }

    function test_notEnoughGasForModule_reverts() public {
        (LFTrapModule m2, LFTrapHook h2) = _deploy(1_500_000, 0x3333);
        vm.prank(owner);
        m2.bindHook(address(h2));
        PoolKey memory k = _key(h2, 500, 10);
        _initAndFill(k);

        SwapParams memory p = SwapParams(true, -int256(1e18), TickMath.MIN_SQRT_PRICE + 1);
        PoolSwapTest.TestSettings memory s = PoolSwapTest.TestSettings(false, false);
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(h2),
                IHooks.afterSwap.selector,
                abi.encodeWithSelector(LFTrapHook.NotEnoughGas.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        vm.prank(alice, alice);
        router.swap{gas: 1_200_000}(k, p, s, "");

        vm.prank(alice, alice);
        router.swap{gas: 3_000_000}(k, p, s, "");
    }

    function test_inspect_onlyHook() public {
        ILFTrapModule.SwapInfo memory info;
        info.key = key;
        vm.expectRevert(LFTrapModule.NotHook.selector);
        module.inspect(info);
    }

    function test_module_rejectsRegistryWithoutCode() public {
        // e.g. REGISTRY set to an address a dry run predicted but never deployed
        vm.expectRevert(LFTrapModule.InvalidAddress.selector);
        new LFTrapModule(
            manager, LFBotRegistry(makeAddr("nothing")), owner, ARB_SYS, address(0), WINDOW
        );
    }

    function test_bindHook_once() public {
        vm.prank(owner);
        vm.expectRevert(LFTrapModule.HookAlreadyBound.selector);
        module.bindHook(address(1));
    }

    function test_botList_access() public {
        address[] memory list = new address[](1);
        list[0] = bot;
        vm.prank(alice);
        vm.expectRevert(LFBotRegistry.NotManager.selector);
        registry.setBotTypes(list, ILFBotRegistry.BotType.Mev);

        vm.prank(owner);
        registry.setBotTypes(list, ILFBotRegistry.BotType.Mev);
        // the owner's Mev listing counts OWNER_MEV_DELAY later
        assertEq(uint8(registry.botType(bot)), uint8(ILFBotRegistry.BotType.None));
        vm.warp(vm.getBlockTimestamp() + registry.OWNER_MEV_DELAY());
        assertEq(uint8(registry.botType(bot)), uint8(ILFBotRegistry.BotType.Mev));

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        registry.setMaintainer(alice);

        vm.prank(owner);
        registry.setMaintainer(address(0));
        vm.prank(maintainer);
        vm.expectRevert(LFBotRegistry.NotManager.selector);
        registry.setBotTypes(list, ILFBotRegistry.BotType.None);
    }

    // ---------------------------------------------------------------- fixed, read-only module

    /// @dev a second hook bound to module `m`, with its own filled pool
    function _hookWith(address m, uint160 salt)
        internal
        returns (LFTrapHook h, PoolKey memory k)
    {
        address addr = address(FLAGS | (salt << 144));
        deployCodeTo(
            "LFTrapHook.sol:LFTrapHook",
            abi.encode(manager, m, owner, treasury, ARB_SYS, DONATE_INTERVAL, MODULE_GAS, GUARD_BLOCKS, _quotes()),
            addr
        );
        h = LFTrapHook(addr);
        k = _key(h, 500, 10);
        _initAndFill(k);
    }

    /// @dev Penalty event data, see LFTrapHook.Penalty
    struct PenaltyLog {
        ILFTrapModule.Verdict verdict;
        Currency currency;
        uint256 guard;
        uint256 fine;
        uint256 lpShare;
        uint256 treasuryShare;
    }

    /// @dev the last Penalty event `h` emitted since the logs were last read
    function _penaltyLog(address h) internal returns (PenaltyLog memory p) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == h && logs[i].topics[0] == LFTrapHook.Penalty.selector) {
                p = abi.decode(logs[i].data, (PenaltyLog));
            }
        }
    }

    /// @dev the last Penalty event `h` emitted since the logs were last read is a sandwich
    function _assertSandwichVerdict(address h) internal {
        ILFTrapModule.Verdict v = _penaltyLog(h).verdict;
        assertTrue(
            v == ILFTrapModule.Verdict.MevVictim || v == ILFTrapModule.Verdict.MevVictimToLp,
            "sandwich verdict"
        );
    }

    /// @dev guard + fine of the last Penalty event `h` emitted since the logs were last read
    function _penaltyFee(address h) internal returns (uint256) {
        PenaltyLog memory p = _penaltyLog(h);
        return p.guard + p.fine;
    }

    function test_module_cannotBeReplaced() public {
        (bool ok,) = address(hook).call(abi.encodeWithSignature("proposeModule(address)", alice));
        assertFalse(ok, "no proposeModule");
        (ok,) = address(hook).call(abi.encodeWithSignature("executeModule()"));
        assertFalse(ok, "no executeModule");
        assertEq(address(hook.module()), address(module));
    }

    /// @notice a module that leaves an unsettled delta would make every swap revert with
    ///         CurrencyNotSettled; called read-only it can't, the swap pays the base fee
    function test_module_cannotBlockSwaps() public {
        BlockingModule m = new BlockingModule(manager, Currency.wrap(address(t1)));
        (LFTrapHook h, PoolKey memory k) = _hookWith(address(m), 0x2222);
        vm.expectEmit(address(h));
        emit LFTrapHook.ModuleFailed(k.toId());
        BalanceDelta d = _swapKey(k, alice, true, -int256(1e18), "");
        uint256 out = uint256(uint128(d.amount1()));
        assertGt(out, 0, "swap went through");
        _assertRate(out, manager.balanceOf(address(h), _c(true).toId()), BASE);
    }

    function test_module_namedVictimGetsNothing() public {
        // a module that calls everyone a sandwicher and names itself the victim: the penalty
        // still goes only to LPs and the treasury
        address thief = makeAddr("thief");
        FixedModule m = new FixedModule(ILFTrapModule.Verdict.MevVictim, thief);
        (LFTrapHook h, PoolKey memory k) = _hookWith(address(m), 0x3333);
        vm.getRecordedLogs();
        BalanceDelta d = _swapKey(k, alice, true, -int256(1e18), "");
        PenaltyLog memory p = _penaltyLog(address(h));
        uint256 pen = p.guard + p.fine;
        // the module answered fine 0: the hook still charges the 1% minimum, never more
        uint256 fee = manager.balanceOf(address(h), _c(true).toId());
        _assertFee(uint256(uint128(d.amount1())), fee, BASE, 10_000);
        assertEq(pen, (uint256(uint128(d.amount1())) + fee) * 10_000 / 1e6, "1%");
        assertEq(p.lpShare + p.treasuryShare, pen, "LPs and treasury only");
        assertEq(manager.balanceOf(thief, _c(true).toId()), 0, "the named victim gets nothing");
    }

    // ---------------------------------------------------------------- LP reward stream, anti-JIT

    function test_lpShare_streamedNotDonated() public {
        _list(bot, ILFBotRegistry.BotType.Mev);
        _swap(bot, true, 1e18);
        uint256 lpShare = _lp(true);
        assertGt(lpShare, 0, "LP share accounted");
        assertEq(_owed(true), lpShare, "all of it waits in the 24 h stream");
        assertEq(
            _claims(address(hook), true),
            hook.treasuryOwed(_c(true)) + _owed(true),
            "the hook holds treasury + stream"
        );
    }

    /// nobody has weight: the LP share goes to the treasury instead of waiting for the first
    /// position with weight (a bot's dust position would take it all, SECURITY.md issue 47)
    function test_lpShare_toTreasuryWhileNoPositionHasWeight() public {
        _list(bot, ILFBotRegistry.BotType.Mev);
        PoolKey memory k = _key(hook, 3_000, 60);
        manager.initialize(k, TickMath.getSqrtPriceAtTick(0));
        // the only position is added out of range: capital, no weight
        lpRouter.modifyLiquidity(k, ModifyLiquidityParams(600, 1200, int256(LIQ), 0), "");
        lpRouter.modifyLiquidity(k, ModifyLiquidityParams(-600, 600, int256(LIQ), bytes32(uint256(1))), "");
        assertGt(hook.totalWeight(k.toId()), 0);
        // remove the in-range one: weight back to 0
        _setArbBlock(START_BLOCK + DONATE_INTERVAL);
        lpRouter.modifyLiquidity(k, ModifyLiquidityParams(-600, 600, -int256(LIQ), bytes32(uint256(1))), "");
        assertEq(hook.totalWeight(k.toId()), 0, "out-of-range liquidity has no weight");
        assertGt(hook.totalCapital(k.toId()), 0, "but it has capital");

        uint256 t0 = hook.treasuryOwed(_c(false));
        uint256 t1 = hook.treasuryOwed(_c(true));
        vm.getRecordedLogs();
        vm.prank(bot, bot);
        router.swap(
            k,
            SwapParams(false, -int256(1e18), TickMath.getSqrtPriceAtTick(700)),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
        PenaltyLog memory p = _penaltyLog(address(hook));
        assertGt(p.fine, 0, "fined");
        assertEq(p.lpShare, 0, "nothing for the LP stream");
        (uint128 p0, uint128 p1,,,) = hook.lpStream(k.toId());
        assertEq(uint256(p0) + p1, 0, "nothing waits in the stream");
        uint256 got = hook.treasuryOwed(_c(false)) - t0 + hook.treasuryOwed(_c(true)) - t1;
        assertGe(got, p.guard + p.fine, "the whole penalty went to the treasury");
    }

    /// @dev zero-capital JIT inside one unlock: add, penalized swap, remove. The swap's LP fee
    ///      on the JIT liquidity is clawed back; the penalty's LP share is in the stream and no
    ///      time has passed, so the JIT liquidity gets none of it.
    function _zeroCapJit(bool plusOne) internal {
        ZeroCapJitSniper sniper = new ZeroCapJitSniper(manager);
        _list(address(sniper), ILFBotRegistry.BotType.Mev); // its own swap is fined
        vm.startPrank(carol);
        t0.approve(address(sniper), type(uint256).max);
        t1.approve(address(sniper), type(uint256).max);
        vm.stopPrank();

        _setArbBlock(START_BLOCK + DONATE_INTERVAL);
        uint256 c0 = t0.balanceOf(carol);
        uint256 c1 = t1.balanceOf(carol);
        vm.prank(carol, carol);
        sniper.snipe(key, int256(LIQ * 1_000), plusOne, 1e19);
        (,,, uint64 jitClawbacks) = hook.poolStats(key.toId());
        assertGe(jitClawbacks, 1, "counted for the statistics");
        // carol paid the swap and its fine, got no LP fee and no reward back
        assertLt(t0.balanceOf(carol) + t1.balanceOf(carol), c0 + c1, "the JIT round trip lost");
        assertGt(_owed(false) + _owed(true), 0, "fees clawed back into the stream");
    }

    function test_jitAttack_zeroCapitalUnlockSniping_clawedBack() public {
        _zeroCapJit(false);
    }

    function test_jitAttack_plusOneCollectBypass_clawedBack() public {
        _zeroCapJit(true);
    }

    function test_jitAround_penalizedSwap_inSameBlock_clawedBack() public {
        _list(bot, ILFBotRegistry.BotType.Mev);
        int24 lo = TickMath.minUsableTick(key.tickSpacing);
        int24 hi = TickMath.maxUsableTick(key.tickSpacing);
        vm.startPrank(carol, carol);
        t0.approve(address(lpRouter), type(uint256).max);
        t1.approve(address(lpRouter), type(uint256).max);
        lpRouter.modifyLiquidity(key, ModifyLiquidityParams(lo, hi, int256(LIQ * 100), bytes32(uint256(7))), "");
        vm.stopPrank();
        uint256 streamBefore = _owed(false) + _owed(true);
        _swap(bot, true, 1e19); // ~99% of its LP fee lands on carol's JIT liquidity
        uint256 lpShare = _owed(false) + _owed(true) - streamBefore;
        vm.getRecordedLogs();
        vm.prank(carol, carol);
        lpRouter.modifyLiquidity(key, ModifyLiquidityParams(lo, hi, -int256(LIQ * 100), bytes32(uint256(7))), "");
        // her LP fee is taken back on the way out, same block; no reward had vested
        assertGt(_owed(false) + _owed(true), streamBefore + lpShare, "JIT fees clawed back");
        assertEq(_rewardPaid(address(hook)), 0, "no reward for a JIT position");
    }

    /// @dev total LpRewardPaid amounts since the logs were last read
    function _rewardPaid(address h) internal returns (uint256 total) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == h && logs[i].topics[0] == LFTrapHook.LpRewardPaid.selector) {
                (, uint256 a0, uint256 a1) = abi.decode(logs[i].data, (bytes32, uint256, uint256));
                total += a0 + a1;
            }
        }
    }

    /// @dev the only LP collects the whole LP share once the stream has run
    function test_honestLp_collectsStreamedReward() public {
        _list(bot, ILFBotRegistry.BotType.Mev);
        _swap(bot, true, 1e19);
        uint256 lpShare = _owed(true);
        assertGt(lpShare, 0);
        _setArbBlock(START_BLOCK + DONATE_INTERVAL);
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        _collect();
        uint256 half = _rewardPaid(address(hook));
        assertApproxEqRel(half, lpShare / 2, 1e15, "half after 12 h");

        vm.warp(vm.getBlockTimestamp() + 12 hours);
        _collect();
        assertApproxEqAbs(half + _rewardPaid(address(hook)), lpShare, 2, "all of it after 24 h");
        assertEq(_owed(true), 0, "stream empty");
    }

    /// @dev fee collect (liquidityDelta 0) on setUp's full-range position
    function _collect() internal {
        lpRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: TickMath.minUsableTick(key.tickSpacing),
                tickUpper: TickMath.maxUsableTick(key.tickSpacing),
                liquidityDelta: 0,
                salt: 0
            }),
            ""
        );
    }

    // ---------------------------------------------------------------- hardened MEV detection

    function test_sandwich_twoWallets_caught() public {
        address bot2 = makeAddr("bot2");
        vm.etch(bot2, "");
        t0.mint(bot2, 1e24);
        t1.mint(bot2, 1e24);
        vm.startPrank(bot2);
        t0.approve(address(router), type(uint256).max);
        t1.approve(address(router), type(uint256).max);
        vm.stopPrank();

        // Front leg signed by `bot`, victim by `alice`, back leg signed by `bot2`!
        BalanceDelta front = _swap(bot, true, 1e19);
        _victimSwap(alice, 1e19, "");
        _setArbBlock(PAST_GUARD);
        Snap memory a = _snap(false);
        BalanceDelta back = _swap(bot2, false, uint256(uint128(front.amount1())));
        (uint256 treas, uint256 lp, uint256 fee) = _diff(a, _snap(false));
        // alice compensated despite the 2-wallet sandwich
        _assertSandwichSplit(treas, lp, fee, uint256(uint128(back.amount0())));
    }

    function test_sandwich_dustSpamDoesNotEvictRingBuffer() public {
        BalanceDelta front = _swap(bot, true, 1e19);
        _victimSwap(alice, 1e19, "");
        // Attacker spams 20 dust swaps (more than RING = 16) trying to evict front-leg & victim
        for (uint256 i; i < 20; i++) {
            _swap(carol, true, 1_000);
        }
        _setArbBlock(PAST_GUARD);
        Snap memory a = _snap(false);
        BalanceDelta back = _swap(bot, false, uint256(uint128(front.amount1())));
        (uint256 treas, uint256 lp, uint256 fee) = _diff(a, _snap(false));
        // victim still compensated after 20 dust swaps
        _assertSandwichSplit(treas, lp, fee, uint256(uint128(back.amount0())));
    }

    function test_sandwich_gainEstimateIgnoresSmallDecoy() public {
        BalanceDelta front = _swap(bot, true, 1e19);
        _victimSwap(alice, 2e19, ""); // real victim ($20k equivalent)
        _swap(carol, true, 2e16); // attacker's decoy wallet doing 1000x smaller swap right after!
        _setArbBlock(PAST_GUARD);

        Snap memory a = _snap(false);
        BalanceDelta back = _swap(bot, false, uint256(uint128(front.amount1())));
        (uint256 treas, uint256 lp, uint256 fee) = _diff(a, _snap(false));
        // the gain is estimated from the largest-impact victim (alice), not the decoy
        _assertSandwichSplit(treas, lp, fee, uint256(uint128(back.amount0())));
    }

    function test_retailSmallFlip_notFalselyPenalizedAsSandwich() public {
        // Retail user `alice` buys a tiny amount (0.01% of pool), `bob` buys large, `alice` sells
        BalanceDelta d1 = _swap(alice, true, 1e17);
        _swap(bob, true, 1e19);
        _setArbBlock(PAST_GUARD);
        Snap memory a = _snap(false);
        BalanceDelta d2 = _swap(alice, false, uint256(uint128(d1.amount1())));
        (, uint256 lp, uint256 fee) = _diff(a, _snap(false));
        assertEq(lp, 0, "not flagged as sandwicher");
        _assertRate(uint256(uint128(d2.amount0())), fee, BASE);
    }

    function test_cycle_twoRoutersSettledAcrossUnlocks_caught() public {
        PoolSwapTest router2 = new PoolSwapTest(manager);
        SplitUnlockCycleBot splitBot = new SplitUnlockCycleBot();
        t0.mint(address(splitBot), 1e20);

        Snap memory a = _snap(false);
        vm.getRecordedLogs();
        vm.prank(bot, bot);
        splitBot.run(router, router2, key, 1e18);
        (, uint256 lp,) = _diff(a, _snap(false));
        PenaltyLog memory p = _penaltyLog(address(hook));
        // 2nd leg fined despite separate router & separate unlock
        assertEq(uint8(p.verdict), uint8(ILFTrapModule.Verdict.Mev), "cycle");
        assertEq(lp, (p.guard + p.fine) * 6_500 / 10_000, "LP 65%");
    }

    function test_setFeeds_excessiveDecimals_reverts() public {
        TrapToken hugeDec = new TrapToken("HUGE", 60);
        TrapToken smallDec = new TrapToken("SMALL", 6);
        (Currency c0, Currency c1) = address(hugeDec) < address(smallDec)
            ? (Currency.wrap(address(hugeDec)), Currency.wrap(address(smallDec)))
            : (Currency.wrap(address(smallDec)), Currency.wrap(address(hugeDec)));
        PoolKey memory k = PoolKey(c0, c1, 500, 10, IHooks(address(hook)));
        MockFeed f = new MockFeed();
        vm.prank(owner);
        vm.expectRevert(LFTrapModule.InvalidDecimals.selector);
        module.setFeeds(k, address(f), address(f), 200, 1 hours);
    }

    function test_poolBaseFee_zeroBaseFeeForOrganicRouting() public {
        vm.prank(owner);
        hook.setPoolBaseFee(key.toId(), 0);
        assertEq(hook.baseFeePips(key.toId()), 0);

        // Normal user pays 0% hook tax
        Snap memory a = _snap(true);
        _swap(alice, true, 1e18);
        (,, uint256 normalFee) = _diff(a, _snap(true));
        assertEq(normalFee, 0, "0% hook fee for organic traders");

        // MEV bot STILL pays the full 1% fine!
        _list(bot, ILFBotRegistry.BotType.Mev);
        _setArbBlock(START_BLOCK + 1); // a new block: alice's swap doesn't move the bot's baseline
        Snap memory b = _snap(true);
        BalanceDelta d = _swap(bot, true, 1e18);
        (,, uint256 mevFee) = _diff(b, _snap(true));
        _assertFee(uint256(uint128(d.amount1())), mevFee, 0, 10_000);
    }

    function test_poolBaseFee_defaultIsTwoTenthsPercent() public view {
        assertEq(hook.BASE_FEE_PIPS(), 2_000, "0.2%");
        assertEq(hook.baseFeePips(key.toId()), 2_000);
    }

    /// before the pool's first swap the owner sets any fee up to 0.2%; after it, only lower
    function test_poolBaseFee_onlyDownOnceTraded() public {
        vm.startPrank(owner);
        hook.setPoolBaseFee(key.toId(), 500);
        hook.setPoolBaseFee(key.toId(), 1_500); // not traded yet: may go up again
        vm.expectRevert(LFTrapHook.MaxBaseFeeExceeded.selector);
        hook.setPoolBaseFee(key.toId(), 2_001);
        vm.stopPrank();

        _swap(alice, true, 1e18);
        vm.startPrank(owner);
        vm.expectRevert(LFTrapHook.BaseFeeOnlyDown.selector);
        hook.setPoolBaseFee(key.toId(), 1_501);
        hook.setPoolBaseFee(key.toId(), 1_500); // the same is fine
        hook.setPoolBaseFee(key.toId(), 0); // lower is fine
        vm.expectRevert(LFTrapHook.BaseFeeOnlyDown.selector);
        hook.setPoolBaseFee(key.toId(), 1);
        vm.stopPrank();
        assertEq(hook.baseFeePips(key.toId()), 0);
    }

    function test_withdrawTreasury() public {
        _swap(alice, true, 1e18);
        _swap(alice, false, 1e18);
        uint256 owed1 = hook.treasuryOwed(_c(true));
        uint256 owed0 = hook.treasuryOwed(_c(false));
        hook.withdrawTreasury(_c(true));
        vm.prank(bob);
        hook.withdrawTreasury(_c(false));
        assertEq(t1.balanceOf(treasury), owed1);
        assertEq(t0.balanceOf(treasury), owed0);
        assertEq(hook.treasuryOwed(_c(true)), 0);
        assertEq(_claims(address(hook), true), 0);
        assertEq(hook.withdrawTreasury(_c(true)), 0);
    }

    // ---------------------------------------------------------------- gas

    function test_gas_report() public {
        _swapKey(plainKey, alice, true, -int256(1e18), "");
        _swap(alice, true, 1e18);
        uint256 g = gasleft();
        _swapKey(plainKey, bob, true, -int256(1e18), "");
        uint256 plain = g - gasleft();
        g = gasleft();
        _swap(bob, true, 1e18);
        uint256 trapped = g - gasleft();
        console.log("swap, no hook   :", plain);
        console.log("swap, trap hook :", trapped);
        console.log("hook overhead   :", trapped - plain);
    }
}
