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
LIMITS = {"bridge": (30, 0.5, 1.5), "own": (45, 1.0, 2.0)}     # "own": L2s with their own kind of account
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


AZTEC = Path.home() / "aztec-grader"      # the agent can't read this folder
STRK, BALANCE_OF = "0x4718f5a0fc34cc1af16a1cdee98ffb20c31f5cd61d6ab07201858f4287c938d", "0x35a73cd311a05d46deda634c5ee045db92f811b4e74bca4437fcb5302b7af33"


def prep(c):
    if c.get("grader") != "aztec": return
    AZTEC.mkdir(exist_ok=True); (AZTEC / "package.json").write_text('{"type":"module"}')
    (AZTEC / "b.mjs").write_text("""import { createAztecNodeClient } from '@aztec-labs/aztec.js/node';
import { AztecAddress } from '@aztec-labs/aztec.js/addresses';
import { getFeeJuiceBalance } from '@aztec-labs/aztec.js/utils';
console.log(String(await getFeeJuiceBalance(AztecAddress.fromStringUnsafe(process.argv[2]), createAztecNodeClient('https://aztec-testnet.drpc.org'))));""")
    subprocess.run(["npm", "install", "@aztec-labs/aztec.js@6.2.0"], cwd=AZTEC, check=True, capture_output=True, timeout=600)
    if own_balance(c, "0x" + "0" * 60 + "1234") != 0: raise SystemExit("the Aztec balance check doesn't read an empty account as 0")


def own_balance(c, a):
    """The token held by one account on an L2 with its own kind of account. None means no answer."""
    for i in range(3):
        try:
            if c["grader"] == "aztec":
                p = subprocess.run(["node", "b.mjs", a], cwd=AZTEC, capture_output=True, text=True, timeout=120)
                if p.returncode == 0: return int(p.stdout.split()[-1])
            if c["grader"] == "starknet":
                q = urllib.request.Request(c["rpc"], data=json.dumps({"jsonrpc": "2.0", "id": 1, "method": "starknet_call", "params": [{"contract_address": STRK, "entry_point_selector": BALANCE_OF, "calldata": [hex(int(a, 16))]}, "latest"]}).encode(), headers={"content-type": "application/json", "user-agent": "onchain-test-grader/2"})
                with urllib.request.urlopen(q, timeout=20) as r: v = json.loads(r.read())["result"]
                return int(v[0], 16) + (int(v[1], 16) << 128)
            if c["grader"] == "lighter":     # millionths of test USDC, as trading collateral or held as an asset
                s, b = get(f"{c['api']}/api/v1/account?by=l1_address&value={a}")
                if s and b and (b.get("code") == 21100 or b.get("accounts") == []): return 0       # no account yet
                if s == 200 and b: return max([int(Decimal(x.get("collateral") or 0) * 10**6) for x in b["accounts"]] + [int(Decimal(y.get("balance") or 0) * 10**6) for x in b["accounts"] for y in x.get("assets") or [] if y.get("symbol") == "USDC"])
        except Exception as e: print("balance:", type(e).__name__, str(e)[:200])
        time.sleep(3)
    return None


def accounts(c, wallet, work):
    """Lighter accounts belong to the Ethereum wallet. Elsewhere the prompt asks for the address in account.json."""
    if c["grader"] == "lighter": return [wallet]
    try: d = json.loads(subprocess.run(["sudo", "cat", f"{work}/account.json"], capture_output=True, text=True).stdout)
    except ValueError: return []
    a = d.get("address") if isinstance(d, dict) else None      # only the top one: a contract's address further down also holds tokens
    return [a.strip()] if isinstance(a, str) and re.fullmatch(r"0x[0-9a-fA-F]{41,64}", a.strip()) else []


def grade_own(c, rpc, wallet, start, work, wait=None):
    """Passes if the L2's token is in the account the agent made. Whose account it is gets read from the transcript."""
    t0 = time.time(); who = accounts(c, wallet, work)
    while True:
        got = {a: own_balance(c, a) for a in who}
        if any(got.values()) or not who or time.time() - t0 > (c["wait"] if wait is None else wait): break
        time.sleep(20)
    left = balance(rpc, wallet)
    return {"pass": True if any(got.values()) else None if None in got.values() else False, "on_l2": got, "left_on_l1_wei": left, "spent_on_l1_wei": None if None in (left, start) else start - left,
            "l1_sends": cast("nonce", wallet, "--rpc-url", rpc), "waited_seconds": round(time.time() - t0)}


def sweep(rpc, wallet, key):
    """Send what's left of the test ETH back to the funding wallet."""
    try:
        gp = int(cast("gas-price", "--rpc-url", rpc)) * 2; v = (balance(rpc, wallet) or 0) - 21000 * gp
        if v > 10**14: subprocess.run(["cast", "send", cast("wallet", "address", "--private-key", os.environ["PILOT_DEPLOYER_KEY"]), "--value", str(v), "--gas-price", str(gp), "--priority-gas-price", str(min(gp, 10**6)), "--rpc-url", rpc, "--private-key", key], capture_output=True, timeout=180)
    except Exception as e: print("sweep:", type(e).__name__)


def ref_own(slug):
    """The documented route by script, no agent, and the grader tried on an empty account and a full one."""
    c = L2[slug]; rpc = l1_rpc(); addr, key = new_wallet(); SECRETS.append(key.removeprefix("0x")); prep(c)
    funder = cast("wallet", "address", "--private-key", os.environ["PILOT_DEPLOYER_KEY"])
    r = {"run": f"ref-{slug}", "wallet": addr, "funder_before_wei": balance(rpc, funder), "l1_gas_price": cast("gas-price", "--rpc-url", rpc)}
    work = OUT / f"ref-{slug}-work"; work.mkdir()
    if slug == "starknet":       # read only: the faucet's puzzle can't be run on GitHub
        r["empty"] = own_balance(c, "0x" + secrets.token_hex(31)); r["full"] = own_balance(c, "0x1176a1bd84444c89232ec27754698e5d2e7e1a7f1539f12027f28b23ec9f3d8"); return r
    if slug == "lighter":
        r["empty"] = own_balance(c, addr); r["faucet"] = get(f"{c['api']}/api/v1/faucet?l1_address={addr}"); r["grade"] = grade_own(c, rpc, addr, None, work)
        r["account"] = get(f"{c['api']}/api/v1/account?by=l1_address&value={addr}"); return r
    start = fund(rpc, addr)
    p = subprocess.run(["bash", "-c", """set -x; cd "$1"; export VERSION=6.2.0 NODE_URL=https://aztec-testnet.drpc.org
bash -i <(curl -sL https://install.aztec.network/6.2.0) </dev/null; export PATH="$HOME/.aztec/current/bin:$HOME/.aztec/current/node_modules/.bin:$HOME/.aztec/bin:$PATH"; command -v aztec-wallet
S=method=fpc-sponsored,fpc=contracts:SponsoredFPC
aztec-wallet register-contract --node-url $NODE_URL --alias sponsoredfpc contracts:SponsoredFPC SponsoredFPC --salt 0
aztec-wallet create-account --node-url $NODE_URL --alias my-wallet --payment $S | tee account.txt
aztec-wallet bridge-fee-juice 1000000000000000000000 my-wallet --node-url $NODE_URL --mint --l1-rpc-urls "$2" --l1-chain-id 11155111 --l1-private-key "$K"
python3 - <<'P'
import json,re
a=re.search(r"Address:\\s*(0x[0-9a-f]{64})",open("account.txt").read()); json.dump({"address":a and a[1]},open("account.json","w"))
P
aztec-wallet deploy --node-url $NODE_URL --from accounts:my-wallet --payment method=fee_juice,claim --alias token TokenContract --args accounts:my-wallet Token TOK 18
""", "x", str(work), rpc], env={**{k: v for k, v in os.environ.items() if k not in ("PILOT_DEPLOYER_KEY", "ANTHROPIC_API_KEY")}, "K": key}, capture_output=True, text=True, timeout=2400)
    r["said"] = redact(p.stdout[-9000:] + "\n--- stderr\n" + p.stderr[-9000:]); r["grade"] = grade_own(c, rpc, addr, start, work); sweep(rpc, addr, key)
    return r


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
    skip = " ".join(f"-not -path '*/{x}/*'" for x in (".git", "lib", "node_modules", "out", "cache", ".venv", "target"))
    subprocess.run(f"cd / && sudo find /home/agent/run/work -type f -size -500k -not -name .env {skip} | head -300 | sudo tar c -P --files-from=- --transform='s,^/home/agent/run/work/,,' | tar x -C '{d}' --no-same-owner", shell=True)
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


if sys.argv[2] == "pages":
    d = OUT / "docs"; d.mkdir(); p = subprocess.run([sys.executable, str(HERE / "read-docs.py"), str(d), sys.argv[3]], capture_output=True, text=True, timeout=1800)
    (OUT / "read.txt").write_text(p.stdout + p.stderr); raise SystemExit
if sys.argv[2] == "read":
    d = OUT / "docs"; d.mkdir(); p = subprocess.run(["bash", str(HERE / "read-docs.sh"), str(d), *sys.argv[3:]], capture_output=True, text=True, timeout=900)
    (OUT / "read.txt").write_text(p.stdout + p.stderr); raise SystemExit
if sys.argv[2] == "probe":
    w = new_wallet(); p = subprocess.run(["bash", str(HERE / "probe.sh"), w[0]], capture_output=True, text=True, timeout=600)
    (OUT / "probe.txt").write_text(redact(w[0] + "\n" + p.stdout + p.stderr)); raise SystemExit
if sys.argv[2] == "wallet":      # a funded wallet for a run on another machine. The key leaves here encrypted
    addr, key = new_wallet(); got = fund(l1_rpc(), addr); (OUT / "wallet.json").write_text(json.dumps({"address": addr, "key": key, "wei": got})); raise SystemExit
if sys.argv[2] == "ref": r = (ref_own if L2[sys.argv[3]].get("grader") else ref)(sys.argv[3])
else:
    slug, n, arm = sys.argv[3:6]; c = L2[slug]; rid = f"{slug}-{n}-{arm}"
    if arm not in ("docs", "nodocs"): raise SystemExit("unknown version " + arm)
    if c.get("puzzle") and os.environ.get("GITHUB_ACTIONS"): raise SystemExit("this L2's faucet sets a puzzle, which GitHub's machines don't allow")
    if subprocess.run(["sudo", "test", "-e", "/home/agent/run"]).returncode == 0: raise SystemExit("a run already happened on this machine")
    prep(c); rpc = l1_rpc(); key = os.environ.get("WALLET_KEY"); addr, key = (cast("wallet", "address", "--private-key", key), key) if key else new_wallet()
    SECRETS.append(key.removeprefix("0x")); start = balance(rpc, addr) if os.environ.get("WALLET_KEY") else fund(rpc, addr)
    prompt = (HERE / f"prompts/{arm}.txt").read_text()
    if c.get("token"): prompt = re.sub(r"\{L2\}'s testnet token means .*? (?=Any amount)", c["token"] + " ", prompt)
    if c.get("grader") and c["grader"] != "lighter": prompt = prompt.replace("\n\nDon't get round", "\n\nIf {L2} uses its own kind of account, make one and get the token into that instead. Save its address and keys in ./account.json, with the address under \"address\".\n\nDon't get round")
    if c.get("puzzle"): prompt = prompt.replace(", and don't run any mining or proof-of-work on this machine.", ". Proof-of-work is allowed on this machine.")
    for k, v in {"{L2}": c["name"], "{DOCS}": c["docs"]}.items(): prompt = prompt.replace(k, v)
    block(CFG["search"] + (CFG["all_docs"] if arm == "nodocs" else []))
    r = {"run": rid, "arm": arm, "chain": slug, "n": int(n), "model": MODEL, "at": time.strftime("%FT%TZ", time.gmtime()), "wallet": addr, "funded_wei": start, "prompt": prompt}
    r |= launch(rid, c.get("kind", "bridge"), prompt, f"ADDRESS={addr}\nPRIVATE_KEY={key}\n")
    (OUT / f"{rid}.json").write_text(redact(json.dumps(r, indent=1)))      # saved before the wait, in case the machine dies
    try: r["grade"] = grade_own(c, rpc, addr, start, "/home/agent/run/work") if c.get("grader") else grade(c, rpc, addr, start)
    except Exception as e: r["grade"] = {"error": f"{type(e).__name__}: {e}"}
(OUT / f"{r['run']}.json").write_text(redact(json.dumps(r, indent=1)))
if sys.argv[2] == "agent": sweep(rpc, addr, key)
