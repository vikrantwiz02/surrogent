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

## Keep your API key out of the environment

Surrogent runs each project's own checks (build, lint, tests), which means running code from someone else's repository. It removes credentials from the checks' environment and sandboxes the usual login files, agent sockets and keychain. One thing no macOS sandbox rule can block: a program running as you can read the environment of your other programs that are not part of macOS itself, `claude` included. If `ANTHROPIC_API_KEY`, `GH_TOKEN`, `NPM_TOKEN`, `AWS_SECRET_ACCESS_KEY` or a similar variable is exported in the shell that starts Claude Code, a project's test script can read it from there. When the checks runner sees such variables it prints a warning naming them (never their values). Set `SURROGENT_REQUIRE_CLEAN_PARENT_ENV=1` to make it refuse to run checks instead.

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
