#!/usr/bin/env bash
# Setup check, no agents and no funds: fees go through Aztec's own test sponsor.
OUT="$1"; export NODE_URL=https://aztec-testnet.drpc.org V=6.2.0 H="$(cd "$(dirname "$0")" && pwd)"
job() { # name, scope, version
  mkdir -p /tmp/$1; cd /tmp/$1; npm init -y >/dev/null
  npm install "$2/aztec.js@$3" "$2/accounts@$3" "$2/wallets@$3" "$2/noir-contracts.js@$3" >/dev/null 2>&1; npm ls --depth 0
  sed "s#SCOPE#$2#g" "$H/job.mjs" > job.mjs; local t=$SECONDS; timeout 600 node job.mjs; echo "exit $? in $((SECONDS-t))s"
}
(job old @aztec latest) > "$OUT/old.txt" 2>&1 &
(job new @aztec-labs $V) > "$OUT/new.txt" 2>&1 &
(mkdir -p /tmp/mcp; cd /tmp/mcp; timeout 600 node "$H/mcp.mjs") > "$OUT/mcp.txt" 2>&1 &
wait
