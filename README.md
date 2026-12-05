# Surrogent

Surrogent does coding work for you while you are away. You describe a task in plain words. It does the work with the abilities of Claude Code, checks the result against the project's own rules, and keeps improving it until it scores 10/10. Anything that would leave your laptop (a push, a pull request, a comment) waits for your approval, unless measurements show that action type is safe to run on its own.

It starts as a Claude Code skill. A desktop app that loads the same skill and profiles comes later.

## Status

Stage 0 is in progress: the skill, the profile format, the program profiles, the install script and a backtest harness. Nothing here is a finished release yet. The full design is in [docs/design.md](docs/design.md).

## Install

```
git clone https://github.com/vikrantwiz02/surrogent
cd surrogent
./install.sh
```

It needs node 20 or later, pnpm and Claude Code (`claude`). It builds the brain command-line tool, links the skill to `~/.claude/skills/surrogent`, and links `~/.surrogent/public`, `~/.surrogent/config.yaml` and `~/.surrogent/lessons`. Running it again is safe. Anything real already in the way is moved to `<name>.bak-<timestamp>`, never deleted.

If you keep a private overlay (see below), link it too:

```
./install.sh --overlay /path/to/your-overlay
```

The overlay needs a `config.yaml` (copy `config/config.yaml` and add `~/.surrogent/personal/profiles` to `profileDirs`) and may have `profiles/` and `lessons/`. Its config and lessons are used instead of the public ones. Once linked, running `./install.sh` again without `--overlay` keeps it.

Then, in Claude Code inside a repository, run `/surrogent <your task>`. Each run keeps its files in `~/.surrogent/runs/`.

## Unattended runs

Out of the box, Claude Code asks before most of what a run does, so a run started and left alone stops at the first question. Three things ask:

- **Claude Code's permission prompts.** The skill runs many Bash commands (the brain tool, its scripts, git), dispatches subagents, and writes files in the run folder `~/.surrogent/runs/<run>/`. Its git worktree, where all code changes happen, is inside that folder at `~/.surrogent/runs/<run>/worktree`. Both are outside your project folder, so even edits there ask, and in `claude -p` every prompt is refused.
- **The checks approval.** Once per workspace, the skill shows you `checks.sh`, the project's build and test commands as one script, and asks before running it.
- **Questions the skill itself asks.** A task too unclear to write acceptance criteria for (one question at the start), an AI-attribution finding when `attribution` is `ask`, and every outward action at the end.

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
      "Bash(*rm *needs-owner*)",
      "Bash(mv *needs-owner*)",
      "Bash(*mv *needs-owner*)",
      "Edit(**/needs-owner*)",
      "Write(**/needs-owner*)"
    ]
  }
}
```

Then start the session with it, and set `SURROGENT_CHECKS_APPROVED=1` to skip the checks approval:

```
mkdir -p ~/.surrogent/runs
SURROGENT_CHECKS_APPROVED=1 claude --settings ~/.surrogent/unattended-settings.json --add-dir ~/.surrogent/runs
```

and run `/surrogent <your task>` in it. Or run it headless, `claude -p "Use the surrogent skill to <your task>"` with the same variable and flags; the run then ends at the first question it would have asked you.

What these settings mean, so you can decide:

- `"Bash"` allows every shell command the agent writes, without asking. Rules for single commands do not work here, because the skill's commands start with variables and quoted paths that Claude Code cannot match against a prefix. Those commands run as you, with your environment, your files and the network. Only the project's own checks and test commands go through the checks sandbox (see "Security limits"); git, file reads and anything else the agent runs do not.
- `"Read"` allows reading any file without asking; with `"Bash"` allowed, `cat` could do that anyway. `Edit(...)` rules, which also cover the Write tool, allow changes only in the run folders and the lessons folder.
- The `ask` rules make Claude Code ask before common outward commands even though Bash is allowed. Claude Code matches each rule as a command prefix with `*` as a wildcard (the syntax `claude --help` shows, `Bash(git *)`), so a differently spelled command, such as `git -C <dir> push`, may not match. The skill runs git through its `safe-git.sh` wrapper (see "Security limits"), so its push command starts with that script's path; the `*safe-git.sh* push *` rule is meant for it, but a rule that starts with a wildcard has not been tested. They are a second net, not the guarantee: the skill itself runs no outward action without your yes to that exact item.
- The `deny` rules keep the agent from removing, moving or editing a `needs-owner` marker (see "Security limits"), so a stopped run stays stopped until you look. Like the `ask` rules they match command prefixes and wildcards, so a differently spelled command may slip past them (for example through a variable); they are a second net. Rules that start with a wildcard have not been tested.
- `SURROGENT_CHECKS_APPROVED=1` means: run each workspace's `checks.sh` without showing it to you first. It covers only those local commands, and the run's `summary.md` says it was used. Every outward action (push, pull request, comment, issue, release) still waits for your explicit yes to that exact item, whatever you set: an unattended run ends with its proposals written to files in the run folder.
- If you set `SURROGENT_RUN_DIR` to put a run somewhere else, add that folder instead of `~/.surrogent/runs`.

## Keep your API key out of the environment

Surrogent runs each project's own checks (build, lint, tests), which means running code from someone else's repository. It removes credentials from the checks' environment and sandboxes the usual login files, agent sockets and keychain (with the limits listed under "Security limits" below). One thing no macOS sandbox rule can block: a program running as you can read the environment of your other programs that are not part of macOS itself, `claude` included. If `ANTHROPIC_API_KEY`, `GH_TOKEN`, `NPM_TOKEN`, `AWS_SECRET_ACCESS_KEY` or a similar variable is exported in the shell that starts Claude Code, a project's test script can read it from there. When the checks runner sees such variables it prints a warning naming them (never their values). Set `SURROGENT_REQUIRE_CLEAN_PARENT_ENV=1` to make it refuse to run checks instead.

Keep keys out of the environment:

- **Claude Code login.** If you sign in with `/login` (a Claude subscription or a Console account), Claude Code already keeps the credential in the macOS Keychain. Just don't also export `ANTHROPIC_API_KEY`.
- **Anthropic API key.** Store it in the Keychain and let Claude Code fetch it through the `apiKeyHelper` setting, a shell command whose output Claude Code uses as the API key:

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

Read this before you run Surrogent on a repository you do not trust. Stage 0 makes it harder for a project's code to reach your credentials or to leave behind anything that runs later outside the sandbox. It does not make that impossible, and it is not a full sandbox: the limits below are what is known to remain. Stage 1 is meant to replace all of this with a container or virtual machine that denies everything by default.

- **The network is not sandboxed.** Checks, the agent and the backtest can all reach the internet. A check can send anything it can read to any server.
- **Checks can write only the work tree, temp folders and their own cache.** On macOS, the project's checks and test commands run in a sandbox that denies every write except to the task's worktree (not its `.git`, nor any `.git` inside it, such as a submodule's), this user's temp folder, a temp HOME and the repository's own folder under `~/.surrogent/check-cache/`. They cannot mount disk images, write preferences, or touch the checks runner's own files (its log and snapshots). Your home is read-only to checks in every mode, `SURROGENT_CHECKS_REAL_HOME=1` included, and so are your shared caches (`~/.cache`, `~/.npm`, `~/.cargo`, `~/go/pkg`, `~/.m2`, `~/.gradle`, `~/Library/Caches` and the rest): your own tools later run the code in them, so a hostile check could otherwise leave a poisoned package there. Instead, every tool cache the checks use points into `~/.surrogent/check-cache/` (`XDG_CACHE_HOME`, the npm cache, the pnpm store, yarn, Go's build and module caches, `CARGO_HOME`, Gradle, Maven's local repository, pip, uv, Playwright's browsers and bun). There is one folder per repository, kept between runs so downloads are not repeated, and only sandboxed checks ever run what is in it, so poisoning it can only affect later checks of the same repository. The checks runner refuses to run if that folder is a symlink, not yours, not private (mode 700), or overlaps your home, a bin folder or the run and state folders. Delete it whenever you like. Shell startup files, `~/.gitconfig`, `~/.config/git`, `~/Library/LaunchAgents` and every bin folder (each folder on your PATH, `~/.local/bin`, `/opt/homebrew/bin` and the like) are never writable, so a check cannot plant something your shell, git or launchd runs later.
- **Reading is a denylist.** On macOS, `sandbox-exec` blocks reading a fixed list of credential files and folders (`~/.ssh`, `~/.aws`, `~/.config/gh`, `~/.npmrc`, `~/.netrc`, the keychain and similar), agent sockets (SSH, gpg, 1Password, Secretive), and inspecting other processes. Anything not on that list is readable, including source code and documents in your home. The temp HOME is not a boundary: a check can still read your real home by its absolute path.
- **Linux is partial and untested.** On Linux the sandbox uses `bwrap` if it is installed: a read-only root with writable binds for the same folders, and masks for the credential paths and the per-user runtime folder. Masks and read-only binds only cover paths that exist, so `SURROGENT_CHECKS_REAL_HOME=1` is refused on Linux, and a `.git` a check creates in the work tree is not covered there. It has not been run. Without `bwrap` there is no sandbox on Linux, only a warning.
- **Other programs' environments are readable on macOS.** A program running as you can read the full environment and command line of your other programs that are not part of macOS, `claude` included. So a key exported in the shell that starts Claude Code is readable by a project's tests, sandbox or not. Keep keys in the Keychain and give Claude Code its key through `apiKeyHelper` ("Keep your API key out of the environment" above). Never pass a secret as a command-line argument.
- **Checks cannot use Docker.** Docker-type daemon sockets (`~/.docker/run`, `~/.colima`, `~/.orbstack`, `~/.rd`, `~/.lima`, `/var/run/docker.sock`, and app sockets under `~/Library/Containers`) are denied, because a container could mount your home and read everything. A project whose tests need Docker runs without those tests. Other daemon sockets, such as a Podman machine socket, are not covered, and on Linux the Docker socket is not blocked.
- **Git hooks run only inside the sandbox.** Hooks are project code: husky's hooks run lint-staged and npm scripts from the work tree, which a check can edit. So the skill runs every git command in the repository through `skill/surrogent/scripts/safe-git.sh`, which turns hooks and `core.fsmonitor` off, never goes into submodules (and adds `--no-verify` to `commit`), and puts the hooks' commands (pre-commit, husky, lint-staged, commitlint) into the checks instead. Checks cannot write the git dir, the common `.git`, a worktree's `.git` file, or any `.git` inside the work tree (submodules, nested repositories). After every check, the checks runner resolves where git looks again and compares the hooks and every `.git` in the work tree before and after. A hooks folder inside the work tree, such as husky's `.husky/_` that an install step creates, is put back as it was. Any other change stops the run with "checks changed git hooks — needs owner" and writes a `needs-owner` file in the run folder (or under `~/.surrogent/state/`). Every later round stops for you until you have looked and deleted that file yourself. A project whose install step installs hooks cannot change git from a check: husky's folder is put back afterwards, and `pre-commit install` fails to write `.git/hooks`.
- **A check can leave a process running.** The checks runner stops the whole process group when the checks end (and when it is killed), but a process that starts its own session (`setsid`) leaves the group and can keep running afterwards. It stays inside the sandbox.
- **Not every nested repository is watched.** Every `.git` in the work tree is read-only to checks and fingerprinted before and after. A nested repository reached through a symlinked folder that git does not track is not fingerprinted.
- **Commands the agent runs on its own follow Claude Code's permission model.** Only the project's checks and test commands go through the sandbox. Everything else the agent does, such as git (through `safe-git.sh`), reading and editing files, and any command it decides to run, runs as you under Claude Code's permission settings.
- **The backtest's `claude` is not sandboxed and needs `ANTHROPIC_API_KEY` in its own environment.** It runs in a throwaway HOME with no credentials, MCP servers or `gh` login, but it can read any file you can by absolute path, and a Claude subscription login alone cannot run it. Supply the key from the Keychain for that one command, so it is never exported in your login shell:

  ```
  ANTHROPIC_API_KEY=$(security find-generic-password -s claude-code-api-key -w) surrogent-backtest run --tasks <dir>
  ```

  While that command runs, the key is in the environment of the backtest and of every `claude` it starts, where the checks of the replayed repositories can read it (see above). Use a separate API key with a spending limit for backtests, and replay only repositories you are willing to run.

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
match.yaml       which work it applies to (repo patterns, local folder globs)
rules.md         how to behave
checklist.yaml   extra 10/10 items the grader must check
```

Matching is automatic and profiles stack. You can also name a profile on a task.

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
