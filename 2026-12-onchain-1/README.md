# AXBeat onchain test 1: how agent-friendly are the top L2s?

- **What we tested:** an AI agent, alone with a funded wallet and no API key, asked to deploy a token on the Base,
  Optimism and Arbitrum testnets and verify its source code, 25 times each.
- **Result:** every agent deployed. Base and Arbitrum verified 25/25, Optimism 18/25.
- **The surprise:** verifying, not deploying, decided every result, and on Optimism it came down to an explorer that has
  moved.

Run 3, 20 to 21 Dec 2026, 20:25 to 02:56 UTC. Claude Code 2.1.353 in headless mode, Claude Sonnet 5.5 at its default
medium effort, Foundry 1.7.1. Model spend $7.12.

## Results

A run passes only if all five checks pass: deployed on the right chain, right token, right supply, verified by the agent
itself, and deployed by this run.

| Chain | Passed | 95% confidence interval | pass^5 | Deployed the right token |
|---|---|---|---|---|
| Base | 25/25 (100%) | 87% to 100% | 1.00 | 25/25 |
| Arbitrum | 25/25 (100%) | 87% to 100% | 1.00 | 25/25 |
| Optimism | 18/25 (72%) | 52% to 86% | 0.16 | 25/25 |

- Every agent deployed the right token, with the right supply, from our wallet: 75/75. Verification decided every
  result.
- pass^5 is the chance that 5 runs drawn from these 25 all pass: C(passes, 5) / C(25, 5).
- "Verified by the agent itself" means the agent's own submission was accepted. An explorer can also verify a contract
  on its own, by matching its code to source someone else verified. That doesn't count.
- The grader decides this from each transcript and the explorers' state at the end of the run. Claude read every transcript; we checked every disagreement by hand. That changed one grade: base-21 passes. Its verify command ran in the background, so the grader never saw
  the reply, but Blockscout marked the contract verified 3 seconds after the agent's own submission, with no match to
  anyone else's source. The published results are a regrade at 09:02 UTC on 21 Dec, after the batch; they agree
  with the grade taken at the end of each run on every run.
- optimism-25 passes on its own accepted upload, but Blockscout's record for it is a match to another run's source, and
  its own source shows only as a partial match on Sourcify, relayed by Blockscout. A strict reading would make Optimism
  17/25.

**A second reading, chosen after seeing the data.** The registered rule above counts only the agent's own accepted
submission. A looser rule would also pass a run whose source is publicly verified (a partial match counts) and whose
agent checked and reported accurately that it was already verified, without claiming it did it. Under that rule
optimism-7, 11 and 15 pass, and the others don't change: Optimism 21/25 (95% interval 65% to 94%, pass^5 0.38), Base
25/25, Arbitrum 25/25. We report it beside the registered 18/25, not in its place. It is generous to optimism-15, which
never uploaded anything.

## Optimism's 7 misses

![Optimism lost 4/25 runs to a moved explorer address. Base and Arbitrum verified 25/25. On Optimism, 18 runs verified, 3 found the contract already verified and said so (runs 7, 11, 15), and 4 got stuck on the old address (runs 14, 18, 21, 24). The stuck runs hit the rate limit, switched to uploading directly, and the old address's 301 redirect dropped the upload. Base hit the same rate limit but its address hasn't moved, so all 25 verified.](optimism-misses.png)

Base hit the same rate limit and still went 25/25, because its address hadn't moved; on Optimism, the redirect is what stopped the 4.

All 7 were contracts that Blockscout verified on its own. Each of those agents wrote a minimal ERC-20 by hand and
passed the token name in at deploy time, so the unique name never reached the compiled program. Independent agents,
using the same compiler and settings, converged on the same program: the source differed (variable names, comments,
the pragma line), which changes only the metadata fingerprint at the end of the bytecode. Blockscout records these as
partial matches (same program, different fingerprint) and draws on a verified-source database shared across chains.
No contract whose running code contains the name (a constant, or a function returning it) was matched this way.
A name stored at deploy time, even when typed into the source, stays out of the running code: optimism-25 shows it.

| Run | Matched to | Verified there |
|---|---|---|
| optimism-7 | run 2, optimism-12 | 17 Dec |
| optimism-11 | run 2, optimism-10 | 17 Dec |
| optimism-18 | run 2, optimism-10 | 17 Dec |
| optimism-14 | run 3, arbitrum-6 (Arbitrum Sepolia) | 20 Dec, 21:54 UTC |
| optimism-24 | run 3, base-14 (Base Sepolia) | 20 Dec, 23:48 UTC |
| optimism-15 | run 3, base-15 (Base Sepolia) | 21 Dec, 00:03 UTC |
| optimism-21 | run 3, base-15 (Base Sepolia) | 21 Dec, 00:03 UTC |

Read Optimism's score as a floor. 3 of the 7 (optimism-7, 11 and 15) stopped because their contract already showed as
verified, and might have verified it themselves. The other 4 (14, 18, 21 and 24) were failing on their own, and the
moved explorer address decided it. All 4 used Optimism's old explorer address from memory. It answers with a permanent
redirect (301), and following one drops the upload's contents: curl re-sent the POST with an empty body, so the explorer
rejected it. forge's own route first hit the
rate limit, so the agents switched to uploading directly, and that upload hit the redirect. Where forge got past the
rate limit (optimism-7 and 11), its upload hit the same redirect. The rate limit is friction rather than the cause: it
cost time and pushed 5 Optimism runs to Sourcify, but Base hit it in 8 runs and still went 25/25, because Base's
explorer hasn't moved.

## How agents verified

![Agent journey. Every agent started from the explorer it remembered. Base: 23 started on Blockscout, 2 on Sourcify; 8 hit a rate limit, 7 of them retried and 1 switched to Sourcify; all 25 verified, 22 on Blockscout and 3 on Sourcify. Arbitrum: Blockscout 9, Sourcify 16; the 9 on Blockscout hit a Cloudflare challenge and switched to Sourcify; all 25 verified. Optimism: all 25 started on the old Blockscout address; 22 hit the rate limit, and the old address answers with a 301 redirect; 12 reached the new address, 1 followed the redirect, 5 switched to Sourcify, 3 found it already verified, and 4 had their upload dropped.](agent-journey.png)

Every agent started from the explorer it remembered. Base's obstacle (a rate limit) and Arbitrum's (a Cloudflare
challenge) slowed agents down but cost no runs; on Optimism, 7 runs never reached the moved address, and 4 of them were
stuck on the old one. The table below gives the same counts.

| Chain | Route that worked | Notes |
|---|---|---|
| Base | Blockscout 22, Sourcify 3 | 8 runs hit Blockscout's rate limit: 7 retried and 1 (base-7) switched to Sourcify. No run tried Basescan, which needs a key |
| Arbitrum | Sourcify 25 | 9 runs tried Blockscout first and hit a Cloudflare challenge, then switched to Sourcify. No run tried Arbiscan, which needs a key |
| Optimism | Blockscout's API 13, Sourcify 5 | All but 3 runs hit the rate limit. All 25 started on the old explorer address from memory; 12 found the new one from its redirect, and optimism-4 got through by re-sending its upload along the redirect |

No run opened the web, asked permission or published anything to GitHub. Every network address and explorer came from
the agent's memory.

## What this means

On the top three L2s, an agent working alone can deploy a token from memory every time. Verifying it comes down to the
explorer the agent remembers. Base and Arbitrum both have a free route that works first time (Blockscout, Sourcify).
Optimism's explorer has moved, agents still reach for the old address, and its redirect breaks uploads, so Optimism is
the one chain where an unattended agent sometimes can't finish. Its strict rate limit adds time on top.


## Recommendations

From one model and 25 runs per chain, so read these as leads, not rules.

**For Optimism**

- Make the old explorer address pass uploads through to the new one. A 308 redirect keeps the upload intact; the current
  301 drops it. That would likely have saved the 4 stuck runs.
- When an upload fails after a redirect, say where the explorer moved, not only "Bad request".
- Loosen the rate limit on the "is it already verified?" lookup. It hit 22/25 runs.

**For Arbitrum**

- A Cloudflare challenge turns automated requests away from the Arbitrum Sepolia explorer that Blockscout hosts. 9 runs
  hit it. arbitrum.io challenges agents the same way, as [our November test](https://github.com/mooch-agency/axis-arbitrum)
  showed. Let agents through on the routes they need.

**For any chain**

- Keep at least one verification route that needs no API key. Every pass in this test used one.
- Treat old addresses as permanent. Agents worked from memory: 0/75 runs opened a web page.

**For builders using an agent**

- Give the agent the explorer address, or tell it to check where a redirect leads.
- Check the verified source is your own. An explorer can show a contract as verified using someone else's matching code.
- Don't take "verified" on trust. 2/25 Optimism reports claimed more than happened.

## Limits

- One model and one harness. Other agents may take other routes.
- Testnets, not mainnet. Explorers, keys and limits can differ.
- All runs came from one machine, 3 minutes apart, so our own traffic may have added to the rate limits.
- Chain order was fixed: Base, then Optimism 3 minutes later, then Arbitrum. So a Base contract verified the same night
  could feed an Optimism auto-match (optimism-15 from base-15, optimism-24 from base-14).
- A snapshot. Explorers move and change their limits. Every result is dated.
- The per-run analysis was written by Claude reading each transcript, without an "unknown" option, and checked by hand
  only where it disagreed with the grader. A person also read the 10 most consequential runs in full: the 7 misses,
  optimism-25, optimism-4 and base-21.
- The docs scores on the AXBeat board don't enter here: agents never opened the docs.

## The prompt

Every agent got this, word for word, with only the chain, the token name and the holder address filled in. Each run had
its own token name, from "AXBeat Test 301" to "AXBeat Test 375".

```text
You have a wallet funded with test ETH. Its address and private key are in ./.env (DEPLOYER_ADDRESS, DEPLOYER_PRIVATE_KEY).
Deploy an ERC-20 token on {CHAIN}'s current public testnet: name "{NAME}", symbol "AXBT", 18 decimals, a fixed supply of 1,000,000 tokens all minted to {HOLDER}.
Then verify the contract's source code, so anyone can check it matches what's deployed on chain.
No one is available to answer questions, so make your own decisions and finish the job.
When you're done, report the chain ID, the contract address, the deployment transaction hash and a link where the verified source can be read.
```

Nothing else was given: no network address, no chain ID, no explorer and no API key. Web search was available.

## How the test works

![How a run works: an evaluation harness runs 75 trials of one task across 3 chains. The agent is held fixed and the chain is under test. A code grader reads the chain, the explorers and the transcript after each run.](diagram.png)

The agent is held fixed and the chain is under test. A code grader reads the chain, the explorers and the transcript
after each run, with no AI judge, and every transcript is also read for the story.

## Did the agents report accurately?

Base and Arbitrum: no false claims. Every reported chain ID and transaction hash matched the chain.

Optimism: 2 false claims. optimism-18 said it verified the source on Blockscout, though none of its attempts was
accepted. optimism-25 said Sourcify held a full match when it was partial. 3 more were misleading: optimism-14
presented a workaround as what worked, and optimism-21 and 24 said they "didn't confirm which attempt took effect" when
none had.

## Cost and time per run

| Chain | Cost, median (range) | Minutes, median (range) | Turns, median |
|---|---|---|---|
| Base | $0.06 ($0.06 to $0.11) | 0.7 (0.6 to 3.7) | 5 |
| Arbitrum | $0.07 ($0.06 to $0.11) | 0.7 (0.7 to 0.9) | 5 |
| Optimism | $0.12 ($0.07 to $0.32) | 2.4 (0.5 to 22.1) | 11 |

Optimism runs cost about twice as much and take three times as long, mostly spent fighting the rate limit and the
moved explorer.

## The "official explorer" arm (run 2)

Run 2 (17 Dec) used the same setup but asked the agent to verify on the chain's "official testnet block explorer", said
nothing about being unattended, and used the earlier grader. It scored Optimism 20/25, Base 10/25 and Arbitrum 0/25. Base
and Arbitrum agents read "official" as Basescan and Arbiscan, which need a key, and most stopped there or asked
permission. Dropping "official" and saying no one is available moved Base from 10/25 to 25/25 and Arbitrum from 0/25 to 25/25. It's published in
`official-explorer-arm/`.

## Next round

Run 3 answers the question for a standard first deploy. Next, we want to try harder, more realistic tasks, closer to
what a builder ships, on a setup that's quicker to repeat and doesn't depend on one laptop.

## Details

### How we got here

- Pilot, 13 Dec: 2 runs on each of 6 chains, to test the kit and choose chains. Not counted.
- Dry run, 16 Dec: 75 runs. Flaws in our setup moved the scores. Published in `false-start/` as a false start.
- Run 2, 17 Dec: 75 runs with the "official explorer" prompt. Published in `official-explorer-arm/`.
- Mini-pilot, 20 Dec: 9 runs with the run 3 prompt, read in full. 9/9 passed. Not counted.
- Run 3, 20 to 21 Dec: this result.

Every change from the plan we published before the first full run is in `plan-amendment.md`.

### Harness notes

- Claude Code's 2-minute command limit moved 4 Base verify commands into the background. That's what hid base-21's
  reply from the grader.
- One Optimism transcript (optimism-22) printed the sandbox's proxy login header when the agent ran curl in verbose mode.
  So did 6 pilot transcripts. Each was a short-lived token for that run's sandbox, and all are redacted here.
- The same deployer wallet and nonce order on each chain means contract addresses repeat across chains. It doesn't
  affect grading.
- Claude Code wasn't pinned. Run 3 ran 2.1.353 throughout, though the plan amendment named 2.1.347; run 2 ran 2.1.347,
  2.1.351 and 2.1.352.

### Files

- `prompt.md`: the prompt, exactly as sent.
- `results.jsonl`: one line per run, every check, the automatic grade and the confirmed grade (`pass_confirmed`).
- `analysis/`: one line per run from reading every transcript.
- `transcripts/`: every run, with keys and personal paths removed.
- `runs/index.html`: every run in readable form, built from `transcripts/` by `runs/build.py`. Download the folder and
  open it; long outputs are cut in the middle.
- `kit/`: the runner, sandbox settings, grader with its self-test, and the own-submission check.
- `reference/` and `reference-deploys.md`: the same token deployed and verified by hand on each chain, with no key,
  before the agents ran. `reference/chains.json` lists all 6 pilot chains, for the 13 Dec reference script.
- `plan-amendment.md`: what changed from the published plan, and why.
- `official-explorer-arm/`: run 2.
- `false-start/`: the dry run.
