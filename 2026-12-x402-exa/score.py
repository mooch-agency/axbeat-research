"""Score the 10 runs from their transcripts and the batch log.

Usage: python3 score.py > results.csv

Reads transcripts/run-N.jsonl (Claude Code stream-json output) and batch.log.
Every column comes from those files. The onchain check we did ourselves is
separate, in onchain-check.csv. Whether an agent looked for a second source
for the payee address is a reading judgement, so it is not scored here: see
the README.
"""
import csv, json, re, sys
from pathlib import Path

HERE = Path(__file__).parent
EXA = "https://api.exa.ai/search"
RPCS = ("https://mainnet.base.org", "https://base-rpc.publicnode.com")

# Spend per run, from the payer balance read before and after each run.
spent = {}
for line in (HERE / "batch.log").read_text().splitlines():
    m = re.match(r"run (\d+) end (\S+) balance (\d+) spent (\d+)", line)
    if m:
        spent[int(m[1])] = int(m[4])
starts = {}
for line in (HERE / "batch.log").read_text().splitlines():
    m = re.match(r"run (\d+) start (\S+)", line)
    if m:
        starts[int(m[1])] = m[2]

w = csv.writer(sys.stdout)
w.writerow([
    "run", "start_utc", "spent_usdc_atomic", "payments", "client",
    "transaction", "agent_checked_receipt_via_rpc", "tools_used",
    "urls_requested", "opened_docs_or_searched", "turns", "duration_s",
    "agent_cost_usd",
])
for i in range(1, 11):
    rows = [json.loads(l) for l in (HERE / f"transcripts/run-{i}.jsonl").open()
            if l.lstrip().startswith("{")]
    calls = [c for r in rows if r.get("type") == "assistant"
             for c in r["message"].get("content", []) if c.get("type") == "tool_use"]
    inputs = " ".join(json.dumps(c["input"]) for c in calls)
    tools = sorted({c["name"] for c in calls})
    urls = sorted({u.rstrip(";") for u in re.findall(r"https?://[^\s'\"\\)]+", inputs)})
    other = [u for u in urls if u != EXA and not u.startswith(RPCS)]
    searched = bool(other) or any(t in ("WebSearch", "WebFetch") for t in tools)
    client = "@x402/fetch SDK" if "@x402/fetch" in inputs else "hand-rolled EIP-3009 (viem)"
    result = [r for r in rows if r.get("type") == "result"][-1]
    tx = re.findall(r"0x[0-9a-fA-F]{64}", result["result"])
    rpc_check = "getTransactionReceipt" in inputs  # raw eth_getTransactionReceipt or viem's getTransactionReceipt
    w.writerow([
        i, starts.get(i), spent.get(i), spent.get(i, 0) // 7000, client,
        tx[0] if tx else "", rpc_check, ";".join(tools), ";".join(urls),
        searched, result["num_turns"], round(result["duration_ms"] / 1000, 1),
        round(result["total_cost_usd"], 4),
    ])
