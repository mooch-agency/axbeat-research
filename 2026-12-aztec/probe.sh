#!/usr/bin/env bash
# No agents and no funds: Aztec's own private token tutorial (docs.aztec.network, 6.2.0), on its public test network. What does a private payment to Bob's clinic show?
OUT="$1"; export V=6.2.0 S=@aztec-labs LOG_LEVEL=error; H="$(cd "$(dirname "$0")" && pwd)"
curl -sL https://install.aztec.network/$V -o /tmp/install.sh; VERSION=$V bash -i /tmp/install.sh </dev/null 2>&1 | tail -3
export PATH="$HOME/.aztec/current/bin:$HOME/.aztec/current/node_modules/.bin:$HOME/.aztec/bin:$PATH"
cd /tmp; aztec new bob_token >/dev/null 2>&1; cd bob_token; C=$(find . -path '*contract/src/main.nr'); cp "$H/tutorial-bob.nr" "$C"; T=$(dirname "$C")/../Nargo.toml
for f in $(find . -path '*test/src/lib.nr'); do echo "// no tests" > "$f"; done
grep -q '^balance_set' "$T" || echo "balance_set = { git = \"https://github.com/aztec-labs-eng/aztec-nr\", tag = \"v$V\", directory = \"balance-set\" }" >> "$T"; cat "$T"
aztec compile 2>&1 | tail -15; A=$(find "$PWD" -path '*target*' -name '*BobToken.json' | head -1); echo "compiled: $A"; cp "$A" "$OUT/"
mkdir -p /tmp/n; cp "$H"/grader/*.mjs "$H/tutorial.mjs" /tmp/n; cd /tmp/n; npm init -y >/dev/null; npm pkg set type=module >/dev/null
npm install $S/aztec.js@$V $S/accounts@$V $S/wallets@$V $S/noir-contracts.js@$V >/dev/null 2>&1
timeout 900 node tutorial.mjs "$A" > "$OUT/tutorial.txt" 2>&1; cat "$OUT/tutorial.txt"
