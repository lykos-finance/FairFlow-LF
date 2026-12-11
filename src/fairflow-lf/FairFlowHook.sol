// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

// =============================================================================
// FairFlow-LF — Uniswap v4 MEV Mitigation & Launch-Protection Hook
// Built by lykos.finance — Licensed under Business Source License 1.1 (BUSL-1.1)
//   Website  : https://lykos.finance/
//   Telegram : https://t.me/LykosFinance
//   X        : https://x.com/LykosFinance
// =============================================================================

import {BaseHook} from "@openzeppelin/uniswap-hooks/base/BaseHook.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {Hooks} from "v4-core/libraries/Hooks.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {FullMath} from "v4-core/libraries/FullMath.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {BalanceDelta, BalanceDeltaLibrary, toBalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "v4-core/types/BeforeSwapDelta.sol";
import {SwapParams, ModifyLiquidityParams} from "v4-core/types/PoolOperation.sol";

import {FairFlowBlock} from "./libraries/FairFlowBlock.sol";
import {FairFlowGuard} from "./libraries/FairFlowGuard.sol";

uint160 constant FAIRFLOW_HOOK_FLAGS = Hooks.AFTER_ADD_LIQUIDITY_FLAG
    | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
    | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG;

/// @title FairFlowHook (FairFlow-LF)
/// @author lykos.finance (https://lykos.finance/ | https://t.me/LykosFinance | https://x.com/LykosFinance)
/// @notice Self-contained, immutable MEV mitigation and launch-protection hook for Uniswap v4.
///         All execution logic resides in this single verified contract, with no external
///         detection modules, address blacklists, price oracles, `tx.origin` or `tx.gasprice`
///         dependencies, or liquidity withdrawal lockups.
///
/// Swap fee schedule (charged in the unspecified currency via `afterSwapReturnDelta`; fully
/// deterministic for `V4Quoter`):
///   1. Base fee: `baseFeePips(pool)` (`0..0.2%`; default and immutable cap `0.2%`). The owner
///      may configure the fee per pool prior to the first executed swap and may only reduce it
///      thereafter (`BaseFeeOnlyDown`). Directed 100% to the immutable `treasury`.
///   2. Same-block sandwich guard (`FairFlowGuard`, adapted from OpenZeppelin `AntiSandwichHook`):
///      within a guard block, no swap executes better than the pool's spot price prior to the
///      block's opening swap (`blockOpen`). Any execution surplus above `blockOpen` is captured
///      with no punitive surcharge below `blockOpen`.
///   3. Per-pool anti-sniper launch decay (`launchFee`): initiated independently for each pool
///      upon its first executed swap (`gross != 0`), decaying linearly from `LAUNCH_FEE_MAX` (5%)
///      to 0% over `LAUNCH_WINDOW` (10 minutes), and remaining permanently 0% thereafter.
///   4. Same-block anti-LVR volatility surge (`surgeFee`): when `guard == 0` and cumulative
///      same-block tick displacement exceeds `SURGE_THRESHOLD` (50 ticks, ~0.5%), a linear
///      surcharge scales from 0% up to `SURGE_FEE_MAX` (1% at 450 ticks, ~4.5%). Resets cleanly
///      on the subsequent block; incurs zero false positives on ordinary swaps and batch solvers.
///      When both launch decay and volatility surge apply, `max(launchFee, surgeFee)` is assessed.
///
/// Allocation of captured MEV (`guard + dynamicFee`):
///   65% (`LP_BPS`) is allocated to the pool's 24-hour LP reward stream, scaled by the share of
///   weighted LP capital (`totalWeight / totalCapital`); the remainder is credited to `treasury`.
///
/// Liquidity provider rewards and safety invariants:
///   - `afterAddLiquidityReturnDelta` is disabled; `afterRemoveLiquidityReturnDelta` returns
///     strictly non-positive deltas (payout-only), ensuring LP principal and Uniswap LP fees are
///     never reduced, delayed, or locked.
///   - Rewards vest linearly over 24 hours (`LP_STREAM`, with a 12-hour minimum floor
///     `LP_STREAM_MIN` applied only on material additions >= 10% of the remaining stream) in
///     proportion to balanced capital x duration.
///   - Exiting or collecting within `jitWindow` blocks of an add forfeits only MEV stream rewards
///     vested since that add back to the pool stream; LP principal and Uniswap LP fees always
///     settle immediately without reverts.
contract FairFlowHook is BaseHook, IUnlockCallback, Ownable2Step {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint256 public constant PIPS = 1_000_000;
    /// @notice Default and hard cap on the per-pool base fee (0.2%)
    uint256 public constant BASE_FEE_PIPS = 2_000;
    /// @notice Anti-sniper launch surcharge at t = 0 of a pool's first executed swap (5%)
    uint256 public constant LAUNCH_FEE_MAX = 50_000;
    /// @notice Duration of the linear anti-sniper launch decay (10 minutes)
    uint256 public constant LAUNCH_WINDOW = 10 minutes;
    /// @notice Same-block tick displacement deadband before anti-LVR surge fee activates (~0.5%)
    uint256 public constant SURGE_THRESHOLD = 50;
    /// @notice Tick span above `SURGE_THRESHOLD` over which surge fee ramps to max (~4.0% extra)
    uint256 public constant SURGE_SPAN = 400;
    /// @notice Maximum same-block anti-LVR surge fee (1%)
    uint256 public constant SURGE_FEE_MAX = 10_000;
    uint256 internal constant BPS = 10_000;
    /// @notice Share of captured MEV routed to the pool's LP reward stream (65%); 35% to treasury
    uint256 public constant LP_BPS = 6_500;
    /// @notice Linear vesting window for LP MEV rewards (24 hours)
    uint256 public constant LP_STREAM = 1 days;
    /// @notice Minimum remaining vesting duration after a material MEV capture arrives (12 hours)
    uint256 public constant LP_STREAM_MIN = LP_STREAM / 2;
    /// @notice Maximum anti-JIT reward-forfeit window, blocks
    uint256 public constant MAX_JIT_WINDOW = 7_200;
    /// @notice Maximum chain blocks per guard block
    uint256 public constant MAX_GUARD_BLOCKS = 1_000;

    uint256 internal constant Q96 = 1 << 96;
    uint256 internal constant Q128 = 1 << 128;
    uint256 internal constant MAX_INT128 = uint256(uint128(type(int128).max));
    uint24 internal constant ZERO_BASE_FEE_SENTINEL = type(uint24).max;

    /// @notice Packed single-slot pool checkpoint: block-open price/tick, guard block, launch time
    struct BlockOpen {
        uint160 sqrtPriceX96;
        int24 openTick;
        uint40 blockNumber;
        uint32 launchAt;
    }

    /// @notice Unvested LP rewards: each currency vests linearly from `last` to `end0`/`end1`
    struct LpStream {
        uint128 pending0;
        uint128 pending1;
        uint64 last;
        uint64 end0;
        uint64 end1;
    }

    /// @notice Per-position reward accounting (keyed by `keccak256(pool, owner, tl, tu, salt)`)
    struct LpPosition {
        uint128 weight;
        uint128 owed0;
        uint128 owed1;
        uint128 capital;
        uint256 snap0;
        uint256 snap1;
    }

    /// @notice Per-pool MEV capture counters
    struct PoolStats {
        uint64 guardHits;
        uint64 dynamicHits;
    }

    /// @notice Per-pool, per-currency captured MEV totals (raw token units; base fee excluded)
    struct Totals {
        uint256 guard;
        uint256 dynamicFees;
        uint256 toLps;
        uint256 lpPaid;
        uint256 toTreasury;
    }

    /// @notice Fixed destination for the base fee and the treasury share of captured MEV
    address public immutable treasury;
    /// @notice ArbSys precompile (`0x64`) on Arbitrum Orbit chains, `address(0)` on L1 Ethereum
    address public immutable arbSys;
    /// @notice Blocks after an add during which exiting forfeits only newly vested MEV rewards
    uint256 public immutable jitWindow;
    /// @notice Chain blocks per guard block (1 on Ethereum and Robinhood Chain)
    uint256 public immutable guardBlocks;

    /// @notice Pending treasury balances per currency across all pools
    mapping(Currency => uint256) public treasuryOwed;
    /// @notice Last block liquidity was added to a position key
    mapping(bytes32 => uint256) public lastLiquidityAddBlock;
    /// @notice Optional downward override of a pool's base fee (0 = default `BASE_FEE_PIPS`)
    mapping(PoolId => uint24) internal _poolBaseFee;

    mapping(PoolId => BlockOpen) public blockOpen;
    mapping(PoolId => LpStream) public lpStream;
    /// @notice Sum of balanced position weights in a pool
    mapping(PoolId => uint256) public totalWeight;
    /// @notice Sum of all position capitals in a pool (including one-sided positions)
    mapping(PoolId => uint256) public totalCapital;
    /// @notice Cumulative vested LP rewards per unit of weight, Q128 (wrapping)
    mapping(PoolId => uint256) public rewardPerWeight0;
    mapping(PoolId => uint256) public rewardPerWeight1;
    mapping(bytes32 => LpPosition) public lpPosition;
    mapping(PoolId => PoolStats) public poolStats;
    mapping(PoolId => mapping(Currency => Totals)) public totals;

    event MevCaptured(
        PoolId indexed pool,
        address indexed sender,
        Currency currency,
        uint256 guard,
        uint256 dynamicFee,
        uint256 lpShare,
        uint256 treasuryShare
    );
    event LpRewardPaid(
        PoolId indexed pool,
        bytes32 indexed position,
        address indexed owner,
        bytes32 salt,
        uint256 amount0,
        uint256 amount1
    );
    event LpRewardForfeited(
        PoolId indexed pool, bytes32 indexed position, uint256 amount0, uint256 amount1
    );
    event PoolBaseFeeSet(PoolId indexed pool, uint24 feePips);
    event TreasuryWithdrawn(Currency indexed currency, uint256 amount);

    error InvalidAddress();
    error InvalidJitWindow();
    error InvalidGuardBlocks();
    error MaxBaseFeeExceeded();
    error BaseFeeOnlyDown();

    constructor(
        IPoolManager _manager,
        address _owner,
        address _treasury,
        address _arbSys,
        uint256 _jitWindow,
        uint256 _guardBlocks
    ) BaseHook(_manager) Ownable(_owner) {
        if (_treasury == address(0)) revert InvalidAddress();
        if (_jitWindow == 0 || _jitWindow > MAX_JIT_WINDOW) revert InvalidJitWindow();
        if (_guardBlocks == 0 || _guardBlocks > MAX_GUARD_BLOCKS) revert InvalidGuardBlocks();
        treasury = _treasury;
        arbSys = _arbSys;
        jitWindow = _jitWindow;
        guardBlocks = _guardBlocks;
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: false,
            beforeAddLiquidity: false,
            afterAddLiquidity: true,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: true,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: true,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: true
        });
    }

    // ---------------------------------------------------------------- base fee & treasury

    /// @notice Effective base fee for swaps in `pool`, in pips (`0..BASE_FEE_PIPS`).
    function baseFeePips(PoolId pool) public view returns (uint256) {
        uint24 cfg = _poolBaseFee[pool];
        if (cfg == 0) return BASE_FEE_PIPS;
        if (cfg == ZERO_BASE_FEE_SENTINEL) return 0;
        return cfg;
    }

    /// @notice Current anti-sniper launch decay fee for `pool` in pips (`0..LAUNCH_FEE_MAX`).
    ///         Returns `LAUNCH_FEE_MAX` prior to the pool's first executed swap, decays linearly
    ///         over `LAUNCH_WINDOW` (10 min), and returns 0 permanently thereafter.
    function currentLaunchFeePips(PoolId pool) public view returns (uint256) {
        return _launchFeePips(blockOpen[pool].launchAt);
    }

    /// @notice Sets a pool's base fee in pips (`0..BASE_FEE_PIPS`, max 0.2%). Prior to the pool's
    ///         first executed swap any value up to the cap is allowed; thereafter it may only be
    ///         reduced.
    function setPoolBaseFee(PoolId pool, uint24 feePips) external onlyOwner {
        if (feePips > BASE_FEE_PIPS) revert MaxBaseFeeExceeded();
        if (blockOpen[pool].launchAt != 0 && feePips > baseFeePips(pool)) {
            revert BaseFeeOnlyDown();
        }
        if (feePips == BASE_FEE_PIPS) {
            delete _poolBaseFee[pool];
        } else if (feePips == 0) {
            _poolBaseFee[pool] = ZERO_BASE_FEE_SENTINEL;
        } else {
            _poolBaseFee[pool] = feePips;
        }
        emit PoolBaseFeeSet(pool, feePips);
    }

    /// @notice Transfers accumulated treasury balance in `currency` to the fixed `treasury`.
    ///         Callable by anyone.
    function withdrawTreasury(Currency currency) external returns (uint256 amount) {
        uint256 owed = treasuryOwed[currency];
        if (owed == 0) return 0;
        amount = _cap128(owed);
        treasuryOwed[currency] = owed - amount;
        poolManager.unlock(abi.encode(currency, amount));
        emit TreasuryWithdrawn(currency, amount);
    }

    /// @dev Reached only from `withdrawTreasury`: burns ERC-6909 claims and sends to `treasury`.
    function unlockCallback(bytes calldata data) external onlyPoolManager returns (bytes memory) {
        (Currency currency, uint256 amount) = abi.decode(data, (Currency, uint256));
        poolManager.burn(address(this), currency.toId(), amount);
        poolManager.take(currency, treasury, amount);
        return "";
    }

    // ---------------------------------------------------------------- swap callbacks

    /// @dev Records the spot price and tick before the opening swap of each guard block.
    function _beforeSwap(address, PoolKey calldata key, SwapParams calldata, bytes calldata)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId pool = key.toId();
        uint40 blk = uint40(FairFlowBlock.number(arbSys) / guardBlocks);
        BlockOpen storage bo = blockOpen[pool];
        if (bo.blockNumber != blk || bo.sqrtPriceX96 == 0) {
            (uint160 sqrtPrice, int24 tick,,) = poolManager.getSlot0(pool);
            bo.sqrtPriceX96 = sqrtPrice;
            bo.openTick = tick;
            bo.blockNumber = blk;
        }
        return (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
    }

    struct SwapCharge {
        bool feeIn1;
        uint256 base;
        uint256 guard;
        uint256 dynamicFee;
    }

    /// @dev Assesses the base fee plus any same-block sandwich capture (`FairFlowGuard`) and
    ///      deterministic anti-sniper / anti-LVR dynamic surcharge in the unspecified currency.
    ///      Stamps `launchAt` once per pool on its first executed swap (`gross != 0`).
    function _afterSwap(
        address sender,
        PoolKey calldata key,
        SwapParams calldata params,
        BalanceDelta delta,
        bytes calldata
    ) internal override returns (bytes4, int128) {
        PoolId pool = key.toId();
        (SwapCharge memory c, uint256 gross) =
            _priceSwap(pool, params.amountSpecified < 0, params.zeroForOne, delta);
        if (gross != 0 && blockOpen[pool].launchAt == 0) {
            blockOpen[pool].launchAt = uint32(block.timestamp);
        }
        uint256 fee = c.base + c.guard + c.dynamicFee;
        if (fee != 0) _collect(key, pool, sender, c);
        return (this.afterSwap.selector, int128(int256(fee)));
    }

    function _priceSwap(PoolId pool, bool exactIn, bool zeroForOne, BalanceDelta delta)
        internal
        view
        returns (SwapCharge memory c, uint256 gross)
    {
        c.feeIn1 = exactIn == zeroForOne;
        (int128 specified, int128 unspecified) =
            c.feeIn1 ? (delta.amount0(), delta.amount1()) : (delta.amount1(), delta.amount0());
        gross = SignedMath.abs(int256(unspecified));
        if (gross == 0) return (c, 0);
        BlockOpen memory bo = blockOpen[pool];
        uint256 target = FairFlowGuard.target(
            SignedMath.abs(int256(specified)), bo.sqrtPriceX96, c.feeIn1, exactIn
        );
        c.guard = FairFlowGuard.excess(gross, target, exactIn);
        uint256 value = gross < target ? gross : target;

        uint256 dynPips = _launchFeePips(bo.launchAt);
        if (c.guard == 0) {
            (, int24 tickAfter,,) = poolManager.getSlot0(pool);
            uint256 surgePips = _surgeFeePips(bo.openTick, tickAfter);
            if (surgePips > dynPips) dynPips = surgePips;
        }
        if (dynPips != 0) c.dynamicFee = value * dynPips / PIPS;
        c.base = (exactIn ? value : gross) * baseFeePips(pool) / PIPS;

        uint256 room = exactIn ? gross : (gross < MAX_INT128 ? MAX_INT128 - gross : 0);
        if (c.base > room) c.base = room;
        room -= c.base;
        if (c.guard >= room) {
            c.guard = room;
            c.dynamicFee = 0;
        } else if (c.dynamicFee > room - c.guard) {
            c.dynamicFee = room - c.guard;
        }
    }

    function _launchFeePips(uint32 launchAt) internal view returns (uint256) {
        if (launchAt == 0) return LAUNCH_FEE_MAX;
        uint256 end = uint256(launchAt) + LAUNCH_WINDOW;
        if (block.timestamp >= end) return 0;
        return LAUNCH_FEE_MAX * (end - block.timestamp) / LAUNCH_WINDOW;
    }

    function _surgeFeePips(int24 openTick, int24 tickAfter) internal pure returns (uint256) {
        uint256 move = SignedMath.abs(int256(tickAfter) - int256(openTick));
        if (move <= SURGE_THRESHOLD) return 0;
        uint256 over = move - SURGE_THRESHOLD;
        return over >= SURGE_SPAN ? SURGE_FEE_MAX : SURGE_FEE_MAX * over / SURGE_SPAN;
    }

    function _collect(PoolKey calldata key, PoolId pool, address sender, SwapCharge memory c)
        internal
    {
        Currency cur = c.feeIn1 ? key.currency1 : key.currency0;
        uint256 mev = c.guard + c.dynamicFee;
        poolManager.mint(address(this), cur.toId(), c.base + mev);

        uint256 lpShare;
        uint256 treasuryShare;
        if (mev != 0) {
            lpShare = _lpPart(pool, mev * LP_BPS / BPS);
            treasuryShare = mev - lpShare;
            if (lpShare != 0) {
                if (c.feeIn1) _addLpReward(pool, 0, lpShare);
                else _addLpReward(pool, lpShare, 0);
            }
            _recordMev(pool, sender, cur, c.guard, c.dynamicFee, lpShare, treasuryShare);
        }
        treasuryOwed[cur] += c.base + treasuryShare;
    }

    function _recordMev(
        PoolId pool,
        address sender,
        Currency cur,
        uint256 guard,
        uint256 dynamicFee,
        uint256 lpShare,
        uint256 treasuryShare
    ) internal {
        PoolStats storage ps = poolStats[pool];
        unchecked {
            if (guard != 0) ps.guardHits++;
            if (dynamicFee != 0) ps.dynamicHits++;
        }
        Totals storage t = totals[pool][cur];
        t.guard += guard;
        t.dynamicFees += dynamicFee;
        t.toLps += lpShare;
        t.toTreasury += treasuryShare;
        emit MevCaptured(pool, sender, cur, guard, dynamicFee, lpShare, treasuryShare);
    }

    // ---------------------------------------------------------------- liquidity callbacks

    /// @dev Records position reward weight and capital from deposited principal.
    ///      Cannot take tokens (`afterAddLiquidityReturnDelta` is disabled).
    function _afterAddLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        BalanceDelta delta,
        BalanceDelta feesAccrued,
        bytes calldata
    ) internal override returns (bytes4, BalanceDelta) {
        _addPositionWeight(key.toId(), sender, params, delta - feesAccrued);
        return (this.afterAddLiquidity.selector, BalanceDeltaLibrary.ZERO_DELTA);
    }

    function _addPositionWeight(
        PoolId pool,
        address sender,
        ModifyLiquidityParams calldata params,
        BalanceDelta principal
    ) internal {
        bytes32 pk = _posKey(pool, sender, params.tickLower, params.tickUpper, params.salt);
        lastLiquidityAddBlock[pk] = FairFlowBlock.number(arbSys);

        _updateStream(pool);
        LpPosition storage p = lpPosition[pk];
        _settle(pool, p);

        uint256 a0 = principal.amount0() < 0 ? uint256(-int256(principal.amount0())) : 0;
        uint256 a1 = principal.amount1() < 0 ? uint256(-int256(principal.amount1())) : 0;
        {
            (uint160 sp,,,) = poolManager.getSlot0(pool);
            uint256 cap = (FullMath.mulDiv(a0, sp, Q96) + FullMath.mulDiv(a1, Q96, sp)) / 2;
            uint256 roomCap = type(uint128).max - p.capital;
            if (cap > roomCap) cap = roomCap;
            if (cap != 0) {
                p.capital += uint128(cap);
                totalCapital[pool] += cap;
            }
        }
        // Geometric mean of deposited principal, capped at liquidityDelta:
        // 0 for one-sided / out-of-range adds, equal per dollar for narrow and wide ranges,
        // and impossible to inflate via spot-tick manipulation (AM-GM bound).
        if (a0 != 0 && a1 != 0) {
            uint256 w = Math.sqrt(a0 * a1);
            uint256 maxW = uint256(params.liquidityDelta);
            if (w > maxW) w = maxW;
            uint256 roomW = type(uint128).max - p.weight;
            if (w > roomW) w = roomW;
            if (w != 0) {
                p.weight += uint128(w);
                totalWeight[pool] += w;
            }
        }
    }

    /// @dev Pays out vested MEV rewards on withdrawal or fee collect via a strictly non-positive
    ///      hook delta (payout-only). Principal and standard LP fees are never taken or locked.
    function _afterRemoveLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        BalanceDelta delta,
        BalanceDelta,
        bytes calldata
    ) internal override returns (bytes4, BalanceDelta) {
        (uint256 paid0, uint256 paid1) = _exitRewards(
            key, sender, params, _room(delta.amount0()), _room(delta.amount1())
        );
        return (
            this.afterRemoveLiquidity.selector,
            toBalanceDelta(-int128(int256(paid0)), -int128(int256(paid1)))
        );
    }

    function _exitRewards(
        PoolKey calldata key,
        address sender,
        ModifyLiquidityParams calldata params,
        uint256 room0,
        uint256 room1
    ) internal returns (uint256 paid0, uint256 paid1) {
        PoolId pool = key.toId();
        bytes32 pk = _posKey(pool, sender, params.tickLower, params.tickUpper, params.salt);
        _updateStream(pool);
        LpPosition storage p = lpPosition[pk];

        uint256 old0 = p.owed0;
        uint256 old1 = p.owed1;
        (uint256 o0, uint256 o1) = _accrue(pool, p);
        if (params.liquidityDelta < 0) _shrinkWeight(pool, p, sender, params);

        // Exiting or collecting inside `jitWindow` forfeits only MEV stream rewards vested since
        // the last add; earlier MEV rewards, LP principal, and Uniswap LP fees are always paid.
        if (_inJitWindow(pk)) {
            if (o0 != old0 || o1 != old1) {
                _addLpReward(pool, o0 - old0, o1 - old1);
                emit LpRewardForfeited(pool, pk, o0 - old0, o1 - old1);
            }
            (o0, o1) = (old0, old1);
        }

        paid0 = _payOne(key.currency0, pool, o0, room0);
        paid1 = _payOne(key.currency1, pool, o1, room1);
        _storeOwed(p, o0 - paid0, o1 - paid1);

        // If the last weighted LP left, move remaining unvested rewards to treasury so a later
        // dust position cannot capture the entire leftover stream.
        if (totalWeight[pool] == 0) {
            LpStream storage st = lpStream[pool];
            _flushOne(key.currency0, pool, st.pending0);
            _flushOne(key.currency1, pool, st.pending1);
            st.pending0 = 0;
            st.pending1 = 0;
        }

        if (paid0 != 0 || paid1 != 0) {
            emit LpRewardPaid(pool, pk, sender, params.salt, paid0, paid1);
        }
    }

    // ---------------------------------------------------------------- LP reward internals

    function _posKey(PoolId pool, address owner, int24 tickLower, int24 tickUpper, bytes32 salt)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(pool, owner, tickLower, tickUpper, salt));
    }

    function _inJitWindow(bytes32 pk) internal view returns (bool) {
        uint256 addedAt = lastLiquidityAddBlock[pk];
        return addedAt != 0 && FairFlowBlock.number(arbSys) < addedAt + jitWindow;
    }

    function _lpPart(PoolId pool, uint256 amount) internal view returns (uint256) {
        uint256 w = totalWeight[pool];
        uint256 c = totalCapital[pool];
        if (w >= c) return w == 0 ? 0 : amount;
        return FullMath.mulDiv(amount, w, c);
    }

    function _shrinkWeight(
        PoolId pool,
        LpPosition storage p,
        address owner,
        ModifyLiquidityParams calldata params
    ) internal {
        uint256 w = p.weight;
        uint256 c = p.capital;
        if (c == 0 && w == 0) return;
        (uint128 left,,) =
            poolManager.getPositionInfo(pool, owner, params.tickLower, params.tickUpper, params.salt);
        uint256 all = uint256(left) + uint256(-params.liquidityDelta);
        uint256 nw = FullMath.mulDiv(w, left, all);
        uint256 nc = FullMath.mulDiv(c, left, all);
        totalWeight[pool] -= w - nw;
        totalCapital[pool] -= c - nc;
        p.weight = uint128(nw);
        p.capital = uint128(nc);
    }

    function _flushOne(Currency c, PoolId pool, uint256 amount) internal {
        if (amount == 0) return;
        treasuryOwed[c] += amount;
        Totals storage t = totals[pool][c];
        t.toLps = t.toLps > amount ? t.toLps - amount : 0;
        t.toTreasury += amount;
    }

    function _payOne(Currency c, PoolId pool, uint256 owed, uint256 room)
        internal
        returns (uint256 paid)
    {
        Totals storage t = totals[pool][c];
        uint256 left = t.toLps > t.lpPaid ? t.toLps - t.lpPaid : 0;
        paid = _payable(c, owed < left ? owed : left, room);
        if (paid == 0) return 0;
        poolManager.burn(address(this), c.toId(), paid);
        t.lpPaid += paid;
    }

    function _vestOne(uint128 pending, uint64 last, uint64 end, uint256 w)
        internal
        view
        returns (uint256 v, uint64 nextEnd)
    {
        if (last >= end || pending == 0) return (0, end);
        uint256 nowTs = block.timestamp;
        if (w == 0) return (0, uint64(end + (nowTs - last)));
        uint256 t = nowTs < end ? nowTs : end;
        v = uint256(pending) * (t - last) / (end - last);
        nextEnd = end;
    }

    function _extendEnd(uint256 pending, uint256 added, uint64 end) internal view returns (uint64) {
        uint256 nowTs = block.timestamp;
        if (end <= nowTs || pending == 0) return uint64(nowTs + LP_STREAM);
        uint256 rem = end - nowTs;
        if (rem >= LP_STREAM) return end;
        uint256 e = rem + FullMath.mulDiv(added, LP_STREAM - rem, pending + added);
        // Apply the 12-hour floor only on material additions (>= 10% of remaining stream)
        // so dust captures cannot extend an expiring stream.
        if (e < LP_STREAM_MIN && added * 10 >= pending) e = LP_STREAM_MIN;
        return uint64(nowTs + e);
    }

    function _updateStream(PoolId pool) internal {
        LpStream storage st = lpStream[pool];
        LpStream memory m = st;
        if ((m.last >= m.end0 && m.last >= m.end1) || m.last == block.timestamp) return;
        uint256 w = totalWeight[pool];
        (uint256 v0, uint64 end0) = _vestOne(m.pending0, m.last, m.end0, w);
        (uint256 v1, uint64 end1) = _vestOne(m.pending1, m.last, m.end1, w);
        if (v0 != 0) {
            st.pending0 = uint128(m.pending0 - v0);
            unchecked {
                rewardPerWeight0[pool] += FullMath.mulDiv(v0, Q128, w);
            }
        }
        if (v1 != 0) {
            st.pending1 = uint128(m.pending1 - v1);
            unchecked {
                rewardPerWeight1[pool] += FullMath.mulDiv(v1, Q128, w);
            }
        }
        if (end0 != m.end0) st.end0 = end0;
        if (end1 != m.end1) st.end1 = end1;
        st.last = uint64(block.timestamp);
    }

    function _addLpReward(PoolId pool, uint256 amount0, uint256 amount1) internal {
        if (amount0 == 0 && amount1 == 0) return;
        _updateStream(pool);
        LpStream storage st = lpStream[pool];
        if (amount0 != 0) {
            uint128 p0 = st.pending0;
            st.end0 = _extendEnd(p0, amount0, st.end0);
            st.pending0 = _add128(p0, amount0);
        }
        if (amount1 != 0) {
            uint128 p1 = st.pending1;
            st.end1 = _extendEnd(p1, amount1, st.end1);
            st.pending1 = _add128(p1, amount1);
        }
        st.last = uint64(block.timestamp);
    }

    function _settle(PoolId pool, LpPosition storage p) internal {
        (uint256 o0, uint256 o1) = _accrue(pool, p);
        _storeOwed(p, o0, o1);
    }

    function _accrue(PoolId pool, LpPosition storage p) internal returns (uint256 o0, uint256 o1) {
        o0 = p.owed0;
        o1 = p.owed1;
        uint256 a0 = rewardPerWeight0[pool];
        uint256 a1 = rewardPerWeight1[pool];
        uint256 s0 = p.snap0;
        uint256 s1 = p.snap1;
        if (a0 == s0 && a1 == s1) return (o0, o1);
        uint256 w = p.weight;
        if (w != 0) {
            uint256 d0;
            uint256 d1;
            unchecked {
                d0 = a0 - s0;
                d1 = a1 - s1;
            }
            o0 += FullMath.mulDiv(w, d0, Q128);
            o1 += FullMath.mulDiv(w, d1, Q128);
        }
        if (a0 != s0) p.snap0 = a0;
        if (a1 != s1) p.snap1 = a1;
    }

    function _storeOwed(LpPosition storage p, uint256 o0, uint256 o1) internal {
        uint128 n0 = o0 > type(uint128).max ? type(uint128).max : uint128(o0);
        uint128 n1 = o1 > type(uint128).max ? type(uint128).max : uint128(o1);
        if (p.owed0 != n0) p.owed0 = n0;
        if (p.owed1 != n1) p.owed1 = n1;
    }

    function _payable(Currency c, uint256 owed, uint256 room) internal view returns (uint256 amount) {
        if (owed == 0) return 0;
        amount = owed < room ? owed : room;
        uint256 held = poolManager.balanceOf(address(this), c.toId());
        if (amount > held) amount = held;
        amount = _cap128(amount);
    }

    function _room(int128 callerDelta) internal pure returns (uint256) {
        if (callerDelta <= 0) return MAX_INT128;
        return MAX_INT128 - uint256(uint128(callerDelta));
    }

    function _cap128(uint256 x) internal pure returns (uint256) {
        return x > MAX_INT128 ? MAX_INT128 : x;
    }

    function _add128(uint128 a, uint256 b) internal pure returns (uint128) {
        uint256 sum = uint256(a) + b;
        return sum > type(uint128).max ? type(uint128).max : uint128(sum);
    }
}
