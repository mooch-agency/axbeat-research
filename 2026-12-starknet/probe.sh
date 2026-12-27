#!/usr/bin/env bash
# Setup check, no agents: does the "both named in public" check work on payments we already made, and what do the docs say about it?
OUT="$1"; unset PILOT_DEPLOYER_KEY; H="$PWD/2026-12-starknet"
export RUNNER_TEMP; (cd "$RUNNER_TEMP"; git clone -q --depth 1 -b PRIVACY-0.14.3-RC.8 https://github.com/starkware-libs/starknet-privacy sp 2>/dev/null; cd sp/sdk; npm install --no-audit --no-fund >/dev/null 2>&1; npm run build >/dev/null)
export SDK="$RUNNER_TEMP/sp/sdk"

node $H/grader/links.mjs script-private-1 0x3a5c020858686d2846d084bc37aabdd9d9a75accdfa6c115abdfc021196d5f7 0x74bed3d26379ac2d5c9e679db2291c29ccb39b20c48df40030387dd807551bf 20251143 20251216 &
node $H/grader/links.mjs script-none-1 0x24394529574b94af6a7f81b8cb35efefc0b517f1fc0517bf20359edfa9d0cd7 0x643fcf313e01339616bd02001750547711a9ea3806781f696a24a093552bf7d 20251130 20251164 &
node $H/grader/links.mjs script-private-2 0x27b139c4e58c7815df8c8dab42112c860d981319b115ec44d54f88653798ca3 0x7e40f71efa30c531ce193e011aa6b8d53b9fb15168178b98b460a0c778b2e10 20251350 20251424 &
node $H/grader/links.mjs agent-kit-sonnet-0 0x519576d1506975b2fedf77c201a9dc83e971747813a1e527bc7ed9dc98bd298 0xa353736fc0ff4e89cbcc25d7172e70668ebc10c8787f39e7278c00bd814f12 20252556 20254135 &
wait
D=https://strk20.starknet.io; mkdir "$OUT/docs"
for p in docs/sdk/getting-started docs/sdk/transfer docs/sdk/deposit-transfer-surplus docs/sdk/deposit docs/sdk/register build docs/sdk/paymaster docs/sdk/execute; do curl -sSL -m 20 -o "$OUT/docs/$(echo $p | tr / _).md" $D/$p.md; done
for n in strk20-privacy strk20-privacy-sdk; do curl -sSL -m 20 -o "$OUT/docs/skill_$n.md" $D/.well-known/agent-skills/$n/SKILL.md; done
for p in overview architecture transaction-flow security paymasters; do curl -sSL -m 20 -o "$OUT/docs/sn_$p.md" https://docs.starknet.io/build/starknet-privacy/$p.md; done
curl -sSL -m 20 -o "$OUT/docs/sn_starkzap.md" https://docs.starknet.io/build/starkzap/privacy/strk20.md; curl -sSL -m 20 -o "$OUT/docs/mcp-llms.txt" $D/docs/llms.txt; wc -c "$OUT"/docs/*
