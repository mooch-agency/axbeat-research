"""Gas from real transaction receipts on a local chain (anvil), where Foundry's test tools don't exist.
Also traces every action and the deployment, and lists any call to a contract that isn't one of the two tokens."""
import json, os, re, socket, subprocess, time, urllib.request
HEVM = "0x7109709ecfa91a80626ff3989d68f67f5b1dd12d"
SIZES = {"small": (100, 100_000), "medium": (100_000, 1_000_000), "large": (100_000_000, 10_000_000)}  # tokens: first stake, rewards. Same as Gas.t.sol
def measure(cwd, targets):
    s = socket.socket(); s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]; s.close()
    env = {k: v for k, v in os.environ.items() if k.lower() not in ("http_proxy", "https_proxy", "all_proxy")}
    p = subprocess.Popen(["anvil", "--port", str(port), "--hardfork", "cancun", "--timestamp", "1766300000", "--silent"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    op = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    def rpc(m, *a):
        r = json.load(op.open(urllib.request.Request(f"http://127.0.0.1:{port}", json.dumps({"jsonrpc": "2.0", "id": 1, "method": m, "params": a}).encode(), {"content-type": "application/json"}), timeout=30))
        if "error" in r: raise RuntimeError(r["error"])
        return r["result"]
    try:
        for _ in range(100):
            try: acc = rpc("eth_accounts"); break
            except OSError: time.sleep(0.1)
        w = lambda x: (x[2:] if isinstance(x, str) else format(x, "x")).lower().rjust(64, "0")
        def code(t, *a): return "0x" + json.loads(open(f"{cwd}/out/{t}").read())["bytecode"]["object"][2:] + "".join(map(w, a))
        clock = [1766300000]  # every block's time is set here, never by the machine's clock, so a slow machine can't change the gas
        def send(f, to, data):
            rpc("evm_setNextBlockTimestamp", clock[0])
            h = rpc("eth_sendTransaction", {k: v for k, v in {"from": f, "to": to, "data": data, "gas": hex(16_000_000)}.items() if v})
            for _ in range(200):
                r = rpc("eth_getTransactionReceipt", h)
                if r: break
                time.sleep(0.02)
            assert int(r["status"], 16) == 1, "refused"; return r, h
        SEL = {"mint": "40c10f19", "approve": "095ea7b3", "notify": "3c6b16ab", "stake": "a694fc3a", "withdraw": "2e1a7d4d", "claim": "3d18b912", "exit": "e9fad8ee"}
        c = lambda n, *a: "0x" + SEL[n] + "".join(map(w, a)); E = 10**18; out = {t: {"gas": {}, "odd_calls": []} for t in targets}
        for t, (size, (unit, rewards)) in ((t, z) for t in targets for z in SIZES.items()):
            U = unit * E; R = rewards * E
            stk, rwd = (send(acc[0], None, code("Gas.t.sol/GasToken.json"))[0]["contractAddress"] for _ in "ab")
            odd = []; ok = {stk.lower(), rwd.lower()}
            def look(h, me):
                def walk(x, top=False):
                    if not top and x.get("from", "").lower() == me and (x.get("to", "").lower() not in ok | {me} and int(x.get("to") or "0x0", 16) > 32 or x["type"] not in ("CALL", "STATICCALL")): odd.append(f"{x['type']} {x.get('to')}")
                    for y in x.get("calls") or []: walk(y)
                walk(rpc("debug_traceTransaction", h, {"tracer": "callTracer"}), True)
            r, h = send(acc[0], None, code(f"{t}.sol/StakingRewards.json", acc[0], acc[1], rwd, stk)); me = r["contractAddress"].lower(); look(h, me)
            for u in acc[2:5]: send(acc[0], stk, c("mint", u, 10 * U)); send(u, stk, c("approve", me, 2**256 - 1))
            send(acc[0], rwd, c("mint", me, R)); send(acc[1], me, c("notify", R))
            send(acc[2], me, c("stake", U)); send(acc[3], me, c("stake", U)); clock[0] += 86400; g = []
            for d in (c("stake", U), c("stake", U // 2), c("withdraw", U * 3 // 10), c("claim"), c("exit")):
                r, h = send(acc[4], me, d); g.append(int(r["gasUsed"], 16)); look(h, me); clock[0] += 3600
            out[t]["gas"][size] = g; out[t]["odd_calls"] += odd
        return out
    finally: p.kill(); p.wait()
