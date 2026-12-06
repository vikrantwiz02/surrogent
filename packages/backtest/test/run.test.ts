import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync, chmodSync, readdirSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import type { BacktestTask } from '../src/dataset.js';
import { guardCache } from '../src/cachemode.js';
import { buildReport, renderMarkdown } from '../src/report.js';
import { authError, buildEnv, buildPrompt, buildSettings, claudeFailure, judgeRun, loadInvalidTasks, loadJudgedRuns, repoSlug, runBacktest, runTask,
  taskSlug, type ClaudeRunner } from '../src/run.js';
import { checksOk, scoreTen, writeRun } from './helpers.js';

const git = (cwd: string, ...a: string[]) => execFileSync('git', ['-C', cwd, '-c', 'user.name=t', '-c', 'user.email=t@t', '-c', 'commit.gpgsign=false', ...a], { encoding: 'utf8' }).trim();
const mode = (p: string) => statSync(p).mode & 0o7777;

let tmp: string; let repo: string; let task: BacktestTask;
beforeAll(() => {
  tmp = realpathSync(mkdtempSync(join(tmpdir(), 'bt-run-')));
  // run-checks.sh's own cache and needs-owner state go into tmp, never the real home.
  process.env.SURROGENT_CHECK_CACHE = join(tmp, 'check-cache');
  process.env.SURROGENT_STATE_DIR = join(tmp, 'state');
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
    expect(c.args.slice(0, 2)).toEqual(['-p', 'Use the surrogent skill to resolve this issue in this repository.\nIssue: value is wrong']);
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
    expect(r.failed).toBeUndefined();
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
      'SHELL', 'SURROGENT_CHECKS_APPROVED', 'SURROGENT_MODE', 'SURROGENT_RUN_DIR', 'SURROGENT_UNATTENDED', 'TERM', 'TMPDIR', 'USER']);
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
  it('marks the run unattended with checks approved, so the skill never stops to ask', () => {
    const env = buildEnv({ PATH: '/bin', SURROGENT_UNATTENDED: '0' }, { runDir: '/r', ghConfigDir: '/g' });
    expect(env.SURROGENT_UNATTENDED).toBe('1');
    expect(env.SURROGENT_CHECKS_APPROVED).toBe('1');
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
  it('rounds committed but nothing written to SURROGENT_RUN_DIR is broken, not unfinished', async () => {
    const elsewhere: ClaudeRunner = async (call) => {
      const r = await stub()(call);
      for (const f of readdirSync(call.env.SURROGENT_RUN_DIR!)) rmSync(join(call.env.SURROGENT_RUN_DIR!, f), { recursive: true, force: true });
      return r;
    };
    const r = await runTask(task, { cacheDir: join(tmp, 'cache'), outDir: join(tmp, 'outbr'), runner: elsewhere });
    expect(r).toMatchObject({ broken: true, costUsd: 1.25 });
    expect(r.brokenReason).toMatch(/SURROGENT_RUN_DIR/);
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

describe('no cost guard', () => {
  const many = Array.from({ length: 11 }, (_, i) => ({ ...task, id: `t${i}` }));
  const validate = async () => ({ valid: true });
  const fake = async (t: BacktestTask) => ({ id: t.id, costUsd: 2, rounds: [], finished: false, contaminated: false });
  const judge = async (_t: BacktestTask, r: { id: string; costUsd: number; rounds: string[]; finished: boolean; contaminated: boolean }) => ({ ...r, roundPass: [], layerFlags: {} as never });
  const home = (n: { cleaned: number }) => (async () => ({ home: '/tmp/h', cleanup: () => { n.cleaned++; } })) as never;

  it('runs 11 tasks without any flag', async () => {
    const lines: string[] = []; const n = { cleaned: 0 };
    const out = await runBacktest(many, { cacheDir: 'c', outDir: mkdtempSync(join(tmp, 'g-')), log: (s) => lines.push(s) },
      { runTask: fake as never, judge: judge as never, prepareHome: home(n), validate });
    expect(out).toHaveLength(11);
    expect(n.cleaned).toBe(1);
    expect(lines.join('\n')).not.toMatch(/refus|--yes-cost|budget/i);
  });

  it('applies --limit, and prints the running cost labelled as API-billed cost', async () => {
    const lines: string[] = []; const n = { cleaned: 0 };
    const out = await runBacktest(many, { cacheDir: 'c', outDir: mkdtempSync(join(tmp, 'g-')), limit: 3, log: (s) => lines.push(s) },
      { runTask: fake as never, judge: judge as never, prepareHome: home(n), validate });
    expect(out).toHaveLength(3);
    expect(n.cleaned).toBe(1);
    expect(lines.some((l) => /cost if billed through the API \$2\.00; so far \$6\.00/.test(l))).toBe(true);
    expect(lines.some((l) => /average cost per task if billed through the API: \$2\.00/.test(l))).toBe(true);
  });
});

describe('auth: subscription token or API key', () => {
  // Saves and restores the two auth variables around a test that changes them.
  const withAuth = async (vars: { CLAUDE_CODE_OAUTH_TOKEN?: string; ANTHROPIC_API_KEY?: string }, fn: () => Promise<void>) => {
    const keys = ['CLAUDE_CODE_OAUTH_TOKEN', 'ANTHROPIC_API_KEY'] as const;
    const saved = Object.fromEntries(keys.map((k) => [k, process.env[k]]));
    try {
      for (const k of keys) { if (vars[k] === undefined) delete process.env[k]; else process.env[k] = vars[k]; }
      await fn();
    } finally {
      for (const k of keys) { if (saved[k] === undefined) delete process.env[k]; else process.env[k] = saved[k]; }
    }
  };

  it('neither set: a clear error showing both options', () => {
    const msg = authError({ PATH: '/bin' });
    expect(msg).toBeDefined();
    expect(msg).toContain('CLAUDE_CODE_OAUTH_TOKEN=$(security find-generic-password -s claude-code-oauth-token -w) surrogent-backtest run');
    expect(msg).toContain('ANTHROPIC_API_KEY=$(security find-generic-password -s claude-code-api-key -w) surrogent-backtest run');
    expect(msg).toContain('claude setup-token');
  });

  it('either one alone is enough; empty values are not', () => {
    expect(authError({ CLAUDE_CODE_OAUTH_TOKEN: 'o' })).toBeUndefined();
    expect(authError({ ANTHROPIC_API_KEY: 'k' })).toBeUndefined();
    expect(authError({ CLAUDE_CODE_OAUTH_TOKEN: '', ANTHROPIC_API_KEY: '' })).toBeDefined();
  });

  it('OAuth token only: passed to the claude env, no API key', async () => {
    await withAuth({ CLAUDE_CODE_OAUTH_TOKEN: 'oauth-fake' }, async () => {
      const seen: { call?: Parameters<ClaudeRunner>[0] } = {};
      await runTask(task, { cacheDir: join(tmp, 'cache'), outDir: join(tmp, 'out-oauth'), runner: stub('', seen) });
      expect(seen.call!.env.CLAUDE_CODE_OAUTH_TOKEN).toBe('oauth-fake');
      expect(seen.call!.env.ANTHROPIC_API_KEY).toBeUndefined();
    });
  });

  it('API key only: passed to the claude env, no OAuth token', async () => {
    await withAuth({ ANTHROPIC_API_KEY: 'key-fake' }, async () => {
      const seen: { call?: Parameters<ClaudeRunner>[0] } = {};
      await runTask(task, { cacheDir: join(tmp, 'cache'), outDir: join(tmp, 'out-key'), runner: stub('', seen) });
      expect(seen.call!.env.ANTHROPIC_API_KEY).toBe('key-fake');
      expect(seen.call!.env.CLAUDE_CODE_OAUTH_TOKEN).toBeUndefined();
    });
  });

  it('buildEnv passes the OAuth token like the API key, and no other credential', () => {
    const env = buildEnv({ PATH: '/bin', CLAUDE_CODE_OAUTH_TOKEN: 'o', ANTHROPIC_AUTH_TOKEN: 'x' }, { runDir: '/r', ghConfigDir: '/g' });
    expect(env.CLAUDE_CODE_OAUTH_TOKEN).toBe('o');
    expect(env.ANTHROPIC_AUTH_TOKEN).toBeUndefined();
    expect(env.ANTHROPIC_API_KEY).toBeUndefined();
  });

  it('buildEnv passes only the subscription token when both credentials are set, so the API key is never billed', () => {
    const env = buildEnv({ PATH: '/bin', CLAUDE_CODE_OAUTH_TOKEN: 'o', ANTHROPIC_API_KEY: 'k' }, { runDir: '/r', ghConfigDir: '/g' });
    expect(env.CLAUDE_CODE_OAUTH_TOKEN).toBe('o');
    expect(env.ANTHROPIC_API_KEY).toBeUndefined();
  });
});

const fakeHome = async () => ({ home: '/tmp/fake-hermetic-home', cleanup: () => {} });

describe('failed claude runs', () => {
  it('a non-zero exit marks the run failed, with exit code, stderr tail and cost; judging skips it', async () => {
    const outDir = join(tmp, 'outf1');
    const dead: ClaudeRunner = async (call) => ({ ...(await stub()(call)), exitCode: 3, stderr: 'starting\nError: Invalid API key\n' });
    const r = await runTask(task, { cacheDir: join(tmp, 'cache'), outDir, runner: dead });
    expect(r).toMatchObject({ failed: true, exitCode: 3, costUsd: 1.25, failReason: 'claude exited with code 3' });
    expect(r.stderrTail).toContain('Invalid API key');
    expect(JSON.parse(readFileSync(join(outDir, 'r1', 'result.json'), 'utf8')).failed).toBe(true);
    const j = await judgeRun(task, r, { cacheDir: join(tmp, 'cache'), outDir });
    expect(j.roundPass).toEqual([]);
    const rep = buildReport([j]);
    expect(rep.runs).toBe(0);
    expect(rep.totalCost).toBe(1.25);
    expect(rep.failed).toEqual([{ id: 'r1', reason: 'claude exited with code 3', exitCode: 3, stderrTail: 'starting\nError: Invalid API key\n' }]);
    expect(renderMarkdown(rep)).toContain('- r1: claude exited with code 3; stderr ends: starting / Error: Invalid API key');
  });

  it('exit 0 without a final result event is failed too, cost 0 when unknown', async () => {
    const silent: ClaudeRunner = async () => ({ stdout: JSON.stringify({ type: 'system' }) + '\n', exitCode: 0, stderr: '' });
    const r = await runTask(task, { cacheDir: join(tmp, 'cache'), outDir: join(tmp, 'outf2'), runner: silent });
    expect(r).toMatchObject({ failed: true, exitCode: 0, costUsd: 0, failReason: 'claude wrote no final result event' });
  });

  it('claudeFailure: exit code, missing result, error result', () => {
    const ok = JSON.stringify({ type: 'result', is_error: false, total_cost_usd: 1 });
    expect(claudeFailure(ok, 0)).toBeUndefined();
    expect(claudeFailure(ok, 1)).toBe('claude exited with code 1');
    expect(claudeFailure('', 0)).toBe('claude wrote no final result event');
    expect(claudeFailure(JSON.stringify({ type: 'result', is_error: true, subtype: 'error_during_execution' }), 0))
      .toBe('claude ended with an error result (error_during_execution)');
  });
});

describe('task validation before running', () => {
  it('never starts claude for an invalid task, records it, and still runs the valid one', async () => {
    const calls: string[] = [];
    const runner: ClaudeRunner = async (call) => { calls.push(call.cwd); return stub()(call); };
    const bad = { ...task, id: 'bad1' }; const good = { ...task, id: 'good1' };
    const validate = async (t: BacktestTask) => (t.id === 'bad1' ? { valid: false, reason: 'hidden tests already pass on base' } : { valid: true });
    const judge = async (_t: BacktestTask, r: Awaited<ReturnType<typeof runTask>>) => ({ ...r, roundPass: [], layerFlags: {} as never });
    const outDir = mkdtempSync(join(tmp, 'val-')); const lines: string[] = [];
    // A stale judged.json from an earlier run of the invalid task must not be counted.
    mkdirSync(join(outDir, 'bad1')); writeFileSync(join(outDir, 'bad1', 'judged.json'), '{}');
    const out = await runBacktest([bad, good], { cacheDir: join(tmp, 'cache'), outDir, runner, log: (l) => lines.push(l) },
      { runTask, judge, prepareHome: fakeHome as never, validate });
    expect(calls).toEqual([join(outDir, 'good1', 'snapshot')]);
    expect(out.map((r) => r.id)).toEqual(['good1']);
    expect(existsSync(join(outDir, 'bad1', 'snapshot'))).toBe(false);
    expect(loadJudgedRuns(outDir)).toEqual([]);
    expect(loadInvalidTasks(outDir)).toEqual([{ id: 'bad1', reason: 'hidden tests already pass on base' }]);
    expect(lines.some((l) => /bad1: skipped, invalid task: hidden tests already pass on base/.test(l))).toBe(true);
    const md = renderMarkdown(buildReport([], loadInvalidTasks(outDir)));
    expect(md).toContain('## Invalid tasks');
    expect(md).toContain('- bad1: hidden tests already pass on base');
  });

  it('uses the real validateTask by default: tests that already pass on base skip the task', async () => {
    let calls = 0;
    const never: ClaudeRunner = async () => { calls++; throw new Error('claude must not start for an invalid task'); };
    const outDir = mkdtempSync(join(tmp, 'valr-'));
    const out = await runBacktest([task], { cacheDir: join(tmp, 'cache'), outDir, runner: never, log: () => {} },
      { runTask, judge: judgeRun, prepareHome: fakeHome as never });
    expect(calls).toBe(0);
    expect(out).toEqual([]);
    expect(loadInvalidTasks(outDir)[0]).toMatchObject({ id: 'r1', reason: 'hidden tests already pass on base' });
  }, 60_000);
});

describe('task profiles and repo identity', () => {
  it('builds the prompt with the task profiles', () => {
    expect(buildPrompt({ ...task, profiles: ['gsoc', 'acme'] }))
      .toBe('Use the surrogent skill to resolve this issue in this repository.\nUse profiles: gsoc, acme\nIssue: value is wrong');
    expect(buildPrompt(task)).toBe('Use the surrogent skill to resolve this issue in this repository.\nIssue: value is wrong');
    expect(buildPrompt({ ...task, profiles: [] })).not.toContain('Use profiles');
  });

  it('sets SURROGENT_REPO from the task, never from the parent environment', () => {
    // Only a GitHub URL carries an owner/name; a relative local path that looks like one does not.
    const cases: Array<[string, string | undefined]> = [['https://github.com/o/n.git', 'o/n'], ['https://github.com/o/n', 'o/n'],
      ['git@github.com:o/n.git', 'o/n'], ['ssh://git@github.com/o/n.git', 'o/n'], ['https://github.com/o/n/', 'o/n'],
      ['ssh://git@example.com/o/n.git', undefined], ['https://gitlab.com/o/n', undefined], ['o/n', undefined],
      ['fixtures/repo', undefined], ['/tmp/x/fixture', undefined], ['../n', undefined]];
    for (const [repo, slug] of cases) expect(repoSlug(repo), repo).toBe(slug);
    expect(taskSlug({ ...task, repo: 'fixtures/repo' })).toBeUndefined();
    expect(taskSlug({ ...task, repo: 'fixtures/repo', slug: 'o/n' })).toBe('o/n');
    expect(taskSlug({ ...task, repo: 'https://github.com/a/b.git' })).toBe('a/b');
    expect(taskSlug({ ...task, repo: 'https://github.com/a/b.git', slug: 'o/n' })).toBe('o/n');
    const parent = { PATH: '/b', SURROGENT_REPO: 'parent/value' };
    expect(buildEnv(parent, { runDir: '/r', ghConfigDir: '/g', repo: 'o/n' }).SURROGENT_REPO).toBe('o/n');
    expect(buildEnv(parent, { runDir: '/r', ghConfigDir: '/g' }).SURROGENT_REPO).toBeUndefined();
  });

  it('runTask passes the profiles to claude and leaves the snapshot without a remote', async () => {
    const outDir = join(tmp, 'outpr'); const seen: { call?: Parameters<ClaudeRunner>[0] } = {};
    await runTask({ ...task, profiles: ['gsoc'] }, { cacheDir: join(tmp, 'cache'), outDir, runner: stub('', seen) });
    expect(seen.call!.args[1]).toContain('\nUse profiles: gsoc\n');
    expect(seen.call!.env.SURROGENT_REPO).toBeUndefined(); // a local path has no owner/name
    expect(git(join(outDir, 'r1', 'snapshot'), 'remote')).toBe('');
  });

  it('runTask takes SURROGENT_REPO from the task slug', async () => {
    const outDir = join(tmp, 'outslug'); const seen: { call?: Parameters<ClaudeRunner>[0] } = {};
    await runTask({ ...task, slug: 'o/n' }, { cacheDir: join(tmp, 'cache'), outDir, runner: stub('', seen) });
    expect(seen.call!.env.SURROGENT_REPO).toBe('o/n');
  });
});
