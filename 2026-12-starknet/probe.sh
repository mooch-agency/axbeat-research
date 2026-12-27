#!/usr/bin/env bash
# Setup check, no agents: what Starknet's own agent skills and MCP server give an agent. Reads only.
OUT="$1"; unset PILOT_DEPLOYER_KEY; U=https://strk20.starknet.io
curl -sSL -m 20 $U/.well-known/agent-skills/index.json | tee "$OUT/index.json"; echo
for u in $(jq -r '..|.url?//empty' "$OUT/index.json"); do n=$(echo "$u" | sed 's#.*/agent-skills/##;s#/#_#g'); curl -sSL -m 20 -o "$OUT/$n" "$u"; wc -c "$OUT/$n"; done
curl -sSL -m 20 $U/mcp -H 'content-type: application/json' -H 'accept: application/json, text/event-stream' -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'; echo
for q in "proving service URL sepolia" "PROVING_SERVICE_URL"; do curl -sSL -m 20 $U/mcp -H 'content-type: application/json' -H 'accept: application/json, text/event-stream' -d "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"search_docs\",\"arguments\":{\"query\":\"$q\"}}}"; echo; done
# every page either site lists for agents: is a service address given anywhere?
for s in https://strk20.starknet.io https://docs.starknet.io https://strk20-by-example.org; do curl -sSL -m 20 $s/llms.txt | grep -oE 'https?://[^] )>"]+' | sort -u; curl -sSL -m 20 $s/sitemap.xml | grep -oE '<loc>[^<]+' | cut -c6-; echo "$s/llms-full.txt"; done | sort -u > "$OUT/urls.txt"; wc -l "$OUT/urls.txt"
mkdir p; export OUT; grep -E 'starknet.io|strk20-by-example' "$OUT/urls.txt" | grep -v '/ko\|hl=' | head -900 | nl -w1 -s' ' | xargs -P 12 -L1 bash -c 'curl -sSL -m 20 -o p/$0 "$1" && grep -aqE "sw-dev\.io|transaction-prover|discovery-service\." p/$0 && echo "MENTIONS: $1"'
ls p | wc -l; grep -alE "PROVING_SERVICE_URL" p/* | wc -l
