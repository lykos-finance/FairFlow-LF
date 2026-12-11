# FairFlow-LF — Uniswap v4 Hook by lykos.finance

**Official Links:** [Website](https://lykos.finance/) | [Telegram](https://t.me/LykosFinance) | [X](https://x.com/LykosFinance)

`FairFlowHook` (`FairFlow-LF`) is a self-contained, immutable Uniswap v4 hook developed by lykos.finance. It mitigates same-block sandwich attacks, token-launch sniping, and same-block loss-versus-rebalancing (LVR) arbitrage while streaming captured MEV to long-term liquidity providers over 24 hours.

All execution logic resides in a single verified smart contract. The protocol contains no external detection modules, no address blacklists, no off-chain oracles, no `tx.origin` or `tx.gasprice` checks, no upgradeable proxies, and no liquidity withdrawal lockups.

## Protocol Mechanics

- **Capped Base Fee (`0–0.2%`).** Every swap assesses `baseFeePips(pool)` in its unspecified currency (`0.2%` default and immutable cap) and credits it to the immutable `treasury`. The owner may configure a pool's base fee prior to its first executed swap and may only reduce it thereafter (`BaseFeeOnlyDown`).
- **Same-Block Sandwich Guard (`FairFlowGuard`).** Adapted from OpenZeppelin's `AntiSandwichHook`: within any single guard block (`guardBlocks = 1` on both Ethereum and Robinhood Chain), no swap executes better than the pool's spot price immediately preceding that block's opening swap (`blockOpen`). Any execution surplus above `blockOpen` is captured, with no punitive surcharge assessed below `blockOpen`.
- **Per-Pool Anti-Sniper Launch Decay (`5% → 0%` over 10 minutes).** Independently for each pool, the first executed swap (`gross > 0`) records `launchAt` in the pool's `BlockOpen` slot and opens a 10-minute (`LAUNCH_WINDOW`) linear decay surcharge starting at `5%` (`LAUNCH_FEE_MAX = 50_000`) and decaying to `0%`, after which it remains permanently `0%`. Swaps against empty zero-liquidity pools cannot prematurely trigger the timer, and liquidity additions alone do not start the countdown. Because the fee strictly decreases with time, quotes never fail slippage due to block progression.
- **Same-Block Anti-LVR Volatility Surge (`0% → 1%`).** When `guard == 0` and cumulative same-block tick displacement exceeds `50` ticks (~0.5%) from `openTick`, a linear surcharge scales up to `1%` (`SURGE_FEE_MAX = 10_000` at `450` ticks, ~4.5%). The reference tick resets cleanly on the next block, leaving ordinary swaps and batch solvers unaffected. When both launch decay and volatility surge are active, `max(launchFee, surgeFee)` is assessed rather than stacking both fees.
- **MEV Revenue Allocation (`65% LP / 35% Treasury`).** Captured MEV (`guard + dynamicFee`) is allocated **65%** to the pool's 24-hour LP reward stream, scaled by the proportion of balanced LP capital (`totalWeight / totalCapital`), and **35%** (plus any unweighted capital share) to the immutable `treasury`.
- **24-Hour LP Reward Stream & Payout-Only Delivery.** LP rewards vest linearly over 24 hours (`LP_STREAM`) in proportion to balanced capital × duration (`weight = min(sqrt(paid0 * paid1), liquidityDelta)`), never donated to in-range liquidity at the active tick. A 12-hour minimum floor (`LP_STREAM_MIN`) applies only to material inflows (`>= 10%` of the remaining unvested stream), preventing dust captures from extending expiring streams. Accrued rewards settle automatically on any fee collection or liquidity withdrawal via a strictly non-positive `afterRemoveLiquidityReturnDelta`.
- **Non-Blocking Anti-JIT.** Exiting or collecting within `jitWindow` blocks of an add (`50` on Ethereum, `500` on Robinhood Chain) forfeits only MEV stream rewards vested since that add back to the pool stream. LP principal and standard Uniswap LP fees are never reduced or delayed.
- **Permissionless Pools & On-Chain Telemetry.** Any token pair may initialize with the hook (`beforeInitialize` is disabled). Counters, `uint256` totals, structured events, and stateless `FairFlowLens` views expose full pool accounting on chain.

## Live Deployments

| Network | `FairFlowHook` (`0x05c5`) | `FairFlowLens` | Active Pool |
|---|---|---|---|
| **Robinhood Chain** (`4663`) | `0x82B7181201eFddE2a352ca5Cb5f802A2B674c5c5` ([Sourcify exact match](https://repo.sourcify.dev/4663/0x82B7181201eFddE2a352ca5Cb5f802A2B674c5c5)) | `0xc220090864b1AC465E0C49025BeB5EbfC6bB16f8` ([Sourcify exact match](https://repo.sourcify.dev/4663/0xc220090864b1AC465E0C49025BeB5EbfC6bB16f8)) | `ETH/USDG` (0.25%): `0x92cc3a56b56e00b207b4f48e9016ee8ba172a3087ab9b2349ef09c9c07a359c5` |

Deployment manifest: [deployments/robinhood.json](deployments/robinhood.json).

## Documentation

- [docs/fairflow-lf/DESIGN.md](docs/fairflow-lf/DESIGN.md): fee schedule, MEV allocation, LP vesting stream, empirical bot economics, gas benchmarks, events, and core invariants.
- [docs/fairflow-lf/SECURITY.md](docs/fairflow-lf/SECURITY.md): trust assumptions, verified security guarantees, test coverage, and known limitations.
- [docs/fairflow-lf/ALLOWLIST.md](docs/fairflow-lf/ALLOWLIST.md): reviewer specification for Uniswap Routing Allowlist and `Uniswap/hooklist` verification.

## Repository Structure

```
src/fairflow-lf/
  FairFlowHook.sol          Core hook: base fee, FairFlowGuard, launch decay, LVR surge, LP stream
  FairFlowLens.sol          Stateless read-only helper for dashboards and LP interfaces
  libraries/                FairFlowGuard (block-open price math), FairFlowBlock (L2 block numbers)
script/fairflow-lf/         Deployment scripts: CREATE2 salt miner, hook deployer, lens deployer
config/                     Per-network configuration: ethereum.toml, robinhood.toml
deployments/                Recorded network deployments and mined CREATE2 salts
test/fairflow-lf/           Foundry fork, economics, gas, fuzz, and live Uniswap integration tests
docs/fairflow-lf/           Technical design, security model, and allowlist reviewer notes
```

## Building and Testing

```bash
forge build
forge test -j 1
```

Tests execute against a live Ethereum mainnet fork (`ETH_RPC_URL`, defaulting to a public RPC endpoint that rate-limits concurrent requests, hence `-j 1`). Setting `FORK_ROBINHOOD=true` runs the integration and core test suites against a Robinhood Chain fork (`ROBINHOOD_RPC_URL`). Copy `.env.example` to `.env` for deployment environment variables. Steady-state Universal Router and PositionManager gas benchmarks are available via `make gas`.

## Deployment

A single codebase targets every supported network. Network-specific parameters (Uniswap v4 singleton addresses, `ArbSys`, roles, `jit_window`, `guard_blocks`) reside in `config/<network>.toml` and are selected automatically by chain ID. Deployed addresses and CREATE2 metadata are written to `deployments/<network>.json`. Each network requires its own mined salt because a Uniswap v4 hook address encodes its permission bitmask (`0x05c5`) and depends on network-specific constructor arguments.

Under `[roles]` in `config/<network>.toml`, `treasury` is required, immutable, and verified to accept native ETH; `owner` defaults to the deployer if unset and can only lower `baseFeePips`. No script reads a raw private key: transactions are signed via the Foundry keystore account `lf-dplr` (`cast wallet import lf-dplr --interactive`), with its public address configured as `DEPLOYER_ADDRESS` in `.env`.

With `NETWORK=ethereum` or `NETWORK=robinhood`:

| Step | Command | Explorer Verification |
|---|---|---|
| 1. Mine CREATE2 salt for `FairFlowHook` (off-chain; sends no transaction) | `make mine-salt` | — |
| 2. Deploy `FairFlowHook` at the mined address | `make deploy-hook` | Yes (100% verified) |
| 3. Deploy stateless `FairFlowLens` | `make deploy-lens` | Yes (100% verified) |

Running `make deploy NETWORK=<network>` executes all three steps sequentially. Each step refuses to overwrite an existing on-chain record, and Step 2 aborts if hook bytecode or network configuration has changed since salt mining. Passing `BROADCAST=` performs a dry run without broadcasting or modifying deployment files. Ethereum verification targets Etherscan (`--retries 15 --delay 10`); Robinhood Chain verifies via Sourcify (`--verifier sourcify --chain 4663`, surfaced on Blockscout). Commit `deployments/<network>.json` after a production deployment.

### Local Fork Rehearsal

Deployments can be rehearsed on a local Anvil fork with the production deployer address (impersonated without a private key; rehearsal artifacts are written to git-ignored `config/local/` and `deployments/rehearsal-*`):

```bash
make fork NETWORK=ethereum        # terminal 1 (or NETWORK=robinhood)
make rehearse NETWORK=ethereum    # terminal 2
```

Delete `broadcast/` following a rehearsal so future `--resume` commands do not pick up rehearsal transactions.

Once deployed, any participant may initialize a pool with the hook address through the Uniswap interface or via `PositionManager.multicall` (pool initialization and initial liquidity in a single atomic transaction). Pool telemetry is accessible via `FairFlowLens.poolSummary(hook, poolKey)`.

## Dependencies

- `lib/forge-std`: git submodule, v1.17.0 (`foundry.lock`).
- Vendored upstream releases: `lib/v4-core` 1.0.2, `lib/v4-periphery` 1.0.3, `lib/uniswap-hooks` (OpenZeppelin Uniswap Hooks) 1.3.0, and `lib/openzeppelin-contracts` 5.1.0 (`remappings.txt`). Upstream JavaScript manifests (`package.json`, `package-lock.json`) and `.github/` directories are excluded so security scanners report zero unused Node.js dependency alerts.

## License

`FairFlowHook`, `FairFlowLens`, `FairFlowBlock`, deployment scripts, and test suites are licensed under the **Business Source License 1.1 (`BUSL-1.1`)** — see [LICENSE](LICENSE).

- **Additional Use Grant:** Production use is expressly permitted for interacting with, routing through, quoting, indexing, auditing, or creating Uniswap v4 pools against official `FairFlow-LF` smart contracts deployed by lykos.finance. Unauthorized production or mainnet deployment of this code or derivative works is not permitted prior to the Change Date.
- **Change Date:** `2030-12-11` (converts to the **MIT License**).
- **Third-Party Attribution:** `src/fairflow-lf/libraries/FairFlowGuard.sol` is adapted from OpenZeppelin's `AntiSandwichHook` (`uniswap-hooks` v1.3.0) and remains licensed under the **MIT License** (`Copyright (c) 2016-2026 Zeppelin Group Ltd`). Vendored libraries under `lib/` retain their respective upstream licenses.
