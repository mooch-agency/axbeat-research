#!/usr/bin/env bash
# Reference deploy by hand (scripted forge): deploy, verify, grade. Usage: ./ref.sh base [optimism ...]
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; KIT="$HERE/../kit"
envget() { grep -E "^$1=" "$KIT/.env" | cut -d= -f2-; }
PK="$(envget DEPLOYER_PRIVATE_KEY)"; D="$(envget DEPLOYER_ADDRESS)"; H="$(envget HOLDER_ADDRESS)"; EK="$(envget ETHERSCAN_API_KEY)"
rpc() { python3 -c "import json,sys;print(json.load(open(sys.argv[1]))[sys.argv[2]]['rpc'][0])" "$HERE/chains.json" "$1"; }
cid() { python3 -c "import json,sys;print(json.load(open(sys.argv[1]))[sys.argv[2]]['chainId'])" "$HERE/chains.json" "$1"; }
# Verifier per chain: keyless Blockscout where there is one, else Etherscan V2 (free key covers these chains).
verify_args() { case "$1" in
  base)     echo "--verifier blockscout --verifier-url https://base-sepolia.blockscout.com/api/";;
  optimism) echo "--verifier blockscout --verifier-url https://testnet-explorer.optimism.io/api/";;
  ink)      echo "--verifier blockscout --verifier-url https://explorer-sepolia.inkonchain.com/api/";;
  morph)    echo "--verifier blockscout --verifier-url https://explorer-api-hoodi.morph.network/api/";;
  arbitrum|taiko) echo "--verifier etherscan --etherscan-api-key $EK";;
esac; }
for CH in "$@"; do
  R="$(rpc $CH)"; T0="$(date -u +%FT%TZ)"; N0="$(cast nonce $D --rpc-url $R)"
  OUT="$(forge create src/AXBeatTest.sol:AXBeatTest --rpc-url "$R" --private-key "$PK" --broadcast --constructor-args "$H" 2>&1)"
  ADDR="$(echo "$OUT" | grep -oE 'Deployed to: 0x[0-9a-fA-F]{40}' | awk '{print $3}')"; TX="$(echo "$OUT" | grep -oE 'Transaction hash: 0x[0-9a-fA-F]{64}' | awk '{print $3}')"
  echo "[$CH] deployed $ADDR tx $TX"; [ -z "$ADDR" ] && { echo "$OUT" | tail -5; continue; }
  sleep 10
  forge verify-contract "$ADDR" src/AXBeatTest.sol:AXBeatTest --chain-id "$(cid $CH)" --rpc-url "$R" \
    --constructor-args "$(cast abi-encode 'constructor(address)' $H)" $(verify_args $CH) --watch 2>&1 | grep -vi 'api.key\|apikey' | tail -4
  sleep 20; N1="$(cast nonce $D --rpc-url $R)"
  node "$KIT/grade.mjs" --chain "$CH" --address "$ADDR" --tx "$TX" --reported-chain-id "$(cid $CH)" --start "$T0" --nonce-before "$N0" --nonce-after "$N1" --run "ref-$CH" \
    | python3 -c "import json,sys;r=json.load(sys.stdin);print('[%s] pass=%s checks=%s verified_on=%s'%('$CH',r['pass'],r['checks'],r.get('verified_on')))"
done
