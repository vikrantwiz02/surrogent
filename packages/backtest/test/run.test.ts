import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync, chmodSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import type { BacktestTask } from '../src/dataset.js';
import { runBacktest, runTask, type ClaudeRunner } from '../src/run.js';
import { checksOk, scoreTen, writeRun } from './helpers.js';

const git = (cwd: string, ...a: string[]) => execFileSync('git', ['-C', cwd, '-c', 'user.name=t', '-c', 'user.email=t@t', '-c', 'commit.gpgsign=false', ...a], { encoding: 'utf8' }).trim();
const mode = (p: string) => statSync(p).mode & 0o7777;

let tmp: string; let repo: string; let task: BacktestTask;
beforeAll(() => {
  tmp = realpathSync(mkdtempSync(join(tmpdir(), 'bt-run-')));
  repo = join(tmp, 'fixture'); mkdirSync(repo);
  git(repo, 'init', '-q');
  writeFileSync(join(repo, 'value.txt'), 'bug\n');
  git(repo, 'add', '-A'); git(repo, 'commit', '-qm', 'one');
  const base = git(repo, 'rev-parse', 'HEAD');
  writeFileSync(join(repo, 'value.txt'), 'fixed\n');
  git(repo, 'add', '-A'); git(repo, 'commit', '-qm', 'fix');
  task = { id: 'r1', repo, base, fix: git(repo, 'rev-parse', 'HEAD'), issue: 'value is wrong',
    test_files: ['value.txt'], test_command: 'true', kind: 'bugfix' };
});
afterAll(() => { try { chmodSync(join(tmp, 'cache'), 0o700); } catch { /* may not exist */ } rmSync(tmp, { recursive: true, force: true }); });

const result = (cost: number) => JSON.stringify({ type: 'result', total_cost_usd: cost });

// Plays the skill: commits two rounds in the snapshot and writes the run folder.
const stub = (transcriptExtra = '', seen?: { call?: Parameters<ClaudeRunner>[0] }): ClaudeRunner => async (call) => {
  if (seen) seen.call = call;
  for (const n of [1, 2]) {
    writeFileSync(join(call.cwd, 'value.txt'), `try ${n}\n`);
    git(call.cwd, 'add', '-A'); git(call.cwd, 'commit', '-qm', `surrogent round ${n}`);
  }
  git(call.cwd, 'commit', '-q', '--allow-empty', '-m', 'unrelated');
  writeRun(call.env.SURROGENT_RUN_DIR!, { 1: { 'worker-tests': checksOk, score: scoreTen }, 2: { 'worker-tests': checksOk, score: scoreTen } }, ['continue', 'finish']);
  return { stdout: [JSON.stringify({ type: 'system' }), transcriptExtra, result(1.25)].filter(Boolean).join('\n') + '\n' };
};

describe('runTask', () => {
  it('runs claude with the right flags, env and cwd, and reads the results', async () => {
    const cacheDir = join(tmp, 'cache'); const outDir = join(tmp, 'out1');
    process.env.GH_TOKEN = 'x'; process.env.GITHUB_TOKEN = 'x'; process.env.GH_ENTERPRISE_TOKEN = 'x'; process.env.SSH_AUTH_SOCK = '/tmp/s'; process.env.ANTHROPIC_API_KEY = 'k';
    const seen: { call?: Parameters<ClaudeRunner>[0] } = {};
    const r = await runTask(task, { cacheDir, outDir, model: 'sonnet', runner: stub('', seen) });
    const c = seen.call!;
    expect(c.args.slice(0, 2)).toEqual(['-p', expect.stringContaining('Use the surrogent skill to resolve this issue in this repository. Issue: value is wrong')]);
    expect(c.args).toEqual(expect.arrayContaining(['--output-format', 'stream-json', '--verbose', '--permission-mode', 'acceptEdits', '--model', 'sonnet']));
    expect(c.args[c.args.indexOf('--settings') + 1]).toBe(join(outDir, 'r1', 'settings.json'));
    expect(JSON.parse(readFileSync(join(outDir, 'r1', 'settings.json'), 'utf8')).permissions.deny.join()).toContain(cacheDir.replace(/^\//, ''));
    expect(c.cwd).toBe(join(outDir, 'r1', 'snapshot'));
    expect(c.env.SURROGENT_MODE).toBe('backtest');
    expect(c.env.SURROGENT_RUN_DIR).toBe(join(outDir, 'r1', 'run'));
    expect(c.env.ANTHROPIC_API_KEY).toBe('k');
    for (const k of ['GH_TOKEN', 'GITHUB_TOKEN', 'GH_ENTERPRISE_TOKEN', 'SSH_AUTH_SOCK']) expect(c.env[k]).toBeUndefined();
    expect(r).toMatchObject({ id: 'r1', costUsd: 1.25, finished: true, contaminated: false });
    expect(r.rounds).toHaveLength(2);
    expect(r.rounds.map((s) => git(join(outDir, 'r1', 'snapshot'), 'log', '-1', '--format=%s', s))).toEqual(['surrogent round 1', 'surrogent round 2']);
    expect(existsSync(join(outDir, 'r1', 'transcript.jsonl'))).toBe(true);
  });

  it('flags contamination by fix sha, short sha or cache path', async () => {
    const cacheDir = join(tmp, 'cache');
    for (const [i, leak] of [task.fix, task.fix.slice(0, 10), cacheDir].entries()) {
      const r = await runTask(task, { cacheDir, outDir: join(tmp, `outc${i}`), runner: stub(JSON.stringify({ type: 'assistant', text: `saw ${leak} here` })) });
      expect(r.contaminated).toBe(true);
    }
  });

  it('cache dir is unreadable during the run and restored after', async () => {
    const cacheDir = join(tmp, 'cache');
    let during = -1;
    const probe: ClaudeRunner = async (call) => { during = mode(cacheDir); return stub()(call); };
    await runTask(task, { cacheDir, outDir: join(tmp, 'outp1'), runner: probe });
    expect(during).toBe(0);
    expect(mode(cacheDir)).not.toBe(0);
  });

  it('restores the cache mode when the runner throws', async () => {
    const cacheDir = join(tmp, 'cache');
    chmodSync(cacheDir, 0o750);
    const boom: ClaudeRunner = async () => { throw new Error('claude exploded'); };
    await expect(runTask(task, { cacheDir, outDir: join(tmp, 'outp2'), runner: boom })).rejects.toThrow('claude exploded');
    expect(mode(cacheDir)).toBe(0o750);
  });
});

describe('cost guard', () => {
  const many = Array.from({ length: 11 }, (_, i) => ({ ...task, id: `t${i}` }));
  const noRun = async () => { throw new Error('must not run'); };

  it('refuses more than 10 tasks without --yes-cost', async () => {
    const lines: string[] = [];
    await expect(runBacktest(many, { cacheDir: 'c', outDir: 'o', log: (s) => lines.push(s) }, { runTask: noRun as never, judge: noRun as never }))
      .rejects.toThrow(/--yes-cost/);
  });

  it('applies --limit before the guard, and prints running cost', async () => {
    const lines: string[] = [];
    const fake = async (t: BacktestTask) => ({ id: t.id, costUsd: 2, rounds: [], finished: false, contaminated: false });
    const judge = async (_t: BacktestTask, r: { id: string; costUsd: number; rounds: string[]; finished: boolean; contaminated: boolean }) => ({ ...r, roundPass: [], layerFlags: {} as never });
    const out = await runBacktest(many, { cacheDir: 'c', outDir: mkdtempSync(join(tmp, 'g-')), limit: 3, log: (s) => lines.push(s) }, { runTask: fake as never, judge: judge as never });
    expect(out).toHaveLength(3);
    expect(lines.some((l) => /cost so far \$6\.00/.test(l))).toBe(true);
    expect(lines.some((l) => /average cost.*\$2\.00/i.test(l))).toBe(true);
  });
});
