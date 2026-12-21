#!/usr/bin/env bash
# Launch the AXBeat full run (Base, OP, Arbitrum x 25), detached, with the Mac kept awake for exactly as long
# as the batch runs. caffeinate -dimsu: no display/idle/disk sleep; -s (system sleep) only holds on AC power.
# Closing the lid still sleeps the Mac. Resume after an interruption with START=<round> ./run-full.sh.
cd "$(dirname "$0")"
mkdir -p runs/run3
CHAINS="base optimism arbitrum" N="${N:-25}" SET=run3 START="${START:-1}" GAP="${GAP:-180}" NAME_OFFSET="${NAME_OFFSET:-300}" \
  nohup caffeinate -dimsu ./batch.sh >> runs/run3/nohup.log 2>&1 &
echo "started pid $! (log: runs/run3/batch.log)"
