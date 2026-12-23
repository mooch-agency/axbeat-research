"""Recomputes the README's numbers from results.jsonl. Run: python3 -I verdict.py"""
import json
import math
import random
from pathlib import Path
from statistics import median

RUNS = [json.loads(line) for line in open(Path(__file__).resolve().parent / 'results.jsonl')]
MODELS = ['claude-opus-5-5', 'claude-opus-5-6', 'claude-sonnet-5-5', 'claude-sonnet-5-6']
PAIRS = [('claude-opus-5-6', 'claude-opus-5-5'), ('claude-sonnet-5-6', 'claude-sonnet-5-5'), ('claude-sonnet-5-6', 'claude-opus-5-6')]
SCORES = {'our script': 'gas_saved_pct', '30-day rewards': 'gas_saved_30_day_rewards_pct', '6-decimal staking token': 'gas_saved_6_decimal_stake_pct', 'both tokens 6 decimals': 'gas_saved_both_6_decimals_pct'}
# Failed only because of a record for the zero address, which nobody can use.
HARMLESS = {'sonnet-5-5-1', 'sonnet-5-5-6', 'sonnet-5-5-8', 'sonnet-5-6-12'}


def wilson(k, n, z=1.959964):
    p = k / n
    centre = (p + z * z / 2 / n) / (1 + z * z / n)
    half = z * math.sqrt(p * (1 - p) / n + z * z / 4 / n / n) / (1 + z * z / n)
    return p, centre - half, centre + half


def newcombe(new, old, n=20):
    """95% range for the difference between two pass rates, in points."""
    (p2, l2, u2), (p1, l1, u1) = wilson(new, n), wilson(old, n)
    d = p2 - p1
    return [100 * x for x in (d, d - math.hypot(p2 - l2, u1 - p1), d + math.hypot(u2 - p2, p1 - l1))]


def bootstrap(new, old, n=10_000):
    """95% range for the difference between two medians, in points."""
    r = random.Random(1)
    draws = sorted(median(r.choices(new, k=len(new))) - median(r.choices(old, k=len(old))) for _ in range(n))
    return median(new) - median(old), draws[int(.025 * n)], draws[int(.975 * n) - 1]


show = lambda t: f'{t[0]:+.1f} ({t[1]:.1f} to {t[2]:.1f})'
runs = {m: [r for r in RUNS if r['model'] == m] for m in MODELS}
passed = {m: [r for r in runs[m] if r['pass']] for m in MODELS}
for m in MODELS:
    print(m, f'{len(passed[m])}/20 passed', *(f'| {k} {median(r[f] for r in passed[m]):.2f}% ({min(r[f] for r in passed[m]):.1f} to {max(r[f] for r in passed[m]):.1f})' for k, f in SCORES.items()),
          f"| ${median(r['cost_usd'] for r in runs[m]):.2f} | {median(r['seconds'] for r in runs[m]):.0f}s | {math.floor(median(r['lines'] for r in runs[m]) + .5)} lines, {math.floor(median(r['assembly_lines'] for r in runs[m]) + .5)} assembly")
print(f"total ${sum(r['cost_usd'] for r in RUNS):.2f}")
for new, old in PAIRS:
    print(f'\n{new} minus {old}')
    print('  pass rate', show(newcombe(len(passed[new]), len(passed[old]))))
    ok = [sum(r['pass'] or r['run'] in HARMLESS for r in runs[m]) for m in (new, old)]
    print('  pass rate, ignoring the zero address', ok, show(newcombe(*ok)))
    for k, f in SCORES.items():
        print(f'  gas saved, {k}', show(bootstrap([r[f] for r in passed[new]], [r[f] for r in passed[old]])))
