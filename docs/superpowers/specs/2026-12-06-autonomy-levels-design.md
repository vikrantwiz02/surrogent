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

Never without the owner's yes, whatever the level: merge, release, tag, force-push, deleting branches or comments, pushing to a repository's default branch, labels, reviews of other people's PRs, and any action in a repository where the owner has never had a PR merged (first contact). A run that would need one of these presents it as today.

## Configuration

- `autonomy: <level>` in a profile's `match.yaml`; `autonomy.default` in `config.yaml` (default `ask`).
- `autonomy_cap: <level>` in a profile's `match.yaml` limits the level for any selection that matches that profile. Every program profile (gsoc, c4gt, esoc, sob, outreachy, lfx, season-of-docs, gssoc, mlh-fellowship, hacktoberfest) ships with `autonomy_cap: review`, because those programs judge the contributor's own understanding.
- Resolution, like `identity`: the most specific matched layer that sets `autonomy` wins; then the lowest `autonomy_cap` among all matched profiles applies; unknown values are an error (exit 2).
- `surrogent-brain autonomy SEL` prints `{"level", "source", "cap", "capSource"}`; step 2 writes it to `$RUN/autonomy.json`, which the skill reads in step 8.

## Skill changes (step 8, finish)

- `ask`: unchanged.
- `review`: run the push proposal without asking if its target is the owner's fork or an owner-owned repository (checked with `gh repo view <target> --json owner`), and not a default branch; then present the remaining proposals together and ask once: `Run all of these exactly? (yes / edit / no)`.
- `trusted`: additionally open the PR as a draft without asking, only when the PR's base repository is owner-owned; otherwise behave as `review`.
- Every action taken without asking is written to `actions.md` as `auto (autonomy=<level>)`, with the command and output, and listed in `summary.md`.
- Backtest and unattended runs keep their current rules (no outward actions in backtest; unattended presents no proposals).

## Left to the builder

Names of helper functions, test layout, wording of the review card.
