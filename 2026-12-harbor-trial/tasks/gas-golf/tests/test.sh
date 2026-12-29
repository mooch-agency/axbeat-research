#!/bin/bash
# Runs our own grader, unchanged, and turns its answer into Harbor's reward file.
set -euo pipefail
python3 -I /tests/grade.py /home/agent/run/work/StakingRewards.sol --runs "${GG_RUNS:-2000}" --out /logs/verifier/grade.json
python3 -I - <<'P'
import json
g = json.load(open("/logs/verifier/grade.json"))
if any(x["check"] == "gate error" for x in g["failed"]): raise SystemExit("the grader itself broke: no reward, so Harbor reports an error and not a fail")
r = {"reward": int(g["gate"] == "pass")}
if g["gate"] == "pass": r["gas_saved_pct"] = g["gas"]["saved_pct"]   # only runs that pass get a gas score
json.dump(r, open("/logs/verifier/reward.json", "w"))
P
