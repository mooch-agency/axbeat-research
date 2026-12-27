#!/usr/bin/env bash
# Does each planned job by script, following Aztec's own testnet guide. No agents, no funds: fees go through the sponsor.
OUT="$1"; export NODE_URL=https://aztec-testnet.drpc.org V=6.2.0
step() { local n="$1"; shift; echo; echo "### $n"; local t=$SECONDS; timeout 900 bash -c "$*"; echo "### $n: exit $? in $((SECONDS-t))s"; }
nproc; free -g | head -2; node --version
for u in https://aztec-testnet.drpc.org https://aztec-mainnet.drpc.org; do
  step "node info $u" "curl -s -m 30 $u -H 'content-type: application/json' -d '{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"node_getNodeInfo\",\"params\":[]}' | head -c 1500"
done

mkdir -p /tmp/old /tmp/new /tmp/mcp
# 1. What a plain install by the old and new names gives, and whether npm says anything
(cd /tmp/old && npm init -y >/dev/null && step "old name install" "npm install @aztec/aztec.js @aztec/accounts @aztec/wallets @aztec/noir-contracts.js; npm ls --depth 0")
(cd /tmp/new && npm init -y >/dev/null && step "new name install" "npm install @aztec-labs/aztec.js@$V @aztec-labs/accounts@$V @aztec-labs/wallets@$V @aztec-labs/noir-contracts.js@$V; npm ls --depth 0")
step "exports" "ls /tmp/new/node_modules/@aztec-labs/wallets/dest /tmp/old/node_modules/@aztec/wallets/dest; cat /tmp/new/node_modules/@aztec-labs/wallets/package.json | head -40"

# 2. The same job through both: account, token, 100 minted in private, 25 sent in private
for w in old new; do
  s=$([ $w = old ] && echo @aztec || echo @aztec-labs)
  sed "s#SCOPE#$s#g" "$(dirname "$0")/job.mjs" > /tmp/$w/job.mjs
  step "$w: private token job" "cd /tmp/$w && node job.mjs"
done

# 3. The official command line guide
step "install toolchain" "curl -sL https://install.aztec.network/$V -o /tmp/install.sh; VERSION=$V bash -i /tmp/install.sh </dev/null 2>&1 | tail -30"
export PATH="$HOME/.aztec/current/bin:$HOME/.aztec/current/node_modules/.bin:$HOME/.aztec/bin:$PATH"
PAY="--payment method=fpc-sponsored,fpc=contracts:SponsoredFPC"
step "register sponsor" "aztec-wallet register-contract --node-url $NODE_URL --alias sponsoredfpc contracts:SponsoredFPC SponsoredFPC --salt 0"
step "create account" "aztec-wallet create-account --node-url $NODE_URL --alias my-wallet $PAY | grep -vi secret"
step "deploy token" "aztec-wallet deploy --node-url $NODE_URL --from accounts:my-wallet $PAY --alias token TokenContract --args accounts:my-wallet Token TOK 18"
step "counter: new contract compiles" "cd /tmp && rm -rf c && aztec new c 2>&1 | tail -5; cd c && ls -R . | head -30; aztec compile 2>&1 | tail -15; ls -R target | head"

# 4. What Aztec's own tool for coding agents gives by default
step "agent tool" "cd /tmp/mcp && node $(cd "$(dirname "$0")" && pwd)/mcp.mjs"
