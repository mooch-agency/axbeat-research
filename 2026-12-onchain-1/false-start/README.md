# False start: the first full run (16 Dec 2026)

We ran all 75 runs on 16 Dec 2026, 22:03 to 23:50 UTC, for $7.72. Our setup had flaws that moved the scores, so we
treat this as a dry run, not the result. We publish it anyway, with every transcript, so anyone can see what went wrong.

## What went wrong (our mistakes, not the chains')

- **Copycat verification.** Every agent wrote near-identical code. Once one run verified its source, the explorers
  verified later lookalike contracts automatically. 8 agents saw their contract already marked verified and stopped
  without submitting, so Optimism and Base read low.
- **A sandbox rule broke the compiler install** in every run. Most agents worked round it, but 2 never deployed
  (base-6, optimism-19) and 5 more couldn't verify because of it. Our pre-run check didn't use that rule, so it passed.
- **Runs shared a temp folder**, so some reused compilers and leftover files from earlier runs.
- **Node wasn't reachable** inside the sandbox, though the plan said it was.

## Dry run numbers, for the record

Agent's own verification: Optimism 15/25, Base 5/25, Arbitrum 0/25. Under the plan's original rule (verified by
anyone, at the end of each run): Optimism 23/25, Base 7/25, Arbitrum 0/25.

The second run fixed all four problems. What held in both runs: agents didn't read the docs, Arbitrum agents stopped
at the missing key, and Base agents often declined the keyless explorer as "not official".

Files: `results.jsonl`, `findings-run1.md` (written before we knew the flaws), `prompt-run1.md`, `transcripts/`.
