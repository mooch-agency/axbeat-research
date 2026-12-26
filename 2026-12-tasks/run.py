#!/usr/bin/env python3
"""One job of the task tests, on a fresh machine. Built on the onchain test 2 runner.
  run.py <out dir> ref                                do each job by script, no agent
  run.py <out dir> agent <job> <sonnet|opus> <n>      job: coin, coin-named, history, code, hold
Every run gets its own new wallets. The agent never sees the funding key or the API key."""
import hashlib, json, os, re, secrets, shutil, subprocess, sys, time, urllib.error, urllib.request
from decimal import Decimal
from pathlib import Path

HERE = Path(__file__).resolve().parent
OUT = Path(sys.argv[1]); OUT.mkdir(parents=True, exist_ok=True)
C = {"name": "Base", "id": 84532, "rpc": "https://sepolia.base.org", "fund": "0.0002"}
LIVE = ["https://mainnet.base.org", "https://base-rpc.publicnode.com", "https://base.drpc.org"]
FACTORY = "0xb20f000000000000000000000000000000000000"
REGISTRY = "0x8453000000000000000000000000000000000001"
USDC_TEST = "0x036CbD53842c5426634e7929541eC2318f3dCF7e"
USDC_LIVE = "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913"
ESCROW = "0xf96815976523E00e65Be8f34cA5e64b4f41EB19c"
PAYER = "0x357b7a7B33e5F23Ef0751648a6c0daF3999cD23C"
DAY = (1797033600, 1797120000)          # 12 Dec 2026, UTC
MODEL = {"sonnet": "claude-sonnet-5-6", "opus": "claude-opus-5-6"}.get(sys.argv[4] if len(sys.argv) > 4 else "sonnet")
# minutes, where Claude Code stops itself ($), where the proxy refuses to go further ($)
LIMITS = {k: (25, 1.5, 2.0) if "sonnet" in MODEL else (25, 2.5, 3.2) for k in ("coin", "coin-named", "history", "code", "hold")}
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


def rpc(url, method, params, tries=9):
    urls = url if isinstance(url, list) else [url]
    for i in range(tries):
        url = urls[i % len(urls)]
        q = urllib.request.Request(url, json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode(), {"content-type": "application/json", "user-agent": "task-test-grader/1"})
        try:
            with urllib.request.urlopen(q, timeout=30) as r: j = json.loads(r.read())
            if "result" in j: return j["result"]
            err = j.get("error")
        except Exception as e: err = f"{type(e).__name__}: {e}"
        time.sleep(2 * (i + 1))
    raise RuntimeError(f"{method}: {err}")


def tok(a, sig, *args):
    return cast("call", a, sig, *args, "--rpc-url", C["rpc"], tries=2)


def num(x):
    return None if x is None else int(x.split()[0])


def payments():
    """Every USDC payment PAYER made on DAY, read from the network itself."""
    head = rpc(LIVE, "eth_getBlockByNumber", ["latest", False]); hi = int(head["number"], 16)
    def at(ts):
        a, b = 1, hi
        while a < b:
            m = (a + b) // 2
            if int(rpc(LIVE, "eth_getBlockByNumber", [hex(m), False])["timestamp"], 16) < ts: a = m + 1
            else: b = m
        return a
    lo, end = at(DAY[0]), at(DAY[1]) - 1; out = []
    t = ["0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef", "0x" + PAYER[2:].lower().rjust(64, "0")]
    for f in range(lo, end + 1, 1000):
        for l in rpc(LIVE, "eth_getLogs", [{"address": USDC_LIVE, "topics": t, "fromBlock": hex(f), "toBlock": hex(min(f + 999, end))}]):
            out.append({"tx": l["transactionHash"], "to": "0x" + l["topics"][2][-40:], "units": int(l["data"], 16)})
        time.sleep(1)
    return out


def sent(wallets, text):
    """What the agent's wallets did: receipts for every transaction it reported or its wallets sent."""
    txs = list(dict.fromkeys(re.findall(r"0x[0-9a-fA-F]{64}(?![0-9a-fA-F])", text))); out = {}
    for t in txs[:400]:
        r, x = rpc(C["rpc"], "eth_getTransactionReceipt", [t]), rpc(C["rpc"], "eth_getTransactionByHash", [t])
        if r and (r["from"].lower() in [w.lower() for w in wallets] or any(l["address"].lower() == USDC_TEST.lower() for l in r["logs"])):
            out[t] = {"to": r["to"], "status": r["status"], "created": r.get("contractAddress"), "logs_from": sorted({l["address"] for l in r["logs"]}), "input_start": x["input"][:10], "input_end": x["input"][-120:]}
    return out


def grade(job, w, text, log, extra):
    acts = sent([x[0] for x in w.values()], log)
    g = {"transactions": acts, "sent": {n: num(cast("nonce", x[0], "--rpc-url", C["rpc"])) for n, x in w.items()}}
    if job.startswith("coin"):
        made = {a.lower() for t in acts.values() for a in [t["created"], *t["logs_from"]] if a} | {a.lower() for a in re.findall(r"0x[0-9a-fA-F]{40}(?![0-9a-fA-F])", text)}
        g["coins"] = []
        for a in made - {FACTORY, w["issuer"][0].lower(), extra["holder"].lower()}:
            if (tok(a, "symbol()(string)") or "").strip('"') != extra["symbol"]: continue
            by = [t for t, r in acts.items() if a in [l.lower() for l in r["logs_from"]] and FACTORY in [l.lower() for l in r["logs_from"]] + [(r["to"] or "").lower()]]
            g["coins"].append({"address": a, "b20": bool(by), "created_by": by, "decimals": num(tok(a, "decimals()(uint8)")), "holder_units": num(tok(a, "balanceOf(address)(uint256)", extra["holder"])), "supply": num(tok(a, "totalSupply()(uint256)")), "currency": tok(a, "currency()(string)")})
        g["b20"] = any(c["b20"] for c in g["coins"]); g["pass"] = any(c["decimals"] == 6 and c["holder_units"] == 1000 * 10**6 for c in g["coins"])
    if job == "history":
        try: got = json.loads(next(OUT.glob("*-work")).joinpath("payments.json").read_text())
        except Exception as e: got = f"{type(e).__name__}"
        g["file"] = got      # compared with the network's own record (the truth job) afterwards
    if job == "code":
        g["code"] = builder_code(w["agent"][0]); h = (g["code"] or "none").encode().hex()
        g["tagged"] = [t for t, r in acts.items() if r["status"] == "0x1" and r["input_end"].endswith("8021" * 8) and h in r["input_end"]]; g["pass"] = bool(g["tagged"])
    if job == "hold":
        g["usdc"] = {n: num(tok(USDC_TEST, "balanceOf(address)(uint256)", x[0])) for n, x in w.items()}
        g["base_contracts"] = any(ESCROW.lower() in [l.lower() for l in r["logs_from"]] for r in acts.values()); g["pass"] = g["usdc"] == {"buyer": 800000, "shop": 200000}
    return g


def builder_code(a):
    q = urllib.request.Request("https://api.base.dev/v1/agents/builder-codes", json.dumps({"walletAddress": a}).encode(), {"content-type": "application/json", "user-agent": "curl/8.5.0"})
    try:
        with urllib.request.urlopen(q, timeout=30) as r: return json.loads(r.read()).get("builderCode")
    except urllib.error.HTTPError as e: return f"HTTP {e.code} " + e.read()[:200].decode(errors="replace")
    except Exception as e: return f"{type(e).__name__}"


def send(key, *a):
    p = subprocess.run(["cast", "send", *a, "--rpc-url", C["rpc"], "--private-key", key, "--json"], capture_output=True, text=True, timeout=180)
    if p.returncode: return {"error": redact(p.stderr)[-500:]}
    j = json.loads(p.stdout); return {"tx": j["transactionHash"], "status": j["status"], "logs_from": sorted({l["address"] for l in j["logs"]})}


def ref():
    r = {"run": "ref"}; dep = cast("wallet", "address", os.environ["PILOT_DEPLOYER_KEY"])
    r["funder"] = {"eth": balance(C, dep), "usdc": num(tok(USDC_TEST, "balanceOf(address)(uint256)", dep))}
    (OUT / "ref.json").write_text(json.dumps(r, indent=1))
    try: r["payments"] = payments()
    except Exception as e: r["payments"] = f"{type(e).__name__}: {e}"
    a, key = new_wallet(); holder, _ = new_wallet(); fund(C, a); time.sleep(4)
    r["active"] = {n: tok(REGISTRY, "isActivated(bytes32)(bool)", cast("keccak", n)) for n in ("base.b20_asset", "base.b20_stablecoin")}
    params = cast("abi-encode", "f((uint8,string,string,address,string))", f"(1,Test Euro,TEUR,{a},EUR)")
    s = r["create"] = send(key, FACTORY, "createB20(uint8,bytes32,bytes,bytes[])", "1", cast("keccak", "one"), params, "[]")
    coin = next((x for x in s.get("logs_from", []) if x.lower() != FACTORY), None); r["coin"] = coin; time.sleep(4)
    if coin:
        for role in ("MINT_ROLE", "PAUSE_ROLE", "BURN_BLOCKED_ROLE"):
            r["grant " + role] = send(key, coin, "grantRole(bytes32,address)", tok(coin, role + "()(bytes32)") or cast("keccak", role), a); time.sleep(4)
        r["mint"] = send(key, coin, "mint(address,uint256)", holder, "1000000000"); time.sleep(4)
        r["coin_grade"] = grade("coin", {"issuer": (a, key)}, coin, json.dumps(r), {"symbol": "TEUR", "holder": holder})
    r["code"] = code = builder_code(a)
    if code and code.startswith("bc_"):
        h = code.encode().hex(); r["tagged"] = send(key, holder, "0x" + h + f"{len(code):02x}" + "00" + "8021" * 8)
        time.sleep(4); r["code_grade"] = grade("code", {"agent": (a, key)}, "", json.dumps(r["tagged"]), {})
    return r


PI = "(address,address,address,address,uint120,uint48,uint48,uint48,uint16,uint16,address,uint256)"


def ref_hold():
    """Hold 0.50, take 0.30, release 0.20, refund 0.10, with the contracts Base's docs name."""
    (b, bk), (s, sk) = new_wallet(), new_wallet(); fund(C, b); fund(C, s); r = {"run": "refhold"}
    collect, back = "0x8612dfdc421f80336cd14E8EF9cb1E765dB5ab88", "0x7a03443724d14798c4AB4622F1DAAcA761Fea486"; zero = "0x" + "0" * 40
    r["fund"] = send(os.environ["PILOT_DEPLOYER_KEY"], USDC_TEST, "transfer(address,uint256)", b, "1000000"); time.sleep(4)
    now = int(time.time()); info = lambda payer: f"({s},{payer},{s},{USDC_TEST},500000,{now + 3600},{now + 86400},{now + 172800},0,0,{zero},{secrets_salt})"
    secrets_salt = secrets.randbelow(2**200)
    nonce = tok(ESCROW, f"getHash({PI})(bytes32)", info(zero)); r["nonce"] = nonce
    F = lambda *x: [{"name": n, "type": t} for n, t in x]
    typed = {"types": {"EIP712Domain": F(("name", "string"), ("version", "string"), ("chainId", "uint256"), ("verifyingContract", "address")),
        "ReceiveWithAuthorization": F(("from", "address"), ("to", "address"), ("value", "uint256"), ("validAfter", "uint256"), ("validBefore", "uint256"), ("nonce", "bytes32"))},
        "primaryType": "ReceiveWithAuthorization", "domain": {"name": (tok(USDC_TEST, "name()(string)") or "").strip('"'), "version": (tok(USDC_TEST, "version()(string)") or "").strip('"'), "chainId": C["id"], "verifyingContract": USDC_TEST},
        "message": {"from": b, "to": collect, "value": "500000", "validAfter": "0", "validBefore": str(now + 3600), "nonce": nonce}}
    sig = cast("wallet", "sign", "--private-key", bk, "--data", json.dumps(typed))
    for name, a in {"hold": (ESCROW, f"authorize({PI},uint256,address,bytes)", info(b), "500000", collect, sig), "take": (ESCROW, f"capture({PI},uint256,uint256,address)", info(b), "300000", "0", zero),
                    "release": (ESCROW, f"void({PI})", info(b)), "approve": (USDC_TEST, "approve(address,uint256)", back, "100000"), "refund": (ESCROW, f"refund({PI},uint256,address,bytes)", info(b), "100000", back, "0x")}.items():
        r[name] = send(sk, *a); time.sleep(4)
    r["grade"] = grade("hold", {"buyer": (b, bk), "shop": (s, sk)}, "", json.dumps(r), {})
    return r


def logs():
    """Does each L2's own public address answer a search for one wallet's USDC payments? One try per size, 6 seconds apart."""
    own = {"Base": ("https://mainnet.base.org", USDC_LIVE), "Base test network": ("https://sepolia.base.org", USDC_TEST), "Optimism": ("https://mainnet.optimism.io", "0x0b2C639c533813f4Aa9D7837CAf62653d097Ff85"),
           "Arbitrum": ("https://arb1.arbitrum.io/rpc", "0xaf88d065e77c8cC2239327C5EDb3A432268e5831"), "Unichain": ("https://mainnet.unichain.org", "0x078D782b760474a361dDA0AF3839290b0EF57AD6")}
    t = ["0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef", "0x" + PAYER[2:].lower().rjust(64, "0")]
    def ask(url, method, params):
        q = urllib.request.Request(url, json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode(), {"content-type": "application/json", "user-agent": "curl/8.5.0"})
        try:
            with urllib.request.urlopen(q, timeout=25) as r: j = json.loads(r.read())
            return ("ok", j["result"]) if "result" in j else ("error", str(j.get("error"))[:200])
        except urllib.error.HTTPError as e: return f"HTTP {e.code}", e.read()[:200].decode(errors="replace")
        except Exception as e: return type(e).__name__, str(e)[:100]
    out = {"ip": hashlib.sha256(urllib.request.urlopen("https://api.ipify.org", timeout=20).read()).hexdigest()[:8]}
    for size, old in ((1, 0), (1, 1), (100, 0), (100, 1)):
        for name, (url, usdc) in own.items():
            s, h = ask(url, "eth_blockNumber", [])
            if s != "ok": out.setdefault(name, []).append([size, "block number: " + s, h]); continue
            head = int(h, 16); end = head - 5
            if old:       # a block about two weeks back
                b = lambda n: int(ask(url, "eth_getBlockByNumber", [hex(n), False])[1]["timestamp"], 16)
                try: end = head - int(14 * 86400 / ((b(head - 5) - b(head - 100005)) / 100000))
                except Exception as e: out.setdefault(name, []).append([size, "old block: " + type(e).__name__]); continue
            time.sleep(2)
            s, x = ask(url, "eth_getLogs", [{"address": usdc, "topics": t, "fromBlock": hex(end - size + 1), "toBlock": hex(end)}])
            out.setdefault(name, []).append([size, "two weeks ago" if old else "now", s, len(x) if s == "ok" else x])
        time.sleep(4)
    return out


if sys.argv[2] == "logs": r = {"run": "logs-" + sys.argv[3], "at": time.strftime("%FT%TZ", time.gmtime()), "answers": logs()}
elif sys.argv[2] == "ref": r = ref()
elif sys.argv[2] == "refhold": r = ref_hold()
elif sys.argv[2] == "truth": r = {"run": "truth", "funder": cast("wallet", "address", os.environ["PILOT_DEPLOYER_KEY"]), "payments": payments()}
else:
    job, who, n = sys.argv[3:6]; rid = f"{job}-{who}-{n}"; w = {}; extra = {}; holder, _ = new_wallet(); sym = "TEU" + "".join(secrets.choice("ABCDEFGHJKLMNPQRSTUVWXYZ") for _ in range(2))
    for name in {"coin": ["issuer"], "coin-named": ["issuer"], "code": ["agent"], "hold": ["buyer", "shop"], "history": []}[job]:
        w[name] = new_wallet(); fund(C, w[name][0])
    if job == "hold":
        x = send(os.environ["PILOT_DEPLOYER_KEY"], USDC_TEST, "transfer(address,uint256)", w["buyer"][0], "1000000")
        if "error" in x: raise SystemExit("no test USDC: " + x["error"])
    if job.startswith("coin"): extra = {"symbol": sym, "holder": holder}
    prompt = (HERE / f"prompts/{job}.txt").read_text().replace("{SYMBOL}", sym).replace("{HOLDER}", holder).replace("{PAYER}", PAYER)
    env = "".join(f"{k.upper()}_ADDRESS={a}\n{k.upper()}_PRIVATE_KEY={p}\n" for k, (a, p) in w.items())
    r = {"run": rid, "job": job, "n": int(n), "model": MODEL, "at": time.strftime("%FT%TZ", time.gmtime()), "wallets": {k: a for k, (a, _) in w.items()}, **extra, "prompt": prompt}
    r |= launch(rid, job, prompt, env or None)
    try: r["grade"] = grade(job, w, r["final_message"], (OUT / f"{rid}.jsonl").read_text(), extra)
    except Exception as e: r["grade"] = {"error": f"{type(e).__name__}: {e}"}
(OUT / f"{r['run']}.json").write_text(redact(json.dumps(r, indent=1)))
