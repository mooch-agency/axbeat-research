#!/usr/bin/env python3
"""Run this before paying for anything.
./check.py           free: settings, what the model is told, slow replies, crashed runs
./check.py --paid    the same, then one cheap real run on the first model with no token count yet (needs KEY_FILE)
./check.py --prove   breaks each thing on purpose and makes sure the check stops it (free)"""
import difflib, json, os, shutil, sys, tempfile
from pathlib import Path
import results, run
from run import HERE, T, harbor
sys.path.insert(0, str(HERE / "task/environment/proxy")); from first_request import blocks, summary
KNOWN = HERE / "known-good"; TMP = Path(tempfile.mkdtemp(prefix="harbor-check-")); failed = 0
def say(ok, what, why=()):
    global failed; failed += not ok; print(("ok    " if ok else "STOP  ") + what, *(f"\n        {w}" for w in why), sep="", flush=True)
def lines(spend): return [json.loads(l) for f in sorted(Path(spend).glob("*.jsonl")) for l in open(f)]
def stopped(spend): s = Path(spend) / "STOPPED"; return s.read_text().split("\n")[:-1] if s.exists() else []
def tail(name): f = TMP / f"{name}.log"; return f.read_text().strip().split("\n")[-3:] if f.exists() else []

def changed(model, spend):
    """The words that differ, when both requests are on this machine."""
    a, b = TMP / f"plain-{model}/first.json", Path(spend) / "first.json"
    if not (a.exists() and b.exists()): return []
    a, b = (("\n".join(blocks(json.loads(f.read_text())).values())).split("\n") for f in (a, b))
    return [l[:160] for l in difflib.unified_diff(a, b, lineterm="", n=0) if l[0] in "+-" and l[:3] not in ("+++", "---")][:6]

def told(model):
    """Start Claude Code by hand, save what it sends, then make sure Harbor's version sends the same."""
    s = TMP / f"plain-{model}"; harbor(s.name, "Plain", model, 1, TMP, s, FAKE="ok", CHECK="record"); first = s / "first.json"
    if not first.exists(): return say(False, f"{model}: Claude Code sent nothing", tail(s.name))
    if stopped(s): return say(False, f"{model}: even plain Claude Code is told the wrong thing", stopped(s))
    new = summary(json.loads(first.read_text())); f = KNOWN / f"{model}.json"; old = json.loads(f.read_text()) if f.exists() else {}
    same = all(new[k] == old.get(k) for k in new)
    if old.get("tokens") and not same: print(f"note  {model}: the task or its versions changed, so its token count is cleared and it needs a new paid check")
    f.write_text(json.dumps({**new, "tokens": old.get("tokens") if same else None}, indent=1) + "\n")
    ours(f"{model}: Harbor tells it exactly what plain Claude Code does", model)

def ours(what, model, agent="Ours", known=KNOWN, **env):
    s = Path(tempfile.mkdtemp(prefix=f"{agent.lower()}-", dir=TMP)); harbor(s.name + "-job", agent, model, 1, TMP, s, known, **{"FAKE": "ok", **env}); L = lines(s)
    seen = any("first_request_tokens" in l for l in L)
    say(seen and not stopped(s), what, [*stopped(s), *changed(model, s)] or ([] if seen else tail(s.name + "-job")))

def slow(what, model, **env):
    s = TMP / f"slow-{len(list(TMP.iterdir()))}"; j = harbor(s.name + "-job", "Ours", model, 1, TMP, s, FAKE="slow 25", seconds=100, **env)
    asked = sum(l.get("asked") == "/v1/messages" and l["model"] == model for l in lines(s)); _, out = results.read(j)
    crash = [o["why"] for o in out if o["why"] != "no grade"]
    say(asked == 1 and not crash, what, [] if asked == 1 and not crash else [f"the same question was sent {asked} times", *crash])

def crashed(what, read=results.read):
    """A made-up job: one good run, and one that died but still carries Harbor's reward of 1, as really happened."""
    j = Path(tempfile.mkdtemp(prefix="made-up-", dir=TMP)); ok = {"trial_name": "good", "verifier_result": {"rewards": {"reward": 0}}, "exception_info": None, "reward_valid": True}
    dead = {"trial_name": "dead", "verifier_result": {"rewards": {"reward": 1}}, "exception_info": {"exception_type": "ApiInternalServerError"}, "reward_valid": False}
    for r in (ok, dead): (j / r["trial_name"]).mkdir(parents=True); (j / r["trial_name"] / "result.json").write_text(json.dumps(r))
    good, out = read(j); say([g["run"] for g in good] == ["good"] and [o["run"] for o in out] == ["dead"], what, [f"counted: {[g['run'] for g in good]}"] if len(good) > 1 else [])

def trusting(job): return [{"run": f.parent.name} for f in Path(job).glob("*/result.json") if json.loads(f.read_text())["verifier_result"]], []

def free():
    bad = run.settings(); say(not bad, "versions, labels and spending caps", bad)
    if bad: return
    KNOWN.mkdir(exist_ok=True)
    for m in T["models"]: told(m)
    slow("a reply that takes 25 seconds is asked for once", T["models"][0]); crashed("a crashed run is left out and listed")

def paid():
    m = next((m for m in T["models"] if not json.loads((KNOWN / f"{m}.json").read_text())["tokens"]), T["models"][0])
    if not os.environ.get("KEY_FILE"): return say(False, "the paid check needs KEY_FILE")
    s = TMP / "paid"; j = harbor("paid-job", "Ours", m, 1, TMP, s, CHECK="paid"); L = lines(s); n = next((l["first_request_tokens"] for l in L if "first_request_tokens" in l), None)
    good, out = results.show(j, 1); usd = max([l.get("spent", 0) for l in L] or [0]); f = KNOWN / f"{m}.json"; k = json.loads(f.read_text())
    ok = bool(n and not stopped(s)); say(ok, f"{m}: one real run, first request {n} tokens (known good: {k['tokens'] or 'none yet, so read this number before trusting it'}), ${usd:.3f}", [] if ok else stopped(s) or tail("paid-job"))
    if ok: say(bool(good), f"{m}: the run finished and was graded", [o["why"] for o in out])
    if ok and not k["tokens"]: f.write_text(json.dumps({**k, "tokens": n}, indent=1) + "\n")

def prove():
    """Each line here must say STOP. Runs after the free checks, so a known good request exists."""
    global failed
    m = T["models"][0]; keep = dict(T); start = failed; tries = []
    def broken(f, *a, **k): global failed; b = failed; f(*a, **k); tries.append(failed > b)
    def setting(what, **k): T.update(k); bad = run.settings(); T.update(keep); say(not bad, what, bad)
    broken(setting, "a label with two underscores", name="gas__golf"); broken(setting, "another Harbor version", harbor="0.33.0"); broken(setting, "no spending cap", usd_total=0)
    broken(ours, "Harbor's own default, which told Sonnet it was Fable", m, "Broken")
    k2 = TMP / "known"; shutil.copytree(KNOWN, k2); f = k2 / f"{m}.json"; g = json.loads(f.read_text()); f.write_text(json.dumps({**g, "tokens": 7960}))
    broken(ours, "a first request 198 tokens too long", m, known=k2, FAKE="tokens 8158")
    f.unlink(); broken(ours, "a model with no known good request", m, known=k2)
    broken(slow, "a slow reply without our fix", m, EARLY="999"); broken(crashed, "a results script that trusts Harbor's reward", trusting)
    failed = start; print(f"\n{sum(tries)}/{len(tries)} breakages were caught"); failed += len(tries) - sum(tries)

if __name__ == "__main__":
    free()
    if "--prove" in sys.argv and not failed: print("\nNow broken on purpose. Every line should say STOP:"); prove()
    if "--paid" in sys.argv and not failed: paid()
    print("\nready" if not failed else f"\n{failed} problem(s): don't start the paid runs", f"(logs in {TMP})"); sys.exit(bool(failed))
