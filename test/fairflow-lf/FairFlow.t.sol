// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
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

import {FairFlowHook, FAIRFLOW_HOOK_FLAGS} from "../../src/fairflow-lf/FairFlowHook.sol";
import {FairFlowLens} from "../../src/fairflow-lf/FairFlowLens.sol";

contract FairFlowToken is ERC20 {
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

/// @dev Non-0x64 mock ArbSys: Foundry 1.9 emulates ArbSys at 0x64 on chain-4663 forks.
contract MockArbSys {
    uint256 public n;

    function set(uint256 v) external {
        n = v;
    }

    function arbBlockNumber() external view returns (uint256) {
        return n;
    }
}

/// @dev Executes two swaps inside one unlock (batch solver, split-route, or multi-hop).
contract BatchRouter is IUnlockCallback {
    using TransientStateLibrary for IPoolManager;

    IPoolManager internal immutable manager;

    constructor(IPoolManager m) {
        manager = m;
    }

    function runTwo(
        PoolKey calldata first,
        bool firstZfo,
        PoolKey calldata second,
        bool secondZfo,
        uint256 amountIn,
        bool chainOutput
    ) external {
        manager.unlock(
            abi.encode(first, firstZfo, second, secondZfo, amountIn, chainOutput, msg.sender)
        );
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (
            PoolKey memory first,
            bool firstZfo,
            PoolKey memory second,
            bool secondZfo,
            uint256 amountIn,
            bool chainOutput,
            address payer
        ) = abi.decode(data, (PoolKey, bool, PoolKey, bool, uint256, bool, address));

        BalanceDelta d1 = manager.swap(
            first,
            SwapParams(
                firstZfo,
                -int256(amountIn),
                firstZfo ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            ),
            ""
        );
        uint256 secondIn = chainOutput
            ? uint256(uint128(firstZfo ? d1.amount1() : d1.amount0()))
            : amountIn;
        manager.swap(
            second,
            SwapParams(
                secondZfo,
                -int256(secondIn),
                secondZfo ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            ),
            ""
        );

        _settle(first.currency0, payer);
        _settle(first.currency1, payer);
        if (
            Currency.unwrap(second.currency0) != Currency.unwrap(first.currency0)
                && Currency.unwrap(second.currency0) != Currency.unwrap(first.currency1)
        ) _settle(second.currency0, payer);
        if (
            Currency.unwrap(second.currency1) != Currency.unwrap(first.currency0)
                && Currency.unwrap(second.currency1) != Currency.unwrap(first.currency1)
        ) _settle(second.currency1, payer);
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

/// @dev Settles input before calling swap (standard v4 prepay flow).
contract PrepayRouter is IUnlockCallback {
    using TransientStateLibrary for IPoolManager;

    IPoolManager internal immutable manager;

    constructor(IPoolManager m) {
        manager = m;
    }

    function prepaySwap(PoolKey calldata key, bool zeroForOne, uint256 amountIn) external {
        manager.unlock(abi.encode(key, zeroForOne, amountIn, msg.sender));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (PoolKey memory key, bool zeroForOne, uint256 amountIn, address payer) =
            abi.decode(data, (PoolKey, bool, uint256, address));
        Currency cin = zeroForOne ? key.currency0 : key.currency1;
        Currency cout = zeroForOne ? key.currency1 : key.currency0;
        manager.sync(cin);
        IERC20(Currency.unwrap(cin)).transferFrom(payer, address(manager), amountIn);
        manager.settle();
        manager.swap(
            key,
            SwapParams(
                zeroForOne,
                -int256(amountIn),
                zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            ),
            ""
        );
        int256 dOut = manager.currencyDelta(address(this), cout);
        if (dOut > 0) manager.take(cout, payer, uint256(dOut));
        return "";
    }
}

/// @notice Shared fork setup and helpers for FairFlow-LF tests (no `test_` functions so
///         subclasses do not re-run the core suite).
abstract contract FairFlowBaseTest is Test {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    address internal constant ROBINHOOD_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address internal constant MAINNET_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    uint160 internal constant FLAGS = FAIRFLOW_HOOK_FLAGS;
    uint256 internal constant JIT_WINDOW = 50;
    uint256 internal constant GUARD_BLOCKS = 1;
    uint256 internal constant LIQ = 1e21;
    uint256 internal constant START_BLOCK = 1_000;
    uint256 internal constant BASE = 2_000;

    IPoolManager internal manager;
    PoolSwapTest internal router;
    PoolModifyLiquidityTest internal lpRouter;
    BatchRouter internal batchRouter;
    PrepayRouter internal prepayRouter;
    MockArbSys internal arbSys;
    FairFlowToken internal t0;
    FairFlowToken internal t1;
    FairFlowToken internal t2;
    FairFlowHook internal hook;
    FairFlowLens internal lens;
    PoolKey internal key;
    PoolKey internal plainKey;

    address internal owner = makeAddr("owner");
    address internal treasury = makeAddr("treasury");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");
    address internal bot = makeAddr("bot");

    struct MevLog {
        Currency currency;
        uint256 guard;
        uint256 dynamicFee;
        uint256 lpShare;
        uint256 treasuryShare;
    }

    function setUp() public virtual {
        if (vm.envOr("FORK_ROBINHOOD", false)) {
            vm.createSelectFork(
                vm.envOr("ROBINHOOD_RPC_URL", string("https://rpc.robinhoodchain.com"))
            );
            manager = IPoolManager(ROBINHOOD_MANAGER);
        } else {
            vm.createSelectFork(
                vm.envOr("ETH_RPC_URL", string("https://ethereum-rpc.publicnode.com"))
            );
            manager = IPoolManager(MAINNET_MANAGER);
        }
        assertGt(address(manager).code.length, 0, "no PoolManager");

        arbSys = new MockArbSys();
        _setBlock(START_BLOCK);

        FairFlowToken a = new FairFlowToken("A", 18);
        FairFlowToken b = new FairFlowToken("B", 18);
        FairFlowToken c = new FairFlowToken("C", 18);
        // Sort a, b, c so t0 < t1 < t2
        if (address(a) > address(b)) (a, b) = (b, a);
        if (address(b) > address(c)) (b, c) = (c, b);
        if (address(a) > address(b)) (a, b) = (b, a);
        (t0, t1, t2) = (a, b, c);

        router = new PoolSwapTest(manager);
        lpRouter = new PoolModifyLiquidityTest(manager);
        batchRouter = new BatchRouter(manager);
        prepayRouter = new PrepayRouter(manager);
        lens = new FairFlowLens();

        hook = _deployHook(address(arbSys), JIT_WINDOW, GUARD_BLOCKS, 0x1111);

        key = _key(hook, 500, 10);
        plainKey = _key(FairFlowHook(address(0)), 500, 10);
        _initAndFill(key);
        _initAndFill(plainKey);

        address[4] memory actors = [alice, bob, carol, bot];
        for (uint256 i; i < actors.length; i++) {
            _fund(actors[i]);
        }
        vm.etch(treasury, "");

        // Mature `key` (and mirror on `plainKey` for bit-identical sqrtPriceX96) past the 10-min
        // post-first-swap launch window with a 10-wei probe (gross > 0 stamps launchAt, fee == 0)
        _setBlock(START_BLOCK - 1);
        _swapKey(key, alice, true, -int256(10));
        _swapKey(plainKey, alice, true, -int256(10));
        vm.warp(vm.getBlockTimestamp() + hook.LAUNCH_WINDOW());
        _setBlock(START_BLOCK);
        vm.recordLogs();
    }

    receive() external payable {}

    // ---------------------------------------------------------------- helpers

    function _deployHook(address sys, uint256 jitWin, uint256 guardBlks, uint160 salt)
        internal
        returns (FairFlowHook h)
    {
        address addr = address(FLAGS | (salt << 144));
        deployCodeTo(
            "FairFlowHook.sol:FairFlowHook",
            abi.encode(manager, owner, treasury, sys, jitWin, guardBlks),
            addr
        );
        h = FairFlowHook(addr);
    }

    function _fund(address who) internal {
        vm.etch(who, "");
        t0.mint(who, 1e24);
        t1.mint(who, 1e24);
        t2.mint(who, 1e24);
        vm.startPrank(who);
        t0.approve(address(router), type(uint256).max);
        t1.approve(address(router), type(uint256).max);
        t2.approve(address(router), type(uint256).max);
        t0.approve(address(lpRouter), type(uint256).max);
        t1.approve(address(lpRouter), type(uint256).max);
        t2.approve(address(lpRouter), type(uint256).max);
        t0.approve(address(batchRouter), type(uint256).max);
        t1.approve(address(batchRouter), type(uint256).max);
        t2.approve(address(batchRouter), type(uint256).max);
        t0.approve(address(prepayRouter), type(uint256).max);
        t1.approve(address(prepayRouter), type(uint256).max);
        vm.stopPrank();
    }

    function _key(FairFlowHook h, uint24 fee, int24 spacing)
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
        if (!k.currency0.isAddressZero()) {
            FairFlowToken(Currency.unwrap(k.currency0)).mint(address(this), 1e24);
            IERC20(Currency.unwrap(k.currency0)).approve(address(lpRouter), type(uint256).max);
        } else {
            vm.deal(address(this), 1e24);
        }
        FairFlowToken(Currency.unwrap(k.currency1)).mint(address(this), 1e24);
        IERC20(Currency.unwrap(k.currency1)).approve(address(lpRouter), type(uint256).max);
        lpRouter.modifyLiquidity{value: k.currency0.isAddressZero() ? 1e22 : 0}(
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

    function _setBlock(uint256 n) internal {
        arbSys.set(n);
    }

    function _swap(address who, bool zeroForOne, uint256 amountIn) internal returns (BalanceDelta) {
        return _swapKey(key, who, zeroForOne, -int256(amountIn));
    }

    function _swapKey(PoolKey memory k, address who, bool zeroForOne, int256 amountSpecified)
        internal
        returns (BalanceDelta)
    {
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
            ""
        );
    }

    function _c(bool is1) internal view returns (Currency) {
        return is1 ? key.currency1 : key.currency0;
    }

    function _mevLog(address h) internal view returns (MevLog memory m) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == h && logs[i].topics[0] == FairFlowHook.MevCaptured.selector) {
                (m.currency, m.guard, m.dynamicFee, m.lpShare, m.treasuryShare) =
                    abi.decode(logs[i].data, (Currency, uint256, uint256, uint256, uint256));
            }
        }
    }

    function _rewardPaidLast(address h) internal view returns (uint256 total0, uint256 total1) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == h && logs[i].topics[0] == FairFlowHook.LpRewardPaid.selector) {
                (, uint256 a0, uint256 a1) = abi.decode(logs[i].data, (bytes32, uint256, uint256));
                total0 += a0;
                total1 += a1;
            }
        }
    }
}

/// @notice Core tests for FairFlow-LF against the live PoolManager on a fork
///         (Ethereum mainnet by default; Robinhood Chain if FORK_ROBINHOOD=true).
contract FairFlowTest is FairFlowBaseTest {
    // ================================================================ base fee & admin

    function test_ordinarySwap_paysExactBaseFeeToTreasury() public {
        uint256 amt = 2e18; // ~0.4% price move (< 50-tick surge deadband)
        uint256 tBefore = hook.treasuryOwed(_c(true));
        vm.getRecordedLogs();
        BalanceDelta d = _swap(alice, true, amt);
        MevLog memory m = _mevLog(address(hook));
        assertEq(m.guard, 0, "no guard charge on ordinary swap");
        assertEq(m.dynamicFee, 0, "no dynamic charge on calm ordinary swap");

        uint256 fee = hook.treasuryOwed(_c(true)) - tBefore;
        uint256 out = uint256(uint128(d.amount1()));
        uint256 gross = out + fee;
        assertEq(fee, gross * BASE / 1_000_000, "exact 0.2% base fee");
    }

    function test_exactOut_baseFeeOnInput() public {
        uint256 want = 1e18;
        uint256 tBefore = hook.treasuryOwed(_c(false));
        BalanceDelta d = _swapKey(key, alice, false, int256(want));
        // zeroForOne=false, exactOut => unspecified is currency1 (input)
        assertEq(uint256(uint128(d.amount0())), want, "exact output received");
        uint256 paidIn = uint256(uint128(-d.amount1()));
        uint256 fee1 = hook.treasuryOwed(_c(true));
        assertEq(hook.treasuryOwed(_c(false)), tBefore, "fee not in output currency");
        uint256 grossIn = paidIn - fee1;
        assertEq(fee1, grossIn * BASE / 1_000_000, "exact 0.2% base fee on input");
    }

    function test_poolBaseFee_onlyDownOnceTraded() public {
        PoolKey memory fresh = _key(hook, 3000, 60);
        _initAndFill(fresh);
        PoolId pid = fresh.toId();
        assertEq(hook.baseFeePips(pid), BASE);

        // Before first executed swap: owner can lower and raise up to 0.2%
        vm.startPrank(owner);
        hook.setPoolBaseFee(pid, 500);
        assertEq(hook.baseFeePips(pid), 500);
        hook.setPoolBaseFee(pid, 1_500);
        assertEq(hook.baseFeePips(pid), 1_500);
        vm.expectRevert(FairFlowHook.MaxBaseFeeExceeded.selector);
        hook.setPoolBaseFee(pid, 2_001);
        vm.stopPrank();

        // First executed swap locks upper bound to 1_500
        _swapKey(fresh, alice, true, -int256(1e18));

        vm.startPrank(owner);
        vm.expectRevert(FairFlowHook.BaseFeeOnlyDown.selector);
        hook.setPoolBaseFee(pid, 1_501);
        hook.setPoolBaseFee(pid, 0);
        assertEq(hook.baseFeePips(pid), 0);
        vm.expectRevert(FairFlowHook.BaseFeeOnlyDown.selector);
        hook.setPoolBaseFee(pid, 1);
        vm.stopPrank();

        // Non-owner rejected
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        hook.setPoolBaseFee(pid, 0);
    }

    function test_withdrawTreasury_permissionlessToFixedTreasury() public {
        _swap(alice, true, 1e19);
        uint256 owed = hook.treasuryOwed(_c(true));
        assertGt(owed, 0);
        uint256 balBefore = t1.balanceOf(treasury);
        vm.prank(bob);
        uint256 sent = hook.withdrawTreasury(_c(true));
        assertEq(sent, owed);
        assertEq(hook.treasuryOwed(_c(true)), 0);
        assertEq(t1.balanceOf(treasury) - balBefore, owed);
    }

    function test_nativeEthPool_worksAndTreasuryWithdrawsEth() public {
        PoolKey memory ethKey = PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(t1)),
            fee: 500,
            tickSpacing: 10,
            hooks: IHooks(address(hook))
        });
        _initAndFill(ethKey);

        // Swap token1 -> ETH
        vm.prank(alice, alice);
        router.swap(
            ethKey,
            SwapParams(false, -int256(1e19), TickMath.MAX_SQRT_PRICE - 1),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
        uint256 ethOwed = hook.treasuryOwed(Currency.wrap(address(0)));
        assertGt(ethOwed, 0, "ETH base fee accrued");
        uint256 before = treasury.balance;
        hook.withdrawTreasury(Currency.wrap(address(0)));
        assertEq(treasury.balance - before, ethOwed, "treasury received native ETH");
    }

    function test_permissionlessAnyPair_noBeforeInitializeRestriction() public {
        PoolKey memory customKey = PoolKey({
            currency0: Currency.wrap(address(t1)),
            currency1: Currency.wrap(address(t2)),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        _initAndFill(customKey);
        _swapKey(customKey, alice, true, -int256(1e18));
        assertGt(hook.treasuryOwed(Currency.wrap(address(t2))), 0);
    }

    // ================================================================ single-block FairFlowGuard

    function test_guard_sameDirectionNotCharged() public {
        _swap(alice, true, 1e19);
        vm.getRecordedLogs();
        _swap(bob, true, 1e19);
        MevLog memory m = _mevLog(address(hook));
        assertEq(m.guard, 0, "same-direction swap pays zero guard");
    }

    function test_guard_sameBlockReversalCapturedBackToBlockOpen() public {
        _swap(alice, true, 3e19);
        uint256 sell = 1e19;
        vm.getRecordedLogs();
        BalanceDelta d = _swap(bob, false, sell);
        MevLog memory m = _mevLog(address(hook));
        assertGt(m.guard, 0, "same-block reversal windfall captured");
        assertEq(m.dynamicFee, 0, "no extra surge on same-block reversal");
        // At block-open price 1:1, target == sell; net output is exactly target - base(target)
        uint256 out = uint256(uint128(d.amount0()));
        assertEq(out, sell - sell * BASE / 1_000_000, "capped at block-open price minus base fee");
        assertEq(m.lpShare, m.guard * 6_500 / 10_000, "65% to LP stream");
        assertEq(m.treasuryShare, m.guard - m.lpShare, "35% to treasury");
    }

    function test_guard_exactOutReversalHeldToBlockOpen() public {
        _swap(alice, true, 3e19);
        uint256 want = 1e18;
        vm.getRecordedLogs();
        BalanceDelta d = _swapKey(key, bob, false, int256(want));
        MevLog memory m = _mevLog(address(hook));
        assertEq(uint256(uint128(d.amount0())), want, "got exact output");
        assertGt(m.guard, 0, "guard charged on exact-out reversal");
        assertGe(uint256(uint128(-d.amount1())), want, "paid at least block-open price");
    }

    function test_guard_nextBlockReversalHasZeroFalsePositives() public {
        _swap(alice, true, 3e19);
        _setBlock(START_BLOCK + 1);
        vm.getRecordedLogs();
        _swap(bob, false, 2e18);
        MevLog memory m = _mevLog(address(hook));
        assertEq(m.guard, 0, "next block: zero guard charge, zero false positives");
        assertEq(m.dynamicFee, 0, "next block calm swap: zero dynamic fee");
    }

    function test_guardBlocks_l2WindowWorks() public {
        FairFlowHook rh = _deployHook(address(arbSys), 500, 8, 0x2222);
        PoolKey memory k = _key(rh, 500, 10);
        _initAndFill(k);
        _setBlock(7_990);
        _swapKey(k, alice, true, -int256(10));
        vm.warp(vm.getBlockTimestamp() + rh.LAUNCH_WINDOW());

        _setBlock(8_000); // guard block 1000 (blocks 8000..8007)
        _swapKey(k, alice, true, -int256(3e19));

        _setBlock(8_007); // still inside guard block 1000
        vm.getRecordedLogs();
        _swapKey(k, bob, false, -int256(1e19));
        assertGt(_mevLog(address(rh)).guard, 0, "captured inside 8-block L2 guard window");

        _setBlock(8_008); // new guard block 1001
        vm.getRecordedLogs();
        _swapKey(k, carol, false, -int256(1e19));
        assertEq(_mevLog(address(rh)).guard, 0, "clean in next L2 guard block");
    }

    // ================================================================ anti-sniper launch decay & anti-LVR surge

    function test_launchFee_startsOnFirstSwapPerPoolAndDecaysOver10Min() public {
        // 1. A zero-liquidity swap on an empty pool cannot prematurely burn `launchAt`
        PoolKey memory emptyPool = _key(hook, 100, 200);
        manager.initialize(emptyPool, TickMath.getSqrtPriceAtTick(0));
        vm.prank(bot, bot);
        router.swap(
            emptyPool,
            SwapParams(true, -int256(1e18), TickMath.getSqrtPriceAtTick(-200)),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
        (,,, uint32 launchBeforeLiq) = hook.blockOpen(emptyPool.toId());
        assertEq(launchBeforeLiq, 0, "empty pool swap does not start launch timer");

        // 2. Add liquidity to `fresh1`, wait 1 full day before trading -> timer still waiting
        PoolKey memory fresh1 = _key(hook, 3000, 60);
        _initAndFill(fresh1);
        PoolId pid1 = fresh1.toId();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        (,,, uint32 launchBeforeTrade) = hook.blockOpen(pid1);
        assertEq(launchBeforeTrade, 0, "liquidity add alone does not start launch timer");
        assertEq(hook.currentLaunchFeePips(pid1), 50_000, "untraded pool opens at 5%");

        // First executed swap starts the 10-minute countdown for `fresh1` and pays 5%
        uint256 tStart = vm.getBlockTimestamp();
        vm.getRecordedLogs();
        _swapKey(fresh1, bot, true, -int256(1e18));
        MevLog memory m0 = _mevLog(address(hook));
        assertEq(m0.guard, 0);
        assertApproxEqRel(m0.dynamicFee, 5e16, 0.02e18, "5% launch fee on first swap");
        assertEq(m0.lpShare, m0.dynamicFee * 6_500 / 10_000, "65% LP");
        assertEq(m0.treasuryShare, m0.dynamicFee - m0.lpShare, "35% treasury");

        // t + 5 min: 2.5% launch fee
        vm.warp(tStart + 5 minutes);
        _setBlock(START_BLOCK + 1);
        assertEq(hook.currentLaunchFeePips(pid1), 25_000);
        vm.getRecordedLogs();
        _swapKey(fresh1, alice, true, -int256(1e18));
        MevLog memory m5 = _mevLog(address(hook));
        assertApproxEqRel(m5.dynamicFee, 2.5e16, 0.03e18, "2.5% launch fee at t+5m");

        // t + 10 min: permanently 0% for `fresh1`
        vm.warp(tStart + 10 minutes);
        _setBlock(START_BLOCK + 2);
        assertEq(hook.currentLaunchFeePips(pid1), 0);
        vm.getRecordedLogs();
        _swapKey(fresh1, carol, true, -int256(1e18));
        assertEq(_mevLog(address(hook)).dynamicFee, 0, "0% launch fee after 10 minutes");

        // A second independent pool using the exact same hook gets its own fresh 5% -> 0% window
        PoolKey memory fresh2 = _key(hook, 10000, 200);
        _initAndFill(fresh2);
        PoolId pid2 = fresh2.toId();
        assertEq(hook.currentLaunchFeePips(pid2), 50_000, "second pool independently opens at 5%");
        vm.getRecordedLogs();
        _swapKey(fresh2, bot, true, -int256(1e18));
        assertApproxEqRel(
            _mevLog(address(hook)).dynamicFee, 5e16, 0.03e18, "second pool charges 5% on first swap"
        );
    }

    function test_surgeFee_zeroUnderDeadband_rampsLinearlyToOnePercent() public {
        // Small swap (~0.4% move <= 50 ticks): 0% surge
        vm.getRecordedLogs();
        _swap(alice, true, 2e18);
        assertEq(_mevLog(address(hook)).dynamicFee, 0, "zero surge inside 50-tick deadband");

        // Large LVR arbitrage move (~6% move > 450 ticks): hits 1% max surge
        _setBlock(START_BLOCK + 1);
        vm.getRecordedLogs();
        BalanceDelta d = _swap(bot, true, 3e19);
        MevLog memory m = _mevLog(address(hook));
        assertEq(m.guard, 0);
        uint256 out = uint256(uint128(d.amount1()));
        assertApproxEqRel(m.dynamicFee, out / 100, 0.03e18, "1% max surge fee on large momentum move");
        assertEq(m.lpShare, m.dynamicFee * 6_500 / 10_000, "65% LP");

        // Next block resets openTick cleanly -> calm swap pays 0% surge
        _setBlock(START_BLOCK + 2);
        vm.getRecordedLogs();
        _swap(carol, false, 2e18);
        assertEq(_mevLog(address(hook)).dynamicFee, 0, "surge resets cleanly on next block");
    }

    function test_surgeFee_cannotBeBypassedBySplittingInSameBlock() public {
        // 6 sequential 0.35%-of-pool swaps in the same block accumulate > 400 ticks from openTick
        uint256 totalDynamic;
        for (uint256 i; i < 6; i++) {
            vm.getRecordedLogs();
            _swap(bot, true, 3.5e18);
            totalDynamic += _mevLog(address(hook)).dynamicFee;
        }
        assertGt(totalDynamic, 0, "splitting within one block still pays cumulative surge fee");
    }

    function test_batchSolver_oppositeSwapsInSameUnlock_zeroFalsePositive() public {
        // Batch solver netting two calm opposite swaps across pools in one unlock pays 0 dynamicFee
        vm.getRecordedLogs();
        vm.prank(alice, alice);
        batchRouter.runTwo(plainKey, true, key, false, 2e18, true);
        MevLog memory m = _mevLog(address(hook));
        assertEq(m.guard, 0);
        assertEq(m.dynamicFee, 0, "no false positive on batch solvers");
    }

    function test_prepayRouter_zeroFalsePositive() public {
        vm.getRecordedLogs();
        vm.prank(alice, alice);
        prepayRouter.prepaySwap(key, true, 2e18);
        MevLog memory m = _mevLog(address(hook));
        assertEq(m.dynamicFee, 0, "prepay router pays zero dynamic fee");
    }

    // ================================================================ LP stream & anti-JIT

    function test_lpStream_24hVestingPaidAutomaticallyOnCollect() public {
        vm.getRecordedLogs();
        _swap(alice, true, 5e19); // large momentum move -> surgeFee LP share in currency1
        MevLog memory m1 = _mevLog(address(hook));
        assertGt(m1.lpShare, 0, "surge fee generated LP reward in currency1");

        vm.getRecordedLogs();
        _swap(bob, false, 2e19); // same-block reversal -> guard LP share in currency0
        MevLog memory m0 = _mevLog(address(hook));
        assertGt(m0.lpShare, 0, "guard generated LP reward in currency0");

        // Advance past jitWindow and 24 hours
        _setBlock(START_BLOCK + JIT_WINDOW + 1);
        vm.warp(vm.getBlockTimestamp() + 1 days);

        (uint256 est0, uint256 est1) = lens.lpRewardOf(
            hook, key, address(lpRouter), TickMath.minUsableTick(10), TickMath.maxUsableTick(10), 0
        );
        assertApproxEqAbs(est0, m0.lpShare, 2, "lens predicts exact vested currency0 reward");
        assertApproxEqAbs(est1, m1.lpShare, 2, "lens predicts exact vested currency1 reward");

        uint256 balBefore0 = t0.balanceOf(address(this));
        uint256 balBefore1 = t1.balanceOf(address(this));
        vm.getRecordedLogs();
        lpRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams(TickMath.minUsableTick(10), TickMath.maxUsableTick(10), 0, 0),
            ""
        );
        (uint256 paid0, uint256 paid1) = _rewardPaidLast(address(hook));
        assertEq(paid0, est0, "exact currency0 reward paid automatically on collect");
        assertEq(paid1, est1, "exact currency1 reward paid automatically on collect");
        assertGt(t0.balanceOf(address(this)) - balBefore0, paid0, "LP got pool fees + MEV0");
        assertGt(t1.balanceOf(address(this)) - balBefore1, paid1, "LP got pool fees + MEV1");
    }

    function test_jitExit_forfeitsOnlyNewMevRewards_neverBlocksPrincipalOrFees() public {
        int24 lo = TickMath.minUsableTick(10);
        int24 hi = TickMath.maxUsableTick(10);

        // Bot adds liquidity, MEV happens, 12h passes (still inside JIT block window)
        vm.prank(bot, bot);
        lpRouter.modifyLiquidity(key, ModifyLiquidityParams(lo, hi, int256(LIQ), bytes32(uint256(9))), "");
        _swap(alice, true, 5e19);
        _swap(carol, false, 2e19);
        vm.warp(vm.getBlockTimestamp() + 12 hours);

        // Bot exits inside jitWindow: succeeds with no revert, gets principal + LP fees, 0 MEV reward
        uint256 b0 = t0.balanceOf(bot);
        uint256 b1 = t1.balanceOf(bot);
        vm.getRecordedLogs();
        vm.prank(bot, bot);
        lpRouter.modifyLiquidity(
            key, ModifyLiquidityParams(lo, hi, -int256(LIQ), bytes32(uint256(9))), ""
        );
        (uint256 paid0, uint256 paid1) = _rewardPaidLast(address(hook));
        assertEq(paid0 + paid1, 0, "JIT exit gets zero MEV reward");
        assertGt(t0.balanceOf(bot) - b0 + t1.balanceOf(bot) - b1, 1e21, "principal + fees returned");
    }

    function test_extremeTickPreInit_cannotInflateWeight() public {
        PoolKey memory k = _key(hook, 100, 200);
        manager.initialize(k, TickMath.getSqrtPriceAtTick(800_000));

        // 1a. One-sided boundary add at tick == tickLower => zero weight
        vm.prank(bot, bot);
        lpRouter.modifyLiquidity(
            k, ModifyLiquidityParams(800_000, 887_200, 1e27, bytes32(uint256(1))), ""
        );
        assertEq(hook.totalWeight(k.toId()), 0, "one-sided boundary add gets zero weight");

        // 1b. Two-sided extreme-tick add bounded by AM-GM + L cap
        vm.prank(bot, bot);
        lpRouter.modifyLiquidity(
            k, ModifyLiquidityParams(799_800, 887_200, 1e8, bytes32(uint256(2))), ""
        );
        uint256 attW = hook.totalWeight(k.toId());
        assertLe(attW, 1e8);

        // Move price to tick 0 and add honest full-range liquidity
        vm.prank(bot, bot);
        router.swap(
            k,
            SwapParams(true, -1e18, TickMath.getSqrtPriceAtTick(0)),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
        lpRouter.modifyLiquidity(
            k,
            ModifyLiquidityParams(
                TickMath.minUsableTick(200), TickMath.maxUsableTick(200), int256(LIQ), 0
            ),
            ""
        );
        uint256 tw = hook.totalWeight(k.toId());
        assertLt(attW * 1_000_000, tw, "attacker weight < 1 ppm");
    }

    function test_weightlessPool_dustBotCannotCaptureUnweightedLpShare() public {
        PoolKey memory k = _key(hook, 3000, 60);
        manager.initialize(k, TickMath.getSqrtPriceAtTick(0));

        // Honest LP deposits one-sided above current tick (no weight, only capital)
        lpRouter.modifyLiquidity(k, ModifyLiquidityParams(60, 600, int256(LIQ), 0), "");
        assertEq(hook.totalWeight(k.toId()), 0);
        assertGt(hook.totalCapital(k.toId()), 0);

        // Push price up into range, then reverse inside same block
        _swapKey(k, alice, false, -int256(1e19));
        vm.getRecordedLogs();
        _swapKey(k, bob, true, -int256(5e18));
        MevLog memory m = _mevLog(address(hook));
        assertGt(m.guard, 0);
        assertEq(m.lpShare, 0, "no weighted LP => 0 to stream");
        assertEq(m.treasuryShare, m.guard + m.dynamicFee, "unweighted pool MEV goes to treasury");
    }

    function test_lastWeightedLpExits_flushesUnvestedStreamToTreasury() public {
        _swap(alice, true, 5e19);
        _swap(bob, false, 2e19);
        _setBlock(START_BLOCK + JIT_WINDOW + 1);
        vm.warp(vm.getBlockTimestamp() + 6 hours); // 1/4 vested, 3/4 still unvested

        uint256 tresBefore = hook.treasuryOwed(_c(false));
        lpRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams(
                TickMath.minUsableTick(10), TickMath.maxUsableTick(10), -int256(LIQ), 0
            ),
            ""
        );
        assertEq(hook.totalWeight(key.toId()), 0);
        (uint128 p0, uint128 p1,,,) = hook.lpStream(key.toId());
        assertEq(p0, 0, "unvested stream0 flushed");
        assertEq(p1, 0, "unvested stream1 flushed");
        assertGt(hook.treasuryOwed(_c(false)), tresBefore, "flushed remainder credited to treasury");

        // Accounting invariant: toLps + toTreasury == guard + dynamicFees
        (uint256 g, uint256 dyn, uint256 toLps,, uint256 toTres) = hook.totals(key.toId(), _c(false));
        assertEq(toLps + toTres, g + dyn, "totals balanced");
    }

    function test_streamMinFloor_newMevVestsAtLeast12Hours() public {
        _swap(alice, true, 5e19);
        _swap(bob, false, 2e19);
        (,,, uint64 end0Initial,) = hook.lpStream(key.toId());
        assertEq(end0Initial, vm.getBlockTimestamp() + 1 days);

        // Warp to hour 23 (1h remaining) and trigger a material new MEV capture (>= 10% of rem)
        vm.warp(vm.getBlockTimestamp() + 23 hours);
        _setBlock(START_BLOCK + 10);
        _swap(alice, true, 5e19);
        _swap(bob, false, 2e19);
        (,,, uint64 end0After,) = hook.lpStream(key.toId());
        assertGe(end0After, vm.getBlockTimestamp() + 12 hours, "LP_STREAM_MIN >= 12h enforced");
    }

    function test_streamMinFloor_dustCannotStretchExpiringStream() public {
        _swap(alice, true, 1e20);
        _swap(bob, false, 5e19); // large MEV stream in currency0
        uint256 t0Start = vm.getBlockTimestamp();

        // Warp to hour 23 (1h remaining) and trigger a tiny dust guard capture (< 10% of rem)
        vm.warp(t0Start + 23 hours);
        _setBlock(START_BLOCK + 10);
        _swap(alice, true, 1e19);
        _swap(bob, false, 1e17); // tiny dust reversal
        (,,, uint64 end0After,) = hook.lpStream(key.toId());
        assertLt(
            end0After,
            vm.getBlockTimestamp() + 2 hours,
            "dust capture cannot stretch expiring stream to 12h"
        );
    }

    function test_lens_poolSummaryMatchesHookState() public {
        _swap(alice, true, 5e19);
        _swap(bob, false, 2e19);
        FairFlowLens.PoolSummary memory s = lens.poolSummary(hook, key);
        assertEq(s.guardHits, 1);
        assertEq(s.dynamicHits, 1);
        assertEq(s.baseFeePips, BASE);
        assertEq(s.launchFeePips, 0);
        assertGt(s.totals0.guard, 0);
        assertGt(s.totals1.dynamicFees, 0);
        assertGt(s.lpVesting0, 0);
        assertEq(s.totalWeight, hook.totalWeight(key.toId()));
        assertEq(s.totalCapital, hook.totalCapital(key.toId()));
    }

    function test_hookBytecodeFarUnderEip170Limit() public view {
        assertLt(address(hook).code.length, 18_000, "hook bytecode compact and far under 24 KB");
    }
}
