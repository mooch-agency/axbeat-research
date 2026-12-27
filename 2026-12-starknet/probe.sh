#!/usr/bin/env bash
# Setup check, no agents: does any page of Starknet's docs give the two service addresses? Reads only.
OUT="$1"; unset PILOT_DEPLOYER_KEY; U=https://strk20.starknet.io
# every page either site lists for agents: is a service address given anywhere?
for s in https://strk20.starknet.io https://docs.starknet.io https://strk20-by-example.org; do curl -sSL -m 20 $s/llms.txt | grep -oE 'https?://[^] )>"]+' | sort -u; curl -sSL -m 20 $s/sitemap.xml | grep -oE '<loc>[^<]+' | cut -c6-; echo "$s/llms-full.txt"; done | sort -u > "$OUT/urls.txt"; wc -l "$OUT/urls.txt"
mkdir p; grep -E 'starknet.io|strk20-by-example' "$OUT/urls.txt" | grep -v '/ko\|hl=' | nl -w1 -s' ' | xargs -P 16 -L1 bash -c 'c=$(curl -sSL -m 20 --retry 1 -o p/$0 -w "%{http_code}" "$1"); echo "$c $(wc -c < p/$0) $1"' > "$OUT/pages.txt"
cut -d' ' -f1 "$OUT/pages.txt" | sort | uniq -c
echo "pages with a service address:"; grep -alE "sw-dev\.io|transaction-prover|discovery-service\." p/* | wc -l
echo "pages naming the setting:"; for f in $(grep -alE "PROVING_SERVICE_URL" p/*); do sed -n "$(basename $f)p" <(grep -E 'starknet.io|strk20-by-example' "$OUT/urls.txt" | grep -v '/ko\|hl='); done
for u in starkzap/privacy/strk20 starknet-privacy/proving; do echo "=== $u"; curl -sSL -m 20 https://docs.starknet.io/build/$u.md | grep -iE "access|contact|private\*\*|open endpoint|open source" ; done
