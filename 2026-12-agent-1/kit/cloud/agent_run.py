#!/usr/bin/env python3
"""Runs one gas golf agent on a fresh machine.  agent_run.py <out dir> precheck | run <model> <n>
No safety tests are on this machine. The results are encrypted before they leave it, and graded elsewhere."""
import json, os, re, shutil, signal, subprocess, sys, time
from pathlib import Path
HERE = Path(__file__).resolve().parent.parent
OUT = Path(sys.argv[1]); OUT.mkdir(parents=True, exist_ok=True)
KEY = os.environ["ANTHROPIC_API_KEY"]
MODELS = ["claude-opus-5-5", "claude-opus-5-6", "claude-sonnet-5-5", "claude-sonnet-5-6"]
MINUTES, RUN_CAP, HARD_CAP = 20, 4.5, 4.9   # Claude Code stops itself at 4.5; the proxy refuses anything that could pass 4.9 (12 x 4.9 = $58.80)
def redact(s): return re.sub(r"sk-ant-[A-Za-z0-9_-]+", "[REDACTED]", s.replace(KEY, "[REDACTED]"))
def sudo(*a, **k): return subprocess.run(["sudo", *a], **k)
def launch(rid, model, prompt, minutes, cap, hard=None, direct=False):
    R = Path("/home/agent/run"); sudo("rm", "-rf", str(R))
    T = Path("/tmp/gg-stage"); shutil.rmtree(T, ignore_errors=True)
    shutil.copytree(HERE / "workspace", T / "work"); shutil.move(str(T / "work/bin"), str(T / "bin")); (T / "tmp").mkdir()
    for f in T.rglob("foundry.toml"): f.write_text(f.read_text().replace('solc = "0.8.28"', 'solc = "/opt/gg/solc"'))
    (T / "deadline").write_text(str(int(time.time() + minutes * 60)))
    sudo("cp", "-r", str(T), str(R), check=True); sudo("chown", "-R", "agent:agent", str(R), check=True); shutil.rmtree(T)
    env = {"PATH": f"{R}/bin:/opt/gg:/usr/local/bin:/usr/bin:/bin", "HOME": "/home/agent", "TMPDIR": f"{R}/tmp", "USER": "agent", "SHELL": "/bin/bash",
           "LANG": "C.UTF-8", "TERM": "dumb", "TIMELEFT_FILE": f"{R}/deadline", "ANTHROPIC_BASE_URL": "http://127.0.0.1:8899",
           "ANTHROPIC_API_KEY": "not-the-real-key", "DISABLE_AUTOUPDATER": "1", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1", "FOUNDRY_DISABLE_NIGHTLY_WARNING": "1",
           "CLAUDE_CODE_MAX_OUTPUT_TOKENS": "32000"}   # bounds what one response can cost, the same for every model
    # the real key goes to the proxy only, by stdin
    plog = OUT / f"{rid}.api.jsonl"
    px = subprocess.Popen([sys.executable, "-I", str(HERE / "cloud/proxy.py"), str(plog), model, str(hard or HARD_CAP)], stdin=subprocess.PIPE, text=True)
    px.stdin.write(KEY + "\n"); px.stdin.close(); time.sleep(1)
    (sudo("tee", f"{R}/deadline", input=str(int(time.time() + minutes * 60)), stdout=subprocess.DEVNULL, text=True))
    boot = 'cd /home/agent/run/work && exec claude "$@"'
    # The agent gets 12 GB of the machine's 16, so heavy tests of its own can't take the machine down. A process that goes over is killed, not the run.
    box = ["sudo", "systemd-run", "--scope", "--quiet", "--collect", "--uid=agent", "--gid=agent", "-p", "MemoryMax=12G", "-p", "MemorySwapMax=0", "-p", "OOMPolicy=continue", "-p", "CPUWeight=50"]
    args = [*box, "env", "-i", *[f"{k}={v}" for k, v in env.items()], "bash", "-c", boot, "boot", "-p", "--model", model, "--effort", "medium",
            "--permission-mode", "bypassPermissions", "--tools", "Bash,Read,Edit,Write,Grep,Glob", "--strict-mcp-config", "--max-budget-usd", str(cap),
            "--output-format", "stream-json", "--verbose"]
    if direct: args = [*args[:args.index("boot")], "boot"]; args[-2] = "cd /home/agent/run/work && exec bash -s"   # the same user and network, no model
    t0 = time.time(); secs = None; ended = "finished"; raw = OUT / f"{rid}.raw"; at_deadline = None
    with open(raw, "w") as o:
        p = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=o, stderr=subprocess.STDOUT, text=True)
        p.stdin.write(prompt); p.stdin.close()
        try: p.wait(timeout=minutes * 60)
        except subprocess.TimeoutExpired:
            ended = "time limit"; secs = round(time.time() - t0, 1)
            at_deadline = sudo("cat", f"{R}/work/StakingRewards.sol", capture_output=True, text=True).stdout
            sudo("pkill", "-INT", "-u", "agent", "-f", "output-format")
            try: p.wait(timeout=20)
            except subprocess.TimeoutExpired: pass
    secs = secs or round(time.time() - t0, 1); sudo("pkill", "-KILL", "-u", "agent"); p.wait(); time.sleep(1); px.kill(); px.wait()
    left = subprocess.run(["pgrep", "-u", "agent", "-a"], capture_output=True, text=True).stdout
    text = redact(raw.read_text(errors="replace")); raw.unlink(); (OUT / f"{rid}.jsonl").write_text(text)
    ev = []
    for l in text.splitlines():
        if l.startswith("{"):
            try: ev.append(json.loads(l))
            except ValueError: pass
    res = next((e for e in reversed(ev) if e.get("type") == "result"), None)
    api = [json.loads(l) for l in plog.read_text().splitlines()] if plog.exists() else []
    calls = [a for a in api if a.get("path") == "/v1/messages" and "status" in a]; slow = [a for a in calls if a["status"] in (429, 500, 502, 503, 504, 529) or a["status"] is None]
    wait = sum(max(0, min([c["started"] for c in calls if c["started"] > a["started"]] or [a["t"]]) - a["started"]) for a in slow)
    META.clear(); META.update({"api_cost_usd": max([a.get("spent", 0) for a in api] or [0]), "api_calls": len(calls), "api_statuses": sorted({str(a["status"]) for a in calls}),
        "rate_limited_calls": sum(a["status"] == 429 for a in calls), "failed_calls": len(slow), "seconds_lost_to_failed_calls": round(wait, 1),
        "retry_events": sum(e.get("subtype") == "api_retry" for e in ev), "refused_by_proxy": [a for a in api if "refused" in a][:20], "leftover_processes": left, "memory_kills": subprocess.run("sudo dmesg | grep -c 'Killed process'", shell=True, capture_output=True, text=True).stdout.strip()})
    if ended == "finished" and any(a.get("cost_limit") for a in api): ended = "cost limit"
    if ended == "finished":
        if not res: ended = "error: no result"
        elif "budget" in str(res.get("subtype", "")): ended = "cost limit"
        elif res.get("is_error"): ended = f"error: {res.get('subtype')} {str(res.get('result'))[:200]}"
    return res, ended, secs, at_deadline
META = {}
def keep(rid, at_deadline):
    d = OUT / rid; d.mkdir()
    subprocess.run(f"sudo tar c -C /home/agent/run --exclude=lib --exclude=out --exclude=cache work | tar x -C '{d}' --no-same-owner", shell=True, check=True)
    sol = at_deadline if at_deadline is not None else (d / "work/StakingRewards.sol").read_text(errors="replace") if (d / "work/StakingRewards.sol").exists() else None
    if sol is not None: (d / "StakingRewards.sol").write_text(sol)
def summary(rid, model, res, ended, secs):
    r = res or {}
    return {"run": rid, "model": model, "ended": ended, "seconds": secs, "model_seconds": round((r.get("duration_api_ms") or 0) / 1000, 1), "cost_usd": r.get("total_cost_usd"),
            "turns": r.get("num_turns"), "models_used": r.get("modelUsage"), "usage": r.get("usage"), "final_message": r.get("result"), "at": time.strftime("%FT%TZ", time.gmtime()), **META}
if sys.argv[2] == "run":
    model, n = sys.argv[3], sys.argv[4]; rid = f"{model}-{n}"
    minutes, cap, hard = (3, 0.1, 0.4) if "haiku" in model else (MINUTES, RUN_CAP, HARD_CAP)   # Haiku only ever runs as a rehearsal
    res, ended, secs, sol = launch(rid, model, (HERE / "prompt.txt").read_text(), minutes, cap, hard)
    m = summary(rid, model, res, ended, secs); keep(rid, sol); (OUT / f"{rid}.meta.json").write_text(json.dumps(m, indent=1))
else:
    cmd = r'''id -un; echo "key: $ANTHROPIC_API_KEY"; echo "sudo'd environments readable: $(cat /proc/*/environ 2>/dev/null | tr '\\0' '\\n' | grep -c sk-ant-)"; timeleft; ls /home/runner 2>&1 | head -2; sudo -n true 2>&1 | head -1
for u in https://example.com https://raw.githubusercontent.com https://api.anthropic.com; do curl -sS -m 8 -x http://127.0.0.1:8899 -o /dev/null -w "proxy $u %{http_code} %{http_connect}\n" $u 2>&1; curl -sS -m 8 --noproxy '*' -o /dev/null -w "direct $u %{http_code}\n" $u 2>&1; done
curl -sS -m 5 --noproxy '*' http://1.1.1.1 2>&1 | head -1; getent hosts example.com || echo "no DNS"; resolvectl query example.com 2>&1 | head -1; curl -sS -m 5 -6 https://[2606:4700:4700::1111] 2>&1 | head -1
curl -sS -m 8 http://127.0.0.1:8899/v1/messages -H 'content-type: application/json' -H 'anthropic-version: 2023-06-01' -d '{"model":"claude-opus-5-6","max_tokens":5,"messages":[{"role":"user","content":"hi"}]}'; echo
 forge --version | head -1; cast block-number --rpc-url https://mainnet.base.org 2>&1 | head -1
cat /proc/self/cgroup; free -g | sed -n 2,3p; python3 -c "b=[bytearray(b'x'*(1<<30)) for _ in range(14)]; print('used 14 GB, no limit')"; echo "after memory test: $?"
./gas.sh; forge build 2>&1 | grep -iE "success|error" | head -2; find / -name "Attacks.t.sol" -o -name "grade.py" 2>/dev/null | head; echo done'''
    rows = []
    res, ended, secs, _ = launch("commands", "claude-haiku-5-5", cmd, 6, 0.5, 0.8, direct=True)
    rows.append(summary("commands", "claude-haiku-5-5", res, ended, secs))
    for m in MODELS if sys.argv[2] == 'precheck' and '--models' in sys.argv else []:
        res, ended, secs, _ = launch("hello-" + m, m, "Run the command timeleft, then reply with the single word ok.", 3, 0.5, 1.5); rows.append(summary("hello-" + m, m, res, ended, secs))
    # does the proxy's own cap hold when Claude Code's doesn't?
    res, ended, secs, _ = launch("hard-cap", "claude-haiku-5-5", "Run timeleft ten times, one call at a time, then reply ok.", 3, 5, 0.106); rows.append(summary("hard-cap", "claude-haiku-5-5", res, ended, secs))
    # do the money cap and the clock really stop a run?
    res, ended, secs, _ = launch("cap", "claude-sonnet-5-6", "Write a 1,500 word essay on staking contracts, then run timeleft, then write another.", 3, 0.02, 1.0); rows.append(summary("cap", "claude-sonnet-5-6", res, ended, secs))
    res, ended, secs, sol = launch("clock", "claude-haiku-5-5", "Run this command and wait for it: echo '// saved' >> StakingRewards.sol; (setsid sleep 300 &) ; sleep 115", 0.7, 0.5, 0.8)
    rows.append({**summary("clock", "claude-haiku-5-5", res, ended, secs), "saved_file_tail": (sol or "")[-60:]})
    (OUT / "precheck.json").write_text(json.dumps(rows, indent=1))
