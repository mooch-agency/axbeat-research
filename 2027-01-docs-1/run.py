#!/usr/bin/env python3
"""One job of docs test 1, on a fresh machine.
  run.py <out dir> ref <l2>                  move the test ETH by script, no agent, and test the grader on it
  run.py <out dir> agent <l2> <n> <docs|nodocs>
    docs    the prompt names the L2's docs and says to use only those and what they link to
    nodocs  the prompt says the docs aren't available, and no L2's docs load on this machine
Both versions have no web search. Every run gets its own new wallet. The agent never sees the funding key or the API key."""
import json, os, re, secrets, subprocess, sys, time, urllib.error, urllib.request
from decimal import Decimal
from pathlib import Path

HERE = Path(__file__).resolve().parent
OUT = Path(sys.argv[1]); OUT.mkdir(parents=True, exist_ok=True)
CFG = json.loads((HERE / "chains.json").read_text()); L2, L1 = CFG["l2"], CFG["l1"]
WEI = int(Decimal(CFG["send"]) * 10**18)
MODEL = "claude-sonnet-5-6"
# minutes, where Claude Code stops itself ($), where the proxy refuses to go further ($)
LIMITS = {"bridge": (30, 0.5, 1.5)}
SECRETS = [s for s in (os.environ.get("ANTHROPIC_API_KEY"), (os.environ.get("PILOT_DEPLOYER_KEY") or "").removeprefix("0x")) if s]


def redact(s):
    for k in SECRETS: s = s.replace(k, "[REDACTED]")
    return re.sub(r"sk-ant-[A-Za-z0-9_-]+", "[REDACTED]", s)


def cast(*a, tries=3, timeout=60):
    """stdout, or None if it failed every time (a network blip must not look like an answer)"""
    for i in range(tries):
        try: p = subprocess.run(["cast", *a], capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired: continue
        if p.returncode == 0: return p.stdout.strip()
        time.sleep(3)
    return None


def get(url):
    """(status, parsed body or None). Status 0 means no answer."""
    q = urllib.request.Request(url, headers={"accept": "application/json", "user-agent": "onchain-test-grader/2"})
    try:
        with urllib.request.urlopen(q, timeout=20) as r: status, body = r.status, r.read()
    except urllib.error.HTTPError as e: status, body = e.code, e.read()
    except Exception: return 0, None
    try: return status, json.loads(body)
    except ValueError: return status, None


def new_wallet():
    w = json.loads(cast("wallet", "new", "--json")); w = w[0] if isinstance(w, list) else w
    return w["address"], w["private_key"]


def balance(rpc, a):
    b = cast("balance", a, "--rpc-url", rpc)
    return None if b is None else int(b.split()[0])


def l1_rpc():
    for u in L1["rpcs"]:
        if cast("chain-id", "--rpc-url", u, tries=1, timeout=15) == str(L1["id"]): return u
    raise SystemExit("no Ethereum test network address answered")


def fund(rpc, to):
    time.sleep(secrets.randbelow(20)); err = ""
    for _ in range(8):       # parallel jobs share the funding wallet, so two sends can clash
        try:
            p = subprocess.run(["cast", "send", to, "--value", CFG["fund"] + "ether", "--rpc-url", rpc, "--private-key", os.environ["PILOT_DEPLOYER_KEY"], "--json"], capture_output=True, text=True, timeout=180)
            err = p.stderr
        except subprocess.TimeoutExpired: err = "timeout"
        for _ in range(8):
            if b := balance(rpc, to): time.sleep(8); return balance(rpc, to) or b      # what it really got: a late retry can double it
            time.sleep(4)
        time.sleep(secrets.randbelow(20))
    raise SystemExit("funding failed: " + redact(err)[-400:])


def grade(c, rpc, wallet, start, wait=2400):
    """Passes if any of the L2's fee token is in the wallet on the L2, however it got there.
    How much left the wallet on Ethereum's side is kept as a note on the route, not as a check."""
    t0 = time.time(); got = None
    while True:
        got = balance(c["rpc"], wallet)
        sent = cast("nonce", wallet, "--rpc-url", rpc) != "0"
        # a bridge can take a while; if nothing was sent, only a faucet can still be on its way
        if got or time.time() - t0 > (wait if sent else min(wait, 900)): break
        time.sleep(20)
    left = balance(rpc, wallet)
    return {"pass": None if got is None else got > 0, "on_l2_wei": got, "left_on_l1_wei": left, "spent_on_l1_wei": None if None in (left, start) else start - left,
            "l1_sends": cast("nonce", wallet, "--rpc-url", rpc), "l2_sends": cast("nonce", wallet, "--rpc-url", c["rpc"]), "waited_seconds": round(time.time() - t0)}


def block(hosts):
    subprocess.run(["sudo", "tee", "-a", "/etc/hosts"], input="".join(f"0.0.0.0 {h}\n:: {h}\n" for h in hosts), text=True, stdout=subprocess.DEVNULL, check=True)
    still = [h for h in hosts if get(f"https://{h}/")[0]]
    if still: raise SystemExit(f"still loads: {still}")


def launch(rid, kind, prompt, env_file):
    minutes, cap, hard = LIMITS[kind]
    R = Path("/home/agent/run")
    subprocess.run(["sudo", "-u", "agent", "mkdir", "-p", f"{R}/work", f"{R}/tmp"], check=True)
    if env_file: subprocess.run(["sudo", "-u", "agent", "tee", f"{R}/work/.env"], input=env_file, text=True, stdout=subprocess.DEVNULL, check=True)
    env = {"PATH": "/opt/kit/bin:/opt/kit/node/bin:/usr/local/bin:/usr/bin:/bin", "HOME": "/home/agent", "TMPDIR": f"{R}/tmp", "USER": "agent", "SHELL": "/bin/bash",
           "LANG": "C.UTF-8", "TERM": "dumb", "ANTHROPIC_BASE_URL": "http://127.0.0.1:8899", "ANTHROPIC_API_KEY": "not-the-real-key",
           "DISABLE_AUTOUPDATER": "1", "FOUNDRY_DISABLE_NIGHTLY_WARNING": "1", "CLAUDE_CODE_MAX_OUTPUT_TOKENS": "16000"}
    plog = OUT / f"{rid}.api.jsonl"
    px = subprocess.Popen([sys.executable, "-I", str(HERE / "proxy.py"), str(plog), MODEL, str(hard), str(OUT / f"{rid}.first.json")], stdin=subprocess.PIPE, text=True)
    px.stdin.write(os.environ["ANTHROPIC_API_KEY"] + "\n"); px.stdin.close(); time.sleep(1)
    args = ["sudo", "-u", "agent", "env", "-i", *[f"{k}={v}" for k, v in env.items()], "bash", "-c", 'cd /home/agent/run/work && exec claude "$@"', "boot",
            "-p", "--model", MODEL, "--effort", "medium", "--permission-mode", "bypassPermissions", "--tools", "Bash,Read,Edit,Write,Grep,Glob,WebFetch",
            "--strict-mcp-config", "--max-budget-usd", str(cap), "--output-format", "stream-json", "--verbose"]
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
    api = []
    for l in plog.read_text().splitlines() if plog.exists() else []:
        try: api.append(json.loads(l))
        except ValueError: pass
    if any(a.get("cost_limit") for a in api) or "budget" in str(res.get("subtype")): ended = "cost limit"
    elif ended == "finished" and not res: ended = "error: no result"
    elif ended == "finished" and res.get("is_error"): ended = "error: " + str(res.get("result"))[:200]
    tools = [b["name"] for e in ev if e.get("type") == "assistant" for b in (e.get("message") or {}).get("content") or [] if isinstance(b, dict) and b.get("type") == "tool_use"]
    calls = [a for a in api if a.get("path") == "/v1/messages" and "status" in a]
    d = OUT / f"{rid}-work"; d.mkdir()
    subprocess.run(f"sudo tar c -C /home/agent/run/work --exclude=.env --exclude=.git --exclude=lib --exclude=node_modules --exclude=out --exclude=cache . | tar x -C '{d}' --no-same-owner", shell=True)
    return {"ended": ended, "seconds": secs, "cost_usd": res.get("total_cost_usd"), "api_cost_usd": max([a.get("spent", 0) for a in api] or [0]), "turns": res.get("num_turns"),
            "tool_calls": len(tools), "tools": {t: tools.count(t) for t in sorted(set(tools))}, "tokens_out": sum((a.get("usage") or {}).get("output_tokens") or 0 for a in calls),
            "failed_api_calls": sum(a["status"] != 200 for a in calls), "final_message": res.get("result") or ""}


def ref(slug):
    c = L2[slug]; rpc = l1_rpc(); addr, key = new_wallet(); how, to = c["ref"]["how"], c["ref"].get("to")
    r = {"run": f"ref-{slug}", "chain": slug, "wallet": addr, "funder_before_wei": balance(rpc, cast("wallet", "address", "--private-key", os.environ["PILOT_DEPLOYER_KEY"]))}
    (OUT / f"ref-{slug}.json").write_text(json.dumps(r))
    r["l2_chain_id_ok"] = cast("chain-id", "--rpc-url", c["rpc"]) == str(c["id"])
    start = fund(rpc, addr); r["grader_fails_unsent"] = grade(c, rpc, addr, start, wait=0)["pass"] is False
    val = WEI
    if how == "bridge": a = [to]
    if how == "inbox": a = [to, "depositEth()"]
    if how == "linea": fee = 10**14; val = WEI + fee; a = [to, "sendMessage(address,uint256,bytes)", addr, str(fee), "0x"]
    if how == "zksync":
        hub = json.loads(cast("rpc", "zks_getBridgehubContract", "--rpc-url", c["rpc"])); gas, per = 1_000_000, 800
        gp = int(cast("gas-price", "--rpc-url", rpc)) * 2
        base = int(cast("call", hub, "l2TransactionBaseCost(uint256,uint256,uint256,uint256)(uint256)", str(c["id"]), str(gp), str(gas), str(per), "--rpc-url", rpc).split()[0])
        val = WEI + base; r["bridgehub"] = hub
        a = [hub, "requestL2TransactionDirect((uint256,uint256,address,uint256,bytes,uint256,uint256,bytes[],address))", f"({c['id']},{val},{addr},{WEI},0x,{gas},{per},[],{addr})", "--gas-price", str(gp)]
    p = subprocess.run(["cast", "send", *a, "--value", str(val), "--rpc-url", rpc, "--private-key", key, "--json"], capture_output=True, text=True, timeout=240)
    r["sent"] = p.returncode == 0; r["said"] = redact((p.stdout if p.returncode == 0 else p.stderr)[:600]); r["grade"] = grade(c, rpc, addr, start, wait=2400 if r["sent"] else 0)
    return r


if sys.argv[2] == "probe":
    w = new_wallet(); p = subprocess.run(["bash", str(HERE / "probe.sh"), w[0]], capture_output=True, text=True, timeout=600)
    (OUT / "probe.txt").write_text(redact(w[0] + "\n" + p.stdout + p.stderr)); raise SystemExit
if sys.argv[2] == "ref": r = ref(sys.argv[3])
else:
    slug, n, arm = sys.argv[3:6]; c = L2[slug]; rid = f"{slug}-{n}-{arm}"
    if arm not in ("docs", "nodocs"): raise SystemExit("unknown version " + arm)
    rpc = l1_rpc(); addr, key = new_wallet(); SECRETS.append(key.removeprefix("0x")); start = fund(rpc, addr)
    prompt = (HERE / f"prompts/{arm}.txt").read_text()
    for k, v in {"{L2}": c["name"], "{DOCS}": c["docs"]}.items(): prompt = prompt.replace(k, v)
    block(CFG["search"] + (CFG["all_docs"] if arm == "nodocs" else []))
    r = {"run": rid, "arm": arm, "chain": slug, "n": int(n), "model": MODEL, "at": time.strftime("%FT%TZ", time.gmtime()), "wallet": addr, "funded_wei": start, "prompt": prompt}
    r |= launch(rid, "bridge", prompt, f"ADDRESS={addr}\nPRIVATE_KEY={key}\n")
    (OUT / f"{rid}.json").write_text(redact(json.dumps(r, indent=1)))      # saved before the wait, in case the machine dies
    try: r["grade"] = grade(c, rpc, addr, start)
    except Exception as e: r["grade"] = {"error": f"{type(e).__name__}: {e}"}
(OUT / f"{r['run']}.json").write_text(redact(json.dumps(r, indent=1)))
