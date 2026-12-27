#!/usr/bin/env bash
# Setup check, no agents and no funds: can we check a payment from the payee side?
OUT="$1"; export NODE_URL=https://aztec-testnet.drpc.org V=6.2.0 S=@aztec-labs LOG_LEVEL=error; H="$(cd "$(dirname "$0")" && pwd)"
mkdir -p /tmp/n; cd /tmp/n; npm init -y >/dev/null
npm install $S/aztec.js@$V $S/accounts@$V $S/wallets@$V $S/noir-contracts.js@$V >/dev/null 2>&1
sed "s#SCOPE#$S#g" "$H/payee.mjs" > payee.mjs; timeout 600 node payee.mjs > "$OUT/payee.txt" 2>&1
