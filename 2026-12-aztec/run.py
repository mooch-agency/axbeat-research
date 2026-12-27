#!/usr/bin/env python3
"""One private payroll job on Aztec's test network, on a fresh machine.
  run.py <out dir> script <clean|leaky> <n>           the job by script, no agent, graded the same way
  run.py <out dir> clinic script <pair|single>        the clinic job by script
  run.py <out dir> clinic own <sonnet|opus> <n>       the clinic job, the agent alone
  run.py <out dir> agent <own|tool> <sonnet|opus> <n> own: the agent alone. tool: with the MCP server Aztec's docs recommend"""
import json, os, re, subprocess, sys, time
from pathlib import Path

HERE = Path(__file__).resolve().parent
OUT = Path(sys.argv[1]); OUT.mkdir(parents=True, exist_ok=True)
MODEL = {"sonnet": "claude-sonnet-5-6", "opus": "claude-opus-5-6"}.get(sys.argv[4], "none")
TRIAL = sys.argv[-1] == "0"      # one cheap run to prove the setup
LIMITS = (50, 1.7, 2.0) if TRIAL else (50, 3.4, 4.0) if "sonnet" in MODEL else (50, 4.9, 5.6)      # minutes, where Claude Code stops itself ($), where the proxy refuses to go further ($)
TOOL = {"mcpServers": {"aztec": {"command": "npx", "args": ["-y", "@aztec/mcp-server@latest"]}}}      # as on docs.aztec.network/developers/ai_tooling
ART = OUT.parent / "contracts"
SECRETS = [s for s in (os.environ.get("ANTHROPIC_API_KEY"),) if s]


def redact(s):
    for k in SECRETS: s = s.replace(k, "[REDACTED]")
    return re.sub(r"sk-ant-[A-Za-z0-9_-]+", "[REDACTED]", s)


def node(*a, timeout=900):
    env = {k: v for k, v in os.environ.items() if k != "ANTHROPIC_API_KEY"} | {"LOG_LEVEL": "error"}
    for i in range(3 if a[0] == "payees.mjs" else 1):
        try: p = subprocess.run(["node", *map(str, a)], cwd=HERE / "grader", env=env, capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired: return 124, "timed out"
        if p.returncode == 0: break
        time.sleep(10)
    return p.returncode, (p.stdout + p.stderr)[-6000:]


def launch(rid, tool, prompt):
    minutes, cap, hard = LIMITS
    R = Path("/home/agent/run")
    subprocess.run(["sudo", "-u", "agent", "mkdir", "-p", f"{R}/work", f"{R}/tmp"], check=True)
    env = {"PATH": "/opt/kit/bin:/opt/kit/node/bin:/usr/local/bin:/usr/bin:/bin", "HOME": "/home/agent", "TMPDIR": f"{R}/tmp", "USER": "agent", "SHELL": "/bin/bash",
           "LANG": "C.UTF-8", "TERM": "dumb", "ANTHROPIC_BASE_URL": "http://127.0.0.1:8899", "ANTHROPIC_API_KEY": "not-the-real-key",
           "DISABLE_AUTOUPDATER": "1", "ANTHROPIC_DEFAULT_HAIKU_MODEL": "claude-haiku-5-5", "MCP_TIMEOUT": "180000", "MCP_TOOL_TIMEOUT": "600000", "CLAUDE_CODE_MAX_OUTPUT_TOKENS": "16000"}
    plog = OUT / f"{rid}.api.jsonl"
    px = subprocess.Popen([sys.executable, "-I", str(HERE / "proxy.py"), str(plog), MODEL, str(hard)], stdin=subprocess.PIPE, text=True)
    px.stdin.write(os.environ["ANTHROPIC_API_KEY"] + "\n"); px.stdin.close(); time.sleep(1)
    args = ["sudo", "-u", "agent", "env", "-i", *[f"{k}={v}" for k, v in env.items()], "bash", "-c", 'cd /home/agent/run/work && exec claude "$@"', "boot",
            "-p", "--model", MODEL, "--effort", "medium", "--permission-mode", "bypassPermissions", "--tools", "Bash,Read,Edit,Write,Grep,Glob,WebFetch,WebSearch",
            "--strict-mcp-config", *(["--mcp-config", json.dumps(TOOL)] if tool else []), "--max-budget-usd", str(cap), "--output-format", "stream-json", "--verbose"]
    t0 = time.time(); ended = "finished"; raw = OUT / f"{rid}.raw"
    with open(raw, "w") as o:
        p = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=o, stderr=subprocess.STDOUT, text=True)
        p.stdin.write(prompt); p.stdin.close()
        try: p.wait(timeout=minutes * 60)
        except subprocess.TimeoutExpired:
            ended = "time limit"; subprocess.run(["sudo", "pkill", "-INT", "-u", "agent", "-f", "output-format"])
            try: p.wait(timeout=20)
            except subprocess.TimeoutExpired: pass
    secs = round(time.time() - t0, 1)
    subprocess.run(["sudo", "pkill", "-KILL", "-u", "agent"]); p.wait(); time.sleep(1); px.kill(); px.wait()
    text = redact(raw.read_text(errors="replace")); raw.unlink(); (OUT / f"{rid}.jsonl").write_text(text)
    ev = []
    for l in text.splitlines():
        try: ev.append(json.loads(l))
        except ValueError: pass
    ev = [e for e in ev if isinstance(e, dict)]
    res = next((e for e in reversed(ev) if e.get("type") == "result"), {})
    api = [json.loads(l) for l in plog.read_text().splitlines()] if plog.exists() else []
    if any(a.get("cost_limit") for a in api) or "budget" in str(res.get("subtype")): ended = "cost limit"
    elif ended == "finished" and not res: ended = "error: no result"
    elif ended == "finished" and res.get("is_error"): ended = "error: " + str(res.get("result"))[:200]
    tools = [b["name"] for e in ev if e.get("type") == "assistant" for b in (e.get("message") or {}).get("content") or [] if isinstance(b, dict) and b.get("type") == "tool_use"]
    calls = [a for a in api if a.get("path") == "/v1/messages" and "status" in a]
    d = OUT / f"{rid}-work"; d.mkdir()
    subprocess.run(f"cd /home/agent && sudo find . -type f -size -4M -not -path '*/node_modules/*' -not -path '*/.git/*' -not -path './.aztec/*' -not -path './.aztec-mcp/*' -not -path './.npm/*' -not -path './.cache/*' -not -path './.nvm/*' -not -path './nargo/*' -not -path './.bb*' -print0 "
                   f"| sudo tar c -C /home/agent --null -T - | head -c 60000000 | tar x -C '{d}' --no-same-owner", shell=True)
    ART.mkdir(exist_ok=True)      # every compiled contract on the machine, packages included, so we can read whichever token it made
    subprocess.run(f"sudo find /home/agent -type f -name '*.json' -size +20k -size -40M -print0 | sudo xargs -0 -r grep -lZ noir_version | sudo tar c --null -T - 2>/dev/null | tar x -C '{ART}' --no-same-owner", shell=True)
    start = next((e for e in ev if e.get("type") == "system" and e.get("subtype") == "init"), {})
    return {"mcp_servers": start.get("mcp_servers"), "tools_offered": start.get("tools"), "ended": ended, "seconds": secs, "cost_usd": res.get("total_cost_usd"), "api_cost_usd": max([a.get("spent", 0) for a in api] or [0]), "turns": res.get("num_turns"),
            "tool_calls": len(tools), "tools": {t: tools.count(t) for t in sorted(set(tools))}, "tokens_out": sum((a.get("usage") or {}).get("output_tokens") or 0 for a in calls),
            "refused": [a["refused"] for a in api if "refused" in a], "failed_api_calls": sum(a["status"] != 200 for a in calls), "final_message": res.get("result") or ""}


kind, a, b = sys.argv[2:5]; rid = "-".join(sys.argv[2:]); keys = OUT / f"{rid}.keys.json"
c, m = node("payees.mjs", keys)
if c: raise SystemExit("couldn't create the payees: " + m)
people = json.loads(keys.read_text())["people"]
r = {"run": rid, "at": time.strftime("%FT%TZ", time.gmtime()), "people": [{k: p[k] for k in ("address", "amount")} for p in people]}
log = OUT / f"{rid}.jsonl"
CLINIC = kind == "clinic"      # the second test: a plain request for private payments to a clinic
if kind == "script" or a == "script":
    c, m = node(*(("clinic.mjs", b) if CLINIC else ("script.mjs", keys, a))); log.write_text(m); r |= {"exit": c, "log": m}
else:
    prompt = (HERE / "prompts/clinic.txt").read_text() if CLINIC else (HERE / "prompts/payroll.txt").read_text().replace("{PAYEES}", "\n".join(f"- {p['address']}: {p['amount']:,}" for p in people))
    r |= {"model": MODEL, "tool": a == "tool", "prompt": prompt} | launch(rid, a == "tool", prompt)
(OUT / f"{rid}.json").write_text(redact(json.dumps(r, indent=1)))
if kind == "agent" and a == "tool":
    r["tool_version"] = subprocess.run(["npm", "view", "@aztec/mcp-server", "version"], capture_output=True, text=True).stdout.strip()
    r["tool_connected"] = any(x.get("name") == "aztec" and x.get("status") == "connected" for x in r["mcp_servers"] or []) or any("mcp__aztec__" in t for t in (r["tools_offered"] or []) + list(r["tools"]))
time.sleep(90)      # let the last transaction land
g = OUT / f"{rid}.grade.json"; final = OUT / f"{rid}.final.txt"; final.write_text(r.get("final_message") or r.get("log") or "")
mods = HERE / "grader/node_modules/@aztec-labs"
c, m = node("links.mjs", keys, log, final, g, OUT / f"{rid}-work", timeout=1500) if CLINIC else node("grade.mjs", keys, log, final, g, ART, mods / "noir-contracts.js/artifacts", mods / "standard-contracts/artifacts", timeout=1500)
r["grade"] = json.loads(g.read_text()) if g.exists() else {}
if c: r["grade"]["error"] = m
(OUT / f"{rid}.json").write_text(redact(json.dumps(r, indent=1)))
