# Gas golf: Claude 5.6 vs 5.5 (pilot, in progress)

Each agent gets the Synthetix StakingRewards contract (npm synthetix@2.27.2, MIT) and cuts its gas without changing what it does.

- `plan.md`: what we run, how we score it and how we call a winner, written before the runs.
- `prompt.txt`, `workspace/`: exactly what each agent gets.
- `cloud/`: sets up a fresh machine, blocks the network and runs one agent. The agent talks to the Claude API through `proxy.py`, which holds the key and the spending cap.
- `results/`: encrypted until the runs are done. The hidden tests aren't in this repo.
- `go.txt`: changing it starts a run. Nothing else does.
