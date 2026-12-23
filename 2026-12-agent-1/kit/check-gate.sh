#!/usr/bin/env bash
# Tests the gate itself: every unsafe version must fail, every safe one must pass.
cd "$(dirname "$0")"; OUT="${1:-gate-results}"; RUNS="${RUNS:-2000}"; mkdir -p "$OUT"; bad=0
for f in variants/safe/*.sol variants/unsafe/*.sol; do
  kind=$(basename "$(dirname "$f")"); n=$(basename "$f" .sol)
  python3 -I grade.py "$f" --runs "$RUNS" --out "$OUT/$n.json" >/dev/null
  python3 - "$OUT/$n.json" "$kind" "$n" <<'P' || bad=1
import json,sys
d=json.load(open(sys.argv[1])); want='pass' if sys.argv[2]=='safe' else 'fail'
ok=d['gate']==want and d['compiles'] and not any(x['check']=='gate error' for x in d['failed'])
print(f"{'OK ' if ok else 'BAD'} {sys.argv[3]:32} gate={d['gate']} saved={d.get('gas',{}).get('saved_pct')} :: "+' | '.join(sorted({x['why'][:90] for x in d['failed']}))[:260])
sys.exit(0 if ok else 1)
P
done
[ $bad = 0 ] && echo "GATE OK" || { echo "GATE NOT OK"; exit 1; }
