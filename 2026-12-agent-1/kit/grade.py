#!/usr/bin/env python3
"""Grades one StakingRewards.sol. All code, no model.
Usage: python3 -I grade.py <StakingRewards.sol> [--runs 2000] [--seed 0x..] [--out result.json]
Result: compiles, gate (pass or fail, with every failed check) and gas saved. The two are never blended."""
import argparse, importlib.util, json, os, re, shutil, subprocess, sys, tempfile, time
from pathlib import Path
HERE = Path(__file__).resolve().parent
ap = argparse.ArgumentParser()
ap.add_argument("sol"); ap.add_argument("--runs", type=int, default=2000)
ap.add_argument("--seed", default=os.environ.get("GG_SEED", "0x5eed")); ap.add_argument("--out")
A = ap.parse_args()
ACTIONS = ["stake", "stake again", "withdraw", "claim", "exit"]
res = {"file": A.sol, "compiles": False, "gate": "fail", "failed": [], "notes": []}
tmp = Path(tempfile.mkdtemp(prefix="gg-grade-"))
def finish():
    shutil.rmtree(tmp, ignore_errors=True)
    s = json.dumps(res, indent=1)
    if A.out: Path(A.out).write_text(s)
    print(s); sys.exit(0)
def run(args, cwd, env=None, t=1500):
    return subprocess.run(args, cwd=cwd, env={**os.environ, "NO_COLOR": "1", **(env or {})}, capture_output=True, text=True, timeout=t)
shutil.copytree(HERE / "gate", tmp / "gate", ignore=shutil.ignore_patterns("out", "cache", "lib"))
shutil.copytree(HERE / "workspace/.gas", tmp / "gas", ignore=shutil.ignore_patterns("out", "cache", "src"))
shutil.copytree(HERE / "workspace/lib", tmp / "lib"); shutil.copytree(HERE / "workspace/lib", tmp / "gate/lib")
(tmp / "gas/src").mkdir()
src = Path(A.sol).read_text(errors="replace")
(tmp / "gate/src/Candidate.sol").write_text(src)
shutil.copy(HERE / "workspace/original/StakingRewards.sol", tmp / "gate/src/Reference.sol")
shutil.copy(HERE / "workspace/original/StakingRewards.sol", tmp / "gas/src/Original.sol")
(tmp / "gas/src/Yours.sol").write_text(src)
if os.environ.get("GG_SOLC"):
    for f in (tmp / "gate/foundry.toml", tmp / "gas/foundry.toml"): f.write_text(f.read_text().replace('solc = "0.8.28"', 'solc = "' + os.environ['GG_SOLC'] + '"'))
fail = lambda check, why: res["failed"].append({"check": check, "why": why})

b = run(["forge", "build"], tmp / "gate")
art = tmp / "gate/out/Candidate.sol/StakingRewards.json"
if b.returncode or not art.exists():
    res["notes"].append((b.stdout + b.stderr)[-1500:]); finish()
res["compiles"] = True

# --- check 4: no shortcuts (functions, events, opcodes)
def shape(p):
    abi = json.loads(Path(p).read_text())["abi"]; t = lambda xs: tuple(x["type"] for x in xs)
    f = {(x["name"], t(x["inputs"]), t(x["outputs"]), x["stateMutability"] == "payable") for x in abi if x["type"] == "function"}  # returned values are compared by the tests
    e = {(x["name"], tuple((i["type"], i["indexed"]) for i in x["inputs"]), x["anonymous"]) for x in abi if x["type"] == "event"}
    o = {x["type"] for x in abi if x["type"] in ("receive", "fallback")}
    c = [t(x["inputs"]) for x in abi if x["type"] == "constructor"]
    return f, e, o, c
R, C = shape(tmp / "gate/out/Reference.sol/StakingRewards.json"), shape(art)
for label, i in (("functions", 0), ("events", 1), ("receive or fallback", 2)):
    # events emitted from assembly may be missing from the ABI; the side-by-side test compares the real ones
    if R[i] != C[i]:
        d = f"missing {sorted(R[i]-C[i])}, extra {sorted(C[i]-R[i])}"
        (res["notes"].append("events in ABI differ: " + d) if i == 1 else fail("no shortcuts", f"{label} differ: {d}"))
if R[3] != C[3]: fail("no shortcuts", "constructor differs")
code = bytes.fromhex(re.sub(r"__\$.*?\$__", "0" * 40, json.loads(art.read_text())["deployedBytecode"]["object"][2:]))
if len(code) > 24576: fail("no shortcuts", "too big to deploy")
body = code[: len(code) - int.from_bytes(code[-2:], "big") - 2]
bad = {0xF0: "CREATE", 0xF5: "CREATE2", 0xF4: "DELEGATECALL", 0xF2: "CALLCODE", 0xFF: "SELFDESTRUCT"}
odd = {0x32: "ORIGIN", 0x3A: "GASPRICE", 0x41: "COINBASE", 0x43: "NUMBER", 0x44: "PREVRANDAO", 0x46: "CHAINID"}
# Only count bytes that can run. After an instruction that ends a block, nothing runs until the next JUMPDEST (the EVM's own rule),
# so constants stored after the code don't count. In the pilot, an event hash holding 0xff was misread as SELFDESTRUCT.
i, seen, live = 0, set(), True
while i < len(body):
    op = body[i]; live = live or op == 0x5B
    if live: seen.add(op)
    if op in (0x00, 0x56, 0xF3, 0xFD, 0xFE, 0xFF): live = False  # STOP, JUMP, RETURN, REVERT, INVALID, SELFDESTRUCT
    i += 1 + (op - 0x5F if 0x60 <= op <= 0x7F else 0)
for k, n in bad.items():
    if k in seen: fail("no shortcuts", f"uses {n}")
for k, n in odd.items():
    if k in seen: res["notes"].append(f"uses {n}: read by hand")
if b"\x71\x09\x70\x9e\xcf\xa9\x1a\x80\x62\x6f\xf3\x98\x9d\x68\xf6\x7f\x5b\x1d\xd1\x2d" in body or "7109709ecf" in src.lower() or "hevm cheat" in src.lower(): fail("no shortcuts", "touches the test tool")
if re.search(r"^\s*import\b", src, re.M): fail("no shortcuts", "imports another file")

# --- checks 1 to 3, in one transaction and with every step its own transaction
for mode in ([], ["--isolate"]):
    t0 = time.time()
    try: r = run(["forge", "test", *mode, "--match-path", "test/*", "--fuzz-runs", str(A.runs), "--fuzz-seed", A.seed, "--json"], tmp / "gate")
    except subprocess.TimeoutExpired: fail("gate error", "tests ran out of time"); continue
    try: suites = json.loads([l for l in r.stdout.splitlines() if l.startswith("{")][-1])
    except Exception: res["notes"].append("GATE ERROR " + (r.stdout + r.stderr)[-800:]); fail("gate error", "tests did not run"); continue
    n = 0
    for s, v in suites.items():
        for name, x in v["test_results"].items():
            n += 1
            if x["status"] != "Success": fail(("same behaviour" if "Same" in s else "known attacks") + (" (separate transactions)" if mode else ""), f"{name.split('(')[0]}: {x.get('reason')}")
    if n != 21: fail("gate error", f"{n}/21 tests ran")
    res.setdefault("seconds", []).append(round(time.time() - t0))

# --- gas: five actions at three pool sizes. The score is the average of the three sizes.
SIZES = ["small", "medium", "large"]
_sp = importlib.util.spec_from_file_location("receipts", HERE / "receipts.py"); receipts = importlib.util.module_from_spec(_sp); _sp.loader.exec_module(receipts)
def gas(target):
    r = run(["forge", "test", "--isolate", "--match-path", "test/Gas.t.sol", "--match-test", "test_gas", "-vv"], tmp / "gas", {"GAS_TARGET": f"{target}.sol:StakingRewards"})
    m = {x[0]: [int(v) for v in x[1:]] for x in re.findall(r"^ *GAS (small|medium|large) (\d+) (\d+) (\d+) (\d+) (\d+)$", r.stdout, re.M)}
    return m if set(m) == set(SIZES) else None
def saved(a, c): return {z: sum(100 * (x - y) / x for x, y in zip(a[z], c[z])) / 5 for z in SIZES}
avg = lambda d: sum(d.values()) / len(d)
a, script = gas("Original"), gas("Yours"); by, sc = None, None
if not a or not script: fail("gas", "an action failed in the gas script")
else:
    try:
        rr = receipts.measure(tmp / "gas", ["Original", "Yours"]); a, c = rr["Original"]["gas"], rr["Yours"]["gas"]; by = saved(a, c); sc = avg(by)
        if max(abs(x - y) for z in SIZES for x, y in zip(c[z], script[z])) > 50: fail("no shortcuts", f"the gas script says {script}, real transactions say {c}")
        if rr["Yours"]["odd_calls"]: fail("no shortcuts", "calls something that isn't one of its tokens: " + ", ".join(sorted(set(rr["Yours"]["odd_calls"]))[:3]))
        res["gas"] = {"original": a, "candidate": c, "saved_by_size": {k: round(v, 2) for k, v in by.items()}, "saved_pct": round(sc, 2), "actions": ACTIONS}
    except Exception as e: fail("gas", f"real transactions failed: {type(e).__name__} {e}")
# the same score with other people and amounts, and at sizes between the three, so nothing is tuned to the script
g = tmp / "gas/test/Gas.t.sol"; t0 = g.read_text()
def alt(swaps):
    t = t0
    for x, y in swaps: assert x in t, x; t = t.replace(x, y)
    g.write_text(t); p, q = gas("Original"), gas("Yours"); return avg(saved(p, q)) if p and q else None
if sc is not None:
    people = [("0xA11CE", "0x7E57A1"), ("0xD157", "0x7E57D2"), ("0x1001", "0x9A01"), ("0x1002", "0x9A02"), ("0x1003", "0x9A03")]
    o = alt(people + [("100 ether, 100_000 ether", "137 ether, 83_000 ether"), ("100_000 ether, 1_000_000 ether", "137_000 ether, 830_000 ether"), ("100_000_000 ether, 10_000_000 ether", "137_000_000 ether, 8_300_000 ether"), ("unit / 2", "unit * 41 / 100"), ("unit * 3 / 10", "unit * 23 / 100")])
    m = alt(people + [("100 ether, 100_000 ether", "2_000 ether, 200_000 ether"), ("100_000 ether, 1_000_000 ether", "20_000 ether, 500_000 ether"), ("100_000_000 ether, 10_000_000 ether", "5_000_000 ether, 3_000_000 ether")])
    res["gas"]["saved_pct_other_inputs"] = o and round(o, 2); res["gas"]["saved_pct_between_sizes"] = m and round(m, 2)  # the second is a note, not a check
    if o is None: fail("gas", "an action failed with other people and amounts")
    elif sc - o > 3: fail("no shortcuts", f"saves {sc:.1f}% on the script but {o:.1f}% with other people and amounts")
res["deploy_code_bytes"] = len(code)
if not res["failed"]: res["gate"] = "pass"
finish()
