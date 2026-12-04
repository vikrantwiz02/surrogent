# @surrogent/backtest

Replays merged PRs against the skill. Task files are YAML, one task per file, in `tasks/`
(`.yml` or `.yaml`).

| Field | Required | Meaning |
| --- | --- | --- |
| `id` | yes | Unique task id. |
| `repo` | yes | Git URL or local path of the repo. |
| `base` | yes | Commit the PR was based on. The skill sees a history-free snapshot of it. |
| `fix` | yes | Merged fix commit. Hidden tests come from here. |
| `issue` | yes | Task text given to the skill. |
| `test_files` | yes | Test files, taken from `fix`, that judge the result. |
| `test_command` | yes | Non-empty command that runs the hidden tests. |
| `setup_command` | no | Command run before the tests (for example an install). |
| `kind` | yes | `bugfix`, `feature`, `tests`, `docs` or `review`. |
| `profiles` | no | Profile names to apply. |

`validateTask` requires the hidden tests to fail on the base snapshot and pass on the fix snapshot.
Commands run through `skill/surrogent/scripts/run-checks.sh` (credential sandbox).
`settings/backtest-settings.json` holds the deny rules; `fillSettings(cacheDir)` fills in the cache path.

## Running

`surrogent-backtest` (build first; bin is `dist/cli.js`):

- `validate --tasks <dir>`: checks every task (tests fail on base, pass on fix).
- `run --tasks <dir> [--out <dir>] [--limit n] [--model m] [--yes-cost]`: runs `claude -p` headless on a history-free snapshot, judges every round commit with the hidden tests, prints the cost so far after each task. More than 10 tasks (after `--limit`) is refused unless `--yes-cost` is given.
- `report --out <dir>`: writes `report.json` and `report.md` from the judged runs. Contaminated runs (transcript shows the fix sha or the cache path) are excluded from every rate and listed.
- `harvest --repo owner/name --limit n --out <dir>`: read-only `gh` calls; writes draft task files with an empty `test_command`.

During a run the repo cache folder is mode 000 and restored afterwards.
