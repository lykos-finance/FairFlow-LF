// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";
import {Vm} from "forge-std/Vm.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";

import {LFTrapHook} from "../../src/h-trap/LFTrapHook.sol";
import {LFTrapModule} from "../../src/h-trap/LFTrapModule.sol";
import {ILFTrapModule} from "../../src/h-trap/interfaces/ILFTrapModule.sol";
import {LFTrapTest} from "./LFTrap.t.sol";

/// @notice False positives of the module window: an honest flow with no bot at all, so every
///         module verdict is a wrongly fined honest swap. Ethereum settings (block.number,
///         guard block 1), a 1000/1000 pool, LP fee 0.05%. Each swap is made by a random one of
///         `wallets` EOAs, side 50/50, size 0.05%..3% of the pool (small sizes more often),
///         `perBlock` swaps a block, 2,000 swaps per seed, several seeds pooled. The guard's
///         own charges (verdict 0) are counted apart; they move a little with the window too,
///         since a swap that gets a verdict at a wider window leaves that count.
///
///         Report-only and slow (~40 s and ~0.4 billion gas per seed): the whole contract,
///         inherited tests included, is skipped unless FP_SIM=true. Three seeds need more gas
///         than forge's default per test:
///
///   FP_SIM=true forge test -j 1 --gas-limit 10000000000 --match-contract LFTrapFalsePositivesTest --match-test test_fp -vv
contract LFTrapFalsePositivesTest is LFTrapTest {
    uint256 internal constant SWAPS = 2_000;
    uint256 internal constant SEEDS = 3;

    function setUp() public override {
        if (!vm.envOr("FP_SIM", false)) vm.skip(true, "report-only: set FP_SIM=true");
        super.setUp();
    }

    struct Stats {
        uint256 swaps;
        uint256 grossVolume; // sum of the swaps' output before the hook fee
        uint256 moduleHits; // verdict 1..3: an honest swap fined as MEV
        uint256 moduleTotalBps; // sum over those swaps: give-back + fine, bps of the gross output
        uint256 moduleAboveGuardBps; // sum over those swaps: what the verdict added to the guard
        uint256 moduleMaxBps;
        uint256 guardOnly; // verdict 0 with a fine or a give-back
        uint256 gaveBack; // any give-back or fine, any verdict
        uint256 fined; // a fine on top, any verdict
        uint256 penaltyVolume; // sum of give-backs and fines
        uint256[4] byVerdict;
    }

    function _sim(Stats memory s, uint256 window, uint256 wallets, uint256 perBlock, uint256 seed)
        internal
    {
        LFTrapModule m = new LFTrapModule(manager, registry, owner, address(0), address(0), window);
        address addr = address(FLAGS | (uint160(0xe700 + seed) << 144));
        deployCodeTo(
            "LFTrapHook.sol:LFTrapHook",
            abi.encode(
                manager, m, owner, treasury, address(0), uint256(50), MODULE_GAS, uint256(1), _quotes()
            ),
            addr
        );
        vm.prank(owner);
        m.bindHook(addr);
        PoolKey memory k = _key(LFTrapHook(addr), 500, 10);
        _initAndFill(k);

        address[] memory who = new address[](wallets);
        for (uint256 i; i < wallets; i++) {
            who[i] = vm.addr(0xf00d + seed * 1_000 + i);
            _fundAll(who[i]);
        }
        // 0.05% .. 3% of the pool, small sizes more often
        uint256[10] memory sizes =
            [uint256(5e17), 5e17, 1e18, 1e18, 1e18, 2e18, 2e18, 4e18, 1e19, 3e19];

        uint256 blk = vm.getBlockNumber();
        uint256 ts = vm.getBlockTimestamp();
        for (uint256 i; i < SWAPS; i++) {
            if (i % perBlock == 0) {
                blk++;
                ts += 12;
                vm.roll(blk);
                vm.warp(ts);
            }
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            address w = who[r % wallets];
            bool zeroForOne = (r >> 64) & 1 == 0;
            uint256 amount = sizes[(r >> 72) % 10];
            vm.getRecordedLogs();
            BalanceDelta d = _swapKey(k, w, zeroForOne, -int256(amount), "");
            uint256 out = uint256(uint128(zeroForOne ? d.amount1() : d.amount0()));
            _count(s, addr, out);
            s.swaps++;
        }
    }

    /// @dev `out` is what the swapper got; the gross output adds back the hook's fee
    function _count(Stats memory s, address h, uint256 out) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 penalty;
        for (uint256 j; j < logs.length; j++) {
            if (logs[j].emitter != h) continue;
            // a module that fails gives no verdict: the run would report too few false positives
            assertTrue(logs[j].topics[0] != LFTrapHook.ModuleFailed.selector, "module failed");
            if (logs[j].topics[0] != LFTrapHook.Penalty.selector) continue;
            PenaltyLog memory p = abi.decode(logs[j].data, (PenaltyLog));
            penalty = p.guard + p.fine;
            // exact input: out = gross - base - penalty, base = 0.2% of gross
            uint256 gross = (out + penalty) * 1e6 / (1e6 - BASE);
            uint256 bps = penalty * 10_000 / gross;
            s.gaveBack++;
            s.penaltyVolume += penalty;
            if (p.fine != 0) s.fined++;
            if (p.verdict == ILFTrapModule.Verdict.None) {
                s.guardOnly++;
            } else {
                s.moduleHits++;
                s.byVerdict[uint8(p.verdict)]++;
                s.moduleTotalBps += bps;
                s.moduleAboveGuardBps += p.fine * 10_000 / gross;
                if (bps > s.moduleMaxBps) s.moduleMaxBps = bps;
            }
        }
        s.grossVolume += (out + penalty) * 1e6 / (1e6 - BASE);
    }

    /// @dev pooled over SEEDS seeds; `maxModulePer10k` bounds the false positives of a window
    ///      the deployment uses (0: report only)
    function _report(uint256 window, uint256 wallets, uint256 perBlock, uint256 maxModulePer10k)
        internal
    {
        Stats memory s;
        console.log("window, wallets, swaps a block:", window, wallets, perBlock);
        for (uint256 seed = 42; seed < 42 + SEEDS; seed++) {
            uint256 hitsBefore = s.moduleHits;
            _sim(s, window, wallets, perBlock, seed);
            console.log(
                "  seed, module verdicts per 10k:", seed, (s.moduleHits - hitsBefore) * 10_000 / SWAPS
            );
        }
        assertEq(s.swaps, SWAPS * SEEDS, "every swap counted");
        console.log("  honest swaps fined by the module, per 10k (pooled):", s.moduleHits * 10_000 / s.swaps);
        console.log(
            "  their total penalty, average / max bps of the gross output:",
            s.moduleHits == 0 ? 0 : s.moduleTotalBps / s.moduleHits,
            s.moduleMaxBps
        );
        console.log(
            "  of it added by the verdict (estimate + fine), average bps:",
            s.moduleHits == 0 ? 0 : s.moduleAboveGuardBps / s.moduleHits
        );
        console.log(
            "  of them: Mev / sandwich / sandwich, no victim:", s.byVerdict[1], s.byVerdict[2], s.byVerdict[3]
        );
        console.log("  guard only at this window, per 10k:", s.guardOnly * 10_000 / s.swaps);
        console.log("  any give-back or fine, per 10k     :", s.gaveBack * 10_000 / s.swaps);
        console.log("  a fine on top, per 10k             :", s.fined * 10_000 / s.swaps);
        console.log("  penalties, bps of all volume       :", s.penaltyVolume * 10_000 / s.grossVolume);
        if (maxModulePer10k != 0) {
            assertLe(s.moduleHits * 10_000 / s.swaps, maxModulePer10k, "false positives over the bound");
        }
    }

    // the Ethereum deployment's window (config/ethereum.toml), bounded
    function test_fp_w3_200x1() public { _report(3, 200, 1, 100); }
    function test_fp_w3_50x1() public { _report(3, 50, 1, 200); }
    function test_fp_w3_50x3() public { _report(3, 50, 3, 1_000); }
    function test_fp_w3_10x1() public { _report(3, 10, 1, 1_000); }

    // other windows, for comparison
    function test_fp_w2_200x1() public { _report(2, 200, 1, 0); }
    function test_fp_w4_200x1() public { _report(4, 200, 1, 0); }
    function test_fp_w5_200x1() public { _report(5, 200, 1, 0); }
    function test_fp_w2_50x1() public { _report(2, 50, 1, 0); }
    function test_fp_w4_50x1() public { _report(4, 50, 1, 0); }
    function test_fp_w5_50x1() public { _report(5, 50, 1, 0); }
    function test_fp_w2_50x3() public { _report(2, 50, 3, 0); }
    function test_fp_w4_50x3() public { _report(4, 50, 3, 0); }
    function test_fp_w5_50x3() public { _report(5, 50, 3, 0); }
    function test_fp_w2_10x1() public { _report(2, 10, 1, 0); }
    function test_fp_w4_10x1() public { _report(4, 10, 1, 0); }
    function test_fp_w5_10x1() public { _report(5, 10, 1, 0); }
}
