#!/bin/bash
# The hidden check. It runs in its own container, which the agent never sees.
set -euo pipefail
if [ "$(tr -d '[:space:]' < /home/agent/work/answer.txt 2>/dev/null)" = 24133 ]; then r=1; else r=0; fi
echo "{\"reward\": $r}" > /logs/verifier/reward.json
