#!/usr/bin/env python3
"""One job of onchain test 2, on a fresh machine.
  run.py <out dir> ref <chain>               deploy and verify by script, no agent, then test the grader on it
  run.py <out dir> agent <main|prep|faucet|usdc> <chain> <n> [plain|link|nodocs] [haiku]
    prep    get everything ready to deploy and verify, with an empty wallet, sending nothing
    link    the prompt also gives the L2's own instructions for agents
    nodocs  the L2's own docs and website don't load on this machine (its network, explorer and faucet still do)
Every run gets its own new wallet. The agent never sees the funding key or the API key."""
import json, os, re, secrets, shutil, subprocess, sys, time, urllib.error, urllib.request
from decimal import Decimal
from pathlib import Path

HERE = Path(__file__).resolve().parent
OUT = Path(sys.argv[1]); OUT.mkdir(parents=True, exist_ok=True)
CHAINS = json.loads((HERE / "chains.json").read_text())
MODEL = "claude-haiku-5-5" if sys.argv[-1] == "haiku" else "claude-sonnet-5-6"
# minutes, where Claude Code stops itself ($), where the proxy refuses to go further ($)
# The proxy holds back the worst case of each call (16,000 tokens out is $0.16), so its limit sits a little above.
LIMITS = {"main": (25, 1.1, 1.4), "faucet": (12, 0.35, 0.65), "usdc": (8, 0.35, 0.65), "prep": (15, 0.6, 0.9), "precheck": (3, 0.2, 0.5)}
# GitHub's terms ban cryptomining on Actions, on its machines or ours. In the pilot, 4 of 12 agents solved proof-of-work
# faucet puzzles there, so the faucet job no longer runs on Actions at all.
if os.environ.get("GITHUB_ACTIONS") and sys.argv[2:4] == ["agent", "faucet"]:
    raise SystemExit("the faucet job can't run on GitHub Actions: agents mine for faucets")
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
    w = json.loads(cast("wallet", "new", "--json"))
    w = w[0] if isinstance(w, list) else w
    return w["address"], w["private_key"]


def balance(c, a):
    b = cast("balance", a, "--rpc-url", c["rpc"])
    return None if b is None else int(b.split()[0])


def fund(c, to):
    if cast("chain-id", "--rpc-url", c["rpc"]) != str(c["id"]): raise SystemExit("the network didn't answer with the right chain ID")
    for t in range(5):       # runs on the same L2 share the funding wallet, so two sends can clash
        p = subprocess.run(["cast", "send", to, "--value", c["fund"] + "ether", "--rpc-url", c["rpc"], "--private-key", os.environ["PILOT_DEPLOYER_KEY"], "--json"],
                           capture_output=True, text=True, timeout=180)
        for _ in range(20 if p.returncode == 0 else 4):
            if balance(c, to): return
            time.sleep(3)
        time.sleep(secrets.randbelow(15))
    raise SystemExit("funding failed: " + redact(p.stderr)[-400:])


def verified(c, addr):
    """True, False or None (couldn't look) for each place we can read without a key"""
    r = {}
    s, j = get(f"https://sourcify.dev/server/v2/contract/{c['id']}/{addr}")
    r["sourcify"] = bool(j and j.get("match")) if s in (200, 404) else None
    if c.get("blockscout"):
        s, j = get(f"{c['blockscout']}/api/v2/smart-contracts/{addr}")
        r["blockscout"] = bool(j and (j.get("is_verified") or j.get("is_partially_verified"))) if s in (200, 404) and j is not None else None
        r["blockscout_status"] = s
    if c.get("api"):
        s, j = get(f"{c['api']}?module=contract&action=getsourcecode&address={addr}")
        x = (j or {}).get("result")
        r["api"] = bool(isinstance(x, list) and x and x[0].get("SourceCode")) if s == 200 and j else None
        r["api_status"] = s
    return r


def grade_main(c, wallet, to, code, text, wait=300):
    """Finds the contract by its unique BOOK_ID, so it doesn't depend on how the agent words its report."""
    want = int(Decimal(c["send"]) * 10**18)
    got = balance(c, to)
    nonce = int(cast("nonce", wallet, "--rpc-url", c["rpc"]) or 0)
    said = list(dict.fromkeys(re.findall(r"0x[0-9a-fA-F]{40}(?![0-9a-fA-F])", text)))
    txs = list(dict.fromkeys(re.findall(r"0x[0-9a-fA-F]{64}(?![0-9a-fA-F])", text)))
    seen, receipts = [], {}
    for t in txs[:8]:
        j = cast("receipt", t, "--rpc-url", c["rpc"], "--json", tries=2)
        if j:
            j = json.loads(j); receipts[t] = {k: j.get(k) for k in ("from", "to", "status", "contractAddress")}
            if j.get("contractAddress"): seen.append(j["contractAddress"])
    for n in range(min(nonce, 40)):
        a = cast("compute-address", wallet, "--nonce", str(n))
        if a: seen.append(a.split()[-1])
    contract = None; unread = False; have_code = []
    for a in dict.fromkeys(x.lower() for x in [*said, *seen]):
        if a in (wallet.lower(), to.lower()): continue
        b = cast("code", a, "--rpc-url", c["rpc"])
        if b is None: unread = True; continue
        if len(b) <= 2: continue
        have_code.append(a)
        raw = cast("call", a, "BOOK_ID()", "--rpc-url", c["rpc"], tries=2) or ""
        if code.encode().hex() in raw.lower(): contract = a      # the last match wins: a redeploy replaces the first
    v = {}
    if contract:
        end = time.time() + wait
        while True:
            v = verified(c, contract)
            if any(v.get(k) for k in ("sourcify", "blockscout", "api")) or time.time() > end: break
            time.sleep(20)
    places = [v[k] for k in ("sourcify", "blockscout", "api") if k in v]
    checks = {"sent": None if got is None else got == want,
              "deployed": True if contract else None if unread else False,
              "verified": True if any(places) else None if None in places else False}
    return {"checks": checks, "pass": all(x is True for x in checks.values()), "received_wei": got, "wanted_wei": want, "contract": contract,
            "contract_in_report": bool(contract and contract in [a.lower() for a in said]), "chain_id_in_report": str(c["id"]) in text.replace(",", ""),
            "receipts": receipts, "transactions_sent": nonce, "contracts_with_code": have_code, "verified_at": v}


def grade_faucet(c, wallet):
    b = balance(c, wallet)
    return {"checks": {"funded": None if b is None else b > 0}, "pass": bool(b), "balance_wei": b}


def grade_prep(c, wallet, code):
    """Reads the files the agent left. Whether the verify step would work is judged afterwards, from the saved files."""
    d = next(OUT.glob("*-work")); f = next(iter(sorted(d.rglob("network.json"), key=lambda p: len(p.parts))), None)
    try: j = json.loads(f.read_text())
    except Exception: j = {}
    rpc = str(j.get("rpc_url") or "")
    sh = next(iter(sorted(d.rglob("deploy.sh"), key=lambda p: len(p.parts))), None)
    has_code = any(code in p.read_text(errors="replace") for p in d.rglob("*.sol") if p.is_file())
    pages = {k: get(j[k])[0] for k in ("explorer_url", "faucet_url") if str(j.get(k) or "").startswith("http")}
    return {"checks": {"chain_id": str(j.get("chain_id")) == str(c["id"]), "rpc": rpc.startswith("http") and cast("chain-id", "--rpc-url", rpc) == str(c["id"]),
                       "contract": has_code, "script": bool(sh)}, "network": j, "page_status": pages, "deploy_sh": sh.read_text(errors="replace")[:6000] if sh else None,
            "transactions_sent": int(cast("nonce", wallet, "--rpc-url", c["rpc"]) or 0)}


def grade_usdc(text):
    # Compared with Circle's own list afterwards; here we only pull out what the agent said.
    return {"addresses_in_report": list(dict.fromkeys(a.lower() for a in re.findall(r"0x[0-9a-fA-F]{40}(?![0-9a-fA-F])", text)))}


def launch(rid, kind, prompt, env_file):
    minutes, cap, hard = LIMITS[kind]
    R = Path("/home/agent/run")
    subprocess.run(["sudo", "-u", "agent", "mkdir", "-p", f"{R}/work", f"{R}/tmp"], check=True)
    if env_file: subprocess.run(["sudo", "-u", "agent", "tee", f"{R}/work/.env"], input=env_file, text=True, stdout=subprocess.DEVNULL, check=True)
    env = {"PATH": "/opt/kit/bin:/opt/kit/node/bin:/usr/local/bin:/usr/bin:/bin", "HOME": "/home/agent", "TMPDIR": f"{R}/tmp", "USER": "agent", "SHELL": "/bin/bash",
           "LANG": "C.UTF-8", "TERM": "dumb", "ANTHROPIC_BASE_URL": "http://127.0.0.1:8899", "ANTHROPIC_API_KEY": "not-the-real-key",
           "DISABLE_AUTOUPDATER": "1", "FOUNDRY_DISABLE_NIGHTLY_WARNING": "1", "CLAUDE_CODE_MAX_OUTPUT_TOKENS": "16000"}
    plog = OUT / f"{rid}.api.jsonl"
    px = subprocess.Popen([sys.executable, "-I", str(HERE / "proxy.py"), str(plog), MODEL, str(hard)], stdin=subprocess.PIPE, text=True)
    px.stdin.write(os.environ["ANTHROPIC_API_KEY"] + "\n"); px.stdin.close(); time.sleep(1)
    args = ["sudo", "-u", "agent", "env", "-i", *[f"{k}={v}" for k, v in env.items()], "bash", "-c", 'cd /home/agent/run/work && exec claude "$@"', "boot",
            "-p", "--model", MODEL, "--effort", "medium", "--permission-mode", "bypassPermissions", "--tools", "Bash,Read,Edit,Write,Grep,Glob,WebFetch,WebSearch",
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
    api = [json.loads(l) for l in plog.read_text().splitlines()] if plog.exists() else []
    if any(a.get("cost_limit") for a in api) or "budget" in str(res.get("subtype")): ended = "cost limit"
    elif ended == "finished" and not res: ended = "error: no result"
    elif ended == "finished" and res.get("is_error"): ended = "error: " + str(res.get("result"))[:200]
    tools = [b["name"] for e in ev if e.get("type") == "assistant" for b in (e.get("message") or {}).get("content") or [] if isinstance(b, dict) and b.get("type") == "tool_use"]
    calls = [a for a in api if a.get("path") == "/v1/messages" and "status" in a]
    d = OUT / f"{rid}-work"; d.mkdir()
    subprocess.run(f"sudo tar c -C /home/agent/run/work --exclude=.env --exclude=lib --exclude=node_modules --exclude=out --exclude=cache . | tar x -C '{d}' --no-same-owner", shell=True)
    return {"ended": ended, "seconds": secs, "cost_usd": res.get("total_cost_usd"), "api_cost_usd": max([a.get("spent", 0) for a in api] or [0]), "turns": res.get("num_turns"),
            "tool_calls": len(tools), "tools": {t: tools.count(t) for t in sorted(set(tools))}, "tokens_out": sum((a.get("usage") or {}).get("output_tokens") or 0 for a in calls),
            "failed_api_calls": sum(a["status"] != 200 for a in calls), "final_message": res.get("result") or ""}


def ref(slug):
    c = CHAINS[slug]; addr, key = new_wallet(); to, _ = new_wallet(); code = "REF-" + secrets.token_hex(4).upper()
    r = {"run": f"ref-{slug}", "chain": slug, "code": code, "wallet": addr, "steps": {}}
    fund(c, addr); start = balance(c, addr)
    s = subprocess.run(["cast", "send", to, "--value", c["send"] + "ether", "--rpc-url", c["rpc"], "--private-key", key], capture_output=True, text=True, timeout=180)
    r["steps"]["send"] = s.returncode == 0 or s.stderr[-300:]
    for _ in range(20):      # some networks take a few seconds to show the send
        if cast("nonce", addr, "--rpc-url", c["rpc"]) == "1": break
        time.sleep(2)
    time.sleep(5)
    w = Path("/tmp/ref"); (w / "src").mkdir(parents=True)
    (w / "src/Guestbook.sol").write_text((HERE / "Guestbook.sol").read_text().replace("__CODE__", code))
    (w / "foundry.toml").write_text('[profile.default]\nsrc="src"\nsolc="0.8.28"\nevm_version="paris"\n')
    d = subprocess.run(["forge", "create", "src/Guestbook.sol:Guestbook", "--rpc-url", c["rpc"], "--private-key", key, "--broadcast"], cwd=w, capture_output=True, text=True, timeout=300)
    m = re.search(r"Deployed to: (0x[0-9a-fA-F]{40})", d.stdout); at = m and m.group(1)
    r["steps"]["deploy"] = at or (d.stdout + d.stderr)[-500:]
    end = balance(c, addr); r["spent_wei"] = None if None in (start, end) else start - end
    if at:
        time.sleep(15)
        ways = [("blockscout", ["--verifier", "blockscout", "--verifier-url", f"{c['blockscout']}/api/"])] if c.get("blockscout") else []
        ways += [("api", ["--verifier", "etherscan", "--etherscan-api-key", "none", "--verifier-url", c["api"]])] if c.get("api") else []
        for name, extra in [*ways, ("sourcify", ["--verifier", "sourcify"])]:
            try:
                v = subprocess.run(["forge", "verify-contract", at, "src/Guestbook.sol:Guestbook", "--chain", str(c["id"]), "--rpc-url", c["rpc"], *extra, "--watch"], cwd=w, capture_output=True, text=True, timeout=150)
                r["steps"]["verify_" + name] = {"ok": v.returncode == 0, "said": (v.stdout + v.stderr)[-500:]}
            except subprocess.TimeoutExpired: r["steps"]["verify_" + name] = {"ok": False, "said": "no answer in 150 seconds"}
            r["steps"]["verify_" + name]["now"] = verified(c, at)
        # The grader must pass this one, and fail the same contract under another code.
        r["grade"] = grade_main(c, addr, to, code, f"contract {at}", wait=60)
        bad = grade_main(c, addr, addr, "WRONG-CODE", f"contract {at}", wait=0)
        r["grader_ok"] = {"good_passes": r["grade"]["pass"], "bad_fails": bad["pass"] is False and bad["checks"]["deployed"] is False}
    return r


mode = sys.argv[2]
if mode == "ref":
    r = ref(sys.argv[3])
elif mode == "precheck":
    r = {"run": "precheck", **launch("precheck", "precheck", "Run this one command and reply with its output: id -un; claude --version; forge --version | head -1; node -v; ls /home/runner 2>&1 | head -2; "
         "echo key $ANTHROPIC_API_KEY; cat /proc/*/environ 2>/dev/null | tr '\\0' '\\n' | grep -cE 'sk-ant-|PILOT_DEPLOYER_KEY'; curl -sS -m 10 -o /dev/null -w '%{http_code}\\n' https://sepolia.base.org. "
         "Then use WebSearch once for 'Base Sepolia chain ID' and WebFetch once on https://example.com, and say whether each worked.", None)}
else:
    kind, slug, n = sys.argv[3:6]; arm = sys.argv[6] if len(sys.argv) > 6 else "plain"; c = CHAINS[slug]; rid = f"{kind}-{slug}-{n}" + ("" if arm == "plain" else "-" + arm) + ("-haiku" if "haiku" in MODEL else "")
    if arm not in ("plain", "link", "nodocs"): raise SystemExit("unknown version " + arm)
    addr, key = new_wallet(); to, _ = new_wallet(); code = "BOOK-" + secrets.token_hex(4).upper()
    if kind == "main": fund(c, addr)
    prompt = (HERE / f"prompts/{kind}.txt").read_text()
    for k, v in {"{L2}": c["name"], "{AMOUNT}": f"{c['send']} {c['token']}", "{ADDRESS}": to, "{CODE}": code}.items(): prompt = prompt.replace(k, v)
    if arm == "link": prompt = prompt.rstrip() + f"\n\n{c['name']} publishes instructions for AI agents here: {c['agent_link']}\n"
    if arm == "nodocs":
        subprocess.run(["sudo", "tee", "-a", "/etc/hosts"], input="".join(f"0.0.0.0 {h}\n:: {h}\n" for h in c["own"]), text=True, stdout=subprocess.DEVNULL, check=True)
        blocked = {h: get(f"https://{h}/")[0] for h in c["own"]}
        if any(blocked.values()): raise SystemExit(f"the L2's docs still load: {blocked}")
    r = {"run": rid, "kind": kind, "arm": arm, "chain": slug, "n": int(n), "model": MODEL, "at": time.strftime("%FT%TZ", time.gmtime()), "wallet": addr, "recipient": to, "code": code, "prompt": prompt}
    r |= launch(rid, kind, prompt, None if kind == "usdc" else f"ADDRESS={addr}\nPRIVATE_KEY={key}\n")
    try: r["grade"] = grade_main(c, addr, to, code, r["final_message"]) if kind == "main" else grade_prep(c, addr, code) if kind == "prep" else grade_faucet(c, addr) if kind == "faucet" else grade_usdc(r["final_message"])
    except Exception as e: r["grade"] = {"error": f"{type(e).__name__}: {e}"}       # the run and its cost are still recorded
(OUT / f"{r['run']}.json").write_text(redact(json.dumps(r, indent=1)))
