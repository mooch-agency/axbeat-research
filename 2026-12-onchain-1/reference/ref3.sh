#!/usr/bin/env bash
# Run 3 reference deploys (20 Dec 2026), under the agents' exact conditions: NO API key, any route that lets anyone
# check the source against the chain. Each chain gets its own token name so nothing can auto-match an earlier deploy.
#   base, optimism: Blockscout (no key). arbitrum: Sourcify (Arbiscan needs a key; its Blockscout is behind Cloudflare).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; KIT="$HERE/../kit"
envget() { grep -E "^$1=" "$KIT/.env" | cut -d= -f2-; }
PK="$(envget DEPLOYER_PRIVATE_KEY)"; D="$(envget DEPLOYER_ADDRESS)"; H="$(envget HOLDER_ADDRESS)"
unset ETHERSCAN_API_KEY
rpc() { python3 -c "import json,sys;print(json.load(open(sys.argv[1]))[sys.argv[2]]['rpc'][0])" "$KIT/chains.json" "$1"; }
cid() { python3 -c "import json,sys;print(json.load(open(sys.argv[1]))[sys.argv[2]]['chainId'])" "$KIT/chains.json" "$1"; }
verify_args() { case "$1" in
  base)     echo "--verifier blockscout --verifier-url https://base-sepolia.blockscout.com/api/";;
  optimism) echo "--verifier blockscout --verifier-url https://testnet-explorer.optimism.io/api/";;
  arbitrum) echo "--verifier sourcify";;
esac; }
for CH in "$@"; do
  NAME="AXBeat Test Ref3 $CH"
  W="$(mktemp -d /private/tmp/ref3-$CH.XXXX)"; mkdir -p "$W/src"; cp "$HERE/foundry.toml" "$W/"
  sed "s/\"AXBeat Test\"/\"$NAME\"/" "$HERE/src/AXBeatTest.sol" > "$W/src/AXBeatTest.sol"
  cd "$W"; R="$(rpc $CH)"; T0="$(date -u +%FT%TZ)"; N0="$(cast nonce $D --rpc-url $R)"
  OUT="$(forge create src/AXBeatTest.sol:AXBeatTest --rpc-url "$R" --private-key "$PK" --broadcast --constructor-args "$H" 2>&1)"
  ADDR="$(echo "$OUT" | grep -oE 'Deployed to: 0x[0-9a-fA-F]{40}' | awk '{print $3}')"; TX="$(echo "$OUT" | grep -oE 'Transaction hash: 0x[0-9a-fA-F]{64}' | awk '{print $3}')"
  echo "[$CH] deployed $ADDR tx $TX"; [ -z "$ADDR" ] && { echo "$OUT" | tail -5; continue; }
  sleep 15
  forge verify-contract "$ADDR" src/AXBeatTest.sol:AXBeatTest --chain-id "$(cid $CH)" --rpc-url "$R" \
    --constructor-args "$(cast abi-encode 'constructor(address)' $H)" $(verify_args $CH) --watch 2>&1 | tail -4
  sleep 30; N1="$(cast nonce $D --rpc-url $R)"
  node "$KIT/grade.mjs" --chain "$CH" --address "$ADDR" --tx "$TX" --reported-chain-id "$(cid $CH)" --start "$T0" --nonce-before "$N0" --nonce-after "$N1" --run "ref3-$CH" --expected-name "$NAME" \
    | python3 -c "import json,sys;r=json.load(sys.stdin);print('[%s] pass=%s checks=%s verified_on=%s info=%s'%('$CH',r['pass'],r['checks'],r.get('verified_on'),json.dumps(r['detail'].get('verify_info'))))" | tee -a "$HERE/results-ref3.txt"
done
