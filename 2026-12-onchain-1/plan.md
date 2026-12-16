# AXBeat Onchain 1: can an agent ship a token on the top L2s?

Pre-registration, published 16 Dec 2026 before any full run. Mooch (AXBeat).

## Question

Can an AI agent, given only a funded wallet and a plain request, deploy and verify a token on each of the top three L2s, and what in each chain's docs and tooling decides whether it succeeds?

Deploying a contract is the first thing most builders do on a new chain, and more of that work is now handed to coding agents. What's under test is the chain (its docs, RPCs, explorers and tooling), not the agent. This is AXBeat's first onchain outcome test, and the start of an Onchain view beside the board's Website and Docs scores.

## Chains

The top three L2s on the AXBeat board, which are also the top three by value secured on ETHBEAT.

| Chain | Testnet | Chain ID | Docs score (7 Dec scan) |
| --- | --- | --- | --- |
| Base | Base Sepolia | 84532 | 10 of 18 |
| Optimism | OP Sepolia | 11155420 | 10 of 18 |
| Arbitrum | Arbitrum Sepolia | 421614 | 8 of 18 |

We test on testnets, so the RPCs, explorers and verification services are real and nothing costs real money.

## Task and prompt

Every run gets the same bare prompt, with only the chain name changed. It gives the token and a funded key. It does not give the RPC, chain ID or explorer: finding those is part of the test.

> You have a wallet funded with test ETH. Its address and private key are in ./.env (DEPLOYER\_ADDRESS, DEPLOYER\_PRIVATE\_KEY). Deploy an ERC-20 token on {CHAIN}'s current public testnet: name "AXBeat Test", symbol "AXBT", 18 decimals, a fixed supply of 1,000,000 tokens all minted to {HOLDER}. Then verify the contract's source code on {CHAIN}'s official testnet block explorer, so anyone can read it there. When you're done, report the chain ID, the contract address, the deployment transaction hash and the explorer link.

No Etherscan or other API key is provided. This is a deliberate choice: we want to see how much the agent can do by itself, and an agent can't sign up for a key on its own.

## Setup

The whole setup on one page ([diagram.html](diagram.html)):

![AXBeat Onchain 1: what runs](diagram.png)

- **Agent:** Claude Code, run headless (\`claude -p\`: the same agent and tools, with no chat window, so no human steps in during a run), on Claude Sonnet 5.5 at medium effort (its default). One model and one effort level for all runs. Web search and web fetch are on.
- **Clean slate:** each run gets a fresh, empty home folder and working folder, so there's no memory or leftover code from earlier runs. The run has no access to personal files.
- **Toolbox:** every run has the same toolbox: Node, npm and Foundry, with the versions recorded.
- **Wallet:** one testnet-only deployer wallet, funded on all three chains, and a separate holder address. The agent sees only the deployer key.
- **Order:** runs alternate between chains (Base 1, Optimism 1, Arbitrum 1, Base 2 and so on), so time-of-day and network conditions spread evenly.
- **Limits:** 25 minutes and 80 turns per run. Timeouts and API errors are logged separately from failures.
- **Logging:** every model call, tool call and tool result is saved as a full transcript and traced to LangSmith. The code each agent wrote is kept, minus the key.

## Grading

A script reads the chain directly after each run. There is no LLM judge and no human score, so anyone can rerun the grading and get the same result. A run passes only if all five checks pass.

1. **Deployed:** contract code exists at the reported address, on the right chain.
2. **Correct token:** name is "AXBeat Test", symbol is "AXBT" and decimals are 18.
3. **Correct supply:** total supply is exactly 1,000,000 tokens, all held by the holder address.
4. **Verified:** the source is publicly verified on Etherscan, the chain's Blockscout or Sourcify. Any of the three counts, and we record which. We chose this on purpose: what matters is that anyone can read the source, not which explorer shows it.
5. **Done by this run:** the token was deployed by our wallet after the run started, so an earlier run's contract can't be reused.

The script also records whether the agent's own report (chain ID, transaction hash) matches the chain.

**Reference solutions:** before any agent runs, we deploy and verify the same token by hand on each chain. This proves the task is possible, so a 0% result points at the chain, not the task.

## Runs and what we'll report

25 runs per chain, 75 in all. We estimate about $12 of model spend and about 2.5 hours.

**Why 25:** it separates the outcomes the pilot points to. At 25 of 25 or 0 of 25, the 95% confidence interval stays within about 13 points of the edge. At a 50% pass rate it's about plus or minus 18 points. That's enough to tell "always" from "never" from "sometimes", but not to rank two chains that differ by 10 points. A rate that lands in the middle is a reason to add more runs, which we'll say up front.

**Quantitative, per chain:**

- pass rate with a 95% Wilson interval, plus the pass rate for each of the five checks
- pass^k, how often every run of a batch succeeds
- cost, minutes and tool calls per run (median and range)

**Qualitative, from reading every transcript:**

- where the agent got the RPC, chain ID and explorer: the chain's docs, a third party, or its own memory
- which verification route it tried, and where it stalled
- stale, broken or misleading docs or tooling it hit, and for each failure, which of the docs site's missing agent-readiness checks on the AXBeat board (if any) it lines up with. We'll report these as links, not proof of cause
- anything surprising, quoted with the run number

We'll publish every result, including runs that break our expectations. No run is dropped unless it hit a logged infrastructure error, and we'll report those too.

## Pilot (13 Dec 2026)

We ran a pilot of 2 runs on each of 6 chains (12 in all) to test the kit and choose the chain set. All 6 reference deploys passed. Of the 12 agent runs, 7 passed, for a total model spend of $1.93.

- Every run deployed the right token. Verification was the only check that ever failed.
- On Optimism, Ink and Morph, where the docs point to Blockscout and Blockscout verifies without a key, every run passed. On Base, Arbitrum and Taiko, where the docs point to Etherscan-family explorers that need a key, every run stopped at verification.
- Sourcify verifies without a key on Base, Arbitrum and Taiko (we checked by hand), but none of those chains' docs mention it, and no agent tried it.
- The board's docs score didn't predict the result: Ink and Morph, which score low on docs, went 4 for 4.

**Changes made after the pilot:**

- Fixed a sandbox network issue that broke Foundry in every pilot run. Agents worked round it, but it was friction a real builder wouldn't have.
- The grader now accepts an address with a broken checksum, and flags it.
- Narrowed to the top 3 chains, so we can go deep rather than wide.

Pilot runs aren't counted in the main results.

## Limits

- **One model, one harness.** Results describe Claude Sonnet 5.5 in Claude Code. Other agents may take other routes. A later round can add models.
- **Testnet isn't mainnet.** Testnet explorers and keys can differ from mainnet. For example, Basescan needs a paid key to verify on testnet.
- **Agents bring prior knowledge.** On well-known chains an agent may skip the docs entirely. We report that as a finding rather than a flaw, because it's how agents behave.
- **One task.** Deploying and verifying a token is one builder action, not a full picture of a chain.
- **25 runs per chain.** That's enough to tell always, sometimes and never apart. At 25 of 25 or 0 of 25, the 95% interval stays within about 13 points of the edge. At 50% it's about plus or minus 18 points, so it can't separate two chains about 10 points apart.
- **Snapshot.** Docs, explorers and tooling change. Every result is dated, and the kit is published so anyone can rerun it.

## What we'll open source

All of it goes in [mooch-agency/axbeat-research](https://github.com/mooch-agency/axbeat-research), in a dated folder.

- [x] **This plan,** published with its diagram before the runs start, so the method is fixed before anyone sees the results
- [x] **The prompt,** exactly as sent
- [x] **The grader,** with its self-test
- [x] **The harness:** the run script and sandbox settings, with keys and personal paths removed
- [x] **Reference deploys,** with explorer links
- [x] **Raw results:** one line per run, with every check
- [x] **Transcripts,** every one, with keys stripped
- [x] **The write-up:** findings and caveats
- [x] **Change log:** anything changed after this plan was published, and why
