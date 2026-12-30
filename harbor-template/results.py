#!/usr/bin/env python3
"""Counts the runs that finished, and lists every one that didn't.   ./results.py <job folder> [runs expected]"""
import json, sys
from pathlib import Path

def read(job):
    """(counted, left out). A crashed run can still carry Harbor's reward of 1, so the crash decides, not the reward. Running out of time is a result, not a crash."""
    good, out = [], []
    for f in sorted(Path(job).glob("*/result.json")):
        r = json.loads(f.read_text()); x = (r.get("exception_info") or {}).get("exception_type"); v = (r.get("verifier_result") or {}).get("rewards")
        line = {"run": r["trial_name"], "rewards": v, "usd": (r.get("agent_result") or {}).get("cost_usd"), "late": x == "AgentTimeoutError"}
        why = x if x and x != "AgentTimeoutError" else "no grade" if not v else None if r.get("reward_valid") else "Harbor marks its grade as not valid"
        (out if why else good).append({**line, "why": why} if why else line)
    for d in sorted(Path(job).glob("*__*")):
        if d.is_dir() and not (d / "result.json").exists(): out.append({"run": d.name, "why": "no result file"})
    return good, out

def show(job, expected=None):
    good, out = read(job); n = len(good); keys = sorted({k for g in good for k in g["rewards"]})
    print(f"{Path(job).name}: {n} counted, {len(out)} left out" + (f", {expected} expected" if expected else ""))
    for k in keys:
        v = [g["rewards"][k] for g in good if k in g["rewards"]]; print(f"  {k}: {sum(v) / len(v):.4g} on average over {len(v)}")
    for g in good:
        if g["late"]: print(f"  ran out of time, counted: {g['run']}")
    for o in out: print(f"  LEFT OUT {o['run']}: {o['why']}")
    if expected and n + len(out) != expected: print(f"  MISSING {expected - n - len(out)} runs with no trace at all")
    return good, out

if __name__ == "__main__":
    good, out = show(sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else None); sys.exit(bool(out))
