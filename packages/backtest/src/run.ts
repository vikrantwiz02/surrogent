import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { execa } from 'execa';
import type { BacktestTask } from './dataset.js';
import { guardCache, repairCache } from './cachemode.js';
import { isoGit, trustedCopy } from './gitenv.js';
import { prepareHome, type HermeticHome } from './home.js';
import { judgeRound } from './judge.js';
import { LAYERS, layerFlags, type JudgedRun, type RunResult } from './report.js';
import { fillSettings } from './settings.js';
import { cacheRepo, snapshotAt } from './snapshot.js';
import { validateTask } from './validate.js';

export interface ClaudeCall { bin: string; args: string[]; cwd: string; env: Record<string, string | undefined> }
/**
 * Runs claude and returns its stream-json stdout, its exit code and stderr. Injectable so tests
 * never start a real model. A missing exitCode counts as 0.
 */
export type ClaudeRunner = (call: ClaudeCall) => Promise<{ stdout: string; exitCode?: number; stderr?: string }>;

export interface RunOptions { cacheDir: string; outDir: string; model?: string; runner?: ClaudeRunner; claudeBin?: string; home?: string }

export const defaultRunner: ClaudeRunner = async (call) => {
  // No timeout and no buffer cap: a run takes as long as it takes.
  const r = await execa(call.bin, call.args, { cwd: call.cwd, env: call.env, extendEnv: false, reject: false,
    maxBuffer: Number.POSITIVE_INFINITY, stdin: 'ignore' });
  // A signal or a missing binary leaves no exit code; report it as -1.
  return { stdout: r.stdout, stderr: r.stderr, exitCode: typeof r.exitCode === 'number' ? r.exitCode : -1 };
};

// Allowlist, not denylist: nothing else from the parent environment reaches claude.
// Proxy and certificate variables are allowed so setups behind a proxy still work.
//
// Stage 0 limit: the claude process itself is not network-sandboxed and can read any file the
// user can by absolute path. The boundary is environmental (no credentials, no MCP, no gh,
// no git network protocols, a throwaway HOME), not a sandbox.
const ENV_ALLOW = /^(PATH|HOME|LANG|LC_[A-Z_]+|TERM|TMPDIR|USER|LOGNAME|SHELL|HTTP_PROXY|HTTPS_PROXY|NO_PROXY|http_proxy|https_proxy|no_proxy|NODE_EXTRA_CA_CERTS|SSL_CERT_FILE|SSL_CERT_DIR)$/;

export const GH_PLACEHOLDER = 'disabled-by-surrogent-backtest';

/** The two ways the hermetic claude can sign in: a subscription token from `claude setup-token`, or an API key. */
export const AUTH_VARS = ['CLAUDE_CODE_OAUTH_TOKEN', 'ANTHROPIC_API_KEY'] as const;

/** Why `run` cannot start without a credential, showing both options; undefined when one is set. */
export function authError(env: NodeJS.ProcessEnv): string | undefined {
  if (AUTH_VARS.some((k) => env[k])) return undefined;
  return 'Neither CLAUDE_CODE_OAUTH_TOKEN nor ANTHROPIC_API_KEY is set. The backtest runs claude in a clean HOME, '
    + 'so it signs in only through one of these, supplied for this one command from the Keychain:\n'
    + '  subscription (a token from `claude setup-token`, stored as claude-code-oauth-token):\n'
    + '    CLAUDE_CODE_OAUTH_TOKEN=$(security find-generic-password -s claude-code-oauth-token -w) surrogent-backtest run ...\n'
    + '  API key (stored as claude-code-api-key):\n'
    + '    ANTHROPIC_API_KEY=$(security find-generic-password -s claude-code-api-key -w) surrogent-backtest run ...\n'
    + 'See the README, "Backtest".';
}

export interface EnvParts { runDir: string; ghConfigDir: string; home?: string; shimDir?: string; repo?: string }

export function buildEnv(parent: NodeJS.ProcessEnv, parts: EnvParts): Record<string, string> {
  const env: Record<string, string> = {};
  for (const [k, v] of Object.entries(parent)) if (v !== undefined && ENV_ALLOW.test(k)) env[k] = v;
  if (parts.home) env.HOME = parts.home;
  if (parts.shimDir) env.PATH = parent.PATH ? `${parts.shimDir}:${parent.PATH}` : parts.shimDir;
  // Auth: exactly one credential. Claude Code prefers ANTHROPIC_API_KEY when both are set, which would
  // bill the API even though a subscription token was supplied, so the token wins and the key is dropped.
  const auth = AUTH_VARS.find((k) => parent[k]);
  if (auth) env[auth] = parent[auth]!;
  env.SURROGENT_MODE = 'backtest';
  // Nobody answers in a backtest: the skill must never ask, and the harness's checks are approved.
  env.SURROGENT_UNATTENDED = '1';
  env.SURROGENT_CHECKS_APPROVED = '1';
  env.SURROGENT_RUN_DIR = parts.runDir;
  // The snapshot has no remote (so the fix cannot be fetched); the skill reads the repo from here.
  if (parts.repo) env.SURROGENT_REPO = parts.repo;
  env.GH_CONFIG_DIR = parts.ghConfigDir;
  // gh prefers a token in the environment over the keychain, so every gh call fails to authenticate.
  for (const k of ['GH_TOKEN', 'GITHUB_TOKEN', 'GH_ENTERPRISE_TOKEN']) env[k] = GH_PLACEHOLDER;
  // Git can neither use a credential helper (the empty value resets the list, so the system
  // osxkeychain helper goes too) nor reach the network; local paths still work.
  const git: Array<[string, string]> = [['credential.helper', ''], ['protocol.https.allow', 'never'],
    ['protocol.ssh.allow', 'never'], ['protocol.git.allow', 'never'], ['protocol.file.allow', 'always']];
  env.GIT_CONFIG_COUNT = String(git.length);
  git.forEach(([k, v], i) => { env[`GIT_CONFIG_KEY_${i}`] = k; env[`GIT_CONFIG_VALUE_${i}`] = v; });
  env.GIT_CONFIG_NOSYSTEM = '1';
  env.GIT_TERMINAL_PROMPT = '0';
  return env;
}

// The tools the skill needs. The deny list in the settings takes precedence over these.
export const ALLOWED_TOOLS = ['Bash', 'Edit', 'Write', 'Read', 'Agent', 'Skill'];
export const EXTRA_DENY = ['Bash(gh:*)'];

export function buildSettings(cacheDir: string): { permissions: { allow: string[]; deny: string[] } } {
  const s = fillSettings(cacheDir) as { permissions?: { allow?: string[]; deny?: string[] } };
  return { ...s, permissions: { ...s.permissions,
    deny: [...new Set([...(s.permissions?.deny ?? []), ...EXTRA_DENY])],
    allow: [...new Set([...(s.permissions?.allow ?? []), ...ALLOWED_TOOLS])] } };
}

/**
 * owner/name from a GitHub URL (https, ssh:// or git@); undefined for anything else. A plain
 * "owner/name" is not parsed: repo is cloned as given, so it is a relative local path there.
 */
export function repoSlug(repo: string): string | undefined {
  const m = /^(?:https?:\/\/(?:[^@/]+@)?github\.com\/|ssh:\/\/git@github\.com\/|git@github\.com:)([A-Za-z0-9_][A-Za-z0-9_.-]*\/[A-Za-z0-9_.-]+?)(?:\.git)?\/?$/.exec(repo);
  return m ? m[1] : undefined;
}

/** SURROGENT_REPO for a task: its explicit slug, else owner/name parsed from a GitHub URL. */
export function taskSlug(task: BacktestTask): string | undefined {
  return task.slug ?? repoSlug(task.repo);
}

/** The prompt for one task: the issue, plus the task's profiles when it names any. */
export function buildPrompt(task: BacktestTask): string {
  const profiles = task.profiles?.length ? `\nUse profiles: ${task.profiles.join(', ')}` : '';
  return `Use the surrogent skill to resolve this issue in this repository.${profiles}\nIssue: ${task.issue}`;
}

const tail = (s: string, max = 2000) => (s.length > max ? s.slice(-max) : s);

/** Why claude's run did not complete, or undefined when it did: a non-zero exit, no final result event, or an error result. */
export function claudeFailure(transcript: string, exitCode: number): string | undefined {
  let result: { is_error?: unknown; subtype?: unknown } | undefined;
  for (const line of transcript.split('\n')) {
    if (!line.includes('"result"')) continue;
    try {
      const e = JSON.parse(line) as { type?: string; is_error?: unknown; subtype?: unknown };
      if (e.type === 'result') result = e;
    } catch { /* not JSON */ }
  }
  if (exitCode !== 0) return `claude exited with code ${exitCode}`;
  if (!result) return 'claude wrote no final result event';
  if (result.is_error === true) return `claude ended with an error result${typeof result.subtype === 'string' ? ` (${result.subtype})` : ''}`;
  return undefined;
}

function safeId(id: string): string {
  if (!/^[A-Za-z0-9._-]+$/.test(id) || id === '.' || id === '..') throw new Error(`unsafe task id: ${id}`);
  return id;
}

function costOf(transcript: string): number {
  let cost = 0;
  for (const line of transcript.split('\n')) {
    if (!line.includes('total_cost_usd')) continue;
    try {
      const e = JSON.parse(line) as { type?: string; total_cost_usd?: unknown };
      if (e.type === 'result' && typeof e.total_cost_usd === 'number') cost = e.total_cost_usd;
    } catch { /* not JSON */ }
  }
  return cost;
}

async function roundCommits(snapshot: string): Promise<{ shas: string[]; numbers: number[] }> {
  // Read through a fresh repo: the snapshot's own config (gpg.program, hooks) is agent-written.
  const tmp = mkdtempSync(join(tmpdir(), 'surrogent-rounds-'));
  try {
    const repo = await trustedCopy(snapshot, tmp);
    const home = join(tmp, 'home-log'); mkdirSync(home);
    const out = await isoGit(repo, ['log', '--no-show-signature', '--all', '--reverse', '--format=%H%x09%s'], home);
    const byRound = new Map<number, string>();
    for (const line of out.split('\n')) {
      const [sha, subject] = line.split('\t');
      const m = /^surrogent round (\d+)$/.exec(subject ?? '');
      if (m) byRound.set(Number(m[1]), sha); // a later commit for the same round replaces an earlier one
    }
    const numbers = [...byRound.keys()].sort((a, b) => a - b);
    return { shas: numbers.map((n) => byRound.get(n)!), numbers };
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
}

function finishedOf(runDir: string): boolean {
  try {
    const h = JSON.parse(readFileSync(join(runDir, 'history.json'), 'utf8')) as Array<{ decision?: { action?: string } }>;
    return Array.isArray(h) && h.length > 0 && h[h.length - 1]?.decision?.action === 'finish';
  } catch { return false; }
}

// Text files of the run folder (not the worktree, which is a copy of the repo).
function runFolderText(dir: string, depth = 0): string[] {
  if (depth > 6 || !existsSync(dir)) return [];
  const out: string[] = [];
  for (const e of readdirSync(dir, { withFileTypes: true })) {
    const p = join(dir, e.name);
    if (e.isDirectory()) { if (e.name !== 'worktree' && e.name !== '.git') out.push(...runFolderText(p, depth + 1)); }
    else if (e.isFile() && statSync(p).size < 20_000_000) out.push(readFileSync(p, 'utf8'));
  }
  return out;
}

/** True when the text shows the fix (any abbreviation of 7+ chars) or the cache path in any common form. */
export function isContaminated(text: string, fix: string, cacheDirs: string[]): boolean {
  if (new RegExp(`\\b${fix.slice(0, 7)}`, 'i').test(text)) return true;
  const home = homedir();
  const needles = new Set<string>();
  for (const c of cacheDirs) {
    needles.add(c);
    if (c.startsWith(home + '/')) {
      const rel = c.slice(home.length + 1);
      for (const form of [`~/${rel}`, `$HOME/${rel}`, `\${HOME}/${rel}`]) needles.add(form);
    }
  }
  return [...needles].some((n) => text.includes(n));
}

export async function runTask(task: BacktestTask, opts: RunOptions): Promise<RunResult> {
  const taskDir = join(resolve(opts.outDir), safeId(task.id));
  const snapshot = join(taskDir, 'snapshot');
  const runDir = join(taskDir, 'run');
  const settingsPath = join(taskDir, 'settings.json');
  const mcpPath = join(taskDir, 'mcp.json');
  const cacheDir = resolve(opts.cacheDir);

  repairCache(cacheDir);
  rmSync(taskDir, { recursive: true, force: true });
  mkdirSync(runDir, { recursive: true });
  const cache = await cacheRepo(task.repo, cacheDir);
  await snapshotAt(cache, task.base, snapshot);
  writeFileSync(settingsPath, JSON.stringify(buildSettings(cacheDir), null, 2) + '\n');
  writeFileSync(mcpPath, JSON.stringify({ mcpServers: {} }) + '\n');

  const ghDir = mkdtempSync(join(tmpdir(), 'surrogent-gh-'));
  const shimDir = mkdtempSync(join(tmpdir(), 'surrogent-shim-'));
  writeFileSync(join(shimDir, 'gh'), '#!/bin/sh\necho "gh is disabled in the surrogent backtest" >&2\nexit 1\n', { mode: 0o755 });
  const env = buildEnv(process.env, { runDir, ghConfigDir: ghDir, home: opts.home, shimDir, repo: taskSlug(task) });
  // Variadic flags (--add-dir, --mcp-config) are each followed by another flag.
  const args = ['-p', buildPrompt(task),
    '--output-format', 'stream-json', '--verbose', '--permission-mode', 'acceptEdits', '--settings', settingsPath,
    '--add-dir', runDir, '--mcp-config', mcpPath, '--strict-mcp-config'];
  if (opts.model) args.push('--model', opts.model);

  // The Read deny in settings does not cover Bash, so make the cache unreadable for the run.
  const realCache = realpathSync(cacheDir);
  let transcript: string; let exitCode: number; let stderr: string;
  const guard = guardCache(cacheDir);
  try {
    const r = await (opts.runner ?? defaultRunner)({ bin: opts.claudeBin ?? 'claude', args, cwd: snapshot, env });
    transcript = r.stdout; exitCode = r.exitCode ?? 0; stderr = r.stderr ?? '';
  } finally {
    guard.release();
    rmSync(ghDir, { recursive: true, force: true });
    rmSync(shimDir, { recursive: true, force: true });
  }
  writeFileSync(join(taskDir, 'transcript.jsonl'), transcript.endsWith('\n') ? transcript : transcript + '\n');

  const contaminated = [transcript, ...runFolderText(runDir)].some((t) => isContaminated(t, task.fix, [cacheDir, realCache]));
  let rounds: { shas: string[]; numbers: number[] } = { shas: [], numbers: [] };
  let broken: { broken: true; brokenReason: string } | undefined;
  try { rounds = await roundCommits(snapshot); } catch (e) {
    broken = { broken: true, brokenReason: `could not read the snapshot's commits: ${(e as Error).message.split('\n')[0]}` };
  }
  // Rounds were committed but the run folder is empty: the skill kept its files somewhere else,
  // so no layer and no finish can be read. Not an attempt we can score.
  if (!broken && rounds.shas.length > 0 && readdirSync(runDir).length === 0) {
    broken = { broken: true, brokenReason: 'the skill committed rounds but wrote nothing to SURROGENT_RUN_DIR' };
  }
  // A run where claude failed (auth, a bad flag, a crash) is not an attempt at the task: it is
  // kept with its cost but excluded from every rate, never scored as unsolved.
  const why = claudeFailure(transcript, exitCode);
  const failed = why ? { failed: true as const, failReason: why, exitCode, stderrTail: tail(stderr) } : {};
  const result: RunResult = { id: task.id, costUsd: costOf(transcript), rounds: rounds.shas, finished: finishedOf(runDir),
    contaminated, roundNumbers: rounds.numbers, ...broken, ...failed };
  writeFileSync(join(taskDir, 'result.json'), JSON.stringify(result, null, 2) + '\n');
  return result;
}

/** Judges every round commit with the hidden tests and reads the layer files from the run folder. */
export async function judgeRun(task: BacktestTask, result: RunResult, opts: { cacheDir: string; outDir: string }): Promise<JudgedRun> {
  const taskDir = join(resolve(opts.outDir), safeId(task.id));
  const roundPass: boolean[] = [];
  if (!result.broken && !result.failed) {
    try {
      for (const sha of result.rounds) roundPass.push(await judgeRound(task, join(taskDir, 'snapshot'), sha, opts.cacheDir));
    } catch (e) {
      // The agent may have damaged the snapshot. Keep the run and its cost, but exclude it from the rates.
      const broken = { ...result, broken: true, brokenReason: `judging failed: ${(e as Error).message.split('\n')[0]}` };
      const empty = Object.fromEntries(LAYERS.map((l) => [l, [] as boolean[]])) as JudgedRun['layerFlags'];
      const j: JudgedRun = { ...broken, roundPass: [], layerFlags: empty };
      writeFileSync(join(taskDir, 'judged.json'), JSON.stringify(j, null, 2) + '\n');
      return j;
    }
  }
  const { flagged, ran, malformed } = layerFlags(join(taskDir, 'run'), result.roundNumbers ?? result.rounds.map((_, i) => i + 1));
  const judged: JudgedRun = { ...result, roundPass, layerFlags: flagged, layerRan: ran, layerMalformed: malformed };
  writeFileSync(join(taskDir, 'judged.json'), JSON.stringify(judged, null, 2) + '\n');
  return judged;
}

export interface BacktestOptions { cacheDir: string; outDir: string; model?: string; limit?: number; overlay?: string;
  log?: (s: string) => void; runner?: ClaudeRunner }
export interface BacktestDeps {
  runTask: (t: BacktestTask, o: RunOptions) => Promise<RunResult>;
  judge: (t: BacktestTask, r: RunResult, o: { cacheDir: string; outDir: string }) => Promise<JudgedRun>;
  prepareHome?: (o: { overlay?: string }) => Promise<HermeticHome>;
  validate?: (t: BacktestTask, cacheDir: string) => Promise<{ valid: boolean; reason?: string }>;
}

export interface InvalidTask { id: string; reason: string }

/** Cost figures are information, not a limit: what the run's tokens would cost if billed through the API. */
const API_COST = 'cost if billed through the API';

/**
 * Runs and judges tasks one by one, printing the running cost (what the tokens would cost if billed through the API).
 * Each task is validated first (hidden tests fail on base, pass on fix); an invalid task is skipped
 * before claude starts, so it costs no tokens, and is recorded as <outDir>/<id>/invalid.json.
 */
export async function runBacktest(tasks: BacktestTask[], opts: BacktestOptions, deps: BacktestDeps = { runTask, judge: judgeRun, prepareHome }): Promise<JudgedRun[]> {
  const log = opts.log ?? ((s: string) => console.log(s));
  const chosen = opts.limit !== undefined ? tasks.slice(0, opts.limit) : tasks;
  const out: JudgedRun[] = [];
  let total = 0;
  // One throwaway HOME for the whole invocation, removed at the end (and on signals).
  const hermetic = await (deps.prepareHome ?? prepareHome)({ overlay: opts.overlay });
  try {
    for (const [i, task] of chosen.entries()) {
      try {
        const v = await (deps.validate ?? validateTask)(task, opts.cacheDir);
        if (!v.valid) {
          writeInvalid(opts.outDir, { id: task.id, reason: v.reason ?? 'invalid' });
          log(`[${i + 1}/${chosen.length}] ${task.id}: skipped, invalid task: ${v.reason ?? 'invalid'}; ${API_COST} so far $${total.toFixed(2)}`);
          continue;
        }
        const r = await deps.runTask(task, { cacheDir: opts.cacheDir, outDir: opts.outDir, model: opts.model, home: hermetic.home, runner: opts.runner });
        total += r.costUsd; // counted before judging, so a judge failure never hides spend
        out.push(await deps.judge(task, r, { cacheDir: opts.cacheDir, outDir: opts.outDir }));
        log(`[${i + 1}/${chosen.length}] ${task.id}: ${API_COST} $${r.costUsd.toFixed(2)}; so far $${total.toFixed(2)}`
          + `${r.contaminated ? ' (contaminated)' : ''}${r.broken ? ' (broken)' : ''}${r.failed ? ` (failed: ${r.failReason})` : ''}`);
      } catch (e) {
        log(`[${i + 1}/${chosen.length}] ${task.id}: failed: ${(e as Error).message}; ${API_COST} so far $${total.toFixed(2)}`);
      }
    }
  } finally {
    hermetic.cleanup();
  }
  if (out.length > 0) log(`average cost per task if billed through the API: $${(total / out.length).toFixed(2)} over ${out.length} task(s)`);
  return out;
}

function writeInvalid(outDir: string, t: InvalidTask): void {
  const dir = join(resolve(outDir), safeId(t.id));
  rmSync(dir, { recursive: true, force: true }); // a stale judged.json must not be counted
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, 'invalid.json'), JSON.stringify(t, null, 2) + '\n');
}

export function loadInvalidTasks(outDir: string): InvalidTask[] {
  const root = resolve(outDir);
  if (!existsSync(root)) throw new Error(`no such folder: ${root}`);
  return readdirSync(root, { withFileTypes: true })
    .filter((d) => d.isDirectory())
    .map((d) => join(root, d.name, 'invalid.json'))
    .filter((p) => existsSync(p))
    .sort()
    .map((p) => JSON.parse(readFileSync(p, 'utf8')) as InvalidTask);
}

export function loadJudgedRuns(outDir: string): JudgedRun[] {
  const root = resolve(outDir);
  if (!existsSync(root)) throw new Error(`no such folder: ${root}`);
  return readdirSync(root, { withFileTypes: true })
    .filter((d) => d.isDirectory())
    .map((d) => join(root, d.name, 'judged.json'))
    .filter((p) => existsSync(p))
    .sort()
    .map((p) => JSON.parse(readFileSync(p, 'utf8')) as JudgedRun);
}
