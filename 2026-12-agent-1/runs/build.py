"""Builds the readable run pages from transcripts/, contracts/ and results.jsonl. Run: python3 -I build.py, then open index.html."""
import json
from pathlib import Path
from statistics import median

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
MODELS = ['opus-5-5', 'opus-5-6', 'sonnet-5-5', 'sonnet-5-6']


def as_text(content):
    if isinstance(content, str):
        return content
    return '\n'.join(x.get('text', '') if isinstance(x, dict) else str(x) for x in content or [])


def read_steps(path):
    """What the agent said and ran, in order, with each command's output beside it."""
    steps, commands = [], {}
    for line in open(path):
        event = json.loads(line)
        content = (event.get('message') or {}).get('content')
        for part in content if isinstance(content, list) else []:
            kind = part.get('type')
            said = part.get('text') if kind == 'text' and event['type'] == 'assistant' else part.get('thinking') if kind == 'thinking' else None
            if said and said.strip():
                steps.append({'k': 'say', 't': said.strip()})
            elif kind == 'tool_use':
                step = {'k': 'run', 'cmd': part['input'].get('command') or json.dumps(part['input'], indent=1), 'why': part['input'].get('description', ''), 'out': None, 'err': False}
                commands[part['id']] = step
                steps.append(step)
            elif kind == 'tool_result' and part.get('tool_use_id') in commands:
                commands[part['tool_use_id']].update(out=as_text(part.get('content')), err=bool(part.get('is_error')))
    return steps


def title(model):
    family, major, minor = model.split('-')
    return f'{family.title()} {major}.{minor}'


results = [json.loads(line) for line in open(ROOT / 'results.jsonl')]
data = HERE / 'data'
data.mkdir(exist_ok=True)
index, table = [], []
for model in MODELS:
    rows = [r for r in results if r['model'] == f'claude-{model}']
    pages = {r['run']: {'code': (ROOT / f"contracts/{r['run']}.sol").read_text(), 'steps': read_steps(ROOT / f"transcripts/{r['run']}.jsonl")} for r in rows}
    (data / f'{model}.js').write_text(f'(window.RUNS ??= {{}})["{model}"] = {json.dumps(pages, ensure_ascii=False)};\n')
    for r in rows:
        index.append({'run': r['run'], 'model': model, 'n': int(r['run'].rsplit('-', 1)[1]), 'pass': r['pass'], 'failed': r['failed_checks'], 'notes': r['notes'], 'saved': r['gas_saved_pct'],
                      'month': r['gas_saved_30_day_rewards_pct'], 'six': r['gas_saved_6_decimal_stake_pct'], 'cost': r['cost_usd'], 'seconds': r['seconds'], 'lines': r['lines'], 'asm': r['assembly_lines'], 'tests': r['own_test_runs']})
    passed = [r['gas_saved_pct'] for r in rows if r['pass']]
    seconds = round(median(r['seconds'] for r in rows))
    table.append([title(model), f'{len(passed)}/{len(rows)}', f'{median(passed):.1f}%', f'{min(passed):.1f} to {max(passed):.1f}%', f"${median(r['cost_usd'] for r in rows):.2f}", f'{seconds // 60}m {seconds % 60:02d}s'])
overview = {'title': 'Gas golf: Claude 5.5 vs 5.6', 'lead': ['Four Claude models each rewrote the same staking contract 20 times to use less gas. An answer only counts if it passes hidden tests that compare it with the original.'],
            'models': {'head': ['Model', 'Passed', 'Gas saved (median)', 'Lowest to highest', 'Cost', 'Time'], 'rows': table}, 'runs': index}
(data / 'runs.js').write_text(f'window.INDEX = {json.dumps(overview, ensure_ascii=False)};\n')
print(f'{len(index)} runs')
