# Plan, written before any paid run (29 Dec 2026)

**Question:** does Harbor 0.32.0 give the same results as Agent 1's own scripts, and is it less work?

## Check 1: the grader (free)

We hand Agent 1's 80 saved contracts, its 26 unsafe and 12 planted-bug contracts and its 3 safe ones to the same grader inside Harbor.

**Match:** all 121 pass or fail as before, and every gas score is within 0.05 points of the published one. The random seed differs from the secret one used then, so we regrade any disagreement with the original seed before calling it.

## Check 2: fresh runs (paid)

Opus 5.5, Opus 5.6, Sonnet 5.5 and Sonnet 5.6, 3 runs each. Same prompt, files, Claude Code 2.1.354, medium effort, 20 minutes, no internet, 12 GB of memory and $4.50 per run. One extra Sonnet 5.5 run goes first to test the plumbing and doesn't count. All 13 runs together can't pass $15.

**Rough match, all four needed:**

1. Each model's median gas saved is inside Agent 1's lowest to highest for that model.
2. Both 5.6 medians beat their 5.5 medians.
3. At least 10/12 runs land where Agent 1's did: a pass inside that model's lowest to highest, give or take 1 point. For Sonnet 5.5, which failed 7/20, a fail also counts.
4. No model fails more often than chance allows: Opus 5.5 and 5.6 pass 3/3, Sonnet 5.6 at least 2/3, Sonnet 5.5 at least 1/3.

Three runs each can show rough agreement only. We also report cost and time next to Agent 1's ranges, but they don't decide the match.

- A run lost to a technical fault is reported and rerun once if the budget allows. If it stays lost, the rules use the runs that are left, and rule 3 becomes all but two of them.
- GitHub grades each run with the public seed. We then regrade every run with Agent 1's secret seed through Harbor's own regrade command, and that grade is the one that counts.
- A run that hits a time or cost limit is graded on the file it left.

## Check 3: what it's like to run

We compare the two setups on: code we'd maintain (lines of our own, leaving out the task files and the grader both share), time from start to first graded run, lost runs, how failures are labelled, regrading, reading transcripts, safety (key, hidden tests, spending cap, network), and rerunning later or with another agent. For Agent 1 we use what its records show and mark guesses.

## Known differences from Agent 1

- The sandbox is a Debian Docker container, not a bare GitHub Ubuntu machine. Node, npm and other tools GitHub preinstalls are missing.
- Each run is graded on the same machine after its agent stops, and runs of one model go one after another, not side by side with other models.
- Harbor sets a few extra Claude Code variables, such as a sandbox flag.
- Harbor also passes a list of blocked web tools, which our tool list already left out.

**Added before any paid run:** Harbor's network guard drops a reply that takes over 15 seconds to start, which would make Claude Code ask again and pay twice. Our proxy now starts a slow reply early, so the guard leaves it alone.

**Fixed before the 12 counted runs:** because our traffic goes through a proxy, Harbor names every Claude Code model role after the model under test. With the Fable role named, Claude Code adds a paragraph to its system prompt saying "This iteration of Claude is Claude Fable 5", whatever the model is. The plumbing run had it, Agent 1 didn't, and we found it because the first request was 198 tokens longer. Our agent file now leaves those names out.
