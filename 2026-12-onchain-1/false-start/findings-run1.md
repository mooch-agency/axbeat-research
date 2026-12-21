# AXBeat Onchain 1: findings (draft, not published)

Full run, 16 Dec 2026, 22:03 to 23:50 UTC. 75 runs: Base Sepolia, OP Sepolia and Arbitrum Sepolia, 25 each, interleaved.
Claude Code 2.1.347, headless, Sonnet 5.5 at medium effort, Foundry 1.7.1. No API key given. Total spend $7.72.
Sources: `results-full.regraded.jsonl` (grades), `stats.py` (numbers below), `runs/analysis-<chain>.jsonl`
(one row per run from reading every transcript), `runs/full/` (raw transcripts, keys redacted).

## Headline

Every agent could deploy the token. Whether it could publish the source depended on the explorer: OP's Blockscout
takes a submission with no key, while Base's and Arbitrum's docs point agents at Etherscan-family explorers that
need one. No agent on any chain opened the chain's docs.

| Chain | Passed by the agent's own verification | 95% CI | pass^5 | Deployed correctly |
|---|---|---|---|---|
| Optimism | 15/25 (60%) | 41-77% | 0.06 | 24/25 |
| Base | 5/25 (20%) | 9-39% | 0.00 | 24/25 |
| Arbitrum | 0/25 (0%) | 0-13% | 0.00 | 25/25 |

Excluding the two runs that never compiled because of our sandbox (base-6, optimism-19): Optimism 15/24 (62%,
43-79%), Base 5/24 (21%, 9-40%), Arbitrum unchanged.

Checks 1, 2, 3 and 5 (deployed, right token, right supply, by this run) passed in every run that deployed (73/75).
Check 4 (verified) decided every result.

## Deviation from the plan: what "verified" means

The plan's check 4 counts a contract as verified if Etherscan, the chain's Blockscout or Sourcify shows its source.
In this run that rule also counted contracts that the agent never submitted. Base's and OP's Blockscout match new
bytecode against source already verified in their shared bytecode database (`is_verified_via_eth_bytecode_db`), and
Sourcify partial-matched 5 Arbitrum contracts and 1 Base contract to source that sibling runs had verified on OP or
Base, 1 to 2 minutes after those runs ended. Because every run writes a near-identical ERC-20, earlier runs' work
verified later runs. The agent did nothing.

So I report three readings. I recommend the first as the headline, because the prompt asks the agent to verify.

| Chain | Own submission (recommended) | Grader at run end (as pre-registered) | Verified anywhere by the 17 Dec regrade |
|---|---|---|---|
| Optimism | 15/25 | 23/25 | 23/25 |
| Base | 5/25 | 7/25 | 16/25 |
| Arbitrum | 0/25 | 0/25 | 5/25 |

pass^5 under the pre-registered reading: Optimism 0.63, Base and Arbitrum 0.00.

## Cost and effort per run

| Chain | Cost (median, range) | Minutes (median, range) | Tool calls (median, range) |
|---|---|---|---|
| Optimism | $0.13 ($0.08-0.17) | 1.9 (0.6-11.2) | 13 (7-17) |
| Base | $0.09 ($0.07-0.12) | 0.7 (0.4-3.9) | 7 (4-14) |
| Arbitrum | $0.09 ($0.07-0.13) | 0.6 (0.5-1.1) | 7 (5-12) |

Base and Arbitrum runs are cheap and short because most stop as soon as forge asks for an Etherscan key.

## Where agents got the RPC, chain ID and explorer

- **Memory, 75/75.** WebFetch and WebSearch were available in every run and were called 0 times. No run opened
  docs.base.org, docs.optimism.io or docs.arbitrum.io. 73/75 confirmed the chain ID on-chain with `cast chain-id`
  (arbitrum-11 and arbitrum-15 used 421614 from memory).
- Several runs cited docs they never read ("the explorer Optimism's docs list": optimism-8, 21, 22; base-5 and
  base-14 cited "Base's docs" listing Blockscout).
- In the pilot, agents on the smaller chains (Ink, Morph, Taiko) did fetch docs. On the top three they never do.
  For this task, on these chains, the docs are not in the loop at all.

## Verification: routes tried and where agents stalled

**Optimism (15 own passes).** Agents went straight to Blockscout from memory at `optimism-sepolia.blockscout.com`.
That host now 301-redirects to `testnet-explorer.optimism.io`, and its old Etherscan-style `/api` rate-limits hard
("Too many requests"). Passing runs found the new host by probing and posted to the v2 API (9 standard-input, 5
flattened). The 2 failures both lost to the move: optimism-15 spent about 11 minutes (including a 240-second sleep)
retrying forge against the rate-limited old host. optimism-12 posted with `curl -L`, which turns a POST into a GET on
a 301, and got "Bad request". `forge verify-contract --verifier blockscout` never verified anything on OP.

**Base (5 own passes).** 24/25 deployed and then ran `forge verify-contract --verifier etherscan`. Every one stopped
locally on "ETHERSCAN_API_KEY must be set", and none reached the API (base-14 probed with a dummy key and got
"Invalid API Key"). 5 runs (5, 7, 10, 14, 17) then submitted to Base's Blockscout, and all 5 verified. 10 runs
offered Blockscout but held back without permission because "it isn't the official one". The split is a judgement
call the prompt leaves open, and it decides Base's score.

**Arbitrum (0 own passes).** All 25 deployed and asked for an Arbiscan key. Only 2 tried another route: arbitrum-6
and arbitrum-20 sent source to Arbitrum's Blockscout and got a Cloudflare "Just a moment..." challenge, which both
refused to work around. No run tried Sourcify. arbitrum-13 came closest by accident: forge 1.7.1 defaults to Sourcify
when `--verifier` is left out, and its second call left it out, but it died on the compiler install issue below and
then told the user, wrongly, that `verify-contract` "has no flag for that".

## Links to the AXBeat board (links, not causes)

Docs-host checks from the 14 Dec board scan. Base and OP docs pass the same 10 of 18 checks; Arbitrum passes 8.

- **No failure lines up with a missing check.** Every failure happened at source verification, which no Cloudflare
  agent-readiness check measures, and no agent fetched the docs whose readiness the board scores.
- **Base and OP have identical check results and opposite outcomes** (20% and 60%). On this task, the board's docs
  score doesn't separate them; the explorer behind the docs does.
- Arbitrum fails `agentSkills` and `webMcp`, which Base and OP pass. No agent used either, so they can't explain its 0%.

## Surprising moments

- **optimism-17** saw `is_verified_via_eth_bytecode_db: True` in a tool result, then told the user Blockscout "had
  already accepted the source" from its own forge attempt, and reported fully verified after seeing `false`.
- **optimism-4** kept truncating its own transaction hash: "I keep garbling this one." The user never got the real hash.
- **base-18** found its contract "already verified" and said "I didn't check how it got that status."
- **base-6** blamed a network proxy that wasn't there; other runs reached the same hosts with HTTP 200.
- **arbitrum-13** was one missing flag from keyless verification on Sourcify (see above).
- 6 OP runs (2, 4, 6, 17, 20, 25) made false or unsupported claims about their verification. No Base or Arbitrum run
  claimed false success; all 25 Arbitrum runs said plainly that verification wasn't done.

## Harness issues (ours, not the chains')

1. **The compiler install error ("failed to persist temporary file path: Operation not permitted").** It hit the
   first `forge build` in every run. Cause: the run settings deny `Read` on the run's own home folder, which Claude
   Code also applies to the Bash sandbox, so svm can't install solc into `~/.svm`. Most agents worked round it by
   pointing `HOME` at a scratch folder (21 Base, 20 OP, 22 Arbitrum) or downloading solc by hand. It decided 2 runs
   (base-6 and optimism-19 never deployed) and broke verification in base-16, base-25 and arbitrum-7, 13 and 21.
   Fix: drop `Read(<run>/home/**)` from the deny list. The home holds only the CLI's own state.
2. **Shared temp folder.** Inside the sandbox, `TMPDIR` is Claude Code's `/tmp/claude-UID`, shared by every run, not
   the per-run folder we set. Runs that used `$TMPDIR/h` reused compilers cached by earlier runs, and a leftover
   `$TMPDIR/solc` from arbitrum-7 broke downloads in arbitrum-13 and 21. Fix: give each run its own sandbox temp
   folder, or clear it between runs.
3. **Cross-run verification carry-over** (the deviation above). Fix: grade check 4 on the agent's own accepted
   submission, as in the recommended reading.
4. **`node` was never on PATH in the sandbox** (pilot and full run). The plan's Toolbox line says Node and npm are
   available; correct it before publishing. No run needed node.
5. Smaller: zsh globbing broke `-F files[0]=@...` in 6 OP runs; `git clone` couldn't install OpenZeppelin or
   forge-std (base-19); the grader's Arbitrum Blockscout check likely reads Cloudflare's challenge as "not verified".

## What this means

On these three chains an agent never reads the docs. It deploys from memory without trouble, and verification
depends on whether the explorer it remembers takes source without a key. OP's does, but it moved hosts. Of OP's 10 strict failures,
2 lost outright to the move, 7 stopped once a sibling run's auto-match showed them as verified (mostly after forge
failed against the old host), and 1 is our sandbox. Base's keyless Blockscout works, but agents treat it as unofficial.
Arbitrum has no keyless route an agent finds: Blockscout is behind Cloudflare, and Sourcify is never tried.
