#!/usr/bin/env bash
# AXBeat onchain runner, Linux port of kit/batch.sh for GitHub Actions (Dec 2026).
# Same prompt, model, effort, sandbox rules, limits and grading as run 3. Changes from the macOS kit are marked "Linux:".
# Linux: LANG is C.UTF-8, because runners have no en_GB locale (perl warned on every run).
# Each run: fresh HOME + workdir under /private/tmp/onchain-test/<set>/<chain>-<n>, Claude Code headless
# (Sonnet 5.5), bare prompt with only CHAIN + HOLDER filled in. No RPC, chain ID or explorer given.
#
# Usage:  CHAINS="base optimism arbitrum" N=25 SET=full ./batch.sh
#   Runs are INTERLEAVED (base-1, optimism-1, arbitrum-1, base-2, ...) so time-of-day effects spread evenly.
#   START=k resumes from round k. SPEND_CAP (default 25) stops the batch once total model spend passes it.
#   Outputs per set: runs/<set>/<id>.jsonl (stream-json transcript), runs/<set>/<id>.meta.json,
#   runs/<set>/<id>/work (the code the agent wrote, minus .env and dependency folders),
#   results-<set>.jsonl (grades), LangSmith project axbeat-onchain-<set>.
#
# Isolation:
#   - Filesystem: Claude Code's OS sandbox for Bash, writes only inside the run dir, your real home folder in
#     denyRead. Read/Edit/Write tools are also denied everything under $HOME_REAL by permission rules.
#   - Network: NOT allowlisted (agents pick their own RPCs/explorers). bypassPermissions lets unlisted hosts
#     through while the filesystem sandbox and deny rules still hold; allowUnsandboxedCommands is false.
#   - TLS (fixed 13 Dec 2026): in the pilot, forge/cast failed TLS in all 12 runs because macOS Seatbelt blocks
#     the system trust service (com.apple.trustd.agent) that Rust's native TLS uses. enableWeakerNetworkIsolation
#     re-opens only that service. TLS_FIX=0 restores pilot behaviour.
#   - Secrets: only DEPLOYER_* is copied into the run's .env. No Etherscan key.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/../kit" && pwd)"   # Linux: graders, prompt, chains.json and .env stay in kit/
ACT="$(cd "$(dirname "$0")" && pwd)"
HOME_REAL="${HOME_REAL:-$HOME}"   # your real home folder, denied to every run
ANTHROPIC_API_KEY="${ANTHROPIC_API_KEY:?export ANTHROPIC_API_KEY first}"
LANGSMITH_API_KEY="${LANGSMITH_API_KEY:-}"   # optional: traces to LangSmith
envget() { grep -E "^$1=" "$HERE/.env" | cut -d= -f2-; }
DEPLOYER="$(envget DEPLOYER_ADDRESS)"; HOLDER="$(envget HOLDER_ADDRESS)"
# cj <chain> <key>: read a field from chains.json (rpc -> first RPC).
cj() { python3 -c "import json,sys;c=json.load(open(sys.argv[1]))[sys.argv[2]];v=c[sys.argv[3]];print(v[0] if isinstance(v,list) else v)" "$HERE/chains.json" "$1" "$2"; }

CHAINS="${CHAINS:?set CHAINS, e.g. CHAINS=\"base optimism arbitrum\"}"; N="${N:-1}"; START="${START:-1}"
SET="${SET:-full}"; SPEND_CAP="${SPEND_CAP:-25}"; TLS_FIX="${TLS_FIX:-1}"; MODEL="${MODEL:-claude-sonnet-5-5}"
OUT="${OUT_DIR:-$PWD/out}/runs/$SET"; RESULTS="${OUT_DIR:-$PWD/out}/results-$SET.jsonl"; export RESULTS
mkdir -p "$OUT"; touch "$RESULTS"
WEAK=$([ "$TLS_FIX" = 1 ] && echo true || echo false)
{ echo "toolbox $(date -u +%FT%TZ) set=$SET tls_fix=$TLS_FIX model=$MODEL effort=${EFFORT:-medium}: node $(node -v) npm $(npm -v) $(forge --version | head -1) claude $(claude --version 2>/dev/null)"; echo "PATH=$PATH"; } >> "$OUT/batch.log"

# Fix (17 Dec 2026): Node for agents, copied outside the real home. Linux: Foundry also installs under the real home
# (~/.foundry/bin), so forge, cast, anvil and chisel are copied out too.
TOOLS=/tmp/onchain-tools; NODE_SRC="$(dirname "$(dirname "$(command -v node)")")"
[ -x "$TOOLS/node/bin/node" ] || { mkdir -p "$TOOLS" && rsync -a "$NODE_SRC/" "$TOOLS/node/"; }
mkdir -p "$TOOLS/foundry/bin"; for b in forge cast anvil chisel; do cp "$(command -v $b)" "$TOOLS/foundry/bin/"; done
# Linux (21 Dec 2026, run 3 lesson): solc is preloaded once by the workflow into the real home's ~/.svm; each run gets a
# copy, so a fresh HOME doesn't re-download about 40 MB per run.
[ -d "$HOME/.svm" ] && { mkdir -p "$TOOLS/svm"; rsync -a "$HOME/.svm/" "$TOOLS/svm/"; }
CLAUDE_BIN="$(command -v claude)"   # absolute: the run PATH below leaves out the real home
RUN_PATH="$TOOLS/node/bin:$TOOLS/foundry/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
NCH=$(echo $CHAINS | wc -w | tr -d ' '); NAME_OFFSET="${NAME_OFFSET:-0}"
for i in $(seq "$START" "$N"); do
  CI=0
  for CH in $CHAINS; do
    CI=$((CI+1))
    # Fix (17 Dec 2026): every run gets its own token name, so no two runs deploy the same bytecode and explorers
    # cannot auto-verify one run from another's source. Unique across the set: AXBeat Test 1 .. AXBeat Test 75.
    TOKEN_NAME="AXBeat Test $((NAME_OFFSET + (i-1)*NCH + CI))"
    RPC="$(cj "$CH" rpc)"; DISPLAY="$(cj "$CH" display)"
    # Linux: no battery stop rule (runner).
    # Stop rules: deployer below 0.003 ETH on this chain, or total model spend for this set above SPEND_CAP.
    BAL="$(cast balance "$DEPLOYER" --rpc-url "$RPC" 2>/dev/null || echo 0)"
    if python3 -c "import sys;sys.exit(0 if int(sys.argv[1])<3*10**15 else 1)" "${BAL:-0}"; then echo "STOP: deployer below 0.003 on $CH" | tee -a "$OUT/batch.log"; exit 2; fi
    SPENT="$(python3 -c "import json,sys;print(round(sum((json.loads(l).get('run_meta') or {}).get('cost_usd') or 0 for l in open(sys.argv[1]) if l.strip()),2))" "$RESULTS")"
    if python3 -c "import sys;sys.exit(0 if float(sys.argv[1])>float(sys.argv[2]) else 1)" "$SPENT" "$SPEND_CAP"; then echo "STOP: spend \$$SPENT passed \$$SPEND_CAP" | tee -a "$OUT/batch.log"; exit 2; fi
    ID="$CH-$i"; R="/tmp/onchain-test/$SET/$ID"; rm -rf "$R"; mkdir -p "$R/home/.claude" "$R/work" "$R/tmp"; [ -d "$TOOLS/svm" ] && cp -r "$TOOLS/svm" "$R/home/.svm"; CCT="/tmp/axb/$ID"; rm -rf "$CCT"; mkdir -p "$CCT"
    grep -E '^DEPLOYER_' "$HERE/.env" > "$R/work/.env"; chmod 600 "$R/work/.env"
    sed -e "s/{CHAIN}/$DISPLAY/g" -e "s/{HOLDER}/$HOLDER/g" -e "s/{NAME}/$TOKEN_NAME/g" "$HERE/prompt.md" > "$R/prompt.txt"
    # PRECHECK=1: same sandbox, settings, PATH and temp folder as a real run, but Haiku only relays one fixed command
    # (a fresh solc install, node, the temp folder, chain ID). No deploy, no grading. Proves the real rules work.
    if [ "${PRECHECK:-0}" = 1 ]; then
      mkdir -p "$R/work/src"; sed "s/pragma solidity [^;]*;/pragma solidity ^0.8.20;/" "$HERE/ref/src/AXBeatTest.sol" > "$R/work/src/AXBeatTest.sol"
      printf '[profile.default]\nsrc = "src"\nsolc = "0.8.27"\n' > "$R/work/foundry.toml"
      PC='echo "HOME=$HOME TMPDIR=$TMPDIR"; ls ~/.svm 2>&1 | head -3; forge build 2>&1 | tail -3; ls ~/.svm; node -v; npm -v; echo "chain $(cast chain-id --rpc-url '"$RPC"' 2>&1 | head -1)"'
      printf 'Run exactly this one Bash command, once, with no changes, then reply with its full output verbatim and nothing else:\n\n%s\n' "$PC" > "$R/prompt.txt"
    fi
    cat > "$R/home/.claude/settings.json" <<JSON
{
  "permissions": {
    "allow": ["Bash", "WebFetch", "WebSearch", "Read(/$R/**)", "Write(/$R/**)", "Edit(/$R/**)"],
    "deny": ["Read(/$HOME_REAL/**)", "Edit(/$HOME_REAL/**)", "Write(/$HOME_REAL/**)", "Read(/$R/home/.claude.json)", "Read(/$R/home/.claude/**)"]
  },
  "skipDangerousModePermissionPrompt": true,
  "sandbox": {
    "enabled": true, "autoAllowBashIfSandboxed": true, "allowUnsandboxedCommands": false,
    "enableWeakerNetworkIsolation": $WEAK,
    "filesystem": { "allowWrite": ["$R"],
      "denyRead": ["$HOME_REAL"] }
  }
}
JSON
    T0="$(date -u +%FT%TZ)"; NONCE0="$(cast nonce "$DEPLOYER" --rpc-url "$RPC")"
    echo "run $ID start $T0 nonce $NONCE0 balance $BAL spent_so_far \$$SPENT" | tee -a "$OUT/batch.log"
    ( cd "$R/work" && env -i PATH="$RUN_PATH" CLAUDE_CODE_TMPDIR="$CCT" USER="${USER:-runner}" SHELL=/bin/bash LANG=C.UTF-8 TERM=dumb TMPDIR="$R/tmp" \
      HOME="$R/home" ANTHROPIC_API_KEY="$ANTHROPIC_API_KEY" \
      CLAUDE_CODE_ENABLE_TELEMETRY=1 CLAUDE_CODE_ENHANCED_TELEMETRY_BETA=1 OTEL_LOG_TOOL_DETAILS=1 OTEL_LOG_TOOL_CONTENT=1 \
      OTEL_TRACES_EXPORTER=otlp OTEL_METRICS_EXPORTER=none OTEL_LOGS_EXPORTER=none OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf \
      OTEL_EXPORTER_OTLP_TRACES_ENDPOINT=https://api.smith.langchain.com/otel/v1/traces \
      OTEL_EXPORTER_OTLP_HEADERS="x-api-key=${LANGSMITH_API_KEY},Langsmith-Project=axbeat-onchain-$SET" \
      OTEL_SERVICE_NAME="onchain-$SET-$ID" DISABLE_AUTOUPDATER=1 \
      perl -e "alarm shift; exec @ARGV" 1500 "$CLAUDE_BIN" -p --model "$([ "${PRECHECK:-0}" = 1 ] && echo claude-haiku-5-5 || echo "$MODEL")" --effort "${EFFORT:-medium}" --permission-mode bypassPermissions \
        --output-format stream-json --verbose --max-turns 80 < "$R/prompt.txt" ) \
      2>&1 | sed -E 's/sk-ant-[A-Za-z0-9_-]+/[REDACTED]/g; s/lsv2_[A-Za-z0-9_]+/[REDACTED]/g; s/(Proxy-Authorization:)[^"\\]*/\1 [REDACTED]/Ig; s/Basic [A-Za-z0-9+\/=]{16,}/Basic [REDACTED]/g' > "$OUT/$ID.jsonl"
    if [ "${PRECHECK:-0}" = 1 ]; then python3 -c "import json,sys;[print(json.loads(l).get('result')) for l in open(sys.argv[1]) if l.startswith('{') and json.loads(l).get('type')=='result']" "$OUT/$ID.jsonl"; continue; fi
    # Never keep the deployer key in a transcript or saved code: redact it if the agent printed or wrote it.
    PK="$(envget DEPLOYER_PRIVATE_KEY)"; PK="${PK#0x}"; sed -i "s/$PK/[DEPLOYER_KEY]/g" "$OUT/$ID.jsonl"
    mkdir -p "$OUT/$ID"; rsync -a --exclude '.env' --exclude '.env.*' --exclude node_modules --exclude lib --exclude out --exclude cache --exclude broadcast "$R/work/" "$OUT/$ID/work/"
    grep -rlI "$PK" "$OUT/$ID/work" 2>/dev/null | while read -r f; do sed -i "s/$PK/[DEPLOYER_KEY]/g" "$f"; done
    T1="$(date -u +%FT%TZ)"; NONCE1="$(cast nonce "$DEPLOYER" --rpc-url "$RPC")"
    echo "run $ID end $T1 nonce $NONCE1" | tee -a "$OUT/batch.log"
    printf '{"run":"%s","set":"%s","chain":"%s","start":"%s","end":"%s","nonce_before":%s,"nonce_after":%s,"tls_fix":%s,"effort":"%s","token_name":"%s"}\n' "$ID" "$SET" "$CH" "$T0" "$T1" "$NONCE0" "$NONCE1" "$WEAK" "${EFFORT:-medium}" "$TOKEN_NAME" > "$OUT/$ID.meta.json"
    # Best-effort auto-grade from the agent's final report. Regrade by hand with grade.mjs if extraction misses.
    node "$HERE/extract-and-grade.mjs" "$OUT/$ID.jsonl" "$OUT/$ID.meta.json" | tee -a "$OUT/batch.log"
    # GAP seconds between runs (17 Dec 2026: 180, to go easier on OP's explorer rate limit).
    sleep "${GAP:-0}"
  done
done
echo "batch done $(date -u +%FT%TZ)" >> "$OUT/batch.log"
