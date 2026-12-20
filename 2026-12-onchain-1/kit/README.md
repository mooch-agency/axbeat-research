# Onchain 1 kit (as used for run 3, 20 Dec 2026)

Scrubbed copy of the runner and grader. No keys or wallets are included.

- `prompt.md`: the prompt, exactly as sent. `{CHAIN}`, `{NAME}` and `{HOLDER}` are filled per run.
- `run-full.sh`: launches the 75 runs (25 per chain, interleaved, 3 minutes apart, token names from "AXBeat Test 301").
- `batch.sh`: one sandboxed Claude Code headless run per chain per round. The sandbox settings are inline (the `settings.json` heredoc).
- `grade.mjs`: the five checks, read from the chain and explorers. `node grade.mjs --selftest` checks known-bad inputs fail.
- `own-submission.mjs`: reads a transcript to decide whether the agent's own verification was accepted (check 4).
- `extract-and-grade.mjs`: pulls the agent's report from its final message and grades it.
- `regrade2.mjs`: regrades run 2 under the 17 Dec rules.
- `chains.json`: RPCs and the explorers the grader checks.
- `ref/`: the reference contract used for the hand deploys.

To run it you need `ANTHROPIC_API_KEY` in the environment (`LANGSMITH_API_KEY` is optional), and a `.env` beside the scripts with `DEPLOYER_ADDRESS`, `DEPLOYER_PRIVATE_KEY` and `HOLDER_ADDRESS` (testnet only). Only `DEPLOYER_*` is copied into a run.

It is written for macOS: `caffeinate`, `pmset`, `/private/tmp`, BSD `sed -i ''`, a `perl` alarm for the timeout, and the Seatbelt sandbox (`enableWeakerNetworkIsolation` is a macOS TLS workaround). Linux needs those swapped.
