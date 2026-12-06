# Autonomy levels

## Why

Today every outward action of a run (push, PR, comment) waits for the owner's yes to its exact text. The owner wants to be asked only by exception. Some projects require a human to review AI-assisted work (a PR template that asks the author to confirm they fully reviewed and verified AI output, or a policy that contributors must understand, test and explain every change), so autonomy must depend on where the work goes.

## Levels

| Level | Without asking | Still asks |
|---|---|---|
| `ask` (default) | nothing outward | every outward action, one at a time (today's behaviour) |
| `review` | push of the run's branch to the owner's own fork or an owner-owned repo | PRs and comments, shown together on one review card: the diff summary and every proposal's exact text; one yes covers exactly the items shown |
| `trusted` | push, and opening a **draft** PR, in repositories the owner owns (repo owner = the owner's GitHub login) | comments, issues, non-draft PRs, anything in a repository the owner does not own |
| `full` | reserved | not implemented in this change: treated as `trusted`, with a note in `summary.md` |

## Hard limits at every level

Never without the owner's yes, whatever the level: merge, release, tag, force-push, deleting branches or comments, pushing to a repository's default branch, labels, reviews of other people's PRs, the lessons commit and push (step 9.3), and any action aimed at a repository the owner does not own. The owner's own repositories (their fork included) are not subject to the first-contact rule; for any other repository the proposal always goes to the card, which says when it is first contact (no PR by the owner merged there: `gh search prs --author <login> --repo <repo> --merged --limit 1`). A run that would need a hard limit presents it alone, as today.

## Configuration

- `autonomy: <level>` in a profile's `match.yaml`; `autonomy.default` in `config.yaml` (default `ask`).
- `autonomy_cap: <level>` in a profile's `match.yaml` limits the level for any selection that matches that profile. Every program profile (gsoc, c4gt, esoc, sob, outreachy, lfx, season-of-docs, gssoc, mlh-fellowship, hacktoberfest) ships with `autonomy_cap: review`, because those programs judge the contributor's own understanding.
- Resolution, like `identity`: the most specific matched layer that sets `autonomy` wins (two profiles at that layer that disagree give the lower level); then the lowest `autonomy_cap` among all matched profiles applies; unknown values are an error (exit 2).
- Overlays: an overlay's `autonomy` replaces the public profile's, but a cap can only be lowered: a profile's effective cap is the lowest across every folder that defines it.
- `surrogent-brain autonomy SEL` prints `{"level", "source", "cap", "capSource"}`; step 2 writes it to `$RUN/autonomy.json`, which the skill reads in step 8.

## The gate: `skill/surrogent/scripts/auto-action.sh`

The only way step 8 acts without the owner's yes. The model never builds a no-ask `git push` or `gh` command itself; it calls the script, and acts without asking only when the script exits 0. Exit 3 (or 2) is a refusal: nothing ran, and the proposal goes to the owner's card with the reason. Exit 1 means the action ran and failed: stop and report.

- `auto-action.sh push <RUN> <SEL...> -- <worktree> <github-url> <remote-branch>` (level `review` or above): `<worktree>` must be `$RUN/worktree`. Pushes exactly the branch in `branch.txt` as `refs/heads/<branch>:refs/heads/<remote-branch>` through `safe-git.sh`, to the explicit URL (never a remote name, so a `pushurl` cannot redirect it; a matching `url.*.insteadOf` or `pushInsteadOf` is refused), with `push.followTags` off and no other flags or refspecs. The URL must match `^https://github\.com/<owner>/<repo>(\.git)?$` with `<owner>` equal to `gh api user -q .login` (case-insensitive). `<remote-branch>` must match `^[A-Za-z0-9][A-Za-z0-9._/-]*$`, not start with `refs/`, not contain `..`, and not equal the target's default branch (`gh repo view <owner>/<repo> --json defaultBranchRef`). The run's commit messages must not @mention anyone, reference `owner/repo#N` or link to another owner's GitHub repository (an email address is not a mention).
- `auto-action.sh draft-pr <RUN> <SEL...> -- <base-repo> <head> <base-branch> <title> <body-file>` (level `trusted`): `<base-repo>`'s owner is the login, and `<head>` is a branch or `<login>:<branch>`. Runs exactly `gh pr create --draft --repo=<base-repo> --head=<head> --base=<base-branch> --title=<title> --body-file=<body-file>` (the `=` form, so no value can be read as a flag). Refuses a title or body with an @mention (`@[A-Za-z0-9-]+`), a cross-repository reference (`[\w.-]+/[\w.-]+#\d+`) or a link to a repository not owned by the login.
- Level: both recompute it with `$BRAIN autonomy <SEL>` (SEL may hold only `--repo`, `--folder` and `--use`) and take the lower of that and `$RUN/autonomy.json`, so the file can never raise it; a missing or unparseable file counts as `ask`; `full` acts as `trusted`. Backtest and unattended runs are always refused.
- Every action and every refusal is appended to `$RUN/actions.md` as `auto (autonomy=<level>)`, with the exact command and its output.
- Tested in `scripts/test-auto-action.sh` (called by `test-skill-scripts.sh`) with a stub `gh` on PATH and a local bare repository as the push target.

## Skill changes (step 8, finish)

- `ask`: unchanged.
- `review` and `trusted`: the push (and at `trusted` the draft PR) is a candidate for `auto-action.sh` only when it targets a repository the owner owns; everything else, and everything the script refuses, goes on one review card: the diff summary and every proposal's exact text and command, asked once with `Run all of these exactly? (yes / edit / no)`; one yes covers exactly the items shown. Hard limits are asked alone after the card.
- Order: actions run as claim or comment, push, PR, then the rest. If there is a claim or comment proposal, the card comes first and the script runs only after the owner's yes to it; otherwise the script runs first and the card follows.
- Every automatic action is listed in `summary.md`.
- Resume: if `autonomy.json` is missing, the run finishes at `ask`; it is never regenerated from the current config.
- Backtest and unattended runs keep their current rules (no outward actions in backtest; unattended presents no proposals).

## Left to the builder

Names of helper functions, test layout, wording of the review card.
