#!/usr/bin/env bash
# Installs Harbor and Claude Code at the versions in test.json. Run once per machine.
set -euo pipefail
cd "$(dirname "$0")"; v() { python3 -c "import json; print(json.load(open('test.json'))['$1'])"; }
python3 -m venv .venv 2>/dev/null || true; .venv/bin/pip install -q "harbor==$(v harbor)"
T=$(mktemp -d); npm install --prefix "$T" "@anthropic-ai/claude-code@$(v claude_code)" >/dev/null 2>&1
P=$T/node_modules/@anthropic-ai/claude-code; mkdir -p task/environment/tools
cp -L "$P/$(node -p "require('$P/package.json').bin.claude")" task/environment/tools/claude; chmod +x task/environment/tools/claude; rm -rf "$T"
.venv/bin/harbor --version; task/environment/tools/claude --version
