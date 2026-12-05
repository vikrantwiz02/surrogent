# @surrogent/backtest

Replays merged PRs against the skill. Task files are YAML, one task per file, in `tasks/`
(`.yml` or `.yaml`).

| Field | Required | Meaning |
| --- | --- | --- |
| `id` | yes | Unique task id. |
| `repo` | yes | Local path or git URL of the repo; it is cloned as given (a relative path is relative to the current folder). |
| `slug` | no | `owner/name` of the repo, passed to the skill as `SURROGENT_REPO` so repo-matched org and program profiles apply (the snapshot has no remote). Without it, `owner/name` is taken from `repo` only when that is a GitHub URL (`https://github.com/o/n`, `git@github.com:o/n.git`, `ssh://git@github.com/o/n`); otherwise the skill gets no repo identity. |
| `base` | yes | Commit the PR was based on. The skill sees a history-free snapshot of it. |
| `fix` | yes | Merged fix commit. Hidden tests come from here. |
| `issue` | yes | Task text given to the skill. |
| `test_files` | yes | Test files, taken from `fix`, that judge the result. |
| `test_command` | yes | Non-empty command that runs the hidden tests. |
| `setup_command` | no | Command run before the tests (for example an install). |
| `kind` | yes | `bugfix`, `feature`, `tests`, `docs` or `review`. |
| `profiles` | no | Profile names to apply (`a-z`, `0-9`, `.`, `_`, `-`). Passed to the skill in the prompt as `Use profiles: a, b`. |

`validateTask` requires the hidden tests to fail on the base snapshot and pass on the fix snapshot.
Commands run through `skill/surrogent/scripts/run-checks.sh` (the checks sandbox).
`settings/backtest-settings.json` holds the deny rules; `fillSettings(cacheDir)` fills in the cache path.

## Running

`surrogent-backtest` (build first; bin is `dist/cli.js`):

- `validate --tasks <dir>`: checks every task (tests fail on base, pass on fix).
- `run --tasks <dir> [--out <dir>] [--limit n] [--model m] [--overlay <path>]`: validates each task first, as `validate` does, and skips an invalid one before `claude` starts (no tokens spent; recorded as `<out>/<id>/invalid.json` and listed in the report). Then runs `claude -p` headless on a history-free snapshot, judges every round commit with the hidden tests, and prints after each task what it would cost if billed through the API. `--limit n` runs only the first n tasks. A run where `claude` exits non-zero, writes no final result event or ends with an error result is marked `failed` with its exit code and the end of its stderr; it keeps its cost figure but is left out of every rate and listed in the report.
- `report --out <dir>`: writes `report.json` and `report.md` from the judged runs. Contaminated runs (transcript shows the fix sha or the cache path) are excluded from every rate and listed.
- `harvest --repo owner/name --limit n --out <dir>`: read-only `gh` calls; writes draft task files with an empty `test_command`.

During a run the repo cache folder is mode 000 and restored afterwards.

## Signing in

`claude` runs in a clean HOME, so your `/login` does not reach it. `run` passes whichever of these is in its environment to `claude`, and stops with both options shown when neither is:

- `CLAUDE_CODE_OAUTH_TOKEN`: a subscription token from `claude setup-token`. Supply it for that one command from the Keychain, so it is never exported in your login shell:

  ```
  CLAUDE_CODE_OAUTH_TOKEN=$(security find-generic-password -s claude-code-oauth-token -w) surrogent-backtest run --tasks <dir>
  ```
- `ANTHROPIC_API_KEY`: an API key, the same way:

  ```
  ANTHROPIC_API_KEY=$(security find-generic-password -s claude-code-api-key -w) surrogent-backtest run --tasks <dir>
  ```

If both are set, both are passed and Claude Code's own precedence decides. Do not use `--bare`: it cannot use a subscription login.

While it runs, the token or key is in the environment of the backtest and of every `claude` it starts, where the replayed repositories' checks can read it on macOS. Use a separate one that you can revoke afterwards. The `claude` process itself is not sandboxed and the network is open; see the main README, "Security limits".

The cost figures in the log and the report are what the runs' tokens would cost if billed through the API: information, not a limit.
