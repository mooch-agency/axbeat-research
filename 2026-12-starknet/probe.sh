#!/usr/bin/env bash
# Setup check, no agents: the faucet's own instructions for agents. Reads only.
OUT="$1"; unset PILOT_DEPLOYER_KEY; cd /tmp; U=https://faucet.starknet.io
curl -sSL -m 20 $U/ | grep -oE '/_next/static/[^"\\ ]+\.js' | sort -u | while read s; do curl -sSL -m 15 "$U$s"; echo; done > all.js
python3 -c "
s=open('/tmp/all.js').read(); i=s.find('Fund a Starknet Sepolia address using'); print(s[i:i+5000])"
curl -sSL -m 15 -w '\n[%{http_code}]\n' $U/llms.txt | head -c 5000
for u in public-agent public-agent/status public-agent/challenge; do echo "=== $u"; curl -sSL -m 15 -w '\n[%{http_code}]\n' https://api.faucet.starknet.io/api/$u | head -c 2500; done
