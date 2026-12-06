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
- `surrogent-brain autonomy SEL` prints `{"level", "source", "cap", "capSource"}`; step 2 writes it to `$RUN/autonomy.json`, which the skill reads in step 8, and saves SEL to `$RUN/sel.json` with `auto-action.sh save-sel`.

## The gate: `skill/surrogent/scripts/auto-action.sh`

The only way step 8 acts without the owner's yes. The model never builds a no-ask `git push` or `gh` command itself; it calls the script, and acts without asking only when the script exits 0. Exit 3 (or 2) is a refusal: nothing ran, and the proposal goes to the owner's card with the reason. Exit 1 means the action ran and failed: stop and report.

- Threat model: the gate prevents orchestrator mistakes (a proposal steered by repository content, a misread rule, a tampered or stale file it would otherwise trust). It is not a boundary against a hostile worker, which has unrestricted Bash and can write the run folder or run `gh` itself; this matches the accident-prevention model in the README's "Security limits".
- `auto-action.sh save-sel <RUN> <SEL...>` (step 2) records the selection in `$RUN/sel.json` (`{"folder", "repo", "profiles"}`); an existing `sel.json` is never replaced by a different one. `push` and `draft-pr` read SEL from it (missing: refused), and refuse SEL given on their command line that differs from it.
- Ownership: `gh repo view <owner>/<repo> --json owner,nameWithOwner` must give `owner.login` equal to `gh api user -q .login` and `nameWithOwner` equal to the requested name (case-insensitive), so a renamed or moved repository that redirects cannot pass by name.
- No proposal text on the command line: the remote branch (`proposals/<n>-push-branch.txt`) and the PR title (`proposals/<n>-pr-title.txt`) and body (`proposals/<n>-pr-body.md`) are read from files written with the Write tool. Each must be an absolute path inside `$RUN/proposals/` with no symlink at any level, a regular file (branch and title at most 1 KB, body at most 64 KB); the branch and title files hold one line, the title at most 256 characters. The remaining arguments (URL, repository, head and base names) are passed in single quotes and validated by strict patterns. SKILL.md step 7.3's own commands read the title the same way (`--title "$(cat <file>)"`).
- Every `gh` call runs with `GH_HOST=github.com` and without `GH_ENTERPRISE_TOKEN` or `GITHUB_ENTERPRISE_TOKEN`.
- `auto-action.sh push <RUN> [SEL...] -- <worktree> <github-url> <branch-file>` (level `review` or above): `<worktree>` must be `$RUN/worktree`. Pushes exactly the branch in `branch.txt` as `refs/heads/<branch>:refs/heads/<remote-branch>` through `safe-git.sh`, to the explicit URL (never a remote name, so a `pushurl` cannot redirect it; a matching `url.*.insteadOf` or `pushInsteadOf` is refused), with `push.followTags` off, `GIT_TERMINAL_PROMPT=0`, and no other flags or refspecs. A push that fails on authentication is a refusal (exit 3, goes to the card); any other failure exits 1. A remote branch that already exists on the target (in the `git ls-remote` output) is refused, so an existing branch such as `gh-pages` or `release/*` is never moved without asking. The URL must match `^https://github\.com/<owner>/<repo>(\.git)?$` and be owned as above. `<remote-branch>` must match `^[A-Za-z0-9][A-Za-z0-9._/-]*$`, not start with `refs/`, not contain `..`, and not equal the target's default branch. Every commit that would be new on the target (`git rev-list refs/heads/<branch> --not` the target's refs from `git ls-remote <url>` and the SHAs in `upstream-shas.txt`, which is required; target SHAs not present locally are left out, which only widens the set) is checked: its message for mentions, references and links, and with `surrogent-brain check-text`; its diff with `check-diff`. `base.txt` is not relied on. More than 500 new commits is refused.
- `auto-action.sh draft-pr <RUN> [SEL...] -- <base-repo> <head> <base-branch> <title-file> <body-file>` (level `trusted`): `<base-repo>` owned as above, `<head>` a branch or `<login>:<branch>`; title and body read from their files as above. Runs exactly `gh pr create --draft --repo=<base-repo> --head=<head> --base=<base-branch> --title=<title> --body-file=<body-file>` (the `=` form, so no value can be read as a flag), after checking the title and body: automatic draft PRs must contain no `@` at all, no `<` (HTML, comments included) and no HTML entity (`&` followed by `#` or a letter run and `;`, such as `&#64;` or `&commat;`), with no exemption and no normalisation, so neither an email, Markdown emphasis (`_@user`), a tag nor an entity can carry a mention; then references, links and `check-text`.
- Commit messages, references, links: commit messages (which GitHub does not render as HTML) use GitHub's mention rule on the raw text: an @ followed by `[A-Za-z0-9-]` at the start of the text or right after a non-word character (`(^|[^A-Za-z0-9_])@[A-Za-z0-9-]`) is a mention, so `first.last@example.com` in a trailer passes and a false positive such as `user-@x.com` is refused. In every text, `[\w.-]+/[\w.-]+#\d+` is a cross-repository reference, and a `github.com/<x>` link with `<x>` not the login points to another owner. Any of them refuses.
- Level: both recompute it with `$BRAIN autonomy <SEL from sel.json>` and take the lower of that and `$RUN/autonomy.json`, so the file can never raise it; a missing or unparseable file counts as `ask`; `full` acts as `trusted`. Backtest and unattended runs are always refused.
- Every action and every refusal is appended to `$RUN/actions.md` as `auto (autonomy=<level>)`, with the exact command and its output.
- Tested in `scripts/test-auto-action.sh` (called by `test-skill-scripts.sh`) with a stub `gh` on PATH and a local bare repository as the push target.

## Skill changes (step 8, finish)

- `ask`: unchanged.
- `review` and `trusted`: the push (and at `trusted` the draft PR) is a candidate for `auto-action.sh` only when it targets a repository the owner owns; everything else, and everything the script refuses, goes on one review card: the diff summary and every proposal's exact text and command, asked once with `Run all of these exactly? (yes / edit / no)`; one yes covers exactly the items shown. Hard limits are asked alone after the card.
- Order: actions run as claim or comment, push, PR, then the rest. If there is a claim or comment proposal, the card comes first and the script runs only after the owner's yes to it; otherwise the script runs first and the card follows.
- Every automatic action is listed in `summary.md`.
- Resume: if `autonomy.json` or `sel.json` is missing, the run finishes at `ask`; neither is regenerated from the current config.
- Backtest and unattended runs keep their current rules (no outward actions in backtest; unattended presents no proposals).

## Left to the builder

Names of helper functions, test layout, wording of the review card.
