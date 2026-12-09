// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {FullMath} from "v4-core/libraries/FullMath.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";

import {
    ILFTrapModule,
    ILFTrapState,
    TRAP_RING,
    TRAP_MAX_GAIN_PIPS
} from "./interfaces/ILFTrapModule.sol";
import {ILFBotRegistry} from "./interfaces/ILFBotRegistry.sol";
import {IAggregatorV3} from "./interfaces/IChainlink.sol";
import {TrapBlock} from "./libraries/TrapBlock.sol";

/// @title LFTrapModule
/// @notice Bot detection for LFTrapHook. The hook calls `inspect` on every swap with
///         STATICCALL and a gas cap; this contract only reads and says whether the swapper is
///         a MEV bot. The last swaps of each pool and the per-tx leg counters live in the hook
///         (ILFTrapState): `inspect` reads them there and returns what the hook should
///         remember about this swap.
///
/// Signals, in this order:
///   1. Bot list (LFBotRegistry, kept apart from the module). Address (tx.origin,
///      else the swap sender) -> type. A trading bot (MM, DCA, solver) gets no verdict (the
///      hook's block-open guard still holds it, like everyone, to the block-open price).
///      A MEV bot always is, unless the registry marks the account protected (routers,
///      aggregators, PositionManager). A bundler is a 4337 tx.origin: it's never treated as a sandwicher
///      itself; its swaps name no victim without a recipient in hookData.
///   2. Sandwich back leg (single-wallet within `window` blocks, AND multi-wallet EOA_1/EOA_2
///      burst sandwiches within `multiWalletGap` blocks). Requires meaningful price impact on
///      both legs (`MIN_SANDWICH_SQRT_PPM`) to avoid false positives on small retail trades,
///      ignores dust swaps (`< MIN_RECORD_SQRT_PPM`) so the 16-slot ring buffer cannot be wiped
///      with 1-wei spam, and selects the highest-impact victim swap between the legs so an
///      attacker cannot shrink the gain estimate with a dust swap. A victim must itself move
///      the price by `MIN_VICTIM_SQRT_PPM`: a trade that small can't pay for a sandwich, and a
///      tiny swap must not turn someone else's round trip into a "sandwich". The multi-wallet
///      phase also needs the back leg to unwind the front leg: its input must be what the
///      front leg got out, less at most `AMOUNT_MATCH_BPS`. A stranger who simply trades the
///      other way after two buys is not a sandwicher (and a bot that doesn't unwind exactly
///      isn't caught by this phase either).
///   3. Cycle in one tx / unlock: detects both unsettled PoolManager currency deltas (on
///      `sender` or `origin`, catching legs through hookless v4 pools) AND reverse currency
///      legs recorded in transient storage within the same transaction (catching multi-router
///      splits and flash-loan settled cycles across separate `unlock` calls). The earlier leg
///      must have produced at least half of what this leg spends, so a 1-wei swap earlier in a
///      batch can't make the next user's swap look like a cycle.
///   4. Chainlink: the pool price before the swap is off the feeds' price by at least the
///      pool's threshold, the swap moves it back with non-dust impact, using overflow-safe
///      `sqrtPriceX96` math across the full v4 tick range.
///
/// Penalties are the hook's job (LFTrapHook, docs/h-trap/DESIGN.md). The module
/// only says what a swap is and, for a sandwich, estimates its gain (`gainPips`: the victim's
/// price move), which the hook takes back when its own block-open guard can't see it.
contract LFTrapModule is ILFTrapModule, Ownable2Step {
    using PoolIdLibrary for PoolKey;

    struct FeedConfig {
        address feed0;
        /// @dev powers of ten for the raw price, capped at MAX_FEED_EXP
        uint8 exp0;
        uint8 exp1;
        uint16 thresholdBps;
        uint32 maxAge;
        address feed1;
        /// @dev the signal counts from this time on (FEEDS_DELAY after `setFeeds`)
        uint40 activeFrom;
    }

    /// @notice non-dust swaps kept per pool (stored by the hook)
    uint256 public constant RING = TRAP_RING;
    uint256 public constant MAX_WINDOW = 10_000;
    /// @notice below the feeds' own deviation thresholds a pool is legitimately off them: a
    ///         lower threshold fines ordinary swaps (docs/h-trap/sim/oracle_fp.py)
    uint16 public constant MIN_THRESHOLD_BPS = 200; // 2%
    uint16 public constant MAX_THRESHOLD_BPS = 2_000; // 20%
    /// @notice max decimal + feed exponent spread so `10 ** exp` and `uint8` never overflow
    uint256 public constant MAX_FEED_EXP = 36;
    /// @notice after the sequencer comes back, prices are ignored this long
    uint256 public constant SEQUENCER_GRACE = 1 hours;
    /// @notice new or changed Chainlink settings count this long after `setFeeds`; turning the
    ///         signal off counts right away
    uint256 public constant FEEDS_DELAY = 48 hours;
    /// @notice paused verdicts come back this long after `resumeVerdicts`
    uint256 public constant RESUME_DELAY = 48 hours;

    /// @notice swaps moving sqrtPrice by less than 1 ppm (~0.02 bps price) are ignored by `_record`
    uint256 public constant MIN_RECORD_SQRT_PPM = 1;
    /// @notice min sqrtPrice impact (~10 bps price move) required on front and back sandwich legs
    uint256 public constant MIN_SANDWICH_SQRT_PPM = 500;
    /// @notice min sqrtPrice impact (~5 bps price move) of a swap to count as a sandwich victim
    uint256 public constant MIN_VICTIM_SQRT_PPM = 250;
    /// @notice multi-wallet phase: the back leg may spend up to this much less than the front
    ///         leg got out (the hook's base fee on the front output, 0-0.2%; a front leg
    ///         that was itself fined pays more and may not match, but it is charged anyway)
    uint256 public constant AMOUNT_MATCH_BPS = 110;
    /// @notice gas for one Chainlink read, so a broken feed can't eat the whole module budget
    uint256 public constant FEED_GAS = 60_000;
    /// @notice min sqrtPrice impact (~1 bps price move) to treat a peg-restoring swap as oracle arb
    uint256 public constant MIN_ORACLE_IMPACT_SQRT_PPM = 50;
    /// @notice max block gap for wallet-agnostic (EOA_1 != EOA_2) burst sandwich detection
    uint256 public constant MULTI_WALLET_L1_GAP = 1;
    uint256 public constant MULTI_WALLET_L2_GAP = 10;

    uint256 internal constant BPS = 10_000;
    uint256 internal constant PPM = 1_000_000;
    uint256 internal constant Q192 = 1 << 192;
    bytes32 internal constant TX_LEG_TAG = keccak256("lf.h-trap.txLeg");
    /// @dev "no ring index"
    uint256 internal constant NONE = type(uint256).max;

    // record layout (256 bits):
    //   origin (160) | block (40) << 160 | zeroForOne (1) << 200 | hasRecipient (1) << 201
    //   | exemptFront (1) << 202 | impactPpm (29) << 203 | amountOut (24, float) << 232
    // amountOut is a 7-bit exponent + 17-bit mantissa, relative error < 2^-16.
    uint256 internal constant BLOCK_SHIFT = 160;
    uint256 internal constant BLOCK_MASK = (1 << 40) - 1;
    uint256 internal constant DIR_BIT = 1 << 200;
    uint256 internal constant RECIPIENT_BIT = 1 << 201;
    uint256 internal constant EXEMPT_FRONT_BIT = 1 << 202;
    uint256 internal constant IMPACT_SHIFT = 203;
    uint256 internal constant IMPACT_MAX = (1 << 29) - 1;
    uint256 internal constant AMOUNT_SHIFT = 232;
    uint256 internal constant MANTISSA_BITS = 17;
    uint256 internal constant MANTISSA_MASK = (1 << 17) - 1;

    IPoolManager public immutable poolManager;
    ILFBotRegistry public immutable registry;
    /// @notice ArbSys precompile, address(0) on non-Arbitrum chains
    address public immutable arbSys;
    /// @notice Chainlink L2 Sequencer Uptime Feed, address(0) where there isn't one
    address public immutable sequencerFeed;
    /// @notice how many blocks back a sandwich is looked for
    uint256 public immutable window;

    /// @notice the only caller of `inspect`, set once
    address public hook;
    mapping(PoolId => FeedConfig) public feeds;
    /// @notice emergency brake: while paused the module gives no verdicts (the hook's guard
    ///         and base fee still apply); the swap history is still recorded
    bool public verdictsPaused;
    /// @notice when paused verdicts come back, 0: not scheduled
    uint64 public verdictsResumeAt;

    event HookBound(address indexed hook);
    event FeedsSet(
        PoolId indexed pool,
        address feed0,
        address feed1,
        uint16 thresholdBps,
        uint32 maxAge,
        uint256 activeFrom
    );
    event VerdictsPaused();
    event VerdictsResumeScheduled(uint256 resumeAt);

    error NotHook();
    error HookAlreadyBound();
    error InvalidAddress();
    error InvalidWindow();
    error InvalidThreshold();
    error InvalidMaxAge();
    error InvalidDecimals();
    error NotPaused();

    constructor(
        IPoolManager _poolManager,
        ILFBotRegistry _registry,
        address _owner,
        address _arbSys,
        address _sequencerFeed,
        uint256 _window
    ) Ownable(_owner) {
        if (address(_poolManager).code.length == 0 || address(_registry).code.length == 0) {
            revert InvalidAddress();
        }
        if (_window == 0 || _window > MAX_WINDOW) revert InvalidWindow();
        poolManager = _poolManager;
        registry = _registry;
        arbSys = _arbSys;
        sequencerFeed = _sequencerFeed;
        window = _window;
    }

    // ---------------------------------------------------------------- admin

    /// @notice the hook's address depends on this contract's address, so it's set afterwards,
    ///         once. Until then `inspect` reverts and the hook charges the base fee.
    function bindHook(address _hook) external onlyOwner {
        if (hook != address(0)) revert HookAlreadyBound();
        if (_hook == address(0)) revert InvalidAddress();
        hook = _hook;
        emit HookBound(_hook);
    }

    /// @notice Chainlink USD feeds for both currencies of a pool. Both zero turns it off.
    function setFeeds(
        PoolKey calldata key,
        address feed0,
        address feed1,
        uint16 thresholdBps,
        uint32 maxAge
    ) public onlyOwner {
        PoolId id = key.toId();
        if (feed0 == address(0) && feed1 == address(0)) {
            delete feeds[id];
            emit FeedsSet(id, address(0), address(0), 0, 0, block.timestamp);
            return;
        }
        if (feed0 == address(0) || feed1 == address(0)) revert InvalidAddress();
        if (thresholdBps < MIN_THRESHOLD_BPS || thresholdBps > MAX_THRESHOLD_BPS) {
            revert InvalidThreshold();
        }
        if (maxAge == 0) revert InvalidMaxAge();

        // raw price of token0 in token1 = a0 * 10^(f1 + d1) / (a1 * 10^(f0 + d0))
        uint256 e0 = uint256(IAggregatorV3(feed0).decimals()) + _decimals(key.currency0);
        uint256 e1 = uint256(IAggregatorV3(feed1).decimals()) + _decimals(key.currency1);
        uint256 common = e0 < e1 ? e0 : e1;
        uint256 diff0 = e0 - common;
        uint256 diff1 = e1 - common;
        if (diff0 > MAX_FEED_EXP || diff1 > MAX_FEED_EXP) revert InvalidDecimals();

        // the signal fines swaps: every new setting is announced FEEDS_DELAY ahead (until then
        // the pool has no Chainlink signal)
        uint256 activeFrom = block.timestamp + FEEDS_DELAY;
        feeds[id] = FeedConfig({
            feed0: feed0,
            exp0: uint8(diff0),
            exp1: uint8(diff1),
            thresholdBps: thresholdBps,
            maxAge: maxAge,
            feed1: feed1,
            activeFrom: uint40(activeFrom)
        });
        emit FeedsSet(id, feed0, feed1, thresholdBps, maxAge, activeFrom);
    }

    /// @notice emergency brake for wrong verdicts, counts right away
    function pauseVerdicts() external onlyOwner {
        verdictsPaused = true;
        verdictsResumeAt = 0;
        emit VerdictsPaused();
    }

    /// @notice paused verdicts come back RESUME_DELAY from now
    function resumeVerdicts() external onlyOwner {
        if (!verdictsPaused) revert NotPaused();
        uint256 at = block.timestamp + RESUME_DELAY;
        verdictsResumeAt = uint64(at);
        emit VerdictsResumeScheduled(at);
    }

    /// @notice the module gives verdicts now
    function verdictsOn() public view returns (bool) {
        if (!verdictsPaused) return true;
        uint256 at = verdictsResumeAt;
        return at != 0 && block.timestamp >= at;
    }

    // ---------------------------------------------------------------- hook entry

    function inspect(SwapInfo calldata s)
        external
        view
        returns (Verdict verdict, address victim, uint256 gainPips, Update memory update)
    {
        if (msg.sender != hook) revert NotHook();
        uint256 blk = TrapBlock.number(arbSys);
        uint256 impact = _impactPpm(s.sqrtPriceBefore, s.sqrtPriceAfter);

        ILFBotRegistry.BotType originType = registry.botType(s.origin);
        ILFBotRegistry.BotType t =
            originType != ILFBotRegistry.BotType.None ? originType : registry.botType(s.sender);
        // a protected account (router, aggregator, PositionManager) is never a bot, even if
        // listed: listing the Universal Router would fine everyone who swaps through it
        if (
            t == ILFBotRegistry.BotType.Mev
                && _isProtected(originType != ILFBotRegistry.BotType.None ? s.origin : s.sender)
        ) {
            t = ILFBotRegistry.BotType.None;
        }
        // A bundler's tx.origin is shared by unrelated users, but the contract that called the
        // PoolManager is the user's own: a bot contract listed as Mev stays a bot when it sends
        // its swap as a UserOperation through a public bundler
        if (
            originType == ILFBotRegistry.BotType.Bundler
                && registry.botType(s.sender) == ILFBotRegistry.BotType.Mev && !_isProtected(s.sender)
        ) {
            t = ILFBotRegistry.BotType.Mev;
        }

        if (t != ILFBotRegistry.BotType.Trading) {
            (verdict, victim, gainPips) = _classify(s, blk, impact, originType, t);
            update.legKey = _legKey(s, originType);
            if (update.legKey != bytes32(0)) update.legAmount = s.amountOut;
        }
        if (verdict != Verdict.None && !verdictsOn()) {
            (verdict, victim, gainPips) = (Verdict.None, address(0), 0);
        }
        (update.record, update.recipient) = _record(
            s,
            blk,
            impact,
            originType == ILFBotRegistry.BotType.Bundler
                || t == ILFBotRegistry.BotType.Trading
        );
    }

    /// @dev read raw: a registry without `isProtected` (an older one reused) answers false
    ///      instead of reverting the whole module
    function _isProtected(address account) internal view returns (bool) {
        (bool ok, bytes memory ret) = address(registry).staticcall(
            abi.encodeCall(ILFBotRegistry.isProtected, (account))
        );
        return ok && ret.length == 32 && abi.decode(ret, (bool));
    }

    /// @dev sandwich first (with its estimated gain), else cycle / oracle arb / listed bot
    function _classify(
        SwapInfo calldata s,
        uint256 blk,
        uint256 impact,
        ILFBotRegistry.BotType originType,
        ILFBotRegistry.BotType t
    ) internal view returns (Verdict verdict, address victim, uint256 gainPips) {
        PoolId id = s.key.toId();
        // a bundler's tx.origin is shared by unrelated users
        if (originType != ILFBotRegistry.BotType.Bundler) {
            (verdict, victim, gainPips) =
                _sandwich(id, s.origin, s.zeroForOne, blk, impact, s.amountIn);
        }
        if (
            verdict == Verdict.None
                && (t == ILFBotRegistry.BotType.Mev || _cyclic(s, originType)
                    || _oracleArb(id, s, impact))
        ) {
            verdict = Verdict.Mev;
        }
    }

    /// @dev A sandwich's back leg earns about the victim's own price move on what it sells
    ///      (measured: 2.2% gain at a 2.0% move, 5.9% at 5.7%, 17.5% at 17.3%; price move ~= 2x
    ///      the sqrtPrice move). In one block the hook's guard measures that gain exactly; when
    ///      the back leg comes a block or more later the guard can't see it, and this estimate
    ///      is what the hook takes back instead (then the fine on top, as for the guard).
    function _sandwichGain(uint256 victimImpactPpm) internal pure returns (uint256 pips) {
        pips = victimImpactPpm * 2;
        if (pips > TRAP_MAX_GAIN_PIPS) pips = TRAP_MAX_GAIN_PIPS;
    }

    // ---------------------------------------------------------------- hook state

    function _state() internal view returns (ILFTrapState) {
        return ILFTrapState(hook);
    }

    /// @dev a pool's ring as the module sees it: each record is read from the hook at most once
    struct Ring {
        PoolId id;
        uint256 h;
        uint256 loaded;
        uint256[TRAP_RING] recs;
    }

    function _at(Ring memory r, uint256 idx) internal view returns (uint256) {
        uint256 bit = 1 << idx;
        if (r.loaded & bit == 0) {
            r.recs[idx] = _state().record(r.id, idx);
            r.loaded |= bit;
        }
        return r.recs[idx];
    }

    // ---------------------------------------------------------------- signals

    /// @dev Phase 1: look for a front-leg by the same `origin` within `window` blocks and pick
    ///      the highest-impact victim swap after it.
    ///      Phase 2: look for a wallet-agnostic (EOA_1 != EOA_2) front-leg within the tight
    ///      burst window (`multiGap`) whose output the back leg spends, and pick the
    ///      highest-impact victim swap after it.
    ///      Each record is read from the hook at most once (`_at`): reread on every visit
    ///      (~3k gas a read) the multi-wallet phase, which rescans the newer records for every
    ///      front candidate, ran out of the 300k budget with 15 matching candidates, and an
    ///      out-of-gas module means the base fee.
    function _sandwich(
        PoolId id,
        address origin,
        bool zeroForOne,
        uint256 blk,
        uint256 backImpact,
        uint256 backAmountIn
    ) internal view returns (Verdict, address, uint256 gainPips) {
        if (backImpact < MIN_SANDWICH_SQRT_PPM) return (Verdict.None, address(0), 0);
        Ring memory r;
        r.id = id;
        r.h = _state().head(id);
        uint256 idx = _sameOriginSandwich(r, origin, !zeroForOne, blk);
        if (idx == NONE) {
            idx = _multiWalletSandwich(r, origin, !zeroForOne, _minBlk(blk), backAmountIn);
        }
        if (idx == NONE) return (Verdict.None, address(0), 0);
        uint256 rec = _at(r, idx);
        (Verdict v, address victim) = _victim(id, idx, rec);
        return (v, victim, _sandwichGain(_impactOf(rec)));
    }

    /// @dev oldest block a multi-wallet front leg may be in
    function _minBlk(uint256 blk) internal view returns (uint256) {
        uint256 gap = arbSys == address(0)
            ? (window < MULTI_WALLET_L1_GAP ? window : MULTI_WALLET_L1_GAP)
            : (window < MULTI_WALLET_L2_GAP ? window : MULTI_WALLET_L2_GAP);
        return blk > gap ? blk - gap : 0;
    }

    /// @return bestIdx ring index of the victim, NONE if this isn't a same-origin sandwich
    function _sameOriginSandwich(Ring memory r, address origin, bool frontDir, uint256 blk)
        internal
        view
        returns (uint256 bestIdx)
    {
        bestIdx = NONE;
        uint256 bestRec;
        for (uint256 i = 1; i <= RING; i++) {
            uint256 idx = (r.h + RING - i) % RING;
            uint256 rec = _at(r, idx);
            if (rec == 0 || _blockOf(rec) + window < blk) break;
            if ((rec & DIR_BIT != 0) != frontDir) continue;

            if (address(uint160(rec)) == origin) {
                if (
                    bestIdx != NONE && (rec & EXEMPT_FRONT_BIT) == 0
                        && _impactOf(rec) >= MIN_SANDWICH_SQRT_PPM
                ) {
                    return bestIdx;
                }
            } else if (_isBetterVictim(rec, bestRec)) {
                bestIdx = idx;
                bestRec = rec;
            }
        }
        return NONE;
    }

    /// @dev The front leg is a recent high-impact swap in `frontDir` by another wallet whose
    ///      output the back leg now spends (within `AMOUNT_MATCH_BPS`). Without that
    ///      match a stranger trading the other way after two buys would be fined: the old
    ///      "earliest high-impact swap" rule fined ~5-15% of honest swaps in busy pools.
    /// @return ring index of the victim, NONE if none
    function _multiWalletSandwich(
        Ring memory r,
        address origin,
        bool frontDir,
        uint256 minBlk,
        uint256 backAmountIn
    ) internal view returns (uint256) {
        // newest first: every swap that could be the front leg, until one has a victim after it
        // (the victim's own swap often matches too: it bought about as much, a bit later)
        for (uint256 i = 2; i <= RING; i++) {
            uint256 rec = _at(r, (r.h + RING - i) % RING);
            if (rec == 0 || _blockOf(rec) < minBlk) break;
            if (!_couldBeFront(rec, frontDir, origin, backAmountIn)) continue;
            uint256 idx = _victimAfter(r, i, frontDir, origin, address(uint160(rec)));
            if (idx != NONE) return idx;
        }
        return NONE;
    }

    /// @dev another wallet's high-impact swap in `frontDir` whose output the back leg spends
    function _couldBeFront(uint256 rec, bool frontDir, address origin, uint256 backAmountIn)
        internal
        pure
        returns (bool)
    {
        if ((rec & DIR_BIT != 0) != frontDir || (rec & EXEMPT_FRONT_BIT) != 0) return false;
        if (address(uint160(rec)) == origin || _impactOf(rec) < MIN_SANDWICH_SQRT_PPM) {
            return false;
        }
        return _unwinds(backAmountIn, _amountOf(rec));
    }

    /// @dev the biggest swap in `frontDir` among the `frontStep - 1` newest records, by neither
    ///      the back leg's nor the front leg's wallet
    function _victimAfter(
        Ring memory r,
        uint256 frontStep,
        bool frontDir,
        address origin,
        address frontOrigin
    ) internal view returns (uint256 bestIdx) {
        bestIdx = NONE;
        uint256 bestRec;
        for (uint256 i = 1; i < frontStep; i++) {
            uint256 idx = (r.h + RING - i) % RING;
            uint256 rec = _at(r, idx);
            if ((rec & DIR_BIT != 0) != frontDir) continue;
            address o = address(uint160(rec));
            if (o == origin || o == frontOrigin) continue;
            if (_isBetterVictim(rec, bestRec)) {
                bestIdx = idx;
                bestRec = rec;
            }
        }
    }

    /// @dev a victim must move the price itself; the biggest one between the legs wins.
    ///      `bestRec` 0: no candidate yet (a stored record is never 0)
    function _isBetterVictim(uint256 rec, uint256 bestRec) internal pure returns (bool) {
        uint256 imp = _impactOf(rec);
        if (imp < MIN_VICTIM_SQRT_PPM) return false;
        return bestRec == 0 || imp > _impactOf(bestRec);
    }

    /// @dev The back leg spends what the front leg got, minus the hook fee on that output:
    ///      `frontOut * (1 - 1.1%) <= backIn <= frontOut * (1 + 0.01%)` (the 0.01% covers the
    ///      rounding of the packed amount). Kept narrow on purpose: a stranger only matches by
    ///      coincidence. A bot that sells a slightly different amount is not matched; this
    ///      phase only catches bots that unwind exactly.
    function _unwinds(uint256 backIn, uint256 frontOut) internal pure returns (bool) {
        if (frontOut == 0 || backIn > frontOut + frontOut / BPS) return false;
        return backIn * BPS >= frontOut * (BPS - AMOUNT_MATCH_BPS);
    }

    function _victim(PoolId id, uint256 idx, uint256 rec) internal view returns (Verdict, address) {
        address vo = address(uint160(rec));
        ILFBotRegistry.BotType vt = registry.botType(vo);
        // still a sandwich (its gain taken back, fined), but nobody to pay a victim share to
        if (vt == ILFBotRegistry.BotType.Mev || vt == ILFBotRegistry.BotType.Trading) {
            return (Verdict.MevVictimToLp, address(0));
        }
        if (rec & RECIPIENT_BIT != 0) return (Verdict.MevVictim, _state().recipientOf(id, idx));
        // a 4337 bundler isn't the user, and without hookData the user is unknown
        if (vt == ILFBotRegistry.BotType.Bundler) return (Verdict.MevVictimToLp, address(0));
        return (Verdict.MevVictim, vo);
    }

    /// @dev Detects cycles both via PoolManager transient currency deltas (catching hookless v4
    ///      legs in the same unlock) and via module transient leg tracking (catching multi-router
    ///      splits and flash-loan settled cycles across multiple unlocks in the same tx).
    function _cyclic(SwapInfo calldata s, ILFBotRegistry.BotType originType)
        internal
        view
        returns (bool)
    {
        (Currency cin, Currency cout) =
            s.zeroForOne ? (s.key.currency0, s.key.currency1) : (s.key.currency1, s.key.currency0);
        if (
            _hasCycleDelta(s.sender, cin, cout, s.amountIn)
                || _hasCycleDelta(s.origin, cin, cout, s.amountIn)
        ) {
            return true;
        }
        bytes32 reverseKey = _txLegKey(cout, cin, s.hookData, originType);
        if (reverseKey == bytes32(0)) return false;
        return _fundsLeg(_state().txLeg(reverseKey), s.amountIn);
    }

    /// @dev `account` holds a credit in what this swap spends (the earlier leg's output) and a
    ///      debt in what it buys (the earlier leg's input)
    function _hasCycleDelta(address account, Currency cin, Currency cout, uint256 amountIn)
        internal
        view
        returns (bool)
    {
        int256 credit = _delta(account, cin);
        return credit > 0 && _fundsLeg(uint256(credit), amountIn) && _delta(account, cout) < 0;
    }

    /// @dev the earlier leg produced at least half of what this leg spends
    function _fundsLeg(uint256 produced, uint256 amountIn) internal pure returns (bool) {
        return produced != 0 && produced * 2 >= amountIn;
    }

    /// @dev the leg counter this swap adds its output to (the hook keeps it for the tx)
    function _legKey(SwapInfo calldata s, ILFBotRegistry.BotType originType)
        internal
        pure
        returns (bytes32)
    {
        (Currency cin, Currency cout) =
            s.zeroForOne ? (s.key.currency0, s.key.currency1) : (s.key.currency1, s.key.currency0);
        return _txLegKey(cin, cout, s.hookData, originType);
    }

    function _txLegKey(
        Currency from,
        Currency to,
        bytes calldata hookData,
        ILFBotRegistry.BotType originType
    ) internal pure returns (bytes32) {
        address scope = address(0);
        if (originType == ILFBotRegistry.BotType.Bundler) {
            scope = _recipient(hookData);
            if (scope == address(0)) return bytes32(0);
        }
        return keccak256(abi.encode(TX_LEG_TAG, scope, Currency.unwrap(from), Currency.unwrap(to)));
    }

    function _delta(address account, Currency currency) internal view returns (int256) {
        return int256(
            uint256(poolManager.exttload(keccak256(abi.encode(account, Currency.unwrap(currency)))))
        );
    }

    /// @dev Overflow-safe comparison in `sqrtPriceX96` space across the entire Uniswap v4 tick
    ///      range. Requires `impact >= MIN_ORACLE_IMPACT_SQRT_PPM` so tiny retail swaps aren't
    ///      penalized when the pool happens to sit slightly beyond the threshold.
    function _oracleArb(PoolId id, SwapInfo calldata s, uint256 impact)
        internal
        view
        returns (bool)
    {
        if (impact < MIN_ORACLE_IMPACT_SQRT_PPM) return false;
        FeedConfig memory f = feeds[id];
        if (f.feed0 == address(0) || s.sqrtPriceBefore == 0) return false;
        if (block.timestamp < f.activeFrom) return false;
        if (!_sequencerUp()) return false;
        (bool ok0, uint256 a0) = _read(f.feed0, f.maxAge);
        if (!ok0) return false;
        (bool ok1, uint256 a1) = _read(f.feed1, f.maxAge);
        if (!ok1) return false;

        uint256 sOracle = _oracleSqrtPriceX96(a0, a1, f.exp0, f.exp1);
        if (sOracle == 0) return false;
        uint256 sPool = s.sqrtPriceBefore;

        if (sPool > sOracle) {
            if (!s.zeroForOne) return false;
            if (sPool >= sOracle * 2) return true;
            uint256 rX64 = FullMath.mulDiv(sPool, 1 << 64, sOracle);
            uint256 ratioBps = FullMath.mulDiv(rX64, rX64 * BPS, 1 << 128);
            return ratioBps >= BPS + f.thresholdBps;
        }
        if (sPool < sOracle) {
            if (s.zeroForOne) return false;
            if (sOracle >= sPool * 2) return true;
            uint256 rX64 = FullMath.mulDiv(sPool, 1 << 64, sOracle);
            uint256 ratioBps = FullMath.mulDiv(rX64, rX64 * BPS, 1 << 128);
            return ratioBps + f.thresholdBps <= BPS;
        }
        return false;
    }

    /// @dev Computes `sqrt(a0 * 10^exp1 / (a1 * 10^exp0)) * 2^96` without overflow for any valid
    ///      Chainlink answer (`<= uint128.max`) and `exp <= MAX_FEED_EXP` (`<= 36`).
    function _oracleSqrtPriceX96(uint256 a0, uint256 a1, uint8 exp0, uint8 exp1)
        internal
        pure
        returns (uint256)
    {
        uint256 num = a0 * (10 ** uint256(exp1));
        uint256 den = a1 * (10 ** uint256(exp0));
        if (num == 0 || den == 0) return 0;
        if (num <= den) {
            return Math.sqrt(FullMath.mulDiv(num, Q192, den));
        }
        uint256 invX192 = FullMath.mulDiv(den, Q192, num);
        uint256 sqrtInv = Math.sqrt(invX192);
        if (sqrtInv == 0) return 0;
        return Q192 / sqrtInv;
    }

    function _read(address feed, uint256 maxAge) internal view returns (bool, uint256) {
        (bool ok, int256 answer,, uint256 updatedAt) = _latestRound(feed);
        if (
            !ok || answer <= 0 || uint256(answer) > type(uint128).max || updatedAt == 0
                || updatedAt > block.timestamp
        ) {
            return (false, 0);
        }
        if (block.timestamp - updatedAt > maxAge) return (false, 0);
        return (true, uint256(answer));
    }

    /// @dev Chainlink's L2 uptime feed: answer 0 is up, startedAt is when that status began
    function _sequencerUp() internal view returns (bool) {
        if (sequencerFeed == address(0)) return true;
        (bool ok, int256 answer, uint256 startedAt,) = _latestRound(sequencerFeed);
        if (!ok || answer != 0 || startedAt == 0 || startedAt > block.timestamp) return false;
        return block.timestamp - startedAt > SEQUENCER_GRACE;
    }

    /// @dev `latestRoundData` read as raw words with a gas cap. A typed try/catch would revert
    ///      the whole module (and switch every signal off) on an answer that doesn't decode,
    ///      e.g. a roundId wider than uint80; this only ever returns `ok = false`.
    function _latestRound(address feed)
        internal
        view
        returns (bool ok, int256 answer, uint256 startedAt, uint256 updatedAt)
    {
        bytes4 sel = IAggregatorV3.latestRoundData.selector;
        uint256 g = FEED_GAS;
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, sel)
            ok := staticcall(g, feed, p, 4, p, 0xa0)
            if lt(returndatasize(), 0xa0) { ok := 0 }
            if ok {
                answer := mload(add(p, 0x20))
                startedAt := mload(add(p, 0x40))
                updatedAt := mload(add(p, 0x60))
            }
        }
    }

    // ---------------------------------------------------------------- records

    /// @dev the record the hook stores for this swap, 0 for a dust swap
    function _record(SwapInfo calldata s, uint256 blk, uint256 impact, bool exemptFront)
        internal
        pure
        returns (uint256 rec, address r)
    {
        // Dust swaps (< 1 ppm sqrtPrice move) don't enter the ring buffer, preventing 1-wei
        // buffer eviction and 1-wei victims shrinking the gain estimate.
        if (impact < MIN_RECORD_SQRT_PPM) return (0, address(0));

        r = _recipient(s.hookData);
        rec = uint256(uint160(s.origin)) | ((blk & BLOCK_MASK) << BLOCK_SHIFT)
            | (impact << IMPACT_SHIFT) | (_packAmount(s.amountOut) << AMOUNT_SHIFT);
        if (s.zeroForOne) rec |= DIR_BIT;
        if (r != address(0)) rec |= RECIPIENT_BIT;
        if (exemptFront) rec |= EXEMPT_FRONT_BIT;
    }

    function _blockOf(uint256 rec) internal pure returns (uint256) {
        return (rec >> BLOCK_SHIFT) & BLOCK_MASK;
    }

    function _impactOf(uint256 rec) internal pure returns (uint256) {
        return (rec >> IMPACT_SHIFT) & IMPACT_MAX;
    }

    function _amountOf(uint256 rec) internal pure returns (uint256) {
        uint256 packed = rec >> AMOUNT_SHIFT;
        return (packed & MANTISSA_MASK) << (packed >> MANTISSA_BITS);
    }

    /// @dev 7-bit exponent | 17-bit mantissa, rounded down. uint128 needs exponents up to 111.
    function _packAmount(uint256 x) internal pure returns (uint256) {
        if (x <= MANTISSA_MASK) return x;
        uint256 e = Math.log2(x) + 1 - MANTISSA_BITS;
        return (e << MANTISSA_BITS) | (x >> e);
    }

    function _impactPpm(uint160 beforePrice, uint160 afterPrice) internal pure returns (uint256) {
        if (beforePrice == 0 || afterPrice == beforePrice) return 0;
        uint256 diff = afterPrice > beforePrice
            ? uint256(afterPrice - beforePrice)
            : uint256(beforePrice - afterPrice);
        uint256 ppm = FullMath.mulDiv(diff, PPM, beforePrice);
        return ppm > IMPACT_MAX ? IMPACT_MAX : ppm;
    }

    /// @dev hookData = abi.encode(address recipient), anything else means no recipient
    function _recipient(bytes calldata data) internal pure returns (address) {
        if (data.length != 32) return address(0);
        uint256 word = uint256(bytes32(data));
        if (word >> 160 != 0) return address(0);
        return address(uint160(word));
    }

    function _decimals(Currency c) internal view returns (uint256) {
        if (c.isAddressZero()) return 18;
        return IERC20Metadata(Currency.unwrap(c)).decimals();
    }
}
