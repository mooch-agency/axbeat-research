#!/usr/bin/env bash
# Setup check, no agents: what answers without a key, and what our test wallet holds.
OUT="$1"; H="$(cd "$(dirname "$0")" && pwd)"; A="$(cast wallet address "$PILOT_DEPLOYER_KEY")"; unset PILOT_DEPLOYER_KEY
echo "wallet $A"
for r in https://ethereum-sepolia-rpc.publicnode.com https://sepolia.base.org https://sepolia.optimism.io https://sepolia-rollup.arbitrum.io/rpc; do echo "$r $(cast chain-id --rpc-url $r 2>&1 | tail -1) $(cast balance $A -e --rpc-url $r 2>&1 | tail -1)"; done
echo "L1 STRK $(cast call 0xCa14007Eff0dB1f8135f4C25B34De49AB0d42766 'balanceOf(address)(uint256)' $A --rpc-url https://ethereum-sepolia-rpc.publicnode.com 2>&1 | tail -1)"
j() { echo "--- $1 $2"; curl -sS -m 25 -w '\n[%{http_code}]\n' -H 'content-type: application/json' -d "$2" "$1" 2>&1 | head -c 900; }
for r in https://api.cartridge.gg/x/starknet/sepolia/rpc/v0_10 https://api.cartridge.gg/x/starknet/sepolia https://starknet-sepolia-rpc.publicnode.com https://free-rpc.nethermind.io/sepolia-juno/ https://rpc.starknet-testnet.lava.build https://starknet-sepolia.public.blastapi.io https://starknet-sepolia.drpc.org; do j $r '{"jsonrpc":"2.0","id":1,"method":"starknet_specVersion","params":[]}'; j $r '{"jsonrpc":"2.0","id":1,"method":"starknet_blockNumber","params":[]}'; done
P=https://transaction-prover.alpha-sepolia.sw-dev.io
j $P '{"jsonrpc":"2.0","id":1,"method":"starknet_specVersion","params":[]}'
for u in $P/ $P/health $P/ohttp-keys https://discovery-service.alpha-sepolia.sw-dev.io/ https://discovery-service.alpha-sepolia.sw-dev.io/health https://strk20.nullref.cc/feed https://sepolia.paymaster.avnu.fi; do echo "--- GET $u"; curl -sS -m 25 -w '\n[%{http_code}]\n' "$u" 2>&1 | head -c 500; done
j https://sepolia.paymaster.avnu.fi '{"jsonrpc":"2.0","id":1,"method":"paymaster_isAvailable","params":[]}'
j https://sepolia.paymaster.avnu.fi '{"jsonrpc":"2.0","id":1,"method":"paymaster_getSupportedTokens","params":[]}'
j https://api.cartridge.gg/x/starknet/sepolia/rpc/v0_10 '{"jsonrpc":"2.0","id":1,"method":"starknet_getClassHashAt","params":["latest","0x0254a6b2997ef52e9f830ce1f543f6b29768295e8d17e2267d672c552cfe0d91"]}'
j https://api.cartridge.gg/x/starknet/sepolia/rpc/v0_10 "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"starknet_call\",\"params\":[{\"contract_address\":\"0x0254a6b2997ef52e9f830ce1f543f6b29768295e8d17e2267d672c552cfe0d91\",\"entry_point_selector\":\"$(cast keccak get_screener_public_key | python3 -c "print(hex(int(input(),16)%2**250))")\",\"calldata\":[]},\"latest\"]}"
echo "--- install"; node -v; mkdir -p /tmp/n1 /tmp/n2; cd /tmp/n1; npm init -y >/dev/null; npm install @starkware-libs/starknet-privacy-sdk@0.14.3-rc.8 2>&1 | tail -4
cd /tmp/n2; npm init -y >/dev/null; npm install "starkware-libs/starknet-privacy#fcc7c90f544ceb08621c32616bde29f1fdcbeb54" 2>&1 | tail -15; ls node_modules/@starkware-libs/* 2>&1 | head -30; ls node_modules | head -40
