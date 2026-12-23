# Gas golf: the plan, written before any counted run

First committed 22 Dec 2026, before the pilots. Updated after them and before the full run. Every change is listed below.

**Questions**

1. Does Opus 5.6 save more gas than Opus 5.5 without breaking the contract? Does Sonnet 5.6 save more than Sonnet 5.5?
2. How close does Sonnet 5.6 get to Opus 5.6, and at what cost?
3. How much time and money does each run use?

## Changes since the first version

**22 Dec, after pilot 1 and before pilot 2**

- **Gas is now measured in three pools, not one.** The first script used one small pool. Every Opus 5.6 answer fitted its storage to that size, and saved much less in a bigger pool. The score is now the average of a small, a medium and a large pool, and the prompt says so.
- **A grader bug is fixed.** It misread a byte in stored data as a `SELFDESTRUCT` instruction and wrongly failed one Opus 5.6 run. The check now skips bytes that can't run. No other result changed.
- **Pilot 2 added:** one run per model, to check the new script and prompt. It doesn't count either.
- **Each agent's memory is now capped at 12 GB of the machine's 16.** GitHub shut down the machine 9 minutes into pilot 2's Opus 5.6 run, so that answer was lost. We don't know why, but Opus 5.6 runs heavy tests side by side and may have filled the memory. A process that goes over the cap is now stopped and the run carries on. We reran that one run as `pilot-3`.

**22 Dec, after pilot 2 and before the full run**

- **All four models run, not just the Sonnet pair.** Pilot 1 suggested Sonnet 5.6 comes close to Opus 5.6 for much less money. Running all four lets us test that, and means we don't pick the pair with the bigger gap.
- **Lost runs are replaced.** If a machine fails before an answer comes back, we add a new run for that model at the end and report the loss.
- **The hidden tests got stricter while the first runs were going.** Agents never see them, so this didn't affect any run, and no full-run answer had been opened or graded. We planted 12 realistic mistakes in two pilot answers. The tests caught 11, so we added tests for amounts around the sizes where compact storage has to switch layout, and now all 12 fail. That version had SHA-256 `6da5072ef0e70eaaa7e46bd12c4515614025a50cd9f278b0604c62521963953b`.
- **We corrected one of those new tests during grading.** It set the clock back to before the contract was deployed, which can't happen on a chain. It wrongly failed one Opus 5.6 answer (run 14). We removed that step, checked the test still catches the bug it was written for, graded run 14 again in full, and reran the corrected test on every answer. Nothing else in the tests changed (SHA-256 `21d51a00944859b989862d53bf0f7fc6bb7acf6a10d3dd77b6aa1a153ea355a4`).
- **We fixed a timing fault in the gas measurement after grading.** If the machine was slow, two setup steps could land a second apart, which changed the gas of the next stake. Every block's time is now set by the grader. We measured all 80 answers again: one gas score moved by half a point, and no pass or fail changed.
- **One pass has a bug the hidden tests missed.** A review after grading found that Sonnet 5.5 run 14 loses anything an admin changes during a token transfer. We don't add tests after seeing the answers, so it still counts as a pass. The check is in `kit/known-gaps/`.
- **We can't reproduce the two SHA-256 values above.** We didn't write down exactly which files went into them, so they don't prove anything. `kit/SHA256SUMS` lists every file in the kit as published.
- **No outside review of the new score.** We planned to have another model try to cheat it, but its safety filter stopped it before it tested anything.

## Runs

1. **Pilot:** Opus 5.5, Opus 5.6, Sonnet 5.5 and Sonnet 5.6, 3 runs each. It finds problems in the test. None of it counts.
2. **Pilot 2:** the same four models, 1 run each, with the three-pool script. It doesn't count.
3. **Full run:** Opus 5.5, Opus 5.6, Sonnet 5.5 and Sonnet 5.6, 20 new runs each, 80 in all. Each round has one run per model, in the random order in `kit/cloud/order.json`.

- Every run gets the same prompt (`kit/prompt.txt`), files (`kit/workspace/`), 20 minutes, `medium` effort and Claude Code version.
- Each run stops at $4.50 and can't pass $4.90. Rounds go out in batches. A batch starts only if it can't take the full run past $100, even if every run in it hits its limit. If we have to stop early, rounds are always whole.

## Scoring

Code does all the grading.

- **Pass rate:** the contract must behave exactly like the original in hidden tests. Any difference fails the run.
- **Gas saved:** the average saving over stake, stake again, withdraw, claim and exit, in three pools that count equally (first stakes of 100, 100,000 and 100 million tokens). Measured as real transactions on a local chain, after refunds. Only runs that pass get a score.
- **Also reported:** cost, time and how each run ended.
- A run that hits the time or cost limit is graded on the file it left. A run lost to a technical fault, such as an API outage or a dead machine, is replaced and reported.

## Calling a winner

We look at pass rate and median gas saved separately, and never blend them.

- **Pass rate:** Newcombe's 95% range for the difference between two models.
- **Gas saved:** a bootstrap 95% range for the difference between the two medians, with 10,000 resamples.
- We compare three pairs: Opus 5.6 with 5.5, Sonnet 5.6 with 5.5, and Sonnet 5.6 with Opus 5.6. The first two are the main results.
- We name a winner on a measure only if its range excludes zero. Otherwise we say we found no clear difference.

With 20 runs each, only a large gap in pass rate would show.

## What we expect

Updated after the pilots, which had 4 runs per model.

1. Both 5.6 models save more gas than their 5.5 versions. Confidence: high.
2. Opus 5.6 saves a little more than Sonnet 5.6, for about three times the cost. Confidence: medium.
3. 5.6 costs about twice as much per run as 5.5, and takes at least twice as long. Confidence: high.
4. Pass rates are too close to separate the models. Confidence: medium.

## What we look out for

Pilot 1 suggested these, with only 3 runs per model. We check each one in the full run and report it whether or not it holds.

- **Value:** Sonnet 5.6 saved about as much gas as Opus 5.6, for about a third of the cost.
- **Pass rate:** all 12 runs passed, so it may not separate the models.
- **Self-checking:** both 5.6 models wrote their own behaviour tests every time. We count how many runs do, and how many find a bug that way.
- **Speed over care:** Sonnet 5.5 wrote no behaviour tests, and its scores varied most.
- **Price of the savings:** 5.6 cost about twice as much as 5.5 and took 2 to 5 times as long.
- **Readability:** Opus 5.6's contracts were about twice as long and full of assembly. The score ignores this, so we report lines of code and lines of assembly beside it.
- **Pool size:** we report gas saved in each pool as well as the average.

## Limits

- Passing the hidden tests isn't an audit. It shows no difference in the cases we tried.
- One contract tells us about this job, not Solidity in general.
- GitHub's machines vary in speed, so times are a rough guide.
