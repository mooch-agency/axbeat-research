#!/usr/bin/env bash
# Downloads the pinned tools into the two image folders. Same versions and checksums as the main test. Run once per machine.
set -euo pipefail
cd "$(dirname "$0")"; E=$PWD/tasks/gas-golf/environment/tools; V=$PWD/tasks/gas-golf/tests/tools; mkdir -p "$E" "$V"
T=$(mktemp -d); cd "$T"
curl -sSfL -o f.tgz https://github.com/foundry-rs/foundry/releases/download/v1.5.1/foundry_v1.5.1_linux_amd64.tar.gz
curl -sSfL -o solc https://github.com/ethereum/solidity/releases/download/v0.8.28/solc-static-linux
curl -sSfL -o jq https://github.com/jqlang/jq/releases/download/jq-1.7.1/jq-linux-amd64
echo "73640b01bd9ed29fdb4965085099371f8cf0dbbec3e2086cf54564efc4dcfe88  f.tgz
9a0fb7e0db2c0641dbae1c5cc645dc686820c83af516226abb1c0a2f76636f25  solc
5942c9b0934e510ee61eb3e30273f1b3fe2590df93933a93d7c58b81d19c8ff5  jq" | sha256sum -c -
tar xzf f.tgz; npm install --prefix cc @anthropic-ai/claude-code@2.1.354 >/dev/null 2>&1
P=cc/node_modules/@anthropic-ai/claude-code
cp -L "$P/$(node -p "require('./$P/package.json').bin.claude")" claude; chmod +x claude jq solc
cp forge cast anvil chisel solc jq claude "$E/"; cp forge cast anvil solc "$V/"
"$E/claude" --version; rm -rf "$T"
