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
# StarkWare's SDK, for our own setup and grading only. npm doesn't have it, so it's built from their tag.
cd "$RUNNER_TEMP"; git clone -q --depth 1 -b PRIVACY-0.14.3-RC.8 https://github.com/starkware-libs/starknet-privacy sp
cd sp/sdk; npm install --no-audit --no-fund >/dev/null 2>&1; npm run build >/dev/null; echo "SDK=$PWD" >> "$GITHUB_ENV"
# the four agent skills Starknet publishes, for the runs that get them
S="$RUNNER_TEMP/skills"; mkdir -p "$S"; U=https://strk20.starknet.io/.well-known/agent-skills
for n in strk20-privacy strk20-privacy-sdk strk20-wallet-api strk20-anonymizer-contracts; do mkdir "$S/$n"; curl -fsSL --retry 3 "$U/$n/SKILL.md" -o "$S/$n/SKILL.md"; done; wc -c "$S"/*/SKILL.md
