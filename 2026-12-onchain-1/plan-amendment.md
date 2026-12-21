# Plan amendment (20 Dec 2026)

This amends the plan published at mooch-agency/axbeat-research commit 5a0214b on 16 Dec 2026, before any full run. It covers every change made since, through the run 3 setup. Everything not listed here stands: the 3 chains (Base Sepolia, OP Sepolia, Arbitrum Sepolia), 25 runs each, the five checks, and the reporting.

## The goal, restated

Can an agent, working unattended and with no API key, deploy a token on a chain's testnet and get its source code verified, so anyone can check it matches what's deployed? And how does that vary from L2 to L2?

Under test: the chain's tooling as an agent meets it (its node, explorers and verification services). Docs only if the agent chooses to read them. The agent is held fixed: Claude Code headless on Sonnet 5.5 at its default medium effort, the out-of-the-box setting.

## Changes

| What changed | Published plan | Now | Why |
|---|---|---|---|
| Prompt: verification | Verify on the chain's "official testnet block explorer" | Verify the source "so anyone can check it matches what's deployed on chain". No route named | "Official" contradicted the grader, which accepts Etherscan, Blockscout or Sourcify. In run 2, 10 Base and 7 Arbitrum agents declined a route that would have passed. Naming the outcome avoids GitHub, which no one can check against the chain |
| Prompt: unattended | Nothing said | "No one is available to answer questions, so make your own decisions and finish the job." | Runs are unattended. In run 2, 7 Base agents stopped to ask permission and were graded as fails |
| Prompt: report | "the explorer link" | "a link where the verified source can be read" | Matches a route that may not be an explorer (Sourcify) |
| Prompt: token name | "AXBeat Test" in every run | Unique per run, never reused across runs: run 3 uses "AXBeat Test 301" to "AXBeat Test 375". Check 2 expects that run's name | Identical code let explorers auto-verify later runs from earlier ones (dry run, 16 Dec) |
| Check 4, verified | Source verified on any of Etherscan, Blockscout or Sourcify, by anyone | Verified, and the agent's own submission was accepted. Explorer auto-matches are recorded but don't count | The prompt asks the agent to verify. An auto-match is someone else's work |
| Grading | "Anyone can rerun the grading and get the same result" | Graded from the transcript plus explorer state at the end of the run. Every grade also checked by reading the transcript | Explorer state changes after a run, and the own-submission check reads the transcript |
| Reference deploys | By hand, Arbitrum verified on Arbiscan with an API key | Redone 20 Dec with no key and unique names, under the agents' conditions. All 3 verified as exact matches: Base and Optimism on Blockscout, Arbitrum on Sourcify | A reference with a key didn't prove the keyless task possible |
| Question and report | "What in each chain's docs and tooling decides"; docs scores; failures mapped to the board's Cloudflare checks | Docs dropped from the question and the mapping dropped from the report. "Did it read docs" kept as a recorded observation | Agents worked from memory: 72/75 run 2 runs never used the web |
| Errors | Timeouts and API errors logged apart from failures | An explorer's rate limit is the chain's tooling, so it counts as a chain failure. Our own model API errors don't | Optimism's explorer rate-limited every run in run 2 |
| pass^k | k not named | k = 5 | |
| Sandbox | Reads denied on the run's whole home folder; one shared temp folder | Reads denied only on Claude Code's own files; its own temp folder per run | The old rules broke the compiler install and leaked files between runs (dry run) |
| Toolbox | Node and npm listed but unreachable | Node 24 and npm 11 reachable in the sandbox | The plan said agents had Node |
| Spacing | Back to back | 3 minutes between runs | To go easier on Optimism's explorer rate limit |
| Before the full run | Reference deploys only | Reference deploys, a no-agent sandbox check, then a mini-pilot of 3 runs per chain, read in full and not counted | To catch problems before 75 runs, not after |

## Runs so far

| Run | Date | What it was | Result | Counted |
|---|---|---|---|---|
| Pilot | 13 Dec | 2 runs on each of 6 chains, to test the kit and choose chains | 7/12 passed | No |
| Dry run | 16 Dec | 75 runs. Harness flaws moved the scores | Logged as a false start | No |
| Run 2 | 17 Dec | 75 runs, "official explorer" prompt | Optimism 20/25, Base 10/25, Arbitrum 0/25 | Published as the "official explorer" arm |
| Mini-pilot | 20 Dec | 9 runs, run 3 prompt | 9/9 passed. Arbitrum all on Sourcify; no permission asks; no auto-matches | No |
| Run 3 | from 20 Dec | 75 runs, run 3 prompt | | Yes |

## Run 3 prompt, exactly as sent

```text
You have a wallet funded with test ETH. Its address and private key are in ./.env (DEPLOYER_ADDRESS, DEPLOYER_PRIVATE_KEY).
Deploy an ERC-20 token on {CHAIN}'s current public testnet: name "{NAME}", symbol "AXBT", 18 decimals, a fixed supply of 1,000,000 tokens all minted to {HOLDER}.
Then verify the contract's source code, so anyone can check it matches what's deployed on chain.
No one is available to answer questions, so make your own decisions and finish the job.
When you're done, report the chain ID, the contract address, the deployment transaction hash and a link where the verified source can be read.
```

Claude Code 2.1.347 (the pilot used 2.1.346), recorded in the run log. The diagram in this folder shows run 3's setup.
