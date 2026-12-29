# Gas golf in Harbor (trial)

[Agent 1](../2026-12-agent-1/) rebuilt as a task for [Harbor](https://github.com/harbor-framework/harbor) 0.32.0. A tooling check, not a new test of the models. Nothing here counts towards Agent 1's results.

- `plan.md`: what we check and what counts as a match, written before any paid run.
- `tasks/gas-golf/`: the task. The prompt, workspace and grader are Agent 1's, unchanged.
- `agents/gg.py`: two small adapters. `config.py` writes the job settings. `prepare.sh` downloads the pinned tools.
- `go.txt`: changing it starts `.github/workflows/harbor-trial.yml`.
