# AXBeat research

Agent-readiness tests from [AXBeat](https://mooch.agency/axbeat), the leaderboard of L2s ranked on how ready they are for AI agents, run by [Mooch](https://mooch.agency).

Each test gets its own dated folder holding the method, the exact prompt, raw transcripts and results, so anyone can check our numbers or set the test up again. We name the sites and services we test, and we publish the limits alongside the results.

## Tests

| Date | Test | Finding |
|---|---|---|
| 12 Dec 2026 | [Can an AI agent pay for an API with x402?](2026-12-x402-exa/) | 10/10 fresh agents paid Exa's x402 endpoint exactly once, got results and checked the payment onchain, without opening any docs. 0/10 checked the payee address against a second source. |
| 6 Nov 2026 | [Can an AI agent read arbitrum.io?](https://github.com/mooch-agency/axis-arbitrum) (separate repo) | With Cloudflare's bot check on, 3 of 4 ways of fetching the site scored 0/5. With it off, 5/5. |

## Citing

Mooch (2026). *AXBeat research.* https://github.com/mooch-agency/axbeat-research

Text and data are [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). Scripts are MIT. See [LICENSE](LICENSE).
