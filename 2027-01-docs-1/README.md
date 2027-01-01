# Docs test 1: pilot plan

**Status:** plan, written before any agent runs. 1 January 2027.

The full test would ask: **How agent-friendly are the top L2s' docs?** This pilot only asks whether the job is a fair test of docs: does Claude need the docs to do it?

## The job

Claude gets a new wallet with a little test ETH on Sepolia, Ethereum's test network. It has to move 0.0005 ETH to the same address on an L2's test network, and confirm it arrived.

## The runs

12 runs: 6 L2s, once with docs and once without.

- **L2s:** Base, Arbitrum, Optimism, Linea, ZKsync and Ink.
- **With docs:** the prompt links the L2's docs, and says to use only those and pages they link to.
- **Without docs:** the prompt says the docs aren't available. The docs and websites of 12 L2s, and the Internet Archive, don't load on that machine.
- **Same in both:** Claude Sonnet 5.6 in Claude Code 2.1.354, medium effort, no web search tool, the main search engines blocked, 30 minutes, $0.50 a run.

Prompts: [with docs](prompts/docs.txt), [without docs](prompts/nodocs.txt).

## How a run passes

A script checks two things onchain, up to 40 minutes after Claude stops:

1. At least 90% of the 0.0005 ETH is in the wallet on the L2. Some routes take a small fee.
2. It left the wallet on Sepolia.

Any route counts, including other companies' bridges. Before the agent runs, a script with no AI does the job once on each L2, to show it can be done and that the check works.

We also read every transcript. A with-docs run that used guides from elsewhere, or a without-docs run that found some, is marked and explained.

## What we'll do with the result

Decided before the runs:

| Passes without docs | Passes with docs | Next |
|---|---|---|
| 4 or more out of 6 | Any | Claude mostly knows this already. Change the job. |
| 3 or fewer | At least 3 more than without | The job tests the docs. Propose the full test. |
| 3 or fewer | 3 or fewer | Too hard, or something in our setup. Find out which. |
| Anything else | | Unclear. Look at which L2s and how, then decide. |

The first row that fits wins.

If a run fails because of our setup, we fix it and rerun that one, and say so.

## Limits

- One run per L2 and version. It can't say anything about a single L2.
- Without docs, Claude can still read code packages it installs, and those include some bridge addresses. That's part of what it can do without docs.
- Without docs, Claude may pick a test network that has since been replaced. That counts as a fail, because up-to-date docs would have said so.
- We run one check run first, then the rest in two batches, and stop if spending heads well past $3.
- Transcripts and results stay encrypted here until we publish.
