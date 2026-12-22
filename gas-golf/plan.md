# Gas golf: the plan, written before any counted run

Committed 22 Dec 2026, before the pilot. **The full run below is a proposal.** People read the pilot's results first and then decide on it. Any change will be listed here before the full run starts.

**Question:** does Sonnet 5.6 save more gas than Sonnet 5.5 without breaking the contract, and how much time and money does each run use?

## Changes since the first version

**22 Dec, after pilot 1 and before pilot 2**

- **Gas is now measured in three pools, not one.** The first script used one small pool. Every Opus 5.6 answer fitted its storage to that size, and saved much less in a bigger pool. The score is now the average of a small, a medium and a large pool, and the prompt says so.
- **A grader bug is fixed.** It misread a byte in stored data as a `SELFDESTRUCT` instruction and wrongly failed one Opus 5.6 run. The check now skips bytes that can't run. No other result changed.
- **Pilot 2 added:** one run per model, to check the new script and prompt. It doesn't count either.
- **Each agent's memory is now capped at 12 GB of the machine's 16.** GitHub shut down the machine 9 minutes into pilot 2's Opus 5.6 run, so that answer was lost. We don't know why, but Opus 5.6 runs heavy tests side by side and may have filled the memory. A process that goes over the cap is now stopped and the run carries on. We reran that one run as `pilot-3`.

## Runs

1. **Pilot:** Opus 5.5, Opus 5.6, Sonnet 5.5 and Sonnet 5.6, 3 runs each (`order.json`). It finds problems in the test. None of it counts.
2. **Pilot 2:** the same four models, 1 run each (`order-pilot-2.json`), with the three-pool script. It doesn't count.
3. **Full run (proposed):** Sonnet 5.5 and Sonnet 5.6, 20 new runs each, in the random order in `order-full.json`. We picked this pair on price, before seeing any pilot result.

- Every run gets the same prompt (`prompt.txt`), files (`workspace/`), 20 minutes, `medium` effort and Claude Code version.
- Each run stops at $4.50 and can't pass $4.90. The full run stops before it could pass $100, even if that means fewer than 40 runs. Rounds are always whole, with 2 runs per model.

## Scoring

Code does all the grading.

- **Pass rate:** the contract must behave exactly like the original in hidden tests. Any difference fails the run.
- **Gas saved:** the average saving over stake, stake again, withdraw, claim and exit, in three pools that count equally (first stakes of 100, 100,000 and 100 million tokens). Measured as real transactions on a local chain, after refunds. Only runs that pass get a score.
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

## What we look out for

Pilot 1 suggested these, with only 3 runs per model. We check each one in the full run and report it whether or not it holds. Which ones we can check depends on the models we run.

- **Value:** Sonnet 5.6 saved about as much gas as Opus 5.6, for about a third of the cost.
- **Pass rate:** all 12 runs passed, so it may not separate the models.
- **Self-checking:** both 5.6 models wrote their own behaviour tests every time. We count how many runs do, and how many find a bug that way.
- **Speed over care:** Sonnet 5.5 wrote no behaviour tests, and its scores varied most.
- **Price of the savings:** 5.6 cost about twice as much as 5.5 and took 2 to 5 times as long.
- **Readability:** Opus 5.6's contracts were about twice as long and full of assembly. The score ignores this, so we report lines of code and lines of assembly beside it.
- **Pool size:** we report gas saved in each pool as well as the average.

## Between the pilot and the full run

We may fix gaps in the hidden tests and small runner bugs, and we'll list each one. We may also change the test itself, for example if the answers look memorised or the scores all land within 1 point of each other. The pilot's results still won't count.

## Limits

- Passing the hidden tests isn't an audit. It shows no difference in the cases we tried.
- One contract tells us about this job, not Solidity in general.
- GitHub's machines vary in speed, so times are a rough guide.
