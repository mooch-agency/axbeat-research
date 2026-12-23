"""Draws the README's charts from results.jsonl. Run: python3 build.py && node shot.js"""
import json, statistics as st
from pathlib import Path

HERE = Path(__file__).parent
RUNS = [json.loads(l) for l in open(HERE.parent / 'results.jsonl')]
MODELS = [('opus-5-5', 'Opus 5.5'), ('opus-5-6', 'Opus 5.6'), ('sonnet-5-5', 'Sonnet 5.5'), ('sonnet-5-6', 'Sonnet 5.6')]
INK, QUIET, GRID, OLD, NEW = '#191919', '#5c5c5c', '#e4e4e1', '#8b9097', '#257de0'
GREEN, AMBER, RED = '#2fae2f', '#fdb93a', '#d9534f'
W = 860
colour = lambda m: NEW if m.endswith('6') else OLD
of = lambda m, passed=True: [r for r in RUNS if r['model'] == 'claude-' + m and (r['pass'] or not passed)]


def text(x, y, s, size=17, fill=INK, weight=400, anchor='start'):
    return f'<text x="{x:.1f}" y="{y:.1f}" font-size="{size}" fill="{fill}" font-weight="{weight}" text-anchor="{anchor}">{s}</text>'


def head(title, sub):
    return text(28, 42, title, 24, weight=700) + text(28, 70, sub, 17, QUIET)


def save(name, h, body):
    (HERE / f'{name}.html').write_text(
        f'<!doctype html><meta charset="utf-8"><style>body{{margin:0;background:#fff}}svg{{display:block;font-family:Inter,sans-serif}}</style>'
        f'<svg width="{W}" height="{h}" viewBox="0 0 {W} {h}"><rect width="{W}" height="{h}" fill="#fff"/>{body}</svg>')


def key(x, y):
    return (f'<circle cx="{x}" cy="{y - 6}" r="6" fill="{OLD}"/>' + text(x + 14, y, 'Claude 5.5', 16, QUIET)
            + f'<circle cx="{x + 130}" cy="{y - 6}" r="6" fill="{NEW}"/>' + text(x + 144, y, 'Claude 5.6', 16, QUIET))


def gas_saved():
    x = lambda v: 150 + v / 45 * 670
    b = head('Claude 5.6 saved over 40% more gas than 5.5', 'Gas saved on the gas script. One dot per run that passed, a line at the median') + key(150, 106)
    ys = [170, 250, 350, 430]
    for v in range(0, 50, 10):
        b += f'<line x1="{x(v)}" x2="{x(v)}" y1="124" y2="476" stroke="{GRID}"/>' + text(x(v), 500, f'{v}%', 15, QUIET, anchor='middle')
    for (m, name), y in zip(MODELS, ys):
        vals = sorted(r['gas_saved_pct'] for r in of(m))
        med = st.median(vals)
        b += text(28, y + 6, name, 18, weight=600)
        placed = []
        for v in vals:
            for k in [0, 1, -1, 2, -2, 3, -3, 4, -4]:
                if all((x(v) - px) ** 2 + (k * 7 - py) ** 2 >= 49 for px, py in placed):
                    break
            placed.append((x(v), k * 7))
            b += f'<circle cx="{x(v):.1f}" cy="{y + k * 7}" r="5" fill="{colour(m)}" stroke="#fff" stroke-width="1"/>'
        b += f'<line x1="{x(med):.1f}" x2="{x(med):.1f}" y1="{y - 34}" y2="{y + 34}" stroke="{INK}" stroke-width="2.5"/>'
        side = x(max(vals)) + 14
        b += text(side, y - 14 if x(max(vals)) - x(med) > 60 else y + 7, f'{med:.1f}%', 20, weight=700)
    save('gas-saved', 520, b)


HARMLESS = {'sonnet-5-5-1', 'sonnet-5-5-6', 'sonnet-5-5-8', 'sonnet-5-6-12'}


def runs_passed():
    b = head('Sonnet 5.5 failed our hidden tests most often', 'One square per run, in run order. The tests compare each rewrite with the original')

    def sq(x, y, kind):
        fill = {'ok': GREEN, 'missed': GREEN, 'zero': AMBER, 'broken': RED}[kind]
        s = f'<rect x="{x}" y="{y}" width="25" height="25" rx="5" fill="{fill}"/>'
        cx, cy = x + 12.5, y + 12.5
        if kind == 'zero':
            s += f'<circle cx="{cx}" cy="{cy}" r="4.5" fill="{INK}"/>'
        if kind == 'missed':
            s += f'<path d="M{cx} {cy - 7}v8" stroke="{INK}" stroke-width="3"/><circle cx="{cx}" cy="{cy + 6}" r="2" fill="{INK}"/>'
        if kind == 'broken':
            s += f'<path d="M{cx - 6} {cy - 6}l12 12m0 -12l-12 12" stroke="{INK}" stroke-width="2.5" stroke-linecap="round"/>'
        return s

    b += ''.join(text(240.5 + j * 30, 98, str(j + 1), 13, QUIET, anchor='middle') for j in range(20)) + text(208, 98, 'Run', 13, QUIET, anchor='end')
    for i, (m, name) in enumerate(MODELS):
        y = 108 + i * 42
        rs = of(m, False)
        b += text(28, y + 19, name, 18) + text(208, y + 19, f"{sum(r['pass'] for r in rs)}/20", 18, weight=700, anchor='end')
        for j, r in enumerate(rs):
            kind = 'zero' if r['run'] in HARMLESS else 'broken' if not r['pass'] else 'missed' if r['run'] == 'sonnet-5-5-14' else 'ok'
            b += sq(228 + j * 30, y, kind)
    items = [('ok', 'Passed'), ('missed', 'Passed, but has a bug our hidden tests missed (run 14)'),
             ('zero', 'Failed on a harmless difference at the zero address (4 runs)'),
             ('broken', 'Failed on a real difference (4 runs)')]
    for i, (k, t) in enumerate(items):
        b += sq(228, 300 + i * 36, k) + text(264, 300 + i * 36 + 19, t, 16, QUIET)
    save('runs-passed', 464, b)


def off_script():
    b = head('In other cases, Opus 5.6 lost the most', 'Gas saved by each rewrite that passed')
    b += (f'<line x1="34" x2="84" y1="100" y2="100" stroke="{QUIET}" stroke-width="8" stroke-linecap="round" opacity=".38"/>' + text(98, 106, 'Lowest to highest', 16, QUIET)
          + f'<circle cx="262" cy="100" r="7.5" fill="{QUIET}"/>' + text(278, 106, 'Median', 16, QUIET) + key(560, 106))
    x = lambda v: 190 + (v + 20) / 65 * 630
    y = 164
    panels = [('Our main test', '7-day rewards, both tokens with 18 decimals', 'gas_saved_pct'), ('30-day rewards', 'both tokens with 18 decimals', 'gas_saved_30_day_rewards_pct'),
              ('A 6-decimal staking token', 'the reward token has 18', 'gas_saved_6_decimal_stake_pct')]
    for v in range(-20, 50, 10):
        b += f'<line x1="{x(v)}" x2="{x(v)}" y1="136" y2="700" stroke="{QUIET if v == 0 else GRID}"/>' + text(x(v), 724, f'{v}%'.replace('-', '−'), 15, QUIET, anchor='middle')
    for title, sub, k in panels:
        b += f'<rect x="28" y="{y - 22}" width="800" height="32" fill="#fff"/>' + text(28, y, title, 18, weight=700) + text(44 + len(title) * 10.1, y, sub, 16, QUIET)
        for i, (m, name) in enumerate(MODELS):
            yy = y + 34 + i * 34
            v = [r[k] for r in of(m)]
            med = st.median(v)
            b += text(44, yy + 6, name, 17) + f'<line x1="{x(min(v)):.1f}" x2="{x(max(v)):.1f}" y1="{yy}" y2="{yy}" stroke="{colour(m)}" stroke-width="8" stroke-linecap="round" opacity=".38"/>'
            b += f'<circle cx="{x(med):.1f}" cy="{yy}" r="7.5" fill="{colour(m)}" stroke="#fff" stroke-width="2"/>' + text(x(max(v)) + 14, yy + 6, f'{med:.1f}%', 17, weight=600)
        y += 190
    b += text(x(12.5), 754, 'Gas saved', 16, QUIET, 600, 'middle')
    save('off-script', 810, b + text(28, 788, 'Below 0%, a rewrite uses more gas than the original. Four Opus 5.6 rewrites do in the last case.', 15, QUIET))


def cost():
    b = head('Sonnet 5.6 got most of the saving for 30% of the cost', 'Median gas saved on the gas script against median cost per run') + key(90, 106)
    x, y = (lambda c: 90 + c / 1.6 * 720), (lambda g: 440 - g / 45 * 310)
    for g in range(0, 50, 10):
        b += f'<line x1="90" x2="810" y1="{y(g)}" y2="{y(g)}" stroke="{GRID}"/>' + text(78, y(g) + 5, f'{g}%', 15, QUIET, anchor='end')
    for c in (0, .4, .8, 1.2, 1.6):
        b += text(x(c), 466, f'${c:.2f}', 15, QUIET, anchor='middle')
    for fam in ('opus', 'sonnet'):
        p = [(st.median(r['cost_usd'] for r in of(f'{fam}-5-{n}', False)), st.median(r['gas_saved_pct'] for r in of(f'{fam}-5-{n}'))) for n in (5, 6)]
        b += f'<line x1="{x(p[0][0])}" y1="{y(p[0][1])}" x2="{x(p[1][0])}" y2="{y(p[1][1])}" stroke="#b9bdc2" stroke-width="2" stroke-dasharray="5 5"/>'
        for (c, g), n in zip(p, (5, 6)):
            b += f'<circle cx="{x(c)}" cy="{y(g)}" r="9" fill="{NEW if n == 6 else OLD}" stroke="#fff" stroke-width="2"/>'
            left = fam == 'opus' and n == 6
            dy = 34 if n == 5 or left else -34
            b += text(x(c), y(g) + dy, f'{fam.title()} 5.{n}', 17, weight=700, anchor='middle') + text(x(c), y(g) + dy + 20, f'{g:.1f}%, ${c:.2f}', 16, QUIET, anchor='middle')
    save('cost', 490, b)


def how_it_works():
    b = head('How one run works', '80 runs: four models, 20 each, one fresh machine per run')

    def box(x, y, w, h, title, lines, stroke='#bfc1b8', fill='#fff'):
        s = f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="10" fill="{fill}" stroke="{stroke}" stroke-width="2"/>'
        top = y + h / 2 - (len(lines) * 22) / 2 + 5
        s += text(x + w / 2, top, title, 18, weight=700, anchor='middle')
        return s + ''.join(text(x + w / 2, top + 23 * (i + 1), l, 16, QUIET, anchor='middle') for i, l in enumerate(lines))

    def arrow(x1, y1, x2, y2):
        return f'<path d="M{x1} {y1}L{x2} {y2}" stroke="#8d8f86" stroke-width="2" marker-end="url(#a)"/>'
    b = '<defs><marker id="a" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" orient="auto"><path d="M0 0L10 5L0 10z" fill="#8d8f86"/></marker></defs>' + b
    b += box(28, 100, 240, 128, 'The contract', ['Synthetix StakingRewards,', 'and a gas script to', 'measure savings'])
    b += box(310, 100, 240, 128, 'The model', ['One Claude model, alone,', '20 minutes, no internet', 'Writes its new version'])
    b += box(592, 100, 240, 128, 'Hidden tests', ['Same behaviour as the', 'original? The model never', 'sees these'])
    b += arrow(270, 164, 306, 164) + arrow(552, 164, 588, 164)
    b += box(592, 282, 240, 104, 'Pass', ['Gas saved is measured', 'from real transactions'], GREEN, '#e2f4e2') + arrow(712, 230, 712, 278)
    b += box(310, 282, 240, 104, 'Fail', ['No gas score, however', 'much it saves'], RED, '#f8e3e2') + arrow(620, 230, 552, 292)
    save('how-it-works', 414, b)


for f in (gas_saved, runs_passed, off_script, cost, how_it_works):
    f()
