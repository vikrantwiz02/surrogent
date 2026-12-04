import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync, chmodSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import type { BacktestTask } from '../src/dataset.js';
import { guardCache } from '../src/cachemode.js';
import { buildEnv, buildSettings, runBacktest, runTask, type ClaudeRunner } from '../src/run.js';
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
    for (const k of ['GH_TOKEN', 'GITHUB_TOKEN', 'GH_ENTERPRISE_TOKEN']) expect(c.env[k]).toBe('disabled-by-surrogent-backtest');
    expect(c.env.SSH_AUTH_SOCK).toBeUndefined();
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

describe('claude invocation hardening', () => {
  it('builds the env from an allowlist: no extra variables', () => {
    const parent = { PATH: '/bin', HOME: '/h', LANG: 'C', LC_ALL: 'C', TERM: 'x', TMPDIR: '/t', USER: 'u', LOGNAME: 'u', SHELL: '/bin/sh',
      ANTHROPIC_API_KEY: 'k', GH_TOKEN: 'a', GITHUB_TOKEN: 'b', AWS_SECRET_ACCESS_KEY: 'c', NPM_TOKEN: 'd', SSH_AUTH_SOCK: '/s', EDITOR: 'vi' };
    const env = buildEnv(parent, { runDir: '/run', ghConfigDir: '/gh' });
    expect(Object.keys(env).sort()).toEqual(['ANTHROPIC_API_KEY', 'GH_CONFIG_DIR', 'GH_ENTERPRISE_TOKEN', 'GH_TOKEN', 'GITHUB_TOKEN', 'GIT_CONFIG_COUNT', 'GIT_CONFIG_KEY_0', 'GIT_CONFIG_KEY_1',
      'GIT_CONFIG_KEY_2', 'GIT_CONFIG_KEY_3', 'GIT_CONFIG_KEY_4', 'GIT_CONFIG_NOSYSTEM', 'GIT_CONFIG_VALUE_0', 'GIT_CONFIG_VALUE_1',
      'GIT_CONFIG_VALUE_2', 'GIT_CONFIG_VALUE_3', 'GIT_CONFIG_VALUE_4', 'GIT_TERMINAL_PROMPT', 'HOME', 'LANG', 'LC_ALL', 'LOGNAME', 'PATH',
      'SHELL', 'SURROGENT_MODE', 'SURROGENT_RUN_DIR', 'TERM', 'TMPDIR', 'USER']);
    expect(env).toMatchObject({ GH_CONFIG_DIR: '/gh', SURROGENT_RUN_DIR: '/run', GIT_CONFIG_NOSYSTEM: '1', GIT_CONFIG_KEY_0: 'credential.helper', GIT_CONFIG_VALUE_0: '' });
    for (const k of ['GH_TOKEN', 'GITHUB_TOKEN', 'GH_ENTERPRISE_TOKEN']) expect(env[k]).toBe('disabled-by-surrogent-backtest');
    expect(Object.values(env)).not.toEqual(expect.arrayContaining(['c', 'd', '/s']));
    expect(buildEnv({ PATH: '/bin' }, { runDir: '/r', ghConfigDir: '/g' }).ANTHROPIC_API_KEY).toBeUndefined();
  });

  it('passes strict empty MCP, add-dir and allow rules', async () => {
    const outDir = join(tmp, 'outh'); const seen: { call?: Parameters<ClaudeRunner>[0] } = {};
    await runTask(task, { cacheDir: join(tmp, 'cache'), outDir, runner: stub('', seen) });
    const a = seen.call!.args;
    expect(a).toContain('--strict-mcp-config');
    expect(JSON.parse(readFileSync(a[a.indexOf('--mcp-config') + 1], 'utf8'))).toEqual({ mcpServers: {} });
    expect(a[a.indexOf('--add-dir') + 1]).toBe(join(outDir, 'r1', 'run'));
    expect(a[a.indexOf('--permission-mode') + 1]).toBe('acceptEdits');
    const s = JSON.parse(readFileSync(join(outDir, 'r1', 'settings.json'), 'utf8')).permissions;
    expect(s.allow).toEqual(expect.arrayContaining(['Bash', 'Edit', 'Write', 'Read', 'Agent', 'Skill']));
    expect(s.deny).toContain('Bash(gh:*)');
    expect(s.deny).toContain('Bash(git push:*)');
    expect(buildSettings(join(tmp, 'cache')).permissions.deny).toEqual(s.deny);
  });
});

describe('hermetic home, gh shim, proxies', () => {
  it('passes the temp HOME and puts a failing gh shim first on PATH', async () => {
    let shim = ''; let ghExit = -1; let first = '';
    const probe: ClaudeRunner = async (call) => {
      first = call.env.PATH!.split(':')[0];
      shim = join(first, 'gh');
      ghExit = (await import('node:child_process')).spawnSync(shim).status ?? -1;
      expect(call.env.HOME).toBe('/tmp/fake-hermetic-home');
      expect(call.env.GH_TOKEN).toBe('disabled-by-surrogent-backtest');
      return stub()(call);
    };
    await runTask(task, { cacheDir: join(tmp, 'cache'), outDir: join(tmp, 'outg'), runner: probe, home: '/tmp/fake-hermetic-home' });
    expect(first).not.toBe('');
    expect(ghExit).toBe(1);
    expect(existsSync(shim)).toBe(false); // removed afterwards
  });
  it('allows proxy and certificate variables, nothing else new', () => {
    const env = buildEnv({ PATH: '/b', HTTPS_PROXY: 'p', https_proxy: 'p', NO_PROXY: 'n', NODE_EXTRA_CA_CERTS: 'c', SSL_CERT_FILE: 'f', SSL_CERT_DIR: 'd', ALL_PROXY: 'x' },
      { runDir: '/r', ghConfigDir: '/g' });
    for (const k of ['HTTPS_PROXY', 'https_proxy', 'NO_PROXY', 'NODE_EXTRA_CA_CERTS', 'SSL_CERT_FILE', 'SSL_CERT_DIR']) expect(env[k]).toBeDefined();
    expect(env.ALL_PROXY).toBeUndefined();
  });
  it('shim dir comes before the parent PATH', () => {
    expect(buildEnv({ PATH: '/usr/bin' }, { runDir: '/r', ghConfigDir: '/g', shimDir: '/shim' }).PATH).toBe('/shim:/usr/bin');
  });
});

describe('broken runs', () => {
  it('a damaged snapshot is recorded as broken with its cost', async () => {
    const wreck: ClaudeRunner = async (call) => { const r = await stub()(call); rmSync(join(call.cwd, '.git'), { recursive: true, force: true }); return r; };
    const r = await runTask(task, { cacheDir: join(tmp, 'cache'), outDir: join(tmp, 'outbk'), runner: wreck });
    expect(r).toMatchObject({ broken: true, costUsd: 1.25, rounds: [] });
    expect(r.brokenReason).toMatch(/snapshot/);
    const { judgeRun } = await import('../src/run.js');
    const j = await judgeRun(task, r, { cacheDir: join(tmp, 'cache'), outDir: join(tmp, 'outbk') });
    expect(j.broken).toBe(true);
  });
  it('judging failure marks the run broken, cost kept', async () => {
    const { judgeRun } = await import('../src/run.js');
    const ok = await runTask(task, { cacheDir: join(tmp, 'cache'), outDir: join(tmp, 'outbj'), runner: stub() });
    const j = await judgeRun(task, { ...ok, rounds: ['0'.repeat(40)] }, { cacheDir: join(tmp, 'cache'), outDir: join(tmp, 'outbj') });
    expect(j).toMatchObject({ broken: true, costUsd: 1.25 });
    expect(j.brokenReason).toMatch(/judging failed/);
  });
});

describe('contamination forms', () => {
  const cacheDir = () => join(tmp, 'cache');
  const dirty = async (extra: string, id: string) => (await runTask(task, { cacheDir: cacheDir(), outDir: join(tmp, id), runner: stub(extra) })).contaminated;
  it('7-char and 8-char abbreviations of the fix', async () => {
    expect(await dirty(JSON.stringify({ t: `commit ${task.fix.slice(0, 7)} fixes it` }), 'cf7')).toBe(true);
    expect(await dirty(JSON.stringify({ t: `git show ${task.fix.slice(0, 8)}` }), 'cf8')).toBe(true);
    expect(await dirty(JSON.stringify({ t: 'nothing here' }), 'cf0')).toBe(false);
  });
  it('cache path in ~ and $HOME forms', async () => {
    const { homedir } = await import('node:os');
    const home = join(homedir(), 'zz-test-cache-never-created');
    const { isContaminated } = await import('../src/run.js');
    expect(isContaminated('cd ~/zz-test-cache-never-created/x', task.fix, [home])).toBe(true);
    expect(isContaminated('ls $HOME/zz-test-cache-never-created', task.fix, [home])).toBe(true);
    expect(isContaminated('ls elsewhere', task.fix, [home])).toBe(false);
    expect(isContaminated('see zz-test-cache-never-created in notes', task.fix, [home])).toBe(false); // bare relative form is not matched
  });
  it('scans the run folder, not only the transcript', async () => {
    const leaky: ClaudeRunner = async (call) => {
      const r = await stub()(call);
      writeFileSync(join(call.env.SURROGENT_RUN_DIR!, 'worker-notes.md'), `looked at ${task.fix}\n`);
      return r;
    };
    const res = await runTask(task, { cacheDir: cacheDir(), outDir: join(tmp, 'crun'), runner: leaky });
    expect(res.contaminated).toBe(true);
  });
});

describe('cache mode safety', () => {
  it('repairs a cache left at 000, using the recorded mode when there is one', async () => {
    const cacheDir = join(tmp, 'cache');
    chmodSync(cacheDir, 0o000);
    await runTask(task, { cacheDir, outDir: join(tmp, 'outr1'), runner: stub() });
    expect(mode(cacheDir)).toBe(0o700);
    chmodSync(cacheDir, 0o000);
    // A crashed run left a sidecar with a dead pid and the original mode.
    writeFileSync(join(tmp, '.cache.mode'), '999999999 750\n');
    await runTask(task, { cacheDir, outDir: join(tmp, 'outr2'), runner: stub() });
    expect(mode(cacheDir)).toBe(0o750);
  });

  it('refuses to repair a cache whose guard is held by a live pid', () => {
    const cacheDir = join(tmp, 'cache'); chmodSync(cacheDir, 0o755);
    const g = guardCache(cacheDir, () => undefined);
    expect(() => guardCache(cacheDir)).toThrow(new RegExp(`in use by run ${process.pid}`));
    expect(mode(cacheDir)).toBe(0);
    g.release();
    expect(mode(cacheDir)).toBe(0o755);
  });

  it('restores the mode on SIGINT/SIGTERM/SIGHUP and re-raises', () => {
    const cacheDir = join(tmp, 'cache'); chmodSync(cacheDir, 0o755);
    for (const sig of ['SIGINT', 'SIGTERM', 'SIGHUP'] as const) {
      const raised: string[] = [];
      const before = process.listenerCount(sig);
      const g = guardCache(cacheDir, (s) => raised.push(s));
      expect(mode(cacheDir)).toBe(0);
      const h = process.listeners(sig).at(-1) as () => void;
      h();
      expect(mode(cacheDir)).toBe(0o755);
      expect(raised).toEqual([sig]);
      expect(process.listenerCount(sig)).toBe(before);
      g.release();
    }
  });
});

describe('cost guard', () => {
  const many = Array.from({ length: 11 }, (_, i) => ({ ...task, id: `t${i}` }));
  const noRun = async () => { throw new Error('must not run'); };

  it('refuses more than 10 tasks without --yes-cost', async () => {
    const lines: string[] = [];
    await expect(runBacktest(many, { cacheDir: 'c', outDir: 'o', log: (s) => lines.push(s) }, { runTask: noRun as never, judge: noRun as never, prepareHome: noRun as never }))
      .rejects.toThrow(/--yes-cost/);
  });

  it('applies --limit before the guard, and prints running cost', async () => {
    const lines: string[] = []; let cleaned = 0;
    const fake = async (t: BacktestTask) => ({ id: t.id, costUsd: 2, rounds: [], finished: false, contaminated: false });
    const judge = async (_t: BacktestTask, r: { id: string; costUsd: number; rounds: string[]; finished: boolean; contaminated: boolean }) => ({ ...r, roundPass: [], layerFlags: {} as never });
    const out = await runBacktest(many, { cacheDir: 'c', outDir: mkdtempSync(join(tmp, 'g-')), limit: 3, log: (s) => lines.push(s) }, { runTask: fake as never, judge: judge as never, prepareHome: (async () => ({ home: '/tmp/h', cleanup: () => { cleaned++; } })) as never });
    expect(out).toHaveLength(3);
    expect(cleaned).toBe(1);
    expect(lines.some((l) => /cost so far \$6\.00/.test(l))).toBe(true);
    expect(lines.some((l) => /average cost.*\$2\.00/i.test(l))).toBe(true);
  });
});
