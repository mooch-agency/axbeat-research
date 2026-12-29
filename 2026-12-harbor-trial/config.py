#!/usr/bin/env python3
"""Writes a Harbor job config.  config.py agents <model> <runs> | replay <shard> <shards>"""
import json, sys
from pathlib import Path
HERE = Path(__file__).resolve().parent; KIT = HERE.parent / "2026-12-agent-1"
base = {"jobs_dir": "jobs", "tasks": [{"path": "tasks/gas-golf"}], "n_concurrent_trials": 1, "retry": {"max_retries": 0}, "environment": {"type": "docker"}}
if sys.argv[1] == "agents":
    model, n = sys.argv[2], int(sys.argv[3])
    base |= {"job_name": model, "n_samples": n, "agents": [{"import_path": "agents.gg:GasGolfClaude", "model_name": "anthropic/" + model,
        "kwargs": {"version": "2.1.354", "reasoning_effort": "medium", "max_budget_usd": "4.5"},
        "env": {"ANTHROPIC_BASE_URL": "http://proxy:8899", "ANTHROPIC_API_KEY": "not-the-real-key"}}]}
else:
    k, n = int(sys.argv[2]), int(sys.argv[3])
    sols = sorted(KIT.glob("contracts/*.sol")) + sorted(KIT.glob("kit/variants/*/*.sol"))
    base |= {"job_name": f"replay-{k}", "n_concurrent_trials": 2, "agents": [{"import_path": "agents.gg:Replay", "model_name": str(s.relative_to(KIT)).replace("/", "__"), "kwargs": {"sol": str(s)}} for s in sols[k::n]]}
print(json.dumps(base, indent=1))
