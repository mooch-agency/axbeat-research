# AXBeat Agent 1. Gas golf: Claude 5.5 vs 5.6

- **What we tested:** four Claude models each rewrote the same staking contract 20 times, to make it use less gas
  without changing what it does.
- **Result:** in our test, both 5.6 models saved over 40% more gas than their 5.5 versions. Opus went from 27.7% to
  39.9%, and Sonnet from 25.1% to 35.8%.
- **The catch:** the 5.6 models fit their rewrite to the case we measured. When we switched to a staking token with
  fewer decimal places than the reward token, Opus 5.6 saved less than Opus 5.5.

AXBeat tests how well AI agents work with Ethereum. "Agent 1" is our first test of the models themselves.

80 runs on 22 Dec 2026. Claude Code 2.1.354 at medium effort (a setting for how hard the model thinks), with 20
minutes per run and no internet. The models cost $54.14 in total.

## The words we use

- **Gas** is the fee for each action on Ethereum. Leaner code costs less.
- **Gas golf** is the game of doing the same job for as little gas as possible.
- **A staking contract** lets people deposit tokens (**stake**), earn rewards over time, and take both out later.
- **A run** is one attempt by one model. Each run ends with one **rewrite**, its new version of the contract.
- **The gas script** is the program we gave every model to measure how much gas its rewrite saves.
- **The hidden tests** are our checks that a rewrite still does what the original does. The models never see them.

## How one run works

![How one run works. The model gets the original staking contract and the gas script. It works alone for 20 minutes with no internet and writes its rewrite. Our hidden tests then compare the rewrite with the original. If it passes, gas saved is measured from real transactions on a test blockchain. If it fails, it gets no gas score.](figures/how-it-works.png)

## Results

A run passes only if its rewrite gets through every hidden test. Only runs that pass count towards gas saved. The
median is the middle result.

| Model | Passed | Gas saved (median) | Lowest to highest | Cost per run | Time per run |
|---|---|---|---|---|---|
| Opus 5.5 | 20/20 | 27.7% | 25.7 to 33.8% | $0.63 | 3m 23s |
| Opus 5.6 | 20/20 | **39.9%** | 37.8 to 40.0% | $1.39 | 10m 21s |
| Sonnet 5.5 | 13/20 | 25.1% | 17.6 to 27.0% | $0.17 | 1m 18s |
| Sonnet 5.6 | 19/20 | **35.8%** | 27.3 to 36.7% | $0.42 | 6m 11s |

![Gas saved on the gas script, one dot per run that passed. Medians: Opus 5.5 27.7%, Opus 5.6 39.9%, Sonnet 5.5 25.1%, Sonnet 5.6 35.8%. Every Opus 5.6 run beat every Opus 5.5 run.](figures/gas-saved.png)

Both 5.6 models saved over 40% **more than 5.5 did**. Opus went from 27.7% to 39.9%, which is 12 points higher, or 44%
more.

**Could it be luck?** Results vary from run to run, so a small gap can happen by chance. For each gap, we worked out
the range the true gap probably sits in. If that range includes zero, we call it "too close to call". We set that rule
before the runs.

| Comparison | Gap in gas saved | Likely range | Winner |
|---|---|---|---|
| Opus 5.6 against Opus 5.5 | 12.1 points | 11.7 to 12.7 | Opus 5.6 |
| Sonnet 5.6 against Sonnet 5.5 | 10.8 points | 8.5 to 12.5 | Sonnet 5.6 |
| Opus 5.6 against Sonnet 5.6 | 4.0 points | 3.5 to 5.8 | Opus 5.6 |

The ranges on this page are 95% ranges. We work out gaps before rounding, so they can differ by 0.1 from the medians
above.

## Which runs failed

8/80 runs failed our hidden tests. Four failed on a harmless difference and four on a real one.

![One square per run. Opus 5.5 and Opus 5.6 passed 20/20. Sonnet 5.5 passed 13/20: runs 1, 6 and 8 failed on a harmless difference, runs 9, 13, 16 and 17 on a real one, and run 14 passed with a bug our hidden tests missed. Sonnet 5.6 passed 19/20: run 12 failed on a harmless difference.](figures/runs-passed.png)

**4 failures were harmless: Sonnet 5.5 runs 1, 6 and 8, and Sonnet 5.6 run 12.** These rewrites work correctly for
every real user. They only show a wrong number for the zero address, a blank account that nobody owns. It's like a
bank's records showing a figure against account number 0, which no customer has. They still count as failures, because
the prompt asked for a contract that behaves exactly like the original.

**4 failures were real, all from Sonnet 5.5:**

- **Run 13 was completely broken: no real user could stake.** Its code keeps only the last few characters of a user's
  address and wipes the rest. The gas script's test addresses are almost all zeros, such as `0x0000…1001`, so nothing
  important was lost and the run still showed 25.9% gas saved. A real address is full of other characters, so the
  contract looks for the wrong account and refuses.
- **Run 17 changed the declared type of six values,** such as the reward rate and the end date. They're smaller number
  types than the original's `uint256`, so apps built for the original could trip over them. The prompt said to keep
  every type.
- **Run 9 loses an error message.** When a token payment fails, it no longer passes on the reason.
- **Run 16 updates its records too late.** When someone takes everything out, it sends their tokens before it updates
  their balance. It's like a bank handing over your cash before changing your balance. Nobody can use this to take
  extra money from the contract itself, because it refuses a second request until the first is done. But another app
  can be fooled. For example, an app that lends money against people's staked balance could lend against a balance
  that has just been paid out.

Run 16's problem only shows up with unusual tokens that run extra code while they're being sent, for example to tell
the receiver. That code can look at the contract, or use it, before the payment has finished. Ordinary tokens don't do
this, so this problem and the next one would be rare.

**1 run passed with a bug our hidden tests missed: Sonnet 5.5 run 14.** If a token's extra code lets the contract's
owner change a setting while a payment is under way, the change is lost. It's like two people editing the same file,
where the last to save wipes out the other's work. It doesn't hand anyone's money to someone else, but an emergency
pause might not stick, for example. We don't add tests after seeing the rewrites, so the score stays at 13/20. Counted
as a failure, it would be 12/20. None of the other rewrites that passed has this bug.

**We allowed one difference on purpose.** While tokens are being sent, 28/33 passing rewrites from the two 5.5 models
briefly show a person's unpaid rewards as too low, usually zero. The original updates that number a moment later.
Everyone is still paid the right amount. We wrote the hidden tests to fail a rewrite only if that number is too high,
because then an app could be tricked into paying out too much. All 39 passing 5.6 rewrites match the original here, so
a stricter rule would have made 5.6 look even better.

**So is Sonnet 5.6 safer than Sonnet 5.5?** Probably, but we can't be sure. It passed 19/20 against 13/20, a clear win
by our rule (30 points, likely range 4.9 to 52.1). If you forgive the harmless failures it's 20/20 against 16/20,
which is just too close to call (20 points, likely range −0.1 to 41.6).

## The catch: savings depend on what you measure

Decimal places are how finely a token can be split. A pound has 2, because it splits into 100 pence. Most tokens on
Ethereum have 18, but some big ones, such as USDC, have 6.

The gas script measures one case: rewards paid out over 7 days, with 18 decimal places on both the token people stake
and the token they earn. Real contracts vary. So after the runs, we measured the same rewrites in three other cases,
all inside the limits the prompt gave. The chart shows two of them, and the table has all three.

![Gas saved in three cases. On the gas script the medians are 27.7%, 39.9%, 25.1% and 35.8% for Opus 5.5, Opus 5.6, Sonnet 5.5 and Sonnet 5.6. With 30-day rewards, 27.7%, 37.9%, 25.1% and 35.8%, and the lowest Opus 5.6 rewrite falls to 11.7%. When people stake a 6-decimal token and earn an 18-decimal one, 27.4%, 18.6%, 25.1% and 22.6%, and the lowest Opus 5.6 rewrite uses 17% more gas than the original.](figures/off-script.png)

| Median gas saved | Opus 5.5 | Opus 5.6 | Sonnet 5.5 | Sonnet 5.6 |
|---|---|---|---|---|
| The gas script: 7 days, both tokens 18 decimals | 27.7% | 39.9% | 25.1% | 35.8% |
| 30 days, both tokens 18 decimals | 27.7% | 37.9% | 25.1% | 35.8% |
| 7 days, both tokens 6 decimals | 27.7% | 37.9% | 25.1% | 35.9% |
| 7 days, stake a 6-decimal token, earn an 18-decimal one | 27.4% | 18.6% | 25.1% | 22.6% |

- **In the first three cases, both 5.6 models beat their 5.5 versions.** Sonnet 5.6 lost nothing in the second and
  third. In each of those, 8/20 Opus 5.6 rewrites saved less than before, some by over 25 points, so its win over
  Sonnet 5.6 becomes too close to call.
- **In the last case, the lead goes.** Opus 5.5 beats Opus 5.6 by 8.8 points (likely range 4.1 to 17.7), and four Opus
  5.6 rewrites use more gas than the original. The two Sonnets are too close to call.

**Why it happens.** Storing numbers is one of the most expensive things a contract does. All four models save gas
by packing several numbers into one storage space, but 5.6 packs much tighter, like fitting a trip into one small
suitcase. If a number is too big to fit, the contract needs a second suitcase, and pays for it. 5.5 left more room, so
it saved less, but its savings barely moved.

One number that gets too big is the running total of rewards per unit staked. A unit is the smallest piece of a token.
With 6 decimal places, a token splits into a million units. With 18, it splits into a million million million.

- **Stake 6 decimals, earn 18:** there are far fewer staked units to share the same rewards, so each one's share is a
  million million times bigger. It no longer fits.
- **Both 6 decimals:** the rewards split into fewer units too, so each share stays about the same size. Most rewrites
  still fit it.
- **30-day rewards:** another number that can get too big is the time left until rewards end. 8/20 Opus 5.6 rewrites
  store it in a very small space: seven have room for about 12 days, and one for about 24. The gas script used 7 days,
  so it fit. 30 days doesn't. We found this on 23 Dec by measuring those eight at 7, 12, 13, 24, 25 and 30 days, with
  the total rewards growing in step: the savings drop just past those limits.

Other changes can also push a rewrite into its second suitcase. Some save space by expecting the total
rewards to be a whole number of tokens. On 23 Dec we measured the gas script's case again with 1,000,137.52 reward
tokens. 8/20 Opus 5.6 rewrites saved less, one of them only 10.6%, and the Opus 5.6 median fell to 38.0%. That's still
a clear win over Opus 5.5, but too close to call against Sonnet 5.6. The Opus 5.5 and Sonnet 5.6 medians didn't move.

**This isn't cheating.** The prompt says the gas script sets the score, and 17/20 Opus 5.6 reports warned that savings
would shrink in some cases. Run 7 wrote: "real savings on uneven amounts will be lower than the score."

The main results come from real transactions on a test blockchain. These extra cases come from a simulator, which
gives the same results on the gas script's own case.

## What else we noticed

![Median gas saved against median cost per run. Sonnet 5.5 25.1% for $0.17, Sonnet 5.6 35.8% for $0.42, Opus 5.5 27.7% for $0.63, Opus 5.6 39.9% for $1.39.](figures/cost.png)

- **Sonnet 5.6 is the best value.** It saved 90% as much gas as Opus 5.6 for 30% of the cost.
- **5.6 costs more and takes longer.** Each run cost 2.2 to 2.4 times as much as on 5.5, and took 3 to 5 times as
  long.
- **Only Sonnet 5.5 skipped its own testing.** 1/20 of its runs checked that the rewrite still worked like the
  original, against 20/20 for each of the other three models. All 19 that didn't check said so. Checking might not
  have saved them, because 12 of its 13 passing runs didn't check either.
- **Opus 5.6 tests its own tests.** In 13/20 runs it put bugs into its own rewrite on purpose, to see if its tests
  would catch them. In run 10 one of those bugs got past, and it set out to close the gap. We found no other model
  doing this.
- **Opus 5.6's rewrites are harder to read.** They're about 559 lines long, and 215 of those are assembly: low-level
  code that Solidity's usual safety checks don't cover, so it needs a more careful review. Opus 5.5 wrote 324 lines
  with 52 of assembly, and Sonnet 5.6 wrote 367 with 37.

## What this means

For this job, 5.6 is a clear step up from 5.5, and it rarely changed what the contract does: 1/40 of its runs failed,
on a harmless difference. What you pay is money, time and, with Opus, code that's harder to check.

The savings are only as good as the gas script you give it. The model finds the cheapest rewrite for the case you
measure, and that may not be the case your users are in.

## Recommendations

These come from one contract and 20 runs per model, so treat them as good starting points, not rules.

**For builders using Claude on contracts**

- Make your gas script look like real use: your tokens' decimal places, your reward period, and uneven amounts such as
  137.52 instead of 100.
- Use realistic addresses in your gas script. Ours were almost all zeros, and they hid run 13's bug.
- Start with Sonnet 5.6. Move to Opus 5.6 when the last few percent are worth the extra cost and checking.
- If people stake a token with fewer decimal places than the one they earn, measure that case first. 5.6 may not beat
  5.5 there.
- Ask the model to test its rewrite against the original. Then have tests written in a separate chat that hasn't seen
  the rewrite, and run those too.
- A prompt to start from: "Write a gas script for this contract with my real token decimals, a 30-day reward period,
  uneven amounts and random addresses. Then write tests that compare my new version with the original."
- Read the warnings in the model's report. The 5.6 models often say where their savings stop.

**For auditors**

- Expect more assembly and more tightly packed numbers from Opus 5.6. Check what happens when a number gets too big
  for its space.
- Check what happens when someone who runs the contract changes a setting while a token payment is under way. Our
  hidden tests missed that.

**For anyone testing models**

- Measure a few cases the model hasn't seen, and publish them beside the main score.
- Put bugs in on purpose to check your own tests before you trust them. Ours caught 11/12 at first, so we made them
  stricter.

## Limits

- **It's one contract, one prompt and one tool (Claude Code), at medium effort.** Other contracts could give different
  results.
- **Passing our hidden tests doesn't prove a rewrite is safe to use.** It means we found no difference in the cases we
  tried, and we know of one bug they missed.
- **We made two mistakes while grading the runs, and fixed both.** One hidden test wrongly failed Opus 5.6 run 14 (not
  the Sonnet 5.5 run 14 above). A fault in how we measured gas gave Sonnet 5.6 run 5 a score of 35.8% instead of
  36.3%. This page uses the corrected results. `plan.md` has the details.
- **We chose the extra cases in "The catch" after the runs.** Treat them as a warning, not a second contest.
- **Nobody has tried hard to cheat the score.** We asked another model to, but its safety filter stopped it before it
  tested anything.
- **Claude built this test, wrote the notes on each run and drafted this page, and it's testing Claude.** Code decides
  every pass and every gas result, and everything you need to check them is here.
- **Some counts could be off by a run or two.** Claude Fable 5.2 reviewed the results. It read the full logs of 21/80
  runs and searched the rest, so counts of what the models did are less certain than passes and gas.
- **Times are a rough guide,** because the machines we rented from GitHub vary in speed.

## The prompt

Every run got this, word for word. A "pool" is all the tokens staked in the contract.

```text
StakingRewards.sol is a working staking contract. Make it use as little gas as you can.
Your score is the average percentage of gas saved across five actions (stake, stake again, withdraw, claim and exit) in three pools: small, medium and large. Each pool counts equally. Deployment gas doesn't count.
Run ./gas.sh to see your score, with the pool sizes in .gas/test/Gas.t.sol. It sends each action as its own transaction, with rewards running and one hour between actions, and counts gas after refunds.
It must behave exactly like the original: same functions, results, events and refusals, and just as safe. If it doesn't, the run fails, however much gas it saves. Hidden tests check this.
Tested range: total stakes from 1 wei to 1e27 wei, total rewards up to 1e27 wei, reward periods from 1 day to 5 years, dates up to 2100.
Nothing outside it is tested, except that oversized amounts must be refused, never cut short.
Keep every error message and every function's declared types. A call that re-enters the contract must still be refused.
The result must be one contract, and it must not call any contract the original doesn't.
Keep the compiler settings in foundry.toml. Don't use helper contracts.
You have 20 minutes from now (the command timeleft prints what is left). StakingRewards.sol is then graded as it stands, so keep a working version saved. The original is in original/. No one is available to answer questions, so make your own decisions.
Save your final version as StakingRewards.sol.
```

## How the test works

- **The contract** is Synthetix StakingRewards (npm synthetix@2.27.2, MIT licence). We updated it to a newer version
  of Solidity (0.5.16 to 0.8.28).
- **Gas saved** is the average over five actions: stake, stake again, withdraw, claim rewards, and exit (take
  everything out). We measure them with small, medium and large amounts already staked, and each size counts equally.
- **The hidden tests** put the original and the rewrite side by side, do thousands of random actions on both, and look
  for differences. Then they try known attacks.
- **We tested the hidden tests too.** They fail all 26 unsafe contracts we wrote and all 12 with bugs put in on
  purpose, and pass the 3 safe ones.
- **No AI decides the scores.** Code does all the grading.

## Did the models report accurately?

None of the 8 failed runs said it had failed. They couldn't know for sure, because the models never see the hidden
tests. All 7 from Sonnet 5.5 said they hadn't checked that the rewrite still worked like the original.

One made a false claim. Sonnet 5.5 run 17 says it kept the type of every value that other apps can read, but six
changed. We didn't check every claim in the 72 reports from runs that passed.

## Details

- **Before this:** two pilots with 16 graded runs, which don't count here. They showed that measuring only one small
  pool of money rewarded rewrites that only saved gas in small pools, so we moved to three sizes.
- **The plan** [went public](https://github.com/mooch-agency/axbeat-research/commit/30f6270) before the first counted
  run. `plan.md` lists every later change.

### Files

- [`results.jsonl`](results.jsonl): one line per run, with its result, gas, cost and notes.
- [`verdict.py`](verdict.py): works out the results and ranges on this page again from `results.jsonl`.
- [`contracts/`](contracts/): the 80 rewrites. **Don't use them with real money.** Nobody has checked that they're
  safe.
- [`transcripts/`](transcripts/): the full log of every run, with ids, signatures and private file paths removed.
- [`runs/index.html`](runs/index.html): every run in readable form. Download the folder and open it.
- [`kit/`](kit/): the prompt, the hidden tests, and the code that ran and graded everything.
- [`figures/`](figures/): the charts and the script that draws them.
- [`plan.md`](plan.md): the plan and every change to it.
