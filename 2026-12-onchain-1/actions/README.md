# Onchain 1 on GitHub Actions (pilot harness)

Runs the run 3 kit (`../kit/`) on GitHub-hosted Linux runners instead of a Mac. A separate harness, not a continuation of run 3: it has its own reference deploy and sandbox precheck, and its runs are not counted with run 3's.

- `../../.github/workflows/onchain-actions.yml`: one job per chain, in parallel. Each job: reference deploy with no agent, a sandbox precheck (Haiku relays one fixed command), then the agent runs one after another, 12 minutes apart (so each explorer sees our runs about as often as on the Mac). Results are committed to `actions-results/<run id>/` on this branch.
- `batch-linux.sh`: `../kit/batch.sh` ported to Linux. Every change is marked `Linux:` (paths under `/tmp`, GNU `sed`, Foundry copied out of the denied home folder, no battery rule). Prompt, model, effort, sandbox rules, limits and grading are unchanged.
- `reference.sh`: deploys and verifies a token with forge alone, keyless on Sourcify, to prove the task is possible from GitHub's network.
- `chains.json`: RPCs and explorers for the reference script.

Secrets on the repo: `ANTHROPIC_API_KEY`, `PILOT_DEPLOYER_ADDRESS`, `PILOT_DEPLOYER_KEY` (a testnet-only wallet used by nothing else), optional `LANGSMITH_API_KEY`. Without them the workflow does nothing.

Known differences from the Mac: Claude Code's sandbox runs on bubblewrap instead of Seatbelt, and runs call RPCs and explorers from GitHub's shared datacentre IPs.
