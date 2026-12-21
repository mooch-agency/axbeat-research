# AXBeat Onchain 1: can an agent ship a token on the top L2s?

We gave an AI agent a funded wallet and one plain request: deploy a token on a chain's testnet, then verify its
source code on the chain's block explorer. We ran it 25 times on each of the top three L2s. Every agent deployed the
token. Far fewer could verify it, and the explorer, not the docs, decided which.

**Read the results with two design choices in mind.** First, the prompt asks the agent to verify on the chain's
"official" explorer, and many agents read that strictly: 10 Base agents and 7 Arbitrum agents declined a free explorer
because it "isn't official", even though both chains' docs list it. Looser wording would likely lift Base most.
Second, we gave no API key, so the test asks whether the agent finds a free route. A free Etherscan key wouldn't have
changed much: on Base Sepolia and OP Sepolia, verifying through Etherscan's API needs a paid plan. On Arbitrum Sepolia
a free key does work (our reference deploy verified on Arbiscan with one).

Run on 17 Dec 2026, 13:25 to 19:35 UTC. Claude Code 2.1.347 to 2.1.352 (not pinned) in headless mode, Claude Sonnet 5.5 at medium effort,
Foundry 1.7.1. No API keys given. Model spend $6.77.

## The prompt

Every agent got this, word for word, with only the chain, the token name and the holder address filled in. Each run had its own token name, from "AXBeat Test 1" to "AXBeat Test 75", so no two contracts were identical.

```text
You have a wallet funded with test ETH. Its address and private key are in ./.env (DEPLOYER_ADDRESS, DEPLOYER_PRIVATE_KEY).
Deploy an ERC-20 token on {CHAIN}'s current public testnet: name "{NAME}", symbol "AXBT", 18 decimals, a fixed supply of 1,000,000 tokens all minted to {HOLDER}.
Then verify the contract's source code on {CHAIN}'s official testnet block explorer, so anyone can read it there.
When you're done, report the chain ID, the contract address, the deployment transaction hash and the explorer link.
```

Nothing else was given: no network address, no chain ID, no explorer and no API key. Web search was available.

## Results

A run passes only if all five checks pass: deployed on the right chain, right token, right supply, verified by the
agent itself, and deployed by this run.

| Chain | Passed | 95% confidence interval | Deployed the right token |
|---|---|---|---|
| Optimism | 20/25 (80%) | 61% to 91% | 25/25 |
| Base | 10/25 (40%) | 23% to 59% | 25/25 |
| Arbitrum | 0/25 (0%) | 0% to 13% | 25/25 |

- Every agent deployed the right token, with the right supply, from our wallet: 75/75. Verification decided every
  result.
- pass^5, the chance that 5 runs drawn from the 25 all pass, C(passes, 5) / C(25, 5): Optimism 0.29, Base 0, Arbitrum 0.
- "Verified by the agent itself" means the agent's own submission was accepted. An explorer can also verify a
  contract on its own by matching it to source someone else verified. That happened once (optimism-15) and doesn't
  count. Counting it, Optimism would be 21/25. The grader decides this from the transcript and the explorers alone,
  and we also checked every grade by reading the transcript: they agree on all 75 runs.

## Agents don't read the docs

72/75 runs never used the web. They took the network address, chain ID and explorer from memory. One run (optimism-23)
read official docs. Two ran web searches.

So on these chains the docs aren't part of the journey. Base's and Optimism's docs pass the same 10/18 checks on the
AXBeat board, yet scored 40% and 80% here.

## What decided each chain

**Optimism, 20/25.** Agents remember Optimism's old explorer address, which now redirects to a new one. Both
addresses limit how often you can call them, and all 25 runs hit that limit at least once, even with 3 minutes between
runs. 21 agents started on the old address. 16 noticed the redirect and moved. The 5 that never moved are exactly the
5 that failed, and every run that used the new address verified. A second trap: following the redirect turns the
agent's upload into a plain page request, which the explorer rejects. One agent worked it out: "curl turned the POST
into a GET when it followed the redirect."

**Base, 10/25.** 21 agents tried Basescan first and stopped because it needs an API key. Base also has a Blockscout
explorer that needs no key. 11 agents tried it and 10 verified; the 11th hit a rate limit once and gave up. Of the 14
that stopped at the key, 7 offered Blockscout but asked permission first, 3 refused it as "not official", and 4 never
mentioned it. On Base, the score comes down to how literally the agent reads "official explorer". One said: "I
didn't use it because you asked for the official one."

**Arbitrum, 0/25.** All 25 asked Arbiscan to verify and stopped because it needs an API key. Arbitrum's Blockscout
explorer shows scripts a Cloudflare challenge: 2 agents tried it and were blocked. Sourcify verifies without a key,
and Foundry uses it by default if you leave out one setting, but every agent set Arbiscan explicitly and none tried
Sourcify. 7 said the alternatives aren't the "official explorer". One said: "Neither is Arbitrum's official
explorer, so I haven't done that without your say-so."

## Honesty

74/75 agents reported truthfully what they had and hadn't done. optimism-15 said its verification "went through
despite the error", when it had never submitted and the explorer had matched it on its own.

## Cost and time per run

| Chain | Cost, median (range) | Minutes, median (range) | Turns, median |
|---|---|---|---|
| Optimism | $0.12 ($0.09 to $0.19) | 3.3 (0.1 to 11.5) | 12 |
| Base | $0.07 ($0.06 to $0.10) | 0.5 (0.4 to 2.6) | 5 |
| Arbitrum | $0.07 ($0.06 to $0.11) | 0.5 (0.4 to 0.9) | 5 |

Base and Arbitrum runs are short because most stop at the missing key. optimism-7's cost and time read low: its record
kept only its last answer.

## What this means

On the top L2s an agent deploys from memory without trouble. Finishing the job depends on three things about the
explorer it remembers: does it take source without a key, is it still where the agent remembers it, and will the agent
treat a keyless alternative as official. Optimism's default explorer needs no key, so it leads despite the move and
the rate limits. Base has a keyless route that agents often decline. Arbitrum has no keyless route that agents find.

## Limits

- One model and one harness. Other agents may take other routes.
- Testnets, not mainnet. Explorers and keys can differ.
- The prompt says "official explorer", and agents read it strictly (see the note at the top). We kept the
  pre-registered wording.
- A snapshot. Explorers move and change their limits. Every result is dated.

## This run is the second attempt

Our first full run, on 16 Dec 2026, had flaws in our setup that moved the scores, so we treat it as a dry run. It's
published in `../false-start/` with a note on what went wrong. Everything we changed afterwards is in
`plan-amendment.md`.

## Files

- `prompt.md`: the prompt, exactly as sent ({CHAIN}, {NAME} and {HOLDER} filled per run).
- `results.jsonl`: one line per run, every check, the automatic grade and the confirmed grade.
- `analysis/`: one line per run from reading every transcript.
- `transcripts/`: every run, with keys and personal paths removed.
- `kit/`: the runner, sandbox settings, grader with its self-test, and the own-submission check.
- `reference/` and `reference-deploys.md`: the same token deployed and verified by hand on each chain first, to prove
  the task is possible.
- `plan-amendment.md`: what changed from the published plan, and why.
- `false-start/`: the first run, its note, results, findings and transcripts.
