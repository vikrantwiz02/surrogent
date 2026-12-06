# Surrogent

Surrogent is a Claude Code skill. It works in any Claude Code, whatever you sign in with: a Pro or Max subscription, a Console login or an API key. Nothing else is needed.

It does coding work for you while you are away. You describe a task in plain words. It does the work with the abilities of Claude Code, checks the result against the project's own rules, and keeps improving it until it scores 10/10. Anything that would leave your laptop (a push, a pull request, a comment) waits for your approval, unless measurements show that action type is safe to run on its own. When a usage limit is hit, the run waits for the reset and continues from where it stopped (see "Usage limits").

A desktop app that loads the same skill and profiles comes later.

## Status

Stage 0 is in progress: the skill, the profile format, the program profiles, the install script and a backtest harness. Nothing here is a finished release yet. The full design is in [docs/design.md](docs/design.md).

## Install

```
git clone https://github.com/vikrantwiz02/surrogent
cd surrogent
./install.sh
```

It needs node 20 or later, pnpm and Claude Code (`claude`), signed in any way Claude Code supports. It builds the brain command-line tool, links the skill to `~/.claude/skills/surrogent`, links `~/.surrogent/public`, `~/.surrogent/config.yaml` and `~/.surrogent/lessons`, and links the unattended launcher as `~/.surrogent/bin/surrogent-run` (see "Unattended runs"). Running it again is safe. Anything real already in the way is moved to `<name>.bak-<timestamp>`, never deleted.

`./install.sh --login-item` also adds a macOS login item, `~/Library/LaunchAgents/dev.surrogent.resume.plist`, that runs `surrogent-run --resume-all` at each login, so runs that were waiting for a usage limit when the laptop restarted go on by themselves (output in `~/.surrogent/logs/resume-all.log`). It is never added unless you ask for it, and a later `./install.sh` keeps it. `./install.sh --remove-login-item` removes it (a copy already loaded ends at logout).

If you keep a private overlay (see below), link it too:

```
./install.sh --overlay /path/to/your-overlay
```

The overlay needs a `config.yaml` (copy `config/config.yaml` and add `~/.surrogent/personal/profiles` to `profileDirs`) and may have `profiles/` and `lessons/`. Its config and lessons are used instead of the public ones. Once linked, running `./install.sh` again without `--overlay` keeps it.

Then, in Claude Code inside a repository, run `/surrogent <your task>`. Each run keeps its files in `~/.surrogent/runs/`, and saves its progress after every step there (`state.json`), so `/surrogent resume` continues an unfinished run.

## Usage limits

When a session reaches a usage limit (`You've hit your session limit · resets 3:45pm`, or the weekly, Opus or Sonnet limit), the run does not start over:

- **In an interactive session**, turn on `/config` → "Continue automatically at usage limit" (subscription logins, Claude Code 2.1.234 or later). The session then waits at the limit and continues the run by itself after the reset.
- **Without it**, run `/surrogent resume` in the same repository after the reset (or `/surrogent resume <run>` for a particular run folder). `/surrogent` with no task also offers to resume when the repository has an unfinished run. The run reads its folder again and continues from the last step it completed. A round that was started but not recorded is thrown away (its worktree is reset to the last recorded round) and done again; recorded rounds are never redone. The reset happens only in the run's own linked worktree on its own branch; if the worktree does not check out as that, nothing is reset and the run stops for you to look.
- **Unattended**, `surrogent-run` waits for the reset and resumes on its own (next section).

Only one session works on a run at a time: a second one that tries to resume it stops with "run is already being worked on". A lock left by a session that died is taken over.

## Unattended runs

Out of the box, Claude Code asks before most of what a run does, so a run started and left alone stops at the first question. Three things ask:

- **Claude Code's permission prompts.** The skill runs many Bash commands (the brain tool, its scripts, git), dispatches subagents, and writes files in the run folder `~/.surrogent/runs/<run>/`. Its git worktree, where all code changes happen, is inside that folder at `~/.surrogent/runs/<run>/worktree`. Both are outside your project folder, so even edits there ask, and in `claude -p` every prompt is refused.
- **The checks approval.** Once per workspace, the skill shows you `checks.sh`, the project's build and test commands as one script, and asks before running it.
- **Questions the skill itself asks.** A task too unclear to write acceptance criteria for (one question at the start), an AI-attribution finding when `attribution` is `ask`, and every outward action at the end.

One more thing is not a question but matters when nobody is watching: your MCP servers. A session loads the MCP servers from your Claude Code configuration, such as GitHub or Slack, and their tools are outward actions (open a pull request, post a message) that the Bash `ask` rules below do not cover, because they are not Bash commands. In `claude -p` an MCP tool call is refused unless your settings allow it, but do not rely on that: start unattended runs with `--strict-mcp-config`, which loads only the servers given with `--mcp-config`. Give no `--mcp-config` (or one that lists no servers, such as `--mcp-config '{"mcpServers":{}}'`) and the run has no MCP tools at all.

For a run you leave alone, put these settings in a file of their own, for example `~/.surrogent/unattended-settings.json`, so they apply only to sessions you start with it. Replace `/Users/you` with your home folder: write the absolute path, because Claude Code may not expand `~` in `additionalDirectories`.

```json
{
  "permissions": {
    "additionalDirectories": ["/Users/you/.surrogent/runs"],
    "allow": [
      "Bash",
      "Read",
      "Edit(~/.surrogent/runs/**)",
      "Edit(~/.surrogent/lessons/**)",
      "Agent",
      "Skill"
    ],
    "ask": [
      "Bash(git push *)",
      "Bash(*safe-git.sh* push *)",
      "Bash(gh pr create *)",
      "Bash(gh pr comment *)",
      "Bash(gh pr review *)",
      "Bash(gh issue *)",
      "Bash(gh api *)",
      "Bash(gh release *)"
    ],
    "deny": [
      "Bash(rm *needs-owner*)",
      "Bash(mv *needs-owner*)",
      "Bash(* > *needs-owner*)",
      "Edit(~/.surrogent/runs/*/needs-owner)",
      "Write(~/.surrogent/runs/*/needs-owner)",
      "Edit(~/.surrogent/state/needs-owner-*)",
      "Write(~/.surrogent/state/needs-owner-*)"
    ]
  }
}
```

Then start the session with it, and set `SURROGENT_CHECKS_APPROVED=1` to skip the checks approval:

```
mkdir -p ~/.surrogent/runs
SURROGENT_CHECKS_APPROVED=1 claude --settings ~/.surrogent/unattended-settings.json --add-dir ~/.surrogent/runs --strict-mcp-config
```

and run `/surrogent <your task>` in it. Or run it headless with the same variable and flags; the run then ends at the first question it would have asked you, or at a usage limit (`surrogent-run`, below, avoids both):

```
SURROGENT_CHECKS_APPROVED=1 claude -p "Use the surrogent skill to <your task>" --settings ~/.surrogent/unattended-settings.json --add-dir ~/.surrogent/runs --strict-mcp-config
```

What these settings mean, so you can decide:

- `"Bash"` allows every shell command the agent writes, without asking. Rules for single commands do not work here, because the skill's commands start with variables and quoted paths that Claude Code cannot match against a prefix. Those commands run as you, with your environment, your files and the network. Only the project's own checks and test commands go through the checks sandbox (see "Security limits"); git, file reads and anything else the agent runs do not.
- `"Read"` allows reading any file without asking; with `"Bash"` allowed, `cat` could do that anyway. `Edit(...)` rules, which also cover the Write tool, allow changes only in the run folders and the lessons folder.
- The `ask` rules make Claude Code ask before common outward commands even though Bash is allowed. Claude Code matches each rule as a command prefix with `*` as a wildcard (the syntax `claude --help` shows, `Bash(git *)`), so a differently spelled command, such as `git -C <dir> push`, may not match. The skill runs git through its `safe-git.sh` wrapper (see "Security limits"), so its push command starts with that script's path; the `*safe-git.sh* push *` rule is meant for it, but a rule that starts with a wildcard has not been tested. They are a second net, not the guarantee: the skill itself runs no outward action without your yes to that exact item, except what your autonomy level allows (see "Autonomy levels"), and an unattended run runs none.
- The `deny` rules keep the agent from removing, moving, overwriting or editing a `needs-owner` marker (see "Security limits"), so a stopped run stays stopped until you look. Like the `ask` rules they match command prefixes and wildcards, so a differently spelled command (`/bin/rm`, a path in a variable, `find … -delete`) may slip past them; they are a second net. They have not been tested. If you set `SURROGENT_RUN_DIR` or `SURROGENT_STATE_DIR`, change the Edit and Write paths to match.
- `--strict-mcp-config` (with no `--mcp-config`, or an empty one) means the session has none of your MCP servers, so it has no MCP tool that could act outward. Leave it out only if the run needs a server, and then list just that one in `--mcp-config`.
- `SURROGENT_CHECKS_APPROVED=1` means: run each workspace's `checks.sh` without showing it to you first. It covers only those local commands, and the run's `summary.md` says it was used. Every outward action (push, pull request, comment, issue, release) still waits for your explicit yes to that exact item, whatever you set: an unattended run ends with its proposals written to files in the run folder.
- If you set `SURROGENT_RUN_DIR` to put a run somewhere else, add that folder instead of `~/.surrogent/runs`.

### The unattended launcher

`surrogent-run` starts a run headless with the settings and flags above and keeps it going until it ends:

```
surrogent-run "<your task>"                 # in the current repository (any folder in it)
surrogent-run --repo <dir> "<your task>"
surrogent-run --resume <run>                # a folder name in ~/.surrogent/runs, or a path
surrogent-run --resume-all                  # every run waiting for a usage limit, each once it has reset
```

It runs `claude -p` with `--settings ~/.surrogent/unattended-settings.json --add-dir ~/.surrogent/runs` (the parent of `SURROGENT_RUN_DIR` when that is set) `--strict-mcp-config --output-format stream-json --verbose`, `SURROGENT_CHECKS_APPROVED=1` and `SURROGENT_UNATTENDED=1` (the skill then never stops to ask: it notes its assumptions and leaves every proposal as a file). It also turns on Claude Code's retry watchdog (`CLAUDE_CODE_RETRY_WATCHDOG=1`) with a 6-hour cap on waiting for a usage limit (`CLAUDE_CODE_RETRY_WATCHDOG_MAX_USAGE_LIMIT_WAIT_MS=21600000`), so a limit that resets within 6 hours is waited out inside the session. The settings file must exist (above).

When `claude` ends, it reads the run's `state.json`:

- **done, needs owner or failed**: it prints the outcome and the path of `summary.md`, and exits (0, 3 or 1).
- **stopped at a usage limit** (the "You've hit your … limit" message, or rate-limit retries before a failed end): it marks the run `waiting-limit`, adds it to `~/.surrogent/waiting.json`, sleeps until the reset time in the message plus 2 minutes, and then resumes the same session with `claude -p --resume <session> "Continue the surrogent run <run folder> from its saved state."` and the same flags. A reset time up to an hour in the past means now (it still waits the 2 minutes). When the message has no reset time it can read (or one more than 8 days ahead), it tries again every 30 minutes, and after 24 hours of that marks the run needs owner. A limit hit before the session made its run folder is kept in `waiting.json` by session id, and the launcher that owns that entry holds the session's lock (`~/.surrogent/sessions/<id>/.lock`), so two launchers never resume one session.
- **a limit that waiting does not lift** (a monthly spend limit, no extra usage or credits left, with no reset time in the message): it marks the run needs owner at once and exits 3. A spend-limit message that says when it resets is waited out like any other limit.
- **anything else** with the run unfinished: it resumes after 1, 2 and 4 minutes; after a 4th such end it marks the run `failed`.

Each call's output is kept in the run folder under `launcher/`. It never reads which run a new session started from the session's output, since file contents and command output there can come from the repository. Instead it passes claude the path of an empty file in its own private temp folder as `SURROGENT_LAUNCH_FILE`; the skill's `run-state.sh`, run by claude's Bash tool, writes the new run folder's path there once when it saves the run's first state, and the launcher reads only that file. It takes that run only if the folder is directly inside `~/.surrogent/runs` (by real path, so `..` and symlinks pointing elsewhere do not count), its `state.json` names this repository and was created after this launch, and no other process holds its lock; otherwise, or when the file is gone, it stops with the reason. It also refuses a folder outside `~/.surrogent/runs` for `--resume`, and skips (and leaves alone) any such entry in `waiting.json`. If the machine restarts while a run waits, the run stays in `waiting.json`: `surrogent-run --resume-all` (or the login item from `./install.sh --login-item`) resumes each waiting run once its reset has passed, one after the other, and sleeps until the next one is due; it exits 1 if any of them ended failed, else 3 if any ended needing its owner, else 0. Stopping the launcher (TERM, HUP or Ctrl-C) stops the sleep or the `claude` call in progress at once, with everything `claude` started (up to 5 seconds, then KILL), and releases the run's lock; a waiting run stays in `waiting.json`.

## Keep secrets out of the environment

Surrogent runs each project's own checks (build, lint, tests), which means running code from someone else's repository. It removes credentials from the checks' environment and sandboxes the usual login files, agent sockets and keychain (with the limits listed under "Security limits" below). One thing no macOS sandbox rule can block: a program running as you can read the environment of your other programs that are not part of macOS itself, `claude` included. If `ANTHROPIC_API_KEY`, `CLAUDE_CODE_OAUTH_TOKEN`, `GH_TOKEN`, `NPM_TOKEN`, `AWS_SECRET_ACCESS_KEY` or a similar variable is exported in the shell that starts Claude Code, a project's test script can read it from there. When the checks runner sees such variables it prints a warning naming them (never their values), and so does `install.sh`. Set `SURROGENT_REQUIRE_CLEAN_PARENT_ENV=1` to make the checks runner refuse to run checks instead.

Keep secrets out of the environment:

- **Subscription users: just `/login`, export nothing.** If you sign in with `/login` (a Claude subscription or a Console account), Claude Code already keeps the credential in the macOS Keychain. Don't also export `ANTHROPIC_API_KEY` or `CLAUDE_CODE_OAUTH_TOKEN`.
- **API key users.** Store the key in the Keychain and let Claude Code fetch it through the `apiKeyHelper` setting, a shell command whose output Claude Code uses as the API key:

  ```
  security add-generic-password -a "$USER" -s claude-code-api-key -w
  ```

  With `-w` last, `security` prompts for the key, so it never lands in your shell history. Then add this key to `~/.claude/settings.json`, keeping whatever else the file already holds:

  ```json
  "apiKeyHelper": "security find-generic-password -s claude-code-api-key -w"
  ```

  Remove `export ANTHROPIC_API_KEY=...` from your shell startup files (`~/.zshrc`, `~/.bash_profile`) and open a new terminal: `ANTHROPIC_API_KEY` takes precedence over `apiKeyHelper`, so it must be gone. Run `/status` in Claude Code to confirm which credential is in use. If macOS asks whether `security` may read the item, allow it.
- **GitHub.** Use `gh auth login`, which keeps the token in the Keychain, and unset `GH_TOKEN` and `GITHUB_TOKEN`.
- **Other tools.** Prefer each tool's own login or credential file (`~/.npmrc`, `~/.aws`, `~/.cargo/credentials.toml`); the checks sandbox blocks those files. Exported variables are the one place it cannot reach.

## Security limits

Read this before you run Surrogent on a repository you do not trust.

The checks sandbox in stage 0 protects against accidents and is a hurdle for an attacker. It is not a security boundary against hostile project code. Running a repository's checks through Surrogent carries roughly the same risk as running its tests yourself by hand. Stage 1 is meant to fix this properly by moving checks into a container or virtual machine that denies everything by default.

What the checks sandbox enforces (on macOS, with `sandbox-exec`):

- **Credentials are unreadable.** Checks cannot read a fixed list of credential files and folders (`~/.ssh`, `~/.aws`, `~/.config/gh`, `~/.npmrc`, `~/.netrc`, the keychain and similar, also at their targets when they are symlinks), connect to SSH, gpg and app agent sockets, or inspect other processes. Credential variables are removed from their environment, and HOME is a temp folder.
- **Writes are allowlisted.** Checks can write only the task's worktree, this user's temp folder, a temp HOME and the repository's own folder under `~/.surrogent/check-cache/`. Shell startup files, `~/.gitconfig`, `~/Library/LaunchAgents`, every bin folder and the rest of your home are read-only to them, and so are your shared caches (`~/.cache`, `~/.npm`, `~/.cargo`, `~/go/pkg`, `~/.m2`, `~/.gradle`, `~/Library/Caches`), whose code your own tools run later. Every tool cache the checks use points into that per-repository folder instead. The checks runner refuses to run if the folder is a symlink, not yours, not private (mode 700), or overlaps your home, a bin folder or the run and state folders. Checks also cannot touch the checks runner's own files (its log).
- **Git dirs are read-only.** Checks cannot write the git dir, the common `.git`, a worktree's `.git` file, or any `.git` inside the work tree (submodules, nested repositories; any letter case). After every check, the checks runner resolves where git looks again and compares the hooks and every `.git` in the work tree before and after.
- **No mounts, no disk images, no launching.** Checks cannot mount or attach disk images, write preferences, or reach LaunchServices and Apple Events (`open`, `osascript`).
- **Hooks never run through the agent.** Hooks are project code (husky's hooks run lint-staged and npm scripts from the work tree). The skill runs every git command in the repository through `skill/surrogent/scripts/safe-git.sh`, which turns hooks and `core.fsmonitor` off, never goes into submodules, and adds `--no-verify` to `commit`; the hooks' commands (pre-commit, husky, lint-staged, commitlint) go into the checks instead. A hooks folder that the checks create where there was none (husky's `.husky/_` in a fresh worktree) is allowed and noted. A changed existing hooks folder, a symlink on the way to it, or any other change to git stops the run with "checks changed git hooks — needs owner".
- **The needs-owner marker.** On such a stop the checks runner writes a `needs-owner` file in the run folder (or under `~/.surrogent/state/`) that checks cannot write or remove. Every later round stops for you until you have looked and deleted it yourself.

What it does not do:

- **A process a check leaves behind can keep working.** The checks runner stops the whole process group when the checks end, but a process that starts its own session (`setsid`) survives. It keeps the check's sandbox, so it can keep changing the work tree after the run, including after the checks runner's comparisons.
- **macOS services may still start programs.** LaunchServices and Apple Events are denied, but other system services that start programs outside the sandbox are not all known or covered.
- **Reading is a denylist.** Anything not on the credential list is readable, including source code and documents in your home. The temp HOME is not a boundary: a check can read your real home by its absolute path.
- **The network is open.** Checks, the agent and the backtest can all reach the internet. A check can send anything it can read to any server.
- **Linux is partial and untested.** On Linux the sandbox uses `bwrap` if it is installed: a read-only root with writable binds for the same folders, and masks for the credential paths and the per-user runtime folder. Masks and read-only binds only cover paths that exist, so `SURROGENT_CHECKS_REAL_HOME=1` is refused on Linux, and a `.git` a check creates in the work tree is not covered there. It has not been run. Without `bwrap` there is no sandbox on Linux, only a warning.
- **Not every nested repository is watched.** A nested repository reached through a symlinked folder that git does not track is not fingerprinted.
- **Other programs' environments are readable on macOS.** A program running as you can read the full environment and command line of your other programs that are not part of macOS, `claude` included. So a key exported in the shell that starts Claude Code is readable by a project's tests, sandbox or not. Sign in with `/login`, or keep an API key in the Keychain and give it to Claude Code through `apiKeyHelper` ("Keep secrets out of the environment" above). Never pass a secret as a command-line argument.
- **Checks cannot use Docker.** Docker-type daemon sockets (`~/.docker/run`, `~/.colima`, `~/.orbstack`, `~/.rd`, `~/.lima`, `/var/run/docker.sock`, and app sockets under `~/Library/Containers`) are denied, because a container could mount your home and read everything. A project whose tests need Docker runs without those tests. Other daemon sockets, such as a Podman machine socket, are not covered, and on Linux the Docker socket is not blocked.
- **Commands the agent runs on its own follow Claude Code's permission model.** Only the project's checks and test commands go through the sandbox. Everything else the agent does, such as git (through `safe-git.sh`), reading and editing files, and any command it decides to run, runs as you under Claude Code's permission settings.
- **The backtest's `claude` is not sandboxed and needs a credential in its own environment.** It runs in a throwaway HOME with no credentials, MCP servers or `gh` login, so it signs in through a variable you pass for that one command (see "Backtest" below), but it can read any file you can by absolute path. While that command runs, the token or key is in the environment of the backtest and of every `claude` it starts, where the checks of the replayed repositories can read it (see above). Use a separate token or key for backtests that you can revoke afterwards, and replay only repositories you are willing to run.

## Backtest

`packages/backtest` replays merged pull requests against the skill and measures how often each layer catches a defect (see [packages/backtest/README.md](packages/backtest/README.md)). Its `claude` runs in a clean HOME, so your `/login` does not reach it. Give it one of these for that one command, read from the Keychain so it is never exported in your login shell:

- **A subscription.** Make a long-lived token once with `claude setup-token`, store it with `security add-generic-password -a "$USER" -s claude-code-oauth-token -w`, then:

  ```
  CLAUDE_CODE_OAUTH_TOKEN=$(security find-generic-password -s claude-code-oauth-token -w) surrogent-backtest run --tasks <dir>
  ```
- **An API key**, stored as in "Keep secrets out of the environment":

  ```
  ANTHROPIC_API_KEY=$(security find-generic-password -s claude-code-api-key -w) surrogent-backtest run --tasks <dir>
  ```

With neither set, `run` stops and shows both. If both are set, both are passed and Claude Code's own precedence decides. The report shows what each run would cost if billed through the API; that is information, not a limit.

## Restore on a new laptop

With a private overlay: clone your overlay repository and run its `install.sh`. An overlay's `install.sh` clones or updates this public repository, then runs `./install.sh --overlay <overlay>` from it:

```
git clone <your-overlay-repo-url> surrogent-overlay
cd surrogent-overlay
./install.sh
```

Without an overlay, clone this repository and run `./install.sh` as above.

## How profiles, layers and overlays work

Different work needs different rules. Surrogent merges rules in seven layers. The more specific layer wins on a conflict, except layer 1.

1. **Safety:** fixed, cannot be overridden (no secrets, no destructive git, stay in scope).
2. **Universal:** the default rule pack in [docs/review-playbook.md](docs/review-playbook.md).
3. **Personal:** your own preferences.
4. **Program:** a program's timelines, how contributions count, its AI-use policy.
5. **Org:** an employer's or team's review rules, PR format and labels.
6. **Project:** learned automatically from the repository (contributing guide, CI, recent merged PRs).
7. **Task:** the instructions you give for this task.

A profile is a folder under `profiles/<name>/`:

```
match.yaml       which work it applies to (repo patterns, local folder globs), and optionally the commit identity and autonomy
rules.md         how to behave
checklist.yaml   extra 10/10 items the grader must check
```

Matching is automatic and profiles stack. You can also name a profile on a task.

### Commit identity

Every commit a run makes has the author and committer from the matched profiles, so an employer's email never lands in an open-source repository, or the other way round. A profile sets it in `match.yaml`:

```yaml
layer: org
repos: ["example-org/*"]
folders: ["~/Documents/ExampleOrg/**"]
identity: { name: "Your Name", email: "you@example.com" }
```

- **Which one applies.** Among the profiles matched for a task, the most specific layer that sets an identity wins: org, then program, then your personal default in `profiles/_personal/match.yaml` (which holds only `identity`). With no identity anywhere, commits use the repository's own git config. An unknown key in `match.yaml` is an error, so a misspelled `identity` cannot be dropped silently.
- **Conflicts.** Two matched profiles at the same layer with different identities stop the run (the brain exits 2 naming both); it never picks one.
- **Overlays.** An overlay profile's identity replaces the public profile's of the same name, and the overlay's `_personal/match.yaml` replaces the public template. The public program profiles set none: put your identity in your overlay.
- **How it is applied.** `surrogent-brain identity` (or the `identity` field of `surrogent-brain profiles`) prints the resolved identity, or `null`. The skill writes it to `identity.json` in the run folder; `safe-git.sh` passes it as `-c user.name=… -c user.email=…` (and `GIT_AUTHOR_*`/`GIT_COMMITTER_*`) to every git command in the run's worktree, and `record-round.sh` fails the round's `commit-identity` gate if any commit the run made has another author or committer email. The run's commits are every commit reachable from its HEAD except those reachable from the base commit or from a SHA in the run's `upstream-shas.txt`: the remote-tracking refs at the run's start, plus whatever `safe-git.sh` fetches during the run from a real remote (only refs that fetch changed and the `FETCH_HEAD` entries it wrote, so an IDE autofetch beforehand does not matter; never from `.`, a local path or a `file://` URL, and never a SHA that reaches a commit already on a local branch, HEAD or their reflogs). Only these fixed SHAs count, never live refs, so moving a ref cannot hide a commit, and merging or rebasing onto upstream fetched through `safe-git.sh` is fine. `safe-git.sh` adds `--reset-author` to `commit --amend` and re-authors a completed cherry-pick, because plain git keeps the original author for both. Outside a run, `safe-git.sh` also takes `SURROGENT_GIT_NAME` and `SURROGENT_GIT_EMAIL`. The run's `summary.md` states the identity used.

### Autonomy levels

By default a run asks before every outward action. The autonomy level lets it ask only by exception:

| Level | Runs without asking | Still asks |
|---|---|---|
| `ask` (default) | nothing outward | every push, PR and comment, one at a time |
| `review` | pushing the run's branch to a repository you own, such as your fork | PRs and comments, together on one card you answer once |
| `trusted` | that push, and opening a **draft** PR into a repository you own | comments, issues, non-draft PRs, anything in a repository you do not own |
| `full` | reserved: acts as `trusted` | |

Set the default in `config.yaml` (`autonomy: { default: review }`) and per profile in `match.yaml`:

```yaml
layer: org
repos: ["your-login/*"]
autonomy: trusted
```

- **Which one applies.** Like the identity: the most specific matched layer that sets `autonomy` wins (org, then program), else the config default. Two matched profiles at that layer that disagree give the lower level.
- **Caps.** `autonomy_cap: <level>` in a profile's `match.yaml` limits the level for any task that matches it; the lowest cap among the matched profiles applies. An overlay can lower a profile's cap but never raise it. Every public program profile ships with `autonomy_cap: review`, because programs judge your own understanding of the work; since the public program profiles match no repositories, the cap applies when the task names the program (or `Use profiles:`) or your overlay adds repositories to it.
- **How it acts.** The skill runs an action without asking only through `skill/surrogent/scripts/auto-action.sh`, which accepts two exact shapes and refuses everything else: a push of the run's own branch to a plain, non-default branch of `https://github.com/<you>/<repo>`, and `gh pr create --draft` into a repository you own, with its title and body read from files in the run's `proposals/` folder (proposal text is never put on a command line); an automatic draft PR's title and body must contain no `@`, no HTML and no HTML entities. A push never goes to a branch that already exists on the target, `gh` is pinned to github.com, and a push that cannot authenticate (for example with SSH-only credentials) comes to you on the card instead of stopping the run. "You own" is checked by the repository's current name too, so a renamed or moved repository does not pass by its old one. Nothing it sends may @mention anyone, reference `owner/repo#N`, link to another owner's repository, or carry AI attribution or a secret: for a push that covers the message and diff of every commit the target does not already have (an email address in a commit message is fine). It works out the level again itself, from the selection the run saved in `sel.json`, and takes the lower of that and the run's `autonomy.json`. Whatever it refuses comes to you on the card. Like the checks sandbox, this guards against accidents, not against a hostile agent: a subagent with Bash can write the run folder or run `gh` itself (see "Security limits").
- **Always asked.** At every level: merge, release, tag, force-push, deleting branches or comments, pushing to a default branch, labels, reviews of other people's PRs, the lessons commit and push, and anything aimed at a repository you do not own (the card says when you have no merged PR there yet). "You own" means the repository's owner is the login `gh api user` reports.
- **Recorded.** Every action taken without asking, and every refusal, is written to the run's `actions.md` as `auto (autonomy=<level>)`, with its command and output, and listed in `summary.md`. Backtest and unattended runs take no outward action at any level.
- **Checking it.** `surrogent-brain autonomy --repo <owner/name>` prints `{"level", "source", "cap", "capSource"}`; an unknown value exits 2. Claude Code's own permission rules still apply: if your settings ask before `push` or `gh pr create`, Claude Code still asks.

### Overlays

An overlay is a separate folder, usually a private repository, with its own `profiles/`, preferences and lessons. Profiles are loaded from the public `profiles/` first, then from the overlay. If the overlay has a profile with the same name, it is merged into the public one: its `match` lists are added, its rules are appended under "Owner additions", its checklist items are added, and when rules conflict the overlay wins. Employer-specific rules belong in an overlay, never in this repository.

### Adding a program profile

Create `profiles/<program-name>/` with `match.yaml`, `rules.md` and `checklist.yaml`. Every rule line must end with an `https://` source link and `(checked YYYY-MM-DD)`, the date you last verified it against the program's official page. Open a pull request.

Planned program profiles:

- Google Summer of Code (GSoC)
- Code for GovTech (C4GT)
- European Summer of Code
- Summer of Bitcoin
- Outreachy
- LFX Mentorship
- Google Season of Docs
- GirlScript Summer of Code
- MLH Fellowship
- Hacktoberfest

## Keeping private things out

`scripts/leak-check.sh` fails if a tracked file is named `*.local.md`, contains a secret pattern, or contains a term from a private terms list (`$SURROGENT_LEAK_TERMS`, default `../Surrogent-personal/leak-terms.txt`). Run `scripts/install-hooks.sh` to run it before every push. CI runs it too. Store the terms as a GitHub Actions secret named `LEAK_TERMS` (one term per line); pushes require it, while fork pull requests, which get no secrets, skip the terms check with a notice.

## License

MIT. See [LICENSE](LICENSE).
