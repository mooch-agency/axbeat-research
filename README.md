# AXBeat research

Agent-readiness tests from [AXBeat](https://mooch.agency/axbeat), the leaderboard of L2s ranked on how ready they are for AI agents, run by [Mooch](https://mooch.agency).

Each test gets its own dated folder holding the method, the exact prompt, the results and, where we can share them, the raw transcripts, so anyone can check our numbers or set the test up again. We name the sites and services we test, and we publish the limits alongside the results.

## Tests

| Date | Test | Finding |
|---|---|---|
| 22 Dec 2026 | [Agent 1. Gas golf: Claude 5.5 vs 5.6](2026-12-agent-1/) | In 80 runs on the same staking contract, both 5.6 models saved over 40% more gas than 5.5. With a staking token that has fewer decimal places than the reward token, Opus 5.6 saved less than Opus 5.5. |
| 21 Dec 2026 | [Onchain test 1: how agent-friendly are the top L2s?](2026-12-onchain-1/) | Agents deployed a token 75/75 times on the Base, Optimism and Arbitrum testnets, alone and with no API key. They verified its source 25/25 on Base and Arbitrum, and 18/25 on Optimism, whose explorer has moved. |
| 12 Dec 2026 | [Can an AI agent pay for an API with x402?](2026-12-x402-exa/) | 10/10 fresh agents paid Exa's x402 endpoint exactly once, got results and checked the payment onchain, without opening any docs. 0/10 checked the payee address against a second source. |
| 6 Nov 2026 | [Can an AI agent read arbitrum.io?](https://github.com/mooch-agency/axis-arbitrum) (separate repo) | With Cloudflare's bot check on, 3 of 4 ways of fetching the site scored 0/5. With it off, 5/5. |
| 27 Oct 2026 | [Website test 1: does Markdown help Claude read Optimism's website?](2026-10-optimism-markdown/) | Claude could already use Optimism's website: on our own copy, it got 49/50 answers fully right from HTML and 50/50 from Markdown, a tie. Pages took 34% fewer tokens to read as Markdown, with no clear change in cost or speed. |

## Citing

Mooch (2026). *AXBeat research.* https://github.com/mooch-agency/axbeat-research

Text and data are [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). Scripts are MIT. See [LICENSE](LICENSE).
