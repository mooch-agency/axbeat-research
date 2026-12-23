# The kit

Everything the agents got, and everything we graded them with. You need Foundry 1.5.1, solc 0.8.28 and Python 3.

**What each agent got**

- `prompt.txt`: the prompt, word for word.
- `workspace/`: the contract, the original and `gas.sh`, which measures gas.
- `cloud/`: how each run was started on GitHub Actions. `setup.sh` blocks the network, `proxy.py` holds the API key and the spending cap, and `agent_run.py` starts the agent.

**What we graded with, hidden from the agents**

- `grade.py`: grades one contract. `python3 -I grade.py ../contracts/sonnet-5-6-3.sol`
- `gate/`: the hidden tests. They run the original and the new contract side by side, then try known attacks.
- `receipts.py`: measures gas from real transactions on a local chain.
- `variants/`: 26 unsafe contracts and 12 with planted bugs, which must all fail, and 3 safe ones, which must pass. `check-gate.sh` runs the unsafe and safe ones.
- `small_pools.sh`: extra random tests around the sizes where compact storage switches layout.
- `port-check/`: checks our Solidity 0.8.28 version against the 0.5.16 original.

**Written after the runs**

- `extra.sh off-script`: gas saved with other reward periods, amounts and token decimals.
- `extra.sh known-gaps`: the bug our hidden tests missed. No official result uses it.

We graded with a secret random seed and 2,000 random runs per test. The default seed in `grade.py` is a different one, so your random cases won't be the same as ours.

StakingRewards is from Synthetix (npm synthetix@2.27.2, MIT). Attack ideas came from ethbob/Staking_Rewards, dngr2/invariant-kit and DeFiVulnLabs (MIT).
