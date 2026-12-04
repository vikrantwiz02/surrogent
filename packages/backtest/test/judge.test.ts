import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readdirSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import type { BacktestTask } from '../src/dataset.js';
import { judgeRound } from '../src/judge.js';
import { cacheRepo, snapshotAt } from '../src/snapshot.js';

// The checks sandbox is not available in every test environment (nested sandboxes);
// the escape hatch only turns off layer 3 for the fixture commands, as in validate.test.ts.
process.env.SURROGENT_CHECKS_NO_SANDBOX = '1';

const git = (cwd: string, ...a: string[]) => execFileSync('git', ['-C', cwd, '-c', 'user.name=t', '-c', 'user.email=t@t', '-c', 'commit.gpgsign=false', ...a], { encoding: 'utf8' }).trim();

let tmp: string; let repo: string; let cache: string; let cacheDir: string; let snap: string;
let baseSha: string; let fixSha: string; let goodRound: string; let badRound: string;
let task: BacktestTask;

beforeAll(async () => {
  tmp = realpathSync(mkdtempSync(join(tmpdir(), 'bt-judge-')));
  // run-checks.sh's own cache and needs-owner state go into tmp, never the real home.
  process.env.SURROGENT_CHECK_CACHE = join(tmp, 'check-cache');
  process.env.SURROGENT_STATE_DIR = join(tmp, 'state');
  repo = join(tmp, 'fixture'); mkdirSync(repo);
  git(repo, 'init', '-q');
  writeFileSync(join(repo, 'value.txt'), 'bug\n');
  git(repo, 'add', '-A'); git(repo, 'commit', '-qm', 'one');
  baseSha = git(repo, 'rev-parse', 'HEAD');
  writeFileSync(join(repo, 'value.txt'), 'fixed\n');
  mkdirSync(join(repo, 'tests'));
  writeFileSync(join(repo, 'tests/test.sh'), 'grep -qx fixed value.txt\n');
  git(repo, 'add', '-A'); git(repo, 'commit', '-qm', 'fix');
  fixSha = git(repo, 'rev-parse', 'HEAD');
  task = { id: 'j1', repo, base: baseSha, fix: fixSha, issue: 'wrong', test_files: ['tests/test.sh'],
    test_command: 'sh tests/test.sh', kind: 'bugfix' };
  cacheDir = join(tmp, 'cache');
  cache = await cacheRepo(repo, cacheDir);
  snap = join(tmp, 'snap');
  await snapshotAt(cache, baseSha, snap);
  // Two rounds on the snapshot, as the skill would commit them.
  writeFileSync(join(snap, 'value.txt'), 'still wrong\n');
  git(snap, 'add', '-A'); git(snap, 'commit', '-qm', 'surrogent round 1');
  badRound = git(snap, 'rev-parse', 'HEAD');
  writeFileSync(join(snap, 'value.txt'), 'fixed\n');
  git(snap, 'add', '-A'); git(snap, 'commit', '-qm', 'surrogent round 2');
  goodRound = git(snap, 'rev-parse', 'HEAD');
});
afterAll(() => rmSync(tmp, { recursive: true, force: true }));

describe('judgeRound', () => {
  it('applies hidden tests from fix', async () => {
    // tests/test.sh does not exist at either round commit; it only exists via the overlay.
    expect(await judgeRound(task, snap, goodRound, cacheDir)).toBe(true);
    expect(await judgeRound(task, snap, badRound, cacheDir)).toBe(false);
  });

  it('fails when setup_command fails, and leaves the snapshot and temp dirs untouched', async () => {
    const before = readdirSync(tmpdir()).filter((f) => f.startsWith('surrogent-judge-'));
    expect(await judgeRound({ ...task, setup_command: 'false' }, snap, goodRound, cacheDir)).toBe(false);
    expect(readdirSync(tmpdir()).filter((f) => f.startsWith('surrogent-judge-'))).toEqual(before);
    expect(git(snap, 'rev-parse', 'HEAD')).toBe(goodRound);
    expect(existsSync(join(snap, 'tests'))).toBe(false);
  });

  it('cleans up even when the overlay fails', async () => {
    const before = readdirSync(tmpdir()).filter((f) => f.startsWith('surrogent-judge-'));
    await expect(judgeRound({ ...task, test_files: ['tests/nope.sh'] }, snap, goodRound, cacheDir)).rejects.toThrow();
    expect(readdirSync(tmpdir()).filter((f) => f.startsWith('surrogent-judge-'))).toEqual(before);
  });

  it('never runs filters or config from the agent-written .git', async () => {
    const marker = join(tmp, 'smudge-ran');
    const r = join(tmp, 'evil'); mkdirSync(r);
    git(r, 'init', '-q');
    writeFileSync(join(r, '.gitattributes'), '* filter=x\n');
    writeFileSync(join(r, 'value.txt'), 'fixed\n');
    git(r, 'add', '-A'); git(r, 'commit', '-qm', 'surrogent round 1');
    // Planted after the fact, as an agent could: a smudge filter that creates a marker file.
    git(r, 'config', 'filter.x.smudge', `touch ${marker}; cat`);
    git(r, 'config', 'filter.x.process', `touch ${marker}`);
    const sha = git(r, 'rev-parse', 'HEAD');
    await judgeRound(task, r, sha, cacheDir);
    expect(existsSync(marker)).toBe(false);
  });
});
