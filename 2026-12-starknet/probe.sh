#!/usr/bin/env bash
# Setup check, no agents: in a private payment, does the public record show the recipient's address next to the sender's? Reads only.
OUT="$1"; unset PILOT_DEPLOYER_KEY; R=https://starknet-sepolia-rpc.publicnode.com
q(){ curl -s -m 30 $R -H 'content-type: application/json' -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$1\",\"params\":$2}"; }
look(){ n=$(echo "$2" | sed 's/^0x0*//'); for m in starknet_getTransactionByHash starknet_getTransactionReceipt starknet_traceTransaction; do q $m "[\"$1\"]" > "$OUT/$3-$m.json"; echo "$3 $m bytes=$(wc -c < "$OUT/$3-$m.json") recipient mentions=$(grep -oi "$n" "$OUT/$3-$m.json" | wc -l)"; done; }
look 0x3f60b3ced0b263434eb8bcb87e80164092bdcbbccd648a39f1e9170391a04ff 0x74bed3d26379ac2d5c9e679db2291c29ccb39b20c48df40030387dd807551bf script-one-step
look 0x71532428aec94b5ce238171f0126ad2bbecfef8011d0f1a3f6ec66fc69ec33b 0xa353736fc0ff4e89cbcc25d7172e70668ebc10c8787f39e7278c00bd814f12 agent-deposit
look 0x35d117d41b9359c0beaf303c0027299490aba15dfc24cab49ea7e8012176132 0xa353736fc0ff4e89cbcc25d7172e70668ebc10c8787f39e7278c00bd814f12 agent-transfer
n=$(echo 0x519576d1506975b2fedf77c201a9dc83e971747813a1e527bc7ed9dc98bd298 | sed 's/^0x0*//'); echo "sender mentions in agent transfer: $(grep -oi "$n" "$OUT"/agent-transfer-*.json | wc -l)"
