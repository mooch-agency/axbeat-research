"""Recompute the headline numbers from results.jsonl. Standard library only: python3 analyse.py

The 95% range resamples runs within each question. p shuffles the two versions within each question:
under 0.05 means the gap is unlikely to be chance. 20,000 resamples, fixed seed."""
import json, os, random, statistics as st

rows = [json.loads(l) for l in open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "results.jsonl"))]
questions = sorted({r["question"] for r in rows})
rng, N = random.Random(20261028), 20000


def cell(metric, q, v):
    return [r[metric] for r in rows if r["question"] == q and r["version"] == v]


print("Marks")
for v in ("html", "markdown"):
    marks = [r["mark"] for r in rows if r["version"] == v]
    print(f"  {v}: {marks.count('Right')}/{len(marks)} right, {marks.count('Partial')} partly right")

for r in rows:
    r["pages_opened"] = len(r["pages"])
for m in ("reader_tokens", "agent_tokens", "total_tokens", "tool_calls", "pages_opened", "seconds", "cost_usd"):
    cells = [(cell(m, q, "html"), cell(m, q, "markdown")) for q in questions]
    a = st.mean(st.mean(x) for x, _ in cells)
    b = st.mean(st.mean(y) for _, y in cells)
    d = 0 if a > 1000 else 4 if a < 1 else 1
    boots, extreme = [], 0
    for _ in range(N):
        boots.append(st.fmean(st.fmean(rng.choices(y, k=len(y))) - st.fmean(rng.choices(x, k=len(x))) for x, y in cells))
        gap = 0
        for x, y in cells:
            pool = x + y
            rng.shuffle(pool)
            gap += st.fmean(pool[len(x):]) - st.fmean(pool[:len(x)])
        extreme += abs(gap / len(cells)) >= abs(b - a) - 1e-12
    boots.sort()
    lo, hi = boots[int(N * .025)] / a, boots[int(N * .975)] / a
    print(f"{m}: HTML {a:,.{d}f}, Markdown {b:,.{d}f}, change {b / a - 1:+.1%} (95% {lo:+.1%} to {hi:+.1%}), p {max((extreme + 1) / (N + 1), .0001):.2g}")

print("Reader tokens by question")
for q in questions:
    x, y = st.mean(cell("reader_tokens", q, "html")), st.mean(cell("reader_tokens", q, "markdown"))
    print(f"  {q}: {x:,.0f} to {y:,.0f} ({y / x - 1:+.0%})")
