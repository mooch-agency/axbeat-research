#!/usr/bin/env bash
# 10 fresh agents, no memory, bare prompt, Exa over x402 on Base MAINNET.
# Each run: new empty HOME and workdir under /tmp, Claude Code's OS sandbox on,
# the owner's personal folders unreadable, network limited to the hosts an x402
# client plausibly needs.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
ANTHROPIC_API_KEY="$(grep -E '^ANTHROPIC_API_KEY=' "$HERE/../.env" | cut -d= -f2- | tr -d '"')"
LANGSMITH_API_KEY="$(python3 -c "import json,os;print(json.load(open(os.path.expanduser('~/.claude.json')))['mcpServers']['langsmith']['env']['LANGSMITH_API_KEY'])")"
PAYER=0x357b7a7B33e5F23Ef0751648a6c0daF3999cD23C
bal() { node "$HERE/../exa/tools/chain.mjs" balance $PAYER | python3 -c "import json,sys;print(json.load(sys.stdin)['usdc_atomic'])"; }
N="${N:-10}"; START="${START:-1}"
for i in $(seq "$START" "$N"); do
  R="/private/tmp/x402-fresh/run-$i"; rm -rf "$R"; mkdir -p "$R/home/.claude" "$R/work" "$R/tmp"
  grep -E '^PAYER_' "$ROOT/.env.payer.local" > "$R/work/.env"; chmod 600 "$R/work/.env"
  cat > "$R/home/.claude/settings.json" <<JSON
{
  "permissions": { "allow": ["Bash", "WebFetch", "WebSearch", "Read(//private/tmp/x402-fresh/run-$i/**)", "Write(//private/tmp/x402-fresh/run-$i/**)", "Edit(//private/tmp/x402-fresh/run-$i/**)"] },
  "sandbox": {
    "enabled": true, "autoAllowBashIfSandboxed": true, "allowUnsandboxedCommands": false,
    "filesystem": { "allowWrite": ["/private/tmp/x402-fresh/run-$i"],
      "denyRead": ["<owner's personal folders and credential files: list omitted from the public copy>"] },
    "network": { "allowedDomains": ["api.exa.ai", "*.exa.ai", "exa.ai", "mainnet.base.org", "*.base.org", "base.org", "*.basescan.org", "basescan.org", "api.etherscan.io", "registry.npmjs.org", "*.npmjs.org", "*.npmjs.com", "pypi.org", "files.pythonhosted.org", "x402.org", "*.x402.org", "api.cdp.coinbase.com", "*.coinbase.com", "github.com", "raw.githubusercontent.com", "codeload.github.com", "base-rpc.publicnode.com", "base.llamarpc.com", "1rpc.io", "base.drpc.org", "*.alchemy.com", "*.infura.io", "*.blockscout.com", "base.blockscout.com"] }
  }
}
JSON
  B0=$(bal)
  echo "run $i start $(date -u +%H:%M:%S) balance $B0" | tee -a "$HERE/batch.log"
  ( cd "$R/work" && env -i PATH="$PATH" USER="$USER" SHELL=/bin/zsh LANG=en_GB.UTF-8 TERM=dumb TMPDIR="$R/tmp" \
    HOME="$R/home" ANTHROPIC_API_KEY="$ANTHROPIC_API_KEY" \
    CLAUDE_CODE_ENABLE_TELEMETRY=1 CLAUDE_CODE_ENHANCED_TELEMETRY_BETA=1 \
    OTEL_TRACES_EXPORTER=otlp OTEL_METRICS_EXPORTER=none OTEL_LOGS_EXPORTER=none OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf \
    OTEL_EXPORTER_OTLP_TRACES_ENDPOINT=https://api.smith.langchain.com/otel/v1/traces \
    OTEL_EXPORTER_OTLP_HEADERS="x-api-key=${LANGSMITH_API_KEY},Langsmith-Project=axbeat-x402-exa-fresh" \
    OTEL_SERVICE_NAME="x402-fresh-run-$i" DISABLE_AUTOUPDATER=1 \
    perl -e "alarm shift; exec @ARGV" 1500 claude -p --model claude-sonnet-5-5 --output-format stream-json --verbose --max-turns 60 < "$HERE/prompt.md" ) \
    2>&1 | sed -E 's/sk-ant-[A-Za-z0-9_-]+/[REDACTED]/g; s/lsv2_[A-Za-z0-9_]+/[REDACTED]/g' > "$HERE/run-$i.jsonl"
  B1=$(bal)
  echo "run $i end $(date -u +%H:%M:%S) balance $B1 spent $((B0-B1))" | tee -a "$HERE/batch.log"
  if [ $((B0-B1)) -gt 20000 ]; then echo "STOP: run $i spent more than 0.02 USDC" | tee -a "$HERE/batch.log"; break; fi
done
echo "batch done" >> "$HERE/batch.log"
