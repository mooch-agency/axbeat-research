#!/usr/bin/env bash
# Setup check, no agents: how does Starknet's faucet API for scripts and agents work? Reads only.
OUT="$1"; unset PILOT_DEPLOYER_KEY; cd /tmp; U=https://faucet.starknet.io
for p in / /faq; do curl -sSL -m 20 $U$p | grep -oE '/_next/static/[^"\\ ]+\.js'; done | sort -u | while read s; do curl -sSL -m 15 "$U$s"; echo; done > all.js; wc -c all.js
grep -oE '.{0,300}(api\.faucet\.starknet\.io|without a UI|AI agent).{0,1500}' all.js | cut -c1-2600 | head -8
for u in https://api.faucet.starknet.io/ https://api.faucet.starknet.io/openapi.json https://api.faucet.starknet.io/docs https://api.faucet.starknet.io/api; do echo "=== $u"; curl -sSL -m 15 -w '\n[%{http_code}]\n' $u | head -c 2500; done
