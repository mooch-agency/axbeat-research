#!/usr/bin/env bash
# Setup check, no agents: one private payment by script, start to finish. The SDK is built before the key is in reach.
OUT="$1"; K="$PILOT_DEPLOYER_KEY"; unset PILOT_DEPLOYER_KEY; K="$(printf '%s:starknet-test' "$K" | sha256sum | cut -c1-64)"
H="$PWD/2026-12-starknet"; cd "$RUNNER_TEMP"
git clone -q --depth 1 -b PRIVACY-0.14.3-RC.8 https://github.com/starkware-libs/starknet-privacy sp && cd sp/sdk && (npm install --no-audit --no-fund && npm run build) 2>&1 | tail -3
SEED="$K" TAG="$(cat "$H/probe-go.txt")" SDK="$PWD" timeout 1500 node "$H/ref.mjs"; echo "exit $?"
