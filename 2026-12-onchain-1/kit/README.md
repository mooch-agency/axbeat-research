# Onchain 1 kit (as used for run 3, 20 Dec 2026)

Scrubbed copy of the runner and grader. No keys or wallets are included.

Every file is the code that ran and graded run 3, with two exceptions. In `batch.sh`, keys now come from environment variables and the sandbox denies your whole home folder (`$HOME_REAL`); the run used an explicit list of folders. This form has not been run. Comments in `grade.mjs`, `batch.sh` and `own-submission.mjs` were corrected on 21 Dec; no logic changed.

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

## Known gaps (not fixed, so the kit stays as it graded run 3)

- Own submission: "accepted" means the verifier received the source (a GUID or "verification started"), not that it then verified. With an auto-match present, that could pass a run wrongly. It didn't in run 3: optimism-25, the one close case, was read by hand.
- Own submission: any command containing `verify-contract` counts as a submission, even `--help`.
- The accepted route isn't tied to the explorer where verification shows (except Sourcify job IDs).
- Check 3 doesn't test that the supply is fixed: a mintable token would pass. Check 5's transaction route is looser than its nonce route; all 75 runs used the nonce route.
- The self-test covers known-bad inputs only. There is no known-good case and no test for the own-submission check.
- Runner: the spend cap misses runs whose grading failed or timed out; an RPC blip can stop the batch (the balance reads 0) or write a broken meta file; the Claude Code version isn't pinned.
