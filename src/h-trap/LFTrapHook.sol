// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "@openzeppelin/uniswap-hooks/base/BaseHook.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import {Hooks} from "v4-core/libraries/Hooks.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {TransientStateLibrary} from "v4-core/libraries/TransientStateLibrary.sol";
import {FullMath} from "v4-core/libraries/FullMath.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {BalanceDelta, BalanceDeltaLibrary, toBalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "v4-core/types/BeforeSwapDelta.sol";
import {SwapParams, ModifyLiquidityParams} from "v4-core/types/PoolOperation.sol";

import {
    ILFTrapModule,
    ILFTrapState,
    TRAP_RING,
    TRAP_MIN_FINE_PIPS,
    TRAP_MAX_FINE_PIPS,
    TRAP_MAX_GAIN_PIPS
} from "./interfaces/ILFTrapModule.sol";
import {IAggregatorV3} from "./interfaces/IChainlink.sol";
import {TrapBlock} from "./libraries/TrapBlock.sol";
import {TrapGuard} from "./libraries/TrapGuard.sol";

uint160 constant TRAP_HOOK_FLAGS = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
    | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
    | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG
    | Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG;

/// @title LFTrapHook
/// @notice MEV protection hook for Uniswap v4. Design, numbers and reasoning:
///         docs/h-trap/DESIGN.md (read it before changing any fee or split).
///
/// What a swap pays the hook, in the unspecified currency (afterSwap return delta). One rule:
/// a swap that gained on someone else's price move gives the gain back and pays as much again
/// on top (at least 1% with a MEV verdict, at most 6%).
///   base   `baseFeePips(pool)` (0.2% default and max; the owner may lower it per pool, down
///          to 0%, any time, and may never raise it once the pool has traded), always, all to
///          the treasury.
///   give-back, no cap:
///     guard  whatever the swap got beyond the block-open price (the price before the
///            block's first swap, see TrapGuard) or, if the pool traded in the block before,
///            beyond that block's open price (the tighter counts). It never leaves a swapper
///            worse than that price, it only removes a windfall from a move in its block or
///            the one before. A sandwich with its back leg in the same block or the next gives
///            back its whole gain here, whatever wallets it uses. The guard's "block" is
///            `guardBlocks` chain blocks: 1 on Ethereum; on a chain with sub-second blocks
///            (Robinhood Chain) a few seconds' worth, so a back leg can't escape by waiting
///            two blocks.
///     module estimate  for a sandwich the module caught two blocks apart or more (the guard
///            can't see those): the module's estimate of its gain on the back leg's value
///            (`gainPips`, at most TRAP_MAX_GAIN_PIPS, 5%). The larger of the two is taken.
///   fine on top: as much as the give-back when it is over 1% of the swap's value, at most
///          6% of it; at least 1% with any MEV verdict (cycle, oracle arb, listed bot,
///          sandwich). "Value" is the smaller of the swap's amount and the same swap at the
///          block-open price, so a windfall never inflates a fine. Without a verdict the
///          fine counts only what the swap gained against its own block's open price: a
///          reversal of the block before is not fined, a gain within its own block always
///          is (a trade in the block before can't switch the fine off).
///   The guard alone leaves a sandwich bot only its fees (~0.3% of its leg) of loss, so any
///   part of the penalty coming back to it (as an LP) would make big
///   sandwiches pay again: the fine is that margin. An honest trader only meets it trading
///   against a >1% move earlier in the same block (or in a sandwich pattern the module
///   flags), and never loses more than the slippage limit they signed: past it the swap
///   reverts.
///
/// Split of the penalty (give-back + fine):
///   sandwich (Verdict.MevVictim, MevVictimToLp): 70% LPs, 30% treasury. Nothing is paid to
///   the sandwiched trader: a share for "the victim" is one a bot gets back by sandwiching
///   its own second wallet. Other MEV and the guard alone (cycle, oracle arb, listed bot):
///   65% LPs, 35% treasury. A reversal one block later
///   without a verdict and without a fineable gain in its own block (mostly an honest
///   trader) pays no fine, only the give-back, split 35% LPs, 65% treasury: a bot that also
///   holds liquidity can win back little of it.
///
/// LP share: paid over LP_STREAM (24 h), by capital x time, never donated to the price.
///   A donation goes to the liquidity at the current price: a sandwich bot put a narrow
///   position where its back leg ends and took back ~99% of the LP share (see
///   LFTrapRecaptureTest). Here every penalty's LP share vests linearly over 24 h into
///   a per-pool reward-per-weight accumulator (Synthetix StakingRewards style). Each
///   currency's end moves to the amount-weighted average of the old end and now + 24 h (dust
///   can't stretch a stream about to finish), but never sooner than now + 12 h (a new penalty
///   always vests over at least half a day). A position's weight is set from the actual principal deposited:
///   min(sqrt(paid0 * paid1), liquidityDelta). By AM-GM this equals L on full range, equals
///   capital / (2*sqrt(P*)) on any centered range (so concentrating liquidity buys no extra
///   share), is 0 for one-sided / out-of-range adds, and cannot be inflated by manipulating the
///   spot tick on an empty or gapped pool. Rewards are paid in the
///   unspecified-delta of afterRemoveLiquidity, on a withdrawal or a plain fee collect
///   (liquidityDelta 0). To get its penalty back a bot must hold a large share of the pool's
///   capital for a day; a position exiting within `donateInterval` blocks of an add gives
///   the rewards vested since that add back to the stream (earlier ones are still paid). Reward bookkeeping runs in a self-call under
///   try/catch: a bug there can never block an LP withdrawal.
///
/// Anti-JIT: any position that withdraws, collects or re-adds within `donateInterval` blocks
///   of adding liquidity has 100% of its `feesAccrued` clawed back via the liquidity return
///   deltas (principal is never touched) and added to the LP reward stream. Inside that
///   window a collect, or a withdrawal whose principal in a currency is below the fees in it,
///   reverts with `CollectTooSoon(readyBlock)` instead (see `_jitExitClawback`). Positions shared
///   by many depositors under one key (a vault adding with one salt) lose their fees to that
///   clawback whenever anyone deposits shortly before a withdrawal: integrators should use a
///   salt per depositor.
///
/// Public statistics: `poolStats` (counts) and `totals` (amounts per pool and currency) are
///   on chain, every penalty emits `Penalty` with its full split, LP payouts emit
///   `LpRewardPaid`. Event reference for dashboards and indexers: docs/h-trap/DESIGN.md,
///   section "Statistics".
///
/// Module: fixed at deploy, it can't be replaced; a new module version means a new hook. It
///   is called with STATICCALL and a gas cap, so it can't change any state: no PoolManager
///   calls (it can't leave an unsettled delta and make swaps revert), no storage writes. A
///   revert, out of gas or a malformed answer means no verdict (base fee and guard still
///   apply). The swap history and the per-tx leg counters it needs live here: the module
///   reads them through ILFTrapState and returns what to remember, the hook writes it.
///
/// Trust: the owner sets the Chainlink USD feeds and the pool base fee (down only); the
///   registry owner and maintainer choose who is a listed bot. No one can move LP principal.
contract LFTrapHook is BaseHook, IUnlockCallback, Ownable2Step, ILFTrapState {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using TransientStateLibrary for IPoolManager;

    uint256 public constant PIPS = 1_000_000;
    uint256 public constant BASE_FEE_PIPS = 2_000; // 0.2% max & default base fee
    /// @notice every MEV verdict is fined at least this (1%)
    uint256 public constant MIN_FINE_PIPS = TRAP_MIN_FINE_PIPS;
    /// @notice no fine is above this (6%); the guard itself has no cap
    uint256 public constant MAX_FINE_PIPS = TRAP_MAX_FINE_PIPS;
    /// @notice the fine on top starts when the give-back is more than this share (1%)
    uint256 public constant GUARD_FINE_FROM_PIPS = 10_000;
    /// @notice cap on the module's estimate of a sandwich's gain (5%)
    uint256 public constant MAX_GAIN_PIPS = TRAP_MAX_GAIN_PIPS;
    uint256 internal constant BPS = 10_000;
    /// @notice penalty split of a sandwich: 70% LPs, 30% treasury
    uint256 public constant LP_BPS = 7_000;
    /// @notice penalty split of other MEV and the guard alone: 65% LPs, 35% treasury
    uint256 public constant LP_BPS_NO_VICTIM = 6_500;
    /// @notice LP share of a reversal one block later without a verdict (give-back only): 35%
    uint256 public constant LP_BPS_NEXT_BLOCK = 3_500;
    /// @notice the LP share of a penalty is paid out over this long
    uint256 public constant LP_STREAM = 1 days;
    /// @notice a new penalty never finishes vesting sooner than this
    uint256 public constant LP_STREAM_MIN = LP_STREAM / 2;
    /// @dev gas for the LP reward bookkeeping self-call on every liquidity change. The first
    ///      payout in a pool writes ~8 fresh storage slots (~22k each): measured ~200k cold
    ///      (test_gas_newPaths); 300k leaves room.
    uint256 internal constant LP_REWARD_GAS = 300_000;
    uint256 internal constant Q128 = 1 << 128;
    uint256 internal constant Q96 = 1 << 96;

    uint256 public constant MIN_MODULE_GAS = 50_000;
    /// @dev The anti-JIT window also holds back fee collects (`CollectTooSoon`) while it runs,
    ///      so it is kept short: at most ~24 h on Ethereum, ~12 min on Robinhood Chain. (It
    ///      also keeps `addedAt + donateInterval` far from overflowing.)
    uint256 public constant MAX_DONATE_INTERVAL = 7_200;
    uint256 public constant MAX_MODULE_GAS = 2_000_000;
    /// @notice the most chain blocks one guard block may span
    uint256 public constant MAX_GUARD_BLOCKS = 1_000;
    /// @dev gas spent on CALL setup plus post-inspect accounting buffer
    uint256 internal constant CALL_OVERHEAD = 40_000;
    /// @notice swaps kept per pool
    uint256 public constant RING = TRAP_RING;
    /// @dev the module's answer: verdict, victim, gainPips, record, recipient, legKey, legAmount
    uint256 internal constant ANSWER_SIZE = 0xe0;
    /// @dev namespace of the leg counters in transient storage, so a leg key can never hit
    ///      PRICE_SLOT
    bytes32 internal constant LEG_NAMESPACE = keccak256("lf.h-trap.hook.txLeg");
    uint256 internal constant MAX_INT128 = uint256(uint128(type(int128).max));
    uint24 internal constant ZERO_BASE_FEE_SENTINEL = type(uint24).max;
    /// @dev transient slot with the pool price before the swap, keccak256("lf.h-trap.priceBefore")
    uint256 internal constant PRICE_SLOT =
        0x0c567365f2db5a193558ab6fad4d94006c5b0082ff87dd26d17c0796ee7302ce;

    /// @notice the treasury's share in a currency is sent once it's worth this many dollars
    uint256 public constant AUTO_WITHDRAW_USD = 100;
    /// @dev gas for one feed read and for the send to the treasury
    uint256 internal constant FEED_GAS = 50_000;
    uint256 internal constant AUTO_WITHDRAW_GAS = 100_000;
    /// @notice after a failed automatic withdrawal the next try waits this long, so a treasury
    ///         that rejects the send doesn't cost every swap the try
    uint256 public constant AUTO_WITHDRAW_COOLDOWN = 1 hours;
    /// @dev feed decimals + token decimals, kept low enough for 10 ** exp
    uint256 internal constant MAX_USD_EXP = 60;
    /// @notice a new USD feed is used this long after `setUsdFeed` (it runs inside every swap)
    uint256 public constant USD_FEED_DELAY = 48 hours;

    /// @param exp feed decimals + token decimals
    /// @param maxAge an answer older than this, seconds, is ignored
    /// @param activeFrom the feed is used from this time on
    struct UsdFeed {
        address feed;
        uint8 exp;
        uint32 maxAge;
        uint40 activeFrom;
    }

    struct UnlockTask {
        address to;
        Currency currency;
        uint256 amount;
    }

    /// @notice the pool price before the first swap of guard block `blockNumber` (TrapBlock
    ///         number / `guardBlocks`; TrapBlock counts L2 blocks on Arbitrum chains)
    struct BlockOpen {
        uint160 sqrtPriceX96;
        uint96 blockNumber;
    }

    /// @notice LP rewards not vested yet: each currency vests linearly from `last` to `end0`/`end1`
    struct LpStream {
        uint128 pending0;
        uint128 pending1;
        uint64 last;
        uint64 end0;
        uint64 end1;
    }

    /// @notice one liquidity position's reward account (key: `positionKey`). `capital`: what
    ///         was deposited, valued at the pool price of each add, in weight units; one-sided
    ///         deposits count too (they have no weight)
    struct LpPosition {
        uint128 weight;
        uint128 owed0;
        uint128 owed1;
        uint128 capital;
        uint256 snap0;
        uint256 snap1;
    }

    /// @notice counts, per pool, of penalized swaps by kind and of JIT clawbacks
    struct PoolStats {
        uint64 sandwiches;
        uint64 guardOnly;
        uint64 otherMev;
        uint64 jitClawbacks;
    }

    /// @notice amounts, per pool and currency (token units, no USD on chain). The base fee is
    ///         not here: the treasury total is `TreasuryWithdrawn` events + `treasuryOwed`.
    struct Totals {
        /// @dev taken back to the block-open price
        uint128 guard;
        /// @dev fines on top
        uint128 fines;
        /// @dev penalty LP shares plus JIT fees clawed back, all into the LP reward stream
        uint128 toLps;
        /// @dev LP rewards actually paid out to positions (next to `toLps`: that slot is already
        ///      written when the first reward is paid)
        uint128 lpPaid;
        /// @dev penalty treasury shares
        uint128 toTreasury;
    }

    /// @dev one swap's charge, worked out in `_price`
    struct Charge {
        ILFTrapModule.Verdict verdict;
        uint256 gainPips;
        bool feeIn1;
        /// @dev the previous block's open price set the guard (a reversal one block later)
        bool nextBlock;
        /// @dev the give-back against its own block's open price only
        uint256 sameBlockGuard;
        uint256 base;
        uint256 guard;
        uint256 fine;
        uint256 lpShare;
        uint256 treasuryShare;
    }

    ILFTrapModule public immutable module;
    address public immutable treasury;
    /// @notice ArbSys precompile, address(0) on non-Arbitrum chains
    address public immutable arbSys;
    /// @notice JIT window, blocks: fees of a position touched within this many blocks after
    ///         liquidity was added to it are clawed back
    uint256 public immutable donateInterval;
    uint256 public immutable moduleGas;
    /// @notice chain blocks per guard block: 1 on Ethereum (12 s blocks); on Robinhood Chain
    ///         (~0.12 s blocks) about one Ethereum block's worth of time
    uint256 public immutable guardBlocks;
    /// @notice the tokens a pool must hold one of (fixed at deploy, besides native ETH, which
    ///         is always allowed): only such pools can be created with this hook
    mapping(Currency => bool) public isQuoteToken;

    mapping(Currency => uint256) public treasuryOwed;
    /// @notice last block liquidity was added to a specific position key
    mapping(bytes32 => uint256) public lastLiquidityAddBlock;
    /// @notice optional downward override of base fee per pool (0 = default 1000 pips)
    mapping(PoolId => uint24) internal _poolBaseFee;
    /// @notice Chainlink <token>/USD feed per currency, for the automatic treasury withdrawal
    mapping(Currency => UsdFeed) public usdFeed;
    /// @notice no automatic withdrawal of a currency before this time (after a failed one)
    mapping(Currency => uint256) public autoWithdrawRetryAt;

    mapping(PoolId => BlockOpen) public blockOpen;
    /// @notice the open price of the guard block just before `blockOpen`'s, if the pool
    ///         traded in it (0 otherwise): the guard also holds swaps to it, so a sandwich
    ///         can't close its back leg one block later
    mapping(PoolId => uint160) public prevBlockOpen;
    mapping(PoolId => LpStream) public lpStream;
    /// @notice sum of the weights of a pool's positions
    mapping(PoolId => uint256) public totalWeight;
    /// @notice sum of the capital of a pool's positions (`LpPosition.capital`): an LP share
    ///         reaches the positions with weight only in proportion totalWeight / totalCapital
    mapping(PoolId => uint256) public totalCapital;
    /// @notice LP rewards per unit of weight, Q128, wrapping (only differences are used)
    mapping(PoolId => uint256) public rewardPerWeight0;
    mapping(PoolId => uint256) public rewardPerWeight1;
    mapping(bytes32 => LpPosition) public lpPosition;
    mapping(PoolId => PoolStats) public poolStats;
    mapping(PoolId => mapping(Currency => Totals)) public totals;

    mapping(PoolId => uint256[TRAP_RING]) internal _records;
    mapping(PoolId => mapping(uint256 => address)) internal _recipients;
    /// @inheritdoc ILFTrapState
    mapping(PoolId => uint256) public head;

    /// @notice a swap paid a penalty. `verdict` None: the guard alone (no module verdict).
    ///         All amounts in `currency`; the base fee is not included.
    event Penalty(
        PoolId indexed pool,
        address indexed origin,
        ILFTrapModule.Verdict verdict,
        Currency currency,
        uint256 guard,
        uint256 fine,
        uint256 lpShare,
        uint256 treasuryShare
    );
    event ModuleFailed(PoolId indexed pool);
    /// @notice LP rewards paid to a position. `owner` is the PoolManager position owner (the
    ///         router or PositionManager; with PositionManager `salt` is the tokenId)
    event LpRewardPaid(
        PoolId indexed pool,
        bytes32 indexed position,
        address indexed owner,
        bytes32 salt,
        uint256 amount0,
        uint256 amount1
    );
    /// @notice a position that left within `donateInterval` of an add gave its rewards back
    event LpRewardForfeited(
        PoolId indexed pool, bytes32 indexed position, uint256 amount0, uint256 amount1
    );
    /// @notice the reward bookkeeping reverted; the liquidity change went through without it
    event LpRewardFailed(PoolId indexed pool, bytes32 indexed position);
    event JitFeesClawedBack(PoolId indexed pool, uint256 amount0, uint256 amount1);
    event PoolBaseFeeSet(PoolId indexed pool, uint24 feePips);
    event TreasuryWithdrawn(Currency indexed currency, uint256 amount);
    event AutoWithdrawFailed(Currency indexed currency, uint256 retryAt);
    event UsdFeedSet(Currency indexed currency, address feed, uint32 maxAge);

    error NotEnoughGas();
    error InvalidAddress();
    error InvalidModuleGas();
    error InvalidInterval();
    error InvalidGuardBlocks();
    error MaxBaseFeeExceeded();
    error BaseFeeOnlyDown();
    error InvalidMaxAge();
    error InvalidDecimals();
    error OnlySelf();
    /// @notice the pool holds neither native ETH nor one of the quote tokens
    error PoolNotAllowed();
    /// @notice inside the anti-JIT window a collect, or a withdrawal whose principal in a
    ///         currency is below the fees accrued in it, is not possible before `readyBlock`
    error CollectTooSoon(uint256 readyBlock);

    constructor(
        IPoolManager _manager,
        ILFTrapModule _module,
        address _owner,
        address _treasury,
        address _arbSys,
        uint256 _donateInterval,
        uint256 _moduleGas,
        uint256 _guardBlocks,
        address[] memory _quoteTokens
    ) BaseHook(_manager) Ownable(_owner) {
        if (address(_module).code.length == 0 || _treasury == address(0)) revert InvalidAddress();
        if (_moduleGas < MIN_MODULE_GAS || _moduleGas > MAX_MODULE_GAS) revert InvalidModuleGas();
        if (_guardBlocks == 0 || _guardBlocks > MAX_GUARD_BLOCKS) revert InvalidGuardBlocks();
        if (_donateInterval == 0 || _donateInterval > MAX_DONATE_INTERVAL) revert InvalidInterval();
        module = _module;
        treasury = _treasury;
        arbSys = _arbSys;
        donateInterval = _donateInterval;
        moduleGas = _moduleGas;
        guardBlocks = _guardBlocks;
        for (uint256 i; i < _quoteTokens.length; i++) {
            if (_quoteTokens[i] == address(0)) revert InvalidAddress();
            isQuoteToken[Currency.wrap(_quoteTokens[i])] = true;
        }
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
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
            afterAddLiquidityReturnDelta: true,
            afterRemoveLiquidityReturnDelta: true
        });
    }

    // ---------------------------------------------------------------- base fee config

    /// @notice Effective base fee for normal swaps in `pool`, in pips (`0..BASE_FEE_PIPS`).
    function baseFeePips(PoolId pool) public view returns (uint256) {
        uint24 cfg = _poolBaseFee[pool];
        if (cfg == 0) return BASE_FEE_PIPS;
        if (cfg == ZERO_BASE_FEE_SENTINEL) return 0;
        return cfg;
    }

    /// @notice Sets a pool's normal-swap base fee in pips (`0..BASE_FEE_PIPS`, 0.2%), e.g. a
    ///         lower one for a major pair that competes for aggregator routing. Before the
    ///         pool's first swap any value up to the cap; after it only lower: nobody raises
    ///         the fee on traders and LPs who are already in the pool.
    function setPoolBaseFee(PoolId pool, uint24 feePips) external onlyOwner {
        if (feePips > BASE_FEE_PIPS) revert MaxBaseFeeExceeded();
        if (blockOpen[pool].sqrtPriceX96 != 0 && feePips > baseFeePips(pool)) {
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

    // ---------------------------------------------------------------- module state

    /// @inheritdoc ILFTrapState
    function record(PoolId pool, uint256 i) external view returns (uint256) {
        return _records[pool][i];
    }

    /// @inheritdoc ILFTrapState
    function recipientOf(PoolId pool, uint256 i) external view returns (address) {
        return _recipients[pool][i];
    }

    /// @inheritdoc ILFTrapState
    function txLeg(bytes32 legKey) external view returns (uint256 amount) {
        bytes32 slot = _legSlot(legKey);
        assembly ("memory-safe") {
            amount := tload(slot)
        }
    }

    // ---------------------------------------------------------------- treasury

    /// @notice sends the treasury's share in `currency` to `treasury`
    function withdrawTreasury(Currency currency) external returns (uint256 amount) {
        uint256 owed = treasuryOwed[currency];
        if (owed == 0) return 0;
        amount = _cap128(owed);
        treasuryOwed[currency] = owed - amount;
        poolManager.unlock(abi.encode(UnlockTask(treasury, currency, amount)));
        emit TreasuryWithdrawn(currency, amount);
    }

    /// @notice Chainlink <token>/USD feed for `currency`; address(0) turns the automatic
    ///         withdrawal off for it (right away). The owner can only change when the treasury
    ///         is paid. The feed is called inside swaps, so a new one is used only
    ///         USD_FEED_DELAY later; until then no automatic withdrawal in that currency.
    function setUsdFeed(Currency currency, address feed, uint32 maxAge) external onlyOwner {
        if (feed == address(0)) {
            delete usdFeed[currency];
            emit UsdFeedSet(currency, address(0), 0);
            return;
        }
        if (maxAge == 0) revert InvalidMaxAge();
        uint256 tokenDecimals = currency.isAddressZero()
            ? 18
            : IERC20Metadata(Currency.unwrap(currency)).decimals();
        uint256 exp = uint256(IAggregatorV3(feed).decimals()) + tokenDecimals;
        if (exp > MAX_USD_EXP) revert InvalidDecimals();
        usdFeed[currency] = UsdFeed({
            feed: feed,
            exp: uint8(exp),
            maxAge: maxAge,
            activeFrom: uint40(block.timestamp + USD_FEED_DELAY)
        });
        emit UsdFeedSet(currency, feed, maxAge);
    }

    /// @dev Inside a swap, so the manager is already unlocked: burning the claims credits the
    ///      hook, the take debits the same. Only callable by the hook itself, through
    ///      try/catch, so a failed send rolls back alone.
    function autoWithdraw(Currency currency) external {
        if (msg.sender != address(this)) revert OnlySelf();
        uint256 owed = treasuryOwed[currency];
        uint256 amount = _cap128(owed);
        treasuryOwed[currency] = owed - amount;
        poolManager.burn(address(this), currency.toId(), amount);
        poolManager.take(currency, treasury, amount);
        emit TreasuryWithdrawn(currency, amount);
    }

    /// @dev reached from `withdrawTreasury`: pays out of the hook's claims
    function unlockCallback(bytes calldata data) external onlyPoolManager returns (bytes memory) {
        UnlockTask memory task = abi.decode(data, (UnlockTask));
        poolManager.burn(address(this), task.currency.toId(), task.amount);
        poolManager.take(task.currency, task.to, task.amount);
        return "";
    }

    // ---------------------------------------------------------------- liquidity callbacks

    /// @dev JIT clawback on a re-add within `donateInterval`, then the position's reward
    ///      account takes the new liquidity's weight (if it is added in range)
    function _afterAddLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        BalanceDelta delta,
        BalanceDelta feesAccrued,
        bytes calldata
    ) internal override returns (bytes4, BalanceDelta) {
        BalanceDelta clawback = _touchAdd(key, sender, params, feesAccrued);
        _addRewards(key, sender, params, delta - feesAccrued);
        return (this.afterAddLiquidity.selector, clawback);
    }

    function _touchAdd(
        PoolKey calldata key,
        address sender,
        ModifyLiquidityParams calldata params,
        BalanceDelta feesAccrued
    ) internal returns (BalanceDelta clawback) {
        PoolId pool = key.toId();
        bytes32 pk = _posKey(pool, sender, params.tickLower, params.tickUpper, params.salt);
        uint256 blk = TrapBlock.number(arbSys);
        uint256 addedAt = lastLiquidityAddBlock[pk];
        if (addedAt != 0 && blk < addedAt + donateInterval) {
            clawback = _clawbackJitFees(key, pool, feesAccrued);
        }
        lastLiquidityAddBlock[pk] = blk;
    }

    function _addRewards(
        PoolKey calldata key,
        address sender,
        ModifyLiquidityParams calldata params,
        BalanceDelta principal
    ) internal {
        _requireRewardGas();
        try this.lpRewardsOnAdd{gas: LP_REWARD_GAS}(key, sender, params, principal) {}
        catch {
            PoolId pool = key.toId();
            emit LpRewardFailed(
                pool, _posKey(pool, sender, params.tickLower, params.tickUpper, params.salt)
            );
        }
    }

    /// @dev JIT clawback within `donateInterval` of an add, then the position's LP rewards:
    ///      paid out through the return delta (a JIT exit forfeits them instead). Runs on a
    ///      withdrawal and on a plain fee collect (liquidityDelta 0).
    function _afterRemoveLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        BalanceDelta delta,
        BalanceDelta feesAccrued,
        bytes calldata
    ) internal override returns (bytes4, BalanceDelta) {
        BalanceDelta clawback = _jitExitClawback(key, sender, params, delta, feesAccrued);
        return (
            this.afterRemoveLiquidity.selector,
            clawback - _exitRewards(key, sender, params, delta - clawback)
        );
    }

    /// @dev Within `donateInterval` of an add the position's fees are clawed back. If the
    ///      fees in a currency exceed the principal coming out in it (a plain collect, a 1-wei
    ///      withdrawal, a position that ended one-sided), the caller would be left a negative
    ///      principal: PositionManager reverts on that with an opaque SafeCastOverflow, and
    ///      paying those fees instead would let JIT liquidity collect them with a tiny
    ///      withdrawal. So it reverts here, naming the block from which it works.
    function _jitExitClawback(
        PoolKey calldata key,
        address sender,
        ModifyLiquidityParams calldata params,
        BalanceDelta delta,
        BalanceDelta feesAccrued
    ) internal returns (BalanceDelta) {
        PoolId pool = key.toId();
        uint256 ready =
            _jitReadyBlock(_posKey(pool, sender, params.tickLower, params.tickUpper, params.salt));
        if (ready == 0) return BalanceDeltaLibrary.ZERO_DELTA;
        BalanceDelta principal = delta - feesAccrued;
        if (
            feesAccrued.amount0() > principal.amount0()
                || feesAccrued.amount1() > principal.amount1()
        ) {
            revert CollectTooSoon(ready);
        }
        return _clawbackJitFees(key, pool, feesAccrued);
    }

    /// @dev the block the anti-JIT window of position `pk` ends, 0 if it isn't running
    function _jitReadyBlock(bytes32 pk) internal view returns (uint256 ready) {
        uint256 addedAt = lastLiquidityAddBlock[pk];
        if (addedAt == 0) return 0;
        ready = addedAt + donateInterval;
        if (TrapBlock.number(arbSys) >= ready) return 0;
    }

    /// @dev pays the position's LP rewards through the self-call; returns what was paid
    /// @param callerDelta what the caller gets before the payment, kept within int128 after it
    function _exitRewards(
        PoolKey calldata key,
        address sender,
        ModifyLiquidityParams calldata params,
        BalanceDelta callerDelta
    ) internal returns (BalanceDelta) {
        _requireRewardGas();
        try this.lpRewardsOnExit{gas: LP_REWARD_GAS}(
            key, sender, params, _room(callerDelta.amount0()), _room(callerDelta.amount1())
        ) returns (uint256 paid0, uint256 paid1) {
            return toBalanceDelta(int128(int256(paid0)), int128(int256(paid1)));
        } catch {
            PoolId pool = key.toId();
            bytes32 pk = _posKey(pool, sender, params.tickLower, params.tickUpper, params.salt);
            // liquidity left but its weight and capital didn't: drop them, or they would
            // dilute every other LP forever. Saturating, so this path can't revert.
            if (params.liquidityDelta < 0) {
                LpPosition storage p = lpPosition[pk];
                uint256 w = p.weight;
                uint256 c = p.capital;
                uint256 tw = totalWeight[pool];
                uint256 tc = totalCapital[pool];
                totalWeight[pool] = tw > w ? tw - w : 0;
                totalCapital[pool] = tc > c ? tc - c : 0;
                p.weight = 0;
                p.capital = 0;
            }
            emit LpRewardFailed(pool, pk);
            return BalanceDeltaLibrary.ZERO_DELTA;
        }
    }

    /// @dev the hook's key for a liquidity position (reward account, anti-JIT block);
    ///      LFTrapLens.positionKey computes the same off chain
    function _posKey(PoolId pool, address sender, int24 tickLower, int24 tickUpper, bytes32 salt)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(pool, sender, tickLower, tickUpper, salt));
    }

    /// @dev Claws back only positive `feesAccrued` (principal is never touched) from short-term
    ///      JIT liquidity and adds it to the LP reward stream for genuine LPs. Never reverts
    ///      (it runs on the LP exit path outside the reward try/catch).
    function _clawbackJitFees(PoolKey calldata key, PoolId pool, BalanceDelta feesAccrued)
        internal
        returns (BalanceDelta)
    {
        int128 f0 = feesAccrued.amount0();
        int128 f1 = feesAccrued.amount1();
        int128 take0 = f0 > 0 ? f0 : int128(0);
        int128 take1 = f1 > 0 ? f1 : int128(0);
        if (take0 == 0 && take1 == 0) return BalanceDeltaLibrary.ZERO_DELTA;

        uint256 u0 = _clawOne(key.currency0, pool, uint256(uint128(take0)));
        uint256 u1 = _clawOne(key.currency1, pool, uint256(uint128(take1)));
        _addLpReward(pool, u0, u1);
        unchecked {
            poolStats[pool].jitClawbacks++;
        }
        emit JitFeesClawedBack(pool, u0, u1);
        return toBalanceDelta(take0, take1);
    }

    /// @dev mints the clawed back `amount` of `c`; returns the part for the LP stream, the rest
    ///      goes to the treasury (`_lpPart`)
    function _clawOne(Currency c, PoolId pool, uint256 amount) internal returns (uint256 lp) {
        if (amount == 0) return 0;
        poolManager.mint(address(this), c.toId(), amount);
        lp = _lpPart(pool, amount);
        treasuryOwed[c] += amount - lp;
        Totals storage t = totals[pool][c];
        t.toLps = _add128(t.toLps, lp);
    }

    /// @dev The part of an LP share that goes to the positions with weight: their share of the
    ///      pool's LP capital. Capital without weight (one-sided deposits, the unbalanced part
    ///      of a deposit) earns nothing, and its part goes to the treasury: otherwise a bot's
    ///      dust position would take the LP share of a pool whose LPs deposited one-sided.
    ///      Nobody with weight: all to the treasury. Never reverts.
    function _lpPart(PoolId pool, uint256 amount) internal view returns (uint256) {
        uint256 w = totalWeight[pool];
        uint256 c = totalCapital[pool];
        if (w >= c) return w == 0 ? 0 : amount;
        return FullMath.mulDiv(amount, w, c);
    }

    /// @dev how much the hook may add to a caller delta of `callerDelta` within int128
    function _room(int128 callerDelta) internal pure returns (uint256) {
        if (callerDelta <= 0) return MAX_INT128;
        return MAX_INT128 - uint256(uint128(callerDelta));
    }

    /// @dev The reward self-calls get exactly LP_REWARD_GAS, so the liquidity change must
    ///      carry that much: otherwise an `eth_estimateGas` tuned to the cheapest working
    ///      gas would always land in the catch branch and an LP would never be paid.
    function _requireRewardGas() internal view {
        if (gasleft() < LP_REWARD_GAS * 64 / 63 + CALL_OVERHEAD) revert NotEnoughGas();
    }

    // ---------------------------------------------------------------- LP rewards

    /// @dev only the hook itself, from afterAddLiquidity under try/catch
    function lpRewardsOnAdd(
        PoolKey calldata key,
        address owner,
        ModifyLiquidityParams calldata params,
        BalanceDelta principal
    ) external {
        if (msg.sender != address(this)) revert OnlySelf();
        PoolId pool = key.toId();
        _updateStream(pool);
        LpPosition storage p =
            lpPosition[_posKey(pool, owner, params.tickLower, params.tickUpper, params.salt)];
        _settle(pool, p);
        int128 d0 = principal.amount0();
        int128 d1 = principal.amount1();
        uint256 a0 = d0 < 0 ? uint256(-int256(d0)) : 0;
        uint256 a1 = d1 < 0 ? uint256(-int256(d1)) : 0;
        // Capital: (a0 * sqrtP + a1 / sqrtP) / 2 at the pool price, the weight's units. It is
        // never below the weight (AM-GM), and equal to it for a deposit balanced at the price.
        // Manipulating the price only changes the depositor's own capital: raising it lowers
        // the depositor's share, and other positions' capital is fixed when they add.
        (uint160 sp,,,) = poolManager.getSlot0(pool);
        uint256 cap = (FullMath.mulDiv(a0, sp, Q96) + FullMath.mulDiv(a1, Q96, sp)) / 2;
        if (cap != 0) {
            if (cap > type(uint128).max) cap = type(uint128).max;
            p.capital += uint128(cap);
            totalCapital[pool] += cap;
        }
        // Geometric mean of both deposited tokens, capped at liquidityDelta: 0 for one-sided /
        // out-of-range positions, invariant to narrow vs wide ranges for equal balanced capital,
        // and impossible to inflate by manipulating the spot tick on an empty or gapped pool.
        if (a0 == 0 || a1 == 0) return;
        uint256 w = Math.sqrt(a0 * a1);
        uint256 maxW = uint256(params.liquidityDelta);
        if (w > maxW) w = maxW;
        if (w == 0) return;
        p.weight += uint128(w);
        totalWeight[pool] += w;
    }

    /// @dev only the hook itself, from afterRemoveLiquidity under try/catch. Burns the
    ///      claims it pays; the caller returns them as a negative hook delta.
    function lpRewardsOnExit(
        PoolKey calldata key,
        address owner,
        ModifyLiquidityParams calldata params,
        uint256 room0,
        uint256 room1
    ) external returns (uint256 paid0, uint256 paid1) {
        if (msg.sender != address(this)) revert OnlySelf();
        PoolId pool = key.toId();
        bytes32 pk = _posKey(pool, owner, params.tickLower, params.tickUpper, params.salt);
        _updateStream(pool);
        LpPosition storage p = lpPosition[pk];
        // `owed` holds what was settled at the last add or exit; what vested since comes on top
        uint256 old0 = p.owed0;
        uint256 old1 = p.owed1;
        // what the position is owed now, not written yet: most of it is paid right away
        (uint256 o0, uint256 o1) = _accrue(pool, p);
        if (params.liquidityDelta < 0) _shrinkWeight(pool, p, owner, params);
        // the position leaves (or collects) within `donateInterval` of an add
        if (_jitReadyBlock(pk) != 0) {
            // a JIT exit gives back what vested since the last add; rewards earned before it
            // (an LP topping up a long-held position) are still paid
            if (o0 != old0 || o1 != old1) {
                _addLpReward(pool, o0 - old0, o1 - old1);
                emit LpRewardForfeited(pool, pk, o0 - old0, o1 - old1);
            }
            (o0, o1) = (old0, old1);
        }
        paid0 = _payOne(key.currency0, pool, o0, room0);
        paid1 = _payOne(key.currency1, pool, o1, room1);
        _storeOwed(p, o0 - paid0, o1 - paid1);
        // the last position with weight left: what is still vesting would wait for the next
        // one, a bot's dust position could take it all, so it goes to the treasury
        if (totalWeight[pool] == 0) {
            LpStream storage st = lpStream[pool];
            _flushOne(key.currency0, pool, st.pending0);
            _flushOne(key.currency1, pool, st.pending1);
            st.pending0 = 0;
            st.pending1 = 0;
        }
        if (paid0 != 0 || paid1 != 0) {
            emit LpRewardPaid(pool, pk, owner, params.salt, paid0, paid1);
        }
    }

    /// @dev moves `amount` of a pool's unvested LP rewards to the treasury
    function _flushOne(Currency c, PoolId pool, uint256 amount) internal {
        if (amount == 0) return;
        treasuryOwed[c] += amount;
        totals[pool][c].toLps -= uint128(amount);
    }

    /// @dev the weight and the capital leave in proportion to the liquidity that left
    function _shrinkWeight(
        PoolId pool,
        LpPosition storage p,
        address owner,
        ModifyLiquidityParams calldata params
    ) internal {
        uint256 w = p.weight;
        uint256 c = p.capital;
        if (c == 0) return;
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

    /// @dev pays up to `owed` in one currency, as far as `_payable` allows and never more
    ///      than this pool's LP rewards in it (`toLps - lpPaid`): the hook's claims are shared
    ///      by all pools in a currency, a pool can't pay out another pool's money
    function _payOne(Currency c, PoolId pool, uint256 owed, uint256 room)
        internal
        returns (uint256 paid)
    {
        Totals storage t = totals[pool][c];
        uint256 left = t.toLps > t.lpPaid ? t.toLps - t.lpPaid : 0;
        paid = _payable(c, owed < left ? owed : left, room);
        if (paid == 0) return 0;
        poolManager.burn(address(this), c.toId(), paid);
        t.lpPaid = _add128(t.lpPaid, paid);
    }

    /// @dev what vests for one currency between `last` and now. Never reverts.
    function _vestOne(uint128 pending, uint64 last, uint64 end, uint256 w)
        internal
        view
        returns (uint256 v, uint64 nextEnd)
    {
        if (last >= end || pending == 0) return (0, end);
        uint256 nowTs = block.timestamp;
        // nobody to pay: the schedule waits instead of vesting into the void
        if (w == 0) return (0, uint64(end + (nowTs - last)));
        uint256 t = nowTs < end ? nowTs : end;
        v = uint256(pending) * (t - last) / (end - last);
        nextEnd = end;
    }

    /// @dev The new end is the amount-weighted average of the old end and now + LP_STREAM, so
    ///      dust can't stretch a stream that is about to finish; but never sooner than now +
    ///      LP_STREAM_MIN, so a penalty added to a large stream that ends soon still vests over
    ///      at least 12 h (a bot can't win its own penalty back by bringing capital for an hour).
    ///      Never reverts: the remaining time is never above LP_STREAM.
    function _extendEnd(uint256 pending, uint256 added, uint64 end) internal view returns (uint64) {
        uint256 nowTs = block.timestamp;
        if (end <= nowTs || pending == 0) return uint64(nowTs + LP_STREAM);
        uint256 rem = end - nowTs;
        if (rem >= LP_STREAM) return end;
        uint256 e = rem + FullMath.mulDiv(added, LP_STREAM - rem, pending + added);
        if (e < LP_STREAM_MIN) e = LP_STREAM_MIN;
        return uint64(nowTs + e);
    }

    /// @dev vests the stream up to now into the reward-per-weight accumulators. An idle stream
    ///      (nothing left to vest) is not written at all. Never reverts.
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

    /// @dev adds LP rewards to the stream, extending only the affected currency end timestamp
    ///      proportionally by amount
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

    /// @dev moves what vested for `p` since its last snapshot into `p.owed`
    function _settle(PoolId pool, LpPosition storage p) internal {
        (uint256 o0, uint256 o1) = _accrue(pool, p);
        _storeOwed(p, o0, o1);
    }

    /// @dev `p`'s owed amounts including what vested since its last snapshot, and the
    ///      snapshot moved to now; the owed amounts are returned, not written. Never reverts:
    ///      w < 2^128 keeps every mulDiv below 2^256.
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

    /// @dev writes `p`'s owed amounts (saturating at uint128), only the ones that changed
    function _storeOwed(LpPosition storage p, uint256 o0, uint256 o1) internal {
        uint128 n0 = o0 > type(uint128).max ? type(uint128).max : uint128(o0);
        uint128 n1 = o1 > type(uint128).max ? type(uint128).max : uint128(o1);
        if (p.owed0 != n0) p.owed0 = n0;
        if (p.owed1 != n1) p.owed1 = n1;
    }

    /// @dev never more than the hook holds, nor than the caller delta can take
    function _payable(Currency c, uint256 owed, uint256 room) internal view returns (uint256 amount) {
        if (owed == 0) return 0;
        amount = owed < room ? owed : room;
        uint256 held = poolManager.balanceOf(address(this), c.toId());
        if (amount > held) amount = held;
        amount = _cap128(amount);
    }

    /// @dev `x`, at most int128's max: what one take or return delta can carry
    function _cap128(uint256 x) internal pure returns (uint256) {
        return x > MAX_INT128 ? MAX_INT128 : x;
    }

    function _add128(uint128 a, uint256 b) internal pure returns (uint128) {
        uint256 sum = uint256(a) + b;
        return sum > type(uint128).max ? type(uint128).max : uint128(sum);
    }

    // ---------------------------------------------------------------- swap callbacks

    /// @dev records the price before this swap (for the module) and, for the guard block's
    ///      first swap, its open price (for the guard) and the previous guard block's open
    ///      price if the pool traded in that block
    /// @dev a pool must hold native ETH (always currency0) or one of the quote tokens
    function _beforeInitialize(address, PoolKey calldata key, uint160)
        internal
        view
        override
        returns (bytes4)
    {
        if (
            !key.currency0.isAddressZero() && !isQuoteToken[key.currency0]
                && !isQuoteToken[key.currency1]
        ) revert PoolNotAllowed();
        return this.beforeInitialize.selector;
    }

    function _beforeSwap(address, PoolKey calldata key, SwapParams calldata, bytes calldata)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId pool = key.toId();
        (uint160 sqrtPrice,,,) = poolManager.getSlot0(pool);
        assembly ("memory-safe") {
            tstore(PRICE_SLOT, sqrtPrice)
        }
        uint256 blk = TrapBlock.number(arbSys);
        // A quote simulated with eth_call on the latest block runs with that block's number,
        // but a real transaction always lands in a later block. No real transaction has
        // tx.origin 0, so a call from address 0 is priced as the next block's.
        if (tx.origin == address(0)) blk++;
        // the guard's block: `guardBlocks` chain blocks (1 on Ethereum)
        blk /= guardBlocks;
        BlockOpen storage bo = blockOpen[pool];
        if (bo.blockNumber != uint96(blk) || bo.sqrtPriceX96 == 0) {
            uint160 prev = uint256(bo.blockNumber) + 1 == blk ? bo.sqrtPriceX96 : 0;
            if (prevBlockOpen[pool] != prev) prevBlockOpen[pool] = prev;
            bo.sqrtPriceX96 = sqrtPrice;
            bo.blockNumber = uint96(blk);
        }
        return (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
    }

    function _afterSwap(
        address sender,
        PoolKey calldata key,
        SwapParams calldata params,
        BalanceDelta delta,
        bytes calldata hookData
    ) internal override returns (bytes4, int128) {
        PoolId pool = key.toId();
        Charge memory c;
        (c.verdict, c.gainPips) =
            _inspect(sender, key, pool, params.zeroForOne, delta, hookData);

        // fee in the unspecified currency: the output for exact in, the input for exact out
        bool exactIn = params.amountSpecified < 0;
        c.feeIn1 = exactIn == params.zeroForOne;
        (int128 specified, int128 unspecified) =
            c.feeIn1 ? (delta.amount0(), delta.amount1()) : (delta.amount1(), delta.amount0());
        uint256 gross = SignedMath.abs(int256(unspecified));
        _price(c, pool, gross, _guard(c, pool, SignedMath.abs(int256(specified)), gross, exactIn), exactIn);

        uint256 fee = c.base + c.guard + c.fine;
        if (fee != 0) _collect(key, pool, c, fee);
        return (this.afterSwap.selector, int128(int256(fee)));
    }

    // ---------------------------------------------------------------- internals

    /// @dev The guard: the swap's target at the block-open price and, if the pool traded in the
    ///      block before, at that block's open price too (a back leg one block later gives back
    ///      its gain as well); the tighter target wins: a lower ceiling on an exact input's
    ///      output, a higher floor on an exact output's input. Sets the give-back, whether the
    ///      previous block set it, and the give-back against the swap's own block alone (the
    ///      fine without a verdict counts only that). Returns the swap's value.
    function _guard(Charge memory c, PoolId pool, uint256 amount, uint256 gross, bool exactIn)
        internal
        view
        returns (uint256)
    {
        uint256 tSame = TrapGuard.target(amount, blockOpen[pool].sqrtPriceX96, c.feeIn1, exactIn);
        uint256 t = tSame;
        uint160 prev = prevBlockOpen[pool];
        if (prev != 0) {
            uint256 tp = TrapGuard.target(amount, prev, c.feeIn1, exactIn);
            if (exactIn ? tp < t : tp > t) (t, c.nextBlock) = (tp, true);
        }
        c.guard = TrapGuard.excess(gross, t, exactIn);
        c.sameBlockGuard = TrapGuard.excess(gross, tSame, exactIn);
        return gross < t ? gross : t;
    }

    /// @dev Calls the module read-only (STATICCALL) with exactly `moduleGas`. Anything but a
    ///      clean answer is treated as "not a bot", and nothing is recorded then.
    function _inspect(
        address sender,
        PoolKey calldata key,
        PoolId pool,
        bool zeroForOne,
        BalanceDelta delta,
        bytes calldata hookData
    ) internal returns (ILFTrapModule.Verdict verdict, uint256 gainPips) {
        bytes memory data = abi.encodeCall(
            ILFTrapModule.inspect, (_swapInfo(sender, key, pool, zeroForOne, delta, hookData))
        );

        address target = address(module);
        uint256 g = moduleGas;
        // a call gets at most 63/64 of the gas left: make sure that's the full budget plus post-call reserve
        if (gasleft() < g * 64 / 63 + CALL_OVERHEAD) revert NotEnoughGas();
        bool ok;
        // verdict, victim, gainPips, record, recipient, legKey, legAmount
        uint256[7] memory w;
        assembly ("memory-safe") {
            ok := staticcall(g, target, add(data, 0x20), mload(data), 0, 0)
            if iszero(eq(returndatasize(), ANSWER_SIZE)) { ok := 0 }
            if ok { returndatacopy(w, 0, ANSWER_SIZE) }
        }
        uint256 v = w[0];
        uint256 r = w[1];
        if (
            !ok || v > uint256(type(ILFTrapModule.Verdict).max) || r >> 160 != 0
                || w[4] >> 160 != 0
        ) {
            emit ModuleFailed(pool);
            return (ILFTrapModule.Verdict.None, 0);
        }
        _remember(
            pool,
            ILFTrapModule.Update({
                record: w[3],
                recipient: address(uint160(w[4])),
                legKey: bytes32(w[5]),
                legAmount: w[6]
            })
        );
        verdict = ILFTrapModule.Verdict(v);
        gainPips = w[2];
    }

    /// @dev writes what the module asked to remember: the swap record and the tx leg counter
    function _remember(PoolId pool, ILFTrapModule.Update memory u) internal {
        if (u.record != 0) {
            uint256 h = head[pool];
            _records[pool][h] = u.record;
            if (u.recipient != address(0)) _recipients[pool][h] = u.recipient;
            head[pool] = (h + 1) % TRAP_RING;
        }
        if (u.legKey != bytes32(0) && u.legAmount != 0) {
            bytes32 slot = _legSlot(u.legKey);
            uint256 add_ = u.legAmount;
            assembly ("memory-safe") {
                let cur := tload(slot)
                let sum := add(cur, add_)
                if lt(sum, cur) { sum := not(0) }
                tstore(slot, sum)
            }
        }
    }

    function _legSlot(bytes32 legKey) internal pure returns (bytes32) {
        return keccak256(abi.encode(LEG_NAMESPACE, legKey));
    }

    function _swapInfo(
        address sender,
        PoolKey calldata key,
        PoolId pool,
        bool zeroForOne,
        BalanceDelta delta,
        bytes calldata hookData
    ) internal view returns (ILFTrapModule.SwapInfo memory info) {
        uint160 priceBefore;
        assembly ("memory-safe") {
            priceBefore := tload(PRICE_SLOT)
        }
        (uint160 priceAfter,,,) = poolManager.getSlot0(pool);
        (int128 a0, int128 a1) = (delta.amount0(), delta.amount1());
        info = ILFTrapModule.SwapInfo({
            sender: sender,
            origin: tx.origin,
            key: key,
            zeroForOne: zeroForOne,
            sqrtPriceBefore: priceBefore,
            sqrtPriceAfter: priceAfter,
            amountIn: uint128(SignedMath.abs(int256(zeroForOne ? a0 : a1))),
            amountOut: uint128(SignedMath.abs(int256(zeroForOne ? a1 : a0))),
            hookData: hookData
        });
    }

    /// @dev Base fee, then the give-back and the fine on top, then the split. The base fee is
    ///      on the swap's unspecified amount (`gross`). The module estimate and the fine are on
    ///      `value`, the smaller of that and the same swap at the block-open price, so a
    ///      windfall doesn't inflate them. Amounts are bounded so the swap can always pay
    ///      them: an exact input never more than its output, an exact output never past
    ///      int128 (its router then reverts on its own limit).
    function _price(Charge memory c, PoolId pool, uint256 gross, uint256 value, bool exactIn)
        internal
        view
    {
        c.base = gross * baseFeePips(pool) / PIPS;
        // give-back: the guard's measure, or the module's estimate for a sandwich it caught
        uint256 giveBack = c.guard;
        if (_isSandwich(c.verdict)) {
            uint256 g = c.gainPips < MAX_GAIN_PIPS ? c.gainPips : MAX_GAIN_PIPS;
            uint256 est = value * g / PIPS;
            if (est > giveBack) giveBack = est;
        }
        // fine on top: as much again (1%..6%), at least 1% with any verdict. A reversal one
        // block later that the module didn't call MEV (mostly honest traders after a move) is
        // fined only on what it gained within its own block: a trade in the block before must
        // not switch off the fine of a same-block sandwich
        bool forgiven = c.nextBlock && c.verdict == ILFTrapModule.Verdict.None;
        uint256 fineBase = forgiven ? c.sameBlockGuard : giveBack;
        uint256 extra;
        if (fineBase > value * GUARD_FINE_FROM_PIPS / PIPS) {
            uint256 maxFine = value * MAX_FINE_PIPS / PIPS;
            extra = fineBase < maxFine ? fineBase : maxFine;
            forgiven = false;
        }
        if (c.verdict != ILFTrapModule.Verdict.None) {
            uint256 minFine = value * MIN_FINE_PIPS / PIPS;
            if (extra < minFine) extra = minFine;
        }
        // reported as: guard (measured) + fine (everything else)
        c.fine = giveBack - c.guard + extra;

        uint256 room = exactIn ? gross : (gross < MAX_INT128 ? MAX_INT128 - gross : 0);
        if (c.base > room) c.base = room;
        room -= c.base;
        if (c.guard >= room) {
            c.guard = room;
            c.fine = 0;
        } else if (c.fine > room - c.guard) {
            c.fine = room - c.guard;
        }

        uint256 penalty = c.guard + c.fine;
        if (penalty == 0) return;
        if (_isSandwich(c.verdict)) {
            c.lpShare = penalty * LP_BPS / BPS;
        } else {
            // a forgiven reversal's give-back goes mostly to the treasury: with 65% in the LP
            // stream a bot that also holds liquidity could win it back at 1-4% of the pool's
            // capital, with 35% it needs 30-90% for ordinary victims
            c.lpShare = penalty * (forgiven ? LP_BPS_NEXT_BLOCK : LP_BPS_NO_VICTIM) / BPS;
        }
        c.lpShare = _lpPart(pool, c.lpShare);
        c.treasuryShare = penalty - c.lpShare;
    }

    /// @dev The hook is credited `fee` once afterSwap returns; minting claims here makes it owe
    ///      the same, so it nets out by the end of the unlock.
    function _collect(PoolKey calldata key, PoolId pool, Charge memory c, uint256 fee) internal {
        Currency cur = c.feeIn1 ? key.currency1 : key.currency0;
        poolManager.mint(address(this), cur.toId(), fee);
        uint256 owed = treasuryOwed[cur] + c.base + c.treasuryShare;
        treasuryOwed[cur] = owed;
        if (c.lpShare != 0) {
            if (c.feeIn1) _addLpReward(pool, 0, c.lpShare);
            else _addLpReward(pool, c.lpShare, 0);
        }
        if (c.guard + c.fine != 0) _recordPenalty(pool, cur, c);

        if (
            block.timestamp >= autoWithdrawRetryAt[cur] && !_midSettlement(cur)
                && _worthWithdrawing(cur, owed)
        ) {
            try this.autoWithdraw{gas: AUTO_WITHDRAW_GAS}(cur) {}
            catch {
                uint256 at = block.timestamp + AUTO_WITHDRAW_COOLDOWN;
                autoWithdrawRetryAt[cur] = at;
                emit AutoWithdrawFailed(cur, at);
            }
        }
    }

    function _isSandwich(ILFTrapModule.Verdict v) internal pure returns (bool) {
        return v == ILFTrapModule.Verdict.MevVictim || v == ILFTrapModule.Verdict.MevVictimToLp;
    }

    /// @dev public statistics: counts, running totals, and the event with the full split
    function _recordPenalty(PoolId pool, Currency cur, Charge memory c) internal {
        PoolStats storage ps = poolStats[pool];
        unchecked {
            if (_isSandwich(c.verdict)) {
                ps.sandwiches++;
            } else if (c.verdict == ILFTrapModule.Verdict.Mev) {
                ps.otherMev++;
            } else {
                ps.guardOnly++;
            }
        }
        Totals storage t = totals[pool][cur];
        t.guard = _add128(t.guard, c.guard);
        t.fines = _add128(t.fines, c.fine);
        t.toLps = _add128(t.toLps, c.lpShare);
        t.toTreasury = _add128(t.toTreasury, c.treasuryShare);
        emit Penalty(
            pool,
            tx.origin,
            c.verdict,
            cur,
            c.guard,
            c.fine,
            c.lpShare,
            c.treasuryShare
        );
    }

    /// @dev Someone synced the ERC-20 `c` and hasn't settled yet: a take now would lower the
    ///      manager's balance of `c`, and that payer would be credited less by exactly the
    ///      amount taken. Native ETH settles by msg.value, not by balance, and the synced
    ///      currency reads address(0) whenever nothing is synced, so it is never skipped.
    function _midSettlement(Currency c) internal view returns (bool) {
        return !c.isAddressZero()
            && Currency.unwrap(poolManager.getSyncedCurrency()) == Currency.unwrap(c);
    }

    /// @dev Low-level read with a gas cap: anything but a fresh, positive, well-formed answer
    ///      means "not now", it never reverts the swap. The words are read raw: `abi.decode`
    ///      reverted (and with it the swap) on a roundId wider than uint80, which let a feed
    ///      block chosen users. Only 160 bytes are ever copied, whatever the feed returns.
    function _worthWithdrawing(Currency c, uint256 owed) internal view returns (bool) {
        UsdFeed memory f = usdFeed[c];
        if (f.feed == address(0) || owed == 0 || block.timestamp < f.activeFrom) return false;
        address feed = f.feed;
        bytes4 sel = IAggregatorV3.latestRoundData.selector;
        uint256 g = FEED_GAS;
        bool ok;
        int256 answer;
        uint256 updatedAt;
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, sel)
            ok := staticcall(g, feed, p, 4, p, 0xa0)
            if lt(returndatasize(), 0xa0) { ok := 0 }
            if ok {
                answer := mload(add(p, 0x20))
                updatedAt := mload(add(p, 0x60))
            }
        }
        if (!ok) return false;
        if (
            answer <= 0 || uint256(answer) > type(uint128).max || updatedAt == 0
                || updatedAt > block.timestamp
        ) {
            return false;
        }
        if (block.timestamp - updatedAt > f.maxAge) return false;
        return FullMath.mulDiv(_cap128(owed), uint256(answer), 10 ** uint256(f.exp)) >= AUTO_WITHDRAW_USD;
    }
}
