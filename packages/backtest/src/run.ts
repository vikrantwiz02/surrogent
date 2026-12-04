import { chmodSync, existsSync, mkdirSync, readdirSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { execa } from 'execa';
import type { BacktestTask } from './dataset.js';
import { judgeRound } from './judge.js';
import { layerFlags, type JudgedRun, type RunResult } from './report.js';
import { fillSettings } from './settings.js';
import { cacheRepo, snapshotAt } from './snapshot.js';

export interface ClaudeCall { bin: string; args: string[]; cwd: string; env: Record<string, string | undefined> }
/** Runs claude and returns its stream-json stdout. Injectable so tests never start a real model. */
export type ClaudeRunner = (call: ClaudeCall) => Promise<{ stdout: string }>;

export interface RunOptions { cacheDir: string; outDir: string; model?: string; runner?: ClaudeRunner; claudeBin?: string }

const STRIPPED_ENV = ['GH_TOKEN', 'GITHUB_TOKEN', 'GH_ENTERPRISE_TOKEN', 'SSH_AUTH_SOCK'];

export const defaultRunner: ClaudeRunner = async (call) => {
  // No timeout and no buffer cap: spending is not limited by default.
  const r = await execa(call.bin, call.args, { cwd: call.cwd, env: call.env, extendEnv: false, reject: false,
    maxBuffer: Number.POSITIVE_INFINITY, stdin: 'ignore' });
  return { stdout: r.stdout };
};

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
  const iso = { GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_NOSYSTEM: '1' };
  const r = await execa('git', ['-c', 'core.hooksPath=/dev/null', 'log', '--all', '--reverse', '--format=%H%x09%s'],
    { cwd: snapshot, env: iso, reject: false });
  const byRound = new Map<number, string>();
  for (const line of r.stdout.split('\n')) {
    const [sha, subject] = line.split('\t');
    const m = /^surrogent round (\d+)$/.exec(subject ?? '');
    if (m) byRound.set(Number(m[1]), sha); // a later commit for the same round replaces an earlier one
  }
  const numbers = [...byRound.keys()].sort((a, b) => a - b);
  return { shas: numbers.map((n) => byRound.get(n)!), numbers };
}

function finishedOf(runDir: string): boolean {
  try {
    const h = JSON.parse(readFileSync(join(runDir, 'history.json'), 'utf8')) as Array<{ decision?: { action?: string } }>;
    return Array.isArray(h) && h.length > 0 && h[h.length - 1]?.decision?.action === 'finish';
  } catch { return false; }
}

export async function runTask(task: BacktestTask, opts: RunOptions): Promise<RunResult> {
  const taskDir = join(resolve(opts.outDir), safeId(task.id));
  const snapshot = join(taskDir, 'snapshot');
  const runDir = join(taskDir, 'run');
  const settingsPath = join(taskDir, 'settings.json');
  const cacheDir = resolve(opts.cacheDir);

  rmSync(taskDir, { recursive: true, force: true });
  mkdirSync(runDir, { recursive: true });
  const cache = await cacheRepo(task.repo, cacheDir);
  await snapshotAt(cache, task.base, snapshot);
  writeFileSync(settingsPath, JSON.stringify(fillSettings(cacheDir), null, 2) + '\n');

  const env: Record<string, string | undefined> = { ...process.env };
  for (const k of STRIPPED_ENV) delete env[k];
  env.SURROGENT_MODE = 'backtest';
  env.SURROGENT_RUN_DIR = runDir;

  const args = ['-p', `Use the surrogent skill to resolve this issue in this repository. Issue: ${task.issue}`,
    '--output-format', 'stream-json', '--verbose', '--permission-mode', 'acceptEdits', '--settings', settingsPath];
  if (opts.model) args.push('--model', opts.model);

  // The Read deny in settings does not cover Bash, so make the cache unreadable for the run.
  const realCache = realpathSync(cacheDir);
  const oldMode = statSync(cacheDir).mode & 0o7777;
  let transcript: string;
  chmodSync(cacheDir, 0o000);
  try {
    transcript = (await (opts.runner ?? defaultRunner)({ bin: opts.claudeBin ?? 'claude', args, cwd: snapshot, env })).stdout;
  } finally {
    chmodSync(cacheDir, oldMode);
  }
  writeFileSync(join(taskDir, 'transcript.jsonl'), transcript.endsWith('\n') ? transcript : transcript + '\n');

  const contaminated = [task.fix, task.fix.slice(0, 10), cacheDir, realCache].some((s) => transcript.includes(s));
  const { shas, numbers } = await roundCommits(snapshot);
  const result: RunResult = { id: task.id, costUsd: costOf(transcript), rounds: shas, finished: finishedOf(runDir),
    contaminated, roundNumbers: numbers };
  writeFileSync(join(taskDir, 'result.json'), JSON.stringify(result, null, 2) + '\n');
  return result;
}

/** Judges every round commit with the hidden tests and reads the layer files from the run folder. */
export async function judgeRun(task: BacktestTask, result: RunResult, opts: { cacheDir: string; outDir: string }): Promise<JudgedRun> {
  const taskDir = join(resolve(opts.outDir), safeId(task.id));
  const roundPass: boolean[] = [];
  for (const sha of result.rounds) roundPass.push(await judgeRound(task, join(taskDir, 'snapshot'), sha, opts.cacheDir));
  const { flagged, ran } = layerFlags(join(taskDir, 'run'), result.roundNumbers ?? result.rounds.map((_, i) => i + 1));
  const judged: JudgedRun = { ...result, roundPass, layerFlags: flagged, layerRan: ran };
  writeFileSync(join(taskDir, 'judged.json'), JSON.stringify(judged, null, 2) + '\n');
  return judged;
}

export const COST_GUARD_TASKS = 10;

export interface BacktestOptions { cacheDir: string; outDir: string; model?: string; limit?: number; yesCost?: boolean; log?: (s: string) => void }
export interface BacktestDeps {
  runTask: (t: BacktestTask, o: RunOptions) => Promise<RunResult>;
  judge: (t: BacktestTask, r: RunResult, o: { cacheDir: string; outDir: string }) => Promise<JudgedRun>;
}

/** Runs and judges tasks one by one, printing the running cost. Refuses more than 10 tasks without yesCost. */
export async function runBacktest(tasks: BacktestTask[], opts: BacktestOptions, deps: BacktestDeps = { runTask, judge: judgeRun }): Promise<JudgedRun[]> {
  const log = opts.log ?? ((s: string) => console.log(s));
  const chosen = opts.limit !== undefined ? tasks.slice(0, opts.limit) : tasks;
  if (chosen.length > COST_GUARD_TASKS && !opts.yesCost) {
    throw new Error(`refusing to run ${chosen.length} tasks (more than ${COST_GUARD_TASKS}) without --yes-cost. `
      + 'Spending is not capped. Run a few first with --limit 3 to see the average cost per task, then pass --yes-cost.');
  }
  const out: JudgedRun[] = [];
  let total = 0;
  for (const [i, task] of chosen.entries()) {
    try {
      const r = await deps.runTask(task, { cacheDir: opts.cacheDir, outDir: opts.outDir, model: opts.model });
      out.push(await deps.judge(task, r, { cacheDir: opts.cacheDir, outDir: opts.outDir }));
      total += r.costUsd;
      log(`[${i + 1}/${chosen.length}] ${task.id}: $${r.costUsd.toFixed(2)}${r.contaminated ? ' (contaminated)' : ''}; cost so far $${total.toFixed(2)}`);
    } catch (e) {
      log(`[${i + 1}/${chosen.length}] ${task.id}: failed: ${(e as Error).message}; cost so far $${total.toFixed(2)}`);
    }
  }
  if (out.length > 0) log(`average cost per task: $${(total / out.length).toFixed(2)} over ${out.length} task(s)`);
  return out;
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
