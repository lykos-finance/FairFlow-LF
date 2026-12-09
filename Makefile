-include .env
export

.PHONY: build test ci gas cov fmt anvil anvil-robinhood clean deploy deploy-registry deploy-module mine-salt deploy-hook \
        deploy-lens check-sender fork rehearse

build:        ; forge build
test:         ; forge test -j 1 -vv
ci:           ; FOUNDRY_PROFILE=ci forge test -j 1 -vv
gas:          ; forge test -j 1 --match-contract LFTrapGasTest -vv
cov:          ; forge coverage --report summary --ir-minimum
fmt:          ; forge fmt
clean:        ; forge clean

# Local forks for deployment rehearsals (scripts target them with RPC=http://127.0.0.1:<port>)
anvil:           ; anvil --fork-url $(ETH_RPC_URL)
anvil-robinhood: ; anvil --fork-url $(ROBINHOOD_RPC_URL) --port 8546

# ---------------------------------------------------------------- deployment
# One code base for every network: config/<network>.toml holds what differs per network,
# deployments/<network>.json records what was deployed (the mined hook salt included).
#   NETWORK    ethereum | robinhood: the foundry.toml rpc_endpoints alias (ETH_RPC_URL,
#              ROBINHOOD_RPC_URL)
#   RPC        another RPC, e.g. http://127.0.0.1:8545 for a rehearsal on an anvil fork
#   ACCOUNT    Foundry keystore account that signs (default lf-dplr; forge asks its password).
#              No script reads a private key.
#   DEPLOYER_ADDRESS  that account's address (.env): passed as --sender to every step, signing
#              or not (the salt mining and dry runs need it to build the hook's arguments)
#   BROADCAST  empty for a dry run: nothing is sent, nothing is recorded, nothing is signed
#   VERIFY     explorer verification of the registry, the hook and the lens, never the module
#              (its detection code stays private); empty to skip
# Steps, in order (`make deploy` runs them all; each refuses to redo a recorded step):
#   deploy-registry  bot registry, protects the routers and the PositionManager
#   deploy-module    detection module, NOT verified
#   mine-salt        mines this network's CREATE2 salt for the hook (sends nothing)
#   deploy-hook      the hook at the mined address, binds the module
#   deploy-lens      read-only statistics helper
NETWORK   ?= ethereum
RPC       ?= $(NETWORK)
ACCOUNT   ?= lf-dplr
BROADCAST ?= --broadcast
VERIFY_ethereum  := --verify
# Blockscout is Robinhood Chain's explorer: check the URL before the first verification
VERIFY_robinhood := --verify --verifier blockscout --verifier-url https://robinhoodchain.blockscout.com/api/
VERIFY    ?= $(VERIFY_$(NETWORK))
# the keystore signs only when something is sent
SIGN       = $(if $(BROADCAST),--account $(ACCOUNT),)
SCRIPT     = forge script --rpc-url $(RPC) --sender $(DEPLOYER_ADDRESS)

check-sender:
	@test -n "$(DEPLOYER_ADDRESS)" || { echo "set DEPLOYER_ADDRESS (the $(ACCOUNT) address) in .env"; exit 1; }

# Rehearsal of the whole deployment on a local fork, with the real deployer address and no key
# (anvil impersonates it). Terminal 1: `make fork NETWORK=...`; terminal 2: `make rehearse
# NETWORK=...`. The fork keeps the chain id, so the rehearsal uses copies of the config and the
# record (config/local/, deployments/rehearsal-*, both git-ignored); at the deployer's current
# nonce the addresses are the ones the real deployment will get.
FORK_URL_ethereum  = $(ETH_RPC_URL)
FORK_URL_robinhood = $(ROBINHOOD_RPC_URL)
fork:
	anvil --fork-url $(FORK_URL_$(NETWORK)) --auto-impersonate
rehearse: check-sender
	mkdir -p config/local && cp config/$(NETWORK).toml config/local/$(NETWORK).toml
	rm -f deployments/rehearsal-$(NETWORK).json
	cast rpc anvil_setBalance $(DEPLOYER_ADDRESS) 0xde0b6b3a7640000 --rpc-url http://127.0.0.1:8545 >/dev/null
	$(MAKE) deploy NETWORK=$(NETWORK) RPC=http://127.0.0.1:8545 VERIFY= SIGN="--unlocked --legacy" \
	  LF_CONFIG=config/local/$(NETWORK).toml LF_DEPLOYMENTS=deployments/rehearsal-$(NETWORK).json

deploy: deploy-registry deploy-module mine-salt deploy-hook deploy-lens
deploy-registry: check-sender ; $(SCRIPT) $(SIGN) script/h-trap/DeployLFTrapRegistry.s.sol $(BROADCAST) $(VERIFY)
deploy-module:   check-sender ; $(SCRIPT) $(SIGN) script/h-trap/DeployLFTrapModule.s.sol $(BROADCAST)
mine-salt:       check-sender ; $(SCRIPT) script/h-trap/MineLFTrapHookSalt.s.sol
deploy-hook:     check-sender ; $(SCRIPT) $(SIGN) script/h-trap/DeployLFTrapHook.s.sol $(BROADCAST) $(VERIFY)
deploy-lens:     check-sender ; $(SCRIPT) $(SIGN) script/h-trap/DeployLFTrapLens.s.sol $(BROADCAST) $(VERIFY)
