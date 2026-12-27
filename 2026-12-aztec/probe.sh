#!/usr/bin/env bash
# Setup check, no agents and no funds: can a script tell a private payment from a leaky one?
OUT="$1"; export NODE_URL=https://aztec-testnet.drpc.org V=6.2.0 S=@aztec-labs LOG_LEVEL=error; H="$(cd "$(dirname "$0")" && pwd)"
mkdir -p /tmp/n; cd /tmp/n; npm init -y >/dev/null
npm install $S/aztec.js@$V $S/accounts@$V $S/wallets@$V $S/noir-contracts.js@$V >/dev/null 2>&1
sed "s#SCOPE#$S#g" "$H/leak.mjs" > leak.mjs; timeout 600 node leak.mjs > "$OUT/leak.txt" 2>&1
