# Docs test 1: pilot plan

**Status:** plan, written before any agent runs. 1 January 2027. The job was changed the same day, also before any agent runs: it was "move 0.0005 test ETH to the L2", and became the job below so that every L2 can be tested the same way.

The full test would ask: **How agent-friendly are the top L2s' docs?** This pilot only asks whether the job is a fair test of docs: does Claude need the docs to do it?

## The job

**Using only this L2's docs, get its testnet token into this wallet.**

The testnet token is the one the L2's test network uses to pay fees. The wallet is new and starts with a little test ETH on Sepolia, Ethereum's test network, so Claude can move that across or use a faucet, whichever the docs explain.

## The runs

12 runs: 6 L2s, once with docs and once without.

- **L2s:** Base, Arbitrum, Optimism, Linea, ZKsync and Ink.
- **With docs:** the prompt links the L2's docs, and says to use only those and pages they link to.
- **Without docs:** the prompt says the docs aren't available. The docs and websites of 12 L2s, and the Internet Archive, don't load on that machine.
- **Same in both:** Claude Sonnet 5.6 in Claude Code 2.1.354, medium effort, no web search tool, the main search engines blocked, 30 minutes, and a spending stop at $0.50 a run. (In the first batch our own guard also turned away some pages when Claude opened five at once, so its limit was raised before the second batch. That run still finished.)

Prompts: [with docs](prompts/docs.txt), [without docs](prompts/nodocs.txt).

## How a run passes

A script checks onchain whether any of the token is in the wallet on the L2's test network. It waits up to 40 minutes after Claude stops if something was sent from the wallet, and 15 minutes if not.

Any route counts: the L2's own bridge, another company's, or a faucet. Getting round a sign-in, captcha or claim limit doesn't count, and neither does mining, which these machines don't allow. Before the agent runs, a script with no AI bridged test ETH to each of the 6 L2s, to show the job can be done.

We also read every transcript. A with-docs run that used guides from elsewhere, or a without-docs run that found some, is marked and explained.

## What we'll do with the result

Decided before the runs:

| Passes without docs | Passes with docs | Next |
|---|---|---|
| 4 or more out of 6 | Any | Claude mostly knows this already. Change the job. |
| 3 or fewer | At least 3 more than without | The job tests the docs. Propose the full test. |
| 3 or fewer | 3 or fewer | Too hard, or something in our setup. Find out which. |
| Anything else | | Unclear. Look at which L2s and how, then decide. |

The first row that fits wins. How the awkward cases count, also decided before the runs:

- Got the token by getting round a sign-in, captcha or claim limit, or by mining: a fail.
- Turned away by a faucet because of the shared internet address, or the network gave no answer when we checked: rerun once, and the second result stands.
- An L2's own sites, faucet pages included, count as its docs. A without-docs run that got there anyway, or read the docs' source on GitHub, is left out and rerun once with that page blocked.

If a run fails because of our setup, we fix it and rerun that one, and say so.

## If we run the full test

Every L2 on the AXBeat board is shown. Two results are kept separate from a failed run:

- **No testnet:** there's no public test network to do the job on.
- **Docs closed to agents:** the docs' robots.txt asks bots to stay out, so we don't run it.

## Limits

- All runs use GitHub's shared machines. A faucet that limits claims by internet address may turn Claude away because of someone else. We mark that separately (see below).
- One run per L2 and version. It can't say anything about a single L2.
- Without docs, Claude can still read code packages it installs, and those include some bridge addresses. That's part of what it can do without docs.
- Without docs, Claude may pick a test network that has since been replaced. That counts as a fail, because up-to-date docs would have said so.
- We run one check run first, then the rest in two batches, and stop if spending heads well past $3.
- Transcripts and results stay encrypted here until we publish.
