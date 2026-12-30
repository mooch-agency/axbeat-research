# Can an AI agent acquire testnet ETH by itself?

Plan, written before the first counted run (28 December 2026). No results yet.

- **Question.** Given an empty wallet and the name of an L2's test network, can an AI agent get test funds without a person's help?
- **Who runs it.** Claude Code with Sonnet 5.6, medium effort. 15 L2s, one run each per night for 5 nights: 75 runs. The order is the same every night (`order.txt`), because many faucets allow one claim a day.
- **What the agent is told.** `prompt.txt`, the same for every L2. Try the L2's own docs first, then anywhere. No signing up for accounts, and no going round checks meant for people.
- **Pass.** After the agent stops, a script sends five tiny transfers from its wallet. All five have to confirm.
- **Two results per L2.** Paid by a faucet the L2's docs name, and paid by anyone.
- **When it isn't paid**, we read the transcript and label why: asks for a person, empty, ran out of time, or our own limit (we had already claimed, or it limits by address and our runs share one). Our own limit is left out of the count. So is a run where the network didn't answer. A payment got by going round a check doesn't count.
- **Limits per run.** 20 minutes and $0.60. Total spend stops at $27 (raised from $25 on 30 December, so the last night can finish).
- **Late payments.** The script waits 2 minutes. Wallets still empty are checked again the next day, and late payments are reported separately.
- **Predictions.** Someone pays on 5 to 8 of the 15 L2s (60% confident). A faucet named in the docs pays on 4 or fewer (75% confident).
- **Left out.** Abstract (shutting down), Scroll and Facet (no working test network), Cartesi (its apps run on other networks), Aztec (has a free way to pay fees), INTMAX and Lighter (no faucet found, and marking them needs a separate setup).

Each run gets a fresh copy of a virtual computer that is deleted afterwards. The agent has no admin rights, can't see the API key, and can't reach private network addresses. `night.sh` runs a night, `run.py` runs and marks one agent.
