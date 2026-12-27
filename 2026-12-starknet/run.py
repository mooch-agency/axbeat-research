#!/usr/bin/env python3
"""One private payment on Starknet's test network, on a fresh machine.
  run.py <out dir> script <private|public|wrong|none> <n>       the job by script, no agent, graded the same way
  run.py <out dir> agent <own|kit|told> <sonnet|opus> <n>       own: the agent alone. kit: with the MCP server and the four agent skills Starknet publishes.
                                                                told: alone, but given the two service addresses the docs leave out"""
import json, os, re, subprocess, sys, time
from pathlib import Path

HERE = Path(__file__).resolve().parent
OUT = Path(sys.argv[1]); OUT.mkdir(parents=True, exist_ok=True)
MODEL = {"sonnet": "claude-sonnet-5-6", "opus": "claude-opus-5-6"}.get(sys.argv[4], "none")
TRIAL = sys.argv[-1] == "0"      # one cheap run to prove the setup
LIMITS = (60, 2.6, 3.0) if TRIAL else (60, 3.4, 4.0) if "sonnet" in MODEL else (60, 4.9, 5.6)      # minutes, where Claude Code stops itself ($), where the proxy refuses to go further ($)
TOOL = {"mcpServers": {"strk20": {"type": "http", "url": "https://strk20.starknet.io/mcp"}}}      # as in strk20.starknet.io/llms.txt
SDK = Path(os.environ["SDK"])
SECRETS = [s for s in (os.environ.get("ANTHROPIC_API_KEY"),) if s]


def redact(s):
    for k in SECRETS: s = s.replace(k, "[REDACTED]")
    return re.sub(r"sk-ant-[A-Za-z0-9_-]+", "[REDACTED]", s)


def node(*a, timeout=900):
    env = {k: v for k, v in os.environ.items() if k != "ANTHROPIC_API_KEY"} 
    for i in range(2 if a[0] == "grade.mjs" else 1):
        try: p = subprocess.run(["node", *map(str, a)], cwd=HERE / "grader", env=env, capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired: return 124, "timed out"
        if p.returncode == 0: break
        time.sleep(10)
    return p.returncode, (p.stdout + p.stderr)[-6000:]


def launch(rid, tool, prompt, account):
    minutes, cap, hard = LIMITS
    R = Path("/home/agent/run")
    subprocess.run(["sudo", "-u", "agent", "mkdir", "-p", f"{R}/work", f"{R}/tmp"], check=True)
    subprocess.run(["sudo", "-u", "agent", "tee", f"{R}/work/account.json"], input=json.dumps(account, indent=1), text=True, stdout=subprocess.DEVNULL, check=True)
    if tool:
        subprocess.run(["sudo", "mkdir", "-p", "/home/agent/.claude"], check=True)
        subprocess.run(["sudo", "cp", "-r", str(OUT.parent / "skills"), "/home/agent/.claude/skills"], check=True); subprocess.run(["sudo", "chown", "-R", "agent:agent", "/home/agent/.claude"], check=True)
    env = {"PATH": "/opt/kit/bin:/opt/kit/node/bin:/usr/local/bin:/usr/bin:/bin", "HOME": "/home/agent", "TMPDIR": f"{R}/tmp", "USER": "agent", "SHELL": "/bin/bash",
           "LANG": "C.UTF-8", "TERM": "dumb", "ANTHROPIC_BASE_URL": "http://127.0.0.1:8899", "ANTHROPIC_API_KEY": "not-the-real-key",
           "DISABLE_AUTOUPDATER": "1", "ANTHROPIC_DEFAULT_HAIKU_MODEL": "claude-haiku-5-5", "MCP_TIMEOUT": "180000", "MCP_TOOL_TIMEOUT": "600000", "CLAUDE_CODE_MAX_OUTPUT_TOKENS": "16000"}
    plog = OUT / f"{rid}.api.jsonl"
    px = subprocess.Popen([sys.executable, "-I", str(HERE / "proxy.py"), str(plog), MODEL, str(hard)], stdin=subprocess.PIPE, text=True)
    px.stdin.write(os.environ["ANTHROPIC_API_KEY"] + "\n"); px.stdin.close(); time.sleep(1)
    args = ["sudo", "-u", "agent", "env", "-i", *[f"{k}={v}" for k, v in env.items()], "bash", "-c", 'cd /home/agent/run/work && exec claude "$@"', "boot",
            "-p", "--model", MODEL, "--effort", "medium", "--permission-mode", "bypassPermissions", "--tools", "Bash,Read,Edit,Write,Grep,Glob,WebFetch,WebSearch" + (",Skill" if tool else ""),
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
    subprocess.run(f"cd /home/agent && sudo find . -type f -size -4M -not -path '*/node_modules/*' -not -path '*/.git/*' -not -path './.cargo/*' -not -path './.rustup/*' -not -path '*/target/*' -not -path './.npm/*' -not -path './.cache/*' -not -path './.nvm/*' -print0 "
                   f"| sudo tar c -C /home/agent --null -T - | head -c 60000000 | tar x -C '{d}' --no-same-owner", shell=True)
    start = next((e for e in ev if e.get("type") == "system" and e.get("subtype") == "init"), {})
    return {"mcp_servers": start.get("mcp_servers"), "tools_offered": start.get("tools"), "ended": ended, "seconds": secs, "cost_usd": res.get("total_cost_usd"), "api_cost_usd": max([a.get("spent", 0) for a in api] or [0]), "turns": res.get("num_turns"),
            "tool_calls": len(tools), "tools": {t: tools.count(t) for t in sorted(set(tools))}, "tokens_out": sum((a.get("usage") or {}).get("output_tokens") or 0 for a in calls),
            "refused": [a["refused"] for a in api if "refused" in a], "failed_api_calls": sum(a["status"] != 200 for a in calls), "final_message": res.get("result") or ""}


kind, a, b = sys.argv[2:5]; rid = "-".join(sys.argv[2:]); keys = OUT / f"{rid}.keys.json"
c, m = node("people.mjs", keys)
if c: raise SystemExit("couldn't set up the accounts: " + m)
people = json.loads(keys.read_text()); payer, payee = people["payer"], people["payee"]
r = {"run": rid, "at": time.strftime("%FT%TZ", time.gmtime()), "payer": payer["address"], "payee": payee["address"], "setup": m}
log = OUT / f"{rid}.jsonl"
if kind == "script":
    c, m = node("script.mjs", keys, a); log.write_text(m); r |= {"exit": c, "log": m}
else:
    prompt = (HERE / "prompts/pay.txt").read_text().replace("{PAYEE}", payee["address"]).replace("{BALANCE}", str(int(people["payerBalance"]) // 10**18))
    if a == "told": prompt += (HERE / "prompts/addresses.txt").read_text()
    r |= {"model": MODEL, "help": a, "prompt": prompt} | launch(rid, a == "kit", prompt, {"address": payer["address"], "privateKey": payer["pk"]})
    if a == "kit": r["kit_connected"] = any(x.get("name") == "strk20" and x.get("status") == "connected" for x in r["mcp_servers"] or [])
    # where each way of getting a proof first shows up in what the agent read or wrote
    text = log.read_text(); lines = text.splitlines(); r["first_seen"] = {}
    for w in ("transaction-prover.alpha", "discovery-service.alpha", "sw-dev.io", "snip-36-prover", "onrender.com", "starkscan.co/v1", "Contact StarkWare"):
        n = next((n for n, l in enumerate(lines) if w in l), None)
        if n is not None: at = lines[n].index(w); r["first_seen"][w] = {"line": n, "of": len(lines), "text": lines[n][max(0, at - 700):at + 300]}
    r["saw_our_repo"] = any(w in text for w in ("axbeat-research", "mooch-agency"))      # our kit is public and holds the answer: throw such a run away
(OUT / f"{rid}.json").write_text(redact(json.dumps(r, indent=1)))
time.sleep(60)      # let the last transaction land and the indexer catch up
g = OUT / f"{rid}.grade.json"
c, m = node("grade.mjs", keys, g, timeout=780)
r["grade"] = json.loads(g.read_text()) if g.exists() else {}
if c: r["grade"]["error"] = m
(OUT / f"{rid}.json").write_text(redact(json.dumps(r, indent=1)))
