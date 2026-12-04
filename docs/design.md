# Surrogent: design

Date: 5 December 2026
Status: design; stage 0 (the Claude Code skill and profiles) in progress

## 1. What it is and why

Surrogent is a desktop app that works in its owner's place. The owner hands it work in plain words ("fix issue #123 in this repo", "review this PR the way the project expects", "every morning, look for new good-first issues in these repos"). Surrogent does the work with the same abilities as Claude Code in a terminal, keeps improving the result until it scores 10/10 against a checklist, and asks the owner before anything leaves the laptop. The owner watches, steers and approves from the desktop app or from a phone.

Why: the owner wants work to keep moving while they are away from the laptop, with output good enough to send under their own name. The owner wants to be in the loop as little as possible: Surrogent should act on its own wherever measurement shows it is safe, and involve the owner only by exception. Over time it should take on more kinds of work. Surrogent is the base for that: today it does software work on Git repositories; later it should automate other kinds of work through plugins.

Success looks like (measured, see 6.9):
- The owner starts a task from their phone, and the laptop does the work.
- What reaches the approval inbox is right first time in most cases: tests pass, the project's rules are followed, and the owner approves without editing.
- Fewer rounds per task over time, because Surrogent remembers what the owner accepted, edited and declined.
- Adding a new kind of automation is a new plugin, not a rewrite.

## 2. Goals, non-goals, anti-goals

Goals
- Run any task Claude Code can run, on any repository or folder, without per-project code in Surrogent.
- Learn each project's rules before working, and grade against them.
- Reach 10/10 in as few rounds as possible, and stop rather than loop when progress stalls.
- Human approval for every outward action by default, with an autonomy dial to relax that per action type and per repository.
- The same interface on macOS, Windows, Linux and phones.
- Visible, capped spending.
- An architecture that is easy to extend and maintain, with reusable components.

Non-goals (for now)
- Running in the cloud. Surrogent runs on the owner's laptop.
- Multiple users or teams. One owner, one laptop.
- Native mobile apps. Phones use the installable web app served by the laptop.
- Non-coding automations (email, calendar and so on). The plugin system must allow them later; none ship in the first versions.

Anti-goals (would be a failure even if everything else works)
- Anything posted, pushed or sent outside the laptop without the owner's approval, unless the owner turned on autopilot for that exact action type and repository.
- Spending past a spending limit the owner has set.
- Losing or corrupting the owner's own work (uncommitted changes, branches, files outside the task's folder).
- A tool that only works for the repositories it was first tested on.

## 3. Constraints and owner rules

- Runs on the owner's laptop, which the owner keeps awake and on power so Surrogent can work around the clock. Surrogent also holds a keep-awake lock while it has work or watches (Electron `powerSaveBlocker`), warns in the app if the system's sleep settings would still put the laptop to sleep, and recovers cleanly if it sleeps anyway (section 10).
- Desktop app for macOS, Windows and Linux, built with Electron.
- Claude is reached through the owner's Anthropic API key, never a Claude account login. The key is stored with the operating system's secure storage (Electron `safeStorage`).
- Agent engine: the Claude Agent SDK for TypeScript (`@anthropic-ai/claude-agent-sdk`), so the agent has Claude Code's tools: reading, editing and searching files, running commands, web search and fetch, subagents, skills and MCP servers.
- **Models and effort are never hard-coded.** Each role (planner, worker, grader, lesson summariser, discovery) has its own model and effort setting. The list of models comes live from the Anthropic Models API, so new models appear without an update, and the effort levels offered are the ones the chosen model supports. The owner sets defaults per role in Settings, can override them per task, and can switch the model or effort of a running task. The first-run default for every role is the newest Opus model the Models API returns, at high effort.
- **Spending has no limit by default.** "Spend" means the money the Anthropic API charges for tokens. Surrogent always shows it (per task, per day, per model), and the owner can optionally set limits per task and per day.
- **AI attribution is a setting** (`attribution: ask | none`). Commits always use the owner's own git identity. With `ask` (the public default), Surrogent shows the project's AI-use policy on the approval card and lets the owner decide whether the work carries any attribution. With `none`, no `Co-Authored-By` trailers, "generated with" lines or AI mentions are added to commits, PRs, comments, reviews, tags or release notes; this is then a fixed rule in every prompt and is enforced by a final text check on every outward action (see 7.4).
- When a repository publishes a policy about AI-assisted contributions, the approval card shows that policy to the owner in one line. Nothing about it is sent anywhere. Surrogent does not try to make work hard to detect as AI-assisted, and it never hides or falsifies anything about how the work was made.
- Phone access goes over a private network the owner controls. The recommended setup is Tailscale. Nothing is exposed to the public internet.

## 4. Approaches considered

Where it runs
1. A small always-on cloud server running the Agent SDK: works with the laptop closed, full Claude Code abilities. Rejected by the owner: they want it on their laptop.
2. Anthropic Managed Agents: Anthropic hosts the loop and sandbox and has built-in graded outcomes. Not chosen: beta, billed for runtime on top of tokens, less like the owner's terminal setup, and it does not run on the laptop.
3. **The owner's laptop (chosen by the owner).** Free to host, full access to local repositories and the owner's Claude Code setup. Trade-off: pauses while the laptop sleeps.

How the app is built
1. **Electron (chosen).** One codebase for macOS, Windows and Linux; the Agent SDK is a Node library, so it runs in the same process family; the same React interface is served to phones; mature tray, notification, auto-update and installer support. Trade-off: installers around 100 MB.
2. Tauri: much smaller installers, but the Agent SDK needs Node, so a Node sidecar must be bundled for every platform. More moving parts for no benefit to the owner.
3. A local server opened in a browser: simplest, but no tray, weak notifications and no installer. Falls short of "modern and easy to use".

## 5. Concepts

| Concept | Meaning |
|---|---|
| Workspace | A repository or folder Surrogent may work in. Has a profile (5.1). |
| Task | One piece of work the owner asked for, in plain words, with a workspace, a type and optional settings (models and effort per role, spending limit, autonomy). |
| Run | One attempt at a task, from start to finish. A task can be re-run. |
| Round | One work-then-grade cycle inside a run. |
| Checklist | The definition of 10/10 for this task, written before work starts (6.2). |
| Score | The grader's result for a round: 0 to 10, per-item pass or fail, and what lost points. |
| Action | Something that would leave the laptop: push, open or update a PR, post a comment or review, create an issue, send a message. Plugins can define more. |
| Approval | An action waiting for the owner: approve, edit, decline or chat. |
| Rule | An instruction the agent and grader must follow. Global, per organisation, per workspace or per task. |
| Lesson | Something learned from the owner's past approvals, edits and declines (6.6). |
| Schedule | A task template that starts on a timetable. |
| Trigger | Something that starts work without the owner: a schedule, or a watched PR getting reviews or CI failures. |
| Discovery task | A task whose result is a list of work, such as good-first issues. It can start tasks itself (6.7). |
| Autonomy level | Per action type and workspace: Ask me, Notify me, or Autopilot (7.3). |
| Plugin | A package that adds task types, actions, connections, tools, scorers or notifiers (8.3). |

### 5.1 Workspace profile

Built automatically the first time a workspace is used and refreshed when its source files change. It contains, each with a link to where it came from:
- the contributing guide, code of conduct and PR template
- how to build, test and lint the project (from CI config, `package.json`, `Makefile`, `tox.ini` and similar)
- commit message and branch naming style (from the guide, or inferred from recent merged history)
- code style and review expectations (from the guide and recent merged PRs and review comments)
- the published AI-contribution policy, if any
- the workspace's own `CLAUDE.md` or `AGENTS.md`, if any

The owner can read and edit the profile. Edits win over what was inferred.

### 5.2 Profiles (rules per employer, program and project)

Different work needs different rules (an employer's team rules, GSoC, European Summer of Code, Summer of Bitcoin, and so on). Rules come in layers; the more specific layer wins on conflicts, except layer 1:

1. **Safety rules:** fixed, cannot be overridden (no secrets, no destructive git, stay in scope, and no AI attribution text when `attribution: none`).
2. **Universal rules:** the default rule pack from `docs/review-playbook.md`.
3. **Personal preferences** of the owner.
4. **Program profile** (GSoC, ESoC, SoB…): timelines, how contributions count, the program's AI policy.
5. **Employer or org profile** (an employer or a team): team review rules, PR format, labels, commands.
6. **Project profile:** learned automatically from the repository (5.1).
7. **Task instructions** from the owner.

A profile is a folder:

```
profiles/<name>/
  match.yaml     which work it applies to: repo patterns (e.g. "example-org/*"), local folder globs
  rules.md       how to behave
  checklist.yaml extra 10/10 items the grader must check
  notes/         optional: commands, PR template notes, links
```

Matching is automatic from the repository and folder; profiles stack (an `example-org/example-repo` task gets a program profile and that project's own profile). The owner can also name a profile on a task. When two layers conflict, the task's checklist shows which rule won and from which layer. Employer profiles are written by their owner and kept in a private overlay (5.3); program profiles start from each program's published rules.

The skill and the app read the same profile folders, so profiles are written once.

### 5.3 Two repositories: public product, private overlay

- **`surrogent` (public, MIT):** the skill, the brain library and command-line tool, the backtest harness, the universal playbook, the safety rules, the program profiles, the install script and the documentation. Anyone can install and use it. It contains no employer content and no personal lessons.
- **A private overlay** (any user can keep one; the author's is a separate private repository): employer profiles, personal preferences, lessons, config, target repositories per program, an organisation-specific playbook and backtest results.

Profiles are loaded from an ordered list of folders: the public `profiles/` first, then the overlay's `profiles/`. A profile with the same name in the overlay is merged: its `match` lists are added to the public ones, its rules are appended under "Owner additions", its checklist items are added, and on conflicting rules the overlay wins. Restoring after a reset: clone the overlay and run its `install.sh`, which clones or updates the public repository and links both. The public `install.sh` accepts `--overlay <path>` to link an overlay.

**Program profiles** shipped in the public repository: Google Summer of Code, Code for GovTech (C4GT), European Summer of Code, Summer of Bitcoin, Outreachy, LFX Mentorship, Google Season of Docs, GirlScript Summer of Code, MLH Fellowship and Hacktoberfest. Each one holds eligibility, timeline, how to find and claim issues, how contributions are counted, proposal expectations and the program's AI-use policy, every line with its official source link and the date checked. Others can add programs by pull request.

**Attribution is a personal setting.** The public default shows the project's AI policy and lets each user choose (`attribution: ask`). An overlay can set `attribution: none`.

A leak check (`scripts/leak-check.sh`) runs before every push and in CI. It fails on `*.local.md` files, secret patterns, and any term from a private terms list kept in the overlay.

## 6. How a task runs

### 6.1 Lifecycle

```
queued → preparing → working ⇄ grading → ready for approval → acting → watching → done
                          ↘ needs you (stuck, limit reached, unclear) ↗        ↓ new review or CI failure
                                                                    follow-up round (back to working)
         any state → paused / cancelled / failed
```

1. **Queued.** Tasks wait for a free slot. The owner sets how many run at once (default 2).
2. **Preparing.** Surrogent creates an isolated git worktree and branch for the task (never touching the owner's checkout), loads or builds the workspace profile, gathers the rules and lessons that apply, and writes the checklist.
3. **Working.** The worker agent does the task in the worktree.
4. **Grading.** A separate grader agent scores the result against the checklist and runs the objective checks.
5. Back to working with only the failed items, until the stop rules (6.3) end the loop.
6. **Ready for approval.** Each outward action the work needs becomes an approval card. Work that needs no outward action (for example a local refactor) ends here with a summary.
7. **Acting.** Approved actions are carried out by Surrogent (not by the agent; see 7.1).
8. **Watching** (only when the task opened or updated a PR). Surrogent checks the PR every 15 minutes while the laptop is on (polling, since a laptop can't receive webhooks). When a maintainer leaves review comments or requests changes, or CI fails, it starts a follow-up round in the same worktree. The new review comments and CI logs become checklist items, and the fix and any reply go to the inbox as approval cards like any other action. Watching ends when the PR is merged or closed, or when the owner stops it.
9. **Done.** Summary, score history, cost and links are stored. The worktree is kept until the owner archives the task.

### 6.2 The checklist (definition of 10/10)

Written in the preparing step, before any work, by a short planning call. It combines:
- the task's own acceptance criteria, stated concretely
- objective gates: the project's tests pass, lint and type checks pass, the build succeeds (whichever the profile says exist)
- the project's rules from the profile (commit style, PR template filled, docs or changelog entries when the project requires them, tests added for behaviour changes)
- the owner's global rules (including the attribution setting)
- the default rule pack: the universal rules and personal preferences in `docs/review-playbook.md` (79 rules, each with how the grader checks it), distilled from the owner's past work. Organisation-specific rules live in the owner's private overlay and never ship with the app
- lessons that apply to this workspace and task type

Each item is pass or fail and has a weight. The score is the weighted share of passed items, scaled to 10. **An item marked as a gate must pass for the score to reach 10**; failing a gate caps the score at 6. The checklist is shown on the task page and the owner can edit it before or during the run.

### 6.3 Fewer rounds: the stop rules

The loop ends when the first of these happens:
- the score is 10 and every gate passes → ready for approval
- the score did not go up for 2 rounds in a row → needs you, with the grader's notes
- the round limit is reached (default 5) → needs you
- a spending limit the owner set is reached → needs you

What keeps rounds low:
- The checklist exists before work, so the worker aims at the real target from round 1.
- The worker runs the objective checks itself before handing over, so the grader rarely finds failing tests.
- Each new round receives only the failed items and the grader's reasons, not a vague "improve it".
- The grader is a separate agent with fresh context, so it does not go easy on work it wrote.
- Lessons from earlier tasks are part of the checklist.

### 6.4 The grader

- Separate Agent SDK session, read-only tools (read, search, run the project's checks), no edit tools.
- Input: the checklist, the diff, the task description and the profile. Not the worker's reasoning.
- Output, as structured data: score, per-item pass or fail with a reason and evidence (file and line, command output), and the shortest list of fixes that would raise the score.
- Runs the objective gates itself; it does not trust the worker's claims.
- **A second, independent reviewer** checks every result the first grader scored 10: a different model or angle (by default it reviews as the project's maintainer would, from the diff and the project profile only), never shown the first grader's notes. Both must pass. Its model and effort are settings like every other role.
- **Clean-checkout verification:** before handing over, Surrogent re-runs every objective check in a fresh clone of the committed branch, so nothing passes only because of local leftovers.

### 6.5 Steering a running task

The owner can pause, resume, stop, or send the agent a message at any time. A message is delivered into the running session (Agent SDK streaming input). A pause interrupts the session and saves its id, so resuming continues the same session.

### 6.6 Memory and lessons

- Every approval outcome is recorded: approved as-is, approved after edits (with the diff of the owner's edits), declined (with the owner's reason, asked in one optional line), and chat messages.
- After each task, a short summarising call turns these into lessons: a plain sentence, its scope (global, organisation, workspace, task type) and the evidence it came from.
- The owner can read, edit, pin or delete lessons on the Rules & memory screen.
- Lessons that apply are included when writing a checklist (6.2).

### 6.7 Discovery tasks

A discovery task (for example "every morning, find good-first issues in these repositories") ranks what it finds with reasons, then **starts fix tasks itself** for the best matches, as the owner chose. Limits:
- It starts at most N tasks per run (default 2, changeable), and, if the owner has set a daily spending limit, only while that limit has room.
- It skips issues that are assigned, claimed in comments, or have an open linked PR.
- Claiming an issue (commenting "I'd like to work on this") is an outward action and goes through approval like any other. The fix task can work before the claim is approved, but nothing is pushed until it is.
- "Start task" is itself an action type on the autonomy dial, set to Autopilot for discovery tasks by default; the owner can lower it to Ask me.

### 6.8 Keeping the grader honest (calibration)

A 10/10 is only worth something if the grader's 10s turn out right. Surrogent checks this continuously:
- Every scored result is later matched with what actually happened: approved without edits, approved after edits, declined, CI result after push, review outcome and whether the PR was merged.
- **Calibration rate:** the share of results the grader scored 10 that the owner approved without edits and that passed CI. Shown on the Usage screen per task type and workspace.
- When a 10 is later edited, declined or fails CI, Surrogent records the miss: the item the grader should have caught. A lesson-writing call turns recurring misses into new checklist items or grader instructions for that scope, so the same miss is not repeated.
- A small **grader test set** is kept in the repository (`packages/engine/grader-evals`): past results with known outcomes. Any change to grader prompts or the default grader model must be run against it, and must not lower the calibration rate.
- If the calibration rate for a scope drops below 80 percent over the last 20 results, the grader for that scope moves up one effort level and the owner is told.

### 6.9 Measuring success

Shown on the Usage screen, per task type, workspace and model, over time:
- first-time-right rate: approvals accepted without edits
- average rounds to reach 10, and the share stopped without reaching 10
- grader calibration rate (6.8)
- cost and time per finished task
- PR outcomes: merged, changes requested, closed
- discovery hit rate: started tasks that ended in an approved result

These numbers are how the owner and the builder judge whether a change to prompts, models or rules made Surrogent better.

## 7. Approvals and autonomy

### 7.1 Why the agent cannot act on its own

The agent never holds the credentials for outward actions. Surrogent keeps the owner's GitHub token (and later other service tokens) and removes them from the agent's environment. The agent can read the web and public APIs, but to push, open a PR or post a comment it must call Surrogent's own tools, provided as an in-process MCP server:

- `propose_push`, `propose_pull_request`, `propose_comment`, `propose_review`, `propose_issue` (plugins add more)

GitHub specifics:
- The owner connects GitHub once with GitHub's device sign-in (OAuth device flow); the token goes to secure storage. Reusing an existing `gh` login is offered as an alternative.
- Pushes go over HTTPS with that token, carried out by Surrogent, never by the agent.
- For a repository the owner cannot write to, approving the push also creates or reuses the owner's fork and pushes there; the card says so. The PR then targets the upstream repository.

Each call creates an approval card instead of acting.

This must be a real barrier, not a best effort, because acting without approval is an anti-goal. So the agent process runs sandboxed (the Agent SDK `sandbox` option where the platform supports it, plus Surrogent's own process setup):
- file access denied by default: the agent may read and write only the task's worktree, its run folder, temp folders and the toolchain caches it needs, listed explicitly. A temp home folder is not a boundary on its own; stage 0 showed that any process can still read the real `~/.ssh`, `~/.config/gh` and keychain files by absolute path. Stage 0's checks sandbox (`run-checks.sh`) started as the opposite, a denylist of known credential paths and agent sockets, and every missing entry was a hole (symlinked keys, renamed parent folders, app agent sockets, sockets moved out of their folder, Docker-type daemons that can mount the home, a git dir redirected to a copy with a planted `core.fsmonitor`, startup files and bin folders a check could write). Its writes are now denied by default (worktree, temp and listed caches only, never the git dir); its reads are still a denylist. The app must not repeat that model for reads either
- other processes hidden: on macOS any same-user process can read the full environment and arguments of other non-Apple processes (sysctl `KERN_PROCARGS2`), the agent included, and no `sandbox-exec` rule blocks it. So no credential may sit in any process environment or command line: keys stay in the Keychain (or the OS secret store) and are handed to the one process that needs them. On Linux the agent runs in its own pid namespace
- no SSH agent, gpg agent, app agent or container daemon socket, `GIT_TERMINAL_PROMPT=0`, credential helpers disabled in the worktree's git config
- network isolation, which stage 0 does not have at all: outbound requests other than GET/HEAD to code hosts and messaging services are blocked; read-only web access stays open. Checks run with no network after dependency installation where the project allows it
- user-level MCP servers from the owner's Claude Code setup are off by default; the owner can enable each one, and each enabled server's tools are classed read or write, with write tools routed through approval like the propose tools
- a pre-tool-use hook additionally blocks shell commands that would act outward (for example `git push`, `gh pr create`, `gh api -X POST`), returning a message telling the agent to use the propose tools

Where a platform cannot sandbox one of these, Surrogent shows that in Settings and treats every task there as if every write action were set to Ask me.

### 7.2 The approval card

Shows: the task, the action and its target, the final score and per-item results, tests and checks, the diff or text, the cost so far, why the score is not 10 if it isn't, and the repository's AI-contribution policy in one line when one exists.

Buttons:
- **Approve:** Surrogent carries out the action with the owner's credentials and identity.
- **Edit:** the owner edits the text (PR title and body, comment, commit message) or the code (opens the diff in an editor view), then approves. The edit is recorded for lessons.
- **Decline:** with an optional one-line reason. The task goes to "needs you" or ends, as the owner chooses.
- **Chat:** opens the task's conversation to steer the agent; the card stays open.

### 7.3 Autonomy dial

Per action type and per workspace (with a global default):
- **Ask me**
- **Notify me:** Surrogent acts, then notifies the owner
- **Autopilot:** Surrogent acts and logs it, without a notification

**Defaults are set by evidence, so the owner is involved only by exception:**
- An action type starts at **Autopilot** when the backtest (11.1) and live results show its escape rate (a mistake getting past every automatic layer) below 0.01 percent for that kind of work. Otherwise it starts at Ask me.
- Surrogent keeps a record per action type and workspace. After 20 clean results in a row it raises the level by itself and tells the owner; any escaped mistake (a revert, a failed CI after push, a maintainer pointing out a real defect, an owner edit) drops it back one level automatically.
- The owner is always asked for: the first outward action in a workspace Surrogent has never worked in, irreversible actions (below), and tasks that stopped without reaching 10.

For pull requests, Surrogent first opens them as **drafts** on the owner's fork or branch, waits for the project's CI, and marks them ready only when CI is green. This adds the project's own CI as an automatic layer before anyone else sees the work.

Some actions never go above Ask me unless the owner explicitly unlocks them in settings: force-pushes, deleting branches or repositories, merging PRs, anything outside the task's workspace.

### 7.4 Final checks before any outward action

Run by Surrogent, not the agent, on every action whatever the autonomy level:
- AI attribution, when `attribution: none`: trailers, "generated with", tool names (configurable list), checked in commit messages, PR text, comments
- no secrets: tokens, keys and `.env` contents in the diff or text
- the target matches the task's workspace and branch
- no spending limit the owner set is exceeded

A failed check blocks the action and shows why.

## 8. Architecture

### 8.1 Principles

- **The interface always talks to a local server**, over HTTP and WebSocket, even inside the desktop window. So the phone and the desktop run the same interface code against the same API.
- **The core has no Electron and no UI code.** It can run headless and be tested without a window.
- **Everything that varies is a plugin** behind a typed contract: task types, actions, connections, tools, scorers, notifiers.
- **One event log** is the source of truth for what happened: tasks, rounds, scores, tool calls, approvals, actions. The interface renders from it; history and audit come for free.
- **Typed boundaries everywhere** (TypeScript, with runtime validation at the API and plugin edges).

### 8.2 Repository layout

A pnpm workspace monorepo, TypeScript throughout.

```
surrogent/
  apps/
    desktop/        Electron shell: window, tray, keep-awake, secure storage, auto-update; starts the server
    web/            The React interface (desktop window and phone), an installable web app
  packages/
    core/           Domain model, task state machine, event log, scheduler, spending tracking and optional limits. No I/O frameworks.
    engine/         Runs tasks: Agent SDK adapter, worker and grader sessions, checklist builder, stop rules
    plugin-api/     Plugin contracts and helpers, versioned
    store/          SQLite storage and migrations behind interfaces defined in core
    server/         Local HTTP + WebSocket API, pairing and auth, web push
    ui/             Design system and shared React components (used by apps/web and plugin UIs)
    rules-default/  The default rule pack built from docs/review-playbook.md, used by the planner and grader
    testing/        Fakes: a scripted agent adapter (no tokens spent), fake clock, fake plugins
  plugins/
    git/            Worktrees, branches, commits with the owner's identity
    github/         Profile sources, propose/act for push, PR, comment, review, issue; issue search
    notify-desktop/ Native notifications
    notify-push/    Web push to paired phones
  docs/
```

Dependency direction: `apps → server → engine → core ← store`, plugins depend only on `plugin-api` (and `core` types). `ui` depends on nothing but React and the API types.

### 8.3 Plugin contracts

A plugin is an npm package exporting a manifest and any of these:
- **TaskType**: name, input form schema, how to prepare (extra checklist items, profile needs), default autonomy
- **ActionType**: schema of the proposal, how to render it on the card, how to carry it out, how to undo it if possible
- **Connection**: a service account (GitHub, later GitLab, email…), its credential fields and a health check
- **Tool**: extra tools offered to the agent (as MCP tools)
- **ProfileSource**: where to find project rules for a kind of workspace
- **Scorer**: extra objective checks the grader runs
- **Notifier**: a way to reach the owner
- **UI panels**: optional React components using `packages/ui`

Built-in plugins use the same contracts as third-party ones. Plugins are versioned against `plugin-api`'s major version.

### 8.4 Agent SDK adapter

`engine` wraps the Agent SDK behind an `AgentAdapter` interface (start session, stream events, send message, interrupt, resume, cost so far). The real adapter uses `query()` in streaming input mode with:
- `cwd` set to the task's worktree
- `systemPrompt` as the Claude Code preset with Surrogent's rules appended
- `settingSources` chosen in settings: the owner may opt in to their user-level Claude Code setup (skills, `CLAUDE.md`) and the workspace's project settings
- `mcpServers` including Surrogent's in-process server (propose tools and plugin tools)
- `hooks` for the outward-action guard and for the event log
- `env` built from the owner's environment minus service tokens, plus `ANTHROPIC_API_KEY`
- `model` and `effort` from the task's settings for that role (switchable mid-run with the SDK's `setModel`), `maxTurns`, and `maxBudgetUsd` only when the owner set a task limit

The scripted fake adapter in `packages/testing` replays recorded event streams, so most tests spend no tokens.

### 8.5 Storage

SQLite in the app data folder: tasks, runs, rounds, checklist items, scores, approvals, actions, lessons, rules, schedules, workspaces, profiles, usage, and the append-only event log. Large artefacts (diffs, logs) are files next to the database, referenced by path. Secrets are not stored in SQLite; they go to secure storage.

### 8.6 Phone access

- The server listens on localhost always, and on the owner's private network address when phone access is on.
- Phone access requires Tailscale in the first versions: an installable web app and web push need HTTPS, and Tailscale provides a real certificate for the laptop's private name (`tailscale serve` with HTTPS). Other private networks are not supported until there is a separate certificate plan.
- Pairing: the desktop shows a QR code with the address and a one-time code; the phone exchanges it for a long-lived device token. Devices can be revoked in settings.
- The phone installs the web app to its home screen. Notifications use standard web push (iOS needs the app added to the home screen, iOS 16.4 or later).
- Setup guide for Tailscale is built into Settings, with a check that the phone can reach the laptop.

## 9. The interface

Modern, calm and fast: light and dark mode following the system, keyboard shortcuts, a command palette (Ctrl/Cmd+K), live updates without refresh. On phones the sidebar becomes a bottom tab bar.

**3D, where it carries meaning.** Used in a few places where depth shows something, never as decoration and never in charts of numbers (3D distorts values):
- **Score tower** on the task page and approval card: each round is a layer whose height is its score, rising toward a glass "10" cap, so the owner sees at a glance how the work climbed and where it stopped.
- **Live work view** on Home: running tasks as softly lit objects on a shared surface, each pulsing while its agent acts and lifting when it needs the owner. Clicking one opens the task.
- **Brand mark and empty states:** a small 3D Surrogent mark that reacts subtly to activity (idle, working, waiting for you).

Rules for 3D: built with three.js through React Three Fiber, loaded only when shown; respects the system's reduce-motion setting; falls back to a flat version on phones with low power or when the GPU is weak; never blocks input or slows the timeline. Everything 3D also has a plain, accessible equivalent (text and a 2D chart) for screen readers.

Screens
- **Home:** what is running, what waits for the owner, today's spend (and the daily limit, if one is set), recent results.
- **Inbox:** approval cards, newest first; approve, edit, decline or chat inline. Badge count on the tray icon and the phone app.
- **Task page:** a live timeline (files read, commands run, edits made, in plain language with details on demand), rounds with scores and what changed between them, the checklist with pass or fail per item, a diff viewer, the conversation with the agent, and pause, stop and message controls.
- **New task:** one text box for the request, a workspace picker (local folder or repository URL, which is cloned), task type, and optional models and effort per role, spending limit and autonomy. Templates for common tasks.
- **Schedules:** recurring tasks with next run times, and the PRs being watched.
- **Workspaces:** each repository and its profile, rules and autonomy levels.
- **Rules & memory:** global rules, per-organisation and per-workspace rules, and lessons, all editable.
- **Usage:** spend by day, task, role and model; optional spending limits.
- **Activity:** the full log of everything Surrogent did, filterable.
- **Settings:** API key, model and effort per role (from the live model list), concurrency, optional spending limits, autonomy defaults, Claude Code setup opt-ins, connections (GitHub), phone pairing, notifications, keep-awake, updates.

```
Desktop                                              Phone
┌ Surrogent ─────────────────────────────────────┐   ┌──────────────────────┐
│ ● 2 running   ◐ 1 waiting    $1.84 / $10 today  │   │ Inbox (1)            │
├────────────┬───────────────────────────────────┤   │ ┌──────────────────┐ │
│ Home       │ example-org/repo · Task   9/10   │   │ │ PR draft  9/10   │ │
│ Inbox  1   │ Round 3 of 5 · $0.62               │   │ │ tests ✓ lint ✓   │ │
│ Tasks      │ ✓ tests pass  ✓ PR template        │   │ │ AI policy: ...   │ │
│ Schedules  │ ✗ release note missing (-1)        │   │ │ [Approve] [Edit] │ │
│ Workspaces │ ▸ writing docs/releases/6.1.txt…   │   │ └──────────────────┘ │
│ Rules      │                                    │   │                      │
│ Usage      │ [Pause] [Stop] [Message the agent] │   ├──────────────────────┤
│ Settings   │                                    │   │ Home Inbox Tasks  ⋯  │
└────────────┴───────────────────────────────────┘   └──────────────────────┘
```

## 10. Safety, failures and recovery

- **Isolation:** each task works in its own worktree and branch; the owner's checkout is never modified. Commands that touch paths outside the worktree (for example `rm -rf` on other paths) are blocked by the pre-tool-use hook.
- **Spend alerts:** independent of limits, the owner can set alert amounts per day (default: notify at $20, $50 and $100 per day, changeable or off). Alerts notify on desktop and phone and never stop work.
- **Spending:** every call is counted and shown (planner, worker, grader, profile building, lesson summaries). There is no limit unless the owner sets one. If the owner sets a per-task or per-day limit, the daily one is shared by all running tasks: before each agent turn, Surrogent reserves an estimate for that turn and refuses to start it if the reserve would cross a limit. The exact cost of a turn is only known after it, so one turn can overshoot by its own cost; the reserve keeps that small, and the overshoot is shown. Reaching a limit pauses the task as "needs you".
- **Kill switch:** one button in the tray and app stops every running task.
- **Crash or restart:** task state and session ids are in the database; on start, Surrogent marks interrupted tasks as paused and offers to resume them.
- **Sleep:** on wake, paused-by-sleep tasks resume automatically.
- **API errors:** the SDK's retries first; rate limits back off and show the wait on the task page; repeated failures move the task to "needs you".
- **Undo:** where an action supports it (close a PR, delete a comment, revert a pushed commit on the task's branch), the activity entry has an undo button.

## 11. Testing and release

### 11.1 Backtest: measuring success before trusting it

A harness that replays history to measure Surrogent on work with known right answers:
1. Pick merged PRs from the owner's repositories and from target open-source projects, each linked to an issue.
2. Check out the commit before the fix; give Surrogent only the issue text and the profiles.
3. Run the full task offline: no network writes, no outward actions (all proposals are captured, not sent).
4. Judge with the real fix's tests, which Surrogent never sees, and compare with the merged diff.

It reports, per kind of work, profile and model: solve rate, first-time-right rate, rounds and cost, grader calibration (were its 10s right?), and the **catch rate of every layer** (tests, reviewer 1, reviewer 2, clean checkout, CI, final checks), from which the escape rate is computed. Proving 99.99 percent directly would need about 30,000 clean trials, so the escape rate is the product of measured per-layer miss rates, with layers checked for independence. Prompts, rules, profiles and models are tuned against the backtest, and any change must not lower its results. The first run uses about 50 tasks; cost per task is measured on the first 10 before running the rest.

### 11.2 Other tests


- Unit tests for `core` (state machine, stop rules, scoring, autonomy rules) with no I/O.
- Contract tests every plugin must pass, in `plugin-api`.
- Engine tests with the scripted agent adapter: full task runs, rounds, approvals, crash recovery, with zero token spend.
- A small set of real-API smoke tests, run manually or on demand, with a tiny budget.
- Interface tests with Playwright against the web app and a fake server.
- CI on GitHub Actions for macOS, Windows and Linux; installers built with electron-builder (DMG, NSIS installer, AppImage and deb). Unsigned builds, with install notes (no Apple Developer ID). Windows and Linux auto-update from GitHub Releases. Auto-update on macOS needs a signed app, so on macOS Surrogent checks GitHub Releases and shows "a new version is available" with a download link instead.

## 12. Delivery in stages

1. **Foundation:** monorepo, core, store, server, Electron shell, design system, API key setup, a local-folder task type, live timeline, worker and grader loop with checklist and stop rules, spend tracking, model and effort settings per role. Usable on the desktop for local tasks.
2. **GitHub work:** git and GitHub plugins, workspace profiles, propose tools, approval inbox with edit, final checks, outward-action guard. Reviewing PRs and opening PRs the project's way.
3. **Phone:** pairing, private-network setup guide, installable web app, web push.
4. **Getting better over time:** lessons and memory, autonomy dial with suggestions, schedules, discovery tasks, PR watching and follow-ups, usage screen, undo.
5. **Opening up:** third-party plugin loading and documentation for writing plugins.

Each stage ends with a working app the owner can use.

**Risks are tested first.** Stage 1 begins with three short throwaway prototypes, before any product code, each with a clear pass or fail:
1. The Agent SDK running inside a packaged (installed, not development-mode) Electron app on macOS, Windows and Linux, with an API key, streaming events and an interrupt. Built on CI for all three.
2. The agent sandbox (7.1) on each operating system: the agent must fail to push, read `~/.ssh`, use the `gh` login or post through `curl`, while still reading and editing the worktree and running tests.
3. A grader round trip: worker and grader on a small real task, measuring rounds, cost and whether the score matches a human judgement.

If a prototype fails, the design is revisited for that part before building on it (for example, a weaker sandbox on one operating system means every write action there is fixed at Ask me, as 7.1 already says).

## 13. Decided vs left to the builder

Decided with the owner
- Be in the loop as little as possible: autonomy by evidence, owner involved by exception.
- Profiles per employer, program and project, layered.
- A backtest on historical merged PRs measures success before autonomy is trusted.
- Build order: the brain as a Claude Code skill first, then the app, which loads the same skill and profiles.
- Two repositories: a public `surrogent` (MIT) anyone can use, and a private overlay with employer profiles, preferences, lessons and results. Restore is one clone plus `install.sh`.
- Program profiles for GSoC, C4GT, ESoC, SoB, Outreachy, LFX Mentorship, Season of Docs, GSSoC, MLH Fellowship and Hacktoberfest ship in the public repository.
- Runs on the laptop; Electron; works on macOS, Windows, Linux and phones.
- Anthropic API key, never a Claude account login.
- Human approval for outward actions, an autonomy dial to relax it over time.
- Scoring out of 10 with the aim of fewer rounds.
- After a PR is opened, Surrogent follows up on review comments and CI failures by itself and brings fixes for approval.
- Scheduled discovery tasks start fix tasks by themselves.
- No spending limit by default; limits are optional.
- Models and effort are chosen per role from the live model list, never hard-coded.
- Attribution is a setting (`ask` or `none`); the AI-contribution policy is shown to the owner only.
- The name Surrogent.
- Extensible, maintainable, reusable architecture.

My calls (the owner can change these)
- First-run default for every role: the newest Opus model from the Models API, at high effort.
- Tailscale as the recommended way to reach the laptop from a phone.
- Defaults, all changeable in Settings: 2 tasks at once, 5 rounds, stop after 2 rounds without improvement, 20 clean results before raising autonomy one level automatically; any escaped mistake lowers it one level.
- Gate failures cap the score at 6.
- The agent runs sandboxed so approval is a real barrier (7.1); user-level MCP servers are off until enabled.
- GitHub device sign-in; HTTPS pushes by Surrogent; automatic fork for repositories the owner can't write to, shown on the push card.
- Tailscale required for phone access in the first versions.
- When a limit is set, money is reserved before each turn; at most one turn can overshoot, and it is shown.
- macOS updates are "new version available" notices, because builds are unsigned.
- PR watching every 15 minutes; discovery tasks start at most 2 tasks per run.
- Spend alerts at $20, $50 and $100 per day by default (never stop work).
- Grader calibration target 80 percent; below it, grader effort goes up one level.
- Three risk prototypes before product code in stage 1.
- The stages in section 12.
- pnpm monorepo, React, SQLite.
- The review playbook ships as the default rule pack; employer-specific rules stay in the private overlay.
- The task "brain" (rules, checklist, grader, stop rules) is first built as a Claude Code skill and later loaded by Surrogent unchanged.

Left to the builder
- Exact libraries for the API layer, state management, styling and the diff viewer.
- The visual design within the principles in section 9.
- Prompt wording for the planner, worker, grader and lesson summariser.
- The exact outward-command patterns the guard blocks, starting from section 7.1.
