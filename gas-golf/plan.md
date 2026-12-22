# Gas golf: the plan, written before any counted run

Committed 22 Dec 2026, before the pilot. **The full run below is a proposal.** People read the pilot's results first and then decide on it. Any change will be listed here before the full run starts.

**Question:** does Sonnet 5.6 save more gas than Sonnet 5.5 without breaking the contract, and how much time and money does each run use?

## Runs

1. **Pilot:** Opus 5.5, Opus 5.6, Sonnet 5.5 and Sonnet 5.6, 3 runs each (`order.json`). It finds problems in the test. None of it counts.
2. **Full run (proposed):** Sonnet 5.5 and Sonnet 5.6, 20 new runs each, in the random order in `order-full.json`. We picked this pair on price, before seeing any pilot result.

- Every run gets the same prompt (`prompt.txt`), files (`workspace/`), 20 minutes, `medium` effort and Claude Code version.
- Each run stops at $4.50 and can't pass $4.90. The full run stops before it could pass $100, even if that means fewer than 40 runs. Rounds are always whole, with 2 runs per model.

## Scoring

Code does all the grading.

- **Pass rate:** the contract must behave exactly like the original in hidden tests. Any difference fails the run.
- **Gas saved:** the average saving over stake, stake again, withdraw, claim and exit, as real transactions on a local chain, after refunds. Only runs that pass get a score.
- **Also reported:** cost, time and how each run ended.
- A run that hits the time or cost limit is graded on the file it left. A run lost to a technical fault, such as an API outage, is left out and reported.

## Calling a winner

We look at pass rate and median gas saved separately, and never blend them.

- **Pass rate:** Newcombe's 95% range for the difference between the two models.
- **Gas saved:** a bootstrap 95% range for the difference between the two medians, with 10,000 resamples.
- We name a winner on a measure only if its range excludes zero. Otherwise we say we found no clear difference.

With 20 runs each, only a large gap in pass rate would show.

## What we expect

1. 5.6 saves more gas among runs that pass. Confidence: medium.
2. 5.6 costs the same or slightly more per run. Confidence: medium.
3. 5.6 uses more of its 20 minutes. Confidence: low.

## Between the pilot and the full run

We may fix gaps in the hidden tests and small runner bugs, and we'll list each one. We may also change the test itself, for example if the answers look memorised or the scores all land within 1 point of each other. The pilot's results still won't count.

## Limits

- Passing the hidden tests isn't an audit. It shows no difference in the cases we tried.
- One contract tells us about this job, not Solidity in general.
- GitHub's machines vary in speed, so times are a rough guide.
