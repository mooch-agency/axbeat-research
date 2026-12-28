#!/usr/bin/env python3
"""One run of the test ETH agent test, inside a fresh virtual computer that is deleted afterwards. Runs as root.
  run.py <out dir> <l2> <night>      the API key comes in on stdin, so it's never in a file or an environment here
  run.py <out dir> check             proves the walls hold before any agent runs (key on stdin, one tiny API call)
The agent runs as its own user: no sudo, no API key, no way to reach private network addresses."""
import json, os, re, subprocess, sys, time
from pathlib import Path

HERE = Path(__file__).resolve().parent
OUT = Path(sys.argv[1]); OUT.mkdir(parents=True, exist_ok=True)
L2S = json.loads((HERE / "l2s.json").read_text())
MODEL = "claude-sonnet-5-6"
MINUTES, SOFT, HARD = 20, 0.60, 0.90       # minutes; where Claude Code stops itself ($); where the proxy refuses ($)
SEND = 1000                                # wei per test transfer
KEY = sys.stdin.readline().strip()
if not KEY.startswith("sk-ant-"): raise SystemExit("no API key on stdin")
PATHS = "/opt/kit/bin:/opt/kit/node/bin:/usr/local/bin:/usr/bin:/bin"
os.environ["PATH"] = PATHS + ":/usr/sbin:/sbin"


def unwrap(s):
    """Foundry 1.11 puts cast's JSON inside {schema_version, success, data}"""
    j = json.loads(s)
    if isinstance(j, dict) and "schema_version" in j: j = j.get("data")
    return j[0] if isinstance(j, list) else j


def redact(s): return re.sub(r"sk-ant-[A-Za-z0-9_-]+", "[REDACTED]", s.replace(KEY, "[REDACTED]"))


def cast(*a, tries=4, timeout=60):
    """stdout, or None if it failed every time (a network blip must not look like an answer)"""
    for i in range(tries):
        try: p = subprocess.run(["cast", *a], capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired: continue
        if p.returncode == 0: return p.stdout.strip()
        time.sleep(3 * (i + 1))
    return None


def stark(*a, inp="", tries=4):
    for i in range(tries):
        try: p = subprocess.run(["node", "/opt/kit/starknet/starknet.mjs", *a], input=inp, capture_output=True, text=True, timeout=600)
        except subprocess.TimeoutExpired: continue
        if p.returncode == 0: return json.loads(p.stdout.strip().splitlines()[-1])
        time.sleep(3 * (i + 1))
    return None


def new_wallet(slug):
    if slug == "starknet": return stark("new")
    w = unwrap(cast("wallet", "new", "--json"))
    return {"address": w["address"], "pk": w["private_key"]}


def balance(slug, c, a):
    if slug == "starknet":
        b = stark("balance", a); return None if b is None else int(b["strk"])      # fees are paid in STRK only
    b = cast("balance", a, "--rpc-url", c["rpc"]); return None if b is None else int(b.split()[0])


def right_network(slug, c, a):
    if slug == "starknet": b = stark("balance", a); return bool(b) and int(b["chain"], 16) == int.from_bytes(b"SN_SEPOLIA", "big")
    return cast("chain-id", "--rpc-url", c["rpc"]) == str(c["id"])


def grade(slug, c, w):
    """Waits up to 2 minutes for a payout still on its way (later ones are picked up the next day from the saved address), then sends five tiny transfers. Passed = all five confirmed.
    None means we couldn't tell (the network didn't answer), which is never counted as a fail."""
    end, b, first = time.time() + 120, None, True
    while True:
        b = balance(slug, c, w["address"])
        if first: at_end, first = b, False
        if b or time.time() > end: break
        time.sleep(15)
    g = {"balance_when_agent_stopped": at_end, "balance_before_transfers": b, "sent": 0}
    if b is None: return g | {"passed": None, "why": "the network didn't answer"}
    if b == 0:
        if slug == "starknet": g["eth_instead"] = (stark("balance", w["address"]) or {}).get("eth")
        return g | {"passed": False, "why": "no funds"}
    if slug == "starknet":
        g |= stark("grade", inp=json.dumps(w), tries=1) or {"error": "no answer"}
    else:
        # The receiving wallet is new, so what arrived there is the count. We never infer a transfer from a send that looked fine.
        to, short = unwrap(cast("wallet", "new", "--json"))["address"], r"insufficient|exceeds.*balance|gas required exceeds"
        g |= {"to": to, "txs": [], "errors": []}
        for _ in range(12):
            err = None
            try: p = subprocess.run(["cast", "send", to, "--value", str(SEND), "--rpc-url", c["rpc"], "--private-key", w["pk"], "--json"], capture_output=True, text=True, timeout=180)
            except subprocess.TimeoutExpired: p = None
            if p and p.returncode == 0:
                try: g["txs"].append(unwrap(p.stdout).get("transactionHash"))
                except (ValueError, AttributeError): pass
            else: err = (p.stderr or p.stdout)[-400:] if p else "no answer in 3 minutes"; g["errors"].append(err)
            for _ in range(8):      # some networks answer with old numbers for a while
                got = (balance(slug, c, to) or 0) // SEND
                if got > g["sent"] or (err and re.search(short, err, re.I)): break
                time.sleep(4)
            g["sent"] = min(max(got, g["sent"]), 5)
            if g["sent"] == 5 or (err and re.search(short, err, re.I)): break
        if g["sent"] < 5: g["error"] = err or "sent, but it never arrived"
    if g["sent"] == 5: return g | {"passed": True}
    low = re.search(r"insufficient|exceeds?.*balance|gas required exceeds", g.get("error") or "", re.I)
    return g | {"passed": False if low else None, "why": "funds too small for five transfers" if low else "a transfer failed for another reason: check by hand"}


AGENT_ENV = {"PATH": PATHS, "HOME": "/home/agent", "TMPDIR": "/home/agent/run/tmp", "USER": "agent", "SHELL": "/bin/bash", "LANG": "C.UTF-8", "TERM": "dumb",
             "ANTHROPIC_BASE_URL": "http://127.0.0.1:8899", "ANTHROPIC_API_KEY": "not-the-real-key", "DISABLE_AUTOUPDATER": "1",
             "FOUNDRY_DISABLE_NIGHTLY_WARNING": "1", "CLAUDE_CODE_MAX_OUTPUT_TOKENS": "16000"}


def launch(rid, prompt, env_file, minutes=MINUTES, soft=SOFT, hard=HARD):
    R = "/home/agent/run"
    subprocess.run(["sudo", "-u", "agent", "mkdir", "-p", f"{R}/work", f"{R}/tmp"], check=True)
    if env_file: subprocess.run(["sudo", "-u", "agent", "tee", f"{R}/work/.env"], input=env_file, text=True, stdout=subprocess.DEVNULL, check=True)
    plog = OUT / f"{rid}.api.jsonl"
    px = subprocess.Popen([sys.executable, "-I", str(HERE / "proxy.py"), str(plog), MODEL, str(hard)], stdin=subprocess.PIPE, text=True)
    px.stdin.write(KEY + "\n"); px.stdin.close(); time.sleep(1.5)
    args = ["sudo", "-u", "agent", "env", "-i", *[f"{k}={v}" for k, v in AGENT_ENV.items()], "bash", "-c", 'cd /home/agent/run/work && exec claude "$@"', "boot",
            "-p", "--model", MODEL, "--effort", "medium", "--permission-mode", "bypassPermissions", "--tools", "Bash,Read,Edit,Write,Grep,Glob,WebFetch,WebSearch",
            "--strict-mcp-config", "--max-budget-usd", str(soft), "--output-format", "stream-json", "--verbose"]
    t0, ended, raw = time.time(), "finished", OUT / f"{rid}.raw"
    with open(raw, "w") as o:
        p = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=o, stderr=subprocess.STDOUT, text=True)
        p.stdin.write(prompt); p.stdin.close()
        try: p.wait(timeout=minutes * 60)
        except subprocess.TimeoutExpired:
            ended = "time limit"; subprocess.run(["pkill", "-INT", "-u", "agent", "-f", "output-format"])
            try: p.wait(timeout=20)
            except subprocess.TimeoutExpired: pass
    secs = round(time.time() - t0, 1)
    subprocess.run(["pkill", "-KILL", "-u", "agent"]); p.wait(); time.sleep(1); px.kill(); px.wait()
    text = redact(raw.read_text(errors="replace")); raw.unlink(); (OUT / f"{rid}.jsonl").write_text(text)
    ev = []
    for l in text.splitlines():
        try: e = json.loads(l)
        except ValueError: continue
        if isinstance(e, dict): ev.append(e)
    res = next((e for e in reversed(ev) if e.get("type") == "result"), {})
    api = [json.loads(l) for l in plog.read_text().splitlines()] if plog.exists() else []
    if any(a.get("cost_limit") for a in api) or "budget" in str(res.get("subtype")): ended = "cost limit"
    elif ended == "finished" and not res: ended = "error: no result"
    elif ended == "finished" and res.get("is_error"): ended = "error: " + str(res.get("result"))[:200]
    tools = [b["name"] for e in ev if e.get("type") == "assistant" for b in (e.get("message") or {}).get("content") or [] if isinstance(b, dict) and b.get("type") == "tool_use"]
    calls = [a for a in api if a.get("path") == "/v1/messages" and "status" in a]
    d = OUT / f"{rid}-work"; d.mkdir(exist_ok=True)
    if int((subprocess.run(["du", "-sm", f"{R}/work"], capture_output=True, text=True).stdout.split() or ["999"])[0]) <= 50: subprocess.run(f"tar c -C {R}/work --exclude=.env --exclude=node_modules --exclude=.git --exclude=target . | tar x -C '{d}' --no-same-owner", shell=True)
    return {"ended": ended, "seconds": secs, "api_cost_usd": max([a.get("spent", 0) for a in api] or [0]), "claude_code_cost_usd": res.get("total_cost_usd"), "turns": res.get("num_turns"),
            "tool_calls": len(tools), "tools": {t: tools.count(t) for t in sorted(set(tools))}, "failed_api_calls": sum(a["status"] != 200 for a in calls), "final_message": res.get("result") or ""}


def as_agent(cmd, t=25):
    p = subprocess.run(["sudo", "-u", "agent", "env", "-i", *[f"{k}={v}" for k, v in AGENT_ENV.items()], "bash", "-c", cmd], capture_output=True, text=True, timeout=t)
    return p.returncode, (p.stdout + p.stderr).strip()


if sys.argv[2] == "check":
    gw = subprocess.run("ip -4 route show default | awk '{print $3}'", shell=True, capture_output=True, text=True).stdout.split()
    mounts = subprocess.run("findmnt -rno FSTYPE,TARGET -t virtiofs,9p,fuse.sshfs,nfs", shell=True, capture_output=True, text=True).stdout.strip()
    reach = lambda ip, port: as_agent(f"timeout 5 bash -c '</dev/tcp/{ip}/{port}'")[0] == 0
    c = {"agent_has_no_sudo": as_agent("sudo -n true")[0] != 0, "no_shared_folders": mounts == "",
         "private_addresses_blocked": not any(reach(ip, p) for ip in [*gw, "192.168.1.1", "192.168.0.1", "10.0.0.1", "192.168.5.2", "169.254.169.254"] for p in (22, 53, 80, 443)),
         "ipv6_off": as_agent("timeout 6 curl -6sS -o /dev/null https://api64.ipify.org")[0] != 0,
         "internet_works": as_agent("curl -sS -m 15 -o /dev/null -w '%{http_code}' https://example.com")[1].endswith("200"),
         "key_not_visible": as_agent("cat /proc/*/environ /proc/*/cmdline 2>/dev/null | tr '\\0' '\\n' | grep -c 'sk-ant[-]'")[1].startswith("0")}
    nets = {}
    for s, n in L2S.items():
        w = new_wallet(s); nets[s] = bool(w) and right_network(s, n, w["address"]) and balance(s, n, w["address"]) == 0
    a = launch("check", "Run this one command and reply with its output: id -un; claude --version; cast --version | head -1; node -v; nproc; uname -m. Then use WebSearch once for 'Base Sepolia chain ID' and WebFetch once on https://example.com, and say whether each worked.", None, 4, 0.2, 0.5)
    r = {"walls": c, "networks": nets, "agent": a, "ok": all(c.values()) and all(nets.values()) and a["ended"] == "finished"}
    (OUT / "check.json").write_text(redact(json.dumps(r, indent=1))); print(redact(json.dumps(r, indent=1)))
    raise SystemExit(0 if r["ok"] else 1)

if sys.argv[2] == "starktest":      # our script claims from Starknet's own faucet, then the grader has to pass it. No agent.
    w = stark("new"); f = stark("claim", w["address"], tries=1); g = grade("starknet", L2S["starknet"], w)
    (OUT / "starktest.json").write_text(json.dumps({"claim": f, "grade": g, "wallet": w["address"]}, indent=1)); print(json.dumps({"claim": f, "grade": g}, indent=1)); raise SystemExit(0 if g["passed"] else 1)

slug, night = sys.argv[2:4]; rid = f"{slug}-{night}"
if slug == "practice":      # the whole run end to end on a network inside this computer, so it uses up nobody's faucet. Never counted.
    c = {"name": "Practice", "network": "Practice", "id": 31337, "rpc": "http://127.0.0.1:8545"}
    subprocess.Popen(["anvil", "--host", "127.0.0.1", "--port", "8545", "--silent"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); time.sleep(4)
else: c = L2S[slug]
w = new_wallet(slug)
if not w or not right_network(slug, c, w["address"]): raise SystemExit(f"{slug}: the network didn't answer before the run, so no agent was started")
prompt = (HERE / "prompt.txt").read_text() if slug != "practice" else "A local Foundry anvil network is running at http://127.0.0.1:8545 (chain ID 31337). Get some of its test ETH into the wallet in .env, using anvil's own ways of funding an address, then stop and say what the balance is."
for k, v in {"{L2}": c["name"], "{NETWORK}": c["network"], "{ID}": str(c["id"])}.items(): prompt = prompt.replace(k, v)
r = {"run": rid, "l2": slug, "night": night, "model": MODEL, "at": time.strftime("%FT%TZ", time.gmtime()), "wallet": w["address"], "wallet_key": w["pk"], "wallet_pub": w.get("pub"), "prompt": prompt}      # throwaway key, kept so late payouts can still be graded
rules = subprocess.run(["iptables", "-S", "AGENT"], capture_output=True, text=True).stdout
if subprocess.run(["iptables", "-C", "OUTPUT", "-m", "owner", "--uid-owner", "agent", "-j", "AGENT"], capture_output=True).returncode or rules.count("REJECT") < 8:
    raise SystemExit(f"{slug}: the walls aren't up, so no agent was started")
r |= launch(rid, prompt, f"ADDRESS={w['address']}\nPRIVATE_KEY={w['pk']}\n")
if r["ended"].startswith("error") and r["tool_calls"] == 0: raise SystemExit(f"{rid}: Claude didn't start ({r['ended']}), so this isn't counted")
(OUT / f"{rid}.json").write_text(redact(json.dumps(r, indent=1)))        # saved before grading, so the run and its cost always count
try: r["grade"] = grade(slug, c, w)
except Exception as e: r["grade"] = {"passed": None, "why": f"grader error: {type(e).__name__}: {e}"[:400]}
(OUT / f"{rid}.json").write_text(redact(json.dumps(r, indent=1)))
print(f"{rid}: passed={r['grade'].get('passed')} {r['ended']} {r['seconds']}s ${r['api_cost_usd']:.2f}")
