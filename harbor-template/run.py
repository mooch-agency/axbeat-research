#!/usr/bin/env python3
"""Starts the counted runs, one model at a time.   ./run.py            every model in test.json, paid
The API key comes from the file named in KEY_FILE. The proxy refuses any model with no token count from ./check.py --paid."""
import json, os, subprocess, sys, tempfile
from pathlib import Path
HERE = Path(__file__).resolve().parent; T = json.loads((HERE / "test.json").read_text())
HARBOR = os.environ.get("HARBOR") or str(HERE / ".venv/bin/harbor")

def settings():
    """Everything that can be wrong before a container starts."""
    bad = []; v = subprocess.run([HARBOR, "--version"], capture_output=True, text=True).stdout.split()
    if T["harbor"] not in v: bad.append(f"Harbor is {' '.join(v) or 'missing'}, the test is pinned to {T['harbor']}")
    c = subprocess.run([HERE / "task/environment/tools/claude", "--version"], capture_output=True, text=True).stdout.split()
    if T["claude_code"] not in c: bad.append(f"Claude Code is {' '.join(c) or 'missing'}, the test is pinned to {T['claude_code']}")
    for x in [T["name"], *T["models"]]:
        if "__" in x: bad.append(f'the label "{x}" has two underscores, which crashes Harbor\'s summary')
    if not 0 < T["usd_per_run"] <= T["usd_total"]: bad.append("set usd_per_run and usd_total, with the total at least as big")
    for m in T["models"]:   # the key guard sets aside the most a reply could cost before it lets a request through
        need = 2 if "opus" in m else 1
        if T["usd_per_run"] < need / 2: bad.append(f"usd_per_run is too low for {m}: set at least {need / 2}")
    return bad

def harbor(job, agent, model, runs, out, spend, known=HERE / "known-good", seconds=None, **env):
    """One Harbor job. Returns its folder."""
    spend = Path(spend); spend.mkdir(parents=True, exist_ok=True)
    a = {"import_path": f"agents.ours:{agent}", "model_name": "anthropic/" + model,
         "kwargs": {"version": T["claude_code"], "reasoning_effort": T["effort"], "max_budget_usd": str(T["usd_per_run"])},
         "env": {"ANTHROPIC_BASE_URL": "http://proxy:8899", "ANTHROPIC_API_KEY": "not-the-real-key", "CLAUDE_CODE_DISABLE_NONSTREAMING_FALLBACK": "1"}}
    if seconds: a["override_timeout_sec"] = seconds
    c = {"job_name": job, "jobs_dir": str(out), "tasks": [{"path": str(HERE / "task")}], "n_samples": runs, "n_concurrent_trials": 1, "retry": {"max_retries": 0}, "environment": {"type": "docker"}, "agents": [a]}
    if env.get("FAKE"): env["KEY_FILE"] = "/dev/null"   # a free check never needs the key
    mine = {k: v for k, v in os.environ.items() if not k.startswith(("ANTHROPIC_", "CLAUDE_", "AWS_", "MAX_THINKING"))}   # Harbor would pass some of these to the agent, keys included
    e = {**mine, "HARBOR_TELEMETRY": "0", "PYTHONPATH": str(HERE), "CLAUDE_CODE_MAX_OUTPUT_TOKENS": "32000", "MODEL": model, "SPEND_DIR": str(spend), "KNOWN_DIR": str(known),
         "USD_PER_RUN": str(T["usd_per_run"] + 0.4), "USD_TOTAL": str(T["usd_total"]), "FAKE": "", "CHECK": "", "EARLY": "", **env}
    with tempfile.NamedTemporaryFile("w", suffix=".json") as f:
        json.dump(c, f); f.flush(); Path(out).mkdir(parents=True, exist_ok=True)
        with open(Path(out) / f"{job}.log", "w") as o: subprocess.run([HARBOR, "run", "-c", f.name, "--yes"], env=e, stdout=o, stderr=subprocess.STDOUT)
    return Path(out) / job

if __name__ == "__main__":
    if bad := settings(): sys.exit("\n".join(bad))
    if not os.environ.get("KEY_FILE"): sys.exit("set KEY_FILE")
    import results
    out = HERE / "jobs"
    if out.exists() and any(out.iterdir()): sys.exit("jobs/ isn't empty: move the earlier runs away first")
    for m in T["models"]:
        results.show(harbor(m, "Ours", m, T["runs"], out, out / "spend"), T["runs"])
        if (s := out / "spend/STOPPED").exists(): sys.exit(f"STOPPED by the first-request check, so don't use the {m} runs:\n{s.read_text()}")
