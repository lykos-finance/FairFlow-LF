-include .env
export

.PHONY: build test ci gas cov fmt anvil anvil-robinhood clean deploy mine-salt deploy-hook \
        deploy-lens check-sender fork rehearse

build:        ; forge build
test:         ; forge test -j 1 -vv
ci:           ; FOUNDRY_PROFILE=ci forge test -j 1 -vv
gas:          ; forge test -j 1 --match-contract FairFlowGasTest -vv
cov:          ; forge coverage --report summary
fmt:          ; forge fmt
clean:        ; forge clean

# Local forks for deployment rehearsals (scripts target them with RPC=http://127.0.0.1:<port>)
anvil:           ; anvil --fork-url $(ETH_RPC_URL)
anvil-robinhood: ; anvil --fork-url $(ROBINHOOD_RPC_URL) --port 8546

# ---------------------------------------------------------------- deployment (FairFlow-LF)
# One codebase targets every supported network: config/<network>.toml stores network parameters,
# and deployments/<network>.json records deployed addresses and the mined CREATE2 salt.
#   NETWORK    ethereum | robinhood: foundry.toml rpc_endpoints alias (ETH_RPC_URL,
#              ROBINHOOD_RPC_URL)
#   RPC        alternate RPC endpoint, e.g. http://127.0.0.1:8545 for a local Anvil fork
#   ACCOUNT    Foundry keystore account that signs (default lf-dplr; forge prompts for password).
#              No script reads a raw private key.
#   DEPLOYER_ADDRESS  public address of ACCOUNT (.env): passed as --sender to every step
#   BROADCAST  empty for a dry run (nothing broadcast, nothing recorded, nothing signed)
#   VERIFY     explorer verification of all deployed contracts (hook and lens); empty to skip
# Steps, in order (`make deploy` runs all three; each refuses to overwrite a recorded deployment):
#   mine-salt    mines this network's CREATE2 salt for FairFlowHook (off-chain; sends nothing)
#   deploy-hook  deploys FairFlowHook at the mined address (verified)
#   deploy-lens  deploys stateless FairFlowLens (verified)
NETWORK   ?= ethereum
RPC       ?= $(NETWORK)
ACCOUNT   ?= lf-dplr
BROADCAST ?= --broadcast
VERIFY_ethereum  := --verify --retries 15 --delay 10
# Blockscout on Robinhood Chain sits behind Cloudflare; verify via Sourcify (surfaced by
# Blockscout) and clear ETHERSCAN_API_KEY so forge never forwards it to third-party verifiers
VERIFY_robinhood := --verify --verifier sourcify --chain 4663
ENV_ethereum     :=
ENV_robinhood    := ETHERSCAN_API_KEY=
VERIFY    ?= $(VERIFY_$(NETWORK))
SIGN       = $(if $(BROADCAST),--account $(ACCOUNT),)
SCRIPT     = $(ENV_$(NETWORK)) forge script --rpc-url $(RPC) --sender $(DEPLOYER_ADDRESS)

check-sender:
	@test -n "$(DEPLOYER_ADDRESS)" || { echo "set DEPLOYER_ADDRESS (the $(ACCOUNT) address) in .env"; exit 1; }

FORK_URL_ethereum  = $(ETH_RPC_URL)
FORK_URL_robinhood = $(ROBINHOOD_RPC_URL)
fork:
	anvil --fork-url $(FORK_URL_$(NETWORK)) --auto-impersonate
rehearse: check-sender
	mkdir -p config/local && cp config/$(NETWORK).toml config/local/$(NETWORK).toml
	rm -f deployments/rehearsal-$(NETWORK).json
	cast rpc anvil_setBalance $(DEPLOYER_ADDRESS) 0xde0b6b3a7640000 --rpc-url http://127.0.0.1:8545 >/dev/null
	$(MAKE) deploy NETWORK=$(NETWORK) RPC=http://127.0.0.1:8545 VERIFY= SIGN="--unlocked --legacy" \
	  FAIRFLOW_CONFIG=config/local/$(NETWORK).toml FAIRFLOW_DEPLOYMENTS=deployments/rehearsal-$(NETWORK).json

deploy: mine-salt deploy-hook deploy-lens
mine-salt:   check-sender ; $(SCRIPT) script/fairflow-lf/MineFairFlowSalt.s.sol
deploy-hook: check-sender ; $(SCRIPT) $(SIGN) script/fairflow-lf/DeployFairFlowHook.s.sol $(BROADCAST) $(VERIFY)
deploy-lens: check-sender ; $(SCRIPT) $(SIGN) script/fairflow-lf/DeployFairFlowLens.s.sol $(BROADCAST) $(VERIFY)
