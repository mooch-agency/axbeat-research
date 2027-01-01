#!/usr/bin/env bash
# Free look at how Lighter, Aztec and Starknet hand out their test tokens. No agent.
U=https://api.testnet.lighter.xyz/api/v1; R=https://ethereum-sepolia-rpc.publicnode.com; A=$1
g() { echo "== $1"; curl -sSm 25 -w '\n[%{http_code}]\n' "$1" | head -c "${2:-3000}"; echo; }
g "$U/layer1BasicInfo"; g "$U/assetDetails" 5000
F=0x9CE4bd0fAA329431357A51063cB3d4DB3bFA2b78
echo "== faucet functions"; for s in $(cast selectors "$(cast code $F --rpc-url $R)" | awk '{print $1}'); do echo "$s $(cast 4byte $s 2>&1 | head -2 | tr '\n' ' ')"; done
for o in 'owner()(address)' 'paused()(bool)'; do echo "$o $(cast call $F "$o" --rpc-url $R 2>&1 | head -1)"; done
g "$U/faucet?l1_address=$A&do_l1_transfer=false"; g "$U/account?by=l1_address&value=$A"; sleep 20; g "$U/account?by=l1_address&value=$A"
g "https://docs.lighter.xyz/sitemap.xml" 200; curl -sm 25 https://docs.lighter.xyz/llms-full.txt > /tmp/l.txt; wc -c /tmp/l.txt; grep -niE 'faucet|testnet' /tmp/l.txt | cut -c1-400 | head -60
echo "== starknet"; curl -sSm 20 -H 'content-type: application/json' https://starknet-sepolia-rpc.publicnode.com -d '{"jsonrpc":"2.0","id":1,"method":"starknet_chainId","params":[]}'; curl -sm 25 https://docs.starknet.io/llms-full.txt | grep -niE 'faucet' | cut -c1-300 | head -30
echo "== aztec"; curl -sm 25 https://docs.aztec.network/developers/getting_started_on_testnet.md | sed -n '/[Bb]ridg/,$p' | head -c 7000
