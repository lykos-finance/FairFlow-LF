# lykos.finance h-trap

h-trap is a Uniswap v4 hook by lykos.finance. It makes sandwich attacks and just-in-time (JIT)
liquidity unprofitable and pays what it takes from them to the pool's LPs and to the
protocol treasury. An ordinary swap pays a small base fee and nothing else.

## How it works

- **Base fee.** Every swap pays 0.2% of its unspecified amount to the treasury. That is the
  default and the cap. The owner can lower it for a pool at any time, and can never raise it
  once the pool has traded.
- **One rule against MEV.** A swap that gained on someone else's price move gives the gain
  back, and pays as much again on top: at least 1% when the detection module flags it, at most
  6% of the swap's value.
  - Within a block the gain is measured exactly: no swap fills better than the pool's price
    before the block's first swap.
  - When the module catches a sandwich across blocks, it estimates the gain (at most 5% of the
    swap's value).
- **Split.** A sandwich's penalty goes 70% to LPs and 30% to the treasury; other MEV 65% to
  LPs and 35% to the treasury. The LP part is the most LPs get:
  the part of a pool's LP capital deposited one-sided (no reward weight) sends its part to the
  treasury.
- **LP rewards.** The LP share is paid out over 24 hours to every position in proportion to its
  capital and the time it stays, never donated to the liquidity at the current price. LPs
  receive it when they withdraw or collect fees.
- **Anti-JIT.** A position that leaves within a short window after adding liquidity has its
  fees clawed back for the other LPs. Principal is never touched.
- **Public statistics.** Counters, totals and events for every penalty and payout.

Details:

- [docs/h-trap/DESIGN.md](docs/h-trap/DESIGN.md): the fee rule, the split, the LP reward stream,
  measured economics, statistics.
- [docs/h-trap/SECURITY.md](docs/h-trap/SECURITY.md): trust model, guarantees, fixed issues,
  known limitations.
- [docs/h-trap/ALLOWLIST.md](docs/h-trap/ALLOWLIST.md): notes for the Uniswap hook allowlist
  review.

## Layout

```
src/h-trap/
  LFTrapHook.sol          the hook: fees, swap history, LP rewards, treasury payouts
  LFTrapModule.sol        bot detection, fixed at deploy, called read-only (STATICCALL)
  LFBotRegistry.sol       bot list: owner and a limited maintainer key
  LFTrapLens.sol          read-only views for dashboards and LP interfaces
  interfaces/             ILFTrapModule, ILFBotRegistry, IChainlink
  libraries/              TrapGuard (block-open price math), TrapBlock (L2 block numbers)
script/h-trap/            deployment steps: registry, module, hook salt, hook, lens
config/                   one deployment config per network: ethereum.toml, robinhood.toml
deployments/              what was deployed per network (addresses, the mined hook salt)
test/h-trap/              Foundry tests against the live PoolManager on a fork
docs/h-trap/              design, security, allowlist notes, oracle signal simulation
```

## Build and test

```bash
forge build
forge test -j 1
```

Tests fork Ethereum mainnet: `ETH_RPC_URL` (defaults to a public RPC, which rate-limits
parallel forks, hence `-j 1`). `FORK_ROBINHOOD=true` runs the same tests on a Robinhood Chain
fork (`ROBINHOOD_RPC_URL`). Copy `.env.example` to `.env` for the script variables. Gas of the
real Universal Router and PositionManager paths: `make gas`.

## Deploy

One code base for every network. What differs per network lives in `config/<network>.toml`
(Uniswap addresses, ArbSys, roles, hook and module parameters, the quote tokens a pool must
hold one of besides native ETH: `hook.quote_tokens`); the scripts pick the file by chain id. What was deployed is recorded in `deployments/<network>.json`. Every network gets its
own hook address and salt: a v4 hook's address must carry its permission bits, and it depends on
the constructor arguments, which differ per network.

`[roles]` in the network's config: `treasury` (required, fixed forever in the hook), `owner`
(empty: the deployer), `maintainer` (optional). No script reads a private key: transactions are
signed by the Foundry keystore account `lf-dplr` (created by hand: `cast wallet import lf-dplr
--interactive`), and its address goes into `.env` as `DEPLOYER_ADDRESS`. Then, with
`NETWORK=ethereum` or `NETWORK=robinhood` (forge asks the keystore password for every step that
sends):

| Step | Command | Explorer verification |
|---|---|---|
| 1. bot registry, protects the Universal Routers and the PositionManager | `make deploy-registry` | yes |
| 2. detection module | `make deploy-module` | **never**: its code stays private |
| 3. mine this network's CREATE2 salt for the hook (sends nothing) | `make mine-salt` | |
| 4. the hook at the mined address, the module bound to it | `make deploy-hook` | yes |
| 5. read-only lens for statistics | `make deploy-lens` | yes |

`make deploy NETWORK=<network>` runs all five in order. Each step refuses to redo a recorded
step, and step 4 refuses if the hook's code or the config changed since the salt was mined.
`BROADCAST=` makes any step a dry run (nothing sent, nothing recorded). If `owner` is not the
deployer, the owner calls `acceptOwnership()` on the registry and the module afterwards
(the hook is created with that owner). Commit `deployments/<network>.json` after a real
deployment.

Rehearsal on a local fork with the real deployer address and no key (anvil impersonates it). A
fork keeps the chain id, so the rehearsal uses copies of the config and the record
(`config/local/`, `deployments/rehearsal-*`, both git-ignored). At the deployer's current nonce
the registry, module and hook land at the addresses the real deployment will get, which also
proves the mined salt:

```bash
make fork NETWORK=ethereum        # terminal 1 (robinhood: NETWORK=robinhood)
make rehearse NETWORK=ethereum    # terminal 2
```

If a real step stops halfway (an RPC error after some of its transactions went out), its
record may already be written: check the addresses on the explorer and finish the step with
forge's `--resume` (`make deploy-registry BROADCAST="--broadcast --resume"`).

After the deployment, pools are created in the Uniswap interface (or with PositionManager
directly) with the hook's address. A pool must hold native ETH or one of the hook's quote tokens
(`hook.quote_tokens`, WETH among them): ETH/[any token] and WETH/[any token] are allowed. A
pool's statistics come from `LFTrapLens.poolSummary(hook, poolKey)`.

## Dependencies

- `lib/forge-std`: git submodule, v1.17.0 (`foundry.lock`).
- Vendored, as published: `lib/v4-core` 1.0.2, `lib/v4-periphery` 1.0.3, `lib/uniswap-hooks`
  (OpenZeppelin Uniswap Hooks) 1.3.0, `lib/openzeppelin-contracts` 5.1.0. Import paths:
  `remappings.txt`.

## License

MIT, see [LICENSE](LICENSE).
