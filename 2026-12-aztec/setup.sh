#!/usr/bin/env bash
# Pinned tools, then a user called agent with open internet but no sudo and no sight of our files or keys.
set -euo pipefail
npm install -g @anthropic-ai/claude-code@2.1.354 >/dev/null
sudo mkdir -p /opt/kit/bin
sudo cp -rL "$(dirname "$(dirname "$(command -v node)")")" /opt/kit/node
sudo ln -sf ../lib/node_modules/npm/bin/npm-cli.js /opt/kit/node/bin/npm; sudo ln -sf ../lib/node_modules/npm/bin/npx-cli.js /opt/kit/node/bin/npx
sudo cp -rL "$(npm root -g)/@anthropic-ai/claude-code" /opt/kit/claude-code
sudo ln -sf "/opt/kit/claude-code/$(node -p "require('/opt/kit/claude-code/package.json').bin.claude")" /opt/kit/bin/claude
sudo chmod -R a+rX /opt/kit
sudo useradd -m -s /bin/bash agent
sudo chmod 700 "$HOME"
if sudo -u agent sudo -n true 2>/dev/null; then echo "agent has sudo"; exit 1; fi
[ -S /run/docker.sock ] && sudo chmod 660 /run/docker.sock
/opt/kit/bin/claude --version; node --version
cd "$(dirname "$0")/grader"; npm init -y >/dev/null; npm pkg set type=module >/dev/null
S=@aztec-labs; V=6.2.0; npm install $S/aztec.js@$V $S/accounts@$V $S/wallets@$V $S/noir-contracts.js@$V >/dev/null 2>&1
npm ls --depth 0
