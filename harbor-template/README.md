# Harbor test template

Copy this folder to start a new agent test in [Harbor](https://github.com/harbor-framework/harbor). Check it before paying for anything.

1. **Copy the folder.** Put the task in `task/`: the prompt in `instruction.md`, the sandbox in `environment/`, the hidden check in `tests/`.
2. **Fill in `test.json`:** models, runs, tools and spending caps.
3. **Install:** `./prepare.sh`. It needs Docker, Node and Python 3.12.
4. **Check, free:** `./check.py`.
5. **Check, paid:** `KEY_FILE=<file with the API key> ./check.py --paid`. One real run, for one model at a time. Repeat until every model has a token count in `known-good/`, and do it again before each new batch of runs. The first count for a model has nothing to be compared with, so read it.
6. **Run:** `KEY_FILE=... ./run.py`. A model that hasn't passed step 5 is refused.

## What the check stops

| Problem we hit | What happens now |
|---|---|
| Harbor told Sonnet it was Fable | Claude Code is also started by hand in the same sandbox. Harbor's first request must match it word for word: instructions, model name, tools and settings. After the paid check, the token count must match too, within 20. |
| Slow replies got cut off and were paid for again | The key guard starts slow replies early. A pretend reply that takes 25 seconds must be asked for once. |
| A crashed run looked like a pass | `results.py` leaves it out and lists it. |
| Two underscores in a label crashed the summary | The label is refused. |
| A different Harbor or Claude Code version | Refused. |

The first-request check also runs inside every real run. If it fails, the run stops before anything is spent, and so do the runs after it. A wrong token count costs one request, and `run.py` tells you not to use those runs.

`./check.py --prove` breaks each of these on purpose and makes sure it's caught. Run it after changing the template.

## Rules

- **Stay on the versions in `test.json`.** When upgrading Harbor, first regrade answers we already have, which is free, and make sure every verdict is the same.
- **Add every new problem** to `check.py`, and a way to break it to `prove()`.
- **The check only knows problems we've had.** Still have the setup reviewed before a full test.

## What it doesn't cover

- Only the first request is compared. Later ones depend on what the agent does.
- Claude Code only. Another agent needs its own key guard and its own known good request.
- A run that ends at its own spending limit counts as crashed. Read it before deciding.
