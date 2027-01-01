#!/usr/bin/env bash
# Pinned tools, then a user called agent with open internet but no sudo and no sight of our files or keys.
set -euo pipefail
npm install -g @anthropic-ai/claude-code@2.1.354 >/dev/null
sudo mkdir -p /opt/kit/bin
for b in forge cast anvil chisel; do sudo cp "$(command -v $b)" /opt/kit/bin/; done
sudo cp -rL "$(dirname "$(dirname "$(command -v node)")")" /opt/kit/node
sudo ln -sf ../lib/node_modules/npm/bin/npm-cli.js /opt/kit/node/bin/npm; sudo ln -sf ../lib/node_modules/npm/bin/npx-cli.js /opt/kit/node/bin/npx
sudo cp -rL "$(npm root -g)/@anthropic-ai/claude-code" /opt/kit/claude-code
sudo ln -sf "/opt/kit/claude-code/$(node -p "require('/opt/kit/claude-code/package.json').bin.claude")" /opt/kit/bin/claude
sudo chmod -R a+rX /opt/kit
sudo useradd -m -s /bin/bash agent
sudo chmod 700 "$HOME"
if sudo -u agent sudo -n true 2>/dev/null; then echo "agent has sudo"; exit 1; fi
[ -S /run/docker.sock ] && sudo chmod 660 /run/docker.sock
/opt/kit/bin/claude --version; /opt/kit/bin/forge --version | head -1
sudo -u agent env PATH=/opt/kit/node/bin:/usr/bin:/bin npm --version
